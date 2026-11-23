#if os(macOS)
// A window's note: the editor, a plain bar above it when the core has a
// banner for the note (a conflict, a deleted file, a failed save, a
// read-only file), and the system's empty state when there is no note.
//
// The editor protocol with the core (konijn-ffi `EditorInput`): when the
// window's note id is new, the editor loads `note_text`; when only the
// version grew, `Load` replaces the text and `Edit` applies `note_edits` if
// they apply to what the editor has (it hasn't changed since it last
// loaded, applied or handed over, and no version went by unseen), else the
// editor hands its text over with the version it derives from and the core
// merges and answers with a new version. The text is handed over on
// autosave (600 ms), before anything that may show another note, and on
// quit.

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
    let banner = BannerBar()
    private var emptyState: NSView?
    private var editorTop: NSLayoutConstraint!
    private var editorUnderBanner: NSLayoutConstraint!

    /// The note the editor shows, the version its text derives from (the
    /// last loaded or applied) and the last version seen in a snapshot.
    private(set) var noteID: UInt64?
    private var seenVersion: UInt64 = 0
    private var observedVersion: UInt64 = 0
    private var shownBanner: Banner?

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
        banner.translatesAutoresizingMaskIntoConstraints = false
        banner.isHidden = true
        root.addSubview(banner)
        editorTop = ev.topAnchor.constraint(equalTo: root.topAnchor)
        editorUnderBanner = ev.topAnchor.constraint(equalTo: banner.bottomAnchor)
        NSLayoutConstraint.activate([
            banner.topAnchor.constraint(equalTo: root.safeAreaLayoutGuide.topAnchor),
            banner.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            banner.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ev.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            ev.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            ev.bottomAnchor.constraint(equalTo: root.bottomAnchor),
            editorTop,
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
            seenVersion = note.version
            observedVersion = note.version
            editor.readOnly = note.readOnly
            editor.load(store.core.noteText(note: note.id) ?? "", url: url, caret: note.caret.map(Int.init))
            showEmptyState(false)
        } else {
            // Renamed or moved: attachments go next to it where it is now.
            if editor.url != url { editor.url = url }
            editor.readOnly = note.readOnly
            if note.version != observedVersion { versionMoved(note) }
        }
        let mode: EditorMode = ws.reading ? .reading : .editing
        if editor.mode != mode { editor.setMode(mode) }
        showBanner(note.banner)
    }

    private func versionMoved(_ note: NoteSnapshot) {
        let previous = observedVersion
        observedVersion = note.version
        switch note.kind {
        case .load:
            editor.load(store.core.noteText(note: note.id) ?? "", url: URL(filePath: note.absPath), caret: note.caret.map(Int.init))
            seenVersion = note.version
        case .edit:
            if note.version == previous + 1, !editor.isDirty {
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
        banner.isHidden = b == nil
        editorTop.isActive = b == nil
        editorUnderBanner.isActive = b != nil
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
    }
}

/// A note's banner: its message and buttons, on a plain bar over the text.
@MainActor
final class BannerBar: NSView {
    var onAction: ((BannerAction) -> Void)?
    private let stack = NSStackView()
    private let icon = NSImageView()
    private let label = NSTextField(wrappingLabelWithString: "")
    private let buttons = NSStackView()

    override init(frame: NSRect) {
        super.init(frame: frame)
        icon.symbolConfiguration = .init(textStyle: .body)
        icon.setContentHuggingPriority(.required, for: .horizontal)
        label.font = .preferredFont(forTextStyle: .body)
        label.textColor = .labelColor
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.setContentHuggingPriority(.required, for: .horizontal)
        stack.orientation = .horizontal
        stack.alignment = .centerY
        stack.spacing = 8
        stack.edgeInsets = NSEdgeInsets(top: 8, left: 16, bottom: 8, right: 12)
        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(label)
        stack.addArrangedSubview(buttons)
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        let rule = NSBox()
        rule.boxType = .separator
        rule.translatesAutoresizingMaskIntoConstraints = false
        addSubview(rule)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.topAnchor.constraint(equalTo: topAnchor),
            stack.bottomAnchor.constraint(equalTo: rule.topAnchor),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor),
            rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityRole(.group)
        setAccessibilityLabel("Note banner")
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor
    }

    func show(_ b: Banner) {
        wantsLayer = true
        label.stringValue = b.message
        let (symbol, tint): (String, NSColor) = switch b.symbol {
        case .warning: ("exclamationmark.triangle.fill", .systemYellow)
        case .trash: ("trash.fill", .secondaryLabelColor)
        case .lock: ("lock.fill", .secondaryLabelColor)
        }
        icon.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        icon.contentTintColor = tint
        for v in buttons.arrangedSubviews { v.removeFromSuperview() }
        for b in b.buttons {
            let button = BannerButtonView(title: b.label, action: b.action) { [weak self] a in self?.onAction?(a) }
            buttons.addArrangedSubview(button)
        }
        NSAccessibility.post(element: self, notification: .announcementRequested,
                             userInfo: [.announcement: b.message, .priority: NSAccessibilityPriorityLevel.high.rawValue])
    }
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
