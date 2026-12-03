import Foundation
import CryptoKit

struct LibrarySnapshot: Codable {
    var savedAt = Date()
    var projects: [Project]
    var manualProjectIDs: Set<UUID>
    var sidebarProjects: [Project]
    var pinnedIDs: [String]
    var chats: [Conversation]
    var pinned: [Conversation]
    var messages: [String: [ChatEntry]]
    var pendingRuns: [String: PendingRun]
    var queuedPrompts: [String: [QueuedPrompt]]
    var generationSettings: [String: GenerationSettings]
    var lastSelection: ChatNotificationRoute?

    mutating func bound() {
        chats = Array(chats.prefix(90))
        pinned = Array(pinned.prefix(60))
        projects = Array(projects.prefix(1000))
        sidebarProjects = Array(sidebarProjects.prefix(1000))
        let recent = Set(([lastSelection?.threadID].compactMap { $0 } + chats.map(\.id) + pinned.map(\.id)).prefix(12))
        messages = messages.filter { recent.contains($0.key) }.mapValues { Array($0.suffix(80)) }
        queuedPrompts = queuedPrompts.filter { !$0.value.isEmpty }.mapValues { Array($0.prefix(10)) }
    }
}

final class LocalCache {
    private let directory: URL
    init(directory: URL? = nil) {
        self.directory = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("PocketCodex/Library", isDirectory: true)
    }
    private func file(_ identity: String) -> URL {
        let digest = SHA256.hash(data: Data(identity.utf8)).map { String(format: "%02x", $0) }.joined()
        return directory.appendingPathComponent(digest + ".json")
    }
    func read(identity: String) -> LibrarySnapshot? {
        guard let data = try? Data(contentsOf: file(identity)), data.count <= 4 * 1024 * 1024 else { return nil }
        return try? JSONDecoder().decode(LibrarySnapshot.self, from: data)
    }
    func write(_ snapshot: LibrarySnapshot, identity: String) throws {
        var snapshot = snapshot
        snapshot.bound()
        let encoder = JSONEncoder()
        var data = try encoder.encode(snapshot)
        // Transcript caches are expendable; pending run IDs and queued drafts are not.
        if data.count > 4 * 1024 * 1024 {
            snapshot.messages = [:]
            data = try encoder.encode(snapshot)
        }
        guard data.count <= 4 * 1024 * 1024 else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resource = URLResourceValues()
        resource.isExcludedFromBackup = true
        var folder = directory
        try? folder.setResourceValues(resource)
        #if os(iOS)
        try data.write(to: file(identity), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try data.write(to: file(identity), options: .atomic)
        #endif
    }
}


enum PromptFingerprint {
    static func make(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}
