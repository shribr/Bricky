import XCTest
@testable import Bricky

final class ClipEmbeddingServiceTests: XCTestCase {

    /// The bundled index must load and stay self-consistent. Guards the
    /// photo-intake tool (Tools/minifig-intake), which appends rows to it.
    func testShippedClipIndexLoadsAndRealPhotoRowsAreLast() throws {
        let index = ClipEmbeddingIndex.shared
        XCTAssertTrue(index.isAvailable, "clip_embeddings_index.json / .bin failed to load")
        let url = try XCTUnwrap(Bundle.main.url(forResource: "clip_embeddings_index", withExtension: "json", subdirectory: "ClipEmbeddings")
            ?? Bundle.main.url(forResource: "clip_embeddings_index", withExtension: "json"))
        let meta = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        let count = try XCTUnwrap(meta["count"] as? Int)
        let sources = try XCTUnwrap(meta["sources"] as? [String: Int])
        XCTAssertEqual(sources.values.reduce(0, +), count, "source counts must add up to the row count")
        XCTAssertEqual(index.realPhotoRows.count, sources["real_photo"] ?? 0)
        XCTAssertEqual(index.realPhotoRows.upperBound, count, "real-photo rows must be the last rows")
    }

    func testMergeHitsKeepsBestCosineAcrossLivePhotoCrops() {
        let merged = ClipEmbeddingService.mergeHits(
            [
                [
                    ClipEmbeddingIndex.Hit(figureId: "fig-a", cosine: 0.31),
                    ClipEmbeddingIndex.Hit(figureId: "fig-b", cosine: 0.52)
                ],
                [
                    ClipEmbeddingIndex.Hit(figureId: "fig-a", cosine: 0.68),
                    ClipEmbeddingIndex.Hit(figureId: "fig-c", cosine: 0.44)
                ]
            ],
            topK: 3
        )

        XCTAssertEqual(merged.map(\.figureId), ["fig-a", "fig-b", "fig-c"])
        XCTAssertEqual(merged.first?.cosine ?? 0, Float(0.68), accuracy: 0.001)
    }

    func testMergeHitsHonorsTopK() {
        let merged = ClipEmbeddingService.mergeHits(
            [
                [
                    ClipEmbeddingIndex.Hit(figureId: "fig-a", cosine: 0.31),
                    ClipEmbeddingIndex.Hit(figureId: "fig-b", cosine: 0.52),
                    ClipEmbeddingIndex.Hit(figureId: "fig-c", cosine: 0.44)
                ]
            ],
            topK: 2
        )

        XCTAssertEqual(merged.map(\.figureId), ["fig-b", "fig-c"])
    }
}