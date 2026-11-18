#if os(macOS)
// The planner's table cells: task rows (checkbox, priority marks, title,
// details), day and note headers, calendar events, the empty text; plus the
// list colour dot and the drag image.

import AppKit
import KonijnMarkdown
import KonijnSync
import KonijnEditor

/// Text in the planner's cells.
@MainActor
enum PlannerFonts {
    static var row: NSFont { .style(.body) }
    static var detail: NSFont { .style(.subheadline) }
    static var header: NSFont { .style(.headline) }
    static var noteHeader: NSFont { .style(.subheadline, weight: .semibold) }
    static var event: NSFont { .style(.callout) }
}

/// Selected rows of a focused list are drawn white on the accent colour.
@MainActor
enum PlannerColors {
    static var onAccent: NSColor { .alternateSelectedControlTextColor }
    static var onAccentDetail: NSColor { .alternateSelectedControlTextColor.withAlphaComponent(0.8) }

    /// Late dates: the system red, darkened in light mode so small text
    /// keeps 4.5:1 on white (system red there is about 3.6:1).
    static let late = NSColor(name: "PlannerLate") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            ? .systemRed : NSColor(srgbRed: 178 / 255, green: 50 / 255, blue: 37 / 255, alpha: 1)
    }

    /// Priority marks (!!!): the system orange, darkened in light mode for
    /// the same reason (about 2.2:1 → 5:1).
    static let marks = NSColor(name: "PlannerMarks") { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            ? .systemOrange : NSColor(srgbRed: 180 / 255, green: 83 / 255, blue: 0, alpha: 1)
    }

    static func color(_ c: KonijnSync.RGBColor?) -> NSColor {
        let c = c ?? .grey
        return NSColor(srgbRed: c.red, green: c.green, blue: c.blue, alpha: 1)
    }
}

/// A one-line label.
@MainActor
func plannerLabel(_ font: NSFont, _ color: NSColor = .labelColor) -> NSTextField {
    let l = NSTextField(labelWithString: "")
    l.font = font
    l.textColor = color
    l.lineBreakMode = .byTruncatingTail
    l.maximumNumberOfLines = 1
    l.cell?.usesSingleLineMode = true
    l.cell?.truncatesLastVisibleLine = true
    return l
}

/// A coloured circle (a Reminders list's colour).
@MainActor
final class PlannerDot: NSView {
    var color: NSColor = .systemGray { didSet { needsDisplay = true } }

    override func draw(_ dirtyRect: NSRect) {
        color.setFill()
        NSBezierPath(ovalIn: bounds).fill()
    }

    /// The dot as a menu item image.
    static func image(_ color: KonijnSync.RGBColor?, diameter: CGFloat) -> NSImage {
        let c = PlannerColors.color(color)
        let image = NSImage(size: NSSize(width: diameter, height: diameter), flipped: false) { r in
            c.setFill()
            NSBezierPath(ovalIn: r).fill()
            return true
        }
        return image
    }
}

// MARK: - Checkbox

/// The 14 pt box of a task, like the editor's: open = an outline, done =
/// accent fill with ✓, cancelled = grey fill with –. On a focused selection
/// the colours invert. A click toggles the task without selecting the row.
@MainActor
final class PlannerCheckbox: NSView {
    static let size: CGFloat = 14

    var status: Tasks.Status = .todo {
        didSet { if status != oldValue { needsDisplay = true } }
    }
    var onAccent = false {
        didSet { if onAccent != oldValue { needsDisplay = true } }
    }
    /// A reminder from Reminders: a circle, filled with its list's colour
    /// when done (`tint`), as Reminders draws it.
    var round = false {
        didSet { if round != oldValue { needsDisplay = true } }
    }
    var tint: NSColor? {
        didSet { if tint != oldValue { needsDisplay = true } }
    }
    var title = ""
    var onToggle: (() -> Void)?
    private var pressed = false {
        didSet { needsDisplay = true }
    }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: Self.size, height: Self.size) }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func draw(_ dirtyRect: NSRect) {
        let box = NSRect(x: 0, y: 0, width: Self.size, height: Self.size)
        let accent = NSColor.controlAccentColor
        let white = NSColor.white
        func mark(_ s: String, _ color: NSColor) {
            let text = NSAttributedString(string: s, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold), .foregroundColor: color,
            ])
            let m = text.size()
            text.draw(at: NSPoint(x: box.midX - m.width / 2, y: box.midY - m.height / 2))
        }
        if round {
            let fill = tint ?? accent
            switch status {
            case .done:
                (onAccent ? white : fill).setFill()
                NSBezierPath(ovalIn: box).fill()
                mark("✓", onAccent ? fill : white)
            default:
                let path = NSBezierPath(ovalIn: box.insetBy(dx: 0.75, dy: 0.75))
                path.lineWidth = 1.5
                (onAccent ? white : NSColor.tertiaryLabelColor).setStroke()
                path.stroke()
            }
            if pressed {
                NSColor.labelColor.withAlphaComponent(0.15).setFill()
                NSBezierPath(ovalIn: box).fill()
            }
            return
        }
        switch status {
        case .done:
            (onAccent ? white : accent).setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            mark("✓", onAccent ? accent : white)
        case .cancelled:
            NSColor.tertiaryLabelColor.setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
            mark("–", white)
        default:
            let path = NSBezierPath(roundedRect: box.insetBy(dx: 0.5, dy: 0.5), xRadius: 4, yRadius: 4)
            path.lineWidth = 1
            (onAccent ? white : NSColor.tertiaryLabelColor).setStroke()
            path.stroke()
        }
        if pressed {
            NSColor.labelColor.withAlphaComponent(0.15).setFill()
            NSBezierPath(roundedRect: box, xRadius: 4, yRadius: 4).fill()
        }
    }

    /// Track the click here, so the table neither selects the row nor
    /// starts a drag.
    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        pressed = true
        var inside = true
        window.trackEvents(matching: [.leftMouseDragged, .leftMouseUp], timeout: .infinity, mode: .eventTracking) { e, stop in
            guard let e else { return }
            inside = self.bounds.insetBy(dx: -4, dy: -4).contains(self.convert(e.locationInWindow, from: nil))
            self.pressed = inside
            if e.type == .leftMouseUp {
                stop.pointee = true
            }
        }
        pressed = false
        if inside { onToggle?() }
    }

    // Accessibility: a checkbox named after the task.
    override func isAccessibilityElement() -> Bool { true }
    override func accessibilityRole() -> NSAccessibility.Role? { .checkBox }
    override func accessibilityLabel() -> String? { title }
    override func accessibilityValue() -> Any? {
        switch status {
        case .done: 1
        case .cancelled: 2
        default: 0
        }
    }
    override func accessibilityHelp() -> String? { status.isOpen ? "Mark as Done" : "Mark as Not Done" }
    override func accessibilityPerformPress() -> Bool {
        onToggle?()
        return true
    }
}

// MARK: - Rows

/// A planner cell. `inset` is the room the row leaves at both sides
/// (the Days list keeps 12 pt, like the Rust layout).
@MainActor
class PlannerCell: NSTableCellView {
    var inset: CGFloat = 0 {
        didSet { if inset != oldValue { needsLayout = true } }
    }

    override var isFlipped: Bool { true }
}

/// Draws the selection like the inset table style (a rounded rect in the
/// system's selection colour, grey when the list doesn't have the
/// keyboard), but leaves the layout to the planner.
@MainActor
final class PlannerRowView: NSTableRowView {
    var inset: CGFloat = 0

    override func drawSelection(in dirtyRect: NSRect) {
        guard selectionHighlightStyle != .none else { return }
        let color: NSColor = isEmphasized ? .selectedContentBackgroundColor : .unemphasizedSelectedContentBackgroundColor
        color.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: inset, dy: 0), xRadius: 6, yRadius: 6).fill()
    }
}

// MARK: - Task row

/// A task: checkbox, priority marks, title, and the details at the right
/// (list badge, day, due, ↻, note).
@MainActor
/// What a task or reminder row shows.
struct PlannerCellModel {
    var key: PlannerKey
    var title: String
    var marks: String
    var details: [PlannerDetail]
    /// A Reminders list (dot and name).
    var badge: ReminderList?
    var status: Tasks.Status
    var isOpen: Bool
    var accessibilityLabel: String
    /// From Reminders, not a note: a round box, the list at the far right.
    var fromReminders = false

    init(_ t: PlannerTaskRow) {
        key = t.key
        title = t.title
        marks = t.marks
        details = t.details
        badge = t.badge
        status = t.status
        isOpen = t.isOpen
        accessibilityLabel = t.accessibilityLabel
    }

    init(_ r: PlannerReminderRow) {
        key = r.key
        title = r.title
        marks = r.marks
        details = r.details
        badge = r.list ?? ReminderList(id: r.reminder.listID, title: "Reminders")
        status = r.reminder.completed ? .done : .todo
        isOpen = r.isOpen
        accessibilityLabel = r.accessibilityLabel
        fromReminders = true
    }
}

final class PlannerTaskCell: PlannerCell {
    static let identifier = NSUserInterfaceItemIdentifier("PlannerTask")

    let checkbox = PlannerCheckbox()
    let marks = plannerLabel(PlannerFonts.row, PlannerColors.marks)
    let title = plannerLabel(PlannerFonts.row)
    let badgeDot = PlannerDot()
    let badge = plannerLabel(PlannerFonts.detail, .secondaryLabelColor)
    var details: [NSTextField] = []
    private(set) var row: PlannerCellModel?
    var onToggle: ((PlannerKey) -> Void)?

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        for v in [checkbox, marks, title, badgeDot, badge] as [NSView] { addSubview(v) }
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        checkbox.onToggle = { [weak self] in
            guard let self, let key = row?.key else { return }
            // The box changes at once; the list follows when the note is written.
            checkbox.status = checkbox.status.isOpen ? .done : .todo
            onToggle?(key)
        }
        textField = title
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(_ row: PlannerTaskRow) { configure(PlannerCellModel(row)) }

    func configure(_ row: PlannerReminderRow) { configure(PlannerCellModel(row)) }

    func configure(_ row: PlannerCellModel) {
        self.row = row
        checkbox.status = row.status
        checkbox.title = row.title
        checkbox.round = row.fromReminders
        checkbox.tint = row.fromReminders ? PlannerColors.color(row.badge?.color) : nil
        marks.stringValue = row.marks
        marks.isHidden = row.marks.isEmpty
        badge.stringValue = row.badge?.title ?? ""
        badge.isHidden = row.badge == nil
        badgeDot.isHidden = row.badge == nil
        badgeDot.color = PlannerColors.color(row.badge?.color)
        while details.count < row.details.count {
            let l = plannerLabel(PlannerFonts.detail, .secondaryLabelColor)
            addSubview(l)
            details.append(l)
        }
        for (i, l) in details.enumerated() {
            l.isHidden = i >= row.details.count
            if i < row.details.count { l.stringValue = row.details[i].text }
        }
        setAccessibilityLabel(row.accessibilityLabel)
        updateColors()
        needsLayout = true
    }

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { updateColors() }
    }

    private func updateColors() {
        guard let row else { return }
        let emphasized = backgroundStyle == .emphasized
        let fg: NSColor = emphasized ? PlannerColors.onAccent : row.isOpen ? .labelColor : .secondaryLabelColor
        let detail: NSColor = emphasized ? PlannerColors.onAccentDetail : .secondaryLabelColor
        checkbox.onAccent = emphasized
        marks.textColor = emphasized ? PlannerColors.onAccent : PlannerColors.marks
        var attrs: [NSAttributedString.Key: Any] = [.font: PlannerFonts.row, .foregroundColor: fg]
        if !row.isOpen {
            attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            attrs[.strikethroughColor] = fg
        }
        let ps = NSMutableParagraphStyle()
        ps.lineBreakMode = .byTruncatingTail
        attrs[.paragraphStyle] = ps
        title.attributedStringValue = NSAttributedString(string: row.title, attributes: attrs)
        badge.textColor = detail
        for (i, d) in row.details.enumerated() where i < details.count {
            details[i].textColor = d.late && !emphasized ? PlannerColors.late : detail
        }
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let pad: CGFloat = 8 + inset, gap: CGFloat = 8
        var x = pad
        let s = PlannerCheckbox.size
        checkbox.frame = NSRect(x: x, y: ((h - s) / 2).rounded(), width: s, height: s)
        x += s + gap
        func center(_ v: NSView, _ width: CGFloat, at left: CGFloat) {
            let fh = v.fittingSize.height
            v.frame = NSRect(x: left, y: ((h - fh) / 2).rounded(), width: width, height: fh)
        }
        if !marks.isHidden {
            let w = ceil(marks.fittingSize.width)
            center(marks, w, at: x)
            x += w + 4
        }
        // The details, right to left. A reminder's list sits at the far
        // right, where a task shows its note. Short ones (days, times) keep
        // their width; names (the note, the list) give way first, then the
        // title, down to a little of it — then the names go, then whatever
        // still doesn't fit, from the right.
        struct Part { let view: NSView; let natural: CGFloat; let name: Bool; let lead: CGFloat; var width: CGFloat }
        var parts: [Part] = []
        func addBadge() {
            guard !badge.isHidden else { return }
            let w = ceil(badge.fittingSize.width)
            parts.append(Part(view: badge, natural: min(w, 120), name: true, lead: 4 + 7, width: w))
        }
        if row?.fromReminders == true { addBadge() }
        for (l, d) in zip(details, row?.details ?? []).reversed() where !l.isHidden {
            let w = ceil(l.fittingSize.width)
            parts.append(Part(view: l, natural: d.name ? min(w, 240) : w, name: d.name, lead: 0, width: w))
        }
        if row?.fromReminders != true { addBadge() }

        let right = bounds.width - pad
        let titleWidth = ceil(title.fittingSize.width)
        let titleMin = min(titleWidth, 72)
        let spacing: CGFloat = 6
        func need(_ ps: [Part]) -> CGFloat {
            ps.reduce(0) { $0 + $1.width + $1.lead } + spacing * CGFloat(max(0, ps.count - 1)) + (ps.isEmpty ? 0 : gap)
        }
        let space = right - x
        let names = parts.indices.filter { parts[$0].name }
        let fixed = parts.filter { !$0.name }
        for i in names { parts[i].width = parts[i].natural }
        if !names.isEmpty {
            // What the names may have: all they want if the title fits
            // whole; else down to 64 each; then whatever leaves the title
            // its little; below 40 a name isn't worth showing.
            let named = names.map { parts[$0] }
            let fixedNeed = need(fixed + named.map { var p = $0; p.width = 0; return p })
            let natural = named.reduce(0) { $0 + $1.natural }
            var room = space - fixedNeed - titleWidth
            if room < natural { room = max(room, named.reduce(0) { $0 + min($1.natural, 64) }) }
            room = min(room, space - fixedNeed - titleMin, natural)
            for i in names {
                let share = natural > 0 ? (room * parts[i].natural / natural).rounded(.down) : 0
                parts[i].width = share
            }
            parts.removeAll { $0.name && $0.width < 40 }
        }
        // Too narrow even so: the rightmost go first (the day stays longest).
        while !parts.isEmpty, need(parts) > space - titleMin { parts.removeFirst() }

        for v in [badge, badgeDot] as [NSView] + details { v.frame.size.width = 0 }
        var edge = right
        for (i, p) in parts.enumerated() {
            edge -= (i > 0 ? spacing : 0) + p.width
            center(p.view, p.width, at: edge)
            if p.view === badge {
                edge -= p.lead
                badgeDot.frame = NSRect(x: edge, y: ((h - 7) / 2).rounded(), width: 7, height: 7)
            }
        }
        center(title, max(0, edge - (parts.isEmpty ? 0 : gap) - x), at: x)
    }
}

// MARK: - Headers, events, empty text

/// "Today  Monday, 16 November" / "Overdue".
@MainActor
final class PlannerDayHeaderCell: PlannerCell {
    static let identifier = NSUserInterfaceItemIdentifier("PlannerDayHeader")
    let title = plannerLabel(PlannerFonts.header)
    let subtitle = plannerLabel(PlannerFonts.row, .secondaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        addSubview(title)
        addSubview(subtitle)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    func configure(title t: String, subtitle s: String, isToday: Bool) {
        title.stringValue = t
        title.textColor = isToday ? .controlAccentColor : .labelColor
        subtitle.stringValue = s
        subtitle.isHidden = s.isEmpty
        setAccessibilityLabel(s.isEmpty ? t : "\(t), \(s)")
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // Bottom-aligned, 4 pt above the row's end (like the Rust header).
        let tw = ceil(title.fittingSize.width), th = title.fittingSize.height
        let y = bounds.height - 4 - th
        let pad = 8 + inset
        title.frame = NSRect(x: pad, y: y, width: min(tw, bounds.width - 2 * pad), height: th)
        let sx = title.frame.maxX + 6
        subtitle.frame = NSRect(x: sx, y: y, width: max(0, bounds.width - pad - sx), height: th)
    }
}

/// A note's name above its unplanned tasks.
@MainActor
final class PlannerNoteHeaderCell: PlannerCell {
    static let identifier = NSUserInterfaceItemIdentifier("PlannerNoteHeader")
    let label = plannerLabel(PlannerFonts.noteHeader, .secondaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        addSubview(label)
        textField = label
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        let h = label.fittingSize.height
        label.frame = NSRect(x: 8 + inset, y: bounds.height - 2 - h, width: max(0, bounds.width - 16 - 2 * inset), height: h)
    }
}

/// A calendar event: colour bar, time ("09:30" or "all-day"), title.
@MainActor
final class PlannerEventCell: PlannerCell {
    static let identifier = NSUserInterfaceItemIdentifier("PlannerEvent")
    let bar = NSView()
    let time = plannerLabel(PlannerFonts.event, .secondaryLabelColor)
    let title = plannerLabel(PlannerFonts.event)

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        bar.wantsLayer = true
        bar.layer?.cornerRadius = 1.5
        for v in [bar, time, title] { addSubview(v) }
        textField = title
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    private var color = NSColor.systemGray

    func configure(_ e: CalendarEvent, calendar: Calendar) {
        color = PlannerColors.color(e.color)
        bar.layer?.backgroundColor = color.cgColor
        time.stringValue = e.allDay ? "all-day" : PlannerDates.time(e.start, calendar: calendar)
        title.stringValue = e.title
        setAccessibilityLabel("\(e.title), \(time.stringValue)")
        needsLayout = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        bar.layer?.backgroundColor = color.cgColor
    }

    override func layout() {
        super.layout()
        let h = bounds.height
        let pad = 8 + inset
        bar.frame = NSRect(x: pad, y: ((h - 14) / 2).rounded(), width: 3, height: 14)
        let th = time.fittingSize.height
        let y = ((h - th) / 2).rounded()
        time.frame = NSRect(x: pad + 3 + 8, y: y, width: 44, height: th)
        let tx = time.frame.maxX + 8
        title.frame = NSRect(x: tx, y: y, width: max(0, bounds.width - pad - tx), height: th)
    }
}

/// "Every task has a day." / "No matching tasks".
@MainActor
final class PlannerEmptyCell: PlannerCell {
    static let identifier = NSUserInterfaceItemIdentifier("PlannerEmpty")
    let label = plannerLabel(.style(.callout), .secondaryLabelColor)

    override init(frame: NSRect) {
        super.init(frame: frame)
        identifier = Self.identifier
        addSubview(label)
        textField = label
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    override func layout() {
        super.layout()
        label.frame = NSRect(x: 8 + inset, y: 10, width: max(0, bounds.width - 16 - 2 * inset), height: label.fittingSize.height)
    }
}

// MARK: - Drag image

@MainActor
enum PlannerDragImage {
    /// An elevated capsule with the task's title, at most 320 pt wide.
    static func make(_ title: String, appearance: NSAppearance) -> NSImage {
        let text = NSAttributedString(string: title, attributes: [.font: PlannerFonts.row, .foregroundColor: NSColor.labelColor])
        let margin: CGFloat = 8  // room for the shadow
        let textSize = text.size()
        let width = min(ceil(textSize.width) + 16, 320)
        let height = ceil(textSize.height) + 8
        let size = NSSize(width: width + 2 * margin, height: height + 2 * margin)
        return NSImage(size: size, flipped: false) { _ in
            appearance.performAsCurrentDrawingAppearance {
                let capsule = NSRect(x: margin, y: margin, width: width, height: height)
                let path = NSBezierPath(roundedRect: capsule, xRadius: 6, yRadius: 6)
                NSGraphicsContext.saveGraphicsState()
                let shadow = NSShadow()
                shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
                shadow.shadowBlurRadius = 6
                shadow.shadowOffset = NSSize(width: 0, height: -2)
                shadow.set()
                NSColor.windowBackgroundColor.setFill()
                path.fill()
                NSGraphicsContext.restoreGraphicsState()
                NSColor.separatorColor.setStroke()
                path.lineWidth = 1
                path.stroke()
                let ps = NSMutableParagraphStyle()
                ps.lineBreakMode = .byTruncatingTail
                let clipped = NSAttributedString(string: title, attributes: [
                    .font: PlannerFonts.row, .foregroundColor: NSColor.labelColor, .paragraphStyle: ps,
                ])
                clipped.draw(in: NSRect(x: capsule.minX + 8, y: capsule.minY + 4, width: width - 16, height: ceil(textSize.height)))
            }
            return true
        }
    }
}
#endif
