// The iOS app bundle's entry point; everything else is in LarchKit
// (LarchMobileUI).
import SwiftUI
import LarchMobileUI

@main
struct LarchMobileApp: App {
    @State private var workspace = MobileWorkspace()

    var body: some Scene {
        WindowGroup {
            RootView(workspace: workspace)
        }
        .commands { LarchCommands(workspace: workspace) }
    }
}
