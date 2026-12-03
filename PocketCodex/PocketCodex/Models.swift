import Foundation

struct Project: Identifiable, Codable, Hashable {
    var id = UUID()
    var name: String
    var path: String
    var additionalPaths: [String]?

    var paths: [String] { [path] + (additionalPaths ?? []) }
}

struct SidebarSnapshot: Decodable {
    struct Folder: Decodable {
        var name: String
        var paths: [String]
    }
    var projects: [Folder]
    var pinnedIDs: [String]
}

struct SSHHost: Codable {
    var hostname = ""
    var port = 22
    var username = ""
    var hostPublicKey = ""
    var keepMacSessionAlive = true

    var isConfigured: Bool {
        (1...65535).contains(port) && !hostname.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && hostPublicKey.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("ssh-ed25519 ")
    }

    var cacheIdentity: String { "\(username)@\(hostname):\(port)|\(hostPublicKey.trimmingCharacters(in: .whitespacesAndNewlines))" }

    init() {}
    private enum CodingKeys: String, CodingKey { case hostname, port, username, hostPublicKey, keepMacSessionAlive }
    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        hostname = try values.decodeIfPresent(String.self, forKey: .hostname) ?? ""
        username = try values.decodeIfPresent(String.self, forKey: .username) ?? ""
        port = try values.decodeIfPresent(Int.self, forKey: .port) ?? 22
        hostPublicKey = try values.decodeIfPresent(String.self, forKey: .hostPublicKey) ?? ""
        keepMacSessionAlive = try values.decodeIfPresent(Bool.self, forKey: .keepMacSessionAlive) ?? true
    }
}

struct Conversation: Identifiable, Hashable, Codable {
    var id: String
    var title: String
    var updatedAt: Date
    var projectPath: String = ""
    var archived = false
}

struct ChatEntry: Identifiable, Hashable, Codable {
    enum Role: String, Codable { case user, agent }
    var id: String
    var role: Role
    var text: String
}

enum PocketError: LocalizedError {
    case invalidHostKey
    case turnInterrupted
    case disconnected
    case rpcTimeout(String)
    case connectionFailed(String, retryable: Bool)
    case badResponse(String)
    case missingProject
    case invalidSetup(String)

    var errorDescription: String? {
        switch self {
        case .turnInterrupted: "Response stopped."
        case .rpcTimeout(let method): "The Mac didn’t answer \(method) in time. Your prompt won’t be resent automatically."
        case .connectionFailed(let detail, _): detail
        case .invalidHostKey: "Paste the verified ssh-ed25519 host public key from your Mac (not your login key)."
        case .disconnected: "Not connected to your Mac. Open Connection and reconnect."
        case .badResponse(let detail): "Codex: \(detail)"
        case .missingProject: "Project path does not exist on the Mac."
        case .invalidSetup(let detail): detail
        }
    }
}

/// Small block parser; inline emphasis, links, and code use Foundation's Markdown renderer.
/// Unterminated fences are intentionally rendered as code while a response streams.
enum ChatMarkdown {
    enum Block: Equatable {
        case paragraph(String)
        case heading(Int, String)
        case code(language: String, text: String)
        case listItem(marker: String, text: String, depth: Int)
        case quote(String)
        case table(header: [String], rows: [[String]])
        case divider
    }

    static func blocks(_ source: String) -> [Block] {
        let lines = source.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
        var result: [Block] = []
        var paragraph: [String] = []
        var index = 0
        func flush() {
            if !paragraph.isEmpty {
                result.append(.paragraph(paragraph.joined(separator: "\n")))
                paragraph.removeAll()
            }
        }
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("```") || trimmed.hasPrefix("~~~") {
                flush()
                let fenceCharacter = trimmed.first!
                let fenceCount = trimmed.prefix(while: { $0 == fenceCharacter }).count
                let language = String(trimmed.dropFirst(fenceCount)).trimmingCharacters(in: .whitespaces)
                index += 1
                var code: [String] = []
                while index < lines.count {
                    let candidate = lines[index].trimmingCharacters(in: .whitespaces)
                    if candidate.prefix(while: { $0 == fenceCharacter }).count >= fenceCount,
                       candidate.allSatisfy({ $0 == fenceCharacter }) { break }
                    code.append(lines[index])
                    index += 1
                }
                result.append(.code(language: language, text: code.joined(separator: "\n")))
            } else if trimmed.isEmpty {
                flush()
            } else if index + 1 < lines.count, trimmed.contains("|"), isTableRule(lines[index + 1]) {
                flush()
                let header = tableCells(trimmed)
                index += 2
                var rows: [[String]] = []
                while index < lines.count, lines[index].contains("|"), !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    rows.append(tableCells(lines[index]))
                    index += 1
                }
                result.append(.table(header: header, rows: rows))
                continue
            } else if ["---", "***", "___"].contains(trimmed) {
                flush()
                result.append(.divider)
            } else if trimmed.hasPrefix("#") {
                let level = trimmed.prefix(while: { $0 == "#" }).count
                if level <= 6, trimmed.dropFirst(level).first == " " {
                    flush()
                    result.append(.heading(level, String(trimmed.dropFirst(level + 1))))
                } else { paragraph.append(line) }
            } else if trimmed.hasPrefix(">") {
                flush()
                result.append(.quote(String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)))
            } else if let item = listItem(line) {
                flush()
                result.append(item)
            } else { paragraph.append(line) }
            index += 1
        }
        flush()
        return result
    }

    private static func listItem(_ line: String) -> Block? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        let depth = min((line.count - trimmed.count) / 2, 4)
        for prefix in ["- ", "* ", "+ "] where trimmed.hasPrefix(prefix) {
            return .listItem(marker: "•", text: String(trimmed.dropFirst(2)), depth: depth)
        }
        let digits = trimmed.prefix(while: { $0.isNumber })
        guard !digits.isEmpty else { return nil }
        let rest = trimmed.dropFirst(digits.count)
        guard rest.hasPrefix(". ") || rest.hasPrefix(") ") else { return nil }
        return .listItem(marker: String(digits) + ".", text: String(rest.dropFirst(2)), depth: depth)
    }

    private static func tableCells(_ line: String) -> [String] {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|") { text.removeLast() }
        var cells: [String] = []
        var current = ""
        var escaped = false
        for character in text {
            if escaped {
                if character != "|" { current.append("\\") }
                current.append(character)
                escaped = false
            } else if character == "\\" { escaped = true }
            else if character == "|" {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else { current.append(character) }
        }
        if escaped { current.append("\\") }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func isTableRule(_ line: String) -> Bool {
        let cells = tableCells(line)
        return line.contains("|") && !cells.isEmpty && cells.allSatisfy {
            let value = $0.replacingOccurrences(of: ":", with: "").trimmingCharacters(in: .whitespaces)
            return value.count >= 3 && value.allSatisfy { $0 == "-" }
        }
    }
}

struct ChatNotificationRoute: Identifiable, Equatable, Codable {
    var id: String { threadID }
    let threadID: String
    let projectPath: String
    let hostID: String

    var userInfo: [String: String] {
        ["threadID": threadID, "projectPath": projectPath, "hostID": hostID]
    }

    init(threadID: String, projectPath: String, hostID: String) {
        self.threadID = threadID
        self.projectPath = projectPath
        self.hostID = hostID
    }

    init?(userInfo: [AnyHashable: Any]) {
        guard let thread = userInfo["threadID"] as? String, !thread.isEmpty,
              let path = userInfo["projectPath"] as? String, path.hasPrefix("/"),
              let host = userInfo["hostID"] as? String, !host.isEmpty else { return nil }
        self.init(threadID: thread, projectPath: path, hostID: host)
    }
}

enum RunStage: String {
    case starting = "Starting Codex"
    case working = "Working on your response"
    case exploring = "Exploring the project"
    case searching = "Searching the web"
    case tool = "Using a tool"
    case responding = "Writing the response"
    case finished = "Response ready"
    case failed = "Response interrupted"
    case paused = "Monitoring paused"
    case stopped = "Response stopped"

    // Three real lifecycle milestones: accepted, response started, finished.
    // These are steps, not an estimate of remaining time or token count.
    var completedSteps: Int64 {
        switch self {
        case .starting: 0
        case .working, .exploring, .searching, .tool: 1
        case .responding: 2
        case .finished, .failed, .stopped, .paused: 3
        }
    }

    var isTerminal: Bool { self == .finished || self == .failed || self == .stopped || self == .paused }
}

enum ChatNotificationPolicy {
    static func shouldNotify(enabled: Bool, stage: RunStage, threadID: String,
                             visibleThreadID: String?, appIsActive: Bool) -> Bool {
        enabled && (stage == .finished || stage == .failed || stage == .paused)
            && !(appIsActive && visibleThreadID == threadID)
    }
}


struct PendingRun: Codable, Equatable {
    let threadID: String
    let projectPath: String
    let startedAt: Date
    var turnID: String?
    var promptDigest: String?
}

struct QueuedPrompt: Codable, Identifiable, Equatable {
    var id = UUID()
    let text: String
    var createdAt = Date()
}

struct ChatToolActivity: Identifiable, Equatable {
    let id: String
    var title: String
    var detail: String
    var completed = false
}

struct CodexModelOption: Identifiable, Equatable {
    let id: String
    let model: String
    let name: String
    let efforts: [String]
    let defaultEffort: String?
    let isDefault: Bool
}

enum ReconnectPolicy {
    static func delay(attempt: Int, jitter: Double = 0) -> Double {
        min(30, pow(2, Double(max(0, min(attempt, 5))))) + max(0, min(jitter, 1))
    }
}

struct GenerationSettings: Codable, Equatable {
    var model: String?
    var effort: String?
}

struct ContextUsage: Equatable {
    var tokens: Int
    var window: Int?
    var fraction: Double? {
        guard let window, window > 0 else { return nil }
        return min(1, max(0, Double(tokens) / Double(window)))
    }
}
