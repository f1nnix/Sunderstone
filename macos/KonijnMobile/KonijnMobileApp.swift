// The iOS app bundle's entry point; everything else is in KonijnKit
// (KonijnMobileUI). The actions for Shortcuts are in ../Intents (compiled
// into this target).
import SwiftUI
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
