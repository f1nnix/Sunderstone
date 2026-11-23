// Konijn's actions for Shortcuts, Spotlight and Siri (docs/intents-plan.md):
// Run Command (any command the palette has), Open Today's Note, Get Current
// Vault. Both app targets compile this folder, so the actions belong to the
// app itself: the system reads them from the app's metadata alone. (Kept in
// a package, the system had to find the package's symbols in the app's
// binary, and the release build strips them: Shortcuts didn't list Konijn.)
//
// The intents run in the app's process and act through `KonijnIntents.host`
// (KonijnKit), which the app sets at launch.

import AppIntents
import KonijnIntents

// MARK: - Open Today’s Note

struct OpenDailyNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Today’s Note"
    static let description = IntentDescription("Opens today’s daily note in Konijn, made from the template if it doesn’t exist yet.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor
    func perform() async throws -> some IntentResult {
        #if os(macOS)
        // Daily notes are built into the Mac app's core.
        let id = "daily.today"
        let failure = "Konijn can’t open today’s note now."
        #else
        let id = "daily-notes.today"
        let failure = "Turn on the Daily Notes plugin in Konijn."
        #endif
        let host = try await KonijnIntents.readyHost(command: id, "OpenDailyNote")
        guard host.run(command: id) else { throw KonijnIntentError(failure) }
        KonijnIntents.note("OpenDailyNote perform: done")
        return .result()
    }
}

// MARK: - Run Command

/// A command from Konijn's command palette.
struct CommandEntity: AppEntity {
    static var typeDisplayRepresentation: TypeDisplayRepresentation { "Konijn Command" }
    static let defaultQuery = CommandQuery()

    let id: String
    let title: String

    var displayRepresentation: DisplayRepresentation { DisplayRepresentation(title: "\(title)") }
}

struct CommandQuery: EntityStringQuery {
    @MainActor
    func all() async throws -> [CommandEntity] {
        let host = try await KonijnIntents.readyHost("CommandQuery")
        return host.commands().map { CommandEntity(id: $0.id, title: $0.title) }
    }

    func entities(for identifiers: [String]) async throws -> [CommandEntity] {
        let wanted = Set(identifiers)
        return try await all().filter { wanted.contains($0.id) }
    }

    func entities(matching string: String) async throws -> [CommandEntity] {
        try await all().filter { $0.title.localizedStandardContains(string) || $0.id.localizedStandardContains(string) }
    }

    func suggestedEntities() async throws -> [CommandEntity] {
        try await all()
    }
}

struct RunCommandIntent: AppIntent {
    static let title: LocalizedStringResource = "Run Command"
    static let description = IntentDescription("Runs a command of Konijn’s command palette, as if chosen there.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Command")
    var command: CommandEntity

    static var parameterSummary: some ParameterSummary {
        Summary("Run \(\.$command)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let host = try await KonijnIntents.readyHost(command: command.id, "RunCommand")
        guard host.run(command: command.id) else { throw KonijnIntentError("Konijn can’t run “\(command.title)” now.") }
        KonijnIntents.note("RunCommand perform: done")
        return .result()
    }
}

// MARK: - Get Current Vault (background)

struct GetVaultIntent: AppIntent {
    static let title: LocalizedStringResource = "Get Current Vault"
    static let description = IntentDescription("The folder of the vault open in Konijn.")
    static let supportedModes: IntentModes = .background

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        let host = try await KonijnIntents.readyHost("GetVault")
        guard let path = host.vaultPath else { throw KonijnIntentError("Open a vault in Konijn first.") }
        KonijnIntents.note("GetVault perform: done")
        return .result(value: path)
    }
}

// MARK: - App Shortcuts

/// Actions in Spotlight, Shortcuts and Siri without setting anything up.
struct KonijnAppShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenDailyNoteIntent(),
            phrases: ["Open today’s note in \(.applicationName)", "Today in \(.applicationName)"],
            shortTitle: "Today’s Note",
            systemImageName: "calendar")
        AppShortcut(
            intent: RunCommandIntent(),
            phrases: ["Run a \(.applicationName) command"],
            shortTitle: "Run Command",
            systemImageName: "command")
    }
}
