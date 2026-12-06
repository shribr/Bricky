// Minifigure photo intake: turn your own photos into verified test data and
// index entries for Bricky's minifigure scanner.
//
//   swift Tools/minifig-intake/intake.swift prepare [--brickognize]
//   swift Tools/minifig-intake/intake.swift apply [results.json]
//
// prepare: for every photo in images/figurines/inbox/, runs the same offline
//   recognition the app runs on a device (Vision foreground cutout on white →
//   bundled CoreML CLIP model → bundled CLIP index), collects the top 5
//   candidates, and writes + opens images/figurines/inbox/review.html.
//   --brickognize also asks the Brickognize cloud API (uploads each photo).
//
// apply: reads the results file saved from the review sheet (default: newest
//   ~/Downloads/minifig-labels-*.json) and, for each photo confirmed with a
//   Rebrickable id (fig-NNNNNN):
//     - moves it from the inbox to images/figurines/
//     - records it in Tools/dinov2-embeddings/real_photos/mapping.json
//       with an owner_review entry
//     - copies it into the benchmark set (real_photos/eval/variants/<fig>/)
//     - appends its embedding to the app's CLIP index as a real_photo row
//   "Can't tell" photos move to inbox/ambiguous/; photos confirmed with only a
//   BrickLink id move to inbox/needs-rebrickable-id/ (the app's catalog uses
//   Rebrickable ids). Unchecked photos stay in the inbox.
//
// Run from the repository root.
import Foundation
import CoreML
import Vision
import CoreImage
import Accelerate
import AppKit

let fm = FileManager.default
let root = URL(fileURLWithPath: fm.currentDirectoryPath)
let resources = root.appendingPathComponent("Bricky/Resources")
let inbox = root.appendingPathComponent("images/figurines/inbox")
let figurines = root.appendingPathComponent("images/figurines")
let realPhotos = root.appendingPathComponent("Tools/dinov2-embeddings/real_photos")
let mappingURL = realPhotos.appendingPathComponent("mapping.json")
let indexJSON = resources.appendingPathComponent("ClipEmbeddings/clip_embeddings_index.json")
let indexBin = resources.appendingPathComponent("ClipEmbeddings/clip_embeddings.bin")
let template = root.appendingPathComponent("Tools/minifig-intake/review-template.html")
let imageExts: Set<String> = ["jpg", "jpeg", "png", "heic"]
let ci = CIContext()

func fail(_ msg: String) -> Never {
    FileHandle.standardError.write((msg + "\n").data(using: .utf8)!)
    exit(1)
}
guard fm.fileExists(atPath: indexJSON.path) else { fail("Run this from the Bricky repository root.") }

// MARK: - Catalog

struct Figure { let name: String; let img: String }
func loadCatalog() -> [String: Figure] {
    let data = try! Data(contentsOf: resources.appendingPathComponent("MinifigureCatalog.json"))
    let json = try! JSONSerialization.jsonObject(with: data)
    let rows = (json as? [[String: Any]]) ?? ((json as? [String: Any])?["figures"] as? [[String: Any]]) ?? []
    var out: [String: Figure] = [:]
    for r in rows {
        guard let id = r["id"] as? String else { continue }
        out[id] = Figure(name: r["name"] as? String ?? id, img: (r["imgURL"] as? String) ?? (r["imageURL"] as? String) ?? "")
    }
    return out
}

// MARK: - Index

struct Index { var meta: [String: Any]; var ids: [String]; var dim: Int; var matrix: [Float16] }
func loadIndex() -> Index {
    let meta = try! JSONSerialization.jsonObject(with: Data(contentsOf: indexJSON)) as! [String: Any]
    let ids = meta["ids"] as! [String], dim = meta["dim"] as! Int
    let bin = try! Data(contentsOf: indexBin)
    guard bin.count == ids.count * dim * 2 else { fail("CLIP index size mismatch; not touching it.") }
    let matrix = bin.withUnsafeBytes { Array($0.bindMemory(to: Float16.self)) }
    return Index(meta: meta, ids: ids, dim: dim, matrix: matrix)
}

// MARK: - Model (same CoreML CLIP the app ships)

func loadModel() -> VNCoreMLModel {
    let cache = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("LegoClipVision.mlmodelc")
    let compiled: URL
    if fm.fileExists(atPath: cache.path) {
        compiled = cache
    } else {
        let tmp = try! MLModel.compileModel(at: resources.appendingPathComponent("LegoClipVision.mlpackage"))
        try? fm.removeItem(at: cache)
        try! fm.moveItem(at: tmp, to: cache)
        compiled = cache
    }
    return try! VNCoreMLModel(for: MLModel(contentsOf: compiled))
}

func embed(_ img: CGImage, model: VNCoreMLModel) -> [Float]? {
    let req = VNCoreMLRequest(model: model)
    req.imageCropAndScaleOption = .centerCrop
    try? VNImageRequestHandler(cgImage: img).perform([req])
    guard let arr = (req.results?.first as? VNCoreMLFeatureValueObservation)?.featureValue.multiArrayValue else { return nil }
    var v = (0..<arr.count).map { Float(truncating: arr[$0]) }
    var n: Float = 0
    vDSP_svesq(v, 1, &n, vDSP_Length(v.count))
    n = max(sqrt(n), 1e-8)
    v = v.map { $0 / n }
    return v
}

/// Mirrors MinifigureSubjectIsolator's Vision path: figure on white, cropped
/// with a 6% margin, padded to a square.
func visionCutout(_ cg: CGImage) -> CGImage? {
    let req = VNGenerateForegroundInstanceMaskRequest()
    let handler = VNImageRequestHandler(cgImage: cg)
    guard (try? handler.perform([req])) != nil, let obs = req.results?.first, !obs.allInstances.isEmpty,
          let maskBuf = try? obs.generateScaledMaskForImage(forInstances: obs.allInstances, from: handler) else { return nil }
    let src = CIImage(cgImage: cg), mask = CIImage(cvPixelBuffer: maskBuf)
    let blended = src.applyingFilter("CIBlendWithMask", parameters: [
        kCIInputBackgroundImageKey: CIImage(color: .white).cropped(to: src.extent), kCIInputMaskImageKey: mask])
    let w = 128, h = 128
    var bytes = [UInt8](repeating: 0, count: w * h * 4)
    ci.render(mask.transformed(by: .init(scaleX: CGFloat(w) / src.extent.width, y: CGFloat(h) / src.extent.height)),
              toBitmap: &bytes, rowBytes: w * 4, bounds: CGRect(x: 0, y: 0, width: w, height: h),
              format: .RGBA8, colorSpace: CGColorSpaceCreateDeviceRGB())
    var minX = w, minY = h, maxX = -1, maxY = -1
    for y in 0..<h { for x in 0..<w where bytes[(y * w + x) * 4] > 127 {
        minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y) } }
    guard maxX >= minX else { return nil }
    let sx = src.extent.width / CGFloat(w), sy = src.extent.height / CGFloat(h)
    let box = CGRect(x: CGFloat(minX) * sx, y: CGFloat(h - 1 - maxY) * sy,
                     width: CGFloat(maxX - minX + 1) * sx, height: CGFloat(maxY - minY + 1) * sy)
    let c = box.insetBy(dx: -max(box.width, box.height) * 0.06, dy: -max(box.width, box.height) * 0.06)
    let side = max(c.width, c.height)
    let sq = CGRect(x: c.midX - side / 2, y: c.midY - side / 2, width: side, height: side).integral
    return ci.createCGImage(blended.composited(over: CIImage(color: .white)).cropped(to: sq), from: sq)
}

func loadCG(_ url: URL) -> CGImage? {
    NSImage(contentsOf: url)?.cgImage(forProposedRect: nil, context: nil, hints: nil)
}

/// The embedding the app would compute for this photo on a device.
func deviceEmbedding(_ url: URL, model: VNCoreMLModel) -> [Float]? {
    guard let cg = loadCG(url) else { return nil }
    return embed(visionCutout(cg) ?? cg, model: model)
}

func topFigures(_ q: [Float], index: Index, k: Int) -> [String] {
    var best: [String: Float] = [:]
    var row = [Float](repeating: 0, count: index.dim)
    for r in 0..<index.ids.count {
        for i in 0..<index.dim { row[i] = Float(index.matrix[r * index.dim + i]) }
        var d: Float = 0
        vDSP_dotpr(row, 1, q, 1, &d, vDSP_Length(index.dim))
        if d > (best[index.ids[r]] ?? -2) { best[index.ids[r]] = d }
    }
    return best.sorted { $0.value > $1.value }.prefix(k).map(\.key)
}

// MARK: - Brickognize (opt-in)

func brickognize(_ url: URL) -> [[String: Any]] {
    let tmp = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("intake-query.jpg")
    let sips = Process()
    sips.executableURL = URL(fileURLWithPath: "/usr/bin/sips")
    sips.arguments = ["-Z", "1024", "-s", "format", "jpeg", "-s", "formatOptions", "80", url.path, "--out", tmp.path]
    sips.standardOutput = FileHandle.nullDevice; sips.standardError = FileHandle.nullDevice
    try? sips.run(); sips.waitUntilExit()
    let curl = Process(), pipe = Pipe()
    curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
    curl.arguments = ["-s", "-m", "40", "-A", "LegoScannerIntake/1.0",
                      "-F", "query_image=@\(tmp.path);type=image/jpeg", "https://api.brickognize.com/predict/figs/"]
    curl.standardOutput = pipe
    try? curl.run(); curl.waitUntilExit()
    let data = pipe.fileHandleForReading.readDataToEndOfFile()
    Thread.sleep(forTimeInterval: 1.5) // be gentle with the free API
    return ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["items"] as? [[String: Any]] ?? []
}

// MARK: - prepare

func prepare(useBrickognize: Bool) {
    try? fm.createDirectory(at: inbox, withIntermediateDirectories: true)
    let photos = ((try? fm.contentsOfDirectory(at: inbox, includingPropertiesForKeys: nil)) ?? [])
        .filter { imageExts.contains($0.pathExtension.lowercased()) }
        .sorted { $0.lastPathComponent < $1.lastPathComponent }
    guard !photos.isEmpty else {
        print("No photos in \(inbox.path). Drop .jpg/.jpeg/.png/.heic files there and run prepare again.")
        return
    }
    let catalog = loadCatalog(), index = loadIndex(), model = loadModel()
    var rows: [[String: Any]] = []
    for (n, url) in photos.enumerated() {
        print("[\(n + 1)/\(photos.count)] \(url.lastPathComponent)")
        var cands: [[String: Any]] = []
        func add(_ id: String, _ name: String, _ img: String, _ src: String, _ link: String) {
            if let i = cands.firstIndex(where: { ($0["id"] as? String) == id }) {
                cands[i]["src"] = "\(cands[i]["src"] as! String) · \(src)"
            } else {
                cands.append(["id": id, "name": name, "img": img, "src": src, "link": link])
            }
        }
        let top = deviceEmbedding(url, model: model).map { topFigures($0, index: index, k: 5) } ?? []
        for (i, id) in top.enumerated() {
            let f = catalog[id]
            add(id, f?.name ?? id, f?.img ?? "", "Offline scanner #\(i + 1)", "https://rebrickable.com/minifigs/\(id)/")
        }
        if useBrickognize {
            for (i, item) in brickognize(url).prefix(3).enumerated() {
                guard let id = item["id"] as? String else { continue }
                add(id, item["name"] as? String ?? id, item["img_url"] as? String ?? "https://img.bricklink.com/ItemImage/MN/0/\(id).png",
                    "Brickognize #\(i + 1)", "https://www.bricklink.com/v2/catalog/catalogitem.page?M=\(id)")
            }
        }
        // A BrickLink id at the start of the filename (e.g. sp002_blacktron.jpg).
        let name = url.lastPathComponent
        if let r = name.range(of: #"^[a-z]{2,6}\d{3,4}[a-z]?(?=_)"#, options: .regularExpression) {
            let bl = String(name[r])
            add(bl, "BrickLink \(bl) (from filename)", "https://img.bricklink.com/ItemImage/MN/0/\(bl).png",
                "Filename ID", "https://www.bricklink.com/v2/catalog/catalogitem.page?M=\(bl)")
        }
        rows.append(["file": name, "name": name, "label": top.first ?? "", "candidates": cands])
    }
    let batch = ISO8601DateFormatter().string(from: Date()).prefix(19).replacingOccurrences(of: ":", with: "")
    let json = String(data: try! JSONSerialization.data(withJSONObject: rows), encoding: .utf8)!
    let html = try! String(contentsOf: template, encoding: .utf8)
        .replacingOccurrences(of: "__DATA__", with: json)
        .replacingOccurrences(of: "__BATCH__", with: "\"\(batch)\"")
    let out = inbox.appendingPathComponent("review.html")
    try! html.write(to: out, atomically: true, encoding: .utf8)
    print("\nWrote \(out.path)\nOpening it. When done, press Save results file, then run:\n  swift Tools/minifig-intake/intake.swift apply")
    NSWorkspace.shared.open(out)
}

// MARK: - apply

func apply(resultsArg: String?) {
    let resultsURL: URL
    if let a = resultsArg {
        resultsURL = URL(fileURLWithPath: a)
    } else {
        let downloads = fm.homeDirectoryForCurrentUser.appendingPathComponent("Downloads")
        let files = ((try? fm.contentsOfDirectory(at: downloads, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [])
            .filter { $0.lastPathComponent.hasPrefix("minifig-labels-") && $0.pathExtension == "json" }
        guard let newest = files.max(by: {
            ((try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
                < ((try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast)
        }) else { fail("No ~/Downloads/minifig-labels-*.json found. Pass the results file path.") }
        resultsURL = newest
    }
    print("Applying \(resultsURL.path)")
    guard let results = try? JSONSerialization.jsonObject(with: Data(contentsOf: resultsURL)) as? [[String: Any]] else {
        fail("Couldn't read \(resultsURL.path) as review results.")
    }

    var mapping = (try? JSONSerialization.jsonObject(with: Data(contentsOf: mappingURL)) as? [[String: Any]]) ?? []
    var index = loadIndex()
    let model = loadModel()
    let today: String = { let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"; return f.string(from: Date()) }()
    var added = 0, ambiguous = 0, needsId = 0, skipped = 0

    func moveOut(_ src: URL, to dir: URL) {
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let dst = dir.appendingPathComponent(src.lastPathComponent)
        try? fm.removeItem(at: dst)
        try! fm.moveItem(at: src, to: dst)
    }

    for r in results {
        guard let name = r["photo"] as? String else { continue }
        let src = inbox.appendingPathComponent((name as NSString).lastPathComponent)
        guard fm.fileExists(atPath: src.path) else { skipped += 1; continue }
        let verdict = r["verdict"] as? String ?? "unchecked"
        let id = (r["correct_id"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let note = r["note"] as? String ?? ""
        switch verdict {
        case "ambiguous":
            moveOut(src, to: inbox.appendingPathComponent("ambiguous")); ambiguous += 1
        case "confirmed", "corrected":
            guard !id.isEmpty else { skipped += 1; continue }
            guard id.hasPrefix("fig-") else {
                moveOut(src, to: inbox.appendingPathComponent("needs-rebrickable-id")); needsId += 1
                print("  \(name): \(id) is a BrickLink id; find its fig-NNNNNN on rebrickable.com and re-check it.")
                continue
            }
            if fm.fileExists(atPath: figurines.appendingPathComponent(src.lastPathComponent).path) {
                print("  \(name): a photo with this name is already filed; rename it and re-run. Skipped.")
                skipped += 1; continue
            }
            guard let vec = deviceEmbedding(src, model: model), vec.count == index.dim else {
                print("  \(name): couldn't embed this image. Skipped."); skipped += 1; continue
            }
            // 1. Index row (appended last, like the other real_photo rows).
            index.ids.append(id)
            index.matrix.append(contentsOf: vec.map { Float16($0) })
            // 2. Benchmark copy.
            let evalDir = realPhotos.appendingPathComponent("eval/variants/\(id)")
            try? fm.createDirectory(at: evalDir, withIntermediateDirectories: true)
            try? fm.removeItem(at: evalDir.appendingPathComponent(src.lastPathComponent))
            try! fm.copyItem(at: src, to: evalDir.appendingPathComponent(src.lastPathComponent))
            // 3. Original into images/figurines/.
            moveOut(src, to: figurines)
            // 4. mapping.json record.
            var review: [String: Any] = ["verdict": verdict, "date": today, "source": "intake"]
            if let first = r["current_label"] as? String, !first.isEmpty { review["scanner_first_guess"] = first }
            if !note.isEmpty { review["note"] = note }
            mapping.removeAll { ($0["filename"] as? String) == src.lastPathComponent }
            mapping.append(["filename": src.lastPathComponent, "figure_id": id, "confident": true, "owner_review": review])
            added += 1
        default:
            skipped += 1
        }
    }

    if added > 0 {
        var meta = index.meta
        meta["ids"] = index.ids
        meta["count"] = index.ids.count
        var sources = meta["sources"] as? [String: Any] ?? [:]
        sources["real_photo"] = (sources["real_photo"] as? Int ?? 0) + added
        meta["sources"] = sources
        let bin = index.matrix.withUnsafeBufferPointer { Data(buffer: $0) }
        try! bin.write(to: indexBin, options: .atomic)
        try! JSONSerialization.data(withJSONObject: meta).write(to: indexJSON, options: .atomic)
        try! JSONSerialization.data(withJSONObject: mapping, options: [.prettyPrinted, .sortedKeys]).write(to: mappingURL, options: .atomic)
    }
    print("""

    Added \(added) photo(s) to the index, benchmark and mapping.json.
    Ambiguous: \(ambiguous) (moved to inbox/ambiguous/)
    Need a Rebrickable id: \(needsId) (moved to inbox/needs-rebrickable-id/)
    Left in inbox / skipped: \(skipped)
    """)
    if added > 0 {
        print("Rebuild the app to ship the updated index. Benchmark: run ScannerGroundTruthHarnessTests.")
    }
}

// MARK: - main

let args = Array(CommandLine.arguments.dropFirst())
switch args.first {
case "prepare": prepare(useBrickognize: args.contains("--brickognize"))
case "apply": apply(resultsArg: args.dropFirst().first)
default:
    print("""
    usage:
      swift Tools/minifig-intake/intake.swift prepare [--brickognize]
      swift Tools/minifig-intake/intake.swift apply [path/to/minifig-labels-….json]
    """)
}
