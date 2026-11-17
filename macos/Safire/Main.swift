// The app bundle's entry point; everything else is in SafireKit.
import AppIntents
import SafireIntents
import SafireUI

@main
enum Main {
    @MainActor static func main() {
        SafireApp.run()
    }
}

/// The App Intents defined in SafireKit (SafireIntents), so the build puts
/// their metadata into the app and the system finds them.
struct SafireAppIntents: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] { [SafireIntentsPackage.self] }
}

/// Actions that show up in Spotlight, Shortcuts and Siri without setting
/// anything up.
struct SafireAppShortcuts: AppShortcutsProvider {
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
