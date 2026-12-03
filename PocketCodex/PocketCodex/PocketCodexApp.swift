import SwiftUI

@main
struct PocketCodexApp: App {
    @UIApplicationDelegateAdaptor(PocketAppDelegate.self) private var appDelegate
    @StateObject private var store = PocketStore()
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            Group {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("--preview-chat") {
                    ChatUXPreviewHost()
                } else {
                    ProjectsView()
                }
                #else
                ProjectsView()
                #endif
            }
                .environmentObject(store)
                .tint(.indigo)
                .onChange(of: scenePhase) { _, phase in
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("--preview-chat") { return }
                    #endif
                    if phase == .active { store.setAppActive(true) }
                    else if phase == .background { store.setAppActive(false) }
                }
                .task {
                    store.startLifecycle()
                    #if DEBUG
                    if ProcessInfo.processInfo.arguments.contains("--connect-saved-host") {
                        await store.connect()
                        if ProcessInfo.processInfo.arguments.contains("--demo-live-activity"), let chat = store.chats.rows.first {
                            await store.alerts.demonstrate(ChatNotificationRoute(threadID: chat.id,
                                projectPath: chat.projectPath, hostID: store.hostID))
                        }
                        if ProcessInfo.processInfo.arguments.contains("--verify-library") {
                            await store.loadSidebar()
                            await store.loadPage(store.pinned, reset: true)
                            if let project = store.visibleProjects.first {
                                await store.loadPage(store.feed(for: project), reset: true)
                            }
                            if let chat = store.chats.rows.first {
                                await store.loadHistory(chat.id)
                            }
                        }
                    }
                    #endif
                }
        }
    }
}
