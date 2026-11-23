// Konijn's actions for Shortcuts, Spotlight and Siri (docs/intents-plan.md).
// Both app targets compile this folder, so the actions belong to the app
// itself: the system reads them from the app's metadata alone. (Kept in a
// package, the system had to find the package's symbols in the app's
// binary, and the release build strips them: Shortcuts didn't list Konijn.)
//
// Here: Open Daily Note, Run Command (any command the palette has), Get
// Current Vault, and the App Shortcuts. On the Mac also (the core does
// them): CaptureIntents.swift (New Block, Add to Today, Save to Day Folder,
// Add Voice Note, Resume Last Block) and AgentIntents.swift (Ask Agent).
//
// The intents run in the app's process and act through `KonijnIntents.host`
// (KonijnKit), which the app sets at launch.

import AppIntents
import Foundation
import KonijnIntents

// MARK: - Open Daily Note

#if os(macOS)
// Daily notes are built into the Mac app's core: any day's note.
struct OpenDailyNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Daily Note"
    static let description = IntentDescription("Opens a day’s note in Konijn, today’s unless you pick a day, made from the template if it doesn’t exist yet.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @Parameter(title: "Day", description: "The day whose note opens; today when empty.", kind: .date)
    var day: Date?

    static var parameterSummary: some ParameterSummary {
        Summary("Open the daily note of \(\.$day)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        let day = day.map(dayString)
        try await KonijnIntents.performing("OpenDailyNote", foreground: true) { host in
            let answer = await host.capture(.openDailyNote(day: day))
            guard answer.ok else { throw KonijnIntentError(answer.message ?? "Konijn can’t open the daily note now.") }
        }
        return .result()
    }
}
#else
struct OpenDailyNoteIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Today’s Note"
    static let description = IntentDescription("Opens today’s daily note in Konijn, made from the template if it doesn’t exist yet.")
    static let supportedModes: IntentModes = .foreground(.immediate)

    @MainActor
    func perform() async throws -> some IntentResult {
        let id = "daily-notes.today"
        let host = try await KonijnIntents.readyHost(command: id, "OpenDailyNote")
        guard host.run(command: id) else { throw KonijnIntentError("Turn on the Daily Notes plugin in Konijn.") }
        KonijnIntents.note("OpenDailyNote perform: done")
        return .result()
    }
}
#endif

/// `YYYY-MM-DD` of `date` in the user's time zone.
func dayString(_ date: Date) -> String {
    let c = Calendar.current.dateComponents([.year, .month, .day], from: date)
    return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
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
        try await KonijnIntents.performing("CommandQuery", foreground: false) { host in
            try await KonijnIntents.ready(host, "CommandQuery")
            return host.commands().map { CommandEntity(id: $0.id, title: $0.title) }
        }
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
        let command = command
        try await KonijnIntents.performing("RunCommand", foreground: true) { host in
            try await KonijnIntents.ready(host, command: command.id, "RunCommand")
            guard host.run(command: command.id) else { throw KonijnIntentError("Konijn can’t run “\(command.title)” now.") }
        }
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
        let path = try await KonijnIntents.performing("GetVault", foreground: false) { host in
            try await KonijnIntents.ready(host, "GetVault")
            guard let path = host.vaultPath else { throw KonijnIntentError("Open a vault in Konijn first.") }
            return path
        }
        return .result(value: path)
    }
}

// MARK: - App Shortcuts

/// Actions in Spotlight, Shortcuts and Siri without setting anything up.
struct KonijnAppShortcuts: AppShortcutsProvider {
    #if os(macOS)
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: OpenDailyNoteIntent(),
            phrases: ["Open today’s note in \(.applicationName)", "Today in \(.applicationName)"],
            shortTitle: "Today’s Note",
            systemImageName: "calendar")
        AppShortcut(
            intent: NewBlockIntent(),
            phrases: ["New block in \(.applicationName)", "Start a \(.applicationName) block"],
            shortTitle: "New Block",
            systemImageName: "square.and.pencil")
        AppShortcut(
            intent: ResumeLastBlockIntent(),
            phrases: ["Resume the last block in \(.applicationName)", "Continue my \(.applicationName) block"],
            shortTitle: "Resume Last Block",
            systemImageName: "arrow.uturn.forward")
        AppShortcut(
            intent: AddToTodayIntent(),
            phrases: ["Add to today in \(.applicationName)", "Note something in \(.applicationName)"],
            shortTitle: "Add to Today",
            systemImageName: "text.badge.plus")
        AppShortcut(
            intent: AddVoiceNoteIntent(),
            phrases: ["Add a voice note to \(.applicationName)"],
            shortTitle: "Add Voice Note",
            systemImageName: "waveform")
        AppShortcut(
            intent: AskAgentIntent(),
            phrases: ["Ask the \(.applicationName) agent", "Ask an agent in \(.applicationName)"],
            shortTitle: "Ask Agent",
            systemImageName: "sparkles")
        AppShortcut(
            intent: RunCommandIntent(),
            phrases: ["Run a \(.applicationName) command"],
            shortTitle: "Run Command",
            systemImageName: "command")
    }
    #else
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
    #endif
}
