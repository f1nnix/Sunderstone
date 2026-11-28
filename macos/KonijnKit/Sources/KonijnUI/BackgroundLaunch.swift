#if os(macOS)
// A Konijn launched by macOS only to run a Shortcuts action in the
// background (`launchIsDefault` false, no Apple event, no link, no
// arguments), or by the `konijn` command line that found it not running
// (`open -g -j Konijn.app --args --background-launch`, also what tests
// use), is headless: the core opens the vault and restores its tabs as
// always, but the windows stay hidden.
//
// It leaves headless mode, and shows the windows as a normal launch would
// (one tab group, the active tab key), when the user brings it forward
// (Dock, ⌘-Tab, a notification), an action that shows Konijn runs, or a
// `konijn://` link opens. A Konijn nobody saw quits by itself once nothing
// has happened for `idleQuit` seconds: no action under way, no agent run
// still running, no agent's question waiting, and no `konijn` command or
// MCP call: none connected to the bridge, none in that time
// (`Core.bridgeActivity`).

import AppKit
import KonijnIntents

extension AppStore {
    /// Seconds a headless Konijn waits after the last action before it quits.
    static let idleQuit: TimeInterval = 15

    /// Show the windows, as a normal launch does.
    func leaveHeadless() {
        guard headless else { return }
        headless = false
        idleTimer?.invalidate()
        idleTimer = nil
        KonijnIntents.note("launch: windows shown")
        if launch.script != nil { print("HEADLESS windows shown") }
        let list = snapshot.windows
        for (i, ws) in list.enumerated() where unplaced.contains(ws.id) {
            guard let w = windows[ws.id] else { continue }
            unplaced.remove(ws.id)
            place(w, at: i, in: list)
        }
        unplaced.removeAll()
        if let w = activeWindow, let window = w.window {
            window.makeKeyAndOrderFront(nil)
            w.focusEditorSoon()
        }
        scheduleArrangement()
        // An agent's question waiting: its sheet, now there is a window.
        approvals.update(snapshot.approval, count: snapshot.approvalCount)
    }

    /// An action began (AppIntentHost counts them).
    func intentBegan(foreground: Bool) {
        idleTimer?.invalidate()
        idleTimer = nil
        if foreground { leaveHeadless() }
    }

    func intentEnded() {
        scheduleIdleQuit()
    }

    /// Quit once idle, if still headless.
    func scheduleIdleQuit() {
        guard headless else { return }
        idleTimer?.invalidate()
        idleBridgeRequests = core.bridgeActivity().requests
        idleTimer = Timer.scheduledTimer(withTimeInterval: Self.idleQuit, repeats: false) { _ in
            MainActor.assumeIsolated { AppStore.shared?.quitIfIdle() }
        }
    }

    private func quitIfIdle() {
        idleTimer = nil
        guard headless else { return }
        // An action, an agent at work, an agent's question, or a `konijn`
        // command under way or since the timer started: later.
        let bridge = core.bridgeActivity()
        if AppIntentHost.running > 0 || snapshot.runningRuns > 0 || snapshot.approvalCount > 0
            || bridge.connections > 0 || bridge.requests != idleBridgeRequests {
            scheduleIdleQuit()
            return
        }
        KonijnIntents.note("launch: quitting, idle in the background")
        if launch.script != nil { print("HEADLESS quit: idle for \(Int(Self.idleQuit)) s, no window shown") }
        AppDelegate.terminateSoon()
    }
}
#endif
