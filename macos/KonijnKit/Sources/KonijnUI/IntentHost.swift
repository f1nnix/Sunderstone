#if os(macOS)
// The app's side of the App Intents (KonijnIntents): readiness, the command
// list, running a command. PROTOTYPE (branch intents-prototype).

import AppKit
import KonijnIntents

@MainActor
final class AppIntentHost: KonijnIntentHost {
    func waitUntilReady(command: String?) async -> Bool {
        // Up to 5 s: the vault opens at launch, plugin commands a moment later.
        for _ in 0..<200 {
            let vault = AppServices.shared.main?.vault != nil
            let registered = command.map { CommandRegistry.shared.command($0) != nil } ?? true
            if vault && registered { return true }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    func commands() -> [(id: String, title: String)] {
        CommandRegistry.shared.commands
            .filter { $0.palette && !$0.hidden }
            .map { ($0.id, $0.title) }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    func run(command id: String) -> Bool {
        NSApp.activate()
        AppServices.shared.main?.window?.makeKeyAndOrderFront(nil)
        return CommandRegistry.shared.run(id, source: .api)
    }

    var vaultPath: String? {
        AppServices.shared.main?.vault?.root.path(percentEncoded: false) ?? AppServices.shared.settings.vault
    }
}
#endif
