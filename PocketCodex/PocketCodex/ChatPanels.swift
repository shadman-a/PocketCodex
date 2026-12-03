import SwiftUI

struct ModelControlsSheet: View {
    @EnvironmentObject private var store: PocketStore
    @Environment(\.dismiss) private var dismiss
    let threadID: String
    @State private var model = ""
    @State private var effort = ""
    @State private var ready = false
    private var chosen: CodexModelOption? {
        model.isEmpty ? store.models.first(where: \.isDefault) : store.models.first(where: { $0.model == model })
    }
    var body: some View {
        NavigationStack {
            Form {
                Section("Next message") {
                    Picker("Model", selection: $model) {
                        Text("Mac default").tag("")
                        ForEach(store.models) { Text($0.name).tag($0.model) }
                        if !model.isEmpty && !store.models.contains(where: { $0.model == model }) {
                            Text(model).tag(model)
                        }
                    }
                    if let chosen, !chosen.efforts.isEmpty {
                        Picker("Reasoning", selection: $effort) {
                            Text("Model default").tag("")
                            ForEach(chosen.efforts, id: \.self) { Text($0.capitalized).tag($0) }
                        }
                    }
                    if store.modelsLoading { ProgressView("Loading available models…") }
                    if let error = store.modelsError {
                        Text(error).font(.caption).foregroundStyle(.secondary)
                        Button("Try again") { Task { await store.loadModels() } }
                    }
                }
                Section {
                    LabeledContent("Access", value: "Read only")
                    Text("Applies to your next message. Models and reasoning choices come from your Mac and respect your workspace’s access.")
                        .font(.footnote).foregroundStyle(.secondary)
                }
            }
            .navigationTitle("Model & reasoning").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
            .task {
                let saved = store.settings(for: threadID)
                model = saved.model ?? ""
                effort = saved.effort ?? ""
                await store.loadModels()
                if !effort.isEmpty && !(chosen?.efforts.contains(effort) ?? false) { effort = ""; save() }
                ready = true
            }
            .onChange(of: model) { _, _ in
                guard ready else { return }
                if !(chosen?.efforts.contains(effort) ?? false) { effort = "" }
                save()
            }
            .onChange(of: effort) { _, _ in if ready { save() } }
        }
        .presentationDetents([.medium, .large])
    }
    private func save() { store.setSettings(GenerationSettings(model: model.isEmpty ? nil : model, effort: effort.isEmpty ? nil : effort), for: threadID) }
}

struct PromptQueueSheet: View {
    @EnvironmentObject private var store: PocketStore
    @Environment(\.dismiss) private var dismiss
    let threadID: String
    let project: Project
    let edit: (String) -> Void
    private var prompts: [QueuedPrompt] { store.queuedPrompts[threadID] ?? [] }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(prompts) { prompt in
                        Button {
                            edit(prompt.text)
                            store.removeQueued(prompt.id, from: threadID)
                            dismiss()
                        } label: {
                            VStack(alignment: .leading, spacing: 6) {
                                Text(prompt.text).lineLimit(5).foregroundStyle(.primary)
                                Text(store.sendingQueuedIDs.contains(prompt.id) ? "Sending…" : "Tap to edit")
                                    .font(.caption).foregroundStyle(.secondary)
                            }.padding(.vertical, 4)
                        }
                        .disabled(store.sendingQueuedIDs.contains(prompt.id))
                        .deleteDisabled(store.sendingQueuedIDs.contains(prompt.id))
                    }
                    .onDelete { offsets in
                        let ids = offsets.map { prompts[$0].id }
                        ids.forEach { store.removeQueued($0, from: threadID) }
                    }
                    if !prompts.isEmpty && (!store.busy.contains(threadID) || store.pausedQueues.contains(threadID)) {
                        Button("Resume queue", systemImage: "play.fill") {
                            store.resumeQueue(threadID, project: project)
                            dismiss()
                        }.disabled(!store.connected || store.pendingRuns[threadID] != nil)
                    }
                } footer: {
                    Text("Queued messages wait for the current reply. Stop or a dropped connection pauses the queue; resume it when you’re ready. Swipe to remove a message.")
                }
            }
            .overlay {
                if prompts.isEmpty {
                    ContentUnavailableView("Nothing queued", systemImage: "text.badge.plus",
                        description: Text("Send a follow-up while Codex is working to queue it for the next turn."))
                }
            }
            .navigationTitle("Queued messages").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
}

struct ToolActivitySheet: View {
    @EnvironmentObject private var store: PocketStore
    @Environment(\.dismiss) private var dismiss
    let threadID: String
    private var items: [ChatToolActivity] { store.activities[threadID] ?? [] }
    var body: some View {
        NavigationStack {
            List {
                ForEach(items) { item in
                    DisclosureGroup {
                        if item.detail.isEmpty {
                            Text(item.completed ? "Completed" : "In progress…").font(.caption).foregroundStyle(.secondary)
                        } else {
                            Text(item.detail).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        }
                    } label: {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: item.completed ? "checkmark.circle" : "circle.dotted")
                                .foregroundStyle(item.completed ? Color.secondary : Color.accentColor)
                            Text(item.title).font(.subheadline.monospaced()).lineLimit(3)
                        }.padding(.vertical, 4)
                    }
                }
            }
            .overlay {
                if items.isEmpty {
                    ContentUnavailableView("No tool activity", systemImage: "terminal",
                        description: Text("Commands and tool results for the messages you’ve loaded appear here."))
                }
            }
            .navigationTitle("Activity").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
}

struct ConversationSearchSheet: View {
    @EnvironmentObject private var store: PocketStore
    @Environment(\.dismiss) private var dismiss
    let threadID: String
    let jump: (String) -> Void
    @State private var query = ""
    private var matches: [ChatEntry] {
        guard !query.isEmpty else { return [] }
        return (store.messages[threadID] ?? []).filter { $0.text.localizedCaseInsensitiveContains(query) }
    }
    var body: some View {
        NavigationStack {
            List(matches) { message in
                Button {
                    jump(message.id)
                    dismiss()
                } label: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text(message.role == .user ? "You" : "Codex").font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Text(excerpt(message.text)).font(.subheadline).foregroundStyle(.primary).lineLimit(4)
                    }.padding(.vertical, 4)
                }
            }
            .searchable(text: $query, prompt: "Search loaded messages")
            .overlay {
                if matches.isEmpty {
                    ContentUnavailableView(query.isEmpty ? "Find in conversation" : "No matches",
                        systemImage: "magnifyingglass", description: Text("Search messages already loaded in this conversation. Load earlier messages to include more history."))
                }
            }
            .navigationTitle("Find in conversation").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.presentationDetents([.medium, .large])
    }
    private func excerpt(_ text: String) -> String {
        guard let range = text.range(of: query, options: .caseInsensitive) else { return String(text.prefix(240)) }
        let start = text.index(range.lowerBound, offsetBy: -70, limitedBy: text.startIndex) ?? text.startIndex
        return (start == text.startIndex ? "" : "…") + String(text[start...].prefix(280))
    }
}
