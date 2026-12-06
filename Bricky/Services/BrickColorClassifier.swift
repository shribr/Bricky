import CoreGraphics
import UIKit

/// Classifies a set of (already white-balanced) brick pixels to the closest
/// LEGO color, in CIELAB, against the real LEGO palette (LDConfig values the
/// app also uses to render parts).
///
/// Robust to shading: instead of averaging every pixel (shadowed side faces
/// pull a red brick toward dark red, highlights pull it toward pink), it keeps
/// the pixels in a mid-to-bright lightness band and takes the per-channel
/// median before the nearest-palette lookup.
enum BrickColorClassifier {

    struct Lab: Equatable {
        let l: Double
        let a: Double
        let b: Double
        var chroma: Double { (a * a + b * b).squareRoot() }
    }

    struct Result {
        let color: LegoColor
        /// 0–1: how far the winner is from the runner-up relative to its own distance.
        let confidence: Float
        /// Soft scores per candidate color (sums to 1).
        let histogram: [LegoColor: Float]
        let lab: Lab
    }

    /// Opaque colors the scanner can name. Transparent colors are excluded: they
    /// take the color of whatever is behind them and can't be judged this way.
    static let candidateColors: [LegoColor] = LegoColor.allCases.filter {
        $0 != .transparent && $0 != .transparentBlue && $0 != .transparentRed
    }

    static let palette: [(color: LegoColor, lab: Lab)] = candidateColors.map { color in
        let ui = LDrawColorMap.uiColor(for: LDrawColorMap.ldrawCode(for: color))
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        ui.getRed(&r, green: &g, blue: &b, alpha: &a)
        return (color, lab(r: Double(r), g: Double(g), b: Double(b)))
    }

    /// Classify from RGB samples in 0–1.
    static func classify(rgbSamples: [(CGFloat, CGFloat, CGFloat)]) -> Result? {
        guard !rgbSamples.isEmpty else { return nil }
        var labs = rgbSamples.map { lab(r: Double($0.0), g: Double($0.1), b: Double($0.2)) }
        labs.sort { $0.l < $1.l }
        // Keep the 35th–90th lightness percentile: drops cast shadows / dark
        // side faces and specular highlights.
        let n = labs.count
        let lo = min(n - 1, Int(Double(n) * 0.35))
        let hi = max(lo + 1, Int(Double(n) * 0.90))
        let band = Array(labs[lo..<min(hi, n)])
        let summary = Lab(
            l: median(band.map(\.l)),
            a: median(band.map(\.a)),
            b: median(band.map(\.b))
        )
        return nearest(to: summary)
    }

    /// Nearest palette color to a summary Lab value.
    static func nearest(to lab: Lab) -> Result {
        var dists: [(LegoColor, Double)] = palette.map { entry in
            (entry.color, distance(lab, entry.lab))
        }
        dists.sort { $0.1 < $1.1 }
        let best = dists[0]
        let second = dists.count > 1 ? dists[1].1 : best.1 * 2 + 1
        let confidence = Float(max(0, min(1, (second - best.1) / max(second, 0.001))))
        // Soft histogram from inverse distances (top 4).
        var hist: [LegoColor: Float] = [:]
        let top = dists.prefix(4)
        let weights = top.map { 1.0 / max($0.1, 0.5) }
        let total = weights.reduce(0, +)
        for (i, entry) in top.enumerated() { hist[entry.0] = Float(weights[i] / total) }
        return Result(color: best.0, confidence: confidence, histogram: hist, lab: lab)
    }

    /// Lightness is down-weighted: exposure and shading move L far more than
    /// they move hue/chroma.
    static func distance(_ x: Lab, _ y: Lab) -> Double {
        let dl = (x.l - y.l) * 0.6
        let da = x.a - y.a
        let db = x.b - y.b
        return (dl * dl + da * da + db * db).squareRoot()
    }

    // MARK: - Color math

    static func lab(r: Double, g: Double, b: Double) -> Lab {
        func lin(_ c: Double) -> Double {
            let c = max(0, min(1, c))
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let rl = lin(r), gl = lin(g), bl = lin(b)
        // sRGB D65
        let x = (0.4124 * rl + 0.3576 * gl + 0.1805 * bl) / 0.95047
        let y = (0.2126 * rl + 0.7152 * gl + 0.0722 * bl) / 1.0
        let z = (0.0193 * rl + 0.1192 * gl + 0.9505 * bl) / 1.08883
        func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : (7.787 * t + 16.0 / 116.0) }
        let fx = f(x), fy = f(y), fz = f(z)
        return Lab(l: 116 * fy - 16, a: 500 * (fx - fy), b: 200 * (fy - fz))
    }

    private static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let s = values.sorted()
        let m = s.count / 2
        return s.count % 2 == 0 ? (s[m - 1] + s[m]) / 2 : s[m]
    }
}
