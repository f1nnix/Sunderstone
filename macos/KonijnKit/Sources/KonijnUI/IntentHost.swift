#if os(macOS)
// The app's side of the App Intents (KonijnIntents): readiness, the
// palette's commands and running one, the vault — all the core's.

import AppKit
import KonijnIntents

@MainActor
final class AppIntentHost: KonijnIntentHost {
    func waitUntilReady(command: String?) async -> Bool {
        // Up to 5 s: the core reads its settings and opens the vault at launch.
        for _ in 0..<200 {
            if let store = AppStore.shared, store.snapshot.ready, store.snapshot.vault != nil,
               command.map({ store.commandsByID[$0] != nil }) ?? true {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    func commands() -> [(id: String, title: String)] {
        (AppStore.shared?.commands ?? [])
            .filter(\.palette)
            .map { ($0.id, "\($0.category): \($0.name)") }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    func run(command id: String) -> Bool {
        guard let store = AppStore.shared, let c = store.commandsByID[id], c.enabled || c.owner == .shell else { return false }
        NSApp.activate()
        store.activeWindow?.window?.makeKeyAndOrderFront(nil)
        return store.run(id)
    }

    var vaultPath: String? {
        AppStore.shared?.snapshot.vault?.root ?? AppStore.shared?.settings.vault
    }
}
#endif
