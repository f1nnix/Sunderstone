// The iOS app bundle's entry point; everything else is in LarchKit
// (LarchMobileUI).
import SwiftUI
import LarchMobileUI

@main
struct LarchMobileApp: App {
    var body: some Scene {
        WindowGroup {
            RootView()
        }
    }
}
