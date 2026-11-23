#if os(macOS)
// The core's `Host`: what the Rust runtime asks of the app. Every call comes
// on the runtime's thread; each hops to the main actor and returns at once.
// Bursts of `changed()` collapse into one snapshot per run-loop turn (the
// core itself sends the next `changed()` only after a snapshot).

import AppKit
import KonijnRust
import Synchronization

final class HostBridge: KonijnRust.Host, Sendable {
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
                AppStore.shared?.refresh()
            }
        }
    }

    private func deliver(_ work: @escaping @MainActor @Sendable () -> Void) {
        DispatchQueue.main.async { MainActor.assumeIsolated { work() } }
    }

    func openUrl(url: String) {
        deliver {
            if let u = URL(string: url) { NSWorkspace.shared.open(u) }
        }
    }

    func reveal(path: String) {
        deliver { NSWorkspace.shared.activateFileViewerSelecting([URL(filePath: path)]) }
    }

    func writeClipboard(text: String) {
        deliver {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }

    func beep() {
        deliver { NSSound.beep() }
    }

    func quit() {
        deliver { AppStore.shared?.coreQuit() }
    }
}
#endif
