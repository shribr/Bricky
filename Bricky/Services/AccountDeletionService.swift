import Foundation

/// Removes a user's server-side community data. Abstracted so the deletion
/// flow can be tested without CloudKit.
protocol CommunityDataDeleting {
    func deleteAllUserData(userId: String) async throws
}

extension CloudKitCommunityService: CommunityDataDeleting {}

/// Coordinates in-app account deletion (App Review guideline 5.1.1(v)).
///
/// Order is deliberate: server-side data is erased first, and the local
/// session is only cleared once that succeeds. If the network call fails the
/// user stays signed in and can retry, so the app never claims a deletion that
/// did not happen.
@MainActor
final class AccountDeletionService: ObservableObject {
    static let shared = AccountDeletionService()

    enum State: Equatable {
        case idle
        case deleting
        case failed(String)
    }

    @Published private(set) var state: State = .idle

    private let community: CommunityDataDeleting
    private let auth: AuthenticationService

    init(
        community: CommunityDataDeleting = CloudKitCommunityService.shared,
        auth: AuthenticationService = .shared
    ) {
        self.community = community
        self.auth = auth
    }

    /// Returns true when the account was fully deleted and the user signed out.
    @discardableResult
    func deleteAccount() async -> Bool {
        guard state != .deleting, let userId = auth.userIdentifier else { return false }
        state = .deleting
        do {
            try await community.deleteAllUserData(userId: userId)
        } catch {
            state = .failed("We couldn't delete your account. Check your connection and try again. (\(error.localizedDescription))")
            return false
        }
        auth.clearAccountData()
        state = .idle
        return true
    }

    func dismissError() {
        if case .failed = state { state = .idle }
    }
}
