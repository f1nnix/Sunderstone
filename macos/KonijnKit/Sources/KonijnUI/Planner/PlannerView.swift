#if os(macOS)
// The planner's view (planner.rs:1081-1144): the header (title, the days
// shown, the Reminders status, ‹ Today ›) above two columns, Unplanned
// (300 pt, with the checklist toggle and the filter) and the Days.

import AppKit
import KonijnSync
import KonijnEditor

@MainActor
final class PlannerView: NSView, NSSearchFieldDelegate {
    weak var controller: PlannerController? {
        didSet {
            for c in [unplanned, days] {
                c.planner = controller
                c.table.planner = controller
            }
        }
    }

    let unplanned = PlannerColumnController(column: .unplanned)
    let days = PlannerColumnController(column: .days)

    // Header
    let titleLabel = plannerLabel(.style(.largeTitle, weight: .bold))
    let rangeLabel = plannerLabel(.style(.body), .secondaryLabelColor)
    let statusLabel = plannerLabel(.style(.subheadline), .secondaryLabelColor)
    let statusButton = NSButton(title: "", target: nil, action: nil)
    let nav = NSSegmentedControl()

    // The Unplanned column's header
    let unplannedTitle = plannerLabel(PlannerFonts.header)
    let unplannedCount = plannerLabel(PlannerFonts.row, .secondaryLabelColor)
    let checklists = NSButton(checkboxWithTitle: "Checklists", target: nil, action: nil)
    let filter = NSSearchField()
    let separator = NSBox()

    /// The left edge of the header text, like the editor's title.
    static let sidePad: CGFloat = 20

    init() {
        super.init(frame: .zero)
        build()
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override var isFlipped: Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        dirtyRect.fill()
    }

    // `ContentViewController` makes this view first responder (after a
    // picker closes): hand the keyboard to the lists.
    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        DispatchQueue.main.async { [weak self] in
            guard let self, window?.firstResponder === self else { return }
            controller?.focusLists()
        }
        return true
    }

    private func build() {
        titleLabel.stringValue = "Planner"
        titleLabel.setAccessibilityRole(.staticText)
        rangeLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        rangeLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        statusButton.bezelStyle = .push
        statusButton.controlSize = .small
        statusButton.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        statusButton.target = self
        statusButton.action = #selector(statusPressed(_:))

        nav.segmentCount = 3
        nav.trackingMode = .momentary
        nav.controlSize = .regular
        nav.setImage(NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Previous Week"), forSegment: 0)
        nav.setLabel("Today", forSegment: 1)
        nav.setImage(NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Next Week"), forSegment: 2)
        nav.setToolTip("Previous Week", forSegment: 0)
        nav.setToolTip("Show Today", forSegment: 1)
        nav.setToolTip("Next Week", forSegment: 2)
        nav.setWidth(28, forSegment: 0)
        nav.setWidth(28, forSegment: 2)
        nav.target = self
        nav.action = #selector(navPressed(_:))

        let status = NSStackView(views: [statusLabel, statusButton])
        status.orientation = .horizontal
        status.spacing = 6
        let header = NSStackView(views: [titleLabel, rangeLabel, status, nav])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 12
        header.setCustomSpacing(12, after: titleLabel)
        header.setHuggingPriority(.defaultLow, for: .horizontal)

        unplannedTitle.stringValue = "Unplanned"
        checklists.controlSize = .small
        checklists.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        checklists.target = self
        checklists.action = #selector(checklistsToggled(_:))
        checklists.setAccessibilityHelp("Also list the boxes of checklist notes")
        filter.placeholderString = "Filter"
        filter.controlSize = .small
        filter.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        filter.sendsSearchStringImmediately = true
        filter.sendsWholeSearchString = false
        filter.target = self
        filter.action = #selector(filterChanged(_:))
        filter.delegate = self
        filter.setAccessibilityLabel("Filter unplanned tasks")
        separator.boxType = .separator

        let views: [NSView] = [header, unplannedTitle, unplannedCount, checklists, filter, unplanned.scroll, separator, days.scroll]
        for v in views {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        // Rust layout: the columns sit 12 pt in from the sides, rows pad
        // their text 8 pt, so it lines up with the header's 20 pt. Unplanned
        // is 300 pt (less in a narrow window), then 16 pt, the separator,
        // 16 pt and the Days list (whose rows keep 12 pt at both sides).
        let colX: CGFloat = Self.sidePad - 8
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: safeAreaLayoutGuide.topAnchor, constant: 10),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: Self.sidePad),
            header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -Self.sidePad),
            header.heightAnchor.constraint(greaterThanOrEqualToConstant: 32),

            unplannedTitle.leadingAnchor.constraint(equalTo: leadingAnchor, constant: colX + 8),
            unplannedTitle.bottomAnchor.constraint(equalTo: header.bottomAnchor, constant: 12 + 28 - 4),
            unplannedCount.leadingAnchor.constraint(equalTo: unplannedTitle.trailingAnchor, constant: 6),
            unplannedCount.firstBaselineAnchor.constraint(equalTo: unplannedTitle.firstBaselineAnchor),
            checklists.trailingAnchor.constraint(equalTo: unplanned.scroll.trailingAnchor, constant: -4),
            checklists.firstBaselineAnchor.constraint(equalTo: unplannedTitle.firstBaselineAnchor),
            unplannedCount.trailingAnchor.constraint(lessThanOrEqualTo: checklists.leadingAnchor, constant: -8),

            filter.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12 + 28 + 2),
            filter.leadingAnchor.constraint(equalTo: leadingAnchor, constant: colX + 4),
            filter.widthAnchor.constraint(equalTo: unplanned.scroll.widthAnchor, constant: -8),

            unplanned.scroll.topAnchor.constraint(equalTo: filter.bottomAnchor, constant: 4),
            unplanned.scroll.leadingAnchor.constraint(equalTo: leadingAnchor, constant: colX),
            unplanned.scroll.widthAnchor.constraint(lessThanOrEqualToConstant: PlannerLayout.unplannedWidth),
            unplanned.scroll.widthAnchor.constraint(equalToConstant: PlannerLayout.unplannedWidth).withPriority(.defaultLow),
            // In a narrow window Unplanned gives way, so the days don't vanish.
            unplanned.scroll.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, multiplier: 0.42),
            unplanned.scroll.bottomAnchor.constraint(equalTo: bottomAnchor),

            separator.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            separator.bottomAnchor.constraint(equalTo: bottomAnchor),
            separator.leadingAnchor.constraint(equalTo: unplanned.scroll.trailingAnchor, constant: 16),
            separator.widthAnchor.constraint(equalToConstant: 1),

            days.scroll.topAnchor.constraint(equalTo: header.bottomAnchor, constant: 12),
            days.scroll.leadingAnchor.constraint(equalTo: separator.trailingAnchor, constant: 16),
            days.scroll.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -colX),
            days.scroll.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }

    // MARK: Showing

    func show(_ s: PlannerSnapshot, selection: PlannerSelection?, status: PlannerStatus, animated: Bool = false) {
        // The note title's voice (New York with serif headings).
        let titleFont = EditorStyle(serifHeadings: AppServices.shared.settings.serifHeadings).titleFont
        if titleLabel.font != titleFont { titleLabel.font = titleFont }
        rangeLabel.stringValue = s.range
        nav.setEnabled(s.canGoBack, forSegment: 0)
        statusLabel.stringValue = status.text ?? ""
        statusLabel.isHidden = status.text == nil
        statusButton.title = status.button ?? ""
        statusButton.isHidden = status.button == nil
        unplannedCount.stringValue = s.unplannedCount > 0 ? "\(s.unplannedCount)" : ""
        checklists.title = "Checklists (\(s.checklistCount))"
        checklists.isHidden = s.checklistCount == 0
        checklists.state = controller?.showChecklists == true ? .on : .off
        let hadFocus = listsHaveFocus
        unplanned.show(s.unplanned, selection: selection, animated: animated)
        days.show(s.days, selection: selection, animated: animated)
        if hadFocus, let column = selection?.column, s.content(column).row(of: selection!.key) != nil {
            focus(column)
        }
    }

    func showSelection(_ selection: PlannerSelection?, focus: Bool) {
        unplanned.showSelection(selection, scroll: true)
        days.showSelection(selection, scroll: true)
        if focus, let column = selection?.column { self.focus(column) }
    }

    /// The lists (or this view, on its way to them) have the keyboard.
    var listsHaveFocus: Bool {
        let r = window?.firstResponder
        return r === unplanned.table || r === days.table || r === self
    }

    func focus(_ column: PlannerColumn) {
        let table = column == .unplanned ? unplanned.table : days.table
        if window?.firstResponder !== table { window?.makeFirstResponder(table) }
    }

    func scrollDaysToTop() {
        days.table.scroll(.zero)
    }

    func clearDropHighlights() {
        unplanned.table.dropHighlight = nil
        days.table.dropHighlight = nil
    }

    // MARK: Actions

    @objc private func navPressed(_ sender: NSSegmentedControl) {
        switch sender.selectedSegment {
        case 0: controller?.shiftAnchor(-7)
        case 1: controller?.shiftAnchor(0)
        case 2: controller?.shiftAnchor(7)
        default: break
        }
    }

    @objc private func statusPressed(_ sender: Any?) {
        controller?.statusButtonPressed()
    }

    @objc private func checklistsToggled(_ sender: NSButton) {
        controller?.showChecklists = sender.state == .on
    }

    @objc private func filterChanged(_ sender: NSSearchField) {
        controller?.query = sender.stringValue
    }

    /// Esc in the filter closes the planner, like in the lists.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        if selector == #selector(NSResponder.cancelOperation(_:)) {
            controller?.close()
            return true
        }
        return false
    }
}
#endif
