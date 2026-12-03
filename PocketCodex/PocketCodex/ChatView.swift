import SwiftUI
import UIKit

private enum ChatPanel: String, Identifiable {
    case model, queue, activity, search
    var id: String { rawValue }
}

private struct SelectedMessage: Identifiable {
    let id: String
    let text: String
}

struct ChatView: View {
    @EnvironmentObject private var store: PocketStore
    let project: Project
    let threadID: String
    @SceneStorage private var draft: String
    @FocusState private var composerFocused: Bool
    @State private var loadingOlder = false
    @State private var followingLatest = true
    @State private var atBottom = true
    @State private var userScrolling = false
    @State private var selection: SelectedMessage?
    @State private var showConnection = false
    @State private var sendCount = 0
    @State private var panel: ChatPanel?
    @State private var jumpTarget: String?
    @State private var confirmNewMessage = false
    private let bottomID = "conversation-bottom"

    init(project: Project, threadID: String) {
        self.project = project
        self.threadID = threadID
        _draft = SceneStorage(wrappedValue: "", "chat-draft-\(threadID)")
    }

    private var entries: [ChatEntry] { store.messages[threadID] ?? [] }
    private var running: Bool { store.busy.contains(threadID) }
    private var title: String { store.conversationTitle(threadID) }
    private var transcript: String {
        entries.map { "\($0.role == .user ? "You" : "Codex")\n\($0.text)" }.joined(separator: "\n\n")
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 28) {
                    historyHeader(proxy)
                    if entries.isEmpty && !store.historyLoading.contains(threadID) && store.historyErrors[threadID] == nil {
                        ChatWelcome(projectName: project.name) { text in
                            draft = text
                            composerFocused = true
                        }
                        .padding(.top, 32)
                    }
                    ForEach(entries) { entry in
                        TranscriptMessage(
                            entry: entry,
                            streaming: running && entry.id == entries.last?.id,
                            failed: store.failedMessageIDs[threadID] == entry.id,
                            select: { selection = SelectedMessage(id: entry.id, text: entry.text) },
                            usePrompt: { draft = entry.text; composerFocused = true }
                        )
                        .id(entry.id)
                    }
                    if running {
                        HStack(spacing: 9) {
                            ProgressView().controlSize(.small)
                            Text(store.stopping.contains(threadID) ? "Stopping…" : (store.turnStatus[threadID] ?? "Thinking") + "…")
                                .font(.subheadline).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(store.stopping.contains(threadID) ? "Stopping response" : "Codex is \(store.turnStatus[threadID] ?? "thinking")")
                    } else if store.stoppedThreads.contains(threadID) {
                        Text("Response stopped").font(.caption).foregroundStyle(.secondary)
                    }
                    Color.clear.frame(height: 1).id(bottomID)
                }
                .frame(maxWidth: 720)
                .padding(.horizontal, 20)
                .padding(.top, 20)
                .padding(.bottom, 20)
                .frame(maxWidth: .infinity)
            }
            .scrollDismissesKeyboard(.interactively)
            .modifier(ChatScrollTracking(atBottom: $atBottom, following: $followingLatest, interacting: $userScrolling))
            .overlay(alignment: .bottom) {
                if !followingLatest && !entries.isEmpty {
                    Button {
                        followingLatest = true
                        userScrolling = false
                        withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(bottomID, anchor: .bottom) }
                    } label: {
                        Label("Latest", systemImage: "arrow.down")
                            .font(.subheadline.weight(.medium))
                            .padding(.horizontal, 15).frame(minHeight: 44)
                            .background(.regularMaterial, in: Capsule())
                            .overlay(Capsule().strokeBorder(Color(uiColor: .separator).opacity(0.3), lineWidth: 0.5))
                            .shadow(color: .black.opacity(0.08), radius: 8, y: 3)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Jump to latest message")
                    .padding(.bottom, 10)
                }
            }
            .onChange(of: entries.count) { _, _ in follow(proxy) }
            .onChange(of: entries.last?.text) { _, _ in follow(proxy) }
            .onChange(of: running) { _, _ in follow(proxy) }
            .onChange(of: jumpTarget) { _, target in
                guard let target else { return }
                followingLatest = false
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(target, anchor: .center) }
            }
            .onChange(of: composerFocused) { _, focused in
                if focused && followingLatest {
                    withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(bottomID, anchor: .bottom) }
                }
            }
            .task(id: threadID) {
                if entries.isEmpty { await store.loadHistory(threadID) }
                guard !Task.isCancelled else { return }
                await Task.yield()
                proxy.scrollTo(bottomID, anchor: .bottom)
            }
        }
        .background(Color(uiColor: .systemBackground))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.hidden, for: .tabBar)
        .toolbar {
            ToolbarItem(placement: .principal) {
                VStack(spacing: 2) {
                    Text(title).font(.headline).lineLimit(1)
                    Text(project.name).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
            }
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button("Find in conversation", systemImage: "magnifyingglass") { panel = .search }
                        .keyboardShortcut("f", modifiers: .command)
                    Button("Model & reasoning", systemImage: "slider.horizontal.3") { panel = .model }
                    Button("Activity", systemImage: "terminal") { panel = .activity }
                    Button("Queued messages", systemImage: "text.badge.plus") { panel = .queue }
                    Button("Sync conversation", systemImage: "arrow.clockwise") { Task { await store.syncConversation(threadID) } }
                    Divider()
                    if !entries.isEmpty {
                        ShareLink(item: transcript) { Label("Share messages", systemImage: "square.and.arrow.up") }
                    }
                    Button { UIPasteboard.general.string = project.path } label: {
                        Label("Copy project path", systemImage: "folder")
                    }
                    Button { showConnection = true } label: {
                        Label("Connection", systemImage: "network")
                    }
                } label: { Image(systemName: "ellipsis.circle") }
                .accessibilityLabel("Conversation options")
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) {
            VStack(spacing: 0) {
                if !store.connected {
                    HStack(spacing: 8) {
                        Image(systemName: "wifi.slash")
                        Text(store.connectionStatus).font(.subheadline).lineLimit(1)
                        Spacer()
                        Button(store.connecting ? "Connecting…" : "Reconnect") {
                            if store.host.isConfigured { Task { await store.connect() } }
                            else { showConnection = true }
                        }.font(.subheadline.weight(.semibold)).disabled(store.connecting)
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 20).padding(.vertical, 10)
                }
                if let error = store.chatErrors[threadID] {
                    Label(error, systemImage: "exclamationmark.circle")
                        .font(.footnote).foregroundStyle(.red)
                        .frame(maxWidth: 720, alignment: .leading)
                        .padding(.horizontal, 20).padding(.top, 8)
                        .textSelection(.enabled)
                }
                if store.pendingRuns[threadID] != nil && !running {
                    HStack {
                        Button("Check previous send") { Task { await store.syncConversation(threadID) } }
                        Spacer()
                        Button("Allow a new message") { confirmNewMessage = true }
                    }.font(.caption).padding(.horizontal, 20).padding(.top, 8)
                }
                MessageComposer(text: $draft, focus: $composerFocused, running: running,
                    stopping: store.stopping.contains(threadID), connected: store.connected,
                    model: store.modelLabel(threadID), usage: store.contextUsage[threadID],
                    queued: store.queuedPrompts[threadID]?.count ?? 0, canSteer: store.canSteer(threadID),
                    controls: { panel = .model }, queue: { panel = .queue }, send: send,
                    steer: steer, stop: { Task { await store.stop(threadID) } })
            }
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .onAppear { store.alerts.visibleThreadID = threadID }
        .onDisappear {
            if store.alerts.visibleThreadID == threadID { store.alerts.visibleThreadID = nil }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: sendCount)
        .sheet(item: $selection) { message in TextSelectionSheet(text: message.text) }
        .sheet(isPresented: $showConnection) { ConnectionView() }
        .sheet(item: $panel) { panel in
            switch panel {
            case .model: ModelControlsSheet(threadID: threadID)
            case .queue: PromptQueueSheet(threadID: threadID, project: project) { draft = $0; composerFocused = true }
            case .activity: ToolActivitySheet(threadID: threadID)
            case .search: ConversationSearchSheet(threadID: threadID) { jumpTarget = $0 }
            }
        }
        .confirmationDialog("Allow another message?", isPresented: $confirmNewMessage, titleVisibility: .visible) {
            Button("Allow a new message") { store.allowNewMessage(afterReviewing: threadID) }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The previous send hasn’t been confirmed. The Mac may still finish it. Sending again could create another turn.")
        }
    }

    private func follow(_ proxy: ScrollViewProxy) {
        guard followingLatest, !loadingOlder, !userScrolling else { return }
        proxy.scrollTo(bottomID, anchor: .bottom)
    }

    @ViewBuilder
    private func historyHeader(_ proxy: ScrollViewProxy) -> some View {
        if let error = store.historyErrors[threadID] {
            VStack(spacing: 8) {
                Text("Couldn’t load messages").font(.subheadline.weight(.medium))
                Text(error).font(.caption).foregroundStyle(.secondary)
                Button("Try again") { Task { await store.loadHistory(threadID, older: !entries.isEmpty) } }
            }.frame(maxWidth: .infinity)
        } else if store.historyLoading.contains(threadID) {
            ProgressView(loadingOlder ? "Loading earlier messages…" : "Loading conversation…")
                .font(.caption).frame(maxWidth: .infinity).padding(.vertical, 8)
        } else if store.historyHasMore.contains(threadID) {
            Button {
                let anchor = entries.first?.id
                loadingOlder = true
                followingLatest = false
                Task {
                    await store.loadHistory(threadID, older: true)
                    await Task.yield()
                    if let anchor { proxy.scrollTo(anchor, anchor: .top) }
                    loadingOlder = false
                }
            } label: {
                Label("Earlier messages", systemImage: "clock.arrow.circlepath").font(.subheadline)
                    .frame(minHeight: 44)
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func steer() {
        let submitted = draft
        Task {
            if await store.steer(submitted, in: threadID), draft == submitted { draft = "" }
        }
    }

    private func send() {
        let submittedDraft = draft
        guard !submittedDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if running {
            if store.enqueue(submittedDraft, for: threadID) { draft = ""; sendCount += 1 }
            return
        }
        guard store.connected else { return }
        followingLatest = true
        userScrolling = false
        sendCount += 1
        Task {
            await store.send(submittedDraft, to: threadID, project: project) {
                if draft == submittedDraft { draft = "" }
            }
        }
    }
}

private struct ChatScrollTracking: ViewModifier {
    @Binding var atBottom: Bool
    @Binding var following: Bool
    @Binding var interacting: Bool

    @ViewBuilder func body(content: Content) -> some View {
        if #available(iOS 18.0, *) {
            content
                .onScrollGeometryChange(for: Bool.self) { geometry in
                    geometry.contentSize.height - geometry.visibleRect.maxY < 100
                } action: { _, nearBottom in
                    atBottom = nearBottom
                    if interacting { following = nearBottom }
                }
                .onScrollPhaseChange { _, phase in
                    if phase == .interacting { interacting = true }
                    if phase == .idle && interacting {
                        following = atBottom
                        interacting = false
                    }
                }
        } else {
            content.simultaneousGesture(DragGesture().onChanged { _ in following = false })
        }
    }
}

private struct MessageComposer: View {
    @Binding var text: String
    var focus: FocusState<Bool>.Binding
    let running: Bool
    let stopping: Bool
    let connected: Bool
    let model: String
    let usage: ContextUsage?
    let queued: Int
    let canSteer: Bool
    let controls: () -> Void
    let queue: () -> Void
    let send: () -> Void
    let steer: () -> Void
    let stop: () -> Void
    private var canSend: Bool { connected && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Button(action: controls) {
                    HStack(spacing: 5) {
                        Text(model).lineLimit(1)
                        Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                    }.frame(minHeight: 36)
                }.buttonStyle(.plain).accessibilityLabel("Model and reasoning: \(model)")
                Spacer(minLength: 0)
                if let fraction = usage?.fraction {
                    Text("\(Int(fraction * 100))% context").monospacedDigit()
                        .accessibilityLabel("Context used: \(Int(fraction * 100)) percent")
                }
                if queued > 0 {
                    Button(action: queue) { Label("\(queued) queued", systemImage: "text.badge.plus").frame(minHeight: 36) }
                        .buttonStyle(.plain)
                }
            }
            .font(.caption).foregroundStyle(.secondary).padding(.horizontal, 6)
            HStack(alignment: .bottom, spacing: 8) {
                TextField(running ? "Add a follow-up…" : "Message Codex", text: $text, axis: .vertical)
                    .focused(focus).lineLimit(1...7).font(.body)
                    .padding(.leading, 16).padding(.vertical, 12)
                    .accessibilityLabel(running ? "Follow-up message" : "Message Codex")
                if running {
                    Button(action: stop) {
                        Group {
                            if stopping { ProgressView() }
                            else { Image(systemName: "stop.fill").font(.system(size: 15, weight: .semibold)) }
                        }.frame(width: 44, height: 44)
                    }
                    .buttonStyle(.plain).foregroundStyle(.secondary)
                    .disabled(stopping || !connected).accessibilityLabel("Stop response")
                    .keyboardShortcut(".", modifiers: .command)
                }
                Button(action: send) {
                    Image(systemName: running ? "text.badge.plus" : "arrow.up")
                        .font(.system(size: 17, weight: .semibold)).frame(width: 44, height: 44)
                        .foregroundStyle(Color(uiColor: .systemBackground))
                        .background(canSend ? Color.primary : Color.secondary.opacity(0.25), in: Circle())
                        .contentTransition(.symbolEffect(.replace))
                }
                .buttonStyle(.plain).disabled(!canSend)
                .accessibilityLabel(running ? "Queue follow-up" : "Send message")
                .keyboardShortcut(.return, modifiers: .command)
                .contextMenu {
                    if running {
                        Button("Queue for next turn", systemImage: "text.badge.plus", action: send)
                        Button("Steer current turn", systemImage: "arrow.triangle.turn.up.right.diamond", action: steer)
                            .disabled(!canSteer)
                    }
                }
                .padding(4)
            }
            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 27))
            .overlay(RoundedRectangle(cornerRadius: 27).strokeBorder(Color(uiColor: .separator).opacity(0.25), lineWidth: 0.5))
        }
        .frame(maxWidth: 760).padding(.horizontal, 16).padding(.bottom, 10)
        .frame(maxWidth: .infinity)
    }
}

private struct TranscriptMessage: View {
    let entry: ChatEntry
    let streaming: Bool
    let failed: Bool
    let select: () -> Void
    let usePrompt: () -> Void

    var body: some View {
        Group {
            if entry.role == .user {
                HStack(alignment: .bottom, spacing: 8) {
                    Spacer(minLength: 40)
                    VStack(alignment: .trailing, spacing: 6) {
                        Text(entry.text)
                            .font(.body).lineSpacing(3)
                            .textSelection(.enabled)
                            .padding(.horizontal, 16).padding(.vertical, 12)
                            .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 21))
                        if failed {
                            Label("Not sent", systemImage: "exclamationmark.circle.fill")
                                .font(.caption).foregroundStyle(.red)
                        }
                    }
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    MarkdownMessage(text: entry.text).equatable()
                    if !streaming {
                        HStack(spacing: 2) {
                            CopyMessageButton(text: entry.text)
                            Button(action: select) { Image(systemName: "text.cursor") .frame(width: 44, height: 44) }
                                .accessibilityLabel("Select response text")
                            ShareLink(item: entry.text) {
                                Image(systemName: "square.and.arrow.up").frame(width: 44, height: 44)
                            }.accessibilityLabel("Share response")
                        }
                        .font(.system(size: 15))
                        .foregroundStyle(.secondary).buttonStyle(.plain)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .contextMenu {
            Button { UIPasteboard.general.string = entry.text } label: { Label("Copy", systemImage: "doc.on.doc") }
            Button(action: select) { Label("Select text", systemImage: "text.cursor") }
            if entry.role == .user {
                Button(action: usePrompt) { Label("Use as prompt", systemImage: "square.and.pencil") }
            }
            ShareLink(item: entry.text) { Label("Share", systemImage: "square.and.arrow.up") }
        }
    }
}

private struct CopyMessageButton: View {
    let text: String
    @State private var copied = false
    var body: some View {
        Button {
            UIPasteboard.general.string = text
            copied = true
        } label: {
            Image(systemName: copied ? "checkmark" : "doc.on.doc").frame(width: 44, height: 44)
                .contentTransition(.symbolEffect(.replace))
        }
        .accessibilityLabel(copied ? "Copied" : "Copy response")
        .sensoryFeedback(.success, trigger: copied)
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
    }
}

private struct MarkdownMessage: View, Equatable {
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(Array(ChatMarkdown.blocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .paragraph(let text):
                    inline(text).font(.body).lineSpacing(5)
                case .heading(let level, let text):
                    inline(text).font(level <= 2 ? .title3.weight(.semibold) : .headline)
                        .padding(.top, 6)
                case .code(let language, let code):
                    CodeBlock(language: language, code: code)
                case .listItem(let marker, let text, let depth):
                    HStack(alignment: .firstTextBaseline, spacing: 10) {
                        Text(marker).foregroundStyle(.secondary).frame(minWidth: 16, alignment: .trailing)
                        inline(text).lineSpacing(4)
                    }.padding(.leading, CGFloat(depth * 14))
                case .quote(let text):
                    HStack(spacing: 12) {
                        RoundedRectangle(cornerRadius: 2).fill(.quaternary).frame(width: 3)
                        inline(text).foregroundStyle(.secondary).lineSpacing(4)
                    }.fixedSize(horizontal: false, vertical: true)
                case .table(let header, let rows):
                    MarkdownTable(header: header, rows: rows)
                case .divider: Divider().padding(.vertical, 3)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .textSelection(.enabled)
        .tint(.accentColor)
    }

    private func inline(_ text: String) -> Text {
        Text((try? AttributedString(markdown: text,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))) ?? AttributedString(text))
    }
}

private struct CodeBlock: View {
    let language: String
    let code: String
    @State private var copied = false
    @State private var wrap = false
    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text(language.isEmpty ? "Code" : language).font(.caption.monospaced()).foregroundStyle(.secondary)
                Spacer()
                Button { wrap.toggle() } label: {
                    Image(systemName: wrap ? "arrow.left.and.right" : "text.alignleft").frame(width: 44, height: 44)
                }.buttonStyle(.plain).foregroundStyle(.secondary)
                    .accessibilityLabel(wrap ? "Scroll long code lines horizontally" : "Wrap long code lines")
                Button {
                    UIPasteboard.general.string = code
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption.weight(.medium)).frame(minHeight: 44)
                }
                .buttonStyle(.plain).foregroundStyle(.secondary)
                .accessibilityLabel(copied ? "Code copied" : "Copy code")
            }.padding(.horizontal, 14)
            Divider()
            if wrap {
                Text(code).font(.system(.callout, design: .monospaced)).lineSpacing(3)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            } else {
                ScrollView(.horizontal) {
                    Text(code).font(.system(.callout, design: .monospaced)).lineSpacing(3)
                        .textSelection(.enabled).fixedSize(horizontal: true, vertical: true)
                        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Color(uiColor: .separator).opacity(0.3), lineWidth: 0.5))
        .task(id: copied) {
            guard copied else { return }
            try? await Task.sleep(for: .seconds(2))
            if !Task.isCancelled { copied = false }
        }
    }
}

private struct MarkdownTable: View {
    let header: [String]
    let rows: [[String]]
    var body: some View {
        ScrollView(.horizontal) {
            Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 12) {
                GridRow {
                    ForEach(Array(header.enumerated()), id: \.offset) { _, cell in
                        Text(.init(cell)).font(.subheadline.weight(.semibold)).frame(maxWidth: 260, alignment: .leading)
                    }
                }
                Divider().gridCellUnsizedAxes(.horizontal)
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    GridRow {
                        ForEach(Array(header.indices), id: \.self) { column in
                            Text(.init(column < row.count ? row[column] : ""))
                                .font(.subheadline).frame(maxWidth: 260, alignment: .leading)
                        }
                    }
                }
            }.padding(14)
        }
        .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
    }
}

private struct ChatWelcome: View {
    let projectName: String
    let choose: (String) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 22) {
            Image(systemName: "terminal").font(.system(size: 28, weight: .medium))
                .frame(width: 58, height: 58)
                .background(Color(uiColor: .secondarySystemBackground), in: RoundedRectangle(cornerRadius: 17))
            VStack(alignment: .leading, spacing: 8) {
                Text("What are we working on?").font(.title2.weight(.semibold))
                Text("Ask Codex about \(projectName).")
                    .font(.body).foregroundStyle(.secondary)
            }
            VStack(spacing: 0) {
                ForEach(["Summarize this project", "Explain the architecture", "What should I look at first?"], id: \.self) { prompt in
                    Button { choose(prompt) } label: {
                        HStack {
                            Text(prompt).font(.subheadline)
                            Spacer()
                            Image(systemName: "arrow.up.left").font(.caption).foregroundStyle(.secondary)
                        }.padding(.vertical, 15)
                    }.buttonStyle(.plain)
                    if prompt != "What should I look at first?" { Divider() }
                }
            }
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct TextSelectionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let text: String
    var body: some View {
        NavigationStack {
            SelectableText(text: text)
                .navigationTitle("Select text").navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button("Copy all") { UIPasteboard.general.string = text }
                    }
                    ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
                }
        }
    }
}

private struct SelectableText: UIViewRepresentable {
    let text: String
    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        view.isSelectable = true
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.backgroundColor = .systemBackground
        view.textColor = .label
        view.textContainerInset = UIEdgeInsets(top: 20, left: 20, bottom: 20, right: 20)
        view.textContainer.lineFragmentPadding = 0
        return view
    }
    func updateUIView(_ view: UITextView, context: Context) {
        if view.text != text { view.text = text }
    }
}

#Preview("Rich response") {
    ScrollView {
        MarkdownMessage(text: """
        ## Here’s how the connection works
        Your iPhone talks to **your Mac** over SSH. The Mac runs Codex and streams the reply back.

        1. Verify the host key.
        2. Connect with your phone’s public key.

        ```swift
        let result = try await connection.rpc("thread/list", params: [:])
        ```

        | Surface | Runs on |
        | --- | --- |
        | Interface | iPhone |
        | Codex | Mac |
        """
        ).padding(20)
    }
}

#if DEBUG
struct ChatUXPreviewHost: View {
    private static let project = Project(name: "PocketCodex", path: "/Projects/PocketCodex")
    @StateObject private var previewStore: PocketStore = {
        let store = PocketStore(persistenceEnabled: false)
        store.prepareChatPreview(project: project, messages: [
            ChatEntry(id: "question", role: .user, text: "Walk me through the connection flow and show the Swift call."),
            ChatEntry(id: "answer", role: .agent, text: """
            ## A direct connection to your Mac
            Your iPhone handles the interface. **Your Mac runs Codex** and streams the response back over SSH.

            1. Verify the Mac’s host key.
            2. Authenticate with the key stored on your phone.
            3. Start a conversation in your project.

            ### Start with the recent chats
            Fetch a small page first, then load more as you scroll:

            ```swift
            let result = try await connection.rpc(
                "thread/list",
                params: ["limit": 30]
            )
            ```

            You can keep reading while a response streams. Use **Latest** whenever you want to jump back down.
            """)
        ])
        return store
    }()
    var body: some View {
        NavigationStack {
            ChatView(project: Self.project, threadID: "ux-preview")
        }.environmentObject(previewStore)
    }
}
#endif
