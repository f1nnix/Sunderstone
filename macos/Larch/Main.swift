// The app bundle's entry point; everything else is in LarchKit.
import AppIntents
import LarchIntents
import LarchUI

@main
enum Main {
    @MainActor static func main() {
        LarchApp.run()
    }
}

/// The App Intents defined in LarchKit (LarchIntents), so the build puts
/// their metadata into the app and the system finds them.
struct LarchAppIntents: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] { [LarchIntentsPackage.self] }
}

/// Actions that show up in Spotlight, Shortcuts and Siri without setting
/// anything up.
struct LarchAppShortcuts: AppShortcutsProvider {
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
