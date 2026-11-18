// The iOS app bundle's entry point; everything else is in KonijnKit
// (KonijnMobileUI).
import SwiftUI
import KonijnMobileUI

@main
struct KonijnMobileApp: App {
    @State private var workspace = MobileWorkspace()

    var body: some Scene {
        WindowGroup {
            RootView(workspace: workspace)
        }
        .commands { KonijnCommands(workspace: workspace) }
    }
}
