import XCTest
import UIKit
@testable import Bricky

/// Fast regression tests for the pile-scanner accuracy work (color classifier,
/// border-modelled foreground segmentation, Assisted-mode per-brick refinement).
/// The slow end-to-end measurement lives in `BrickScannerBenchmarkTests`.
final class BrickScannerAccuracyTests: XCTestCase {

    // MARK: - Color classifier

    func testEveryPaletteColorClassifiesAsItself() {
        for entry in BrickColorClassifier.palette {
            let ui = LDrawColorMap.uiColor(for: LDrawColorMap.ldrawCode(for: entry.color))
            var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            ui.getRed(&r, green: &g, blue: &b, alpha: &a)
            let result = BrickColorClassifier.classify(rgbSamples: Array(repeating: (r, g, b), count: 20))
            XCTAssertEqual(result?.color, entry.color, "\(entry.color.rawValue) misclassified")
        }
    }

    func testTanWoodTableIsNotRed() {
        // The minifigure lesson: a tan wooden table read as "red".
        let wood: (CGFloat, CGFloat, CGFloat) = (182 / 255, 134 / 255, 88 / 255)
        let color = BrickColorClassifier.classify(rgbSamples: [wood, wood, wood])?.color
        XCTAssertNotEqual(color, .red)
        XCTAssertNotEqual(color, .darkRed)
    }

    func testShadedRedBrickStaysRed() {
        // Lit top face, darker side faces, a specular highlight.
        var samples: [(CGFloat, CGFloat, CGFloat)] = []
        samples += Array(repeating: (0.79, 0.10, 0.04), count: 50)
        samples += Array(repeating: (0.45, 0.05, 0.02), count: 35)
        samples += Array(repeating: (0.98, 0.80, 0.78), count: 5)
        XCTAssertEqual(BrickColorClassifier.classify(rgbSamples: samples)?.color, .red)
    }

    // MARK: - Foreground segmentation

    private func woodImageWithBrick(_ brick: UIColor?, rect: CGRect = CGRect(x: 150, y: 200, width: 120, height: 60)) -> CGImage {
        let w = 400, h = 500
        let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                            space: CGColorSpaceCreateDeviceRGB(),
                            bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue)!
        for y in 0..<h {
            let k = 1 + 0.15 * sin(Double(y) * 0.2)
            ctx.setFillColor(UIColor(red: 0.71 * k, green: 0.53 * k, blue: 0.35 * k, alpha: 1).cgColor)
            ctx.fill(CGRect(x: 0, y: y, width: w, height: 1))
        }
        if let brick {
            ctx.setFillColor(brick.cgColor)
            ctx.fill(rect)
        }
        return ctx.makeImage()!
    }

    func testPlainWoodTableHasNoForeground() throws {
        let seg = try XCTUnwrap(BrickForegroundSegmenter().segment(woodImageWithBrick(nil)))
        XCTAssertTrue(seg.components.isEmpty, "Wood grain produced \(seg.components.count) blobs")
    }

    func testRedBrickOnWoodIsOneBlobAndClassifiesRed() throws {
        let image = woodImageWithBrick(UIColor(red: 0.79, green: 0.10, blue: 0.04, alpha: 1))
        let seg = try XCTUnwrap(BrickForegroundSegmenter().segment(image))
        XCTAssertEqual(seg.components.count, 1)
        let blob = try XCTUnwrap(seg.components.first)
        XCTAssertEqual(blob.pixelBox.midX, 210, accuracy: 6)
        XCTAssertEqual(blob.orientedLength / blob.orientedWidth, 2, accuracy: 0.3)
        XCTAssertEqual(BrickColorClassifier.classify(rgbSamples: seg.rgbSamples(for: blob))?.color, .red)
    }

    func testPipelineFindsBrownBrickOnWoodTable() {
        // Legacy behavior vetoed any detection in the background's color family
        // (brown/tan/orange are one family), so a reddish-brown brick on a
        // wooden table could never be found.
        let image = woodImageWithBrick(UIColor(red: 0x58 / 255, green: 0x2A / 255, blue: 0x12 / 255, alpha: 1))
        let done = expectation(description: "detect")
        // Keep a strong reference: detectBricks captures the pipeline weakly.
        let pipeline = BrickClassificationPipeline()
        pipeline.detectBricks(in: UIImage(cgImage: image)) { dets in
            XCTAssertEqual(dets.count, 1)
            XCTAssertEqual(dets.first?.color, .brown)
            done.fulfill()
        }
        wait(for: [done], timeout: 20)
    }

    // MARK: - Assisted-mode refinement (stubbed — never calls Brickognize)

    private final class StubIdentifier: PartIdentifying, @unchecked Sendable {
        let results: [BrickognizeService.MatchedPart]
        private let lock = NSLock()
        private var _calls = 0
        var calls: Int { lock.lock(); defer { lock.unlock() }; return _calls }
        init(results: [BrickognizeService.MatchedPart]) { self.results = results }
        func identifyPart(image: UIImage, maxResults: Int) async throws -> [BrickognizeService.MatchedPart] {
            lock.lock(); _calls += 1; lock.unlock()
            return results
        }
    }

    private func matched(_ id: String, score: Double, catalog: Bool = true) -> BrickognizeService.MatchedPart {
        let piece = LegoPartsCatalog.shared.piece(byPartNumber: id)
        return BrickognizeService.MatchedPart(
            prediction: .init(brickLinkID: id, name: piece?.name ?? id, score: score, imageURL: nil, brickLinkURL: nil, category: nil),
            matchedPartNumber: catalog ? piece?.partNumber : nil,
            matchedName: catalog ? piece?.name : nil,
            matchedCategory: catalog ? piece?.category : nil,
            matchedDimensions: catalog ? piece?.dimensions : nil,
            isCatalogMatch: catalog && piece != nil
        )
    }

    private func heuristicGuess() -> ObjectRecognitionService.DetectedObject {
        ObjectRecognitionService.DetectedObject(
            label: "Brick 1×2", confidence: 0.6,
            boundingBox: CGRect(x: 0.3, y: 0.3, width: 0.3, height: 0.2),
            dominantColor: .red, estimatedCategory: .brick,
            estimatedDimensions: PieceDimensions(studsWide: 1, studsLong: 2, heightUnits: 3),
            partNumber: "3004", source: "offline"
        )
    }

    func testRefinerReplacesPartWithConfidentCatalogMatchAndKeepsColor() async {
        let stub = StubIdentifier(results: [matched("3040", score: 0.91)])
        let out = await AssistedBrickRefiner(identifier: stub).refine([heuristicGuess()], in: UIImage(cgImage: woodImageWithBrick(.red)))
        XCTAssertEqual(stub.calls, 1)
        XCTAssertEqual(out.first?.partNumber, "3040")
        XCTAssertEqual(out.first?.estimatedCategory, .slope)
        XCTAssertEqual(out.first?.dominantColor, .red)
        XCTAssertEqual(out.first?.source, "brickognize")
    }

    func testRefinerIgnoresLowScoreAndNonCatalogResults() async {
        let stub = StubIdentifier(results: [matched("3040", score: 0.2), matched("zzz999", score: 0.95, catalog: false)])
        let out = await AssistedBrickRefiner(identifier: stub).refine([heuristicGuess()], in: UIImage(cgImage: woodImageWithBrick(.red)))
        XCTAssertEqual(out.first?.partNumber, "3004")
        XCTAssertEqual(out.first?.source, "offline")
    }

    func testRecognitionServiceOnlyCallsCloudInAssistedMode() {
        let image = UIImage(cgImage: woodImageWithBrick(UIColor(red: 0.0, green: 0.33, blue: 0.75, alpha: 1)))
        for assisted in [false, true] {
            let stub = StubIdentifier(results: [matched("3001", score: 0.9)])
            let service = ObjectRecognitionService(partIdentifier: stub, assistedModeEnabled: { assisted })
            let done = expectation(description: "process \(assisted)")
            var objects: [ObjectRecognitionService.DetectedObject] = []
            service.processImage(image) { objects = $0; done.fulfill() }
            wait(for: [done], timeout: 30)
            XCTAssertFalse(objects.isEmpty)
            if assisted {
                XCTAssertGreaterThan(stub.calls, 0)
                XCTAssertEqual(objects.first?.partNumber, "3001")
            } else {
                XCTAssertEqual(stub.calls, 0, "Offline modes must never call the cloud recognizer")
            }
        }
    }
}
