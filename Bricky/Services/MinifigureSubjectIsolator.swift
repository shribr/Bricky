import CoreGraphics
import CoreImage
import Foundation
import Vision

/// Cuts the minifigure out of a scan photo and places it, tightly cropped, on
/// a plain white background.
///
/// Why: the CLIP index and catalog reference images are product shots on pure
/// white. Real scans have tables, carpets, hands and watermarks around the
/// figure, which (a) push CLIP embeddings away from the catalog domain and
/// (b) pollute color evidence (a tan wooden table reads as "red"). Removing
/// the background before any matching closes most of that gap.
///
/// Strategy:
/// 1. Vision foreground instance mask (iOS 17+, on-device). Precise.
/// 2. Fallback when Vision is unavailable or finds nothing: background-color
///    subtraction from the image border, keeping the largest central blob.
/// 3. If both fail, returns nil and callers use the original image.
enum MinifigureSubjectIsolator {

    struct Result {
        /// Figure composited on white, cropped to the figure with a margin and
        /// padded to a square (matches catalog framing).
        let image: CGImage
        /// Same crop with the background fully transparent (alpha = mask).
        /// Use this for color analysis so the white fill isn't counted as
        /// "white" evidence — a white figure is told apart from the fill by
        /// the mask, which was computed against the original background.
        let cutout: CGImage
        /// Which method produced the mask (for debug logs).
        let method: String
        /// Fraction of the source image the figure occupies (0–1).
        let coverage: Double
    }

    /// Margin around the figure, as a fraction of its larger side.
    static let margin: CGFloat = 0.06

    static func isolate(_ cgImage: CGImage) -> Result? {
        if let result = isolateWithVision(cgImage) { return result }
        return isolateByBackgroundSubtraction(cgImage)
    }

    // MARK: - Vision foreground mask

    private static func isolateWithVision(_ cgImage: CGImage) -> Result? {
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do {
            try handler.perform([request])
        } catch {
            return nil
        }
        guard let observation = request.results?.first,
              !observation.allInstances.isEmpty,
              let maskBuffer = try? observation.generateScaledMaskForImage(
                forInstances: observation.allInstances, from: handler)
        else { return nil }

        let mask = CIImage(cvPixelBuffer: maskBuffer)
        let source = CIImage(cgImage: cgImage)
        return composite(source: source, mask: mask, sourceSize: CGSize(width: cgImage.width, height: cgImage.height), method: "vision")
    }

    // MARK: - Background subtraction fallback

    /// Estimates the background color from the image border and masks out
    /// pixels close to it. Works for the common case of a figure on a table
    /// or sheet of fairly uniform color.
    static func isolateByBackgroundSubtraction(_ cgImage: CGImage) -> Result? {
        let size = 160
        let bytesPerRow = size * 4
        var pixels = [UInt8](repeating: 0, count: size * size * 4)
        guard let ctx = CGContext(
            data: &pixels, width: size, height: size, bitsPerComponent: 8,
            bytesPerRow: bytesPerRow, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .medium
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: size, height: size))

        // Work in CIE Lab. A pale figure on a pale table differs mainly in
        // chroma (wood is warm, plastic white/gray is neutral), while shadows
        // differ mainly in lightness. Down-weighting L keeps shadows out and
        // lets white/gray figures separate from light backgrounds.
        var lab = [(Double, Double, Double)](repeating: (0, 0, 0), count: size * size)
        for y in 0..<size {
            for x in 0..<size {
                let o = y * bytesPerRow + x * 4
                lab[y * size + x] = toLab(pixels[o], pixels[o + 1], pixels[o + 2])
            }
        }

        // Border samples (outer 6% ring) model the background.
        let ring = max(2, size * 6 / 100)
        var border: [(Double, Double, Double)] = []
        for y in 0..<size {
            for x in 0..<size where x < ring || x >= size - ring || y < ring || y >= size - ring {
                border.append(lab[y * size + x])
            }
        }
        guard !border.isEmpty else { return nil }
        func median(_ v: [Double]) -> Double { let s = v.sorted(); return s[s.count / 2] }
        let bg = (median(border.map(\.0)), median(border.map(\.1)), median(border.map(\.2)))
        func dist(_ c: (Double, Double, Double)) -> Double {
            let dl = (c.0 - bg.0) * 0.35, da = c.1 - bg.1, db = c.2 - bg.2
            return (dl * dl + da * da + db * db).squareRoot()
        }
        let borderDists = border.map(dist).sorted()
        // Just above the 95th-percentile border variation, so wood grain and
        // lighting gradients stay background.
        let threshold = max(9, borderDists[borderDists.count * 95 / 100] * 1.25)

        var fg = [Bool](repeating: false, count: size * size)
        for i in 0..<(size * size) {
            let c = lab[i]
            // Very dark pixels (black plastic) are foreground even if hue-less;
            // very bright neutral pixels (white plastic, specular) too, when the
            // background itself isn't near-white.
            let darkPlastic = c.0 < 22 && bg.0 > 40
            let brightNeutral = c.0 > 80 && abs(c.1) < 6 && abs(c.2) < 9 && (abs(bg.1) > 4 || abs(bg.2) > 8)
            fg[i] = dist(c) > threshold || darkPlastic || brightNeutral
        }

        // Connected components.
        struct Blob { var count = 0; var minX: Int; var minY: Int; var maxX = 0; var maxY = 0; var touchesCentre = false }
        var label = [Int](repeating: 0, count: size * size)
        var blobs: [Int: Blob] = [:]
        var nextId = 1
        for start in 0..<(size * size) where fg[start] && label[start] == 0 {
            var stack = [start]
            label[start] = nextId
            var b = Blob(minX: size, minY: size)
            while let i = stack.popLast() {
                b.count += 1
                let x = i % size, y = i / size
                b.minX = min(b.minX, x); b.maxX = max(b.maxX, x); b.minY = min(b.minY, y); b.maxY = max(b.maxY, y)
                if abs(x - size / 2) < size / 4 && abs(y - size / 2) < size / 4 { b.touchesCentre = true }
                for (nx, ny) in [(x + 1, y), (x - 1, y), (x, y + 1), (x, y - 1)]
                where nx >= 0 && ny >= 0 && nx < size && ny < size {
                    let j = ny * size + nx
                    if fg[j] && label[j] == 0 { label[j] = nextId; stack.append(j) }
                }
            }
            blobs[nextId] = b
            nextId += 1
        }
        // Main blob: the biggest one reaching the centre of the frame (the
        // figure the user aimed at), else the biggest overall.
        guard let mainId = blobs.max(by: { a, b in
            let sa = a.value.touchesCentre ? a.value.count * 2 : a.value.count
            let sb = b.value.touchesCentre ? b.value.count * 2 : b.value.count
            return sa < sb
        })?.key, let main = blobs[mainId] else { return nil }

        // A figure often splits into pieces (white torso vs black arms). Keep
        // every non-trivial blob that overlaps the main blob's region.
        let padX = (main.maxX - main.minX) / 4 + 2, padY = (main.maxY - main.minY) / 6 + 2
        let region = (minX: main.minX - padX, minY: main.minY - padY, maxX: main.maxX + padX, maxY: main.maxY + padY)
        var keep: Set<Int> = [mainId]
        var bounds = (minX: main.minX, minY: main.minY, maxX: main.maxX, maxY: main.maxY)
        var kept = main.count
        for (id, b) in blobs where id != mainId && b.count >= max(6, size * size / 1500) {
            if b.maxX >= region.minX && b.minX <= region.maxX && b.maxY >= region.minY && b.minY <= region.maxY {
                keep.insert(id)
                kept += b.count
                bounds = (min(bounds.minX, b.minX), min(bounds.minY, b.minY), max(bounds.maxX, b.maxX), max(bounds.maxY, b.maxY))
            }
        }
        let areaFraction = Double(kept) / Double(size * size)
        // Reject masks that are noise or that swallowed the whole frame.
        guard areaFraction > 0.02, areaFraction < 0.85 else { return nil }

        var maskBytes = [UInt8](repeating: 0, count: size * size)
        for i in 0..<(size * size) where keep.contains(label[i]) { maskBytes[i] = 255 }
        // Close interior holes (prints, specular highlights): a pixel inside
        // the bounds is figure if mask pixels bracket it both horizontally and
        // vertically. Gaps between legs/arms stay open in at least one axis.
        var rowSpan = [(Int, Int)](repeating: (-1, -1), count: size)
        var colSpan = [(Int, Int)](repeating: (-1, -1), count: size)
        for y in bounds.minY...bounds.maxY {
            for x in bounds.minX...bounds.maxX where maskBytes[y * size + x] == 255 {
                if rowSpan[y].0 < 0 { rowSpan[y].0 = x }
                rowSpan[y].1 = x
                if colSpan[x].0 < 0 { colSpan[x].0 = y }
                colSpan[x].1 = y
            }
        }
        var filled = maskBytes
        for y in bounds.minY...bounds.maxY {
            for x in bounds.minX...bounds.maxX where maskBytes[y * size + x] == 0 {
                let inRow = rowSpan[y].0 >= 0 && x > rowSpan[y].0 && x < rowSpan[y].1
                let inCol = colSpan[x].0 >= 0 && y > colSpan[x].0 && y < colSpan[x].1
                if inRow && inCol { filled[y * size + x] = 255 }
            }
        }
        maskBytes = filled
        guard let provider = CGDataProvider(data: Data(maskBytes) as CFData),
              let maskCG = CGImage(
                width: size, height: size, bitsPerComponent: 8, bitsPerPixel: 8,
                bytesPerRow: size, space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.none.rawValue),
                provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
        else { return nil }

        // CGImage rows run top-down; CIImage's origin is bottom-left, and both
        // the source and the mask are converted the same way, so they line up.
        let sourceSize = CGSize(width: cgImage.width, height: cgImage.height)
        let mask = CIImage(cgImage: maskCG)
            .transformed(by: CGAffineTransform(
                scaleX: sourceSize.width / CGFloat(size), y: sourceSize.height / CGFloat(size)))
            .applyingGaussianBlur(sigma: 1.5)
            .cropped(to: CGRect(origin: .zero, size: sourceSize))
        return composite(source: CIImage(cgImage: cgImage), mask: mask, sourceSize: sourceSize, method: "background-subtraction")
    }

    /// sRGB (0–255) → CIE Lab (D65).
    private static func toLab(_ r8: UInt8, _ g8: UInt8, _ b8: UInt8) -> (Double, Double, Double) {
        func lin(_ v: UInt8) -> Double {
            let c = Double(v) / 255
            return c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        let r = lin(r8), g = lin(g8), b = lin(b8)
        let x = (0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047
        let y = 0.2126 * r + 0.7152 * g + 0.0722 * b
        let z = (0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883
        func f(_ t: Double) -> Double { t > 0.008856 ? cbrt(t) : 7.787 * t + 16.0 / 116 }
        let fx = f(x), fy = f(y), fz = f(z)
        return (116 * fy - 16, 500 * (fx - fy), 200 * (fy - fz))
    }

    // MARK: - Compositing

    private static let ciContext = CIContext(options: [.useSoftwareRenderer: false])

    /// Composites `source` over white using `mask`, then crops to the mask's
    /// bounding box plus a margin, padded to the source aspect of catalog
    /// shots (portrait-ish, centred).
    private static func composite(source: CIImage, mask: CIImage, sourceSize: CGSize, method: String) -> Result? {
        let white = CIImage(color: .white).cropped(to: source.extent)
        guard let blend = CIFilter(name: "CIBlendWithMask", parameters: [
            kCIInputImageKey: source,
            kCIInputBackgroundImageKey: white,
            kCIInputMaskImageKey: mask
        ])?.outputImage else { return nil }

        guard let bbox = maskBoundingBox(mask, extent: source.extent) else { return nil }
        let coverage = Double(bbox.width * bbox.height) / Double(sourceSize.width * sourceSize.height)
        guard coverage > 0.005 else { return nil }

        let pad = max(bbox.width, bbox.height) * margin
        let crop = bbox.insetBy(dx: -pad, dy: -pad).intersection(source.extent)
        let clear = CIImage(color: .clear).cropped(to: source.extent)
        guard crop.width > 16, crop.height > 16,
              let out = ciContext.createCGImage(
                blend.composited(over: CIImage(color: .white)).cropped(to: squared(crop)),
                from: squared(crop)),
              let cutoutCI = CIFilter(name: "CIBlendWithMask", parameters: [
                kCIInputImageKey: source,
                kCIInputBackgroundImageKey: clear,
                kCIInputMaskImageKey: mask
              ])?.outputImage,
              let cutout = ciContext.createCGImage(cutoutCI.cropped(to: crop), from: crop)
        else { return nil }
        return Result(image: out, cutout: cutout, method: method, coverage: coverage)
    }

    /// Square of side max(w, h) centred on `rect`. CLIP centre-crops its
    /// input to a square, so a tall figure must be padded (catalog shots are
    /// square with the whole figure visible) or its head and legs get cut.
    private static func squared(_ rect: CGRect) -> CGRect {
        let side = max(rect.width, rect.height)
        return CGRect(x: rect.midX - side / 2, y: rect.midY - side / 2, width: side, height: side).integral
    }

    /// Bounding box (in CIImage coordinates) of mask pixels above 50%.
    private static func maskBoundingBox(_ mask: CIImage, extent: CGRect) -> CGRect? {
        let w = 128, h = 128
        let scaled = mask.transformed(by: CGAffineTransform(
            scaleX: CGFloat(w) / extent.width, y: CGFloat(h) / extent.height))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        ciContext.render(
            scaled, toBitmap: &bytes, rowBytes: w * 4,
            bounds: CGRect(x: 0, y: 0, width: w, height: h),
            format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w where bytes[(y * w + x) * 4] > 127 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        // render(toBitmap:) writes rows top-down, CIImage y runs bottom-up.
        let sx = extent.width / CGFloat(w), sy = extent.height / CGFloat(h)
        return CGRect(
            x: CGFloat(minX) * sx,
            y: CGFloat(h - 1 - maxY) * sy,
            width: CGFloat(maxX - minX + 1) * sx,
            height: CGFloat(maxY - minY + 1) * sy)
    }
}
