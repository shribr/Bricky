import UIKit

/// Assisted-mode refinement for the pile scanner: each detected brick is cropped
/// and sent to a real part recognizer (Brickognize `predict/parts`), and a
/// confident catalog match replaces the heuristic part guess.
///
/// Why: the offline pipeline infers part identity only from a blob's outline
/// (aspect ratio + rough stud count), which can't separate parts that share a
/// footprint (brick vs slope vs round vs technic) or tell a 1×2 from a 2×4 seen
/// from an unknown distance. Color stays local — Brickognize's part endpoint
/// doesn't return a color, and local color uses the brick's own pixels.
///
/// Only runs when the user picked the Assisted scanner mode (cloud allowed).
struct AssistedBrickRefiner {
    /// Same abstraction the Scan One Brick flow uses (`PartIdentifying`), so
    /// tests inject a stub and never hit the real Brickognize API.
    let identifier: PartIdentifying
    /// Minimum Brickognize score to override the local part guess.
    var minScore: Double = 0.5
    /// Cap on crops per capture (the service rate-limits to ~1 request/second).
    var maxCrops: Int = 8
    /// Padding around each crop, as a fraction of the box size.
    var padding: CGFloat = 0.15

    func refine(
        _ objects: [ObjectRecognitionService.DetectedObject],
        in image: UIImage
    ) async -> [ObjectRecognitionService.DetectedObject] {
        guard let cg = image.cgImage else { return objects }
        let order = objects.indices.sorted { objects[$0].confidence > objects[$1].confidence }
        var result = objects
        for index in order.prefix(maxCrops) {
            let object = objects[index]
            guard let crop = Self.crop(cg, normalizedBox: object.boundingBox, padding: padding) else { continue }
            guard let candidates = try? await identifier.identifyPart(image: UIImage(cgImage: crop), maxResults: 3),
                  let best = candidates.first(where: { $0.isCatalogMatch && $0.prediction.score >= minScore }),
                  let partNumber = best.matchedPartNumber
            else { continue }
            result[index] = ObjectRecognitionService.DetectedObject(
                label: best.matchedName ?? object.label,
                confidence: max(object.confidence, Float(best.prediction.score)),
                boundingBox: object.boundingBox,
                dominantColor: object.dominantColor,
                estimatedCategory: best.matchedCategory ?? object.estimatedCategory,
                estimatedDimensions: best.matchedDimensions ?? object.estimatedDimensions,
                partNumber: partNumber,
                source: "brickognize",
                contourPoints: object.contourPoints,
                shapeConfidence: Float(best.prediction.score),
                colorConfidence: object.colorConfidence
            )
        }
        return result
    }

    /// Crop a Vision-normalized box (bottom-left origin) out of a CGImage.
    static func crop(_ cg: CGImage, normalizedBox box: CGRect, padding: CGFloat) -> CGImage? {
        let w = CGFloat(cg.width), h = CGFloat(cg.height)
        var rect = CGRect(x: box.minX * w, y: (1 - box.maxY) * h, width: box.width * w, height: box.height * h)
        rect = rect.insetBy(dx: -rect.width * padding, dy: -rect.height * padding)
            .intersection(CGRect(x: 0, y: 0, width: w, height: h)).integral
        guard rect.width >= 8, rect.height >= 8 else { return nil }
        return cg.cropping(to: rect)
    }
}
