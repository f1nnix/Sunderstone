// The app bundle's entry point; everything else is in KonijnKit.
import AppIntents
import KonijnIntents
import KonijnUI

@main
enum Main {
    @MainActor static func main() {
        KonijnApp.run()
    }
}

/// The App Intents defined in KonijnKit (KonijnIntents), so the build puts
/// their metadata into the app and the system finds them.
struct KonijnAppIntents: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] { [KonijnIntentsPackage.self] }
}

/// Actions that show up in Spotlight, Shortcuts and Siri without setting
/// anything up.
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
