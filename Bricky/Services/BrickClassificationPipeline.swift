import Vision
import UIKit
import CoreImage
import Accelerate

/// Offline brick classification pipeline using Vision framework with
/// multi-stage detection: object proposals → shape analysis → stud detection →
/// color classification → piece matching.
/// No CoreML model file needed — uses Vision built-in detectors + heuristic classifiers.
final class BrickClassificationPipeline {

    struct BrickDetection: Identifiable {
        let id = UUID()
        let boundingBox: CGRect       // normalized coordinates (0-1)
        let pixelRect: CGRect          // pixel coordinates in source image
        let partNumber: String
        let name: String
        let category: PieceCategory
        let color: LegoColor
        let dimensions: PieceDimensions
        let confidence: Float
        /// Separate confidence in the piece's SHAPE (geometry / studs / catalog
        /// dimensional match) vs its COLOR (agreement of sampled pixels on the
        /// dominant color). Defaulted so lightweight construction sites can omit.
        var shapeConfidence: Float = 0.5
        var colorConfidence: Float = 0.5
        let colorHistogram: [LegoColor: Float]
        /// Normalized contour points (0-1, Vision coords) tracing the brick perimeter.
        var contourPoints: [CGPoint]?
    }

    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let catalog = LegoPartsCatalog.shared
    private let processingQueue = DispatchQueue(label: AppConfig.pipelineQueue, qos: .userInitiated)

    /// Use border-modelled foreground segmentation for still-image detection
    /// (falls back to the Vision rectangle/contour proposals when the border
    /// model is unreliable). Off only for A/B benchmarking against the legacy path.
    var useForegroundSegmentation = true

    /// Which proposal path the most recent `detectBricks` call took
    /// ("segmentation" or "vision"). Diagnostics for the benchmark.
    private(set) var lastStillImagePath = "vision"

    /// Let the contour-based stud grid drive footprint for segmented blobs.
    /// A/B switch for the benchmark.
    var useStudPatternForBlobs = true

    // MARK: - Public API

    /// Full pipeline: detect all bricks in a still image
    func detectBricks(in image: UIImage, completion: @escaping ([BrickDetection]) -> Void) {
        guard let cgImage = image.cgImage else {
            completion([])
            return
        }

        processingQueue.async { [weak self] in
            guard let self else {
                completion([])
                return
            }

            let imageSize = CGSize(width: cgImage.width, height: cgImage.height)
            var allDetections: [BrickDetection] = []

            // Estimate a global gray-world illuminant once, then apply it to
            // every crop so a colored light cast doesn't shift classified colors.
            let gains = IlluminationNormalizer.estimateGrayWorldGains(from: cgImage)

            // Preferred path: model the surface from the image border, and treat
            // each foreground blob as one brick. Its color comes from the blob's
            // own pixels (never the table inside its bounding box).
            if self.useForegroundSegmentation,
               let segmentation = BrickForegroundSegmenter().segment(cgImage, gains: gains),
               segmentation.isReliable {
                // Trust a reliable surface model even when it finds nothing: the
                // Vision fallback on a plain surface returned dozens of texture
                // boxes (31 false positives on one gray-desk benchmark image).
                let detections = segmentation.components.compactMap {
                    self.classifyComponent($0, in: segmentation, cgImage: cgImage, imageSize: imageSize)
                }
                self.lastStillImagePath = "segmentation"
                completion(self.nonMaximumSuppression(detections, iouThreshold: 0.5))
                return
            }
            self.lastStillImagePath = "vision"

            let backgroundFamily = self.estimateBackgroundFamily(in: cgImage, gains: gains)

            // Stage 1: Object proposals via rectangle + contour detection
            let (proposals, contourPaths) = self.generateObjectProposals(cgImage: cgImage)

            // Stage 2: For each proposal, classify
            for proposal in proposals {
                if let detection = self.classifyRegion(
                    cgImage: cgImage,
                    boundingBox: proposal,
                    imageSize: imageSize,
                    gains: gains,
                    backgroundFamily: backgroundFamily
                ) {
                    allDetections.append(detection)
                }
            }

            // Stage 3: If few detections, group foreground grid cells into
            // regions. Never treat individual cells as pieces.
            if allDetections.count < 15 {
                let gridDetections = self.gridBasedDetection(
                    cgImage: cgImage,
                    imageSize: imageSize,
                    gains: gains,
                    backgroundFamily: backgroundFamily
                )
                allDetections.append(contentsOf: gridDetections)
            }

            // Stage 4: Deduplicate overlapping detections
            var deduped = self.nonMaximumSuppression(allDetections, iouThreshold: 0.5)
            self.assignContours(to: &deduped, contourPaths: contourPaths)

            completion(deduped)
        }
    }

    /// Lightweight frame analysis for live preview (runs on every Nth frame)
    func analyzeFrame(_ pixelBuffer: CVPixelBuffer) -> [BrickDetection] {
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        let width = CGFloat(CVPixelBufferGetWidth(pixelBuffer))
        let height = CGFloat(CVPixelBufferGetHeight(pixelBuffer))
        let imageSize = CGSize(width: width, height: height)

        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else {
            return []
        }

        // Per-frame gray-world illuminant estimate, applied to every crop below.
        let gains = IlluminationNormalizer.estimateGrayWorldGains(from: cgImage)
        let backgroundFamily = estimateBackgroundFamily(in: cgImage, gains: gains)

        // Lightweight: rectangles + contours for live preview
        let handler = VNImageRequestHandler(cvPixelBuffer: pixelBuffer, orientation: .up)

        let rectRequest = VNDetectRectanglesRequest()
        rectRequest.minimumAspectRatio = 0.05
        rectRequest.maximumAspectRatio = 1.0
        rectRequest.minimumSize = 0.015
        rectRequest.maximumObservations = 30
        rectRequest.minimumConfidence = 0.15

        let contourRequest = VNDetectContoursRequest()
        contourRequest.maximumImageDimension = 512
        contourRequest.contrastAdjustment = 2.0

        guard (try? handler.perform([rectRequest, contourRequest])) != nil else { return [] }

        var proposals: [CGRect] = []
        var contourPaths: [(box: CGRect, points: [CGPoint])] = []
        if let rects = rectRequest.results {
            proposals.append(contentsOf: rects.map(\.boundingBox))
        }
        if let contours = contourRequest.results?.first {
            contourPaths = extractContourPaths(from: contours, maxContours: 20)
            proposals.append(contentsOf: contourPaths.map(\.box))
        }

        // Filter by reasonable size
        let validProposals = proposals.filter { box in
            box.width > 0.01 && box.height > 0.01 &&
            box.width < 0.7 && box.height < 0.7
        }

        var detections: [BrickDetection] = []
        for box in validProposals.prefix(25) {
            if let detection = classifyRegion(
                cgImage: cgImage,
                boundingBox: box,
                imageSize: imageSize,
                gains: gains,
                backgroundFamily: backgroundFamily
            ) {
                detections.append(detection)
            }
        }
        var deduped = nonMaximumSuppression(detections, iouThreshold: 0.45)
        assignContours(to: &deduped, contourPaths: contourPaths)
        return deduped
    }

    // MARK: - Stage 1: Object Proposals

    private func generateObjectProposals(cgImage: CGImage) -> (proposals: [CGRect], contourPaths: [(box: CGRect, points: [CGPoint])]) {
        let handler = VNImageRequestHandler(cgImage: cgImage, orientation: .up)
        var proposals: [CGRect] = []
        var contourPaths: [(box: CGRect, points: [CGPoint])] = []

        // Rectangle detection
        let rectRequest = VNDetectRectanglesRequest()
        rectRequest.minimumAspectRatio = 0.05
        rectRequest.maximumAspectRatio = 1.0
        rectRequest.minimumSize = 0.008
        rectRequest.maximumObservations = 100
        rectRequest.minimumConfidence = 0.1

        // Contour detection
        let contourRequest = VNDetectContoursRequest()
        contourRequest.maximumImageDimension = 1024
        contourRequest.contrastAdjustment = 2.0

        // Saliency detection
        let saliencyRequest = VNGenerateObjectnessBasedSaliencyImageRequest()

        // Perform each request on its own: one failing request (e.g. the neural
        // saliency model when its Espresso context can't be created) must not
        // throw away the results of the others.
        if (try? handler.perform([rectRequest])) != nil, let rects = rectRequest.results {
            proposals.append(contentsOf: rects.map(\.boundingBox))
        }
        if (try? handler.perform([contourRequest])) != nil, let contours = contourRequest.results?.first {
            contourPaths = extractContourPaths(from: contours, maxContours: 60)
            proposals.append(contentsOf: contourPaths.map(\.box))
        }
        if (try? handler.perform([saliencyRequest])) != nil,
           let salientObjects = saliencyRequest.results?.first?.salientObjects {
            proposals.append(contentsOf: salientObjects.map(\.boundingBox))
        }

        // Filter proposals by reasonable size
        let filtered = proposals.filter { box in
            box.width > 0.005 && box.height > 0.005 &&
            box.width < 0.85 && box.height < 0.85
        }
        return (proposals: filtered, contourPaths: contourPaths)
    }

    private func extractBoundingBoxes(from contourObservation: VNContoursObservation, maxContours: Int) -> [CGRect] {
        var boxes: [CGRect] = []
        let contourCount = contourObservation.contourCount

        for i in 0..<min(contourCount, maxContours) {
            guard let contour = try? contourObservation.contour(at: i) else { continue }
            let points = contour.normalizedPoints
            guard points.count > 4 && points.count < 800 else { continue }

            let xs = points.map(\.x)
            let ys = points.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(),
                  let minY = ys.min(), let maxY = ys.max() else { continue }

            let width = maxX - minX
            let height = maxY - minY
            guard width > 0.008 && height > 0.008 && width < 0.6 && height < 0.6 else { continue }

            boxes.append(CGRect(x: CGFloat(minX), y: CGFloat(minY),
                                width: CGFloat(width), height: CGFloat(height)))
        }
        return boxes
    }

    /// Extract contour paths as arrays of normalized CGPoints alongside their bounding boxes.
    private func extractContourPaths(from contourObservation: VNContoursObservation, maxContours: Int) -> [(box: CGRect, points: [CGPoint])] {
        var results: [(box: CGRect, points: [CGPoint])] = []
        let contourCount = contourObservation.contourCount

        for i in 0..<min(contourCount, maxContours) {
            guard let contour = try? contourObservation.contour(at: i) else { continue }
            let rawPoints = contour.normalizedPoints
            guard rawPoints.count > 4 && rawPoints.count < 800 else { continue }

            let xs = rawPoints.map(\.x)
            let ys = rawPoints.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(),
                  let minY = ys.min(), let maxY = ys.max() else { continue }

            let width = maxX - minX
            let height = maxY - minY
            guard width > 0.008 && height > 0.008 && width < 0.6 && height < 0.6 else { continue }

            let box = CGRect(x: CGFloat(minX), y: CGFloat(minY),
                             width: CGFloat(width), height: CGFloat(height))
            // Simplify contour to reduce point count for rendering
            let simplified = simplifyContour(rawPoints.map { CGPoint(x: CGFloat($0.x), y: CGFloat($0.y)) },
                                             tolerance: 0.002)
            results.append((box: box, points: simplified))
        }
        return results
    }

    /// Assign the best-matching contour path to each detection based on bounding box IoU.
    private func assignContours(to detections: inout [BrickDetection],
                                contourPaths: [(box: CGRect, points: [CGPoint])]) {
        for i in detections.indices {
            let detBox = detections[i].boundingBox
            var bestIoU: CGFloat = 0
            var bestContour: [CGPoint]?
            for cp in contourPaths {
                let iou = Self.computeIoU(detBox, cp.box)
                if iou > bestIoU {
                    bestIoU = iou
                    bestContour = cp.points
                }
            }
            // Require a reasonable overlap to associate the contour
            if bestIoU > 0.25 {
                detections[i].contourPoints = bestContour
            }
        }
    }

    /// Ramer-Douglas-Peucker simplification to reduce contour point count.
    private func simplifyContour(_ points: [CGPoint], tolerance: CGFloat) -> [CGPoint] {
        guard points.count > 2 else { return points }
        var dmax: CGFloat = 0
        var index = 0
        let end = points.count - 1
        let lineStart = points[0]
        let lineEnd = points[end]

        for i in 1..<end {
            let d = perpendicularDistance(points[i], lineStart: lineStart, lineEnd: lineEnd)
            if d > dmax {
                index = i
                dmax = d
            }
        }

        if dmax > tolerance {
            let left = simplifyContour(Array(points[0...index]), tolerance: tolerance)
            let right = simplifyContour(Array(points[index...end]), tolerance: tolerance)
            return Array(left.dropLast()) + right
        } else {
            return [lineStart, lineEnd]
        }
    }

    private func perpendicularDistance(_ point: CGPoint, lineStart: CGPoint, lineEnd: CGPoint) -> CGFloat {
        let dx = lineEnd.x - lineStart.x
        let dy = lineEnd.y - lineStart.y
        let lengthSq = dx * dx + dy * dy
        if lengthSq == 0 { return hypot(point.x - lineStart.x, point.y - lineStart.y) }
        let num = abs(dy * point.x - dx * point.y + lineEnd.x * lineStart.y - lineEnd.y * lineStart.x)
        return num / sqrt(lengthSq)
    }

    private static func computeIoU(_ a: CGRect, _ b: CGRect) -> CGFloat {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let unionArea = a.width * a.height + b.width * b.height - intersectionArea
        return unionArea > 0 ? intersectionArea / unionArea : 0
    }

    // MARK: - Stage 2: Region Classification

    func classifyRegion(
        cgImage: CGImage,
        boundingBox: CGRect,
        imageSize: CGSize,
        gains: WhiteBalanceGains = .identity,
        backgroundFamily: ColorFamily? = nil
    ) -> BrickDetection? {
        // Extract the region from the image
        let pixelRect = CGRect(
            x: boundingBox.origin.x * imageSize.width,
            y: (1 - boundingBox.origin.y - boundingBox.height) * imageSize.height,
            width: boundingBox.width * imageSize.width,
            height: boundingBox.height * imageSize.height
        ).intersection(CGRect(origin: .zero, size: imageSize))

        guard !pixelRect.isEmpty,
              pixelRect.width > 5, pixelRect.height > 5,
              let cropped = cgImage.cropping(to: pixelRect) else { return nil }

        // Color analysis
        // Color from the crop's interior with the local surface (sampled from
        // the crop's own border) excluded, classified against the LEGO palette.
        let (dominantColor, histogram) = regionColor(cropped, gains: gains)

        guard Self.colorFamily(for: dominantColor) != backgroundFamily else { return nil }

        // Shape analysis
        let aspectRatio = boundingBox.width / max(boundingBox.height, 0.001)
        let area = boundingBox.width * boundingBox.height

        // Stud detection (look for circular patterns)
        let studInfo = detectStudPattern(in: cropped)

        // Classify piece
        let (category, dimensions, baseName) = classifyShape(
            aspectRatio: aspectRatio,
            area: area,
            studInfo: studInfo,
            regionSize: pixelRect.size,
            imageSize: imageSize
        )

        // Match to catalog
        let match = catalog.findBestMatch(category: category, dimensions: dimensions, color: dominantColor)
        let partNumber = match?.partNumber ?? "unknown"
        let name = match?.name ?? baseName
        // Adopt the catalog's category when a match is found — the catalog has
        // precise categories (technic, round, wheel, etc.) that the shape
        // heuristic cannot determine from geometry alone.
        let effectiveCategory = match?.category ?? category

        // Confidence scoring
        var confidence: Float = 0.5
        if match != nil { confidence += 0.15 }
        if studInfo.studCount > 0 { confidence += 0.1 }
        if area > 0.005 { confidence += 0.05 }
        confidence = min(confidence, 0.95)

        // Shape confidence: geometry signals — studs, catalog dimensional match,
        // plausible area. Independent of how sure we are of the color.
        var shapeConfidence: Float = 0.4
        if studInfo.studCount > 0 { shapeConfidence += 0.25 }
        if match != nil { shapeConfidence += 0.2 }
        if area > 0.005 { shapeConfidence += 0.1 }
        shapeConfidence = min(shapeConfidence, 0.95)

        // Color confidence: how unanimous the sampled pixels were on the winning
        // color (its share of the histogram). A shadowed/mixed crop scores low.
        let colorConfidence = min(0.98, max(0.05, histogram[dominantColor] ?? 0.5))

        return BrickDetection(
            boundingBox: boundingBox,
            pixelRect: pixelRect,
            partNumber: partNumber,
            name: name,
            category: effectiveCategory,
            color: dominantColor,
            dimensions: dimensions,
            confidence: confidence,
            shapeConfidence: shapeConfidence,
            colorConfidence: colorConfidence,
            colorHistogram: histogram
        )
    }

    // MARK: - Foreground-blob classification

    /// Classify one foreground blob. Color uses only the blob's own pixels;
    /// shape uses the blob's rotation-invariant (oriented) extents in pixels.
    func classifyComponent(
        _ component: BrickForegroundSegmenter.Component,
        in segmentation: BrickForegroundSegmenter.Result,
        cgImage: CGImage,
        imageSize: CGSize
    ) -> BrickDetection? {
        let pixelRect = component.pixelBox.integral.intersection(CGRect(origin: .zero, size: imageSize))
        guard pixelRect.width > 5, pixelRect.height > 5,
              let cropped = cgImage.cropping(to: pixelRect),
              let colorResult = BrickColorClassifier.classify(rgbSamples: segmentation.rgbSamples(for: component))
        else { return nil }

        let studInfo = useStudPatternForBlobs
            ? detectStudPattern(in: cropped)
            : StudInfo(studCount: 0, studPattern: (0, 0), hasStuds: false)
        let aspectRatio = CGFloat(component.orientedLength / max(component.orientedWidth, 1))
        let box = component.normalizedBox
        let (category, dimensions, baseName) = classifyShape(
            aspectRatio: aspectRatio,
            area: box.width * box.height,
            studInfo: studInfo,
            regionSize: pixelRect.size,
            imageSize: imageSize
        )
        let match = catalog.findBestMatch(category: category, dimensions: dimensions, color: colorResult.color)

        var shapeConfidence: Float = 0.35
        if studInfo.studCount > 0 { shapeConfidence += 0.2 }
        if match != nil { shapeConfidence += 0.15 }
        shapeConfidence = min(shapeConfidence, 0.9)
        let colorConfidence = min(0.98, max(0.05, 0.5 + 0.5 * colorResult.confidence))

        return BrickDetection(
            boundingBox: box,
            pixelRect: pixelRect,
            partNumber: match?.partNumber ?? "unknown",
            name: match?.name ?? baseName,
            category: match?.category ?? category,
            color: colorResult.color,
            dimensions: dimensions,
            confidence: min(0.95, 0.4 + 0.3 * shapeConfidence + 0.3 * colorConfidence),
            shapeConfidence: shapeConfidence,
            colorConfidence: colorConfidence,
            colorHistogram: colorResult.histogram
        )
    }

    // MARK: - Shape Classification

    private struct StudInfo {
        let studCount: Int
        let studPattern: (rows: Int, cols: Int)
        let hasStuds: Bool
    }

    private func detectStudPattern(in cgImage: CGImage) -> StudInfo {
        // Use contour detection on the cropped region to find circular stud patterns
        let ciImage = CIImage(cgImage: cgImage)

        // Downsample for performance
        let maxDim: CGFloat = 200
        let scale = min(maxDim / CGFloat(cgImage.width), maxDim / CGFloat(cgImage.height), 1.0)
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))

        guard let scaledCG = ciContext.createCGImage(scaled, from: scaled.extent) else {
            return StudInfo(studCount: 0, studPattern: (0, 0), hasStuds: false)
        }

        let handler = VNImageRequestHandler(cgImage: scaledCG, orientation: .up)
        let contourRequest = VNDetectContoursRequest()
        contourRequest.maximumImageDimension = 200
        contourRequest.contrastAdjustment = 1.5

        guard (try? handler.perform([contourRequest])) != nil,
              let contours = contourRequest.results?.first else {
            return StudInfo(studCount: 0, studPattern: (0, 0), hasStuds: false)
        }

        // Count roughly circular contours (potential studs)
        var circularCount = 0
        var centers: [CGPoint] = []

        for i in 0..<min(contours.contourCount, 50) {
            guard let contour = try? contours.contour(at: i) else { continue }
            let points = contour.normalizedPoints
            guard points.count >= 6 && points.count <= 100 else { continue }

            let xs = points.map(\.x)
            let ys = points.map(\.y)
            guard let minX = xs.min(), let maxX = xs.max(),
                  let minY = ys.min(), let maxY = ys.max() else { continue }

            let w = maxX - minX
            let h = maxY - minY
            guard w > 0, h > 0 else { continue }

            // Check circularity: width/height ratio close to 1
            let ratio = Float(w) / Float(h)
            if ratio > 0.6 && ratio < 1.6 && w < 0.4 && h < 0.4 {
                circularCount += 1
                centers.append(CGPoint(x: CGFloat((minX + maxX) / 2), y: CGFloat((minY + maxY) / 2)))
            }
        }

        // Estimate grid pattern from centers
        let pattern = estimateStudGrid(centers: centers)

        return StudInfo(
            studCount: circularCount,
            studPattern: pattern,
            hasStuds: circularCount >= 1
        )
    }

    private func estimateStudGrid(centers: [CGPoint]) -> (rows: Int, cols: Int) {
        guard centers.count >= 2 else { return (0, 0) }

        // Cluster Y values to find rows, X values to find columns
        let sortedY = centers.map(\.y).sorted()
        let sortedX = centers.map(\.x).sorted()

        let rowCount = countClusters(sortedY, tolerance: 0.15)
        let colCount = countClusters(sortedX, tolerance: 0.15)

        return (max(rowCount, 1), max(colCount, 1))
    }

    private func countClusters(_ values: [CGFloat], tolerance: CGFloat) -> Int {
        guard !values.isEmpty else { return 0 }
        var clusters = 1
        var lastValue = values[0]
        for value in values.dropFirst() {
            if value - lastValue > tolerance {
                clusters += 1
                lastValue = value
            }
        }
        return clusters
    }

    private func classifyShape(aspectRatio: CGFloat, area: CGFloat, studInfo: StudInfo,
                                regionSize: CGSize, imageSize: CGSize) -> (PieceCategory, PieceDimensions, String) {
        // Use stud pattern if detected
        if studInfo.hasStuds && studInfo.studPattern.rows > 0 && studInfo.studPattern.cols > 0 {
            let wide = max(studInfo.studPattern.rows, studInfo.studPattern.cols)
            let long = min(studInfo.studPattern.rows, studInfo.studPattern.cols)

            // Determine height from aspect ratio of region relative to stud layout
            let heightRatio = regionSize.height / regionSize.width
            let heightUnits: Int
            if heightRatio > 2.5 {
                heightUnits = 9 // tall brick
            } else if heightRatio > 1.5 {
                heightUnits = 3 // standard brick
            } else {
                heightUnits = 1 // plate
            }

            let category: PieceCategory = heightUnits == 1 ? .plate : .brick
            let dims = PieceDimensions(studsWide: max(long, 1), studsLong: max(wide, 1), heightUnits: heightUnits)
            return (category, dims, "\(dims.studsWide)×\(dims.studsLong) \(category.rawValue)")
        }

        // Fallback: heuristic classification from aspect ratio and area
        let category: PieceCategory
        let dimensions: PieceDimensions
        let label: String

        let relativeArea = area // normalized area in frame

        if aspectRatio > 4.0 {
            // Very elongated → long plate or beam
            let studsLong = max(4, min(16, Int(aspectRatio * 2)))
            category = .plate
            dimensions = PieceDimensions(studsWide: 1, studsLong: studsLong, heightUnits: 1)
            label = "1×\(studsLong) Plate"
        } else if aspectRatio > 2.5 {
            if relativeArea > 0.02 {
                category = .plate
                dimensions = PieceDimensions(studsWide: 2, studsLong: 6, heightUnits: 1)
                label = "2×6 Plate"
            } else {
                category = .plate
                dimensions = PieceDimensions(studsWide: 1, studsLong: 4, heightUnits: 1)
                label = "1×4 Plate"
            }
        } else if aspectRatio > 1.8 {
            if relativeArea > 0.04 {
                category = .brick
                dimensions = PieceDimensions(studsWide: 2, studsLong: 4, heightUnits: 3)
                label = "2×4 Brick"
            } else {
                category = .brick
                dimensions = PieceDimensions(studsWide: 1, studsLong: 3, heightUnits: 3)
                label = "1×3 Brick"
            }
        } else if aspectRatio > 1.3 {
            if relativeArea > 0.04 {
                category = .brick
                dimensions = PieceDimensions(studsWide: 2, studsLong: 3, heightUnits: 3)
                label = "2×3 Brick"
            } else {
                category = .brick
                dimensions = PieceDimensions(studsWide: 1, studsLong: 2, heightUnits: 3)
                label = "1×2 Brick"
            }
        } else if aspectRatio > 0.7 {
            // Square-ish
            if relativeArea > 0.08 {
                category = .plate
                dimensions = PieceDimensions(studsWide: 4, studsLong: 4, heightUnits: 1)
                label = "4×4 Plate"
            } else if relativeArea > 0.03 {
                category = .brick
                dimensions = PieceDimensions(studsWide: 2, studsLong: 2, heightUnits: 3)
                label = "2×2 Brick"
            } else {
                category = .brick
                dimensions = PieceDimensions(studsWide: 1, studsLong: 1, heightUnits: 3)
                label = "1×1 Brick"
            }
        } else if aspectRatio > 0.4 {
            // Taller than wide → possibly slope
            if relativeArea > 0.02 {
                category = .slope
                dimensions = PieceDimensions(studsWide: 2, studsLong: 2, heightUnits: 3)
                label = "Slope 2×2"
            } else {
                category = .brick
                dimensions = PieceDimensions(studsWide: 1, studsLong: 1, heightUnits: 3)
                label = "1×1 Brick"
            }
        } else {
            // Very tall → column/pillar or tall brick
            category = .brick
            dimensions = PieceDimensions(studsWide: 1, studsLong: 1, heightUnits: 9)
            label = "1×1 Tall Brick"
        }

        return (category, dimensions, label)
    }

    // MARK: - Color Analysis

    /// Palette color of the object inside a box crop. The crop's 2-pixel border
    /// ring (at 32×32) stands in for the surface around the brick: interior
    /// pixels close to a substantial ring cluster are dropped as background, the
    /// rest go to `BrickColorClassifier`. If almost nothing survives (the brick
    /// fills the box), the whole interior is used.
    func regionColor(_ cgImage: CGImage, gains: WhiteBalanceGains = .identity) -> (LegoColor, [LegoColor: Float]) {
        let n = 32
        var px = [UInt8](repeating: 0, count: n * n * 4)
        let drew: Bool = px.withUnsafeMutableBytes { buf in
            guard let ctx = CGContext(
                data: buf.baseAddress, width: n, height: n, bitsPerComponent: 8, bytesPerRow: n * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: n, height: n))
            return true
        }
        guard drew else { return analyzeColor(cgImage, gains: gains) }

        var rgb: [(CGFloat, CGFloat, CGFloat)] = []
        var lab: [BrickColorClassifier.Lab] = []
        rgb.reserveCapacity(n * n)
        lab.reserveCapacity(n * n)
        for i in 0..<(n * n) {
            let c = IlluminationNormalizer.apply(
                gains, r: CGFloat(px[i * 4]) / 255, g: CGFloat(px[i * 4 + 1]) / 255, b: CGFloat(px[i * 4 + 2]) / 255
            )
            rgb.append(c)
            lab.append(BrickColorClassifier.lab(r: Double(c.0), g: Double(c.1), b: Double(c.2)))
        }
        let ring = 2
        var ringPoints: [(Double, Double, Double)] = []
        var interior: [Int] = []
        let margin = Int(Double(n) * 0.15)
        for y in 0..<n {
            for x in 0..<n {
                let i = y * n + x
                if x < ring || y < ring || x >= n - ring || y >= n - ring {
                    ringPoints.append((lab[i].l, lab[i].a, lab[i].b))
                } else if x >= margin, y >= margin, x < n - margin, y < n - margin {
                    interior.append(i)
                }
            }
        }
        let surface = BrickForegroundSegmenter.kMeans(ringPoints, k: 2).filter { $0.weight >= 0.35 }
        let kept = interior.filter { i in
            !surface.contains { c in
                let dl = (lab[i].l - c.mean.0) * 0.5, da = lab[i].a - c.mean.1, db = lab[i].b - c.mean.2
                return (dl * dl + da * da + db * db).squareRoot() < 12
            }
        }
        let use = kept.count >= interior.count / 7 ? kept : interior
        guard let result = BrickColorClassifier.classify(rgbSamples: use.map { rgb[$0] }) else {
            return analyzeColor(cgImage, gains: gains)
        }
        return (result.color, result.histogram)
    }

    private func analyzeColor(_ cgImage: CGImage, gains: WhiteBalanceGains = .identity) -> (LegoColor, [LegoColor: Float]) {
        // Sample multiple points for a histogram
        let sampleSize = 8
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: sampleSize * sampleSize * 4)

        guard let context = CGContext(
            data: &pixels,
            width: sampleSize, height: sampleSize,
            bitsPerComponent: 8,
            bytesPerRow: sampleSize * 4,
            space: colorSpace,
            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue |
                CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return (.white, [:]) }

        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: sampleSize, height: sampleSize))

        var colorCounts: [LegoColor: Int] = [:]

        for y in 0..<sampleSize {
            for x in 0..<sampleSize {
                let offset = (y * sampleSize + x) * 4
                let r0 = CGFloat(pixels[offset]) / 255.0
                let g0 = CGFloat(pixels[offset + 1]) / 255.0
                let b0 = CGFloat(pixels[offset + 2]) / 255.0
                let (r, g, b) = IlluminationNormalizer.apply(gains, r: r0, g: g0, b: b0)

                let color = classifyColorHSL(r: r, g: g, b: b)
                colorCounts[color, default: 0] += 1
            }
        }

        let totalSamples = Float(sampleSize * sampleSize)
        var histogram: [LegoColor: Float] = [:]
        for (color, count) in colorCounts {
            histogram[color] = Float(count) / totalSamples
        }

        let dominant = colorCounts.max(by: { $0.value < $1.value })?.key ?? .white
        return (dominant, histogram)
    }

    /// Classify RGB to LEGO color using HSL color space for better accuracy
    func classifyColorHSL(r: CGFloat, g: CGFloat, b: CGFloat) -> LegoColor {
        let maxC = max(r, g, b)
        let minC = min(r, g, b)
        let delta = maxC - minC

        let lightness = (maxC + minC) / 2.0
        let saturation: CGFloat
        if delta < 0.001 {
            saturation = 0
        } else {
            saturation = delta / (1 - abs(2 * lightness - 1))
        }

        var hue: CGFloat = 0
        if delta > 0.001 {
            if maxC == r {
                hue = 60 * (((g - b) / delta).truncatingRemainder(dividingBy: 6))
            } else if maxC == g {
                hue = 60 * (((b - r) / delta) + 2)
            } else {
                hue = 60 * (((r - g) / delta) + 4)
            }
        }
        if hue < 0 { hue += 360 }

        // Very dark
        if lightness < 0.1 { return .black }
        // Very bright, desaturated
        if lightness > 0.9 && saturation < 0.15 { return .white }
        // Grays
        if saturation < 0.1 {
            if lightness > 0.6 { return .gray }
            return .darkGray
        }

        // Classify by hue
        switch hue {
        case 0..<15, 345..<360:
            // Red range
            if lightness < 0.25 { return .darkRed }
            if saturation > 0.6 && lightness > 0.5 { return .pink }
            return .red

        case 15..<40:
            // Orange-brown range
            if lightness < 0.3 { return .brown }
            if lightness > 0.55 { return .orange }
            if saturation < 0.5 { return .tan }
            return .orange

        case 40..<65:
            // Yellow range
            if saturation < 0.4 { return .tan }
            return .yellow

        case 65..<150:
            // Green range
            if lightness > 0.5 && saturation > 0.5 { return .lime }
            if lightness < 0.25 { return .darkGreen }
            return .green

        case 150..<200:
            // Cyan/teal → light blue
            return .lightBlue

        case 200..<250:
            // Blue range
            if lightness < 0.25 { return .darkBlue }
            if lightness > 0.6 { return .lightBlue }
            return .blue

        case 250..<310:
            // Purple range
            if lightness > 0.6 { return .pink }
            return .purple

        case 310..<345:
            // Pink/magenta
            return .pink

        default:
            return .gray
        }
    }

    // MARK: - Grid Fallback

    enum ColorFamily: Hashable {
        case red, orange, yellow, green, blue, purple, pink
        case darkNeutral, lightNeutral, transparent
    }

    static func colorFamily(for color: LegoColor) -> ColorFamily {
        switch color {
        case .red, .darkRed: return .red
        case .orange, .brown, .tan: return .orange
        case .yellow: return .yellow
        case .green, .darkGreen, .lime: return .green
        case .blue, .darkBlue, .lightBlue: return .blue
        case .purple: return .purple
        case .pink: return .pink
        case .black, .darkGray: return .darkNeutral
        case .white, .gray: return .lightNeutral
        case .transparent, .transparentBlue, .transparentRed: return .transparent
        }
    }

    func estimateBackgroundFamily(
        in cgImage: CGImage,
        gains: WhiteBalanceGains
    ) -> ColorFamily? {
        let width = CGFloat(cgImage.width)
        let height = CGFloat(cgImage.height)
        let sampleWidth = max(1, width * 0.12)
        let sampleHeight = max(1, height * 0.12)
        let cornerRects = [
            CGRect(x: 0, y: 0, width: sampleWidth, height: sampleHeight),
            CGRect(x: width - sampleWidth, y: 0, width: sampleWidth, height: sampleHeight),
            CGRect(x: 0, y: height - sampleHeight, width: sampleWidth, height: sampleHeight),
            CGRect(x: width - sampleWidth, y: height - sampleHeight, width: sampleWidth, height: sampleHeight)
        ]

        var counts: [ColorFamily: Int] = [:]
        for rect in cornerRects {
            guard let crop = cgImage.cropping(to: rect) else { continue }
            let (color, _) = analyzeColor(crop, gains: gains)
            counts[Self.colorFamily(for: color), default: 0] += 1
        }
        guard let background = counts.max(by: { $0.value < $1.value }),
              background.value >= 3 else { return nil }
        return background.key
    }

    private func gridBasedDetection(
        cgImage: CGImage,
        imageSize: CGSize,
        gains: WhiteBalanceGains = .identity,
        backgroundFamily: ColorFamily?
    ) -> [BrickDetection] {
        guard let backgroundFamily else { return [] }
        let gridSize = 12
        var foreground = Array(repeating: false, count: gridSize * gridSize)
        var cellColors = Array(repeating: LegoColor.white, count: gridSize * gridSize)

        for row in 0..<gridSize {
            for col in 0..<gridSize {
                let cellWidth = 1.0 / CGFloat(gridSize)
                let cellHeight = 1.0 / CGFloat(gridSize)
                let boundingBox = CGRect(
                    x: CGFloat(col) * cellWidth,
                    y: CGFloat(row) * cellHeight,
                    width: cellWidth,
                    height: cellHeight
                )

                let pixelRect = CGRect(
                    x: boundingBox.origin.x * imageSize.width,
                    y: (1 - boundingBox.origin.y - boundingBox.height) * imageSize.height,
                    width: boundingBox.width * imageSize.width,
                    height: boundingBox.height * imageSize.height
                ).intersection(CGRect(origin: .zero, size: imageSize))

                guard !pixelRect.isEmpty,
                      let cropped = cgImage.cropping(to: pixelRect) else { continue }

                let (color, _) = analyzeColor(cropped, gains: gains)
                let index = row * gridSize + col
                cellColors[index] = color
                foreground[index] = Self.colorFamily(for: color) != backgroundFamily
            }
        }


        var detections: [BrickDetection] = []
        var visited = Array(repeating: false, count: foreground.count)
        let neighbors = [(-1, 0), (1, 0), (0, -1), (0, 1)]

        for start in foreground.indices where foreground[start] && !visited[start] {
            var queue = [start]
            visited[start] = true
            var cursor = 0
            var minRow = start / gridSize
            var maxRow = minRow
            var minCol = start % gridSize
            var maxCol = minCol

            while cursor < queue.count {
                let index = queue[cursor]
                cursor += 1
                let row = index / gridSize
                let col = index % gridSize
                minRow = min(minRow, row)
                maxRow = max(maxRow, row)
                minCol = min(minCol, col)
                maxCol = max(maxCol, col)

                for (rowOffset, colOffset) in neighbors {
                    let nextRow = row + rowOffset
                    let nextCol = col + colOffset
                    guard nextRow >= 0, nextRow < gridSize,
                          nextCol >= 0, nextCol < gridSize else { continue }
                    let next = nextRow * gridSize + nextCol
                      guard foreground[next], !visited[next],
                          cellColors[next] == cellColors[index] else { continue }
                    visited[next] = true
                    queue.append(next)
                }
            }

            guard queue.count >= 2 else { continue }
            let cellSize = 1.0 / CGFloat(gridSize)
            let box = CGRect(
                x: CGFloat(minCol) * cellSize,
                y: CGFloat(minRow) * cellSize,
                width: CGFloat(maxCol - minCol + 1) * cellSize,
                height: CGFloat(maxRow - minRow + 1) * cellSize
            )
            var colorCounts: [LegoColor: Int] = [:]
            for index in queue {
                colorCounts[cellColors[index], default: 0] += 1
            }
            guard let color = colorCounts.max(by: { $0.value < $1.value })?.key else { continue }

            let pixelRect = CGRect(
                x: box.origin.x * imageSize.width,
                y: (1 - box.origin.y - box.height) * imageSize.height,
                width: box.width * imageSize.width,
                height: box.height * imageSize.height
            )
            let studInfo = StudInfo(studCount: 0, studPattern: (0, 0), hasStuds: false)
            let (category, dimensions, baseName) = classifyShape(
                aspectRatio: box.width / max(box.height, 0.001),
                area: box.width * box.height,
                studInfo: studInfo,
                regionSize: pixelRect.size,
                imageSize: imageSize
            )
            let match = catalog.findBestMatch(category: category, dimensions: dimensions, color: color)
            detections.append(BrickDetection(
                boundingBox: box,
                pixelRect: pixelRect,
                partNumber: match?.partNumber ?? "unknown",
                name: match?.name ?? baseName,
                category: match?.category ?? category,
                color: color,
                dimensions: dimensions,
                confidence: match == nil ? 0.5 : 0.65,
                shapeConfidence: match == nil ? 0.4 : 0.6,
                colorConfidence: Float(colorCounts[color] ?? 0) / Float(queue.count),
                colorHistogram: colorCounts.mapValues { Float($0) / Float(queue.count) }
            ))
        }

        return detections
    }

    // MARK: - Non-Maximum Suppression

    private func nonMaximumSuppression(_ detections: [BrickDetection], iouThreshold: Float) -> [BrickDetection] {
        guard !detections.isEmpty else { return [] }

        let sorted = detections.sorted { $0.confidence > $1.confidence }
        var kept: [BrickDetection] = []
        var suppressed = Set<Int>()

        for i in sorted.indices {
            guard !suppressed.contains(i) else { continue }
            kept.append(sorted[i])

            for j in (i + 1)..<sorted.count {
                guard !suppressed.contains(j) else { continue }
                let iou = computeIoU(sorted[i].boundingBox, sorted[j].boundingBox)
                if iou > iouThreshold {
                    suppressed.insert(j)
                }
            }
        }
        return kept
    }

    private func computeIoU(_ a: CGRect, _ b: CGRect) -> Float {
        let intersection = a.intersection(b)
        guard !intersection.isNull else { return 0 }
        let intersectionArea = intersection.width * intersection.height
        let unionArea = a.width * a.height + b.width * b.height - intersectionArea
        guard unionArea > 0 else { return 0 }
        return Float(intersectionArea / unionArea)
    }

}
