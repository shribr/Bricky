import XCTest
import SceneKit
import UIKit
import Metal
@testable import Bricky

// MARK: - Brick (pile) scanner benchmark
//
// Renders labeled LEGO parts from the bundled LDraw library onto realistic
// tabletop backgrounds (white paper, tan wood grain, dark carpet, gray desk)
// with random camera angle, yaw, pose, light direction, color temperature and
// sensor noise, then runs the REAL `BrickClassificationPipeline` on each image
// and scores it against the per-brick ground-truth masks.
//
// Measured separately:
//  * Detection   — recall/precision of pipeline boxes vs ground-truth boxes (IoU).
//  * Part ID     — on matched detections, exact part number / footprint / category.
//  * Color       — on matched detections, exact LEGO color / color family.
//  * Oracle box  — the classifier run on the GROUND-TRUTH box (isolates classification
//                  from detection).
//  * Oracle mask — color classifier on the mean of the true brick pixels only
//                  (isolates the color rule from background pollution).
//
// LIMITS (read before quoting numbers): these are synthetic renders, not camera
// photos. The bricks are rendered with the same palette the color classifier
// targets, the geometry is perfect, there is no motion blur / JPEG / lens
// distortion / specular glare / translucent parts, and the part mix is ~28
// common basic parts that the heuristic scanner is designed around. Real-photo
// accuracy will be LOWER. Use this to compare pipeline versions, not to market.
//
// The full benchmark is opt-in (it renders ~400 images):
//   TEST_RUNNER_BRICK_BENCH=1 TEST_RUNNER_BRICK_BENCH_LABEL=<label> xcodebuild test \
//     -only-testing:BrickyTests/BrickScannerBenchmarkTests/testBrickScannerBenchmark ...
// It writes `BrickyTests/BrickBenchmark/reports/brick-benchmark-<label>.md` and a few
// annotated sample PNGs for eyeballing the labels. Optional env (all TEST_RUNNER_-prefixed):
// BRICK_BENCH_SINGLES / BRICK_BENCH_PILES (per background, default 30 / 8),
// BRICK_BENCH_NOSTUDS=1 (ignore the stud grid for blobs),
// BRICK_BENCH_LEGACY=1 (Vision rectangle/contour proposal path). In the Simulator the
// legacy path is effectively unmeasurable: full-frame VNDetectContoursRequest takes
// minutes per image and can stall, and the neural saliency request always fails there.

// MARK: Deterministic RNG

struct BenchRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed }
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func range(_ lo: Double, _ hi: Double) -> Double { lo + (hi - lo) * unit() }
    mutating func int(_ n: Int) -> Int { Int(next() % UInt64(max(n, 1))) }
}

// MARK: Pixel buffer helper

struct BenchRGBA {
    let width: Int
    let height: Int
    var pixels: [UInt8]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        pixels = [UInt8](repeating: 0, count: width * height * 4)
    }

    init?(image: UIImage, width: Int, height: Int) {
        guard let cg = image.cgImage else { return nil }
        self.init(cgImage: cg, width: width, height: height)
    }

    init?(cgImage: CGImage, width: Int, height: Int) {
        self.init(width: width, height: height)
        let ok: Bool = pixels.withUnsafeMutableBytes { raw in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return false }
            ctx.interpolationQuality = .none
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        if !ok { return nil }
    }

    func makeCGImage() -> CGImage? {
        var copy = pixels
        return copy.withUnsafeMutableBytes { raw -> CGImage? in
            guard let ctx = CGContext(
                data: raw.baseAddress, width: width, height: height,
                bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo.byteOrder32Big.rawValue | CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return nil }
            return ctx.makeImage()
        }
    }
}

// MARK: Scene description

enum BenchBackground: String, CaseIterable {
    case whitePaper = "White paper"
    case woodTable = "Tan wood table"
    case darkCarpet = "Dark carpet"
    case grayDesk = "Gray desk"
}

enum BenchPose: String, CaseIterable {
    case upright = "Upright"
    case onSide = "On side"
    case upsideDown = "Upside down"
}

struct BenchBrickSpec {
    let partNumber: String
    let color: LegoColor
    let pose: BenchPose
}

struct BenchTruth {
    let spec: BenchBrickSpec
    /// Pixel box, top-left origin.
    let pixelBox: CGRect
    /// Vision-normalized box (bottom-left origin) — same convention as the pipeline.
    let normalizedBox: CGRect
    /// Pixel indices (y * width + x) of the visible brick.
    let maskIndices: [Int]
}

struct BenchScene {
    let image: CGImage
    let rgba: BenchRGBA
    let truths: [BenchTruth]
    let background: BenchBackground
    let isPile: Bool
}

// MARK: Renderer

final class SyntheticBrickSceneRenderer {
    let width: Int
    let height: Int
    private let renderer: SCNRenderer
    private var textures: [BenchBackground: UIImage] = [:]

    init?(width: Int = 768, height: Int = 1024) {
        guard let device = MTLCreateSystemDefaultDevice() else { return nil }
        self.width = width
        self.height = height
        renderer = SCNRenderer(device: device, options: nil)
    }

    func render(specs: [BenchBrickSpec], background: BenchBackground, rng: inout BenchRNG) -> BenchScene? {
        let scene = SCNScene()
        scene.background.contents = UIColor.black

        // Tabletop.
        let plane = SCNPlane(width: 1400, height: 1400)
        let floorMat = SCNMaterial()
        floorMat.diffuse.contents = texture(for: background)
        floorMat.diffuse.wrapS = .repeat
        floorMat.diffuse.wrapT = .repeat
        floorMat.diffuse.contentsTransform = SCNMatrix4MakeScale(4, 4, 1)
        floorMat.lightingModel = .lambert
        plane.materials = [floorMat]
        let floor = SCNNode(geometry: plane)
        floor.eulerAngles.x = -.pi / 2
        scene.rootNode.addChildNode(floor)

        // Bricks on a jittered grid (no overlap, like a spread-out pile).
        let n = specs.count
        let cols = n <= 1 ? 1 : Int(ceil(sqrt(Double(n) * 1.5)))
        let rows = Int(ceil(Double(n) / Double(cols)))
        let cell: Float = 85
        var brickNodes: [SCNNode] = []
        var placed: [BenchBrickSpec] = []
        for (i, spec) in specs.enumerated() {
            guard let part = LDrawLibrary.shared.node(forPartNumber: spec.partNumber, color: spec.color) else { continue }
            Self.stripEdgeLines(part)
            guard let (bmin, bmax) = Self.bounds(of: part) else { continue }
            part.position = SCNVector3(-(bmin.x + bmax.x) / 2, -(bmin.y + bmax.y) / 2, -(bmin.z + bmax.z) / 2)
            let poseNode = SCNNode()
            poseNode.addChildNode(part)
            var halfY = (bmax.y - bmin.y) / 2
            switch spec.pose {
            case .upright: break
            case .onSide:
                poseNode.eulerAngles.x = .pi / 2
                halfY = (bmax.z - bmin.z) / 2
            case .upsideDown:
                poseNode.eulerAngles.x = .pi
            }
            poseNode.position.y = halfY
            let placeNode = SCNNode()
            placeNode.addChildNode(poseNode)
            placeNode.eulerAngles.y = Float(rng.range(0, 2 * .pi))
            let r = i / cols, c = i % cols
            let x = (Float(c) - Float(cols - 1) / 2) * cell + Float(rng.range(-10, 10))
            let z = (Float(r) - Float(rows - 1) / 2) * cell + Float(rng.range(-10, 10))
            placeNode.position = SCNVector3(x, 0, z)
            scene.rootNode.addChildNode(placeNode)
            brickNodes.append(placeNode)
            placed.append(spec)
        }
        guard !brickNodes.isEmpty else { return nil }

        // Camera: phone held 50–85° above the table, random azimuth.
        let extent = Double(max(cols, rows)) * Double(cell)
        let cam = SCNCamera()
        cam.fieldOfView = 50
        cam.zNear = 5
        cam.zFar = 6000
        let camNode = SCNNode()
        camNode.camera = cam
        let elev = rng.range(50, 85) * .pi / 180
        let az = rng.range(0, 2 * .pi)
        let dist = (extent + (n <= 1 ? 40 : 60)) / 0.7 * rng.range(0.9, 1.3)
        camNode.position = SCNVector3(
            Float(dist * cos(elev) * sin(az)),
            Float(dist * sin(elev)),
            Float(dist * cos(elev) * cos(az))
        )
        camNode.look(at: SCNVector3(0, 0, 0))
        scene.rootNode.addChildNode(camNode)

        // Lighting: one key light with soft shadow + ambient, random warmth.
        let temperature = CGFloat(rng.range(3300, 6800))
        let sun = SCNLight()
        sun.type = .directional
        sun.intensity = CGFloat(rng.range(750, 1300))
        sun.temperature = temperature
        sun.castsShadow = true
        sun.shadowRadius = 8
        sun.shadowSampleCount = 8
        sun.shadowColor = UIColor(white: 0, alpha: 0.45)
        sun.shadowMapSize = CGSize(width: 2048, height: 2048)
        sun.automaticallyAdjustsShadowProjection = true
        sun.maximumShadowDistance = 3000
        let sunNode = SCNNode()
        sunNode.light = sun
        sunNode.eulerAngles = SCNVector3(-Float(rng.range(40, 75) * .pi / 180), Float(rng.range(0, 2 * .pi)), 0)
        scene.rootNode.addChildNode(sunNode)
        let amb = SCNLight()
        amb.type = .ambient
        amb.intensity = CGFloat(rng.range(250, 450))
        amb.temperature = temperature
        let ambNode = SCNNode()
        ambNode.light = amb
        scene.rootNode.addChildNode(ambNode)

        renderer.scene = scene
        renderer.pointOfView = camNode
        let size = CGSize(width: width, height: height)
        let shot = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .multisampling4X)
        guard var rgba = BenchRGBA(image: shot, width: width, height: height) else { return nil }

        // Sensor noise.
        for i in stride(from: 0, to: rgba.pixels.count, by: 4) {
            for ch in 0..<3 {
                let v = Int(rgba.pixels[i + ch]) + Int(rng.range(-6, 6))
                rgba.pixels[i + ch] = UInt8(max(0, min(255, v)))
            }
            rgba.pixels[i + 3] = 255
        }
        guard let finalImage = rgba.makeCGImage() else { return nil }

        // Ground-truth masks: one flat-shaded pass per brick (others black, so
        // occlusion between bricks is respected).
        floor.isHidden = true
        sun.castsShadow = false
        var materialSlots: [[SCNNode]] = []
        for node in brickNodes {
            var geoNodes: [SCNNode] = []
            node.enumerateHierarchy { child, _ in
                if let g = child.geometry, let copy = g.copy() as? SCNGeometry {
                    child.geometry = copy
                    geoNodes.append(child)
                }
            }
            materialSlots.append(geoNodes)
        }
        func flat(_ color: UIColor) -> SCNMaterial {
            let m = SCNMaterial()
            m.lightingModel = .constant
            m.diffuse.contents = color
            m.isDoubleSided = true
            return m
        }
        let white = flat(.white)
        let black = flat(.black)

        var truths: [BenchTruth] = []
        for (i, spec) in placed.enumerated() {
            for (j, geoNodes) in materialSlots.enumerated() {
                for g in geoNodes { g.geometry?.materials = [i == j ? white : black] }
            }
            let maskShot = renderer.snapshot(atTime: 0, with: size, antialiasingMode: .none)
            guard let mask = BenchRGBA(image: maskShot, width: width, height: height) else { continue }
            var indices: [Int] = []
            var minX = width, minY = height, maxX = -1, maxY = -1
            for y in 0..<height {
                for x in 0..<width {
                    let o = (y * width + x) * 4
                    if mask.pixels[o] > 127 && mask.pixels[o + 1] > 127 {
                        indices.append(y * width + x)
                        minX = min(minX, x); maxX = max(maxX, x)
                        minY = min(minY, y); maxY = max(maxY, y)
                    }
                }
            }
            guard indices.count >= 150 else { continue }
            let px = CGRect(x: minX, y: minY, width: maxX - minX + 1, height: maxY - minY + 1)
            let norm = CGRect(
                x: px.minX / CGFloat(width),
                y: 1 - px.maxY / CGFloat(height),
                width: px.width / CGFloat(width),
                height: px.height / CGFloat(height)
            )
            truths.append(BenchTruth(spec: spec, pixelBox: px, normalizedBox: norm, maskIndices: indices))
        }
        guard !truths.isEmpty else { return nil }
        return BenchScene(image: finalImage, rgba: rgba, truths: truths, background: background, isPile: specs.count > 1)
    }

    // MARK: helpers

    private static func stripEdgeLines(_ node: SCNNode) {
        var toRemove: [SCNNode] = []
        node.enumerateHierarchy { child, _ in
            if let g = child.geometry, g.elements.contains(where: { $0.primitiveType == .line }) {
                toRemove.append(child)
            }
        }
        toRemove.forEach { $0.removeFromParentNode() }
    }

    private static func bounds(of node: SCNNode) -> (SCNVector3, SCNVector3)? {
        var lo = SCNVector3(Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude, Float.greatestFiniteMagnitude)
        var hi = SCNVector3(-Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude, -Float.greatestFiniteMagnitude)
        var any = false
        node.enumerateHierarchy { child, _ in
            guard let g = child.geometry else { return }
            let (a, b) = g.boundingBox
            lo = SCNVector3(min(lo.x, a.x), min(lo.y, a.y), min(lo.z, a.z))
            hi = SCNVector3(max(hi.x, b.x), max(hi.y, b.y), max(hi.z, b.z))
            any = true
        }
        return any ? (lo, hi) : nil
    }

    private func texture(for background: BenchBackground) -> UIImage {
        if let t = textures[background] { return t }
        let n = 512
        var img = BenchRGBA(width: n, height: n)
        var rng = BenchRNG(seed: UInt64(background.rawValue.hashValue & 0xFFFF) &+ 77)
        for y in 0..<n {
            for x in 0..<n {
                var r: Double, g: Double, b: Double
                let noise = rng.range(-1, 1)
                switch background {
                case .whitePaper:
                    r = 236; g = 234; b = 229
                    r += noise * 5; g += noise * 5; b += noise * 5
                case .woodTable:
                    // Tan wood with warped grain stripes.
                    let warp = sin(Double(x) * 0.021) * 9 + sin(Double(x) * 0.0057 + 1.3) * 22
                    let grain = sin((Double(y) + warp) * 0.19) * 0.5 + sin((Double(y) + warp) * 0.043) * 0.5
                    let k = 1 + grain * 0.2 + noise * 0.04
                    r = 182 * k; g = 134 * k; b = 88 * k
                case .darkCarpet:
                    let k = 1 + noise * 0.28
                    r = 58 * k; g = 56 * k; b = 62 * k
                case .grayDesk:
                    r = 152 + noise * 6; g = 154 + noise * 6; b = 158 + noise * 6
                }
                let o = (y * n + x) * 4
                img.pixels[o] = UInt8(max(0, min(255, r)))
                img.pixels[o + 1] = UInt8(max(0, min(255, g)))
                img.pixels[o + 2] = UInt8(max(0, min(255, b)))
                img.pixels[o + 3] = 255
            }
        }
        let ui = UIImage(cgImage: img.makeCGImage()!)
        textures[background] = ui
        return ui
    }
}

// MARK: - Scoring

struct BenchTally {
    var total = 0
    var hit = 0
    mutating func add(_ ok: Bool) { total += 1; if ok { hit += 1 } }
    var pct: String { total == 0 ? "n/a" : String(format: "%.1f%%", 100 * Double(hit) / Double(total)) }
    var cell: String { "\(pct) (\(hit)/\(total))" }
}

final class BrickScannerBenchmarkTests: XCTestCase {

    /// Common basic parts present in BOTH the parts catalog and the bundled LDraw library.
    static let benchmarkParts: [String] = [
        "3005", "3004", "3622", "3010", "3009", "3003", "3002", "3001", "2456",
        "3024", "3023", "3623", "3710", "3666", "3022", "3021", "3020", "3795", "3034", "3031",
        "3039", "3040", "3298", "4286",
        "3062b", "4073", "3941", "3700"
    ]

    static let benchmarkColors: [LegoColor] = [
        .red, .blue, .yellow, .green, .black, .white, .gray, .darkGray, .orange,
        .brown, .tan, .darkBlue, .darkGreen, .darkRed, .lime, .purple, .pink, .lightBlue
    ]

    private static func iou(_ a: CGRect, _ b: CGRect) -> Double {
        let i = a.intersection(b)
        guard !i.isNull, i.width > 0, i.height > 0 else { return 0 }
        let inter = Double(i.width * i.height)
        let uni = Double(a.width * a.height + b.width * b.height) - inter
        return uni > 0 ? inter / uni : 0
    }

    private func detect(_ pipeline: BrickClassificationPipeline, _ image: CGImage) -> [BrickClassificationPipeline.BrickDetection] {
        let sem = DispatchSemaphore(value: 0)
        var out: [BrickClassificationPipeline.BrickDetection] = []
        pipeline.detectBricks(in: UIImage(cgImage: image)) { dets in
            out = dets
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 60)
        return out
    }

    func buildDataset(renderer: SyntheticBrickSceneRenderer, singlesPerBackground: Int, pilesPerBackground: Int) -> [BenchScene] {
        var rng = BenchRNG(seed: 0xB51C_2026)
        let parts = Self.benchmarkParts.filter {
            LegoPartsCatalog.shared.piece(byPartNumber: $0) != nil && LDrawLibrary.shared.hasPart($0)
        }
        func pose() -> BenchPose {
            let u = rng.unit()
            return u < 0.7 ? .upright : (u < 0.85 ? .onSide : .upsideDown)
        }
        var colorCursor = 0
        func nextColor() -> LegoColor {
            defer { colorCursor += 1 }
            return Self.benchmarkColors[colorCursor % Self.benchmarkColors.count]
        }
        var scenes: [BenchScene] = []
        for bg in BenchBackground.allCases {
            for _ in 0..<singlesPerBackground {
                let spec = BenchBrickSpec(partNumber: parts[rng.int(parts.count)], color: nextColor(), pose: pose())
                if let s = renderer.render(specs: [spec], background: bg, rng: &rng) { scenes.append(s) }
            }
            for _ in 0..<pilesPerBackground {
                let count = 4 + rng.int(3)
                var specs: [BenchBrickSpec] = []
                for _ in 0..<count {
                    specs.append(BenchBrickSpec(partNumber: parts[rng.int(parts.count)], color: nextColor(), pose: pose()))
                }
                if let s = renderer.render(specs: specs, background: bg, rng: &rng) { scenes.append(s) }
            }
        }
        return scenes
    }

    func testBrickScannerBenchmark() throws {
        let env = ProcessInfo.processInfo.environment
        guard env["BRICK_BENCH"] == "1" else {
            throw XCTSkip("Opt-in: set TEST_RUNNER_BRICK_BENCH=1 to run the brick scanner benchmark")
        }
        guard LDrawLibrary.shared.isAvailable else { throw XCTSkip("LDraw library not bundled") }
        guard let renderer = SyntheticBrickSceneRenderer() else { throw XCTSkip("Metal unavailable") }
        let label = env["BRICK_BENCH_LABEL"] ?? "run"
        let singles = Int(env["BRICK_BENCH_SINGLES"] ?? "") ?? 30
        let piles = Int(env["BRICK_BENCH_PILES"] ?? "") ?? 8

        let started = Date()
        let scenes = buildDataset(renderer: renderer, singlesPerBackground: singles, pilesPerBackground: piles)
        let renderSeconds = Date().timeIntervalSince(started)
        XCTAssertFalse(scenes.isEmpty)

        let pipeline = BrickClassificationPipeline()
        // BRICK_BENCH_LEGACY=1 measures the legacy Vision-proposal path.
        pipeline.useForegroundSegmentation = env["BRICK_BENCH_LEGACY"] != "1"
        pipeline.useStudPatternForBlobs = env["BRICK_BENCH_NOSTUDS"] != "1"
        let catalog = LegoPartsCatalog.shared

        // Tallies.
        var recall50 = BenchTally(), recall30 = BenchTally(), precision50 = BenchTally()
        var countExact = BenchTally()
        var partExact = BenchTally(), footprint = BenchTally(), category = BenchTally()
        var colorExact = BenchTally(), colorFamily = BenchTally()
        var endToEnd = BenchTally()
        var oraclePart = BenchTally(), oracleFootprint = BenchTally(), oracleColor = BenchTally(), oracleVetoed = BenchTally()
        var maskColorOld = BenchTally(), maskColorNew = BenchTally()
        var bySceneType: [String: (BenchTally, BenchTally, BenchTally)] = [:]   // recall, part, color (matched)
        var byBackground: [String: (BenchTally, BenchTally, BenchTally, BenchTally)] = [:] // recall, color, oracleColor, precision
        var byPose: [String: (BenchTally, BenchTally)] = [:] // oracle footprint, oracle part
        var byColor: [String: (BenchTally, BenchTally)] = [:] // oracle color, mask color
        var colorConfusions: [String: Int] = [:]
        var partConfusions: [String: Int] = [:]
        var predictedParts: [String: Int] = [:]
        var detectionsPerImage: [Int] = []
        var pipelineSeconds: Double = 0
        var segmentationImages = 0
        var worstScenes: [(BenchScene, [BrickClassificationPipeline.BrickDetection], Int, String)] = []

        var samples: [(BenchScene, [BrickClassificationPipeline.BrickDetection])] = []

        for scene in scenes {
            let t0 = Date()
            let dets = detect(pipeline, scene.image)
            pipelineSeconds += Date().timeIntervalSince(t0)
            detectionsPerImage.append(dets.count)
            if pipeline.lastStillImagePath == "segmentation" { segmentationImages += 1 }
            dets.forEach { predictedParts[$0.partNumber, default: 0] += 1 }
            countExact.add(dets.count == scene.truths.count)
            if samples.count < 12, (samples.filter { $0.0.background == scene.background }.count < 3) {
                samples.append((scene, dets))
            }

            // Greedy IoU matching.
            var pairs: [(Int, Int, Double)] = []
            for (ti, t) in scene.truths.enumerated() {
                for (di, d) in dets.enumerated() {
                    let v = Self.iou(t.normalizedBox, d.boundingBox)
                    if v > 0 { pairs.append((ti, di, v)) }
                }
            }
            pairs.sort { $0.2 > $1.2 }
            func greedy(_ thr: Double) -> [Int: Int] {
                var usedT = Set<Int>(), usedD = Set<Int>(), m: [Int: Int] = [:]
                for (ti, di, v) in pairs where v >= thr && !usedT.contains(ti) && !usedD.contains(di) {
                    usedT.insert(ti); usedD.insert(di); m[ti] = di
                }
                return m
            }
            let m50 = greedy(0.5)
            let m30 = greedy(0.3)
            for _ in dets.indices { }
            let matchedDets = Set(m50.values)
            for di in dets.indices { precision50.add(matchedDets.contains(di)) }
            let falsePositives = dets.count - matchedDets.count
            if falsePositives >= 2 {
                worstScenes.append((scene, dets, falsePositives, pipeline.lastStillImagePath))
            }

            let gains = IlluminationNormalizer.estimateGrayWorldGains(from: scene.image)
            let bgFamily = pipeline.estimateBackgroundFamily(in: scene.image, gains: gains)
            let imageSize = CGSize(width: scene.image.width, height: scene.image.height)
            let typeKey = scene.isPile ? "Pile (4–6 bricks)" : "Single brick"
            let bgKey = scene.background.rawValue
            var st = bySceneType[typeKey] ?? (BenchTally(), BenchTally(), BenchTally())
            var bt = byBackground[bgKey] ?? (BenchTally(), BenchTally(), BenchTally(), BenchTally())
            for di in dets.indices { bt.3.add(matchedDets.contains(di)) }

            for (ti, truth) in scene.truths.enumerated() {
                guard let gt = catalog.piece(byPartNumber: truth.spec.partNumber) else { continue }
                let gtFoot = Set([gt.dimensions.studsWide, gt.dimensions.studsLong])
                func footOK(_ d: PieceDimensions) -> Bool {
                    Set([d.studsWide, d.studsLong]) == gtFoot && d.heightUnits == gt.dimensions.heightUnits
                        && d.studsWide * d.studsLong == gt.dimensions.studsWide * gt.dimensions.studsLong
                }
                recall50.add(m50[ti] != nil)
                recall30.add(m30[ti] != nil)
                st.0.add(m50[ti] != nil)
                bt.0.add(m50[ti] != nil)
                if let di = m50[ti] {
                    let d = dets[di]
                    let pOK = d.partNumber == gt.partNumber
                    let cOK = d.color == truth.spec.color
                    partExact.add(pOK)
                    footprint.add(footOK(d.dimensions))
                    category.add(d.category == gt.category)
                    colorExact.add(cOK)
                    colorFamily.add(BrickClassificationPipeline.colorFamily(for: d.color) == BrickClassificationPipeline.colorFamily(for: truth.spec.color))
                    st.1.add(pOK)
                    st.2.add(cOK)
                    bt.1.add(cOK)
                    endToEnd.add(pOK && cOK)
                } else {
                    endToEnd.add(false)
                }

                // Oracle box (classification only).
                var pt = byPose[truth.spec.pose.rawValue] ?? (BenchTally(), BenchTally())
                var ct = byColor[truth.spec.color.rawValue] ?? (BenchTally(), BenchTally())
                if let o = pipeline.classifyRegion(cgImage: scene.image, boundingBox: truth.normalizedBox,
                                                   imageSize: imageSize, gains: gains, backgroundFamily: nil) {
                    let pOK = o.partNumber == gt.partNumber
                    let fOK = footOK(o.dimensions)
                    oraclePart.add(pOK)
                    oracleFootprint.add(fOK)
                    oracleColor.add(o.color == truth.spec.color)
                    bt.2.add(o.color == truth.spec.color)
                    ct.0.add(o.color == truth.spec.color)
                    pt.0.add(fOK)
                    pt.1.add(pOK)
                    if o.color != truth.spec.color {
                        colorConfusions["\(truth.spec.color.rawValue) → \(o.color.rawValue)", default: 0] += 1
                    }
                    if !pOK {
                        partConfusions["\(gt.partNumber) \(gt.name) → \(o.partNumber) \(o.name)", default: 0] += 1
                    }
                    oracleVetoed.add(BrickClassificationPipeline.colorFamily(for: o.color) == bgFamily && bgFamily != nil)
                }
                byPose[truth.spec.pose.rawValue] = pt

                // Oracle mask: color rule on the true brick pixels only.
                var sr = 0.0, sg = 0.0, sb = 0.0
                for idx in truth.maskIndices {
                    let o = idx * 4
                    sr += Double(scene.rgba.pixels[o]); sg += Double(scene.rgba.pixels[o + 1]); sb += Double(scene.rgba.pixels[o + 2])
                }
                let cnt = Double(truth.maskIndices.count)
                let (r, g, b) = IlluminationNormalizer.apply(gains, r: CGFloat(sr / cnt / 255), g: CGFloat(sg / cnt / 255), b: CGFloat(sb / cnt / 255))
                let oldColor = pipeline.classifyColorHSL(r: r, g: g, b: b)
                maskColorOld.add(oldColor == truth.spec.color)
                ct.1.add(oldColor == truth.spec.color)
                maskColorNew.add(BenchColorProbe.classify(scene: scene, truth: truth, gains: gains) == truth.spec.color)
                byColor[truth.spec.color.rawValue] = ct
            }
            bySceneType[typeKey] = st
            byBackground[bgKey] = bt
        }

        // MARK: Report
        let totalTruths = scenes.reduce(0) { $0 + $1.truths.count }
        let meanDets = Double(detectionsPerImage.reduce(0, +)) / Double(max(detectionsPerImage.count, 1))
        var md = "# Brick scanner benchmark — `\(label)`\n\n"
        md += "Synthetic LDraw renders, \(scenes.count) images, \(totalTruths) ground-truth bricks, "
        md += "\(Self.benchmarkParts.count) common parts × \(Self.benchmarkColors.count) colors × \(BenchBackground.allCases.count) backgrounds. "
        md += "Seed fixed (deterministic). Render \(String(format: "%.0f", renderSeconds)) s, pipeline \(String(format: "%.2f", pipelineSeconds / Double(scenes.count))) s/image (Simulator).\n\n"
        md += "> Synthetic renders are not camera photos: real-photo accuracy will be lower. Compare versions, don't market these numbers.\n\n"
        md += "## Headline\n\n| Metric | Value |\n|---|---|\n"
        md += "| Detection recall @IoU≥0.5 | \(recall50.cell) |\n"
        md += "| Detection recall @IoU≥0.3 | \(recall30.cell) |\n"
        md += "| Detection precision @IoU≥0.5 | \(precision50.cell) |\n"
        md += "| Mean detections per image (truth mean \(String(format: "%.2f", Double(totalTruths) / Double(scenes.count)))) | \(String(format: "%.2f", meanDets)) |\n"
        md += "| Images with exact brick count | \(countExact.cell) |\n"
        md += "| Part number exact (matched dets) | \(partExact.cell) |\n"
        md += "| Footprint+height exact (matched dets) | \(footprint.cell) |\n"
        md += "| Category exact (matched dets) | \(category.cell) |\n"
        md += "| Color exact (matched dets) | \(colorExact.cell) |\n"
        md += "| Color family (matched dets) | \(colorFamily.cell) |\n"
        md += "| **End-to-end: found + right part + right color (per truth brick)** | **\(endToEnd.cell)** |\n"
        md += "| Oracle box: part number exact | \(oraclePart.cell) |\n"
        md += "| Oracle box: footprint+height exact | \(oracleFootprint.cell) |\n"
        md += "| Oracle box: color exact | \(oracleColor.cell) |\n"
        md += "| Oracle box: color in background family (would be vetoed) | \(oracleVetoed.cell) |\n"
        md += "| Oracle mask: legacy HSL rule on mean brick pixel | \(maskColorOld.cell) |\n"
        md += "| Oracle mask: palette classifier on brick pixels | \(maskColorNew.cell) |\n"
        md += "| Distinct part numbers predicted | \(predictedParts.count) |\n"
        md += "| Images handled by foreground-segmentation path | \(segmentationImages)/\(scenes.count) |\n\n"

        md += "## By scene type\n\n| Scene | Recall@0.5 | Part exact (matched) | Color exact (matched) |\n|---|---|---|---|\n"
        for (k, v) in bySceneType.sorted(by: { $0.key < $1.key }) { md += "| \(k) | \(v.0.cell) | \(v.1.cell) | \(v.2.cell) |\n" }
        md += "\n## By background\n\n| Background | Recall@0.5 | Precision@0.5 | Color exact (matched) | Oracle-box color |\n|---|---|---|---|---|\n"
        for bg in BenchBackground.allCases {
            if let v = byBackground[bg.rawValue] { md += "| \(bg.rawValue) | \(v.0.cell) | \(v.3.cell) | \(v.1.cell) | \(v.2.cell) |\n" }
        }
        md += "\n## By pose (oracle box)\n\n| Pose | Footprint+height | Part exact |\n|---|---|---|\n"
        for p in BenchPose.allCases {
            if let v = byPose[p.rawValue] { md += "| \(p.rawValue) | \(v.0.cell) | \(v.1.cell) |\n" }
        }
        md += "\n## By true color\n\n| Color | Oracle-box color | Oracle-mask legacy rule |\n|---|---|---|\n"
        for c in Self.benchmarkColors {
            if let v = byColor[c.rawValue] { md += "| \(c.rawValue) | \(v.0.cell) | \(v.1.cell) |\n" }
        }
        md += "\n## Top color confusions (oracle box)\n\n"
        for (k, v) in colorConfusions.sorted(by: { $0.value > $1.value }).prefix(15) { md += "- \(k): \(v)\n" }
        md += "\n## Top part confusions (oracle box)\n\n"
        for (k, v) in partConfusions.sorted(by: { $0.value > $1.value }).prefix(15) { md += "- \(k): \(v)\n" }
        md += "\n## Part numbers predicted (all detections)\n\n"
        for (k, v) in predictedParts.sorted(by: { $0.value > $1.value }).prefix(25) {
            md += "- \(k) \(catalog.piece(byPartNumber: k)?.name ?? ""): \(v)\n"
        }

        worstScenes.sort { $0.2 > $1.2 }
        md += "\n## Images with ≥2 false-positive detections\n\n"
        for (scene, _, fp, path) in worstScenes.prefix(15) {
            md += "- \(scene.background.rawValue), \(scene.truths.count) bricks: \(fp) false positives (path: \(path))\n"
        }
        for (scene, dets, _, _) in worstScenes.prefix(4) { samples.append((scene, dets)) }

        print(md)
        let reportsDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("BrickBenchmark/reports", isDirectory: true)
        try? FileManager.default.createDirectory(at: reportsDir, withIntermediateDirectories: true)
        try? md.write(to: reportsDir.appendingPathComponent("brick-benchmark-\(label).md"), atomically: true, encoding: .utf8)

        // Annotated samples (green = truth, red = detection) for checking labels by eye.
        let samplesDir = reportsDir.appendingPathComponent("samples-\(label)", isDirectory: true)
        try? FileManager.default.createDirectory(at: samplesDir, withIntermediateDirectories: true)
        for (i, (scene, dets)) in samples.enumerated() {
            let w = CGFloat(scene.image.width), h = CGFloat(scene.image.height)
            let fmt = UIGraphicsImageRendererFormat()
            fmt.scale = 1
            let img = UIGraphicsImageRenderer(size: CGSize(width: w, height: h), format: fmt).image { ctx in
                UIImage(cgImage: scene.image).draw(in: CGRect(x: 0, y: 0, width: w, height: h))
                let c = ctx.cgContext
                c.setLineWidth(3)
                let attrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 18), .foregroundColor: UIColor.green, .backgroundColor: UIColor.black.withAlphaComponent(0.6)]
                for t in scene.truths {
                    c.setStrokeColor(UIColor.green.cgColor)
                    c.stroke(t.pixelBox)
                    ("\(t.spec.partNumber) \(t.spec.color.rawValue)" as NSString).draw(at: CGPoint(x: t.pixelBox.minX, y: max(0, t.pixelBox.minY - 22)), withAttributes: attrs)
                }
                let rattrs: [NSAttributedString.Key: Any] = [.font: UIFont.boldSystemFont(ofSize: 16), .foregroundColor: UIColor.red, .backgroundColor: UIColor.white.withAlphaComponent(0.7)]
                for d in dets {
                    let r = CGRect(x: d.boundingBox.minX * w, y: (1 - d.boundingBox.maxY) * h, width: d.boundingBox.width * w, height: d.boundingBox.height * h)
                    c.setStrokeColor(UIColor.red.cgColor)
                    c.stroke(r)
                    ("\(d.partNumber) \(d.color.rawValue)" as NSString).draw(at: CGPoint(x: r.minX, y: r.maxY + 2), withAttributes: rattrs)
                }
            }
            if let data = img.pngData() {
                try? data.write(to: samplesDir.appendingPathComponent(String(format: "sample-%02d.png", i)))
            }
        }
    }
}

/// Color probe used by the "oracle mask" row: classifies a brick from its true
/// pixels with the production palette classifier, so the color rule can be
/// judged independently from background separation.
enum BenchColorProbe {
    static func classify(scene: BenchScene, truth: BenchTruth, gains: WhiteBalanceGains) -> LegoColor? {
        var samples: [(CGFloat, CGFloat, CGFloat)] = []
        samples.reserveCapacity(truth.maskIndices.count)
        for idx in truth.maskIndices {
            let o = idx * 4
            samples.append(IlluminationNormalizer.apply(
                gains,
                r: CGFloat(scene.rgba.pixels[o]) / 255,
                g: CGFloat(scene.rgba.pixels[o + 1]) / 255,
                b: CGFloat(scene.rgba.pixels[o + 2]) / 255
            ))
        }
        return BrickColorClassifier.classify(rgbSamples: samples)?.color
    }
}
