import Foundation

// MARK: - Errors

/// Errors raised by community safeguards (App Review guideline 1.2).
enum CommunityError: LocalizedError, Equatable {
    case termsNotAccepted
    case objectionableContent

    var errorDescription: String? {
        switch self {
        case .termsNotAccepted:
            return "Please accept the Community Guidelines before posting or commenting."
        case .objectionableContent:
            return "This text contains language that isn't allowed in the community. Please edit it and try again."
        }
    }
}

// MARK: - Content filter

/// On-device filter for objectionable text. Used both to block users from
/// publishing such text and to hide it when it arrives from other users.
///
/// Matching is token-based (so "class" and "Scunthorpe" are fine) and survives
/// common evasions: case, accents, leetspeak ("a$$"), and letters separated by
/// punctuation or spaces ("f u c k").
enum ContentModerator {

    /// Single words (matched with optional plural/verb suffixes).
    private static let blockedWords: Set<String> = [
        "fuck", "shit", "bitch", "asshole", "bastard", "dick", "cunt", "whore", "slut",
        "pussy", "cock", "piss", "twat", "wanker", "bollocks",
        "nigger", "nigga", "faggot", "fag", "retard", "tranny", "spic", "chink", "kike", "coon",
        "nazi", "rape", "rapist", "pedo", "pedophile", "paedo", "molest", "porn", "nude", "nudes",
        "kys", "suicide"
    ]

    /// Multi-word phrases, matched on the normalized, space-joined text.
    private static let blockedPhrases: [String] = [
        "kill yourself", "kill your self", "go die", "hang yourself", "i will kill you",
        "i will find you", "send nudes", "white power", "heil hitler", "child porn"
    ]

    private static let suffixes = ["", "s", "es", "ed", "ing", "er", "ers", "y"]

    private static let leetMap: [Character: Character] = [
        "0": "o", "1": "i", "3": "e", "4": "a", "5": "s", "7": "t", "8": "b",
        "@": "a", "$": "s", "!": "i", "+": "t"
    ]

    /// True when `text` contains objectionable language.
    static func isObjectionable(_ text: String) -> Bool {
        let normalized = normalize(text)
        guard !normalized.isEmpty else { return false }

        let tokens = normalized.split(separator: " ").map(String.init)
        for token in tokens where matchesBlockedWord(token) { return true }

        let padded = " " + tokens.joined(separator: " ") + " "
        for phrase in blockedPhrases where padded.contains(" \(phrase) ") { return true }

        // Letters spread out one per token ("f u c k"): re-join runs of
        // single-character tokens and test them as words.
        var run = ""
        for token in tokens + [""] {
            if token.count == 1 {
                run += token
            } else {
                if run.count >= 3, matchesBlockedWord(run) { return true }
                run = ""
            }
        }
        return false
    }

    /// Throws `CommunityError.objectionableContent` if any field is objectionable.
    static func validate(_ fields: String...) throws {
        for field in fields where isObjectionable(field) {
            throw CommunityError.objectionableContent
        }
    }

    private static func matchesBlockedWord(_ token: String) -> Bool {
        if blockedWords.contains(token) { return true }
        for suffix in suffixes where !suffix.isEmpty && token.hasSuffix(suffix) {
            if blockedWords.contains(String(token.dropLast(suffix.count))) { return true }
        }
        return false
    }

    /// Lowercases, strips accents, maps leetspeak, and turns every other
    /// non-letter into a single space.
    static func normalize(_ text: String) -> String {
        let folded = text.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        var out = ""
        var lastWasSpace = true
        for ch in folded.lowercased() {
            let mapped = leetMap[ch] ?? ch
            if mapped.isLetter {
                out.append(mapped)
                lastWasSpace = false
            } else if !lastWasSpace {
                out.append(" ")
                lastWasSpace = true
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - Report reasons

enum ReportReason: String, CaseIterable, Identifiable {
    case harassment = "Harassment or bullying"
    case hate = "Hate speech"
    case sexual = "Sexual or inappropriate content"
    case violence = "Violence or threats"
    case spam = "Spam"
    case other = "Something else"

    var id: String { rawValue }
}

// MARK: - Safety store

/// Persists the user's community-safety state on device: acceptance of the
/// Community Guidelines, blocked users, and content they have reported (hidden
/// immediately, ahead of moderator review).
@MainActor
final class CommunitySafetyStore: ObservableObject {
    static let shared = CommunitySafetyStore()

    /// Bump when the guidelines change materially to re-prompt every user.
    static let currentTermsVersion = 1

    private enum Key {
        static let acceptedVersion = "community.acceptedTermsVersion"
        static let blockedUsers = "community.blockedUserIds"
        static let hiddenContent = "community.hiddenContentIds"
    }

    private let defaults: UserDefaults

    @Published private(set) var hasAcceptedTerms: Bool
    @Published private(set) var blockedUserIds: Set<String>
    @Published private(set) var hiddenContentIds: Set<String>

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        hasAcceptedTerms = defaults.integer(forKey: Key.acceptedVersion) >= Self.currentTermsVersion
        blockedUserIds = Set(defaults.stringArray(forKey: Key.blockedUsers) ?? [])
        hiddenContentIds = Set(defaults.stringArray(forKey: Key.hiddenContent) ?? [])
    }

    func acceptTerms() {
        defaults.set(Self.currentTermsVersion, forKey: Key.acceptedVersion)
        hasAcceptedTerms = true
    }

    func block(userId: String) {
        blockedUserIds.insert(userId)
        defaults.set(Array(blockedUserIds), forKey: Key.blockedUsers)
    }

    func unblock(userId: String) {
        blockedUserIds.remove(userId)
        defaults.set(Array(blockedUserIds), forKey: Key.blockedUsers)
    }

    func hide(contentId: String) {
        hiddenContentIds.insert(contentId)
        defaults.set(Array(hiddenContentIds), forKey: Key.hiddenContent)
    }

    func isBlocked(_ userId: String) -> Bool { blockedUserIds.contains(userId) }

    /// Whether another user's content should be shown to this user.
    func shouldShow(contentId: String, authorId: String, texts: [String]) -> Bool {
        if blockedUserIds.contains(authorId) || hiddenContentIds.contains(contentId) { return false }
        return !texts.contains { ContentModerator.isObjectionable($0) }
    }
}
