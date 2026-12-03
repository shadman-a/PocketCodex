import Foundation
import Combine

// Compile this test double with the real Models.swift and PocketStore.swift.
@MainActor final class CodexConnection {
    @Published var connected = true
    var onEvent: ((String, [String: Any]) -> Void)?
    var handler: (String, [String: Any]) async throws -> [String: Any] = { _, _ in [:] }
    var sidebarCalls = 0
    var waitHandler: (String) async throws -> Void = { _ in }
    func connect(_ host: SSHHost) async throws { connected = true }
    func disconnect() async { connected = false }
    func rpc(_ method: String, params: [String: Any], timeout: Double = 45) async throws -> [String: Any] { try await handler(method, params) }
    func waitForTurn(_ id: String) async throws { try await waitHandler(id) }
    func record(_ text: String) {}
    func sidebarSnapshot() async throws -> SidebarSnapshot {
        sidebarCalls += 1
        return SidebarSnapshot(projects: [.init(name: "Mac project", paths: ["/repo", "/other-root"])], pinnedIDs: ["pin1", "pin2"])
    }
}

@MainActor final class RunAlerts {
    static let shared = RunAlerts()
    @Published var destination: ChatNotificationRoute?
    var visibleThreadID: String?
    var log: ((String) -> Void)?
    var starts: [ChatNotificationRoute] = []
    var endings: [RunStage] = []
    func begin(_ route: ChatNotificationRoute, title: String = "Pocket Codex") async {
        starts.append(route)
    }
    func update(_ threadID: String, stage: RunStage) {}
    func finish(_ threadID: String, stage: RunStage) async { endings.append(stage) }
}

@main struct HistoryPagingChecks {
    @MainActor static func main() async {
        let store = PocketStore(persistenceEnabled: false)
        store.projects = []
        var requests: [[String: Any]] = []
        store.connection.handler = { method, params in
            precondition(method == "thread/list")
            requests.append(params)
            let second = params["cursor"] != nil
            let rows: [[String: Any]] = (second ? ["first", "second"] : ["first"]).map {
                ["id": $0, "cwd": "/repo", "name": $0, "updatedAt": 42]
            }
            var response: [String: Any] = ["data": rows]
            if !second { response["nextCursor"] = "page2" }
            return response
        }
        await store.syncHistory()
        precondition(requests.count == 1 && store.chats.rows.count == 1 && store.chats.hasMore)
        precondition(requests[0]["limit"] as? Int == 30 && requests[0]["archived"] as? Bool == false)
        await store.loadPage(store.chats)
        precondition(requests.count == 2 && store.chats.rows.count == 2 && !store.chats.hasMore)
        await store.loadPage(store.chats)
        precondition(requests.count == 2, "Exhausted feeds must not fetch again")
        store.chats.archived = true
        store.chats.query = "needle"
        await store.loadPage(store.chats, reset: true)
        precondition(requests.last?["archived"] as? Bool == true && requests.last?["searchTerm"] as? String == "needle")
        precondition(requests.last?["cursor"] == nil && store.chats.rows.count == 1)
        store.connection.handler = { _, _ in ["data": [[String: Any]](), "nextCursor": "page2"] }
        await store.loadPage(store.chats)
        precondition(store.chats.error?.contains("cursor repeated") == true)
        precondition(store.chats.rows.count == 1, "A failed page must not erase existing rows")
        await store.loadSidebar()
        precondition(store.visibleProjects.count == 1 && store.visibleProjects[0].name == "Mac project")
        let projectFeed = store.feed(for: store.visibleProjects[0])
        precondition(projectFeed.paths == ["/repo", "/other-root"])
        store.connection.handler = { method, params in
            precondition(method == "thread/read" && params["includeTurns"] as? Bool == false)
            let id = params["threadId"] as! String
            return ["thread": ["id": id, "cwd": "/repo", "preview": id]]
        }
        await store.loadPage(store.pinned)
        precondition(store.pinned.rows.map(\.id) == ["pin1", "pin2"] && !store.pinned.hasMore)
        precondition(store.connection.sidebarCalls == 1)
        var messageRequests = 0
        store.connection.handler = { method, params in
            precondition(method == "thread/turns/list" && params["limit"] as? Int == 20)
            messageRequests += 1
            let older = params["cursor"] != nil
            let item: [String: Any] = ["type": "agentMessage", "id": older ? "old" : "new", "text": older ? "earlier" : "recent"]
            var response: [String: Any] = ["data": [["items": [item]]]]
            if !older { response["nextCursor"] = "older" }
            return response
        }
        await store.loadHistory("chat")
        precondition(messageRequests == 1 && store.messages["chat"]?.count == 1 && store.historyHasMore.contains("chat"))
        await store.loadHistory("chat", older: true)
        precondition(messageRequests == 2 && store.messages["chat"]?.map(\.id) == ["old", "new"])
        precondition(!store.historyHasMore.contains("chat"))
        // Search responses can arrive out of order; only the current query may publish.
        var delayed: CheckedContinuation<[String: Any], Never>?
        store.chats.query = "old"
        store.connection.handler = { _, params in
            if params["searchTerm"] as? String == "old" {
                return await withCheckedContinuation { delayed = $0 }
            }
            return ["data": [["id": "current", "cwd": "/repo", "name": "Current result"]]]
        }
        let previousRequest = Task { await store.loadPage(store.chats, reset: true) }
        while delayed == nil { await Task.yield() }
        store.chats.query = "current"
        await store.loadPage(store.chats, reset: true)
        delayed?.resume(returning: ["data": [["id": "stale", "cwd": "/repo"]]])
        await previousRequest.value
        precondition(store.chats.rows.map(\.id) == ["current"])

        // Sending failures must keep the draft (the acceptance callback must not fire).
        let project = store.projectForPath("/repo")
        var accepted = 0
        store.connection.handler = { _, _ in throw PocketError.badResponse("Test rejection") }
        await store.send("Keep my draft", to: "failed", project: project) { accepted += 1 }
        precondition(accepted == 0 && store.chatErrors["failed"] != nil)
        precondition(store.failedMessageIDs["failed"] != nil && store.messages["failed"]?.count == 1)

        // A successful retry replaces the unsent bubble and clears the draft once accepted.
        store.connection.handler = { method, params in
            switch method {
            case "thread/resume":
                precondition(params["sandbox"] as? String == "read-only")
                return [:]
            case "turn/start": return ["turn": ["id": "turn1"]]
            case "thread/turns/list":
                return ["data": [["items": [
                    ["type": "userMessage", "id": "persisted-user", "content": [["text": "Keep my draft"]]],
                    ["type": "agentMessage", "id": "persisted-reply", "text": "Done"]
                ]]]]
            default: preconditionFailure("Unexpected request: \(method)")
            }
        }
        await store.send("Keep my draft", to: "failed", project: project) { accepted += 1 }
        precondition(accepted == 1 && store.chatErrors["failed"] == nil)
        precondition(store.messages["failed"]?.map(\.id) == ["persisted-user", "persisted-reply"])
        precondition(!store.busy.contains("failed"))

        // Stop during turn startup queues a single interrupt and is a normal end state.
        var interrupts = 0
        store.connection.waitHandler = { _ in throw PocketError.turnInterrupted }
        store.connection.handler = { method, _ in
            switch method {
            case "thread/resume": return [:]
            case "turn/start":
                await store.stop("stoppable")
                return ["turn": ["id": "turn-stop"]]
            case "turn/interrupt":
                interrupts += 1
                await store.stop("stoppable") // A repeated tap must not issue another interrupt.
                return [:]
            case "thread/turns/list": return ["data": [[String: Any]]()]
            default: preconditionFailure("Unexpected request: \(method)")
            }
        }
        await store.send("Stop me", to: "stoppable", project: project)
        precondition(interrupts == 1 && store.chatErrors["stoppable"] == nil)
        precondition(!store.busy.contains("stoppable") && !store.stopping.contains("stoppable"))
        precondition(store.stoppedThreads.contains("stoppable"))

        precondition(ChatMarkdown.blocks("## Hello") == [.heading(2, "Hello")])
        precondition(ChatMarkdown.blocks("```swift\n    let value = 1\n```") == [.code(language: "swift", text: "    let value = 1")])
        precondition(ChatMarkdown.blocks("~~~sh\necho hello") == [.code(language: "sh", text: "echo hello")])
        precondition(ChatMarkdown.blocks("1. First\n  - Nested") == [
            .listItem(marker: "1.", text: "First", depth: 0),
            .listItem(marker: "•", text: "Nested", depth: 1)
        ])
        precondition(ChatMarkdown.blocks("| A | B |\n| --- | :---: |\n| one | two |") == [
            .table(header: ["A", "B"], rows: [["one", "two"]])
        ])
        precondition(ChatMarkdown.blocks("a | b\nordinary text") == [.paragraph("a | b\nordinary text")])
        precondition(ChatMarkdown.blocks("####### literal") == [.paragraph("####### literal")])
        precondition(Array(store.alerts.endings.suffix(3)) == [.failed, .finished, .stopped])
        let route = ChatNotificationRoute(threadID: "chat", projectPath: "/repo", hostID: "me@mac:22")
        precondition(ChatNotificationRoute(userInfo: route.userInfo) == route)
        precondition(ChatNotificationRoute(userInfo: ["threadID": "chat", "projectPath": "relative", "hostID": "mac"]) == nil)
        precondition(ChatNotificationRoute(userInfo: ["threadID": "chat"]) == nil)
        precondition(!ChatNotificationPolicy.shouldNotify(enabled: true, stage: .finished,
            threadID: "chat", visibleThreadID: "chat", appIsActive: true))
        precondition(ChatNotificationPolicy.shouldNotify(enabled: true, stage: .finished,
            threadID: "chat", visibleThreadID: "chat", appIsActive: false))
        precondition(ChatNotificationPolicy.shouldNotify(enabled: true, stage: .failed,
            threadID: "chat", visibleThreadID: "other", appIsActive: true))
        precondition(!ChatNotificationPolicy.shouldNotify(enabled: false, stage: .finished,
            threadID: "chat", visibleThreadID: nil, appIsActive: false))
        precondition(!ChatNotificationPolicy.shouldNotify(enabled: true, stage: .stopped,
            threadID: "chat", visibleThreadID: nil, appIsActive: false))
        precondition(RunStage.starting.completedSteps == 0 && RunStage.responding.completedSteps == 2)
        precondition(RunStage.finished.isTerminal && !RunStage.working.isTerminal)
        // Catalog-backed model settings are forwarded without changing read-only access.
        let optionsStore = PocketStore(persistenceEnabled: false)
        optionsStore.connection.handler = { method, _ in
            precondition(method == "model/list")
            return ["data": [["id": "available", "model": "workspace-model", "displayName": "Workspace model",
                "supportedReasoningEfforts": [["reasoningEffort": "high"]], "isDefault": true]]]
        }
        await optionsStore.loadModels()
        precondition(optionsStore.models.first?.efforts == ["high"])
        optionsStore.setSettings(GenerationSettings(model: "workspace-model", effort: "high"), for: "model-chat")
        var modelSent = false
        optionsStore.connection.handler = { method, params in
            switch method {
            case "thread/resume": return [:]
            case "turn/start":
                precondition(params["model"] as? String == "workspace-model")
                precondition(params["effort"] as? String == "high")
                precondition((params["sandboxPolicy"] as? [String: String])?["type"] == "readOnly")
                precondition(params["approvalPolicy"] as? String == "never")
                modelSent = true
                return ["turn": ["id": "model-turn"]]
            case "thread/turns/list": return ["data": [[String: Any]]()]
            default: preconditionFailure("Unexpected request: \(method)")
            }
        }
        await optionsStore.send("Use my choice", to: "model-chat", project: project)
        precondition(modelSent)

        // A dropped start response is uncertain, not a failed/unsent message.
        let recoveryStore = PocketStore(persistenceEnabled: false)
        var uncertainStarts = 0
        recoveryStore.connection.handler = { method, _ in
            switch method {
            case "thread/resume": return [:]
            case "turn/start": uncertainStarts += 1; throw PocketError.disconnected
            default: preconditionFailure("Unexpected request: \(method)")
            }
        }
        await recoveryStore.send("Recover exactly once", to: "uncertain", project: project)
        precondition(recoveryStore.pendingRuns["uncertain"] != nil)
        precondition(recoveryStore.failedMessageIDs["uncertain"] == nil)
        precondition(recoveryStore.alerts.endings.last == .paused)
        var finishRecovered: CheckedContinuation<Void, Error>?
        var waitStarts = 0
        recoveryStore.connection.waitHandler = { _ in
            waitStarts += 1
            try await withCheckedThrowingContinuation { finishRecovered = $0 }
        }
        recoveryStore.connection.handler = { method, _ in
            switch method {
            case "thread/resume": return ["thread": ["status": ["type": "active"]]]
            case "thread/turns/list": return ["data": [["id": "still-running", "status": "inProgress", "items": [[String: Any]]()]]]
            case "turn/start": uncertainStarts += 1; preconditionFailure("Recovery resent the prompt")
            default: preconditionFailure("Unexpected recovery request: \(method)")
            }
        }
        await recoveryStore.syncConversation("uncertain")
        for _ in 0..<1000 where finishRecovered == nil { await Task.yield() }
        precondition(finishRecovered != nil && recoveryStore.busy.contains("uncertain"))
        precondition(recoveryStore.chatErrors["uncertain"] == nil)
        await recoveryStore.syncConversation("uncertain")
        precondition(waitStarts == 1 && uncertainStarts == 1)
        finishRecovered?.resume()
        for _ in 0..<1000 where recoveryStore.busy.contains("uncertain") { await Task.yield() }
        precondition(!recoveryStore.busy.contains("uncertain") && recoveryStore.pendingRuns["uncertain"] == nil)

        // A previous unrelated turn must not be mistaken for an uncertain send.
        let unconfirmed = PocketStore(persistenceEnabled: false)
        unconfirmed.connection.handler = { method, _ in
            if method == "thread/resume" { return [:] }
            if method == "turn/start" { throw PocketError.rpcTimeout("turn/start") }
            preconditionFailure("Unexpected request")
        }
        await unconfirmed.send("New request", to: "missing-ack", project: project)
        unconfirmed.connection.handler = { method, _ in
            if method == "thread/resume" { return ["thread": ["status": ["type": "idle"]]] }
            return ["data": [["id": "old-turn", "status": "completed", "items": [
                ["id": "old-user", "type": "userMessage", "content": [["text": "Old request"]]]
            ]]]]
        }
        await unconfirmed.syncConversation("missing-ack")
        precondition(unconfirmed.pendingRuns["missing-ack"] != nil)
        unconfirmed.allowNewMessage(afterReviewing: "missing-ack")
        precondition(unconfirmed.pendingRuns["missing-ack"] == nil)

        // Queues advance after confirmed completion and pause after Stop.
        let queueStore = PocketStore(persistenceEnabled: false)
        precondition(queueStore.enqueue("Follow-up", for: "queued"))
        var queuedInputs: [String] = []
        queueStore.connection.handler = { method, params in
            switch method {
            case "thread/resume": return [:]
            case "turn/start":
                let input = params["input"] as! [[String: String]]
                queuedInputs.append(input[0]["text"]!)
                return ["turn": ["id": "queue-turn-\(queuedInputs.count)"]]
            case "thread/turns/list": return ["data": [[String: Any]]()]
            default: preconditionFailure("Unexpected request")
            }
        }
        await queueStore.send("First", to: "queued", project: project)
        for _ in 0..<1000 where queuedInputs.count < 2 || queueStore.busy.contains("queued") { await Task.yield() }
        precondition(queuedInputs == ["First", "Follow-up"])
        precondition(queueStore.queuedPrompts["queued"]?.isEmpty == true)
        precondition(queueStore.enqueue("Wait for me", for: "stopped-queue"))
        queueStore.connection.waitHandler = { _ in throw PocketError.turnInterrupted }
        await queueStore.send("Stop this", to: "stopped-queue", project: project)
        for _ in 0..<10 { await Task.yield() }
        precondition(queueStore.pausedQueues.contains("stopped-queue"))
        precondition(queueStore.queuedPrompts["stopped-queue"]?.count == 1)
        let stoppedCount = queuedInputs.count
        queueStore.connection.waitHandler = { _ in }
        queueStore.resumeQueue("stopped-queue", project: project)
        for _ in 0..<1000 where queuedInputs.count == stoppedCount || queueStore.busy.contains("stopped-queue") { await Task.yield() }
        precondition(queuedInputs.last == "Wait for me")
        precondition(queueStore.queuedPrompts["stopped-queue"]?.isEmpty == true)
        for index in 0..<10 { precondition(queueStore.enqueue("Item \(index)", for: "bounded")) }
        precondition(!queueStore.enqueue("Overflow", for: "bounded"))
        precondition(!queueStore.enqueue(String(repeating: "x", count: 65_537), for: "large"))

        // Steer uses the active turn ID and never creates another turn.
        let steering = PocketStore(persistenceEnabled: false)
        var completeSteering: CheckedContinuation<Void, Error>?
        var sentSteer = false
        steering.connection.waitHandler = { _ in try await withCheckedThrowingContinuation { completeSteering = $0 } }
        steering.connection.handler = { method, params in
            switch method {
            case "thread/resume": return [:]
            case "turn/start": return ["turn": ["id": "exact-turn"]]
            case "turn/steer":
                precondition(params["expectedTurnId"] as? String == "exact-turn")
                sentSteer = true
                return [:]
            case "thread/turns/list": return ["data": [[String: Any]]()]
            default: preconditionFailure("Unexpected request")
            }
        }
        let runningSend = Task { await steering.send("Investigate", to: "steer-chat", project: project) }
        for _ in 0..<1000 where completeSteering == nil { await Task.yield() }
        precondition(steering.canSteer("steer-chat"))
        let guided = await steering.steer("Focus on reconnect", in: "steer-chat")
        precondition(guided && sentSteer)
        completeSteering?.resume()
        await runningSend.value

        // Tool output and context usage remain inspectable, without entering the transcript as replies.
        optionsStore.connection.onEvent?("item/started", ["threadId": "model-chat", "item": ["id": "cmd", "type": "commandExecution", "command": "git status"]])
        optionsStore.connection.onEvent?("item/completed", ["threadId": "model-chat", "item": ["id": "cmd", "type": "commandExecution", "command": "git status", "aggregatedOutput": "clean"]])
        precondition(optionsStore.activities["model-chat"]?.count == 1 && optionsStore.activities["model-chat"]?.first?.completed == true)
        optionsStore.connection.onEvent?("thread/tokenUsage/updated", ["threadId": "model-chat", "tokenUsage": ["total": ["totalTokens": 25], "modelContextWindow": 100]])
        precondition(optionsStore.contextUsage["model-chat"]?.fraction == 0.25)
        precondition(ReconnectPolicy.delay(attempt: 0) == 1 && ReconnectPolicy.delay(attempt: 2) == 4)
        precondition(ReconnectPolicy.delay(attempt: 100, jitter: 0.5) == 30.5)

        // Offline caches are bounded and scoped by the verified Mac identity.
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("PocketCache-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let disk = LocalCache(directory: temporary)
        let manyChats = (0..<100).map { Conversation(id: "chat-\($0)", title: "Chat \($0)", updatedAt: .now, projectPath: "/repo") }
        var snapshot = LibrarySnapshot(projects: [project], manualProjectIDs: [project.id], sidebarProjects: [project], pinnedIDs: ["chat-0"],
            chats: manyChats, pinned: [], messages: ["chat-0": (0..<100).map { ChatEntry(id: "m-\($0)", role: .user, text: "Message") }],
            pendingRuns: [:], queuedPrompts: ["chat-0": [QueuedPrompt(text: "Saved draft")]], generationSettings: [:],
            lastSelection: ChatNotificationRoute(threadID: "chat-0", projectPath: "/repo", hostID: "a"))
        do {
            try disk.write(snapshot, identity: "Mac A verified-key-1")
            snapshot.chats = [Conversation(id: "other", title: "Other Mac", updatedAt: .now, projectPath: "/elsewhere")]
            try disk.write(snapshot, identity: "Mac B verified-key-2")
            precondition(disk.read(identity: "Mac A verified-key-1")?.chats.count == 90)
            precondition(disk.read(identity: "Mac A verified-key-1")?.messages["chat-0"]?.count == 80)
            precondition(disk.read(identity: "Mac A verified-key-1")?.queuedPrompts["chat-0"]?.first?.text == "Saved draft")
            precondition(disk.read(identity: "Mac B verified-key-2")?.chats.first?.id == "other")
            precondition(disk.read(identity: "Mac A different-key") == nil)
        } catch { preconditionFailure("Cache check failed: \(error)") }
        print("PASS: paging, notifications, Mac recovery without replay, queue/steer, model controls, activity/context, and private offline caches")
    }
}
