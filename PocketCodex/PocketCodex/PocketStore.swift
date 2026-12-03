import Foundation
import SwiftUI
import Combine
import Network

@MainActor
final class ThreadFeed: ObservableObject {
    @Published var rows: [Conversation] = []
    @Published var loading = false
    @Published var error: String?
    @Published var hasMore = true
    var loaded = false
    var cursor: String?
    var seenCursors = Set<String>()
    var generation = UUID()
    var query = ""
    var archived = false
    var paths: [String] = []
    var pinned = false
    var pinOffset = 0
}

@MainActor
final class PocketStore: ObservableObject {
    @Published var projects: [Project] = []
    @Published var host = SSHHost()
    @Published var conversations: [UUID: [Conversation]] = [:]
    @Published var messages: [String: [ChatEntry]] = [:]
    @Published var busy: Set<String> = []
    @Published var issue: String?
    @Published var connecting = false
    @Published private(set) var chatErrors: [String: String] = [:]
    @Published private(set) var turnStatus: [String: String] = [:]
    @Published private(set) var stopping: Set<String> = []
    @Published private(set) var stoppedThreads: Set<String> = []
    @Published private(set) var failedMessageIDs: [String: String] = [:]
    private var activeTurnIDs: [String: String] = [:]
    private var interruptSent: Set<String> = []
    @Published private(set) var connected = false
    @Published private(set) var sidebarProjects: [Project] = []
    @Published private(set) var sidebarLoading = false
    @Published var sidebarError: String?
    @Published private(set) var pinnedIDs: [String] = []
    let chats = ThreadFeed()
    let pinned = ThreadFeed()
    private var projectFeeds: [UUID: ThreadFeed] = [:]
    private var connectionSubscription: AnyCancellable?
    private var notificationSubscription: AnyCancellable?
    @Published var notificationDestination: ChatNotificationRoute?
    let alerts = RunAlerts.shared
    var connectedHostLabel: String { sessionHost?.hostname ?? host.hostname }
    var hostID: String {
        let host = sessionHost ?? host
        return "\(host.username)@\(host.hostname):\(host.port)"
    }
    private var sidebarLoaded = false
    private var sidebarTask: Task<SidebarSnapshot, Error>?
    @Published var historyLoading: Set<String> = []
    @Published var historyHasMore: Set<String> = []
    @Published var historyErrors: [String: String] = [:]
    private var historyCursors: [String: String] = [:]
    private var historyRequestIDs: [String: UUID] = [:]
    private var sidebarGeneration = UUID()
    private var historySeenCursors: [String: Set<String>] = [:]
    private var manualProjectIDs = Set<UUID>()

    let connection = CodexConnection()
    private let persistenceEnabled: Bool
    private let cache: LocalCache
    private var loadedCacheIdentity: String?
    private var sessionHost: SSHHost?
    private var lifecycleStarted = false
    private var appIsActive = true
    private var networkAvailable = true
    private var networkMonitor: NWPathMonitor?
    private var reconnectTask: Task<Void, Never>?
    private var reconnectToken = UUID()
    private var retryAllowed = true
    private var operationIDs: [String: UUID] = [:]
    private var recoveryTasks: [String: Task<Void, Never>] = [:]
    @Published private(set) var reconnectAttempt = 0
    @Published private(set) var connectionStatus = "Disconnected"
    @Published private(set) var cachedAt: Date?
    @Published private(set) var recovering: Set<String> = []
    @Published private(set) var pendingRuns: [String: PendingRun] = [:]
    @Published private(set) var queuedPrompts: [String: [QueuedPrompt]] = [:]
    @Published private(set) var pausedQueues: Set<String> = []
    @Published private(set) var sendingQueuedIDs: Set<UUID> = []
    @Published private(set) var models: [CodexModelOption] = []
    @Published private(set) var modelsLoading = false
    @Published private(set) var modelsError: String?
    @Published private(set) var generationSettings: [String: GenerationSettings] = [:]
    @Published private(set) var activities: [String: [ChatToolActivity]] = [:]
    @Published private(set) var contextUsage: [String: ContextUsage] = [:]
    @Published var selectedChat: ChatNotificationRoute? { didSet { saveCache() } }
    @Published var autoReconnect = true {
        didSet {
            if persistenceEnabled { UserDefaults.standard.set(autoReconnect, forKey: "connection.autoReconnect") }
            if autoReconnect { scheduleReconnect(immediate: true) }
            else { reconnectTask?.cancel(); reconnectTask = nil }
        }
    }

    init(persistenceEnabled: Bool = true, cache: LocalCache = LocalCache()) {
        self.persistenceEnabled = persistenceEnabled
        self.cache = cache
        if let data = UserDefaults.standard.data(forKey: "projects.v1"),
           let saved = try? JSONDecoder().decode([Project].self, from: data) { projects = saved }
        if let data = UserDefaults.standard.data(forKey: "host.v1"),
           let saved = try? JSONDecoder().decode(SSHHost.self, from: data) { host = saved }
        if let ids = UserDefaults.standard.array(forKey: "manualProjectIDs.v1") as? [String] {
            manualProjectIDs = Set(ids.compactMap(UUID.init(uuidString:)))
        }
        pinned.pinned = true
        alerts.log = { [weak connection = connection] in connection?.record($0) }
        notificationSubscription = alerts.$destination.sink { [weak self] in self?.notificationDestination = $0 }
        connectionSubscription = connection.$connected.sink { [weak self] value in
            guard let self else { return }
            let dropped = self.connected && !value
            self.connected = value
            if dropped {
                self.pausedQueues.formUnion(self.queuedPrompts.keys)
                self.connectionStatus = self.networkAvailable ? "Connection lost" : "Waiting for network"
                self.saveCache()
                self.scheduleReconnect()
            }
        }
        connection.onEvent = { [weak self] method, params in
            self?.process(method: method, params: params)
        }
        if persistenceEnabled {
            autoReconnect = UserDefaults.standard.object(forKey: "connection.autoReconnect") as? Bool ?? true
            restoreCache()
        }
    }


    func saveHost() {
        if let data = try? JSONEncoder().encode(host) { UserDefaults.standard.set(data, forKey: "host.v1") }
    }

    func addProject(name: String, path: String) {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("/"), !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            issue = "Enter a project name and its absolute Mac path, e.g. /Users/me/Projects/my-app."
            return
        }
        let project = projectForPath(trimmed)
        if let index = projects.firstIndex(where: { $0.id == project.id }) {
            projects[index].name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        manualProjectIDs.insert(project.id)
        UserDefaults.standard.set(manualProjectIDs.map(\.uuidString), forKey: "manualProjectIDs.v1")
        persistProjects()
    }

    func deleteProjects(at offsets: IndexSet) {
        projects.remove(atOffsets: offsets)
        persistProjects() // Does not delete any files on your Mac.
    }

    private func persistProjects() {
        if let data = try? JSONEncoder().encode(projects) {
            UserDefaults.standard.set(data, forKey: "projects.v1")
        }
    }

    func connect(silently: Bool = false) async {
        guard !connecting else { return }
        connecting = true
        retryAllowed = true
        if !silently { issue = nil }
        connectionStatus = reconnectAttempt > 0 ? "Reconnecting…" : "Connecting…"
        host.hostname = host.hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        host.username = host.username.trimmingCharacters(in: .whitespacesAndNewlines)
        saveHost()
        if loadedCacheIdentity != host.cacheIdentity {
            saveCache()
            loadedCacheIdentity = nil
            sidebarGeneration = UUID()
            sidebarTask?.cancel(); sidebarTask = nil; sidebarLoaded = false
            for feed in [chats, pinned] + Array(projectFeeds.values) {
                feed.generation = UUID(); feed.loading = false; feed.loaded = false
                feed.cursor = nil; feed.seenCursors = []; feed.hasMore = true; feed.rows = []
            }
            historyRequestIDs.removeAll(); historyLoading = []; historyErrors = [:]; historyCursors = [:]
            activities = [:]; contextUsage = [:]; models = []; modelsLoading = false; recovering = []
            operationIDs.removeAll()
            recoveryTasks.values.forEach { $0.cancel() }
            recoveryTasks.removeAll()
            await connection.disconnect()
            projects = []; manualProjectIDs = []; cachedAt = nil
            messages = [:]; conversations = [:]; pendingRuns = [:]; queuedPrompts = [:]
            busy = []; activeTurnIDs = [:]; selectedChat = nil; chats.rows = []; pinned.rows = []
            sidebarProjects = []; pinnedIDs = []; generationSettings = [:]
            loadedCacheIdentity = host.cacheIdentity
            restoreCache()
        }
        sessionHost = host
        do {
            try await connection.connect(host)
            connectionStatus = "Connected"
            reconnectAttempt = 0
            await syncHistory()
            await recoverPendingRuns()
        } catch is CancellationError {
        } catch {
            if case PocketError.connectionFailed(_, let retryable) = error { retryAllowed = retryable }
            connectionStatus = retryAllowed ? "Mac unavailable" : "Check connection settings"
            if !silently || !retryAllowed { issue = error.localizedDescription }
            connection.record("Connection attempt failed: \(error.localizedDescription)")
        }
        connecting = false
        if !connected && retryAllowed && !silently { scheduleReconnect() }
    }

    var visibleProjects: [Project] {
        sidebarProjects + projects.filter { project in
            manualProjectIDs.contains(project.id) && !sidebarProjects.contains(where: { $0.path == project.path })
        }
    }

    func projectForPath(_ path: String) -> Project {
        if let existing = projects.first(where: { $0.path == path }) { return existing }
        let folder = URL(fileURLWithPath: path).lastPathComponent
        let project = Project(name: folder.isEmpty ? path : folder, path: path)
        projects.append(project)
        return project
    }

    func feed(for project: Project) -> ThreadFeed {
        if let feed = projectFeeds[project.id] { return feed }
        let feed = ThreadFeed()
        feed.paths = project.paths
        projectFeeds[project.id] = feed
        return feed
    }

    private func conversation(_ row: [String: Any], archived: Bool) throws -> Conversation {
        guard let id = row["id"] as? String,
              let cwd = row["cwd"] as? String, cwd.hasPrefix("/") else {
            throw PocketError.badResponse("A saved chat is missing its ID or Mac folder path")
        }
        let title = (row["name"] as? String)?.nonEmpty
            ?? (row["preview"] as? String)?.nonEmpty ?? "New chat"
        let time = (row["updatedAt"] as? NSNumber)?.doubleValue
            ?? (row["createdAt"] as? NSNumber)?.doubleValue ?? 0
        return Conversation(id: id, title: title, updatedAt: Date(timeIntervalSince1970: time),
                            projectPath: cwd, archived: archived)
    }

    func syncHistory() async {
        sidebarLoaded = false
        projectFeeds.removeAll()
        pinned.loaded = false
        await loadPage(chats, reset: true, preserveRows: true)
    }

    func loadSidebar(refresh: Bool = false) async {
        guard connected, refresh || !sidebarLoaded else { return }
        let generation = sidebarGeneration
        let task = sidebarTask ?? Task { try await connection.sidebarSnapshot() }
        sidebarTask = task
        sidebarLoading = true
        sidebarError = nil
        defer {
            if sidebarGeneration == generation { sidebarLoading = false; sidebarTask = nil }
        }
        do {
            let snapshot = try await task.value
            guard sidebarGeneration == generation else { return }
            sidebarProjects = snapshot.projects.compactMap { folder in
                guard let path = folder.paths.first else { return nil }
                var project = projectForPath(path)
                project.name = folder.name
                project.additionalPaths = Array(folder.paths.dropFirst())
                if let index = projects.firstIndex(where: { $0.id == project.id }) { projects[index] = project }
                return project
            }
            pinnedIDs = snapshot.pinnedIDs
            sidebarLoaded = true
            persistProjects()
            saveCache()
            connection.record("Sidebar loaded: \(sidebarProjects.count) projects, \(pinnedIDs.count) pins")
        } catch is CancellationError {
        } catch {
            guard sidebarGeneration == generation else { return }
            sidebarError = "Could not load your Mac’s sidebar. Pull to retry."
            connection.record("Sidebar metadata failed: \(String(describing: error))")
        }
    }

    func loadPage(_ feed: ThreadFeed, reset: Bool = false, preserveRows: Bool = false) async {
        guard connected else { return }
        if reset {
            feed.generation = UUID()
            if !preserveRows { feed.rows = [] }
            feed.cursor = nil
            feed.seenCursors = []
            feed.pinOffset = 0
            feed.hasMore = true
            feed.loaded = false
        } else if feed.loading || !feed.hasMore { return }
        let generation = feed.generation
        feed.loading = true
        feed.error = nil
        defer { if feed.generation == generation { feed.loading = false } }
        do {
            var rows: [Conversation] = []
            var nextCursor: String?
            var nextPinOffset = feed.pinOffset
            if feed.pinned {
                await loadSidebar()
                if let sidebarError { throw PocketError.invalidSetup(sidebarError) }
                let ids = Array(pinnedIDs.dropFirst(feed.pinOffset).prefix(15))
                for id in ids {
                    try Task.checkCancellation()
                    let result = try await connection.rpc("thread/read", params: ["threadId": id, "includeTurns": false])
                    if let row = result["thread"] as? [String: Any] {
                        rows.append(try conversation(row, archived: false))
                    }
                }
                nextPinOffset += ids.count
            } else {
                var params: [String: Any] = [
                    "sourceKinds": ["cli", "vscode", "exec", "appServer"],
                    "modelProviders": [String](), "sortKey": "updated_at",
                    "limit": 30, "archived": feed.archived
                ]
                if !feed.paths.isEmpty { params["cwd"] = feed.paths.count == 1 ? feed.paths[0] as Any : feed.paths as Any }
                if !feed.query.isEmpty { params["searchTerm"] = feed.query }
                if let cursor = feed.cursor { params["cursor"] = cursor }
                let result = try await connection.rpc("thread/list", params: params)
                guard let data = result["data"] as? [[String: Any]] else {
                    throw PocketError.badResponse("Missing chat list in response")
                }
                rows = try data.map { try conversation($0, archived: feed.archived) }
                nextCursor = (result["nextCursor"] as? String)?.nonEmpty
            }
            try Task.checkCancellation()
            guard feed.generation == generation else { return }
            if let cursor = nextCursor, feed.seenCursors.contains(cursor) {
                throw PocketError.badResponse("History cursor repeated. Pull to refresh.")
            }
            if reset { feed.rows = [] }
            var existing = Set(feed.rows.map(\.id))
            feed.rows += rows.filter { existing.insert($0.id).inserted }
            for chat in rows {
                let project = projectForPath(chat.projectPath)
                var entries = conversations[project.id, default: []]
                entries.removeAll { $0.id == chat.id }
                entries.append(chat)
                conversations[project.id] = entries
            }
            feed.cursor = nextCursor
            if let cursor = nextCursor { feed.seenCursors.insert(cursor) }
            feed.pinOffset = nextPinOffset
            feed.hasMore = feed.pinned ? nextPinOffset < pinnedIDs.count : nextCursor != nil
            feed.loaded = true
            saveCache()
            connection.record("Lazy \(feed.pinned ? "pinned" : "chat") page: \(rows.count) rows; more=\(feed.hasMore)")
        } catch is CancellationError {
        } catch {
            guard feed.generation == generation else { return }
            feed.error = error.localizedDescription
            connection.record("History page failed: \(String(describing: error))")
        }
    }

    func refresh(_ project: Project) async {
        await loadPage(feed(for: project), reset: true)
    }

    func newThread(for project: Project) async -> String? {
        guard connection.connected else { issue = PocketError.disconnected.localizedDescription; return nil }
        do {
            let result = try await connection.rpc("thread/start", params: [
                "cwd": project.path,
                "approvalPolicy": "never",
                "sandbox": "read-only"
            ])
            guard let thread = result["thread"] as? [String: Any],
                  let id = thread["id"] as? String else {
                throw PocketError.badResponse("No thread ID in start response")
            }
            messages[id] = []
            let chat = Conversation(id: id, title: "New chat", updatedAt: .now, projectPath: project.path)
            if !chats.archived && chats.query.isEmpty { chats.rows.insert(chat, at: 0) }
            feed(for: project).rows.insert(chat, at: 0)
            conversations[project.id, default: []].insert(
                Conversation(id: id, title: "New chat", updatedAt: .now, projectPath: project.path), at: 0
            )
            return id
        } catch { issue = error.localizedDescription; return nil }
    }

    func loadHistory(_ id: String, older: Bool = false) async {
        guard connected, !historyLoading.contains(id) else { return }
        if older && !historyHasMore.contains(id) { return }
        let request = UUID()
        let scope = loadedCacheIdentity
        historyRequestIDs[id] = request
        historyLoading.insert(id)
        historyErrors[id] = nil
        defer { if historyRequestIDs[id] == request { historyLoading.remove(id) } }
        do {
            var params: [String: Any] = ["threadId": id, "limit": 20,
                "sortDirection": "desc", "itemsView": "full"]
            if older, let cursor = historyCursors[id] { params["cursor"] = cursor }
            let result = try await connection.rpc("thread/turns/list", params: params)
            guard historyRequestIDs[id] == request, loadedCacheIdentity == scope else { return }
            guard let turns = result["data"] as? [[String: Any]] else {
                throw PocketError.badResponse("Missing conversation history")
            }
            let next = (result["nextCursor"] as? String)?.nonEmpty
            if older, let next, historySeenCursors[id, default: []].contains(next) {
                throw PocketError.badResponse("Conversation cursor repeated")
            }
            var page: [ChatEntry] = []
            for turn in turns.reversed() {
                for item in turn["items"] as? [[String: Any]] ?? [] {
                    recordTool(item, threadID: id, completed: item["status"] as? String != "inProgress")
                    let itemID = item["id"] as? String ?? UUID().uuidString
                    if item["type"] as? String == "userMessage" {
                        let content = item["content"] as? [[String: Any]] ?? []
                        let text = content.compactMap { $0["text"] as? String }.joined(separator: "\n")
                        if !text.isEmpty { page.append(ChatEntry(id: itemID, role: .user, text: text)) }
                    } else if item["type"] as? String == "agentMessage", let text = item["text"] as? String, !text.isEmpty {
                        page.append(ChatEntry(id: itemID, role: .agent, text: text))
                    }
                }
            }
            if older {
                let existing = Set(messages[id, default: []].map(\.id))
                messages[id] = page.filter { !existing.contains($0.id) } + messages[id, default: []]
            } else {
                messages[id] = page
                historySeenCursors[id] = []
            }
            historyCursors[id] = next
            if let next {
                historyHasMore.insert(id)
                historySeenCursors[id, default: []].insert(next)
            } else { historyHasMore.remove(id) }
            saveCache()
            connection.record("Conversation page loaded: \(turns.count) turns; older=\(next != nil)")
        } catch is CancellationError {
        } catch {
            if historyRequestIDs[id] == request, loadedCacheIdentity == scope { historyErrors[id] = error.localizedDescription }
        }
    }

    func conversationTitle(_ id: String) -> String {
        let feeds = [chats, pinned] + Array(projectFeeds.values)
        for feed in feeds {
            if let chat = feed.rows.first(where: { $0.id == id }) {
                if chat.title == "New chat", let prompt = messages[id]?.first(where: { $0.role == .user })?.text {
                    return String(prompt.prefix(80))
                }
                return chat.title
            }
        }
        return conversations.values.flatMap { $0 }.first(where: { $0.id == id })?.title ?? "New chat"
    }

    #if DEBUG
    func prepareChatPreview(project: Project, messages entries: [ChatEntry]) {
        connected = true
        projects = [project]
        chats.rows = [Conversation(id: "ux-preview", title: "Review the connection flow", updatedAt: .now,
                                   projectPath: project.path)]
        messages["ux-preview"] = entries
    }
    #endif

    func send(_ prompt: String, to id: String, project: Project, onAccepted: (() -> Void)? = nil) async {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !busy.contains(id) else { return }
        guard connected else {
            chatErrors[id] = "Your Mac is disconnected. Your draft is saved; reconnect to send it."
            return
        }
        guard pendingRuns[id] == nil else {
            chatErrors[id] = "The previous send needs to sync with your Mac before another message can be sent."
            await recoverPendingRuns()
            return
        }
        let operation = UUID()
        operationIDs[id] = operation
        chatErrors[id] = nil
        stoppedThreads.remove(id)
        if let failedID = failedMessageIDs.removeValue(forKey: id) { messages[id]?.removeAll { $0.id == failedID } }
        busy.insert(id)
        turnStatus[id] = "Thinking"
        activities[id] = []
        let messageID = UUID().uuidString
        messages[id, default: []].append(ChatEntry(id: messageID, role: .user, text: text))
        var accepted = false
        var attemptedTurn = false
        var finalStage = RunStage.failed
        let cwd = conversations.values.flatMap { $0 }.first(where: { $0.id == id })?.projectPath ?? project.path
        await alerts.begin(ChatNotificationRoute(threadID: id, projectPath: cwd, hostID: hostID))
        defer {
            if operationIDs[id] == operation {
                busy.remove(id)
                stopping.remove(id)
                activeTurnIDs[id] = nil
                interruptSent.remove(id)
                turnStatus[id] = nil
                saveCache()
                if finalStage == .finished { sendNextQueued(id, project: project) }
            }
        }
        do {
            _ = try await connection.rpc("thread/resume", params: ["threadId": id, "excludeTurns": true,
                "approvalPolicy": "never", "sandbox": "read-only"])
            guard operationIDs[id] == operation else { return }
            var params: [String: Any] = ["threadId": id, "cwd": cwd,
                "input": [["type": "text", "text": text]], "approvalPolicy": "never",
                "sandboxPolicy": ["type": "readOnly"]]
            let selection = settings(for: id)
            if let model = selection.model { params["model"] = model }
            if let effort = selection.effort { params["effort"] = effort }
            pendingRuns[id] = PendingRun(threadID: id, projectPath: cwd, startedAt: Date(),
                promptDigest: PromptFingerprint.make(text))
            guard saveCache() else {
                throw PocketError.invalidSetup("Couldn’t save recovery state. Your draft is still here; free up local storage and try again.")
            }
            attemptedTurn = true
            let result = try await connection.rpc("turn/start", params: params)
            guard operationIDs[id] == operation else { return }
            accepted = true
            alerts.update(id, stage: .working)
            onAccepted?()
            if let turn = result["turn"] as? [String: Any], let turnID = turn["id"] as? String {
                activeTurnIDs[id] = turnID
                pendingRuns[id]?.turnID = turnID
                saveCache()
                if stopping.contains(id) { await stop(id) }
            }
            try await connection.waitForTurn(id)
            guard operationIDs[id] == operation else { return }
            pendingRuns[id] = nil
            await reconcileLatestHistory(id)
            finalStage = .finished
        } catch PocketError.turnInterrupted {
            guard operationIDs[id] == operation else { return }
            pendingRuns[id] = nil
            stoppedThreads.insert(id)
            pausedQueues.insert(id)
            await reconcileLatestHistory(id)
            finalStage = .stopped
        } catch {
            guard operationIDs[id] == operation else { return }
            let definiteRejection: Bool
            if case PocketError.badResponse = error { definiteRejection = true } else { definiteRejection = false }
            if attemptedTurn && !definiteRejection {
                // Acceptance may have raced a disconnect. Never resend this prompt automatically.
                pausedQueues.insert(id)
                chatErrors[id] = "Connection lost. Your Mac may still be working. Reconnecting will check the turn without resending it."
                finalStage = .paused
            } else {
                pendingRuns[id] = nil
                chatErrors[id] = accepted ? "The turn failed. \(error.localizedDescription)" : "Couldn’t send. Your draft is saved. \(error.localizedDescription)"
                if !accepted { failedMessageIDs[id] = messageID }
            }
        }
        guard operationIDs[id] == operation else { return }
        saveCache()
        await alerts.finish(id, stage: finalStage)
        if finalStage == .paused { scheduleReconnect(immediate: true) }
    }

    func canSteer(_ id: String) -> Bool {
        connected && busy.contains(id) && activeTurnIDs[id] != nil && !stopping.contains(id)
    }

    func steer(_ text: String, in id: String) async -> Bool {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard connected, busy.contains(id), let turnID = activeTurnIDs[id], !text.isEmpty else { return false }
        let scope = loadedCacheIdentity
        do {
            _ = try await connection.rpc("turn/steer", params: ["threadId": id, "expectedTurnId": turnID,
                "input": [["type": "text", "text": text]]])
            guard loadedCacheIdentity == scope else { return false }
            messages[id, default: []].append(ChatEntry(id: UUID().uuidString, role: .user, text: text))
            saveCache()
            return true
        } catch {
            guard loadedCacheIdentity == scope else { return false }
            chatErrors[id] = "Couldn’t steer this turn. The guidance is still in your draft. \(error.localizedDescription)"
            return false
        }
    }

    func syncConversation(_ id: String) async {
        if !connected { await connect() }
        await recoverPendingRuns()
        if !busy.contains(id) { await loadHistory(id) }
    }

    private func reconcileLatestHistory(_ id: String) async {
        let scope = loadedCacheIdentity
        // Keep already-loaded older messages and replace streamed placeholders with persisted items.
        while historyLoading.contains(id) {
            try? await Task.sleep(for: .milliseconds(50))
            if Task.isCancelled || loadedCacheIdentity != scope { return }
        }
        let existing = messages[id, default: []]
        await loadHistory(id)
        guard loadedCacheIdentity == scope, historyErrors[id] == nil else { return }
        let latest = messages[id, default: []]
        if let overlap = existing.firstIndex(where: { old in latest.contains(where: { $0.id == old.id }) }) {
            messages[id] = Array(existing.prefix(overlap)) + latest
        }
    }

    func stop(_ id: String) async {
        guard busy.contains(id) else { return }
        stopping.insert(id)
        guard let turnID = activeTurnIDs[id], !interruptSent.contains(id) else { return }
        interruptSent.insert(id)
        do {
            _ = try await connection.rpc("turn/interrupt", params: ["threadId": id, "turnId": turnID])
        } catch {
            stopping.remove(id)
            interruptSent.remove(id)
            chatErrors[id] = "Couldn’t stop the response. \(error.localizedDescription)"
        }
    }

    private func restoreCache() {
        guard persistenceEnabled, host.isConfigured else { return }
        loadedCacheIdentity = host.cacheIdentity
        guard let snapshot = cache.read(identity: host.cacheIdentity) else { return }
        projects = snapshot.projects
        manualProjectIDs = snapshot.manualProjectIDs
        sidebarProjects = snapshot.sidebarProjects
        pinnedIDs = snapshot.pinnedIDs
        chats.rows = snapshot.chats
        pinned.rows = snapshot.pinned
        messages = snapshot.messages
        pendingRuns = snapshot.pendingRuns
        queuedPrompts = snapshot.queuedPrompts
        generationSettings = snapshot.generationSettings
        selectedChat = snapshot.lastSelection
        pausedQueues = Set(queuedPrompts.keys)
        cachedAt = snapshot.savedAt
        for chat in snapshot.chats + snapshot.pinned {
            let project = projectForPath(chat.projectPath)
            if !conversations[project.id, default: []].contains(where: { $0.id == chat.id }) {
                conversations[project.id, default: []].append(chat)
            }
        }
    }

    @discardableResult
    func saveCache() -> Bool {
        guard persistenceEnabled else { return true }
        guard let identity = loadedCacheIdentity else { return false }
        do {
            try cache.write(LibrarySnapshot(projects: projects, manualProjectIDs: manualProjectIDs, sidebarProjects: sidebarProjects,
                pinnedIDs: pinnedIDs, chats: chats.rows, pinned: pinned.rows, messages: messages,
                pendingRuns: pendingRuns, queuedPrompts: queuedPrompts,
                generationSettings: generationSettings, lastSelection: selectedChat), identity: identity)
            cachedAt = Date()
            return true
        } catch {
            connection.record("Could not save local history cache: \(error)")
            return false
        }
    }

    func startLifecycle() {
        guard !lifecycleStarted else { return }
        #if DEBUG
        guard !ProcessInfo.processInfo.arguments.contains("--preview-chat") else { return }
        #endif
        lifecycleStarted = true
        let monitor = NWPathMonitor()
        networkMonitor = monitor
        monitor.pathUpdateHandler = { [weak self] path in
            Task { @MainActor in
                guard let self else { return }
                let available = path.status == .satisfied
                let changed = self.networkAvailable != available
                self.networkAvailable = available
                if !available {
                    self.connectionStatus = "Waiting for network"
                    self.reconnectTask?.cancel()
                    self.reconnectTask = nil
                    await self.connection.disconnect()
                } else if changed || !self.connected {
                    self.scheduleReconnect(immediate: true)
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "PocketCodex.network"))
        scheduleReconnect(immediate: true)
    }

    func setAppActive(_ active: Bool) {
        appIsActive = active
        if active {
            startLifecycle()
            Task {
                guard host.isConfigured else { return }
                if connected {
                    do {
                        _ = try await connection.rpc("thread/loaded/list", params: [:], timeout: 8)
                        await recoverPendingRuns()
                        if let id = selectedChat?.threadID, !busy.contains(id) { await loadHistory(id) }
                    } catch { await connection.disconnect(); scheduleReconnect(immediate: true) }
                } else { scheduleReconnect(immediate: true) }
            }
        } else {
            pausedQueues.formUnion(queuedPrompts.keys)
            saveCache()
            if busy.isEmpty { reconnectTask?.cancel(); reconnectTask = nil }
        }
    }

    private func scheduleReconnect(immediate: Bool = false) {
        guard lifecycleStarted, autoReconnect, host.isConfigured, networkAvailable,
              (appIsActive || !busy.isEmpty), !connecting, reconnectTask == nil else { return }
        let token = UUID()
        reconnectToken = token
        reconnectTask = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.reconnectToken == token { self.reconnectTask = nil }
            }
            var attempt = 0
            while !Task.isCancelled, self.autoReconnect, self.networkAvailable,
                  self.appIsActive || !self.busy.isEmpty {
                if self.connected { await self.recoverPendingRuns(); return }
                if !immediate || attempt > 0 {
                    let delay = ReconnectPolicy.delay(attempt: attempt, jitter: Double.random(in: 0...1))
                    self.connectionStatus = "Reconnecting in \(Int(delay))s…"
                    try? await Task.sleep(for: .seconds(delay))
                }
                guard !Task.isCancelled else { return }
                self.reconnectAttempt = attempt + 1
                await self.connect(silently: true)
                if self.connected || !self.retryAllowed { return }
                attempt += 1
            }
        }
    }

    func disconnectManually() async {
        autoReconnect = false
        reconnectTask?.cancel()
        reconnectTask = nil
        await connection.disconnect()
        connectionStatus = "Disconnected"
    }

    private func recoverPendingRuns() async {
        guard connected else { return }
        let scope = loadedCacheIdentity
        for run in Array(pendingRuns.values) {
            if busy.contains(run.threadID) || recoveryTasks[run.threadID] != nil { continue }
            let id = run.threadID
            recovering.insert(id)
            do {
                let resumed = try await connection.rpc("thread/resume", params: ["threadId": id, "excludeTurns": true,
                    "approvalPolicy": "never", "sandbox": "read-only"])
                guard loadedCacheIdentity == scope else { return }
                let resumedThread = resumed["thread"] as? [String: Any]
                let resumedStatus = (resumedThread?["status"] as? [String: Any])?["type"] as? String
                let page = try await connection.rpc("thread/turns/list", params: ["threadId": id, "limit": 1,
                    "sortDirection": "desc", "itemsView": "full"])
                guard loadedCacheIdentity == scope else { return }
                guard let turns = page["data"] as? [[String: Any]] else {
                    throw PocketError.badResponse("Could not verify the previous turn")
                }
                let turn = turns.first
                let status = turn?["status"] as? String
                if ["inProgress", "in_progress", "running"].contains(status ?? ""),
                   let turnID = turn?["id"] as? String {
                    busy.insert(id)
                    activeTurnIDs[id] = turnID
                    pendingRuns[id]?.turnID = turnID
                    chatErrors[id] = nil
                    turnStatus[id] = "Working on Mac"
                    let operation = UUID()
                    operationIDs[id] = operation
                    await loadHistory(id)
                    guard loadedCacheIdentity == scope, operationIDs[id] == operation else { return }
                    if appIsActive {
                        await alerts.begin(ChatNotificationRoute(threadID: id, projectPath: run.projectPath, hostID: hostID))
                        guard loadedCacheIdentity == scope, operationIDs[id] == operation else { return }
                        alerts.update(id, stage: .working)
                    }
                    recovering.remove(id)
                    recoveryTasks[id] = Task { [weak self] in
                        guard let self else { return }
                        var stage = RunStage.failed
                        defer {
                            if self.operationIDs[id] == operation {
                                self.busy.remove(id)
                                self.activeTurnIDs[id] = nil
                                self.turnStatus[id] = nil
                                self.recoveryTasks[id] = nil
                            }
                        }
                        do {
                            try await self.connection.waitForTurn(id)
                            guard self.operationIDs[id] == operation else { return }
                            self.pendingRuns[id] = nil
                            await self.reconcileLatestHistory(id)
                            stage = .finished
                        } catch PocketError.turnInterrupted {
                            guard self.operationIDs[id] == operation else { return }
                            self.pendingRuns[id] = nil
                            self.stoppedThreads.insert(id)
                            await self.reconcileLatestHistory(id)
                            stage = .stopped
                        } catch {
                            guard self.operationIDs[id] == operation else { return }
                            stage = .paused
                            self.pausedQueues.insert(id)
                            self.chatErrors[id] = "Connection lost. Reopen to recover the Mac’s response; nothing will be resent."
                        }
                        guard self.operationIDs[id] == operation else { return }
                        self.saveCache()
                        await self.alerts.finish(id, stage: stage)
                    }
                } else if ["completed", "interrupted", "failed"].contains(status ?? ""), resumedStatus != "active",
                          recoveredTurnMatches(turn, pending: run) {
                    pendingRuns[id] = nil
                    chatErrors[id] = status == "failed" ? "The Mac reported that the previous turn failed. Review its messages before trying again." : nil
                    if status == "interrupted" { stoppedThreads.insert(id) }
                    await loadHistory(id)
                    guard loadedCacheIdentity == scope else { return }
                    recovering.remove(id)
                } else {
                    throw PocketError.badResponse("The Mac returned an unknown turn state; refresh before sending again")
                }
            } catch {
                guard loadedCacheIdentity == scope else { return }
                recovering.remove(id)
                chatErrors[id] = "Couldn’t verify the previous turn. Reconnect before sending another message."
            }
        }
        saveCache()
    }

    private func recoveredTurnMatches(_ turn: [String: Any]?, pending: PendingRun) -> Bool {
        guard let turn else { return false }
        if let expected = pending.turnID { return turn["id"] as? String == expected }
        guard let digest = pending.promptDigest else { return false }
        return (turn["items"] as? [[String: Any]] ?? []).contains { item in
            guard item["type"] as? String == "userMessage" else { return false }
            let text = (item["content"] as? [[String: Any]] ?? []).compactMap { $0["text"] as? String }.joined(separator: "\n")
            return PromptFingerprint.make(text) == digest
        }
    }

    func allowNewMessage(afterReviewing id: String) {
        guard !busy.contains(id) else { return }
        pendingRuns[id] = nil
        chatErrors[id] = nil
        saveCache()
    }

    func threadStatus(_ id: String) -> String? {
        if recovering.contains(id) { return "Recovering" }
        if busy.contains(id) { return turnStatus[id] ?? "Working" }
        if pendingRuns[id] != nil { return "Needs sync" }
        if let count = queuedPrompts[id]?.count, count > 0 { return "\(count) queued" }
        return nil
    }

    func loadModels() async {
        guard connected, !modelsLoading else { return }
        let scope = loadedCacheIdentity
        modelsLoading = true
        modelsError = nil
        defer { if loadedCacheIdentity == scope { modelsLoading = false } }
        do {
            var cursor: String?
            var seen = Set<String>()
            var options: [CodexModelOption] = []
            repeat {
                var params: [String: Any] = ["limit": 50]
                if let cursor { params["cursor"] = cursor }
                let response = try await connection.rpc("model/list", params: params)
                guard loadedCacheIdentity == scope else { return }
                for row in response["data"] as? [[String: Any]] ?? [] {
                    guard let id = row["id"] as? String, let model = row["model"] as? String else { continue }
                    let efforts = (row["supportedReasoningEfforts"] as? [[String: Any]] ?? []).compactMap { $0["reasoningEffort"] as? String }
                    options.append(CodexModelOption(id: id, model: model,
                        name: row["displayName"] as? String ?? model, efforts: efforts,
                        defaultEffort: row["defaultReasoningEffort"] as? String,
                        isDefault: row["isDefault"] as? Bool ?? false))
                }
                cursor = response["nextCursor"] as? String
                if let cursor, !seen.insert(cursor).inserted { throw PocketError.badResponse("Model cursor repeated") }
            } while cursor != nil
            models = options
        } catch { if loadedCacheIdentity == scope { modelsError = error.localizedDescription } }
    }

    func settings(for id: String) -> GenerationSettings { generationSettings[id] ?? GenerationSettings() }
    func setSettings(_ settings: GenerationSettings, for id: String) {
        generationSettings[id] = settings
        saveCache()
    }
    func modelLabel(_ id: String) -> String {
        guard let chosen = generationSettings[id]?.model else { return "Mac default" }
        return models.first(where: { $0.model == chosen })?.name ?? chosen
    }

    @discardableResult
    func enqueue(_ prompt: String, for id: String) -> Bool {
        let text = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return false }
        guard text.utf8.count <= 65_536, queuedPrompts[id, default: []].count < 10 else {
            chatErrors[id] = "The queue holds up to 10 messages, each up to 64 KB."
            return false
        }
        let queued = QueuedPrompt(text: text)
        queuedPrompts[id, default: []].append(queued)
        guard saveCache() else {
            queuedPrompts[id]?.removeAll { $0.id == queued.id }
            chatErrors[id] = "Couldn’t save the queue. Your message is still in the composer."
            return false
        }
        return true
    }
    func removeQueued(_ prompt: UUID, from id: String) {
        guard !sendingQueuedIDs.contains(prompt) else { return }
        queuedPrompts[id]?.removeAll { $0.id == prompt }
        saveCache()
    }
    func resumeQueue(_ id: String, project: Project) {
        guard connected, appIsActive, pendingRuns[id] == nil else { return }
        pausedQueues.remove(id)
        sendNextQueued(id, project: project)
    }
    private func sendNextQueued(_ id: String, project: Project) {
        guard appIsActive, connected, !busy.contains(id), pendingRuns[id] == nil,
              !pausedQueues.contains(id), let next = queuedPrompts[id]?.first,
              !sendingQueuedIDs.contains(next.id) else { return }
        sendingQueuedIDs.insert(next.id)
        Task {
            defer { self.sendingQueuedIDs.remove(next.id) }
            await send(next.text, to: id, project: project) {
                self.queuedPrompts[id]?.removeAll { $0.id == next.id }
                self.saveCache()
            }
        }
    }

    private func recordTool(_ item: [String: Any], threadID: String, completed: Bool) {
        guard let kind = item["type"] as? String, let itemID = item["id"] as? String else { return }
        let title: String
        let detail: String
        switch kind {
        case "commandExecution":
            title = item["command"] as? String ?? "Terminal command"
            detail = item["aggregatedOutput"] as? String ?? ""
        case "webSearch": title = "Web search"; detail = item["query"] as? String ?? ""
        case "mcpToolCall": title = item["tool"] as? String ?? "Tool call"; detail = item["server"] as? String ?? ""
        default: return
        }
        let activity = ChatToolActivity(id: itemID, title: String(title.prefix(300)), detail: String(detail.suffix(16_000)), completed: completed)
        if let index = activities[threadID, default: []].firstIndex(where: { $0.id == itemID }) {
            activities[threadID]?[index] = activity
        } else {
            activities[threadID, default: []].append(activity)
            if activities[threadID, default: []].count > 100 { activities[threadID]?.removeFirst() }
        }
    }

    private func process(method: String, params: [String: Any]) {
        guard let id = params["threadId"] as? String else { return }
        if method == "turn/started", let turn = params["turn"] as? [String: Any], let turnID = turn["id"] as? String {
            activeTurnIDs[id] = turnID
        }
        if method == "item/started", let item = params["item"] as? [String: Any] {
            recordTool(item, threadID: id, completed: false)
            switch item["type"] as? String {
            case "reasoning": turnStatus[id] = "Thinking"; alerts.update(id, stage: .working)
            case "commandExecution": turnStatus[id] = "Exploring the project"; alerts.update(id, stage: .exploring)
            case "webSearch": turnStatus[id] = "Searching the web"; alerts.update(id, stage: .searching)
            case "mcpToolCall": turnStatus[id] = "Using a tool"; alerts.update(id, stage: .tool)
            case "agentMessage": turnStatus[id] = "Responding"; alerts.update(id, stage: .responding)
            default: break
            }
        }
        if method == "item/completed", let item = params["item"] as? [String: Any] {
            recordTool(item, threadID: id, completed: true)
        }
        if method == "thread/tokenUsage/updated", let usage = params["tokenUsage"] as? [String: Any],
           let total = usage["total"] as? [String: Any], let tokens = total["totalTokens"] as? Int {
            contextUsage[id] = ContextUsage(tokens: tokens, window: usage["modelContextWindow"] as? Int)
        }
        if method == "turn/completed", pendingRuns[id] != nil, !busy.contains(id) {
            pendingRuns[id] = nil
            Task { await self.loadHistory(id); self.saveCache() }
        }
        if method == "item/agentMessage/delta" {
            if turnStatus[id] != "Responding" {
                turnStatus[id] = "Responding"
                alerts.update(id, stage: .responding)
            }
            guard let delta = params["delta"] as? String, !delta.isEmpty else { return }
            let itemID = "stream-\(params["itemId"] as? String ?? "message")"
            var entries = messages[id, default: []]
            if let index = entries.firstIndex(where: { $0.id == itemID }) {
                entries[index].text += delta
            } else {
                entries.append(ChatEntry(id: itemID, role: .agent, text: delta))
            }
            messages[id] = entries
        } else if method == "item/completed",
                  let item = params["item"] as? [String: Any],
                  item["type"] as? String == "agentMessage",
                  let content = item["text"] as? String {
            let itemID = "stream-\(item["id"] as? String ?? "message")"
            var entries = messages[id, default: []]
            if let index = entries.firstIndex(where: { $0.id == itemID }) {
                entries[index].text = content
            } else {
                entries.append(ChatEntry(id: itemID, role: .agent, text: content))
            }
            messages[id] = entries
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}
