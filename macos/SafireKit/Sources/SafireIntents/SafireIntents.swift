// Safire's actions for Shortcuts, Spotlight and Siri (docs/intents-plan.md).
// PROTOTYPE (branch intents-prototype): three intents to learn how App Intents
// from a package behave on macOS 26: whether they show up, how a cold launch
// for an intent goes, and what a background intent does to the app.
//
// The intents run in the app's process. The app sets `SafireIntents.host`
// at launch; an intent waits for it (and for the vault) before it acts.

public import AppIntents
import Darwin
import os

/// What the intents need from the app (SafireUI implements it on macOS).
@MainActor
public protocol SafireIntentHost: AnyObject {
    /// Wait (up to a few seconds) until a vault is open and, if given, the
    /// command is registered (plugin commands come a moment after launch).
    func waitUntilReady(command: String?) async -> Bool
    /// The commands the palette lists: id and "Category: Name".
    func commands() -> [(id: String, title: String)]
    /// Bring Safire to the front and run the command.
    func run(command id: String) -> Bool
    /// The open vault's folder.
    var vaultPath: String? { get }
}

public enum SafireIntents {
    @MainActor public static var host: (any SafireIntentHost)?

    static let log = Logger(subsystem: "app.safire.Safire", category: "intents")

    /// The host, once the app has set it and is ready.
    @MainActor
    static func readyHost(command: String? = nil, _ intent: String) async throws -> any SafireIntentHost {
        log.notice("\(intent, privacy: .public) perform: start at +\(processAge(), format: .fixed(precision: 3), privacy: .public)s")
        var waited = 0
        while host == nil && waited < 200 {
            try await Task.sleep(for: .milliseconds(25))
            waited += 1
        }
        guard let host else { throw SafireIntentError("Safire didn’t start.") }
        let ready = await host.waitUntilReady(command: command)
        log.notice("\(intent, privacy: .public) perform: ready=\(ready, privacy: .public) at +\(processAge(), format: .fixed(precision: 3), privacy: .public)s")
        guard ready else { throw SafireIntentError("Open a vault in Safire first.") }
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

/// Lets the app list this package's intents in its own `AppIntentsPackage`.
public struct SafireIntentsPackage: AppIntentsPackage {}

struct SafireIntentError: Error, CustomLocalizedStringResourceConvertible {
    let message: String
    init(_ message: String) { self.message = message }
    var localizedStringResource: LocalizedStringResource { "\(message)" }
}

// MARK: - Open Today’s Note

public struct OpenDailyNoteIntent: AppIntent {
    public static let title: LocalizedStringResource = "Open Today’s Note"
    public static let description = IntentDescription("Opens today’s daily note in Safire, made from the template if it doesn’t exist yet.")
    public static let supportedModes: IntentModes = .foreground(.immediate)

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        let id = "daily-notes.today"
        let host = try await SafireIntents.readyHost(command: id, "OpenDailyNote")
        guard host.run(command: id) else { throw SafireIntentError("Turn on the Daily Notes plugin in Safire.") }
        SafireIntents.note("OpenDailyNote perform: done")
        return .result()
    }
}

// MARK: - Run Command

/// A command from Safire's command palette (built-in, plugin or script).
public struct CommandEntity: AppEntity {
    public static var typeDisplayRepresentation: TypeDisplayRepresentation { "Safire Command" }
    public static let defaultQuery = CommandQuery()

    public let id: String
    public let title: String

    public init(id: String, title: String) {
        self.id = id
        self.title = title
    }

    public var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

public struct CommandQuery: EntityStringQuery {
    public init() {}

    @MainActor
    func all() async throws -> [CommandEntity] {
        let host = try await SafireIntents.readyHost("CommandQuery")
        return host.commands().map { CommandEntity(id: $0.id, title: $0.title) }
    }

    public func entities(for identifiers: [String]) async throws -> [CommandEntity] {
        let wanted = Set(identifiers)
        return try await all().filter { wanted.contains($0.id) }
    }

    public func entities(matching string: String) async throws -> [CommandEntity] {
        try await all().filter { $0.title.localizedStandardContains(string) || $0.id.localizedStandardContains(string) }
    }

    public func suggestedEntities() async throws -> [CommandEntity] {
        try await all()
    }
}

public struct RunCommandIntent: AppIntent {
    public static let title: LocalizedStringResource = "Run Command"
    public static let description = IntentDescription("Runs a command of Safire’s command palette, as if chosen there.")
    public static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Command")
    public var command: CommandEntity

    public static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$command)")
    }

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult {
        let host = try await SafireIntents.readyHost(command: command.id, "RunCommand")
        guard host.run(command: command.id) else { throw SafireIntentError("Safire can’t run “\(command.title)” now.") }
        SafireIntents.note("RunCommand perform: done")
        return .result()
    }
}

// MARK: - Get Current Vault (background)

public struct GetVaultIntent: AppIntent {
    public static let title: LocalizedStringResource = "Get Current Vault"
    public static let description = IntentDescription("The folder of the vault open in Safire.")
    public static let supportedModes: IntentModes = .background

    public init() {}

    @MainActor
    public func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let host = try await SafireIntents.readyHost("GetVault")
        guard let path = host.vaultPath else { throw SafireIntentError("Open a vault in Safire first.") }
        SafireIntents.note("GetVault perform: done")
        return .result(value: path)
    }
}
