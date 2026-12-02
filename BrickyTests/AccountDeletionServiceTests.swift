import XCTest
@testable import Bricky

@MainActor
final class AccountDeletionServiceTests: XCTestCase {

    private final class FakeCommunity: CommunityDataDeleting {
        var deletedUserIds: [String] = []
        var error: Error?
        func deleteAllUserData(userId: String) async throws {
            if let error { throw error }
            deletedUserIds.append(userId)
        }
    }

    private struct Boom: LocalizedError {
        var errorDescription: String? { "network down" }
    }

    private func signedInAuth() -> AuthenticationService {
        let auth = AuthenticationService.shared
        auth.userIdentifier = "apple-user-1"
        auth.displayName = "Test Builder"
        auth.isSignedIn = true
        UserDefaults.standard.set("apple-user-1", forKey: "appleUserIdentifier")
        return auth
    }

    func testDeleteAccountErasesServerDataThenSignsOut() async {
        let auth = signedInAuth()
        let fake = FakeCommunity()
        let service = AccountDeletionService(community: fake, auth: auth)

        let ok = await service.deleteAccount()

        XCTAssertTrue(ok)
        XCTAssertEqual(fake.deletedUserIds, ["apple-user-1"])
        XCTAssertFalse(auth.isSignedIn)
        XCTAssertNil(auth.userIdentifier)
        XCTAssertNil(UserDefaults.standard.string(forKey: "appleUserIdentifier"))
        XCTAssertEqual(service.state, .idle)
    }

    func testFailedServerDeletionKeepsUserSignedInAndSurfacesError() async {
        let auth = signedInAuth()
        let fake = FakeCommunity()
        fake.error = Boom()
        let service = AccountDeletionService(community: fake, auth: auth)

        let ok = await service.deleteAccount()

        XCTAssertFalse(ok)
        XCTAssertTrue(auth.isSignedIn, "must stay signed in so the user can retry")
        XCTAssertEqual(auth.userIdentifier, "apple-user-1")
        if case .failed(let message) = service.state {
            XCTAssertTrue(message.contains("network down"))
        } else {
            XCTFail("expected failed state")
        }

        service.dismissError()
        XCTAssertEqual(service.state, .idle)
        auth.signOut()
    }

    func testDeleteAccountWhenSignedOutDoesNothing() async {
        let auth = AuthenticationService.shared
        auth.signOut()
        let fake = FakeCommunity()
        let service = AccountDeletionService(community: fake, auth: auth)

        let ok = await service.deleteAccount()

        XCTAssertFalse(ok)
        XCTAssertTrue(fake.deletedUserIds.isEmpty)
    }
}
