// The iOS app bundle's entry point; everything else is in KonijnKit
// (KonijnMobileUI). The actions for Shortcuts are in ../Intents (compiled
// into this target).
import SwiftUI
import KonijnMobileUI

@main
struct KonijnMobileApp: App {
    @State private var store: MobileStore

    init() {
        let store = MobileStore()
        // Before any intent arrives: Shortcuts may launch the app for one.
        store.installIntentHost()
        _store = State(initialValue: store)
    }

    var body: some Scene {
        WindowGroup {
            RootView(store: store)
                // konijn:// links (Config/KonijnMobile-Info.plist).
                .onOpenURL { store.openURL($0) }
        }
        .commands { KonijnCommands(store: store) }
    }
}
