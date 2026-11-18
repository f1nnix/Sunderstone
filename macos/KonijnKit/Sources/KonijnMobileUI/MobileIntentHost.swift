#if os(iOS)
// The iOS app's side of the App Intents (KonijnIntents): Shortcuts, Siri and
// Spotlight run Konijn's commands through it. An intent that needs the app
// opens it (the system brings it forward), waits for the vault and for the
// command (plugin commands come a moment after the vault), then runs it as
// the palette would.

import Foundation
import KonijnIntents

@MainActor
final class MobileIntentHost: KonijnIntentHost {
    weak var workspace: MobileWorkspace?

    init(workspace: MobileWorkspace) {
        self.workspace = workspace
    }

    func waitUntilReady(command: String?) async -> Bool {
        // Up to 5 s: the vault opens at launch, plugin commands a moment later.
        for _ in 0..<200 {
            if let w = workspace, w.vault.vault != nil,
               command.map({ id in w.intentCommands().contains { $0.id == id } }) ?? true {
                return true
            }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return false
    }

    func commands() -> [(id: String, title: String)] {
        (workspace?.intentCommands() ?? [])
            .map { ($0.id, $0.title) }
            .sorted { $0.1.localizedStandardCompare($1.1) == .orderedAscending }
    }

    func run(command id: String) -> Bool {
        guard let c = workspace?.intentCommands().first(where: { $0.id == id }), c.enabled else { return false }
        c.run()
        return true
    }

    var vaultPath: String? {
        workspace?.vault.vault?.root.path(percentEncoded: false)
    }
}

extension MobileWorkspace {
    /// Let Shortcuts run this workspace's commands (the app calls it once,
    /// at launch, before an intent can arrive).
    public func installIntentHost() {
        KonijnIntents.host = MobileIntentHost(workspace: self)
    }
}
#endif
