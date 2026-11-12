import AppKit

struct Suggestion: Identifiable {
    let id = UUID()
    var title: String
    var subtitle: String?
    var icon: String
    var insertion: String
}

@Observable
final class SuggestionModel {
    var items: [Suggestion] = []
    var selected = 0
    var header: String = ""
}

/// Fuzzy subsequence matcher used by link suggestions, quick switcher and command palette.
enum Fuzzy {
    /// Returns a score (higher is better) or nil if `query` is not a subsequence of `text`.
    static func score(_ query: String, _ text: String) -> Int? {
        if query.isEmpty { return 0 }
        let q = Array(query.lowercased())
        let t = Array(text.lowercased())
        var qi = 0
        var score = 0
        var last = -2
        var firstMatch = -1
        for (ti, ch) in t.enumerated() where qi < q.count {
            if ch == q[qi] {
                if firstMatch < 0 { firstMatch = ti }
                if ti == last + 1 { score += 6 } else { score += 1 }
                if ti == 0 || t[ti - 1] == " " || t[ti - 1] == "/" || t[ti - 1] == "-" || t[ti - 1] == "_" { score += 8 }
                last = ti
                qi += 1
            }
        }
        guard qi == q.count else { return nil }
        if text.lowercased().hasPrefix(query.lowercased()) { score += 25 }
        if text.lowercased() == query.lowercased() { score += 50 }
        score -= max(0, firstMatch)
        score -= t.count / 12
        return score
    }
}

/// Inline autocomplete popup for [[links]], #headings, ^blocks and #tags.
final class SuggestionController {
    weak var controller: EditorController?
    private var panel: NSPanel?
    private var list: SuggestionListNSView?
    private let model = SuggestionModel()
    private var replaceRange = NSRange(location: 0, length: 0)
    private enum Kind { case link, heading, tag }
    private var kind: Kind = .link

    var isVisible: Bool { panel?.isVisible == true }

    func close() {
        guard let p = panel, p.isVisible else { return }
        p.parent?.removeChildWindow(p)
        p.orderOut(nil)
    }

    func update() {
        guard let c = controller, c.editable, let tv = c.textView, tv.selectedRange().length == 0,
              tv.window?.firstResponder === tv, let vault = c.document.vault else { close(); return }
        let loc = tv.selectedRange().location
        let ns = c.nsText
        let lineStart = ns.lineRange(for: NSRange(location: loc, length: 0)).location
        let before = ns.substring(with: NSRange(location: lineStart, length: loc - lineStart))

        if let r = before.range(of: "[[", options: .backwards) {
            let query = String(before[r.upperBound...])
            if !query.contains("]]") && !query.contains("|") {
                let qlen = (query as NSString).length
                replaceRange = NSRange(location: loc - qlen, length: qlen)
                if let hash = query.firstIndex(of: "#") {
                    let note = String(query[..<hash])
                    let hq = String(query[query.index(after: hash)...])
                    let target = note.isEmpty ? c.document.url : vault.resolve(link: note, from: c.document.url)
                    var items: [Suggestion] = []
                    if let target {
                        let headings = target == c.document.url ? c.model.headings.map { ($0.level, $0.text) } : vault.headings(of: target)
                        if hq.hasPrefix("^") {
                            let bq = String(hq.dropFirst())
                            for (id, text) in vault.blocks(of: target, currentText: target == c.document.url ? c.document.text : nil) where Fuzzy.score(bq, id + " " + text) != nil {
                                items.append(Suggestion(title: text, subtitle: "^" + id, icon: "text.alignleft", insertion: note + "#^" + id))
                            }
                        } else {
                            let scored = headings.compactMap { h -> (Int, (Int, String))? in Fuzzy.score(hq, h.1).map { ($0, h) } }
                            for (_, h) in scored.sorted(by: { $0.0 > $1.0 }).prefix(40) {
                                items.append(Suggestion(title: h.1, subtitle: "H\(h.0)", icon: "number", insertion: note + "#" + h.1))
                            }
                        }
                    }
                    kind = .heading
                    show(items, header: note.isEmpty ? "Headings in this note" : "Headings in \(note)")
                } else {
                    kind = .link
                    var items: [Suggestion] = []
                    for m in vault.searchNoteNames(query, limit: 40) {
                        items.append(Suggestion(title: m.title, subtitle: m.subtitle, icon: m.icon, insertion: m.insertion))
                    }
                    if !query.trimmingCharacters(in: .whitespaces).isEmpty && !items.contains(where: { $0.title.lowercased() == query.lowercased() }) {
                        items.append(Suggestion(title: query, subtitle: "Link to a new note", icon: "plus.circle", insertion: query))
                    }
                    show(items, header: "")
                }
                return
            }
        }
        // #tag
        if let hashIdx = before.lastIndex(of: "#") {
            let token = before[before.index(after: hashIdx)...]
            let prev: Character? = hashIdx == before.startIndex ? nil : before[before.index(before: hashIdx)]
            if (prev == nil || prev == " " || prev == "\t") && !token.isEmpty && !token.contains(where: { $0 == " " || $0 == "#" }) {
                let q = String(token)
                let tags = vault.allTags().map { $0.name }.compactMap { t -> (Int, String)? in Fuzzy.score(q, t).map { ($0, t) } }
                    .sorted { $0.0 > $1.0 }.prefix(30)
                guard !tags.isEmpty else { close(); return }
                let qlen = (q as NSString).length
                replaceRange = NSRange(location: loc - qlen, length: qlen)
                kind = .tag
                show(tags.map { Suggestion(title: "#" + $0.1, subtitle: nil, icon: "number", insertion: $0.1) }, header: "")
                return
            }
        }
        close()
    }

    private func show(_ items: [Suggestion], header: String) {
        guard let c = controller, let tv = c.textView, let window = tv.window else { return }
        guard !items.isEmpty else { close(); return }
        model.items = items
        model.selected = 0
        model.header = header
        let rowH = SuggestionListNSView.rowHeight
        let height = CGFloat(min(items.count, SuggestionListNSView.maxRows)) * rowH + (header.isEmpty ? 0 : 24) + 10
        let width: CGFloat = 340
        let caret = tv.firstRect(forCharacterRange: NSRange(location: replaceRange.location, length: 0), actualRange: nil)
        var frame = NSRect(x: caret.minX - 8, y: caret.minY - height - 6, width: width, height: height)
        if let screen = window.screen, frame.minY < screen.visibleFrame.minY {
            frame.origin.y = caret.maxY + 6
        }
        if panel == nil {
            let p = NSPanel(contentRect: frame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            p.isFloatingPanel = true
            p.level = .popUpMenu
            p.hasShadow = true
            p.isOpaque = false
            p.backgroundColor = .clear
            p.hidesOnDeactivate = true
            let container = NSVisualEffectView(frame: NSRect(origin: .zero, size: frame.size))
            container.material = .popover
            container.blendingMode = .behindWindow
            container.state = .active
            container.wantsLayer = true
            container.layer?.cornerRadius = 8
            container.layer?.masksToBounds = true
            let v = SuggestionListNSView(frame: container.bounds)
            v.autoresizingMask = [.width, .height]
            v.onPick = { [weak self] idx in
                self?.model.selected = idx
                _ = self?.accept()
            }
            container.addSubview(v)
            p.contentView = container
            list = v
            panel = p
        }
        refresh()
        panel!.setFrame(frame, display: true)
        if panel!.parent == nil { window.addChildWindow(panel!, ordered: .above) }
        panel!.orderFront(nil)
    }

    private func refresh() {
        list?.update(items: model.items, selected: model.selected, header: model.header)
    }

    func handleKey(_ event: NSEvent) -> Bool {
        switch event.keyCode {
        case 125: // down
            model.selected = min(model.items.count - 1, model.selected + 1); refresh(); return true
        case 126: // up
            model.selected = max(0, model.selected - 1); refresh(); return true
        case 36, 76, 48: // return, enter, tab
            return accept()
        case 53: // escape
            close(); return true
        default:
            return false
        }
    }

    func accept() -> Bool {
        guard let c = controller, isVisible, model.selected < model.items.count else { return false }
        let item = model.items[model.selected]
        let ns = c.nsText
        close()
        switch kind {
        case .link, .heading:
            var insertion = item.insertion
            let after = replaceRange.max
            let hasClose = after + 1 < ns.length + 1 && after + 2 <= ns.length && ns.substring(with: NSRange(location: after, length: 2)) == "]]"
            if !hasClose { insertion += "]]" }
            let caret = replaceRange.location + (item.insertion as NSString).length + 2
            c.replace(replaceRange, with: insertion, select: NSRange(location: caret, length: 0))
        case .tag:
            let s = item.insertion + " "
            c.replace(replaceRange, with: s, select: NSRange(location: replaceRange.location + (s as NSString).length, length: 0))
        }
        return true
    }
}

/// AppKit list used inside the suggestion panel (drawn directly for reliable updates).
final class SuggestionListNSView: NSView {
    static let rowHeight: CGFloat = 34
    static let maxRows = 9
    var onPick: ((Int) -> Void)?
    private var items: [Suggestion] = []
    private var selected = 0
    private var header = ""
    private var first = 0

    override var isFlipped: Bool { true }

    func update(items: [Suggestion], selected: Int, header: String) {
        self.items = items
        self.selected = selected
        self.header = header
        if selected < first { first = selected }
        if selected >= first + SuggestionListNSView.maxRows { first = selected - SuggestionListNSView.maxRows + 1 }
        first = max(0, min(first, max(0, items.count - SuggestionListNSView.maxRows)))
        needsDisplay = true
        displayIfNeeded()
    }

    private var top: CGFloat { header.isEmpty ? 5 : 27 }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.separatorColor.setStroke()
        let border = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: 8, yRadius: 8)
        border.lineWidth = 1
        border.stroke()
        if !header.isEmpty {
            NSAttributedString(string: header, attributes: [.font: NSFont.systemFont(ofSize: 11, weight: .medium), .foregroundColor: NSColor.secondaryLabelColor])
                .draw(at: NSPoint(x: 12, y: 8))
        }
        let rowH = SuggestionListNSView.rowHeight
        for (n, idx) in (first..<min(items.count, first + SuggestionListNSView.maxRows)).enumerated() {
            let item = items[idx]
            let row = NSRect(x: 5, y: top + CGFloat(n) * rowH, width: bounds.width - 10, height: rowH)
            let isSel = idx == selected
            if isSel {
                NSColor.controlAccentColor.setFill()
                NSBezierPath(roundedRect: row, xRadius: 5, yRadius: 5).fill()
            }
            let fg: NSColor = isSel ? .white : .labelColor
            let sub: NSColor = isSel ? NSColor.white.withAlphaComponent(0.8) : .secondaryLabelColor
            let cfg = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular).applying(.init(paletteColors: [isSel ? .white : .secondaryLabelColor]))
            if let img = NSImage(systemSymbolName: item.icon, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) {
                let sz = img.size
                img.draw(in: NSRect(x: row.minX + 10 + (16 - sz.width) / 2, y: row.midY - sz.height / 2, width: sz.width, height: sz.height),
                         from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            }
            let title = NSAttributedString(string: item.title, attributes: [.font: NSFont.systemFont(ofSize: 13), .foregroundColor: fg])
            let textX = row.minX + 36
            let maxW = row.width - 46
            if let subtitle = item.subtitle, !subtitle.isEmpty {
                title.draw(with: NSRect(x: textX, y: row.minY + 3, width: maxW, height: 17), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
                NSAttributedString(string: subtitle, attributes: [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: sub])
                    .draw(with: NSRect(x: textX, y: row.minY + 18, width: maxW, height: 14), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            } else {
                title.draw(with: NSRect(x: textX, y: row.midY - 9, width: maxW, height: 18), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        let p = convert(event.locationInWindow, from: nil)
        let idx = first + Int((p.y - top) / SuggestionListNSView.rowHeight)
        if p.y >= top, idx >= 0, idx < items.count { onPick?(idx) }
    }

    override func scrollWheel(with event: NSEvent) {
        let delta = event.scrollingDeltaY > 0 ? -1 : (event.scrollingDeltaY < 0 ? 1 : 0)
        first = max(0, min(first + delta, max(0, items.count - SuggestionListNSView.maxRows)))
        needsDisplay = true
    }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}
