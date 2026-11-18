#if os(macOS)
// The planner's two lists: an NSTableView each (Unplanned, Days), with the
// selection model in the controller (one selected task across both), drag
// and drop between them, and the context menu.

import AppKit
import KonijnDesign
import KonijnEditor
import KonijnMarkdown
import KonijnSync

extension NSPasteboard.PasteboardType {
    /// A dragged planner task: "<line>\n<path>"; a reminder: "reminder\n<identifier>".
    static let plannerTask = NSPasteboard.PasteboardType("app.konijn.planner-task")
}

/// One of the planner's lists. It is the first responder while the lists
/// have the keyboard (key context `PlannerList`): the arrow keys move the
/// selection; Space, ↩, ⌃], ⌃[ and ⌫ arrive from the key monitor as the
/// `AppActions` planner selectors.
@MainActor
final class PlannerTableView: NSTableView, PlannerResponder {
    weak var planner: PlannerController?
    var plannerColumn: PlannerColumn = .days

    /// The drop target under a drag, tinted with the accent colour.
    var dropHighlight: NSRect? {
        didSet {
            guard dropHighlight != oldValue else { return }
            if let r = oldValue { setNeedsDisplay(r.insetBy(dx: -2, dy: -2)) }
            if let r = dropHighlight { setNeedsDisplay(r.insetBy(dx: -2, dy: -2)) }
        }
    }

    override func keyDown(with event: NSEvent) {
        let mods = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if mods.isEmpty, let planner {
            switch event.keyCode {
            case 126: return planner.moveSelection(-1)
            case 125: return planner.moveSelection(1)
            case 123: return planner.switchColumn(.unplanned)
            case 124: return planner.switchColumn(.days)
            default: break
            }
        }
        super.keyDown(with: event)
    }

    // The planner's commands (Commands.swift: planner.*).
    @objc func plannerToggleDone(_ sender: Any?) { planner?.toggleDoneSelected() }
    @objc func plannerOpenTask(_ sender: Any?) { planner?.openSelected() }
    @objc func plannerNextDay(_ sender: Any?) { planner?.shiftSelected(later: true) }
    @objc func plannerPreviousDay(_ sender: Any?) { planner?.shiftSelected(later: false) }
    @objc func plannerUnplan(_ sender: Any?) { planner?.unplanSelected() }

    override func drawBackground(inClipRect clipRect: NSRect) {
        super.drawBackground(inClipRect: clipRect)
        guard let r = dropHighlight, r.intersects(clipRect) else { return }
        let dark = effectiveAppearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        NSColor.controlAccentColor.withAlphaComponent(dark ? 0.22 : 0.12).setFill()
        NSBezierPath(roundedRect: r, xRadius: 8, yRadius: 8).fill()
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        super.draggingExited(sender)
        dropHighlight = nil
    }
}

/// How rows leave and arrive (`PlannerColumnController.show(animated:)`).
enum PlannerAnimation {
    /// A row that leaves becomes transparent…
    static let fadeOut: TimeInterval = 0.35
    /// …then the rows below move up into its place.
    static let close: TimeInterval = 0.25
    /// A row that arrives (a checked task's new place) appears.
    static let fadeIn: TimeInterval = 0.25
}

/// Data source and delegate of one list.
@MainActor
final class PlannerColumnController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSMenuDelegate {
    let column: PlannerColumn
    /// Room the rows leave at both sides (Days: 12 pt).
    let rowInset: CGFloat
    let table = PlannerTableView()
    let scroll = NSScrollView()
    weak var planner: PlannerController?
    private(set) var content = PlannerColumnContent()
    /// Selection changes made here, not by a click.
    private var applying = false

    init(column: PlannerColumn) {
        self.column = column
        rowInset = column == .days ? 12 : 0
        super.init()
        table.plannerColumn = column
        let col = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("task"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        table.headerView = nil
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.backgroundColor = .clear
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.allowsTypeSelect = false
        table.usesAutomaticRowHeights = false
        table.floatsGroupRows = false
        table.draggingDestinationFeedbackStyle = .none
        table.verticalMotionCanBeginDrag = true
        table.dataSource = self
        table.delegate = self
        table.target = self
        table.doubleAction = #selector(doubleClicked(_:))
        table.registerForDraggedTypes([.plannerTask])
        table.setDraggingSourceOperationMask([.move, .copy], forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.menu = NSMenu()
        table.menu?.delegate = self
        table.setAccessibilityLabel(column == .unplanned ? "Unplanned tasks" : "Days")

        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.automaticallyAdjustsContentInsets = false
        scroll.contentInsets = NSEdgeInsetsZero
    }

    // MARK: Content

    /// Show `content`. `animated`: rows that left fade out first, then the
    /// rows below move up into their place (and rows that came fade in);
    /// the rest stay as they are.
    func show(_ content: PlannerColumnContent, selection: PlannerSelection?, animated: Bool = false) {
        updates += 1
        let update = updates
        guard animated else {
            self.content = content
            applying = true
            table.reloadData()
            applying = false
            showSelection(selection, scroll: false)
            return
        }
        let changes = PlannerRowChanges(from: self.content.rows, to: content.rows)
        let leaving = changes.removed.compactMap { table.rowView(atRow: $0, makeIfNecessary: false) }
        guard !leaving.isEmpty else { return apply(content, changes, selection: selection) }
        NSAnimationContext.runAnimationGroup({ ctx in
            // Reduce Motion: a short fade, and the rows then close up at once.
            ctx.duration = Animate.reduceMotion ? Motion.reducedFade : PlannerAnimation.fadeOut
            ctx.timingFunction = CAMediaTimingFunction(name: .easeOut)
            for v in leaving { v.animator().alphaValue = 0 }
        }, completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                // A newer update (shown meanwhile) has the table now.
                guard let self, update == self.updates else { return }
                self.apply(content, changes, selection: selection)
            }
        })
    }

    /// Updates shown so far: a fade that finds a newer one gives way.
    private var updates = 0

    /// Change the rows that changed (`changes`) and select `selection`.
    private func apply(_ content: PlannerColumnContent, _ changes: PlannerRowChanges, selection: PlannerSelection?) {
        self.content = content
        applying = true
        let reduce = Animate.reduceMotion
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduce ? 0 : PlannerAnimation.close
            table.beginUpdates()
            table.removeRows(at: changes.removed, withAnimation: reduce ? [] : .slideUp)
            table.insertRows(at: changes.inserted, withAnimation: reduce ? [] : .effectGap)
            table.endUpdates()
            if !changes.resized.isEmpty { table.noteHeightOfRows(withIndexesChanged: changes.resized) }
        }
        if !changes.changed.isEmpty { table.reloadData(forRowIndexes: changes.changed, columnIndexes: [0]) }
        let arriving = changes.inserted.compactMap { table.rowView(atRow: $0, makeIfNecessary: false) }
        for v in arriving { v.alphaValue = 0 }
        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = reduce ? Motion.reducedFade : PlannerAnimation.fadeIn
            for v in arriving { v.animator().alphaValue = 1 }
        }
        applying = false
        showSelection(selection, scroll: false)
    }

    /// Select the task's row (when the selection is in this column), else
    /// nothing.
    func showSelection(_ selection: PlannerSelection?, scroll: Bool) {
        applying = true
        defer { applying = false }
        guard let selection, selection.column == column, let row = content.row(of: selection.key) else {
            if !table.selectedRowIndexes.isEmpty { table.deselectAll(nil) }
            return
        }
        if table.selectedRow != row { table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false) }
        if scroll { table.scrollRowToVisible(row) }
    }

    func key(atRow row: Int) -> PlannerKey? { content.key(atRow: row) }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int { content.rows.count }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        content.rows.indices.contains(row) ? content.rows[row].height : PlannerLayout.rowHeight
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool {
        content.key(atRow: row) != nil
    }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool { false }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let id = NSUserInterfaceItemIdentifier("PlannerRow")
        let view = (tableView.makeView(withIdentifier: id, owner: nil) as? PlannerRowView) ?? PlannerRowView()
        view.identifier = id
        view.inset = rowInset
        // A reused row may be one that faded out.
        view.layer?.removeAllAnimations()
        view.alphaValue = 1
        return view
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard content.rows.indices.contains(row) else { return nil }
        let inset = rowInset
        func make<T: PlannerCell>(_ id: NSUserInterfaceItemIdentifier, _ new: () -> T) -> T {
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? T) ?? new()
            cell.inset = inset
            return cell
        }
        switch content.rows[row] {
        case .task(let t):
            let cell = make(PlannerTaskCell.identifier) { PlannerTaskCell(frame: .zero) }
            cell.configure(t)
            cell.onToggle = { [weak self] key in self?.planner?.toggleDone(key) }
            return cell
        case .reminder(let r):
            let cell = make(PlannerTaskCell.identifier) { PlannerTaskCell(frame: .zero) }
            cell.configure(r)
            cell.onToggle = { [weak self] key in self?.planner?.toggleDone(key) }
            return cell
        case .dayHeader(let title, let subtitle, let isToday):
            let cell = make(PlannerDayHeaderCell.identifier) { PlannerDayHeaderCell(frame: .zero) }
            cell.configure(title: title, subtitle: subtitle, isToday: isToday)
            return cell
        case .noteHeader(let name):
            let cell = make(PlannerNoteHeaderCell.identifier) { PlannerNoteHeaderCell(frame: .zero) }
            cell.label.stringValue = name
            return cell
        case .event(let e):
            let cell = make(PlannerEventCell.identifier) { PlannerEventCell(frame: .zero) }
            cell.configure(e, calendar: KonijnTasks.calendar)
            return cell
        case .empty(let text):
            let cell = make(PlannerEmptyCell.identifier) { PlannerEmptyCell(frame: .zero) }
            cell.label.stringValue = text
            return cell
        case .gap:
            return nil
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard !applying else { return }
        let row = table.selectedRow
        planner?.userSelected(key(atRow: row).map { PlannerSelection(column: column, key: $0) })
    }

    @objc func doubleClicked(_ sender: Any?) {
        guard let key = key(atRow: table.clickedRow) else { return }
        planner?.openTask(key)
    }

    // MARK: Context menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        guard let key = key(atRow: table.clickedRow) else { return }
        planner?.contextMenu(menu, for: key)
    }

    // MARK: Dragging out

    func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
        let item = NSPasteboardItem()
        if let t = content.task(atRow: row) {
            item.setString("\(t.item.line)\n\(t.key.path)", forType: .plannerTask)
        } else if let r = content.reminder(atRow: row) {
            item.setString("reminder\n\(r.reminder.identifier)", forType: .plannerTask)
        } else {
            return nil
        }
        return item
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint, forRowIndexes rowIndexes: IndexSet) {
        guard let row = rowIndexes.first, let title = content.task(atRow: row)?.title ?? content.reminder(atRow: row)?.title else { return }
        let image = PlannerDragImage.make(title, appearance: tableView.effectiveAppearance)
        session.animatesToStartingPositionsOnCancelOrFail = true
        session.draggingFormation = .none
        session.enumerateDraggingItems(options: [], for: tableView, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, _, _ in
            let at = tableView.convert(session.draggingLocation, from: nil)
            item.setDraggingFrame(NSRect(x: at.x - 12, y: at.y - image.size.height / 2, width: image.size.width, height: image.size.height), contents: image)
        }
    }

    func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint, operation: NSDragOperation) {
        planner?.view.clearDropHighlights()
    }

    // MARK: Dropping

    static func draggedKey(_ info: any NSDraggingInfo) -> PlannerKey? {
        guard let s = info.draggingPasteboard.string(forType: .plannerTask) else { return nil }
        let parts = s.split(separator: "\n", maxSplits: 1).map(String.init)
        if parts.count == 2, parts[0] == "reminder" { return PlannerKey(reminder: parts[1]) }
        guard parts.count == 2, let line = Int(parts[0]) else { return nil }
        return PlannerKey(url: URL(filePath: parts[1]), line: line)
    }

    /// The day section under the drag (Days column), by the mouse position.
    private func dropSection(_ info: any NSDraggingInfo) -> PlannerSection? {
        let at = table.convert(info.draggingLocation, from: nil)
        let row = table.row(at: at)
        guard row >= 0, let s = content.section(atRow: row), s.day != nil else { return nil }
        return s
    }

    private func rect(of section: PlannerSection) -> NSRect {
        let first = table.rect(ofRow: section.rows.lowerBound)
        let last = table.rect(ofRow: section.rows.upperBound - 1)
        return first.union(last).insetBy(dx: rowInset, dy: 0)
    }

    func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
        guard let key = Self.draggedKey(info) else { return [] }
        let op: NSDragOperation = info.draggingSourceOperationMask.contains(.move) ? .move : .copy
        switch column {
        case .unplanned:
            // A reminder without a day would just disappear from the planner.
            guard key.reminder == nil else {
                table.dropHighlight = nil
                return []
            }
            table.dropHighlight = table.visibleRect
            tableView.setDropRow(-1, dropOperation: .on)
            return op
        case .days:
            guard let section = dropSection(info) else {
                table.dropHighlight = nil
                return []
            }
            table.dropHighlight = rect(of: section)
            tableView.setDropRow(section.rows.lowerBound, dropOperation: .on)
            return op
        }
    }

    func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
        table.dropHighlight = nil
        guard let key = Self.draggedKey(info), let planner else { return false }
        switch column {
        case .unplanned:
            guard key.reminder == nil else { return false }
            planner.setDay(key, nil)
            return true
        case .days:
            guard let day = dropSection(info)?.day else { return false }
            // ⌥-drop: choose the Reminders list too (after the drag ends).
            if NSEvent.modifierFlags.contains(.option) && !planner.lists.isEmpty && key.reminder == nil {
                let at = table.convert(info.draggingLocation, from: nil)
                let table = self.table
                DispatchQueue.main.async { [weak planner] in
                    planner?.showListPicker(key, day: day, at: at, in: table)
                }
            } else {
                planner.setDay(key, day)
            }
            return true
        }
    }
}
#endif
