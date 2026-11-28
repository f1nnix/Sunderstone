#if os(macOS)
// An agent run in the inspector (PaneInspector.swift), drawn from the core's
// run (`AgentRun`, `AppStore.runsByID`) rather than from its pane's
// Markdown, which stays for the API and the scripts.
//
// Over the run, fixed under the tabs (`RunHeaderView`): the folder it works
// in and the note it is about (a click opens the note), a spinner while it
// runs, and × (stops it while it runs, else closes it). Then its turns
// (`RunTurnView`), oldest first: what was asked, in a bubble; what it did,
// folded under one line that sums it up ("Read a file, ran 2 commands"),
// with the last step under it while it runs — a click unfolds the steps,
// and what it thought or said on the way, whole; then what it answered, in
// the note's own editor (Live Preview, read-only); then the files it
// changed, as links; then how long it took. Under it all, fixed
// (`ComposerView`): the composer, which takes a draft's prompt, a reply,
// or stops the run while it runs, and the permission mode runs start in.

import AppKit
import KonijnRust
import KonijnCore
import KonijnEditor

// MARK: - The section

@MainActor
final class RunSection: InspectorSection, EditorControllerDelegate {
    /// The run as last shown.
    private(set) var run: AgentRun?
    private let stack = NSStackView()
    private let hint = NSTextField(wrappingLabelWithString: "")
    private(set) var turnViews: [RunTurnView] = []
    /// The turns whose steps are unfolded, by index.
    private(set) var unfolded: Set<Int> = []
    private var shownHeight: CGFloat = 0

    override func loadView() {
        let root = NSView()
        root.translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 0
        stack.translatesAutoresizingMaskIntoConstraints = false
        hint.stringValue = "Say what the agent should do."
        hint.font = .systemFont(ofSize: NSFont.systemFontSize)
        hint.textColor = .tertiaryLabelColor
        hint.alignment = .center
        hint.isHidden = true
        hint.translatesAutoresizingMaskIntoConstraints = false
        root.addSubview(stack)
        root.addSubview(hint)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: root.topAnchor, constant: 6),
            stack.leadingAnchor.constraint(equalTo: root.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: root.trailingAnchor),
            stack.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor),
            hint.topAnchor.constraint(equalTo: root.topAnchor, constant: 28),
            hint.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: PaneHeaderView.inset),
            hint.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -PaneHeaderView.inset),
            hint.bottomAnchor.constraint(lessThanOrEqualTo: root.bottomAnchor, constant: -8),
        ])
        let fit = root.bottomAnchor.constraint(equalTo: stack.bottomAnchor, constant: 8)
        fit.priority = .defaultHigh
        fit.isActive = true
        view = root
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.group)
    }

    override func apply(_ p: PaneItem) {
        _ = view
        item = p
        view.setAccessibilityLabel(p.title)
        guard let id = p.run, let r = store.runsByID[id], r != run else { return }
        run = r
        show(r)
    }

    private func show(_ r: AgentRun) {
        hint.isHidden = r.state != .draft
        let turns = r.turns
        while turnViews.count > turns.count {
            let v = turnViews.removeLast()
            v.detach()
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        while turnViews.count < turns.count {
            let v = RunTurnView(index: turnViews.count, section: self)
            stack.addArrangedSubview(v)
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            turnViews.append(v)
        }
        for (i, t) in turns.enumerated() {
            let current = i == turns.count - 1
            turnViews[i].show(t, current: current, run: r, unfolded: unfolded.contains(i))
        }
    }

    /// Turn `index`'s steps folded or unfolded.
    func toggle(_ index: Int) {
        if unfolded.contains(index) { unfolded.remove(index) } else { unfolded.insert(index) }
        guard let r = run, r.turns.indices.contains(index) else { return }
        turnViews[index].show(r.turns[index], current: index == r.turns.count - 1, run: r, unfolded: unfolded.contains(index))
    }

    /// A note of the vault opened (in this window).
    func open(path: String) {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+?#")
        store.flushEditors()
        store.send(.openUrl(url: "konijn://open?path=" + (path.addingPercentEncoding(withAllowedCharacters: allowed) ?? path)))
    }

    /// Its runs' answers are in the note's editor: they follow its settings.
    var editorSettings: KonijnCore.Settings { store.editorSettings }

    func configure(_ editor: EditorController) {
        editor.settings = store.editorSettings
        editor.resolver = store.links
        editor.delegate = self
        editor.readOnly = true
        editor.sideMargins = (PaneHeaderView.inset, PaneHeaderView.inset)
    }

    override func settingsChanged(_ s: KonijnCore.Settings) {
        for v in turnViews { v.resultEditor?.settings = s }
    }

    override func restyleAll() {
        for v in turnViews { v.resultEditor?.restyleAll() }
    }

    override func owns(_ responder: NSResponder?) -> Bool {
        turnViews.contains { $0.resultEditor?.textView === responder }
    }

    override func fillMenu(_ menu: NSMenu) {
        menu.autoenablesItems = false
        let running = item.running
        let i = NSMenuItem(title: running ? "Cancel Run" : "Close Pane", action: #selector(closeOrCancel), keyEquivalent: "")
        i.target = self
        menu.addItem(i)
    }

    @objc private func closeOrCancel() {
        store.send(.pane(pane: paneID, input: item.running ? .cancel : .close))
    }

    /// Grown or shrunk: a run's follows its end.
    override func viewDidLayout() {
        super.viewDidLayout()
        let h = view.frame.height
        if abs(h - shownHeight) > 0.5 {
            shownHeight = h
            inspector?.sectionResized(self)
        }
    }

    // MARK: EditorControllerDelegate (the answers)

    func editor(_ editor: EditorController, open link: LinkTarget.Kind) {
        switch link {
        case let .note(target):
            store.flushEditors()
            let newWindow = NSApp.currentEvent?.modifierFlags.contains(.command) == true
            store.send(.window(window: windowID, input: .openLink(target: target, newWindow: newWindow)))
        case let .url(s):
            if s.lowercased().hasPrefix("konijn:") {
                store.flushEditors()
                store.send(.openUrl(url: s))
            } else if let u = URL(string: s) {
                NSWorkspace.shared.open(u)
            }
        }
    }

    func editorWantsSave(_ editor: EditorController) { editor.markSynced() }
    func editorDidEdit(_ editor: EditorController) {}
    func editorSelectionChanged(_ editor: EditorController) {}
    func editor(_ editor: EditorController, attach items: [PastedItem]) -> UInt64? { nil }
}

// MARK: - A turn

/// One turn of a run: the prompt, what it did (folded), its answer, the
/// files it changed, how long it took.
@MainActor
final class RunTurnView: NSView {
    let index: Int
    unowned let section: RunSection
    private let stack = NSStackView()
    private let rule = NSBox()
    let skillLabel = NSTextField(labelWithString: "")
    let prompt = PromptBubble()
    let activity = ActivityView()
    let status = NSTextField(wrappingLabelWithString: "")
    private(set) var resultEditor: EditorController?
    private var resultHeight: NSLayoutConstraint?
    private var resultText: String?
    let changed = ChangedFilesView()
    let stats = NSTextField(labelWithString: "")

    init(index: Int, section: RunSection) {
        self.index = index
        self.section = section
        super.init(frame: .zero)
        translatesAutoresizingMaskIntoConstraints = false
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 10
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: topAnchor, constant: 8),
            stack.leadingAnchor.constraint(equalTo: leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: trailingAnchor),
            stack.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -6),
        ])
        rule.boxType = .separator
        skillLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize, weight: .medium)
        skillLabel.textColor = .secondaryLabelColor
        status.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        status.isSelectable = true
        stats.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        stats.textColor = .tertiaryLabelColor
        activity.onToggle = { [weak self] in
            guard let self else { return }
            self.section.toggle(self.index)
        }
        changed.onOpen = { [weak section] path in section?.open(path: path) }
        add(rule, inset: PaneHeaderView.inset)
        add(skillLabel, inset: PaneHeaderView.inset)
        add(prompt, inset: PaneHeaderView.inset - 4)
        add(activity, inset: PaneHeaderView.inset - 2)
        add(status, inset: PaneHeaderView.inset)
        add(changed, inset: PaneHeaderView.inset)
        add(stats, inset: PaneHeaderView.inset)
        rule.isHidden = index == 0
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// `v` in the turn, `inset` from either side.
    private func add(_ v: NSView, inset: CGFloat, at: Int? = nil) {
        v.translatesAutoresizingMaskIntoConstraints = false
        if let at { stack.insertArrangedSubview(v, at: at) } else { stack.addArrangedSubview(v) }
        v.widthAnchor.constraint(equalTo: stack.widthAnchor, constant: -2 * inset).isActive = true
    }

    /// Its editor, its child, taken away (the turn went).
    func detach() {
        resultEditor?.removeFromParent()
    }

    /// Turn `t` (`current`: the run's last, which may be under way).
    func show(_ t: AgentTurn, current: Bool, run: AgentRun, unfolded: Bool) {
        if let skill = t.skill {
            skillLabel.stringValue = "Skill · \(skill)"
            skillLabel.isHidden = false
        } else {
            skillLabel.isHidden = true
        }
        let asked = t.prompt?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        prompt.isHidden = asked.isEmpty
        prompt.text = asked

        let running = current && (t.state == .starting || t.state == .running)
        let summary: String
        if !t.activity.isEmpty {
            summary = t.activity
        } else if running {
            summary = t.state == .starting ? "Starting…" : "Working…"
        } else {
            summary = ""
        }
        activity.isHidden = summary.isEmpty
        activity.show(summary: summary, steps: t.steps, unfolded: unfolded, running: running)

        showStatus(t, current: current, run: run)
        showResult(t.result)
        changed.show(t.changed)
        changed.isHidden = t.changed.isEmpty
        stats.stringValue = t.stats
        stats.isHidden = t.stats.isEmpty || running
    }

    private func showStatus(_ t: AgentTurn, current: Bool, run: AgentRun) {
        var text = ""
        var color = NSColor.secondaryLabelColor
        switch t.state {
        case .starting, .running:
            if current, run.cancelling {
                text = "Stopping…"
            } else if current, let asking = run.asking {
                text = "Waiting for you to allow \(asking)"
                color = .systemOrange
            }
        case .done(ok: false):
            text = "Finished with an error"
            color = .systemRed
        case let .failed(message):
            text = "Failed: \(message)"
            color = .systemRed
        case .cancelled:
            text = "Cancelled"
        case .draft, .done:
            break
        }
        status.stringValue = text
        status.textColor = color
        status.isHidden = text.isEmpty
    }

    private func showResult(_ text: String?) {
        guard let text, !text.isEmpty else {
            resultEditor?.view.isHidden = true
            resultText = nil
            return
        }
        let editor: EditorController
        if let e = resultEditor {
            editor = e
        } else {
            editor = EditorController(embedded: true)
            section.addChild(editor)
            // Its view first: the text view is made with it.
            let v = editor.view
            section.configure(editor)
            editor.onHeightChange = { [weak self] in self?.fitResult() }
            v.translatesAutoresizingMaskIntoConstraints = false
            // After the steps and what went wrong, before the files.
            let at = stack.arrangedSubviews.firstIndex(of: changed) ?? stack.arrangedSubviews.count
            add(v, inset: 0, at: at)
            resultHeight = v.heightAnchor.constraint(equalToConstant: 20)
            resultHeight?.isActive = true
            editor.textView.setAccessibilityLabel("The agent’s answer")
            resultEditor = editor
        }
        editor.view.isHidden = false
        guard text != resultText else { return }
        resultText = text
        editor.load(text, url: nil, caret: 0)
        fitResult()
    }

    private func fitResult() {
        guard let e = resultEditor, let h = resultHeight else { return }
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                guard self != nil else { return }
                let want = e.fittingHeight
                if abs(h.constant - want) > 0.5 { h.constant = want }
            }
        }
    }
}

// MARK: - The prompt

/// What was asked, in a rounded bubble.
@MainActor
final class PromptBubble: NSView {
    private let label = NSTextField(wrappingLabelWithString: "")

    var text: String {
        get { label.stringValue }
        set { if label.stringValue != newValue { label.stringValue = newValue } }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 10
        label.font = .systemFont(ofSize: NSFont.systemFontSize)
        label.textColor = .labelColor
        label.isSelectable = true
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.topAnchor.constraint(equalTo: topAnchor, constant: 7),
            label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -7),
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
        ])
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.quaternarySystemFill.cgColor
    }

    override func layout() {
        super.layout()
        let w = label.frame.width
        if w > 0, abs(label.preferredMaxLayoutWidth - w) > 0.5 {
            label.preferredMaxLayoutWidth = w
            label.invalidateIntrinsicContentSize()
        }
    }
}

// MARK: - What it did

/// A turn's steps folded under the line that sums them up; while it runs,
/// the last step under the line (the header has the spinner). A click
/// unfolds them.
@MainActor
final class ActivityView: NSView {
    let toggle = SummaryToggle()
    /// The last step, while folded and under way.
    let lastLine = NSTextField(labelWithString: "")
    /// The steps, unfolded.
    let list = NSStackView()
    var onToggle: (() -> Void)?
    private var shownSteps: [AgentStep]?
    private(set) var isUnfolded = false
    private var summary = ""

    override init(frame: NSRect) {
        super.init(frame: frame)
        toggle.onClick = { [weak self] in self?.onToggle?() }
        lastLine.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        lastLine.textColor = .tertiaryLabelColor
        lastLine.lineBreakMode = .byTruncatingTail
        lastLine.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 6
        let column = NSStackView(views: [toggle, lastLine, list])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor),
            column.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            toggle.widthAnchor.constraint(equalTo: column.widthAnchor),
            lastLine.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 17),
            lastLine.trailingAnchor.constraint(lessThanOrEqualTo: column.trailingAnchor),
            list.leadingAnchor.constraint(equalTo: column.leadingAnchor, constant: 17),
            list.trailingAnchor.constraint(equalTo: column.trailingAnchor),
        ])
        lastLine.isHidden = true
        list.isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(summary: String, steps: [AgentStep], unfolded: Bool, running: Bool) {
        self.summary = summary
        isUnfolded = unfolded && !steps.isEmpty
        toggle.show(summary, foldable: !steps.isEmpty, unfolded: isUnfolded)
        let last = steps.last.map(\.text) ?? ""
        lastLine.stringValue = last
        lastLine.isHidden = isUnfolded || !running || last.isEmpty
        list.isHidden = !isUnfolded
        if isUnfolded, steps != shownSteps {
            shownSteps = steps
            for v in list.arrangedSubviews {
                list.removeArrangedSubview(v)
                v.removeFromSuperview()
            }
            for s in steps {
                let r = StepRow(s)
                list.addArrangedSubview(r)
                r.widthAnchor.constraint(equalTo: list.widthAnchor).isActive = true
            }
        } else if !isUnfolded {
            shownSteps = nil
        }
    }
}

/// The line over a turn's steps: a chevron and what they come to, wrapped
/// as the pane is wide; a click (or Space with VoiceOver) folds or
/// unfolds them.
@MainActor
final class SummaryToggle: NSView {
    let chevron = NSImageView()
    let label = NSTextField(wrappingLabelWithString: "")
    var onClick: (() -> Void)?
    private(set) var foldable = false

    /// What it says (scripts).
    var title: String { label.stringValue }

    override init(frame: NSRect) {
        super.init(frame: frame)
        chevron.symbolConfiguration = .init(pointSize: 9, weight: .semibold)
        chevron.contentTintColor = .secondaryLabelColor
        label.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        label.textColor = .secondaryLabelColor
        label.isSelectable = false
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [chevron, label] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            chevron.leadingAnchor.constraint(equalTo: leadingAnchor),
            chevron.widthAnchor.constraint(equalToConstant: 12),
            chevron.centerYAnchor.constraint(equalTo: label.topAnchor, constant: 8),
            label.leadingAnchor.constraint(equalTo: chevron.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.disclosureTriangle)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func show(_ summary: String, foldable: Bool, unfolded: Bool) {
        self.foldable = foldable
        if label.stringValue != summary { label.stringValue = summary }
        chevron.image = foldable ? NSImage(systemSymbolName: unfolded ? "chevron.down" : "chevron.right", accessibilityDescription: nil) : nil
        toolTip = foldable ? (unfolded ? "Hide the steps" : "Show the steps") : nil
        setAccessibilityLabel(summary)
        setAccessibilityValue(foldable ? (unfolded ? 1 : 0) : nil)
        setAccessibilityEnabled(foldable)
        window?.invalidateCursorRects(for: self)
    }

    override func layout() {
        super.layout()
        let w = label.frame.width
        if w > 0, abs(label.preferredMaxLayoutWidth - w) > 0.5 {
            label.preferredMaxLayoutWidth = w
            label.invalidateIntrinsicContentSize()
        }
    }

    override func resetCursorRects() {
        if foldable { addCursorRect(bounds, cursor: .pointingHand) }
    }

    override func mouseDown(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        if foldable, bounds.contains(convert(event.locationInWindow, from: nil)) { onClick?() }
    }

    func performClick() {
        if foldable { onClick?() }
    }

    override func accessibilityPerformPress() -> Bool {
        performClick()
        return foldable
    }
}

/// One step, unfolded: its symbol, then the tool and what it was about,
/// or what it thought or said, whole.
@MainActor
final class StepRow: NSView {
    let icon = NSImageView()
    let label = NSTextField(wrappingLabelWithString: "")

    init(_ s: AgentStep) {
        super.init(frame: .zero)
        icon.image = NSImage(systemSymbolName: Self.symbol(s), accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: 10, weight: .regular)
        icon.contentTintColor = .tertiaryLabelColor
        icon.setContentHuggingPriority(.required, for: .horizontal)
        icon.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.isSelectable = true
        label.attributedStringValue = Self.text(s)
        label.maximumNumberOfLines = s.kind == .tool ? 3 : 0
        label.lineBreakMode = .byWordWrapping
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for v in [icon, label] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor),
            icon.topAnchor.constraint(equalTo: topAnchor, constant: 2),
            icon.widthAnchor.constraint(equalToConstant: 14),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 5),
            label.trailingAnchor.constraint(equalTo: trailingAnchor),
            label.topAnchor.constraint(equalTo: topAnchor),
            label.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let w = label.frame.width
        if w > 0, abs(label.preferredMaxLayoutWidth - w) > 0.5 {
            label.preferredMaxLayoutWidth = w
            label.invalidateIntrinsicContentSize()
        }
    }

    static func symbol(_ s: AgentStep) -> String {
        switch s.kind {
        case .thinking: return "brain"
        case .text: return "text.bubble"
        case .tool: break
        }
        let tool = s.tool ?? ""
        if tool.hasPrefix("mcp__konijn__") { return "sparkles" }
        switch tool {
        case "Read", "NotebookRead": return "doc.text"
        case "Edit", "MultiEdit", "Write", "NotebookEdit": return "pencil"
        case "Bash", "BashOutput", "KillShell": return "terminal"
        case "Grep", "Glob", "LS": return "magnifyingglass"
        case "WebFetch", "WebSearch": return "globe"
        case "Task", "Agent": return "person.2"
        case "TodoWrite": return "checklist"
        default: return "wrench.and.screwdriver"
        }
    }

    static func text(_ s: AgentStep) -> NSAttributedString {
        let size = NSFont.smallSystemFontSize + 1
        let plain: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.secondaryLabelColor]
        switch s.kind {
        case .thinking, .text:
            var attrs = plain
            if s.kind == .thinking {
                attrs[.font] = NSFontManager.shared.convert(NSFont.systemFont(ofSize: size), toHaveTrait: .italicFontMask)
            }
            return NSAttributedString(string: s.detail ?? s.text, attributes: attrs)
        case .tool:
            let out = NSMutableAttributedString(string: s.label.isEmpty ? s.text : s.label, attributes: plain)
            if let d = s.detail, !s.label.isEmpty {
                out.append(NSAttributedString(string: " " + d, attributes: [
                    .font: NSFont.monospacedSystemFont(ofSize: size - 1, weight: .regular),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]))
            }
            if s.failed {
                out.append(NSAttributedString(string: " — failed", attributes: [.font: NSFont.systemFont(ofSize: size), .foregroundColor: NSColor.systemRed]))
            }
            return out
        }
    }
}

// MARK: - What it changed

/// "Changed", and the files a turn changed as links (a click opens one).
@MainActor
final class ChangedFilesView: NSView {
    private let title = NSTextField(labelWithString: "Changed")
    private let list = NSStackView()
    private var shown: [String] = []
    var onOpen: ((String) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        title.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .semibold)
        title.textColor = .labelColor
        list.orientation = .vertical
        list.alignment = .leading
        list.spacing = 2
        let column = NSStackView(views: [title, list])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 4
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.topAnchor.constraint(equalTo: topAnchor),
            column.bottomAnchor.constraint(equalTo: bottomAnchor),
            column.leadingAnchor.constraint(equalTo: leadingAnchor),
            column.trailingAnchor.constraint(equalTo: trailingAnchor),
            list.widthAnchor.constraint(equalTo: column.widthAnchor),
        ])
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The titles shown (scripts).
    var titles: [String] { list.arrangedSubviews.compactMap { ($0 as? NSButton)?.title } }

    func show(_ paths: [String]) {
        guard paths != shown else { return }
        shown = paths
        for v in list.arrangedSubviews {
            list.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
        for p in paths {
            let outside = p.hasPrefix("/")
            let name = (p as NSString).lastPathComponent
            let isNote = (name as NSString).pathExtension.lowercased() == "md"
            let b = NSButton(title: isNote ? (name as NSString).deletingPathExtension : name, target: self, action: #selector(clicked(_:)))
            b.isBordered = false
            b.bezelStyle = .inline
            b.setButtonType(.momentaryChange)
            b.image = NSImage(systemSymbolName: isNote ? "doc.text" : "doc", accessibilityDescription: nil)
            b.imagePosition = .imageLeading
            b.imageHugsTitle = true
            b.symbolConfiguration = .init(pointSize: 10, weight: .regular)
            b.contentTintColor = outside ? .secondaryLabelColor : .linkColor
            b.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
            b.lineBreakMode = .byTruncatingMiddle
            b.alignment = .left
            b.toolTip = outside ? p : "\(p) — click to open"
            b.isEnabled = !outside
            b.identifier = NSUserInterfaceItemIdentifier(p)
            b.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            list.addArrangedSubview(b)
            b.widthAnchor.constraint(lessThanOrEqualTo: list.widthAnchor).isActive = true
        }
    }

    @objc private func clicked(_ sender: NSButton) {
        guard let p = sender.identifier?.rawValue else { return }
        onOpen?(p)
    }
}

// MARK: - The header

/// Over a run, fixed under the tabs: the folder it works in and the note
/// it is about, a spinner while it runs, ×.
@MainActor
final class RunHeaderView: NSView {
    let folderIcon = NSImageView()
    let folderLabel = NSTextField(labelWithString: "")
    let chevron = NSImageView()
    let noteButton = NSButton()
    let spinner = NSProgressIndicator()
    let closeButton = NSButton()
    var onOpenNote: (() -> Void)?
    var onClose: (() -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        folderIcon.image = NSImage(systemSymbolName: "folder", accessibilityDescription: "Folder")
        folderIcon.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        folderIcon.contentTintColor = .secondaryLabelColor
        folderLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1)
        folderLabel.textColor = .secondaryLabelColor
        folderLabel.lineBreakMode = .byTruncatingHead
        folderLabel.setContentCompressionResistancePriority(.init(250), for: .horizontal)
        chevron.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        chevron.symbolConfiguration = .init(pointSize: 8, weight: .semibold)
        chevron.contentTintColor = .tertiaryLabelColor
        noteButton.isBordered = false
        noteButton.bezelStyle = .inline
        noteButton.setButtonType(.momentaryChange)
        noteButton.image = NSImage(systemSymbolName: "doc.text", accessibilityDescription: nil)
        noteButton.symbolConfiguration = .init(pointSize: 11, weight: .regular)
        noteButton.imagePosition = .imageLeading
        noteButton.imageHugsTitle = true
        noteButton.contentTintColor = .labelColor
        noteButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize + 1, weight: .medium)
        noteButton.lineBreakMode = .byTruncatingTail
        noteButton.target = self
        noteButton.action = #selector(openNote)
        noteButton.setContentCompressionResistancePriority(.init(240), for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        spinner.setAccessibilityLabel("Running")
        closeButton.image = NSImage(systemSymbolName: "xmark.circle", accessibilityDescription: "Close")
        closeButton.isBordered = false
        closeButton.bezelStyle = .accessoryBarAction
        closeButton.imagePosition = .imageOnly
        closeButton.symbolConfiguration = .init(textStyle: .body, scale: .medium)
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(close)
        for v in [folderIcon, chevron, spinner, closeButton] as [NSView] {
            v.setContentHuggingPriority(.required, for: .horizontal)
            v.setContentCompressionResistancePriority(.required, for: .horizontal)
        }
        let spacer = NSView()
        spacer.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = NSStackView(views: [folderIcon, folderLabel, chevron, noteButton, spacer, spinner, closeButton])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 5
        row.setCustomSpacing(3, after: folderIcon)
        row.edgeInsets = NSEdgeInsets(top: 0, left: PaneHeaderView.inset, bottom: 0, right: PaneHeaderView.inset - 6)
        row.translatesAutoresizingMaskIntoConstraints = false
        let separator = NSBox()
        separator.boxType = .separator
        separator.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        addSubview(separator)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 32),
            row.topAnchor.constraint(equalTo: topAnchor),
            row.leadingAnchor.constraint(equalTo: leadingAnchor),
            row.trailingAnchor.constraint(equalTo: trailingAnchor),
            row.bottomAnchor.constraint(equalTo: separator.topAnchor),
            separator.leadingAnchor.constraint(equalTo: leadingAnchor),
            separator.trailingAnchor.constraint(equalTo: trailingAnchor),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        setAccessibilityElement(false)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// What it shows (scripts): the folder, the note's title or "-".
    var shown: (folder: String, note: String) {
        (folderLabel.stringValue, noteButton.isHidden ? "-" : noteButton.title)
    }

    func show(_ run: AgentRun, vault: String) {
        let folder = run.folder.isEmpty ? vault : run.folder
        if folderLabel.stringValue != folder { folderLabel.stringValue = folder }
        folderLabel.toolTip = "The agent works in \(run.cwd)"
        if let note = run.note, !note.isEmpty {
            let name = ((note as NSString).lastPathComponent as NSString).deletingPathExtension
            if noteButton.title != name { noteButton.title = name }
            noteButton.toolTip = "\(note) — click to open"
            noteButton.setAccessibilityLabel("Open \(name)")
            noteButton.isHidden = false
            chevron.isHidden = false
        } else {
            noteButton.isHidden = true
            chevron.isHidden = true
        }
        let running = run.state == .starting || run.state == .running
        if running {
            spinner.isHidden = false
            spinner.startAnimation(nil)
        } else {
            spinner.stopAnimation(nil)
            spinner.isHidden = true
        }
        closeButton.toolTip = running ? "Stop the run" : "Close"
    }

    @objc private func openNote() { onOpenNote?() }
    @objc private func close() { onClose?() }
}

// MARK: - The composer

/// Under a run, fixed: a rounded box with the text (two lines to start,
/// growing to five, then scrolling), the permission mode runs start in, and
/// Send (Return; ⇧↩ or ⌥↩ for a new line) — or Stop while the run runs.
/// Escape gives the keyboard back to the note.
@MainActor
final class ComposerView: NSView, NSTextViewDelegate {
    enum State: Equatable {
        /// A draft: its prompt.
        case prompt
        /// A run that ended: a reply.
        case reply
        /// Under way: Stop.
        case running
        /// Can't be answered.
        case closed
    }

    static let minLines = 2
    static let maxLines = 5
    let box = RoundedBox()
    let scroll = NSScrollView()
    let textView = ComposerTextView()
    let placeholder = NSTextField(labelWithString: "")
    let modeButton = NSPopUpButton(frame: .zero, pullsDown: false)
    let sendButton = NSButton()
    var onSend: ((String) -> Void)?
    var onStop: (() -> Void)?
    var onEscape: (() -> Void)?
    var onMode: ((String) -> Void)?
    private(set) var state: State = .closed
    private var textHeight: NSLayoutConstraint!
    private var shownMode: String?

    /// The permission modes, as the menu names them, with what each does.
    static func describe(_ mode: String) -> (title: String, help: String) {
        switch mode {
        case "acceptEdits": ("Accept Edits", "Edits files without asking; asks before running commands and the rest")
        case "manual": ("Ask Permissions", "Asks before editing a file, running a command or anything else that changes things")
        case "auto": ("Auto", "Claude Code decides what is safe to do without asking, and asks about the rest")
        case "plan": ("Plan Mode", "Looks around and proposes a plan; changes nothing")
        case "bypassPermissions": ("Bypass Permissions", "Does everything without asking")
        default: (mode, mode)
        }
    }

    override init(frame: NSRect) {
        super.init(frame: frame)
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.drawsBackground = false
        textView.font = .systemFont(ofSize: NSFont.systemFontSize)
        textView.textColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 2)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.delegate = self
        textView.setAccessibilityLabel("Message to the agent")
        textView.onReturn = { [weak self] in self?.send() }
        textView.onEscape = { [weak self] in self?.onEscape?() }
        textView.onFocus = { [weak self] on in self?.box.focused = on }
        scroll.documentView = textView
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        placeholder.font = textView.font
        placeholder.textColor = .placeholderTextColor
        placeholder.lineBreakMode = .byTruncatingTail
        placeholder.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        modeButton.isBordered = false
        modeButton.controlSize = .small
        modeButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        modeButton.target = self
        modeButton.action = #selector(modeChosen)
        modeButton.setAccessibilityLabel("Permission mode")
        for mode in agentPermissionModes() {
            let d = Self.describe(mode)
            modeButton.addItem(withTitle: d.title)
            let item = modeButton.lastItem
            item?.representedObject = mode
            item?.toolTip = d.help
            if #available(macOS 14.4, *) { item?.subtitle = d.help }
        }
        sendButton.isBordered = false
        sendButton.bezelStyle = .accessoryBarAction
        sendButton.imagePosition = .imageOnly
        sendButton.symbolConfiguration = .init(pointSize: 20, weight: .regular)
        sendButton.target = self
        sendButton.action = #selector(sendOrStop)
        sendButton.setContentHuggingPriority(.required, for: .horizontal)
        for v in [scroll, placeholder, modeButton, sendButton] as [NSView] {
            v.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(v)
        }
        box.translatesAutoresizingMaskIntoConstraints = false
        addSubview(box)
        let line = textView.layoutManager?.defaultLineHeight(for: textView.font!) ?? 16
        textHeight = scroll.heightAnchor.constraint(equalToConstant: CGFloat(Self.minLines) * line + 4)
        NSLayoutConstraint.activate([
            box.topAnchor.constraint(equalTo: topAnchor, constant: 6),
            box.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10),
            box.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            box.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -10),
            scroll.topAnchor.constraint(equalTo: box.topAnchor, constant: 8),
            scroll.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 7),
            scroll.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -7),
            textHeight,
            placeholder.topAnchor.constraint(equalTo: scroll.topAnchor, constant: 2),
            placeholder.leadingAnchor.constraint(equalTo: scroll.leadingAnchor, constant: 5),
            placeholder.trailingAnchor.constraint(lessThanOrEqualTo: scroll.trailingAnchor),
            modeButton.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 6),
            modeButton.centerYAnchor.constraint(equalTo: sendButton.centerYAnchor),
            modeButton.trailingAnchor.constraint(lessThanOrEqualTo: sendButton.leadingAnchor, constant: -8),
            sendButton.topAnchor.constraint(equalTo: scroll.bottomAnchor, constant: 4),
            sendButton.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -6),
            sendButton.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -5),
        ])
        show(.closed, mode: agentPermissionModes().first ?? "acceptEdits", modeEnabled: true)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    /// The placeholder shown when it is empty (scripts).
    var placeholderText: String { placeholder.stringValue }

    func show(_ state: State, mode: String, modeEnabled: Bool) {
        self.state = state
        let text = switch state {
        case .prompt: "What should the agent do?"
        case .reply: "Reply to the agent…"
        case .running: "The agent is working…"
        case .closed: "This run can’t be continued"
        }
        if placeholder.stringValue != text { placeholder.stringValue = text }
        textView.isEditable = state != .closed
        textView.isSelectable = true
        if shownMode != mode, let i = modeButton.itemArray.firstIndex(where: { $0.representedObject as? String == mode }) {
            shownMode = mode
            modeButton.selectItem(at: i)
        }
        modeButton.isEnabled = modeEnabled && state != .closed
        modeButton.toolTip = modeEnabled
            ? "Runs start in this permission mode. " + Self.describe(mode).help + "."
            : "Your agent command sets its own permissions (Settings ▸ Agents)."
        let stop = state == .running
        sendButton.image = NSImage(systemSymbolName: stop ? "stop.circle.fill" : "arrow.up.circle.fill", accessibilityDescription: stop ? "Stop" : "Send")
        sendButton.contentTintColor = stop ? .secondaryLabelColor : .controlAccentColor
        sendButton.toolTip = stop ? "Stop the run" : "Send (Return)"
        updateSend()
        updatePlaceholder()
    }

    func clear() {
        textView.string = ""
        textChanged()
    }

    /// Return: the text to the agent, if it takes one now.
    @objc func send() {
        let text = textView.string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard state == .prompt || state == .reply, !text.isEmpty else { return NSSound.beep() }
        onSend?(text)
    }

    @objc private func sendOrStop() {
        if state == .running { onStop?() } else { send() }
    }

    @objc private func modeChosen() {
        guard let mode = modeButton.selectedItem?.representedObject as? String else { return }
        shownMode = mode
        onMode?(mode)
    }

    func textDidChange(_ notification: Notification) { textChanged() }

    private func textChanged() {
        updatePlaceholder()
        updateSend()
        fitText()
    }

    private func updatePlaceholder() {
        placeholder.isHidden = !textView.string.isEmpty
    }

    private func updateSend() {
        let empty = textView.string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        sendButton.isEnabled = state == .running || ((state == .prompt || state == .reply) && !empty)
    }

    /// As tall as its text, from two lines to five.
    private func fitText() {
        guard let lm = textView.layoutManager, let tc = textView.textContainer, let font = textView.font else { return }
        lm.ensureLayout(for: tc)
        let line = lm.defaultLineHeight(for: font)
        let used = lm.usedRect(for: tc).height
        let lines = CGFloat(Self.minLines)...CGFloat(Self.maxLines)
        let h = min(max(used, lines.lowerBound * line), lines.upperBound * line) + textView.textContainerInset.height * 2
        scroll.hasVerticalScroller = used > lines.upperBound * line + 0.5
        if abs(textHeight.constant - h) > 0.5 { textHeight.constant = h }
    }

    override func layout() {
        super.layout()
        fitText()
    }
}

/// The composer's text: Return sends, ⇧↩ / ⌥↩ start a new line, Escape
/// leaves.
@MainActor
final class ComposerTextView: NSTextView {
    var onReturn: (() -> Void)?
    var onEscape: (() -> Void)?
    /// It took the keyboard (true) or gave it up.
    var onFocus: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok { onFocus?(true) }
        return ok
    }

    override func resignFirstResponder() -> Bool {
        let ok = super.resignFirstResponder()
        if ok { onFocus?(false) }
        return ok
    }

    override func doCommand(by selector: Selector) {
        if selector == #selector(insertNewline(_:)) {
            let flags = NSApp.currentEvent?.modifierFlags ?? []
            if flags.contains(.shift) || flags.contains(.option) {
                insertNewlineIgnoringFieldEditor(nil)
            } else {
                onReturn?()
            }
            return
        }
        if selector == #selector(cancelOperation(_:)) {
            onEscape?()
            return
        }
        super.doCommand(by: selector)
    }
}

/// A rounded box with a hairline, its ring in the accent colour while the
/// text in it has the keyboard.
@MainActor
final class RoundedBox: NSView {
    var focused = false { didSet { if focused != oldValue { needsDisplay = true } } }

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        layer?.cornerRadius = 12
        layer?.borderWidth = 1
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        layer?.backgroundColor = NSColor.textBackgroundColor.withAlphaComponent(0.6).cgColor
        layer?.borderColor = (focused ? NSColor.keyboardFocusIndicatorColor.withAlphaComponent(0.6) : NSColor.separatorColor).cgColor
    }
}
#endif
