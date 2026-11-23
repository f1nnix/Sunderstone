#if os(iOS)
// The core's `Host` on iOS: what the Rust runtime asks of the app. Every
// call comes on the runtime's thread; each hops to the main actor and
// returns at once. Bursts of `changed()` collapse into one snapshot per
// run-loop turn (the core itself sends the next `changed()` only after a
// snapshot). The Mac's counterpart is KonijnUI's HostBridge.

import UIKit
import KonijnRust
import Synchronization

final class MobileHost: KonijnRust.Host, Sendable {
    private let pending = Mutex(false)

    func changed() {
        let first = pending.withLock { pending in
            defer { pending = true }
            return !pending
        }
        guard first else { return }
        DispatchQueue.main.async {
            MainActor.assumeIsolated {
                self.pending.withLock { $0 = false }
                MobileStore.shared?.refresh()
            }
        }
    }

    private func deliver(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    func openUrl(url: String) {
        deliver {
            if let u = URL(string: url) { UIApplication.shared.open(u) }
        }
    }

    /// Reveal in Files: the Files app at the item's folder.
    func reveal(path: String) {
        deliver { MobileStore.showInFiles(URL(filePath: path).deletingLastPathComponent()) }
    }

    func writeClipboard(text: String) {
        deliver { UIPasteboard.general.string = text }
    }

    /// iOS has no beep: a light tap of the haptics.
    func beep() {
        deliver { UINotificationFeedbackGenerator().notificationOccurred(.warning) }
    }

    /// iOS apps don't quit: the core has saved what it had.
    func quit() {}
}
#endif
