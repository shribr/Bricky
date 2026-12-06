import SwiftUI

/// Comment thread view for community posts
struct CommentsView: View {
    let postId: String
    @ObservedObject private var communityService = CloudKitCommunityService.shared
    @ObservedObject private var authService = AuthenticationService.shared
    @State private var comments: [Comment] = []
    @State private var newCommentText = ""
    @State private var isLoading = true
    @State private var isSending = false
    @State private var sendError: String?
    @State private var commentToReport: Comment?
    @State private var commentAuthorToBlock: Comment?
    @ObservedObject private var safety = CommunitySafetyStore.shared

    /// Comments visible to this user: not from blocked users, not reported by
    /// them, and not objectionable.
    private var visibleComments: [Comment] {
        let me = authService.userIdentifier
        return comments.filter {
            $0.authorId == me
                || safety.shouldShow(contentId: $0.id, authorId: $0.authorId, texts: [$0.text, $0.authorName])
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Image(systemName: "bubble.left.and.bubble.right")
                    .foregroundStyle(Color.legoRed)
                Text("Comments")
                    .font(.headline)
                if !visibleComments.isEmpty {
                    Text("(\(visibleComments.count))")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }

            if isLoading {
                ProgressView()
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            } else if visibleComments.isEmpty {
                Text("No comments yet. Be the first!")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 8)
            } else {
                ForEach(visibleComments) { comment in
                    CommentRow(
                        comment: comment,
                        canDelete: comment.authorId == authService.userIdentifier,
                        onDelete: {
                            Task { await deleteComment(comment) }
                        },
                        onReport: { commentToReport = comment },
                        onBlock: { commentAuthorToBlock = comment }
                    )
                }
            }

            if authService.isSignedIn {
                commentInput
            } else {
                Text("Sign in to comment")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            await loadComments()
        }
        .sheet(item: $commentToReport) { comment in
            ReportContentSheet(contentType: "comment", contentId: comment.id, authorId: comment.authorId)
        }
        .confirmationDialog(
            "Block this user?",
            isPresented: Binding(
                get: { commentAuthorToBlock != nil },
                set: { if !$0 { commentAuthorToBlock = nil } }),
            titleVisibility: .visible,
            presenting: commentAuthorToBlock
        ) { comment in
            Button("Block \(comment.authorName)", role: .destructive) {
                safety.block(userId: comment.authorId)
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text("You won't see their posts or comments anymore.")
        }
    }

    private var commentInput: some View {
        VStack(alignment: .leading, spacing: 4) {
        HStack(spacing: 8) {
            TextField("Add a comment...", text: $newCommentText, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(1...3)

            Button {
                Task { await sendComment() }
            } label: {
                if isSending {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "paperplane.fill")
                        .foregroundStyle(Color.legoRed)
                }
            }
            .disabled(newCommentText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending)
        }
            if let sendError {
                Text(sendError).font(.caption).foregroundStyle(.red)
            }
        }
    }

    private func loadComments() async {
        comments = await communityService.fetchComments(for: postId)
        isLoading = false
    }

    private func sendComment() async {
        let text = newCommentText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        isSending = true
        sendError = nil
        do {
            try await communityService.addComment(postId: postId, text: text)
            newCommentText = ""
            await loadComments()
        } catch {
            sendError = error.localizedDescription
        }
        isSending = false
    }

    private func deleteComment(_ comment: Comment) async {
        do {
            try await communityService.deleteComment(comment.id, postId: postId)
            comments.removeAll { $0.id == comment.id }
        } catch {
            // Delete failed silently
        }
    }
}

/// Individual comment row
struct CommentRow: View {
    let comment: Comment
    let canDelete: Bool
    let onDelete: () -> Void
    var onReport: () -> Void = {}
    var onBlock: () -> Void = {}

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: comment.authorAvatar)
                .font(.title3)
                .foregroundStyle(Color.legoRed)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(comment.authorName)
                        .font(.caption)
                        .fontWeight(.semibold)
                    Spacer()
                    Text(comment.createdAt, style: .relative)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Text(comment.text)
                    .font(.subheadline)
            }

            if canDelete {
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Image(systemName: "trash")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
                .buttonStyle(.plain)
            } else {
                Menu {
                    Button { onReport() } label: { Label("Report Comment", systemImage: "flag") }
                    Button(role: .destructive) { onBlock() } label: { Label("Block User", systemImage: "hand.raised") }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 28, minHeight: 28)
                }
                .accessibilityLabel("Comment options")
            }
        }
        .padding(.vertical, 4)
    }
}
