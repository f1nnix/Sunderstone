#if os(macOS)
// An agent asks to run a tool (`Snapshot.approval`: the oldest question
// waiting): the system's alert as a sheet on the active window (app-modal
// when there is no window), with what the call would do, Allow (Return)
// and Deny (Escape), answered with `Input.approve`. One at a time: the next
// question (`approvalCount`) comes once the core has the answer. A question
// that goes away unanswered (answered elsewhere, timed out, its run ended)
// takes its sheet with it; one whose window is no longer the active one
// moves to the window that is.
//
// In the background Konijn also posts a notification and bounces its Dock
// icon, both withdrawn when the question goes away.

import AppKit
import KonijnRust

@MainActor
final class ApprovalPresenter {
    unowned let store: AppStore

    /// The question on screen.
    private(set) var shown: Shown?
    /// Answered here, until a snapshot no longer has them (one may come
    /// before the core read the answer).
    private var answered: Set<UInt64> = []
    /// The background's notification and Dock bounce, for question `id`.
    private var background: (id: UInt64, notification: String, attention: Int?)?
    /// Scripts: act as if Konijn were in the background.
    var pretendBackground = false
    /// Quitting: nothing more shows.
    private var closed = false

    struct Shown {
        let item: ApprovalItem
        let alert: NSAlert
        /// The window it is a sheet on (nil: app-modal).
        let parent: NSWindow?
        /// What the text says waits after it.
        var waiting: UInt32
    }

    init(store: AppStore) {
        self.store = store
    }

    /// The window the sheet is on.
    var sheetParent: NSWindow? { shown?.parent }

    // MARK: - Following the snapshot

    func update(_ approval: ApprovalItem?, count: UInt32) {
        // The core keeps questions oldest first, by growing ids: older
        // answered ones are gone.
        if let a = approval { answered = answered.filter { $0 >= a.id } } else { answered.removeAll() }
        let wanted = approval.flatMap { answered.contains($0.id) ? nil : $0 }
        let waiting = count > 0 ? count - 1 : 0
        if var s = shown {
            if s.item.id == wanted?.id, parentStillFits(s) {
                if s.waiting != waiting {
                    s.waiting = waiting
                    shown = s
                    s.alert.informativeText = Self.text(s.item, waiting: waiting)
                    s.alert.layout()
                }
                return
            }
            dismiss()
        }
        if let b = background, b.id != wanted?.id { endBackground() }
        guard let wanted, !closed else { return }
        // Launched for a Shortcuts action, no window shown yet: only the
        // notification and the Dock; the sheet comes with the windows.
        if store.headless {
            if background?.id != wanted.id { inBackground(wanted) }
            return
        }
        present(wanted, waiting: waiting)
    }

    /// A sheet stays on its window while that window is the active one.
    private func parentStillFits(_ s: Shown) -> Bool {
        guard let parent = s.parent else { return targetWindow() == nil }
        return parent === targetWindow() && (parent.isVisible || parent.isMiniaturized)
    }

    /// The active note window, else the first one; nil: none to put a sheet on.
    private func targetWindow() -> NSWindow? {
        let w = store.activeWindow?.window ?? store.orderedWindows.first?.window
        guard let w, w.isVisible || w.isMiniaturized else { return nil }
        return w
    }

    // MARK: - Showing and answering

    private func present(_ item: ApprovalItem, waiting: UInt32) {
        let alert = NSAlert()
        alert.messageText = Self.title(item)
        alert.informativeText = Self.text(item, waiting: waiting)
        alert.addButton(withTitle: "Allow")
        let deny = alert.addButton(withTitle: "Deny")
        deny.keyEquivalent = "\u{1b}"
        alert.accessoryView = Self.detailsView(item)
        let parent = targetWindow()
        shown = Shown(item: item, alert: alert, parent: parent, waiting: waiting)
        if let parent {
            alert.beginSheetModal(for: parent) { [weak self] response in
                MainActor.assumeIsolated { self?.ended(alert, item.id, response) }
            }
        } else {
            // From the run loop, not inside the snapshot's apply: the modal
            // loop runs (and snapshots keep coming) until it is answered.
            RunLoop.main.perform(inModes: [.default]) { [weak self] in
                MainActor.assumeIsolated {
                    guard let self, self.shown?.alert === alert else { return }
                    let response = alert.runModal()
                    self.ended(alert, item.id, response)
                }
            }
        }
        // Once per question (a sheet that moves to another window is the same one).
        if background?.id != item.id, pretendBackground || !NSApp.isActive { inBackground(item) }
    }

    /// The alert ended: a button (an answer), or taken away (none).
    private func ended(_ alert: NSAlert, _ id: UInt64, _ response: NSApplication.ModalResponse) {
        guard shown?.alert === alert else { return }
        shown = nil
        switch response {
        case .alertFirstButtonReturn: answer(id, allow: true)
        case .alertSecondButtonReturn: answer(id, allow: false)
        default: break
        }
    }

    private func answer(_ id: UInt64, allow: Bool) {
        answered.insert(id)
        if background?.id == id { endBackground() }
        store.send(.approve(id: id, allow: allow))
    }

    /// Take the alert away unanswered.
    private func dismiss() {
        guard let s = shown else { return }
        shown = nil
        if let parent = s.parent {
            parent.endSheet(s.alert.window, returnCode: .abort)
        } else if NSApp.modalWindow === s.alert.window {
            NSApp.abortModal()
        }
    }

    // MARK: - In the background

    private func inBackground(_ item: ApprovalItem) {
        let notification = SystemNotifications.shared.post(title: Self.title(item), subtitle: item.runTitle,
                                                           body: item.summary, id: "approval-\(item.id)")
        background = (item.id, notification, SystemNotifications.shared.requestAttention())
    }

    private func endBackground() {
        guard let b = background else { return }
        background = nil
        SystemNotifications.shared.withdraw(b.notification)
        if let a = b.attention { SystemNotifications.shared.cancelAttention(a) }
    }

    // MARK: - What it says

    /// "Allow the agent to run a command?"
    static func title(_ item: ApprovalItem) -> String {
        let action: String
        switch item.tool {
        case "Bash": action = "run a command"
        case "WebFetch": action = "fetch a web page"
        case "WebSearch": action = "search the web"
        case "Read", "Glob", "Grep", "LS", "NotebookRead": action = "read files"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": action = "change a file"
        case "Task", "Agent": action = "start another agent"
        case "Skill": action = "use a skill"
        default:
            let parts = item.tool.hasPrefix("mcp__") ? item.tool.dropFirst(5).split(separator: "__", maxSplits: 1).map(String.init) : []
            action = parts.count == 2 ? "use \(parts[0])’s “\(parts[1])”" : "use \(item.tool)"
        }
        return "Allow the agent to \(action)?"
    }

    /// The call in a line, then the run that asks and how many wait after it.
    static func text(_ item: ApprovalItem, waiting: UInt32) -> String {
        var source: [String] = []
        if let run = item.runTitle, !run.isEmpty { source.append(run) }
        if waiting > 0 { source.append("\(waiting) more waiting") }
        return source.isEmpty ? item.summary : item.summary + "\n" + source.joined(separator: " · ")
    }

    /// What the call would do in full, when it says more than the summary:
    /// monospaced, selectable, scrolling past a few lines.
    static func detailsView(_ item: ApprovalItem) -> NSView? {
        let details = item.details.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !details.isEmpty, details.contains("\n") || !item.summary.hasSuffix(details) else { return nil }
        let width: CGFloat = 300, maxHeight: CGFloat = 150, inset = NSSize(width: 6, height: 6)
        let text = DetailsTextView(frame: NSRect(x: 0, y: 0, width: width, height: 40))
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.font = .monospacedSystemFont(ofSize: NSFont.smallSystemFontSize, weight: .regular)
        text.textColor = .labelColor
        text.drawsBackground = false
        text.textContainerInset = inset
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = false
        text.autoresizingMask = [.width]
        text.textContainer?.widthTracksTextView = true
        text.string = details
        text.setAccessibilityLabel("Details")
        var height: CGFloat = 40
        if let lm = text.layoutManager, let tc = text.textContainer {
            lm.ensureLayout(for: tc)
            height = lm.usedRect(for: tc).height + inset.height * 2 + 4
        }
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: min(max(height, 28), maxHeight)))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        // A code block: a rounded fill, no frame.
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = .quaternarySystemFill
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 8
        scroll.layer?.masksToBounds = true
        scroll.documentView = text
        text.frame.size.width = scroll.contentSize.width
        return scroll
    }

    // MARK: - Scripts

    /// TITLE|TEXT|DETAILS|BUTTONS|WHERE of the alert on screen, or ["-"];
    /// WHERE: `sheet` (on the active window), `elsewhere` (a sheet on
    /// another), `modal`.
    var state: [String] {
        guard let s = shown, s.alert.window.isVisible else { return ["-"] }
        let place = s.parent == nil ? "modal" : s.parent === store.activeWindow?.window ? "sheet" : "elsewhere"
        let details = ((s.alert.accessoryView as? NSScrollView)?.documentView as? NSTextView)?.string ?? "-"
        return [s.alert.messageText, s.alert.informativeText.replacingOccurrences(of: "\n", with: "\\n"),
                details.replacingOccurrences(of: "\n", with: "\\n"),
                s.alert.buttons.map(\.title).joined(separator: ","), place]
    }

    /// The alert's button titled `title`.
    func button(_ title: String) -> NSButton? {
        shown?.alert.buttons.first { $0.title == title }
    }

    var window: NSWindow? { shown?.alert.window }

    /// Konijn quits: the question goes (the core answers it), and no other
    /// shows.
    func quitting() {
        closed = true
        dismiss()
        endBackground()
    }
}

/// The details: selectable, so the alert's first responder; Return and
/// Enter still choose the default button (Allow), as Escape chooses Deny.
@MainActor
private final class DetailsTextView: NSTextView {
    override func keyDown(with event: NSEvent) {
        let plain = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function]).isEmpty
        if plain, event.keyCode == 36 || event.keyCode == 76, window?.performKeyEquivalent(with: event) == true { return }
        super.keyDown(with: event)
    }
}
#endif
