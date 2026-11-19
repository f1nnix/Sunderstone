// What Konijn's actions for Shortcuts, Spotlight and Siri act through, on the
// Mac and on iOS. The actions themselves are in the apps (macos/Intents,
// compiled into both app targets), so the system reads them from the app's
// own metadata. They run in the app's process: the app sets
// `KonijnIntents.host` at launch, and an action waits for it (and for the
// vault) before it acts.

public import Foundation
import Darwin
import os

/// What the intents need from the app (KonijnUI implements it on macOS,
/// KonijnMobileUI on iOS).
@MainActor
public protocol KonijnIntentHost: AnyObject {
    /// Wait (up to a few seconds) until a vault is open and, if given, the
    /// command is registered (plugin commands come a moment after launch).
    func waitUntilReady(command: String?) async -> Bool
    /// The commands the palette lists: id and "Category: Name".
    func commands() -> [(id: String, title: String)]
    /// Bring Konijn to the front and run the command.
    func run(command id: String) -> Bool
    /// The open vault's folder.
    var vaultPath: String? { get }
}

public enum KonijnIntents {
    @MainActor public static var host: (any KonijnIntentHost)?

    static let log = Logger(subsystem: "app.konijn.Konijn", category: "intents")

    /// The host, once the app has set it and is ready.
    @MainActor
    public static func readyHost(command: String? = nil, _ intent: String) async throws -> any KonijnIntentHost {
        log.notice("\(intent, privacy: .public) perform: start at +\(processAge(), format: .fixed(precision: 3), privacy: .public)s")
        var waited = 0
        while host == nil && waited < 200 {
            try await Task.sleep(for: .milliseconds(25))
            waited += 1
        }
        guard let host else { throw KonijnIntentError("Konijn didn’t start.") }
        let ready = await host.waitUntilReady(command: command)
        log.notice("\(intent, privacy: .public) perform: ready=\(ready, privacy: .public) at +\(processAge(), format: .fixed(precision: 3), privacy: .public)s")
        guard ready else { throw KonijnIntentError("Open a vault in Konijn first.") }
        return host
    }

    /// Seconds since this process started (for the timing log).
    public static func processAge() -> Double {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, getpid()]
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0 else { return -1 }
        let start = info.kp_proc.p_un.__p_starttime
        let started = Double(start.tv_sec) + Double(start.tv_usec) / 1_000_000
        return Date().timeIntervalSince1970 - started
    }

    /// For the app: note something in the same log.
    public static func note(_ message: String) {
        log.notice("\(message, privacy: .public) at +\(processAge(), format: .fixed(precision: 3), privacy: .public)s")
    }
}

/// An action's failure, as Shortcuts shows it.
public struct KonijnIntentError: Error, CustomLocalizedStringResourceConvertible {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var localizedStringResource: LocalizedStringResource { "\(message)" }
}
