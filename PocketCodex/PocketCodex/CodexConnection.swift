import Foundation
import Citadel
import Crypto
import NIO

/// JSON-RPC over pinned SSH. Persistent mode attaches to a private Mac Unix socket;
/// the Mac's native app-server outlives the phone transport.
@MainActor
final class CodexConnection: ObservableObject {
    @Published private(set) var connected = false
    @Published private(set) var activity = "Disconnected"
    private var ssh: SSHClient?
    private var writer: TTYStdinWriter?
    private var execTask: Task<Void, Never>?
    private var heartbeatTask: Task<Void, Never>?
    private var readyTimeout: Task<Void, Never>?
    private var readyContinuation: CheckedContinuation<Void, Error>?
    private var readyFailure: Error?
    private var epoch = UUID()
    private var nextID = 1
    private var pending: [Int: CheckedContinuation<[String: Any], Error>] = [:]
    private var deadlines: [Int: Task<Void, Never>] = [:]
    private var writes: [Int: Task<Void, Never>] = [:]
    private var rawBuffer = Data()
    private var turnWaiters: [String: (UUID, CheckedContinuation<Void, Error>)] = [:]
    private var finishedTurns: [String: String] = [:]
    private var connectionStage = "SSH setup"
    private var serverError = ""
    private let maximumMessageBytes = 16 * 1024 * 1024
    var onEvent: ((String, [String: Any]) -> Void)?

    func record(_ detail: String) {
        let line = "\(Date().ISO8601Format()) \(detail)\n"
        print("PocketCodex: \(detail)")
        guard let directory = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first else { return }
        let url = directory.appendingPathComponent("connection.log")
        if let size = try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? NSNumber,
           size.intValue > 1_048_576 {
            let previous = directory.appendingPathComponent("connection.previous.log")
            try? FileManager.default.removeItem(at: previous)
            try? FileManager.default.moveItem(at: url, to: previous)
        }
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let handle = try? FileHandle(forWritingTo: url) {
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: Data(line.utf8))
        }
    }

    static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private func command(persistent: Bool) throws -> String {
        guard persistent else { return "/bin/zsh -lic 'exec codex app-server'" }
        guard let resource = Bundle.main.url(forResource: "pocket_codex_bridge", withExtension: "py") else {
            throw PocketError.invalidSetup("The persistent-session bridge is missing from this build.")
        }
        let script = try String(contentsOf: resource, encoding: .utf8)
        return "/bin/zsh -lic " + Self.shellQuote("exec /usr/bin/python3 -u -c " + Self.shellQuote(script))
    }

    func connect(_ host: SSHHost) async throws {
        await disconnect()
        let session = epoch
        readyFailure = nil
        serverError = ""
        connectionStage = "SSH setup"
        do {
            guard host.isConfigured else { throw PocketError.invalidSetup("Enter your Mac address, username, and verified host key.") }
            guard !host.hostname.contains("@") else { throw PocketError.invalidSetup("Enter only the address in Host; put your login name in Username.") }
            let identity = try SSHKeys.privateKey()
            let hostKey = try SSHKeys.trustedHostKey(host.hostPublicKey)
            let remoteCommand = try command(persistent: host.keepMacSessionAlive)
            connectionStage = "SSH authentication"
            activity = "Connecting to Mac…"
            let settings = SSHClientSettings(host: host.hostname.trimmingCharacters(in: .whitespacesAndNewlines),
                port: host.port, authenticationMethod: { .ed25519(username: host.username, privateKey: identity) },
                hostKeyValidator: .trustedKeys(Set([hostKey])))
            let client = try await SSHClient.connect(to: settings)
            guard epoch == session, !Task.isCancelled else {
                try? await client.close()
                throw CancellationError()
            }
            ssh = client
            connectionStage = "Starting Codex"
            activity = host.keepMacSessionAlive ? "Attaching Mac session…" : "Starting Codex…"
            execTask = Task { [weak self] in
                do {
                    try await client.withExec(remoteCommand) { inbound, outbound in
                        guard let self, self.epoch == session else { throw CancellationError() }
                        self.writer = outbound
                        self.readyTimeout?.cancel()
                        self.readyContinuation?.resume()
                        self.readyContinuation = nil
                        for try await packet in inbound {
                            guard self.epoch == session else { return }
                            switch packet {
                            case .stdout(var bytes):
                                self.receive(Data(bytes.readBytes(length: bytes.readableBytes) ?? []), session: session)
                            case .stderr(var bytes):
                                let text = String(decoding: bytes.readBytes(length: bytes.readableBytes) ?? [], as: UTF8.self)
                                self.serverError = String((self.serverError + text).suffix(2000))
                                if !text.isEmpty { self.record("Mac stderr: \(text)") }
                            }
                        }
                    }
                    guard let self, self.epoch == session else { return }
                    self.stopWithError(PocketError.disconnected)
                } catch {
                    guard let self, self.epoch == session else { return }
                    self.stopWithError(error)
                }
            }
            readyTimeout = Task { [weak self] in
                try? await Task.sleep(for: .seconds(20))
                guard !Task.isCancelled, let self, self.epoch == session else { return }
                self.stopWithError(PocketError.rpcTimeout("SSH exec setup"))
            }
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if writer != nil { readyTimeout?.cancel(); continuation.resume() }
                else if let readyFailure { continuation.resume(throwing: readyFailure) }
                else { readyContinuation = continuation }
            }
            connectionStage = "Codex initialization"
            _ = try await rpc("initialize", params: [
                "clientInfo": ["name": "pocket_codex_iphone", "title": "Pocket Codex", "version": "0.2.0"]
            ])
            try await send(["method": "initialized", "params": [:]], session: session)
            guard epoch == session, !Task.isCancelled else { throw CancellationError() }
            connected = true
            activity = "Connected"
            record(host.keepMacSessionAlive ? "Persistent Mac session connected" : "Direct Mac session connected")
            startHeartbeat(session)
        } catch {
            guard epoch == session else { throw CancellationError() }
            let detail = "\(connectionStage): \(String(describing: error))" + (serverError.isEmpty ? "" : "\nMac: \(serverError)")
            let retryable: Bool
            let description = (String(describing: error) + " " + serverError).lowercased()
            if case PocketError.invalidHostKey = error { retryable = false }
            else if case PocketError.invalidSetup = error { retryable = false }
            else { retryable = !["authentication", "invalidhostkey", "update codex", "missing from this build"].contains(where: description.contains) }
            let client = ssh
            ssh = nil
            stopWithError(error)
            execTask?.cancel()
            try? await client?.close()
            record(detail)
            throw PocketError.connectionFailed(detail, retryable: retryable)
        }
    }

    func disconnect() async {
        epoch = UUID()
        let client = ssh
        ssh = nil
        execTask?.cancel()
        execTask = nil
        stopWithError(PocketError.disconnected)
        rawBuffer.removeAll(keepingCapacity: false)
        finishedTurns.removeAll()
        try? await client?.close()
    }

    private func stopWithError(_ error: Error) {
        connected = false
        writer = nil
        readyFailure = error
        activity = error.localizedDescription
        heartbeatTask?.cancel()
        readyTimeout?.cancel()
        readyContinuation?.resume(throwing: error)
        readyContinuation = nil
        for id in Array(pending.keys) { finishRequest(id, error: error) }
        for (_, waiter) in turnWaiters.values { waiter.resume(throwing: error) }
        turnWaiters.removeAll()
    }

    private func startHeartbeat(_ session: UUID) {
        heartbeatTask?.cancel()
        heartbeatTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(25))
                guard !Task.isCancelled, let self, self.epoch == session, self.connected else { return }
                do { _ = try await self.rpc("thread/loaded/list", params: [:], timeout: 10) }
                catch {
                    guard self.epoch == session, !Task.isCancelled else { return }
                    self.record("Heartbeat failed; reconnect required")
                    self.stopWithError(error)
                    let client = self.ssh
                    self.ssh = nil
                    try? await client?.close()
                    return
                }
            }
        }
    }

    private func send(_ value: [String: Any], session: UUID) async throws {
        guard epoch == session, let writer else { throw PocketError.disconnected }
        let serialized = try JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])
        guard serialized.count <= maximumMessageBytes else { throw PocketError.invalidSetup("This message is too large to send.") }
        var bytes = ByteBuffer()
        bytes.writeBytes(serialized)
        bytes.writeInteger(UInt8(10))
        try await writer.write(bytes)
    }

    private func finishRequest(_ id: Int, result: [String: Any]? = nil, error: Error? = nil) {
        deadlines.removeValue(forKey: id)?.cancel()
        writes.removeValue(forKey: id)?.cancel()
        guard let continuation = pending.removeValue(forKey: id) else { return }
        if let error { continuation.resume(throwing: error) }
        else { continuation.resume(returning: result ?? [:]) }
    }

    func rpc(_ method: String, params: [String: Any], timeout: Double = 45) async throws -> [String: Any] {
        try Task.checkCancellation()
        guard writer != nil else { throw PocketError.disconnected }
        let id = nextID
        nextID += 1
        let session = epoch
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                pending[id] = continuation
                deadlines[id] = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard !Task.isCancelled else { return }
                    self?.finishRequest(id, error: PocketError.rpcTimeout(method))
                }
                writes[id] = Task { [weak self] in
                    guard let self else { return }
                    do { try await self.send(["id": id, "method": method, "params": params], session: session) }
                    catch { self.finishRequest(id, error: error) }
                }
            }
        } onCancel: { Task { @MainActor [weak self] in self?.finishRequest(id, error: CancellationError()) } }
    }

    private func receive(_ data: Data, session: UUID) {
        guard epoch == session else { return }
        rawBuffer.append(data)
        guard rawBuffer.count <= maximumMessageBytes else {
            stopWithError(PocketError.invalidSetup("The Mac sent an oversized protocol message.")); return
        }
        while let newline = rawBuffer.firstIndex(of: 10) {
            let line = Data(rawBuffer[..<newline])
            rawBuffer.removeSubrange(...newline)
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { continue }
            handle(message, session: session)
        }
    }

    private func handle(_ message: [String: Any], session: UUID) {
        if let id = message["id"], let method = message["method"] as? String {
            let response: [String: Any]
            switch method {
            case "item/commandExecution/requestApproval", "item/fileChange/requestApproval":
                response = ["id": id, "result": ["decision": "decline"]]
            case "item/permissions/requestApproval": response = ["id": id, "result": ["permissions": [:]]]
            case "mcpServer/elicitation/request": response = ["id": id, "result": ["action": "decline", "content": NSNull()]]
            default: response = ["id": id, "error": ["code": -32601, "message": "Unavailable in read-only mode"]]
            }
            Task { try? await self.send(response, session: session) }
            return
        }
        if let id = message["id"] as? Int {
            if let error = message["error"] as? [String: Any] {
                finishRequest(id, error: PocketError.badResponse(error["message"] as? String ?? "Unknown RPC error"))
            } else { finishRequest(id, result: message["result"] as? [String: Any] ?? [:]) }
            return
        }
        guard let method = message["method"] as? String, let params = message["params"] as? [String: Any] else { return }
        if method == "turn/started", let thread = params["threadId"] as? String { finishedTurns[thread] = nil }
        onEvent?(method, params)
        if method == "turn/completed", let thread = params["threadId"] as? String {
            let status = (params["turn"] as? [String: Any])?["status"] as? String ?? "completed"
            if let (_, waiter) = turnWaiters.removeValue(forKey: thread) {
                complete(waiter, status: status)
            } else { finishedTurns[thread] = status }
        }
    }

    private func complete(_ waiter: CheckedContinuation<Void, Error>, status: String) {
        if status == "completed" { waiter.resume() }
        else if status == "interrupted" { waiter.resume(throwing: PocketError.turnInterrupted) }
        else { waiter.resume(throwing: PocketError.badResponse("Turn ended: \(status)")) }
    }

    func waitForTurn(_ threadID: String) async throws {
        try Task.checkCancellation()
        if let status = finishedTurns.removeValue(forKey: threadID) {
            if status == "interrupted" { throw PocketError.turnInterrupted }
            if status != "completed" { throw PocketError.badResponse("Turn ended: \(status)") }
            return
        }
        guard connected else { throw PocketError.disconnected }
        let token = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                guard turnWaiters[threadID] == nil else {
                    continuation.resume(throwing: PocketError.invalidSetup("This chat is already being monitored.")); return
                }
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                turnWaiters[threadID] = (token, continuation)
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.turnWaiters[threadID]?.0 == token else { return }
                self.turnWaiters.removeValue(forKey: threadID)?.1.resume(throwing: CancellationError())
            }
        }
    }

    /// Read only the desktop sidebar metadata, never credentials or message contents.
    func sidebarSnapshot() async throws -> SidebarSnapshot {
        guard let ssh else { throw PocketError.disconnected }
        let session = epoch
        let script = #"""
        import json, os
        from pathlib import Path
        p = Path(os.environ.get("CODEX_HOME", str(Path.home()/".codex"))) / ".codex-global-state.json"
        d = json.loads(p.read_text()) if p.exists() else {}
        projects = d.get("local-projects", {})
        order = d.get("project-order", [])
        keys = list(dict.fromkeys(order + list(projects)))
        out = []
        for k in keys:
            v = projects.get(k, {})
            roots = [r for r in v.get("rootPaths", []) if isinstance(r, str) and r.startswith("/")]
            if roots:
                out.append({"name": v.get("name") or Path(roots[0]).name, "paths": roots})
        if not out:
            roots = d.get("electron-saved-workspace-roots", [])
            for k, v in d.items():
                if k.startswith("electron-owner-value:electron-saved-workspace-roots:") and isinstance(v, list):
                    roots += v
            for r in dict.fromkeys(roots):
                if isinstance(r, str) and r.startswith("/"):
                    out.append({"name": Path(r).name or r, "paths": [r]})
        pins = [x.removeprefix("local:") for x in d.get("pinned-thread-ids", []) if isinstance(x, str)]
        print(json.dumps({"projects": out, "pinnedIDs": pins}))
        """#
        let quoted = "'" + script.replacingOccurrences(of: "'", with: "'\\''") + "'"
        var output = try await ssh.executeCommand("/usr/bin/python3 -c " + quoted, maxResponseSize: 2 * 1024 * 1024)
        let data = Data(output.readBytes(length: output.readableBytes) ?? [])
        guard session == epoch else { throw CancellationError() }
        return try JSONDecoder().decode(SidebarSnapshot.self, from: data)
    }

}
