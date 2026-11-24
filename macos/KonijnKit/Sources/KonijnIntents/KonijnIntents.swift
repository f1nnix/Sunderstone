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
    /// command is registered (a skill's command comes once the vault's
    /// agent skills are found, a moment after it opens).
    func waitUntilReady(command: String?) async -> Bool
    /// The commands the palette lists: id and "Category: Name".
    func commands() -> [(id: String, title: String)]
    /// Bring Konijn to the front and run the command.
    func run(command id: String) -> Bool
    /// The open vault's folder.
    var vaultPath: String? { get }

    // The Mac's core does the rest (the defaults below say so elsewhere).

    /// An action begins and ends: a Konijn launched only for actions in the
    /// background quits once they are done; one that shows Konijn
    /// (`foreground`) brings its windows.
    func intentBegan(_ name: String, foreground: Bool)
    func intentEnded(_ name: String)
    /// Write into the vault (or open a daily note), and the core's answer.
    func capture(_ capture: KonijnCapture) async -> KonijnCaptureAnswer
    /// The skills agents have in the active note's folder (and the vault's).
    func skills() -> [KonijnSkill]
    /// Start an agent run; its number for `agentRun`.
    func startAgent(prompt: String?, skill: String?, folder: String?) async -> UInt64
    /// The run started as `request`, as it is now.
    func agentRun(request: UInt64) -> KonijnAgentRun?
}

extension KonijnIntentHost {
    public func intentBegan(_ name: String, foreground: Bool) {}
    public func intentEnded(_ name: String) {}
    public func capture(_ capture: KonijnCapture) async -> KonijnCaptureAnswer {
        KonijnCaptureAnswer(ok: false, message: "Konijn can’t do this here yet.")
    }
    public func skills() -> [KonijnSkill] { [] }
    public func startAgent(prompt: String?, skill: String?, folder: String?) async -> UInt64 { 0 }
    public func agentRun(request: UInt64) -> KonijnAgentRun? { nil }
}

/// What a Shortcuts action asks the core to write (or open, or read).
/// Files are absolute paths, copied into the day's folder. Blocks are
/// items of the day's page.
public enum KonijnCapture: Sendable, Equatable {
    case newBlock(text: String?, files: [String], title: String?, open: Bool)
    /// `day`: `YYYY-MM-DD`, `nil` for today.
    case addToToday(text: String?, files: [String], target: KonijnCaptureTarget, day: String?)
    case saveToDayFolder(files: [String])
    case voiceNote(audio: String, transcript: String?, title: String?)
    /// `day`: `YYYY-MM-DD`, `nil` for today.
    case openDailyNote(day: String?)
    /// The day's note's text (`day` as above), in the answer's `text`.
    case getDailyNote(day: String?)
}

/// Where Add to Daily Note puts what it adds.
public enum KonijnCaptureTarget: Sendable, Equatable {
    /// A new block at the end of the page.
    case newBlock
    /// Under the page's last block.
    case lastBlock
    /// The page (a new block).
    case dayNote
}

/// The core's answer to a capture.
public struct KonijnCaptureAnswer: Sendable, Equatable {
    public var ok: Bool
    /// The note written or opened, vault-relative.
    public var path: String?
    /// Its wiki link (`[[Untitled 2]]`); Save to Day Folder: the files' links, one per line.
    public var link: String?
    /// The files copied in, vault-relative.
    public var paths: [String]
    /// Why it failed, for the user.
    public var message: String?
    /// Get Daily Note: the note's text.
    public var text: String?

    public init(ok: Bool, path: String? = nil, link: String? = nil, paths: [String] = [], message: String? = nil, text: String? = nil) {
        self.ok = ok
        self.path = path
        self.link = link
        self.paths = paths
        self.message = message
        self.text = text
    }
}

/// A skill agents can use (`.claude/skills/<name>/SKILL.md`).
public struct KonijnSkill: Sendable, Equatable {
    public var name: String
    public var description: String
    /// The vault folder that has it (`""`: the vault).
    public var folder: String

    public init(name: String, description: String, folder: String) {
        self.name = name
        self.description = description
        self.folder = folder
    }
}

/// An agent run, as Ask Agent waits for it.
public struct KonijnAgentRun: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case starting, running
        case done(ok: Bool)
        case failed(String)
        case cancelled
    }

    /// "Run: <skill>" or "Run: <the prompt's first words>".
    public var title: String
    public var state: State
    /// Its final text.
    public var result: String?

    public init(title: String, state: State, result: String?) {
        self.title = title
        self.state = state
        self.result = result
    }

    public var ended: Bool {
        switch state {
        case .starting, .running: false
        case .done, .failed, .cancelled: true
        }
    }
}

/// What a scripted run's `intent:` command gets back (KonijnUI's ScriptRunner).
public struct KonijnScriptedIntent: Sendable {
    public var value: String?
    public var dialog: String?

    public init(value: String?, dialog: String? = nil) {
        self.value = value
        self.dialog = dialog
    }
}

public enum KonijnIntents {
    @MainActor public static var host: (any KonijnIntentHost)?

    /// A scripted run (`--script`): actions never ask anything (no
    /// prompts for values, no system permission prompts) and don't hand
    /// over to the foreground through the system.
    @MainActor public static var isScripted = false

    /// Scripted runs perform the actions in-process: the app (which has
    /// them) sets this to construct one by name with its parameters and
    /// `perform()` it.
    @MainActor public static var scripted: (@MainActor (String, [String: String]) async throws -> KonijnScriptedIntent)?

    static let log = Logger(subsystem: "app.konijn.Konijn", category: "intents")

    /// An action's work with the host, which is told when it begins and
    /// ends (`foreground`: it shows Konijn). Doesn't wait for the vault:
    /// captures wait for it in the core.
    @MainActor
    public static func performing<T>(_ intent: String, foreground: Bool,
                                     _ work: @MainActor (any KonijnIntentHost) async throws -> T) async throws -> T {
        log.notice("\(intent, privacy: .public) perform: start at +\(processAge(), format: .fixed(precision: 3), privacy: .public)s")
        let host = try await startedHost()
        host.intentBegan(intent, foreground: foreground)
        defer {
            host.intentEnded(intent)
            note("\(intent) perform: end")
        }
        return try await work(host)
    }

    /// The host, once the app has set it.
    @MainActor
    static func startedHost() async throws -> any KonijnIntentHost {
        var waited = 0
        while host == nil && waited < 200 {
            try await Task.sleep(for: .milliseconds(25))
            waited += 1
        }
        guard let host else { throw KonijnIntentError("Konijn didn’t start.") }
        return host
    }

    /// The host, once the app has set it and is ready.
    @MainActor
    public static func readyHost(command: String? = nil, _ intent: String) async throws -> any KonijnIntentHost {
        log.notice("\(intent, privacy: .public) perform: start at +\(processAge(), format: .fixed(precision: 3), privacy: .public)s")
        let host = try await startedHost()
        try await ready(host, command: command, intent)
        return host
    }

    /// Until a vault is open (and `command`, if given, is there): up to a
    /// few seconds.
    @MainActor
    public static func ready(_ host: any KonijnIntentHost, command: String? = nil, _ intent: String) async throws {
        let ready = await host.waitUntilReady(command: command)
        log.notice("\(intent, privacy: .public) perform: ready=\(ready, privacy: .public) at +\(processAge(), format: .fixed(precision: 3), privacy: .public)s")
        guard ready else { throw KonijnIntentError("Open a vault in Konijn first.") }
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
