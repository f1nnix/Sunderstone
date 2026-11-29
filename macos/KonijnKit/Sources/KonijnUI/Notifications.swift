#if os(macOS)
// System notifications: an agent's `app.notify` and agent runs that ended
// (the core's `Notifier`), and the approvals that come while Konijn is in
// the background (ApprovalPresenter). Permission is asked once, lazily,
// with the first notification: the system shows its own prompt and
// remembers the answer. A click on a notification opens its link (a run's
// session in the Claude app), else brings Konijn forward. While Konijn is
// in front, a notification goes only to Notification Center: the core
// shows it as a notice already.
//
// Scripted runs (`--script`) post nothing and never ask: they record what
// would have been posted, for the scenarios. Nor do they open links in
// other apps (`ExternalLinks`): they record those too.

import AppKit
import KonijnRust
import UserNotifications

/// The core's `Notifier`: called on the runtime's thread, it hops to the
/// main actor and returns at once.
final class AgentNotifier: KonijnRust.Notifier, Sendable {
    func notify(title: String?, body: String, open: String?) {
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                _ = SystemNotifications.shared.post(title: title, body: body, open: open)
            }
        }
    }
}

/// Links the core opens in other apps (the Claude app's, a file's), through
/// the workspace; a scripted run records them instead.
@MainActor
enum ExternalLinks {
    /// A scripted run: record instead of opening.
    static var recording = false
    /// Scripted runs: every link, in order.
    private(set) static var opened: [String] = []

    static func open(_ url: String) {
        if recording { return opened.append(url) }
        if let u = URL(string: url) { NSWorkspace.shared.open(u) }
    }

    static func clearRecorded() { opened.removeAll() }
}

@MainActor
final class SystemNotifications: NSObject, UNUserNotificationCenterDelegate {
    static let shared = SystemNotifications()

    /// A notification as posted (or, in a scripted run, as it would be).
    struct Posted: Equatable {
        var id: String
        var title: String?
        var subtitle: String?
        var body: String
        /// What a click opens.
        var open: String?
        /// Still delivered: not withdrawn.
        var live = true
    }

    /// A scripted run: record instead of posting.
    private(set) var recording = false
    /// Scripted runs: every notification, in order.
    private(set) var recorded: [Posted] = []
    /// Scripted runs: Dock bounces asked for and not cancelled.
    private(set) var attentionRequests = 0
    private var installed = false
    private var serial = 0
    /// The one permission request of this run, shared by the notifications
    /// that wait for its answer.
    private var authorization: Task<Bool, Never>?

    /// A notification center exists only for an app bundle (not a bare
    /// executable, as `swift run` makes).
    private var center: UNUserNotificationCenter? {
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return nil }
        return UNUserNotificationCenter.current()
    }

    /// The center's delegate from launch on (a click on a notification of an
    /// earlier run reaches it too). `recording`: a scripted run.
    func install(recording: Bool) {
        self.recording = recording
        guard !recording, !installed, let center else { return }
        installed = true
        center.delegate = self
    }

    /// Post a notification (`id`: to withdraw it later; `open`: the link a
    /// click opens). Asks for permission the first time; without it,
    /// nothing shows.
    @discardableResult
    func post(title: String?, subtitle: String? = nil, body: String, id: String? = nil, open: String? = nil) -> String {
        serial += 1
        let id = id ?? "konijn-\(serial)"
        if recording {
            recorded.append(Posted(id: id, title: title, subtitle: subtitle, body: body, open: open))
            return id
        }
        guard let center else { return id }
        let content = UNMutableNotificationContent()
        if let title, !title.isEmpty { content.title = title }
        if let subtitle, !subtitle.isEmpty { content.subtitle = subtitle }
        content.body = body
        content.sound = .default
        if let open { content.userInfo = ["open": open] }
        let request = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        Task { @MainActor in
            guard await self.authorized(center) else { return }
            try? await center.add(request)
        }
        return id
    }

    /// Take a notification back (its question went away).
    func withdraw(_ id: String) {
        if recording {
            for i in recorded.indices where recorded[i].id == id { recorded[i].live = false }
            return
        }
        guard let center else { return }
        center.removePendingNotificationRequests(withIdentifiers: [id])
        center.removeDeliveredNotifications(withIdentifiers: [id])
    }

    /// The Dock icon bounces until Konijn comes forward (or it is cancelled).
    func requestAttention() -> Int? {
        if recording {
            attentionRequests += 1
            return attentionRequests
        }
        return NSApp.requestUserAttention(.criticalRequest)
    }

    func cancelAttention(_ request: Int) {
        if recording {
            attentionRequests = max(0, attentionRequests - 1)
            return
        }
        NSApp.cancelUserAttentionRequest(request)
    }

    /// Scripted runs: forget what was recorded.
    func clearRecorded() {
        recorded.removeAll()
    }

    private func authorized(_ center: UNUserNotificationCenter) async -> Bool {
        switch await center.notificationSettings().authorizationStatus {
        case .authorized, .provisional, .ephemeral:
            return true
        case .notDetermined:
            // The system's prompt, once per run; later notifications wait
            // for the same answer.
            if authorization == nil {
                authorization = Task { @MainActor in
                    (try? await center.requestAuthorization(options: [.alert, .sound])) ?? false
                }
            }
            return await authorization?.value ?? false
        default:
            return false
        }
    }

    // MARK: - UNUserNotificationCenterDelegate

    /// In front: only Notification Center (the core shows a notice).
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            willPresent notification: UNNotification) async -> UNNotificationPresentationOptions {
        [.list]
    }

    /// A click: its link opens (a run's session in the Claude app); else
    /// Konijn comes forward, with the window an approval's sheet is on.
    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse) async {
        let open = response.notification.request.content.userInfo["open"] as? String
        await MainActor.run {
            if let open { ExternalLinks.open(open) } else { SystemNotifications.bringForward() }
        }
    }

    static func bringForward() {
        AppStore.shared?.leaveHeadless()
        NSApp.activate()
        let store = AppStore.shared
        let window = store?.approvals.sheetParent ?? store?.activeWindow?.window ?? store?.orderedWindows.first?.window
        window?.makeKeyAndOrderFront(nil)
    }
}
#endif
