import Foundation
import Combine
import UIKit
import UserNotifications
import BackgroundTasks

@MainActor
final class RunAlerts: NSObject, ObservableObject, UNUserNotificationCenterDelegate {
    static let shared = RunAlerts()
    private static let taskPrefix = "cc.shadman.pocketcodex.response."

    @Published var notificationsEnabled = UserDefaults.standard.object(forKey: "notifications.enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(notificationsEnabled, forKey: "notifications.enabled") }
    }
    @Published var liveActivityEnabled = UserDefaults.standard.object(forKey: "liveActivity.enabled") as? Bool ?? true {
        didSet { UserDefaults.standard.set(liveActivityEnabled, forKey: "liveActivity.enabled") }
    }
    @Published private(set) var authorization: UNAuthorizationStatus = .notDetermined
    @Published private(set) var liveActivityStatus: String?
    @Published var destination: ChatNotificationRoute?
    var visibleThreadID: String?
    var log: ((String) -> Void)?
    private var configured = false
    private var runs: [String: Run] = [:]

    @MainActor private final class Run {
        let route: ChatNotificationRoute
        let schedulerID = RunAlerts.taskPrefix + UUID().uuidString
        let title: String
        var stage: RunStage = .starting
        var systemTask: BGTask?
        var fallbackTask: UIBackgroundTaskIdentifier = .invalid
        init(route: ChatNotificationRoute, title: String) {
            self.route = route
            self.title = title
        }
    }

    func configure() {
        guard !configured else { return }
        configured = true
        UNUserNotificationCenter.current().delegate = self
        Task { await refreshAuthorization() }
    }

    func refreshAuthorization() async {
        authorization = await UNUserNotificationCenter.current().notificationSettings().authorizationStatus
    }

    func requestAuthorizationIfNeeded() async {
        guard notificationsEnabled else { return }
        await refreshAuthorization()
        guard authorization == .notDetermined else { return }
        do {
            _ = try await UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound])
        } catch { log?("Notification permission request failed: \(error)") }
        await refreshAuthorization()
    }

    func begin(_ route: ChatNotificationRoute, title: String = "Pocket Codex") async {
        configure()
        if runs[route.threadID] != nil { await finish(route.threadID, stage: .stopped) }
        let run = Run(route: route, title: title)
        runs[route.threadID] = run
        liveActivityStatus = nil
        log?("Live Activity eligibility: enabled=\(liveActivityEnabled), appState=\(UIApplication.shared.applicationState.rawValue)")
        if #available(iOS 26.0, *), liveActivityEnabled,
           UIApplication.shared.applicationState != .background {
            // Register each unique request ID. Continued tasks may register after app launch.
            let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: run.schedulerID, using: .main) { task in
                Task { @MainActor in self.accept(task) }
            }
            guard registered else {
                liveActivityStatus = "Live Activity couldn’t register with iOS. Your chat can still run in the app."
                log?("Live Activity registration rejected")
                beginFallback(run)
                await requestAuthorizationIfNeeded()
                return
            }
            let request = BGContinuedProcessingTaskRequest(identifier: run.schedulerID, title: title,
                                                           subtitle: RunStage.starting.rawValue)
            request.strategy = .fail
            do {
                if #available(iOS 27.0, *) {
                    try await BGTaskScheduler.shared.submitTaskRequest(request)
                } else {
                    try BGTaskScheduler.shared.submit(request)
                }
                log?("Live Activity request accepted")
                await requestAuthorizationIfNeeded()
                return
            } catch {
                liveActivityStatus = "Live Activity unavailable right now. Your chat can still run in the app."
                log?("Live Activity unavailable: \(error)")
            }
        }
        beginFallback(run)
        await requestAuthorizationIfNeeded()
    }

    private func beginFallback(_ run: Run) {
        run.fallbackTask = UIApplication.shared.beginBackgroundTask(withName: "Codex response") {
            Task { @MainActor in await self.expire(run.route.threadID) }
        }
    }

    private func accept(_ task: BGTask) {
        guard let run = runs.values.first(where: { $0.schedulerID == task.identifier }) else {
            task.setTaskCompleted(success: false)
            return
        }
        run.systemTask = task
        task.expirationHandler = {
            Task { @MainActor in await self.expire(run.route.threadID) }
        }
        update(run.route.threadID, stage: run.stage)
        log?("Live Activity started")
    }

    func update(_ threadID: String, stage: RunStage) {
        guard let run = runs[threadID], !stage.isTerminal else { return }
        let changed = run.stage != stage
        run.stage = stage
        if #available(iOS 26.0, *), let task = run.systemTask as? BGContinuedProcessingTask {
            task.progress.totalUnitCount = 3
            task.progress.completedUnitCount = max(task.progress.completedUnitCount, stage.completedSteps)
            task.updateTitle(run.title, subtitle: stage.rawValue)
        }
        if changed { log?("Live progress: \(stage.rawValue)") }
    }

    func finish(_ threadID: String, stage: RunStage) async {
        guard stage.isTerminal, let run = runs.removeValue(forKey: threadID) else { return }
        if #available(iOS 26.0, *), let task = run.systemTask as? BGContinuedProcessingTask {
            task.progress.completedUnitCount = task.progress.totalUnitCount
            task.updateTitle(run.title, subtitle: stage.rawValue)
        }
        // Queue the alert before releasing the system runtime assertion.
        await notify(run.route, stage: stage, body: run.title == "Live Activity preview" ? "Live Activity preview finished. Tap to return to Pocket Codex." : nil)
        run.systemTask?.expirationHandler = nil
        run.systemTask?.setTaskCompleted(success: stage == .finished || stage == .stopped)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: run.schedulerID)
        if run.fallbackTask != .invalid { UIApplication.shared.endBackgroundTask(run.fallbackTask) }
        log?("Run ended: \(stage.rawValue)")
    }

    private func expire(_ threadID: String) async {
        guard let run = runs.removeValue(forKey: threadID) else { return }
        liveActivityStatus = "iOS paused the background session. Open the chat to reconnect."
        await notify(run.route, stage: .paused, body: "Phone monitoring paused. Reopen Pocket Codex to sync with your Mac.")
        // Ending phone runtime must not interrupt a detached Mac turn.
        // The explicit Stop control in the conversation sends turn/interrupt.
        run.systemTask?.expirationHandler = nil
        run.systemTask?.setTaskCompleted(success: false)
        if run.fallbackTask != .invalid { UIApplication.shared.endBackgroundTask(run.fallbackTask) }
        log?("Background session expired or was cancelled")
    }

    private func notify(_ route: ChatNotificationRoute, stage: RunStage, body: String? = nil) async {
        guard ChatNotificationPolicy.shouldNotify(enabled: notificationsEnabled, stage: stage,
            threadID: route.threadID, visibleThreadID: visibleThreadID,
            appIsActive: UIApplication.shared.applicationState == .active) else { return }
        let content = UNMutableNotificationContent()
        content.title = "Pocket Codex"
        content.body = body ?? (stage == .finished ? "Your response is ready. Tap to open the chat."
            : stage == .paused ? "Connection paused. Your Mac may still be working. Tap to sync."
            : "Your response was interrupted. Tap to check the chat.")
        content.sound = .default
        content.threadIdentifier = route.threadID
        content.userInfo = route.userInfo
        do {
            try await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "codex-response-" + route.threadID, content: content, trigger: nil))
            log?("Completion notification scheduled")
        } catch { log?("Notification scheduling failed: \(error)") }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let route = ChatNotificationRoute(userInfo: response.notification.request.content.userInfo) else { return }
        await MainActor.run { destination = route }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
        willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        let threadID = notification.request.content.userInfo["threadID"] as? String
        return await MainActor.run {
            if threadID == visibleThreadID { return [] }
            return [.banner, .list, .sound]
        }
    }

    #if DEBUG
    func demonstrate(_ route: ChatNotificationRoute) async {
        await begin(route, title: "Live Activity preview")
        update(route.threadID, stage: .working)
        try? await Task.sleep(for: .seconds(10))
        guard runs[route.threadID]?.title == "Live Activity preview" else { return }
        update(route.threadID, stage: .responding)
        try? await Task.sleep(for: .seconds(35))
        guard runs[route.threadID]?.title == "Live Activity preview" else { return }
        await finish(route.threadID, stage: .finished)
    }
    #endif
}

final class PocketAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        RunAlerts.shared.configure()
        return true
    }
}
