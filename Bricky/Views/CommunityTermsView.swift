import SwiftUI

/// Community Guidelines (EULA) the user must accept before they can view or
/// publish community content. Required by App Review guideline 1.2.
struct CommunityTermsView: View {
    @ObservedObject private var safety = CommunitySafetyStore.shared
    @State private var showFullTerms = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Image(systemName: "hand.raised.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(Color.legoBlue)
                Text("Community Guidelines")
                    .font(.title2.bold())
                Text("Bricky's community is for sharing LEGO builds. To join, you agree to these terms:")
                    .foregroundStyle(.secondary)

                VStack(alignment: .leading, spacing: 10) {
                    rule("No tolerance for objectionable content or abusive users. This includes harassment, hate speech, threats, sexual content, and spam.")
                    rule("Only share content you have the right to share.")
                    rule("Posts and comments are screened automatically. Content that breaks these rules can't be published.")
                    rule("You can report any post or comment, and block any user, at any time.")
                    rule("We review reports within 24 hours. Offending content is removed, and users who post it are removed from the community.")
                }

                Button("Read the full Terms of Use") { showFullTerms = true }
                    .font(.subheadline)

                Button {
                    safety.acceptTerms()
                } label: {
                    Text("I Agree")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .tint(Color.legoBlue)
                .controlSize(.large)
                .accessibilityIdentifier("acceptCommunityTermsButton")
            }
            .padding()
        }
        .sheet(isPresented: $showFullTerms) {
            NavigationStack {
                ScrollView {
                    Text(Self.fullTermsText).padding()
                }
                .navigationTitle("Terms of Use")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { showFullTerms = false }
                    }
                }
            }
        }
    }

    private func rule(_ text: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.legoBlue)
            Text(text).font(.subheadline)
        }
    }

    static let fullTermsText = """
    Community Terms of Use

    By using the Bricky community you agree that there is no tolerance for objectionable content or abusive users. You will not post or send content that is harassing, hateful, threatening, sexually explicit, violent, illegal, or spam, and you will not abuse other users.

    You are responsible for what you post and confirm you have the right to share it. Bricky screens text automatically and may remove any content and suspend or remove any user at its discretion.

    Users can report content and block other users in the app. Reports are reviewed within 24 hours; content that violates these terms is removed and the user who posted it is ejected from the community.

    Deleting your account (Settings, Account, Delete Account) permanently removes your community profile, posts, comments, likes and follows.
    """
}

/// Shows `content` only once the user has accepted the Community Guidelines.
private struct RequiresCommunityTerms: ViewModifier {
    @ObservedObject private var safety = CommunitySafetyStore.shared

    func body(content: Content) -> some View {
        if safety.hasAcceptedTerms {
            content
        } else {
            CommunityTermsView()
        }
    }
}

extension View {
    func requiresCommunityTerms() -> some View {
        modifier(RequiresCommunityTerms())
    }
}

/// Sheet for reporting a post or comment.
struct ReportContentSheet: View {
    let contentType: String
    let contentId: String
    let authorId: String
    var onDone: () -> Void = {}

    @Environment(\.dismiss) private var dismiss
    @State private var reason: ReportReason = .harassment
    @State private var details = ""
    @State private var isSending = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Why are you reporting this?") {
                    Picker("Reason", selection: $reason) {
                        ForEach(ReportReason.allCases) { Text($0.rawValue).tag($0) }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                Section("Details (optional)") {
                    TextField("Tell us more", text: $details, axis: .vertical)
                        .lineLimit(1...4)
                }
                Section {
                    Button {
                        Task { await submit() }
                    } label: {
                        HStack {
                            Spacer()
                            if isSending { ProgressView() } else { Text("Submit Report") }
                            Spacer()
                        }
                    }
                    .disabled(isSending)
                    if let errorMessage {
                        Text(errorMessage).font(.caption).foregroundStyle(.red)
                    }
                } footer: {
                    Text("This content is hidden for you right away. We review reports within 24 hours.")
                }
            }
            .navigationTitle("Report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
            }
        }
    }

    private func submit() async {
        isSending = true
        errorMessage = nil
        do {
            try await CloudKitCommunityService.shared.report(
                contentType: contentType, contentId: contentId, authorId: authorId,
                reason: reason, details: details)
            onDone()
            dismiss()
        } catch {
            // The content is already hidden locally; tell the user the report may not have reached us.
            errorMessage = "We couldn't send your report. It's hidden for you; please try again later. (\(error.localizedDescription))"
        }
        isSending = false
    }
}
