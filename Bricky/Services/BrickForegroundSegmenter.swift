import CoreGraphics
import Foundation

/// Separates bricks from the surface they lie on, without a model.
///
/// The surface (table, paper, carpet, mat) is modelled from the image BORDER:
/// border pixels are clustered in CIELAB (a few clusters, so wood grain or a
/// two-tone mat is still "one background"), and every pixel that is far from
/// all background clusters — relative to each cluster's own spread — is
/// foreground. Connected foreground blobs become brick proposals, and their
/// pixels (not the bounding box, which always contains table) are what the
/// color classifier sees.
///
/// Limits: bricks that touch merge into one blob; a brick the same color as
/// the surface (white on white paper, gray on a gray desk) is invisible to it;
/// hard cast shadows can attach to a brick. On iOS 17+ devices Vision's
/// `VNGenerateForegroundInstanceMaskRequest` is a stronger alternative, but it
/// does not run in the Simulator, so this deterministic path is what the
/// benchmark measures.
struct BrickForegroundSegmenter {

    struct Component {
        /// Box in full-resolution pixel coordinates, top-left origin.
        let pixelBox: CGRect
        /// Vision-normalized box (bottom-left origin), same convention as the pipeline.
        let normalizedBox: CGRect
        /// Indices into the working-resolution buffers.
        let pixelIndices: [Int]
        /// Extent along the blob's principal axis / perpendicular axis, in
        /// full-resolution pixels. Rotation-invariant (unlike the box aspect).
        let orientedLength: Double
        let orientedWidth: Double
        /// Fraction of the oriented rectangle the blob fills (1 = rectangle).
        let rectangularity: Double
        /// True when the blob touches the image edge (likely cut off).
        let touchesBorder: Bool
    }

    struct Result {
        let width: Int
        let height: Int
        /// Full-resolution pixels per working pixel.
        let scale: Double
        /// White-balanced working-resolution RGB, 0–1, 3 values per pixel.
        let rgb: [Float]
        let mask: [Bool]
        let components: [Component]
        let foregroundFraction: Double
        /// False when the border model is not trustworthy (e.g. the subject fills
        /// the frame); callers should fall back to other proposals.
        let isReliable: Bool

        func rgbSamples(for component: Component) -> [(CGFloat, CGFloat, CGFloat)] {
            component.pixelIndices.map { i in
                (CGFloat(rgb[i * 3]), CGFloat(rgb[i * 3 + 1]), CGFloat(rgb[i * 3 + 2]))
            }
        }
    }

    var maxDimension: Int = 384
    /// Normalized-distance threshold (in background standard deviations).
    var sigmaThreshold: Double = 4.5
    /// Absolute perceptual floor so a near-uniform background's tiny spread
    /// doesn't turn sensor noise into foreground.
    var minDeltaE: Double = 11
    /// Lightness weight: shading/shadows change L far more than chroma.
    var lightnessWeight: Double = 0.5
    var clusterCount: Int = 4

    func segment(_ cgImage: CGImage, gains: WhiteBalanceGains = .identity) -> Result? {
        let fullW = cgImage.width, fullH = cgImage.height
        guard fullW > 8, fullH > 8 else { return nil }
        let s = Double(max(fullW, fullH)) / Double(maxDimension)
        let scale = max(1.0, s)
        let w = max(8, Int((Double(fullW) / scale).rounded()))
        let h = max(8, Int((Double(fullH) / scale).rounded()))
        let sx = Double(fullW) / Double(w), sy = Double(fullH) / Double(h)

        var raw = [UInt8](repeating: 0, count: w * h * 4)
        let drew: Bool = raw.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: w, height: h,
                bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drew else { return nil }

        let n = w * h
        var rgb = [Float](repeating: 0, count: n * 3)
        var lab = [Double](repeating: 0, count: n * 3)
        for i in 0..<n {
            let (r, g, b) = IlluminationNormalizer.apply(
                gains,
                r: CGFloat(raw[i * 4]) / 255, g: CGFloat(raw[i * 4 + 1]) / 255, b: CGFloat(raw[i * 4 + 2]) / 255
            )
            rgb[i * 3] = Float(r); rgb[i * 3 + 1] = Float(g); rgb[i * 3 + 2] = Float(b)
            let l = BrickColorClassifier.lab(r: Double(r), g: Double(g), b: Double(b))
            lab[i * 3] = l.l; lab[i * 3 + 1] = l.a; lab[i * 3 + 2] = l.b
        }

        // Background model from the border ring.
        let ring = max(2, Int(Double(min(w, h)) * 0.04))
        var border: [Int] = []
        for y in 0..<h {
            for x in 0..<w where x < ring || y < ring || x >= w - ring || y >= h - ring {
                border.append(y * w + x)
            }
        }
        let clusters = Self.kMeans(border.map { (lab[$0 * 3], lab[$0 * 3 + 1], lab[$0 * 3 + 2]) }, k: clusterCount)
            .filter { $0.weight >= 0.08 }
        guard !clusters.isEmpty else { return nil }

        var mask = [Bool](repeating: false, count: n)
        for i in 0..<n {
            let L = lab[i * 3], A = lab[i * 3 + 1], B = lab[i * 3 + 2]
            var isBackground = false
            for c in clusters {
                let dl = (L - c.mean.0) * lightnessWeight
                let da = A - c.mean.1
                let db = B - c.mean.2
                let de = (dl * dl + da * da + db * db).squareRoot()
                if de < minDeltaE { isBackground = true; break }
                let zl = dl / c.sigma.0, za = da / c.sigma.1, zb = db / c.sigma.2
                if (zl * zl + za * za + zb * zb).squareRoot() < sigmaThreshold { isBackground = true; break }
            }
            mask[i] = !isBackground
        }

        // Clean-up: open (drop speckle) then close (fill stud highlights / seams).
        mask = Self.dilate(Self.erode(mask, w, h), w, h)
        mask = Self.erode(Self.dilate(mask, w, h), w, h)

        let fgCount = mask.reduce(0) { $0 + ($1 ? 1 : 0) }
        let fgFraction = Double(fgCount) / Double(n)

        // Connected components (8-connectivity).
        var label = [Int32](repeating: -1, count: n)
        var components: [Component] = []
        let minArea = max(30, Int(Double(n) * 0.0005))
        var stack: [Int] = []
        var next: Int32 = 0
        for start in 0..<n where mask[start] && label[start] < 0 {
            var pixels: [Int] = []
            stack.removeAll(keepingCapacity: true)
            stack.append(start)
            label[start] = next
            while let p = stack.popLast() {
                pixels.append(p)
                let px = p % w, py = p / w
                for dy in -1...1 {
                    for dx in -1...1 where dx != 0 || dy != 0 {
                        let nx = px + dx, ny = py + dy
                        guard nx >= 0, ny >= 0, nx < w, ny < h else { continue }
                        let q = ny * w + nx
                        if mask[q] && label[q] < 0 {
                            label[q] = next
                            stack.append(q)
                        }
                    }
                }
            }
            next += 1
            guard pixels.count >= minArea, Double(pixels.count) < Double(n) * 0.5 else { continue }
            components.append(Self.describe(pixels, w: w, h: h, sx: sx, sy: sy, fullW: fullW, fullH: fullH))
        }

        let reliable = fgFraction < 0.6
        return Result(width: w, height: h, scale: scale, rgb: rgb, mask: mask, components: components,
                      foregroundFraction: fgFraction, isReliable: reliable)
    }

    // MARK: - Helpers

    private static func describe(_ pixels: [Int], w: Int, h: Int, sx: Double, sy: Double,
                                 fullW: Int, fullH: Int) -> Component {
        var minX = Int.max, minY = Int.max, maxX = Int.min, maxY = Int.min
        var mx = 0.0, my = 0.0
        for p in pixels {
            let x = p % w, y = p / w
            minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            mx += Double(x) * sx; my += Double(y) * sy
        }
        let count = Double(pixels.count)
        mx /= count; my /= count
        var cxx = 0.0, cyy = 0.0, cxy = 0.0
        for p in pixels {
            let dx = Double(p % w) * sx - mx, dy = Double(p / w) * sy - my
            cxx += dx * dx; cyy += dy * dy; cxy += dx * dy
        }
        let theta = 0.5 * atan2(2 * cxy, cxx - cyy)
        let ux = cos(theta), uy = sin(theta)
        var lo1 = Double.greatestFiniteMagnitude, hi1 = -Double.greatestFiniteMagnitude
        var lo2 = Double.greatestFiniteMagnitude, hi2 = -Double.greatestFiniteMagnitude
        for p in pixels {
            let dx = Double(p % w) * sx - mx, dy = Double(p / w) * sy - my
            let a = dx * ux + dy * uy, b = -dx * uy + dy * ux
            lo1 = min(lo1, a); hi1 = max(hi1, a); lo2 = min(lo2, b); hi2 = max(hi2, b)
        }
        let e1 = hi1 - lo1 + sx, e2 = hi2 - lo2 + sy
        let length = max(e1, e2), width = max(1, min(e1, e2))
        let rectangularity = min(1, count * sx * sy / max(1, length * width))

        let box = CGRect(
            x: Double(minX) * sx, y: Double(minY) * sy,
            width: Double(maxX - minX + 1) * sx, height: Double(maxY - minY + 1) * sy
        ).intersection(CGRect(x: 0, y: 0, width: fullW, height: fullH))
        let norm = CGRect(
            x: box.minX / CGFloat(fullW), y: 1 - box.maxY / CGFloat(fullH),
            width: box.width / CGFloat(fullW), height: box.height / CGFloat(fullH)
        )
        let touches = minX == 0 || minY == 0 || maxX == w - 1 || maxY == h - 1
        return Component(pixelBox: box, normalizedBox: norm, pixelIndices: pixels,
                         orientedLength: length, orientedWidth: width,
                         rectangularity: rectangularity, touchesBorder: touches)
    }

    struct Cluster {
        var mean: (Double, Double, Double)
        var sigma: (Double, Double, Double)
        var weight: Double
    }

    static func kMeans(_ points: [(Double, Double, Double)], k: Int, iterations: Int = 8) -> [Cluster] {
        guard !points.isEmpty else { return [] }
        let sortedByL = points.sorted { $0.0 < $1.0 }
        var centers: [(Double, Double, Double)] = (0..<k).map { i in
            sortedByL[min(sortedByL.count - 1, Int((Double(i) + 0.5) / Double(k) * Double(sortedByL.count)))]
        }
        var assign = [Int](repeating: 0, count: points.count)
        for _ in 0..<iterations {
            for (i, p) in points.enumerated() {
                var best = 0, bestD = Double.greatestFiniteMagnitude
                for (j, c) in centers.enumerated() {
                    let d = (p.0 - c.0) * (p.0 - c.0) + (p.1 - c.1) * (p.1 - c.1) + (p.2 - c.2) * (p.2 - c.2)
                    if d < bestD { bestD = d; best = j }
                }
                assign[i] = best
            }
            var sums = [(Double, Double, Double, Int)](repeating: (0, 0, 0, 0), count: k)
            for (i, p) in points.enumerated() {
                let a = assign[i]
                sums[a] = (sums[a].0 + p.0, sums[a].1 + p.1, sums[a].2 + p.2, sums[a].3 + 1)
            }
            for j in 0..<k where sums[j].3 > 0 {
                let c = Double(sums[j].3)
                centers[j] = (sums[j].0 / c, sums[j].1 / c, sums[j].2 / c)
            }
        }
        var out: [Cluster] = []
        for j in 0..<k {
            var c = 0.0, vl = 0.0, va = 0.0, vb = 0.0
            for (i, p) in points.enumerated() where assign[i] == j {
                c += 1
                vl += (p.0 - centers[j].0) * (p.0 - centers[j].0)
                va += (p.1 - centers[j].1) * (p.1 - centers[j].1)
                vb += (p.2 - centers[j].2) * (p.2 - centers[j].2)
            }
            guard c > 0 else { continue }
            // Floors keep a perfectly flat background from producing a zero spread.
            out.append(Cluster(
                mean: centers[j],
                sigma: (max(2.0, (vl / c).squareRoot() * 0.5), max(1.5, (va / c).squareRoot()), max(1.5, (vb / c).squareRoot())),
                weight: c / Double(points.count)
            ))
        }
        return out
    }

    static func erode(_ m: [Bool], _ w: Int, _ h: Int) -> [Bool] {
        var out = m
        for y in 0..<h {
            for x in 0..<w where m[y * w + x] {
                var keep = true
                outer: for dy in -1...1 {
                    for dx in -1...1 {
                        let nx = x + dx, ny = y + dy
                        if nx < 0 || ny < 0 || nx >= w || ny >= h { continue }
                        if !m[ny * w + nx] { keep = false; break outer }
                    }
                }
                out[y * w + x] = keep
            }
        }
        return out
    }

    static func dilate(_ m: [Bool], _ w: Int, _ h: Int) -> [Bool] {
        var out = m
        for y in 0..<h {
            for x in 0..<w where !m[y * w + x] {
                var hit = false
                outer: for dy in -1...1 {
                    for dx in -1...1 {
                        let nx = x + dx, ny = y + dy
                        if nx < 0 || ny < 0 || nx >= w || ny >= h { continue }
                        if m[ny * w + nx] { hit = true; break outer }
                    }
                }
                out[y * w + x] = hit
            }
        }
        return out
    }
}
