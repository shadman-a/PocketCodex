import SwiftUI

struct ThreadsView: View {
    @EnvironmentObject private var store: PocketStore
    let project: Project
    let onOpen: (String) -> Void

    var body: some View {
        ProjectThreadsList(project: project, feed: store.feed(for: project), onOpen: onOpen)
    }
}

private struct ProjectThreadsList: View {
    @EnvironmentObject private var store: PocketStore
    let project: Project
    @ObservedObject var feed: ThreadFeed
    let onOpen: (String) -> Void
    @State private var creating = false

    var body: some View {
        List {
            Section {
                Label(project.path, systemImage: "folder")
                    .font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Section("Chats") {
                ForEach(feed.rows) { chat in
                    Button { onOpen(chat.id) } label: {
                        ChatRow(chat: chat, pinned: store.pinnedIDs.contains(chat.id))
                            .foregroundStyle(.primary)
                    }
                    .onAppear {
                        if chat.id == feed.rows.last?.id && feed.hasMore && feed.error == nil {
                            Task { await store.loadPage(feed) }
                        }
                    }
                }
                FeedFooter(feed: feed) { await store.loadPage(feed) }
            }
        }
        .overlay {
            if feed.rows.isEmpty && !feed.loading && feed.error == nil {
                ContentUnavailableView("No chats yet", systemImage: "bubble.left.and.bubble.right",
                    description: Text("Start a conversation about this project."))
                    .allowsHitTesting(false)
            }
        }
        .navigationTitle(project.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    creating = true
                    Task {
                        if let id = await store.newThread(for: project) { onOpen(id) }
                        creating = false
                    }
                } label: {
                    if creating { ProgressView() }
                    else { Image(systemName: "square.and.pencil") }
                }
                .accessibilityLabel("New chat")
                .disabled(!store.connected || creating)
            }
        }
        .refreshable { await store.loadPage(feed, reset: true) }
        .task { if !feed.loaded { await store.loadPage(feed) } }
        .alert("Pocket Codex", isPresented: Binding(
            get: { store.issue != nil }, set: { if !$0 { store.issue = nil } }
        )) { Button("OK", role: .cancel) { store.issue = nil } }
        message: { Text(store.issue ?? "") }
    }
}
