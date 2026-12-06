import XCTest
@testable import Bricky

final class ContentModeratorTests: XCTestCase {

    func testAllowsNormalBuildText() {
        XCTAssertFalse(ContentModerator.isObjectionable("My first castle! Built with 240 bricks."))
        XCTAssertFalse(ContentModerator.isObjectionable("Classic assassin tower and Scunthorpe cocktail bar"))
        XCTAssertFalse(ContentModerator.isObjectionable(""))
    }

    func testBlocksProfanityAndVariants() {
        XCTAssertTrue(ContentModerator.isObjectionable("this is shit"))
        XCTAssertTrue(ContentModerator.isObjectionable("What a BITCH"))
        XCTAssertTrue(ContentModerator.isObjectionable("sh1t build"))
        XCTAssertTrue(ContentModerator.isObjectionable("f.u.c.k this"))
        XCTAssertTrue(ContentModerator.isObjectionable("f u c k"))
        XCTAssertTrue(ContentModerator.isObjectionable("fucking awful"))
    }

    func testBlocksThreatsAndPhrases() {
        XCTAssertTrue(ContentModerator.isObjectionable("you should kill yourself"))
        XCTAssertTrue(ContentModerator.isObjectionable("Send nudes"))
    }

    func testValidateThrowsForAnyBadField() {
        XCTAssertNoThrow(try ContentModerator.validate("Castle", "Nice build"))
        XCTAssertThrowsError(try ContentModerator.validate("Castle", "total shit")) {
            XCTAssertEqual($0 as? CommunityError, .objectionableContent)
        }
    }
}

@MainActor
final class CommunitySafetyStoreTests: XCTestCase {

    private func makeStore() -> (CommunitySafetyStore, UserDefaults) {
        let suite = "CommunitySafetyStoreTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (CommunitySafetyStore(defaults: defaults), defaults)
    }

    func testTermsMustBeAcceptedAndPersist() {
        let (store, defaults) = makeStore()
        XCTAssertFalse(store.hasAcceptedTerms)
        store.acceptTerms()
        XCTAssertTrue(store.hasAcceptedTerms)
        XCTAssertTrue(CommunitySafetyStore(defaults: defaults).hasAcceptedTerms)
    }

    func testBlockingHidesUserAndPersists() {
        let (store, defaults) = makeStore()
        XCTAssertTrue(store.shouldShow(contentId: "p1", authorId: "u1", texts: ["nice"]))
        store.block(userId: "u1")
        XCTAssertFalse(store.shouldShow(contentId: "p1", authorId: "u1", texts: ["nice"]))
        XCTAssertTrue(CommunitySafetyStore(defaults: defaults).isBlocked("u1"))
        store.unblock(userId: "u1")
        XCTAssertTrue(store.shouldShow(contentId: "p1", authorId: "u1", texts: ["nice"]))
    }

    func testReportedContentIsHidden() {
        let (store, _) = makeStore()
        store.hide(contentId: "c9")
        XCTAssertFalse(store.shouldShow(contentId: "c9", authorId: "u2", texts: ["fine"]))
        XCTAssertTrue(store.shouldShow(contentId: "c10", authorId: "u2", texts: ["fine"]))
    }

    func testObjectionableIncomingContentIsHidden() {
        let (store, _) = makeStore()
        XCTAssertFalse(store.shouldShow(contentId: "c1", authorId: "u3", texts: ["you piece of shit"]))
    }
}
