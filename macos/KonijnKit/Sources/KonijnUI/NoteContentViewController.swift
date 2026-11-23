#if os(macOS)
// A window's note: the editor, the system's bar under the toolbar when the
// core has a banner for the note (a conflict, a deleted file, a failed
// save, a read-only file: the split view item's top accessory, which the
// window adds), and the system's empty state when there is no note.
//
// The editor protocol with the core (konijn-ffi `EditorInput`): when the
// window's note id is new, the editor loads `note_text`; when only the
// version grew, `Load` replaces the text and `Edit` applies `note_edits` if
// they apply to what the editor has (the version it last loaded, applied or
// handed over with is the edits' `edits_from`, and it hasn't changed since),
// else the editor hands its text over with the version it derives from and
// the core merges and answers with a new version. The text is handed over
// on autosave (600 ms), before anything that may show another note, and on
// quit. Pasted and dropped files go to the core (`Attach`), whose links
// come back on the note to be inserted where they were pasted.

public import AppKit
import KonijnRust
import KonijnCore
public import KonijnEditor
import SwiftUI

@MainActor
public final class NoteContentViewController: NSViewController, EditorControllerDelegate {
    unowned let store: AppStore
    let windowID: UInt64
    public let editor = EditorController()
    let banner = BannerAccessory()
    private var emptyState: NSView?

    /// The note the editor shows, the version its text derives from (the
    /// last loaded or applied) and the last version seen in a snapshot.
    private(set) var noteID: UInt64?
    private var seenVersion: UInt64 = 0
    private var observedVersion: UInt64 = 0
    private var shownBanner: Banner?
    /// The last `Attach` request's number (unique per note: per editor).
    private var attachRequests: UInt64 = 0
    /// The selection as last told to the core (`Select`, for agents'
    /// `ui_state`), and the debounce until it settles.
    private var sentSelection: (note: UInt64, anchor: UInt32, head: UInt32)?
    private var selectionTimer: Timer?
    static let selectionSettle: TimeInterval = 0.3

    init(store: AppStore, window: UInt64) {
        self.store = store
        windowID = window
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    var hasNote: Bool { noteID != nil }

    public override func loadView() {
        let root = NSView()
        addChild(editor)
        let ev = editor.view
        ev.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(ev)
        NSLayoutConstraint.activate([
            ev.topAnchor.constraint(equalTo: root.topAnchor),
            ev.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            ev.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ev.bottomAnchor.constraint(equalTo: root.bottomAnchor),
        ])
        banner.onAction = { [weak self] action in
            guard let self, let id = self.noteID else { return }
            self.flush()
            self.store.send(.editor(note: id, input: .banner(action: action)))
        }
        editor.delegate = self
        view = root
        showEmptyState(true)
    }

    // MARK: - The core's note

    func apply(_ ws: WindowSnapshot, old: WindowSnapshot) {
        _ = view
        guard let note = ws.note else {
            if noteID != nil {
                noteID = nil
                selectionTimer?.invalidate()
                sentSelection = nil
                editor.cancelAttachments()
                editor.load("", url: nil)
                editor.readOnly = false
            }
            showBanner(nil)
            showEmptyState(true)
            return
        }
        let url = URL(filePath: note.absPath)
        if note.id != noteID {
            noteID = note.id
            editor.cancelAttachments()
            seenVersion = note.version
            observedVersion = note.version
            editor.readOnly = note.readOnly
            editor.load(store.core.noteText(note: note.id) ?? "", url: url, caret: note.caret.map(Int.init))
            showEmptyState(false)
            sendSelection()
        } else {
            // Renamed or moved: attachments go next to it where it is now.
            if editor.url != url { editor.url = url }
            editor.readOnly = note.readOnly
            if note.version != observedVersion { versionMoved(note) }
        }
        let mode: EditorMode = ws.reading ? .reading : .editing
        if editor.mode != mode { editor.setMode(mode) }
        // Links for pastes and drops, once each, where they happened.
        for a in note.attached where editor.awaitsAttachment(a.request) {
            editor.attached(a.request, text: a.text)
        }
        showBanner(note.banner)
    }

    private func versionMoved(_ note: NoteSnapshot) {
        observedVersion = note.version
        switch note.kind {
        case .load:
            editor.load(store.core.noteText(note: note.id) ?? "", url: URL(filePath: note.absPath), caret: note.caret.map(Int.init))
            seenVersion = note.version
            sendSelection()
        case .edit:
            // The edits apply on top of `editsFrom`: when the editor has
            // that version, untouched (the core composes versions the editor
            // hasn't acknowledged, so some may go by unseen).
            if seenVersion == note.editsFrom, !editor.isDirty {
                let edits = store.core.noteEdits(note: note.id).map { TextEdit(Int($0.start)..<Int($0.end), $0.text) }
                editor.applyCoreEdits(edits, caret: note.caret.map(Int.init))
                seenVersion = note.version
                store.send(.editor(note: note.id, input: .applied(version: note.version)))
            } else {
                // The edits are for a text the editor no longer has: hand
                // ours over; the core merges and sends a new version.
                handOver(note.id)
            }
        }
    }

    /// Hand the editor's text over if it changed.
    func flush() {
        guard let id = noteID, editor.isDirty else { return }
        handOver(id)
    }

    private func handOver(_ id: UInt64) {
        store.send(.editor(note: id, input: .textChanged(text: editor.noteText, seen: seenVersion)))
        editor.markSynced()
    }

    /// A core command on the editor's text and selection (Extract to
    /// Block, Schedule Today…): the text goes with it.
    func runInEditor(_ command: String) -> Bool {
        guard let id = noteID, let tv = editor.textView else { return false }
        let r = tv.selectedRange()
        store.send(.editor(note: id, input: .run(command: command, text: editor.noteText, seen: seenVersion,
                                                 anchor: UInt32(r.location), head: UInt32(NSMaxRange(r)))))
        editor.markSynced()
        return true
    }

    // MARK: - Banner and empty state

    private func showBanner(_ b: Banner?) {
        guard b != shownBanner else { return }
        shownBanner = b
        if let b { banner.show(b) }
        let animate = view.window?.isVisible == true && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        if animate {
            banner.animator().isHidden = b == nil
        } else {
            banner.isHidden = b == nil
        }
    }

    private func showEmptyState(_ show: Bool) {
        editor.view.isHidden = show
        if !show {
            emptyState?.removeFromSuperview()
            emptyState = nil
            return
        }
        guard emptyState == nil else { return }
        let host = NSHostingView(rootView: EmptyStateView(hasVault: store.snapshot.vault != nil))
        host.sizingOptions = []
        host.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(host)
        NSLayoutConstraint.activate([
            host.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            host.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        emptyState = host
    }

    // MARK: - EditorControllerDelegate

    public func editor(_ editor: EditorController, open link: LinkTarget.Kind) {
        switch link {
        case let .note(target):
            store.flushEditors()
            let newWindow = NSApp.currentEvent?.modifierFlags.contains(.command) == true
            store.send(.window(window: windowID, input: .openLink(target: target, newWindow: newWindow)))
        case let .url(s):
            if let u = URL(string: s) { NSWorkspace.shared.open(u) }
        }
    }

    public func editorWantsSave(_ editor: EditorController) {
        flush()
    }

    public func editorDidEdit(_ editor: EditorController) {}

    public func editorSelectionChanged(_ editor: EditorController) {
        if view.window?.isKeyWindow == true { store.updateFocus() }
        selectionTimer?.invalidate()
        selectionTimer = Timer.scheduledTimer(withTimeInterval: Self.selectionSettle, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendSelection() }
        }
    }

    /// The selection settled (or a note was shown): the core keeps it for
    /// agents (`ui_state`). UTF-16 offsets of the editor's text; the text
    /// itself goes on autosave, after it.
    func sendSelection() {
        selectionTimer?.invalidate()
        selectionTimer = nil
        guard let id = noteID, let tv = editor.textView else { return }
        let r = tv.selectedRange()
        guard r.location != NSNotFound else { return }
        let anchor = UInt32(r.location), head = UInt32(NSMaxRange(r))
        if let s = sentSelection, s.note == id, s.anchor == anchor, s.head == head { return }
        sentSelection = (id, anchor, head)
        store.send(.editor(note: id, input: .select(anchor: anchor, head: head)))
    }

    /// A paste or drop of files or a picture: the core puts them in the
    /// vault and answers on the note (`NoteSnapshot.attached`).
    public func editor(_ editor: EditorController, attach items: [PastedItem]) -> UInt64? {
        guard let id = noteID else { return nil }
        attachRequests += 1
        let core: [AttachItem] = items.map {
            switch $0 {
            case let .file(url): .file(path: url.path(percentEncoded: false))
            case let .image(data, ext): .image(bytes: data, ext: ext)
            }
        }
        store.send(.editor(note: id, input: .attach(request: attachRequests, items: core)))
        return attachRequests
    }
}

/// A note's banner: the system's bar under the toolbar (the note item's top
/// accessory), with the banner's symbol, message and push buttons.
@MainActor
final class BannerAccessory: NSSplitViewItemAccessoryViewController {
    var onAction: ((BannerAction) -> Void)?
    private let stack = NSStackView()
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let buttons = NSStackView()
    /// What it shows (for scripts).
    private(set) var shown: Banner?

    init() {
        super.init(nibName: nil, bundle: nil)
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func loadView() {
        icon.symbolConfiguration = .init(textStyle: .body)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.font = .preferredFont(forTextStyle: .body)
        label.textColor = .labelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.setContentHuggingPriority(.defaultLow, for: .horizontal)
        buttons.orientation = .horizontal
        buttons.spacing = 8
        // As wide as its buttons (a stack view's own hugging, not its content's).
        buttons.setHuggingPriority(.required, for: .horizontal)
        buttons.setContentCompressionResistancePriority(.required, for: .horizontal)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 6, left: 12, bottom: 6, right: 12)
        // The message from the leading edge, the buttons at the trailing
        // one (as Safari's and Xcode's bars).
        stack.setViews([icon, label], in: .leading)
        stack.setViews([buttons], in: .trailing)
        stack.setHuggingPriority(.defaultLow, for: .horizontal)
        stack.setAccessibilityElement(true)
        stack.setAccessibilityRole(.group)
        stack.setAccessibilityLabel("Note banner")
        view = stack
    }

    func show(_ b: Banner) {
        _ = view
        shown = b
        label.stringValue = b.message
        let (symbol, tint, what): (String, NSColor, String) = switch b.symbol {
        case .warning: ("exclamationmark.triangle.fill", .systemYellow, "Warning")
        case .trash: ("trash.fill", .secondaryLabelColor, "Deleted")
        case .lock: ("lock.fill", .secondaryLabelColor, "Read-only")
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: what)
        icon.contentTintColor = tint
        for v in buttons.arrangedSubviews { v.removeFromSuperview() }
        for b in b.buttons {
            let button = BannerButtonView(title: b.label, action: b.action) { [weak self] a in self?.onAction?(a) }
            buttons.addArrangedSubview(button)
        }
        buttons.isHidden = b.buttons.isEmpty
        NSAccessibility.post(element: stack, notification: .announcementRequested,
                             userInfo: [.announcement: b.message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }

    /// The button titled `label`, for scripts.
    func button(_ label: String) -> NSButton? {
        buttons.arrangedSubviews.compactMap { $0 as? NSButton }.first { $0.title == label }
    }

    var buttonTitles: [String] { buttons.arrangedSubviews.compactMap { ($0 as? NSButton)?.title } }
}

/// A push button that reports its banner action.
@MainActor
final class BannerButtonView: NSButton {
    let bannerAction: BannerAction
    let handler: (BannerAction) -> Void

    init(title: String, action: BannerAction, handler: @escaping (BannerAction) -> Void) {
        bannerAction = action
        self.handler = handler
        super.init(frame: .zero)
        self.title = title
        bezelStyle = .push
        controlSize = .regular
        target = self
        self.action = #selector(clicked)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    @objc private func clicked() { handler(bannerAction) }
}

/// The system's empty state: no vault yet, or no note open.
struct EmptyStateView: View {
    var hasVault: Bool

    var body: some View {
        if hasVault {
            ContentUnavailableView {
                Label("No Note Selected", systemImage: "doc.text")
            } description: {
                Text("Choose a note in the sidebar, or press ⌘N to start a new one.")
            }
        } else {
            ContentUnavailableView {
                Label("No Vault", systemImage: "folder")
            } description: {
                Text("Open a folder of Markdown notes to use it as your vault.")
            } actions: {
                Button("Open Folder…") {
                    NSApp.sendAction(#selector((any AppActions).openFolder(_:)), to: nil, from: nil)
                }
            }
        }
    }
}

/// File ▸ Rename…: the note's name in a popover under the title, as
/// document windows rename. Return renames, Escape (or a click away) keeps
/// the name.
@MainActor
final class RenamePopover: NSObject, NSPopoverDelegate, NSTextFieldDelegate {
    let popover = NSPopover()
    let field = NSTextField()
    private var done: ((String?) -> Void)?
    private var committed = false

    init(name: String, done: @escaping (String?) -> Void) {
        self.done = done
        super.init()
        let label = NSTextField(labelWithString: "Name:")
        field.stringValue = name
        field.delegate = self
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.setAccessibilityLabel("Note name")
        let stack = NSStackView(views: [label, field])
        stack.orientation = .horizontal
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 14, left: 14, bottom: 14, right: 14)
        field.widthAnchor.constraint(equalToConstant: 260).isActive = true
        let vc = NSViewController()
        vc.view = stack
        popover.contentViewController = vc
        popover.behavior = .transient
        popover.animates = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        popover.delegate = self
    }

    /// Under the window's title, as a document window renames (else at
    /// the top of the note).
    func show(in content: NSViewController) {
        let v = content.view
        if let window = v.window, let title = Self.titleView(in: window) {
            // In the note's (unflipped) view, so the popover opens below.
            let r = title.convert(title.bounds, to: v)
            popover.show(relativeTo: r, of: v, preferredEdge: v.isFlipped ? .maxY : .minY)
        } else {
            let top = v.safeAreaRect.maxY
            let anchor = NSRect(x: v.bounds.midX, y: v.isFlipped ? v.bounds.maxY - top : top - 1, width: 1, height: 1)
            popover.show(relativeTo: anchor, of: v, preferredEdge: .minY)
        }
        field.window?.makeFirstResponder(field)
        field.currentEditor()?.selectAll(nil)
    }

    /// The title's text in the toolbar (AppKit's own view, found by its text).
    static func titleView(in window: NSWindow) -> NSView? {
        guard let frame = window.contentView?.superview else { return nil }
        func find(_ v: NSView) -> NSView? {
            if let f = v as? NSTextField, f.stringValue == window.title, !f.isHidden, f.window != nil,
               !v.isDescendant(of: window.contentView!) {
                return f
            }
            for s in v.subviews { if let found = find(s) { return found } }
            return nil
        }
        return find(frame)
    }

    /// Whether `window` is the popover's.
    func owns(_ window: NSWindow) -> Bool { field.window === window }

    var isEditing: Bool { field.currentEditor() != nil && field.window?.firstResponder === field.currentEditor() }

    func close() {
        popover.close()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            let name = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            finish(name.isEmpty ? nil : name)
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            finish(nil)
            return true
        default:
            return false
        }
    }

    func popoverDidClose(_ notification: Notification) {
        finish(nil)
    }

    private func finish(_ name: String?) {
        guard let done else { return }
        self.done = nil
        popover.close()
        done(name)
    }
}
#endif
