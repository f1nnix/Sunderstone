// The iOS app bundle's entry point; everything else is in KonijnKit
// (KonijnMobileUI, and KonijnIntents for Shortcuts).
import AppIntents
import SwiftUI
import KonijnIntents
import KonijnMobileUI

@main
struct KonijnMobileApp: App {
    @State private var workspace: MobileWorkspace

    init() {
        let workspace = MobileWorkspace()
        // Before any intent arrives: Shortcuts may launch the app for one.
        workspace.installIntentHost()
        _workspace = State(initialValue: workspace)
    }

    var body: some Scene {
        WindowGroup {
            RootView(workspace: workspace)
                // konijn://plugin/… links (Config/KonijnMobile-Info.plist).
                .onOpenURL { workspace.openURL($0) }
        }
        .commands { KonijnCommands(workspace: workspace) }
    }
}

/// The App Intents defined in KonijnKit (KonijnIntents), so the build puts
/// their metadata into the app and Shortcuts finds them.
struct KonijnAppIntents: AppIntentsPackage {
    static var includedPackages: [any AppIntentsPackage.Type] { [KonijnIntentsPackage.self] }
}

/// Actions in Shortcuts, Spotlight and Siri without setting anything up.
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
