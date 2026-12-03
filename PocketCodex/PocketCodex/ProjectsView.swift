import SwiftUI

private enum WorkspaceSection: String, CaseIterable, Identifiable {
    case chats, projects, pinned
    var id: String { rawValue }
    var title: String { rawValue.capitalized }
    var symbol: String {
        switch self {
        case .chats: "bubble.left.and.bubble.right"
        case .projects: "folder"
        case .pinned: "pin"
        }
    }
}

private enum WorkspaceSheet: String, Identifiable {
    case connection, project, compose
    var id: String { rawValue }
}

/// A single adaptive navigation hierarchy keeps the selected conversation alive
/// as the Duo folds, unfolds, rotates, or changes window size.
struct ProjectsView: View {
    @EnvironmentObject private var store: PocketStore
    @State private var columns: NavigationSplitViewVisibility = .automatic
    @State private var compactColumn: NavigationSplitViewColumn = .sidebar
    @SceneStorage("workspace.section") private var sectionName = "chats"
    @SceneStorage("workspace.project") private var projectID = ""
    @State private var search = ""
    @State private var archived = false
    @State private var sheet: WorkspaceSheet?

    private var section: WorkspaceSection { WorkspaceSection(rawValue: sectionName) ?? .chats }
    private var project: Project? {
        guard section == .projects else { return nil }
        return store.visibleProjects.first { $0.id.uuidString == projectID }
    }
    private var feed: ThreadFeed {
        if section == .pinned { return store.pinned }
        if let project { return store.feed(for: project) }
        return store.chats
    }

    var body: some View {
        NavigationSplitView(columnVisibility: $columns, preferredCompactColumn: $compactColumn) {
            WorkspaceSidebar(feed: feed, section: section, project: project,
                selectedID: Binding(get: { store.selectedChat?.threadID }, set: select),
                search: $search, archived: $archived,
                changeSection: { sectionName = $0.rawValue; search = ""; compactColumn = .sidebar },
                chooseProject: { projectID = $0.id.uuidString; search = "" },
                backToProjects: { projectID = ""; search = "" },
                connection: { sheet = .connection }, newProject: { sheet = .project },
                compose: { sheet = .compose })
                .navigationSplitViewColumnWidth(min: 250, ideal: 310, max: 380)
        } detail: {
            NavigationStack {
                if let route = store.selectedChat {
                    let project = store.projects.first(where: { $0.path == route.projectPath })
                        ?? Project(name: URL(fileURLWithPath: route.projectPath).lastPathComponent, path: route.projectPath)
                    ChatView(project: project, threadID: route.threadID)
                        .id(route.threadID)
                } else {
                    VStack(spacing: 20) {
                        ContentUnavailableView("Your Mac, in your pocket", systemImage: "terminal",
                            description: Text("Choose a conversation or start a new chat in a project."))
                        Button("New chat", systemImage: "square.and.pencil") { sheet = .compose }
                            .buttonStyle(.borderedProminent).disabled(!store.connected)
                    }
                    .navigationTitle("Pocket Codex")
                }
            }
        }
        .navigationSplitViewStyle(.balanced)
        .sheet(item: $sheet) { item in
            switch item {
            case .connection: ConnectionView()
            case .project: AddProjectSheet()
            case .compose: NewChatSheet { project, id in
                open(ChatNotificationRoute(threadID: id, projectPath: project.path, hostID: store.hostID))
            }
            }
        }
        .task {
            if store.selectedChat != nil { compactColumn = .detail }
        }
        .task(id: store.notificationDestination?.id) {
            guard let route = store.notificationDestination else { return }
            guard route.hostID == store.hostID else {
                store.issue = "Connect to the Mac that sent this notification to open its chat."
                store.notificationDestination = nil
                return
            }
            while store.connecting {
                try? await Task.sleep(for: .milliseconds(50))
                if Task.isCancelled { return }
            }
            await store.syncConversation(route.threadID)
            open(route)
            store.notificationDestination = nil
        }
        .alert("Pocket Codex", isPresented: Binding(
            get: { store.issue != nil }, set: { if !$0 { store.issue = nil } }
        )) { Button("OK", role: .cancel) { store.issue = nil } }
        message: { Text(store.issue ?? "") }
    }

    private func select(_ id: String?) {
        guard let id, let chat = feed.rows.first(where: { $0.id == id }) else { return }
        open(ChatNotificationRoute(threadID: id, projectPath: chat.projectPath, hostID: store.hostID))
    }
    private func open(_ route: ChatNotificationRoute) {
        _ = store.projectForPath(route.projectPath)
        store.selectedChat = route
        compactColumn = .detail
    }
}

private struct WorkspaceSidebar: View {
    @EnvironmentObject private var store: PocketStore
    @ObservedObject var feed: ThreadFeed
    let section: WorkspaceSection
    let project: Project?
    @Binding var selectedID: String?
    @Binding var search: String
    @Binding var archived: Bool
    let changeSection: (WorkspaceSection) -> Void
    let chooseProject: (Project) -> Void
    let backToProjects: () -> Void
    let connection: () -> Void
    let newProject: () -> Void
    let compose: () -> Void
    @State private var openedDebugChat = false

    private var showingProjects: Bool { section == .projects && project == nil }
    private var rows: [Conversation] {
        if (feed.pinned || !store.connected) && !search.isEmpty {
            return feed.rows.filter { $0.title.localizedCaseInsensitiveContains(search) || $0.projectPath.localizedCaseInsensitiveContains(search) }
        }
        return feed.rows
    }
    private var projects: [Project] {
        store.visibleProjects.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) || $0.path.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        List(selection: $selectedID) {
            Section {
                Picker("Browse", selection: Binding(get: { section }, set: changeSection)) {
                    ForEach(WorkspaceSection.allCases) { section in Text(section.title).tag(section) }
                }
                .pickerStyle(.segmented)
                .listRowInsets(EdgeInsets(top: 8, leading: 0, bottom: 8, trailing: 0))
                .listRowBackground(Color.clear)
            }
            if showingProjects {
                Section("On your Mac") {
                    ForEach(projects) { project in
                        Button { chooseProject(project) } label: {
                            Label {
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(project.name).foregroundStyle(.primary)
                                    Text(project.path).font(.caption).foregroundStyle(.secondary)
                                        .lineLimit(1).truncationMode(.middle)
                                }.padding(.vertical, 4)
                            } icon: { Image(systemName: "folder") }
                        }
                    }
                    if store.sidebarLoading { ProgressView().frame(maxWidth: .infinity) }
                    if let error = store.sidebarError {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("Try again") { Task { await store.loadSidebar(refresh: true) } }
                    }
                    Button("Add project", systemImage: "folder.badge.plus", action: newProject)
                }
            } else {
                Section(archived && !feed.pinned ? "Archived" : (project?.name ?? section.title)) {
                    ForEach(rows) { chat in
                        NavigationLink(value: chat.id) {
                            ChatRow(chat: chat, pinned: store.pinnedIDs.contains(chat.id), status: store.threadStatus(chat.id))
                        }
                        .tag(chat.id)
                        .onAppear {
                            if chat.id == rows.last?.id && feed.hasMore && feed.error == nil && store.connected {
                                Task { await store.loadPage(feed) }
                            }
                        }
                    }
                    if store.connected { FeedFooter(feed: feed) { await store.loadPage(feed) } }
                    if rows.isEmpty && !feed.loading && feed.error == nil {
                        Label(search.isEmpty ? "No chats yet" : "No matching chats", systemImage: section.symbol)
                            .foregroundStyle(.secondary).padding(.vertical, 12)
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .navigationTitle(project?.name ?? "Pocket Codex")
        .searchable(text: $search, prompt: showingProjects ? "Search projects" : "Search chats")
        .toolbar {
            ToolbarItem(placement: .topBarLeading) {
                if project != nil {
                    Button("Projects", systemImage: "chevron.left", action: backToProjects)
                } else {
                    Button(action: connection) { Image(systemName: "gearshape") }
                        .accessibilityLabel("Connection settings")
                }
            }
            ToolbarItemGroup(placement: .topBarTrailing) {
                Menu {
                    if !showingProjects && !feed.pinned { Toggle("Archived chats", isOn: $archived) }
                    Button("Refresh", systemImage: "arrow.clockwise") { Task { await refresh() } }
                    Button("Connection", systemImage: "network", action: connection)
                    Button("Add project", systemImage: "folder.badge.plus", action: newProject)
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Workspace options")
                Button(action: compose) { Image(systemName: "square.and.pencil") }
                    .accessibilityLabel("New chat").disabled(!store.connected)
                    .keyboardShortcut("n", modifiers: .command)
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            HStack(spacing: 8) {
                Circle().fill(store.connected ? Color.green : Color.orange).frame(width: 6, height: 6)
                VStack(alignment: .leading, spacing: 2) {
                    Text(store.connected ? store.connectedHostLabel : store.connectionStatus).lineLimit(1)
                    if !store.connected && store.cachedAt != nil { Text("Offline history").foregroundStyle(.tertiary) }
                }.font(.caption)
                Spacer()
                if !store.connected {
                    Button(store.connecting ? "Connecting…" : "Reconnect") {
                        if store.host.isConfigured { Task { await store.connect() } }
                        else { connection() }
                    }.font(.caption.weight(.semibold)).disabled(store.connecting)
                }
            }
            .foregroundStyle(.secondary).padding(14).background(.bar)
        }
        .refreshable { await refresh() }
        .task(id: "\(section.rawValue)|\(project?.paths.joined(separator: "|") ?? "")|\(archived)|\(search)|\(store.connected)") {
            if showingProjects { await store.loadSidebar(); return }
            if !search.isEmpty { try? await Task.sleep(for: .milliseconds(300)) }
            guard !Task.isCancelled else { return }
            if let project, feed.paths != project.paths {
                feed.paths = project.paths
                await store.loadPage(feed, reset: true, preserveRows: true)
                return
            }
            let query = feed.pinned ? "" : search.trimmingCharacters(in: .whitespacesAndNewlines)
            if feed.query != query || feed.archived != archived {
                feed.query = query
                feed.archived = archived
                await store.loadPage(feed, reset: true)
            } else if !feed.loaded && !feed.loading { await store.loadPage(feed, preserveRows: true) }
        }
        .task(id: feed.rows.first?.id) {
            #if DEBUG
            if !openedDebugChat, !feed.pinned, ProcessInfo.processInfo.arguments.contains("--open-latest-chat"),
               let chat = feed.rows.first { openedDebugChat = true; selectedID = chat.id }
            #endif
        }
    }
    private func refresh() async {
        if !store.connected { await store.connect(); return }
        if showingProjects || feed.pinned { await store.loadSidebar(refresh: true) }
        if !showingProjects { await store.loadPage(feed, reset: true, preserveRows: true) }
    }
}

private struct NewChatSheet: View {
    @EnvironmentObject private var store: PocketStore
    @Environment(\.dismiss) private var dismiss
    let onOpen: (Project, String) -> Void
    @State private var creating: UUID?
    @State private var showAdd = false
    var body: some View {
        NavigationStack {
            List {
                Section("Choose a project") {
                    ForEach(store.visibleProjects) { project in
                        Button {
                            creating = project.id
                            Task {
                                if let id = await store.newThread(for: project) {
                                    onOpen(project, id)
                                    dismiss()
                                }
                                creating = nil
                            }
                        } label: {
                            HStack {
                                Label(project.name, systemImage: "folder")
                                Spacer()
                                if creating == project.id { ProgressView() }
                            }.padding(.vertical, 5)
                        }.disabled(creating != nil || !store.connected)
                    }
                    if store.sidebarLoading { ProgressView() }
                    Button("Add a folder", systemImage: "folder.badge.plus") { showAdd = true }
                }
            }
            .navigationTitle("New chat").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
            .task { await store.loadSidebar() }
            .sheet(isPresented: $showAdd) { AddProjectSheet() }
        }.presentationDetents([.medium, .large])
    }
}

struct ChatRow: View {
    let chat: Conversation
    var pinned = false
    var status: String?
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(chat.title).font(.body.weight(.medium)).lineLimit(2)
                if pinned { Image(systemName: "pin.fill").font(.caption2).foregroundStyle(.secondary) }
            }
            HStack {
                Text(URL(fileURLWithPath: chat.projectPath).lastPathComponent)
                    .lineLimit(1).truncationMode(.middle)
                if let status {
                    Text(status).foregroundStyle(.tint).lineLimit(1)
                } else if chat.archived { Image(systemName: "archivebox") }
                Spacer(minLength: 12)
                Text(chat.updatedAt, style: .relative).lineLimit(1)
            }
            .font(.caption).foregroundStyle(.secondary)
        }.padding(.vertical, 6)
        .accessibilityElement(children: .combine)
    }
}

struct FeedFooter: View {
    @ObservedObject var feed: ThreadFeed
    let load: () async -> Void
    var body: some View {
        if feed.loading {
            HStack { Spacer(); ProgressView().accessibilityLabel("Loading chats"); Spacer() }
        } else if let error = feed.error {
            VStack(alignment: .leading, spacing: 8) {
                Text(error).font(.footnote).foregroundStyle(.secondary)
                Button("Try again") { Task { await load() } }
            }
        } else if feed.hasMore && feed.loaded {
            Button("Load more chats") { Task { await load() } }
                .frame(maxWidth: .infinity)
        }
    }
}

private struct AddProjectSheet: View {
    @EnvironmentObject private var store: PocketStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var path = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("Project name", text: $name)
                    .textInputAutocapitalization(.words)
                TextField("Absolute Mac folder path", text: $path)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Text("Example: /Users/you/Projects/my-app")
                    .font(.caption).foregroundStyle(.secondary)
            }
            .navigationTitle("New project")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") { store.addProject(name: name, path: path); if store.issue == nil { dismiss() } }
                        .disabled(name.isEmpty || !path.hasPrefix("/"))
                }
            }
        }
        .presentationDetents([.medium])
    }
}

#Preview("Chat rows") {
    List {
        ChatRow(chat: Conversation(id: "1", title: "Review the connection flow", updatedAt: .now,
                                  projectPath: "/Users/me/Projects/PocketCodex"), pinned: true)
        ChatRow(chat: Conversation(id: "2", title: "A longer conversation title that wraps naturally with Dynamic Type",
                                  updatedAt: .now.addingTimeInterval(-3600), projectPath: "/Users/me/Projects/Client",
                                  archived: true))
    }
}
