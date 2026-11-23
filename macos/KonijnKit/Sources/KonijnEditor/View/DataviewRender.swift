#if os(iOS)
// Dataview blocks drawn in place of their source (a port of the Rust
// editor's layout/dataview.rs). The whole output sits on the block's first
// line: text laid out with small TextKit stacks, rules, boxes and
// checkboxes, plus hit areas for links, rows and checkboxes. A click that
// misses them reveals the source.

public import KonijnPlatform
import KonijnMarkdown
import KonijnDataview
import KonijnCore

private let rowPadX: CGFloat = 8
private let rowPadY: CGFloat = 5
private let rowGap: CGFloat = 2
/// Space between the nodes of an output (a header, a table, …).
private let nodeGap: CGFloat = 8
private let checkboxSize: CGFloat = 14

/// What a click in rendered output does.
public enum DataviewHit: Equatable, Sendable {
    case link(LinkTarget.Kind)
    case toggleTask(path: String, line: Int, raw: String)
}

/// Rich text laid out with TextKit, for drawing and link hit testing.
final class RenderedText {
    let storage: NSTextStorage
    let layout = NSLayoutManager()
    let container: NSTextContainer
    let size: CGSize

    init(_ text: NSAttributedString, width: CGFloat?) {
        storage = NSTextStorage(attributedString: text)
        container = NSTextContainer(size: NSSize(width: width ?? .greatestFiniteMagnitude, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        size = CGSize(width: ceil(used.width), height: ceil(used.height))
    }

    var isEmpty: Bool { storage.length == 0 }

    func draw(at origin: NSPoint) {
        guard storage.length > 0 else { return }
        let all = layout.glyphRange(for: container)
        storage.enumerateAttribute(.konijnPill, in: NSRange(location: 0, length: storage.length)) { value, r, _ in
            guard let color = value as? NSColor else { return }
            let g = layout.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            layout.enumerateEnclosingRects(forGlyphRange: g, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                let inset = (rect.height * 0.14).rounded()
                color.setFill()
                NSBezierPath(roundedRect: NSRect(x: origin.x + rect.minX - 1, y: origin.y + rect.minY + inset, width: rect.width + 2, height: rect.height - 2 * inset), xRadius: 4, yRadius: 4).fill()
            }
        }
        layout.drawBackground(forGlyphRange: all, at: origin)
        layout.drawGlyphs(forGlyphRange: all, at: origin)
    }

    /// Link rectangles (in this text's coordinates) and their targets.
    func links() -> [(NSRect, LinkTarget.Kind)] {
        var out: [(NSRect, LinkTarget.Kind)] = []
        storage.enumerateAttribute(.konijnLink, in: NSRange(location: 0, length: storage.length)) { value, r, _ in
            guard let t = value as? LinkTarget else { return }
            let g = layout.glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            layout.enumerateEnclosingRects(forGlyphRange: g, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: container) { rect, _ in
                out.append((rect, t.kind))
            }
        }
        return out
    }

    var firstLink: LinkTarget.Kind? { links().first?.1 }
}

/// A rendered output: what to draw and where clicks go, relative to the
/// top-left of the block's first line.
@MainActor
public final class DataviewRender: @unchecked Sendable {
    enum Item {
        case text(RenderedText, NSPoint)
        case rect(NSRect, NSColor, radius: CGFloat)
        case stroke(NSRect, NSColor, radius: CGFloat)
        case checkbox(NSRect, checked: Bool)
        case dot(NSPoint, NSColor)
    }

    var items: [Item] = []
    var hits: [(NSRect, DataviewHit, Bool)] = []
    public private(set) var height: CGFloat = 0

    let st: EditorStyle
    let width: CGFloat
    let reading: Bool
    let dark: Bool
    let resolver: (any LinkResolver)?
    let today: LocalDate

    init(output: Dataview.Output?, language: Dataview.Language, width: CGFloat, style: EditorStyle, reading: Bool, dark: Bool,
         resolver: (any LinkResolver)?, today: LocalDate) {
        self.st = style
        self.width = max(width, 80)
        self.reading = reading
        self.dark = dark
        self.resolver = resolver
        self.today = today
        var y: CGFloat = 0
        for node in output?.nodes ?? [] {
            // A node that shows nothing leaves no gap.
            let h = layoutNode(node, y)
            if h > 0 { y += h + nodeGap }
        }
        height = max(y - nodeGap, 0)
        if height <= 0, !reading {
            // Nothing to show (yet): a quiet label keeps the block in reach.
            let label = NSAttributedString(string: language.fence, attributes: [.font: st.footnoteFont, .foregroundColor: EditorColors.muted])
            items.append(.text(RenderedText(label, width: nil), NSPoint(x: 0, y: 2)))
            height = st.footnoteLineHeight + 4
        }
    }

    // MARK: Drawing and clicks

    func draw(at origin: NSPoint) {
        for item in items {
            switch item {
            case let .text(t, p): t.draw(at: NSPoint(x: origin.x + p.x, y: origin.y + p.y))
            case let .rect(r, c, radius):
                c.setFill()
                NSBezierPath(roundedRect: r.offsetBy(dx: origin.x, dy: origin.y), xRadius: radius, yRadius: radius).fill()
            case let .stroke(r, c, radius):
                c.setStroke()
                let p = NSBezierPath(roundedRect: r.offsetBy(dx: origin.x, dy: origin.y).insetBy(dx: 0.5, dy: 0.5), xRadius: radius, yRadius: radius)
                p.lineWidth = 1
                p.stroke()
            case let .checkbox(r, checked):
                EditorLayoutManager.drawCheckbox(r.offsetBy(dx: origin.x, dy: origin.y), checked: checked)
            case let .dot(p, c):
                c.setFill()
                NSBezierPath(ovalIn: NSRect(x: origin.x + p.x - 2.8, y: origin.y + p.y - 2.8, width: 5.6, height: 5.6)).fill()
            }
        }
    }

    /// The table row under `p` (rows highlight under the pointer).
    public func row(at p: NSPoint) -> NSRect? {
        hits.first { $0.2 && $0.0.contains(p) }?.0
    }

    /// What a click at `p` (relative to the block's top-left) does; links and
    /// checkboxes before whole rows.
    public func hit(at p: NSPoint) -> DataviewHit? {
        hits.first { $0.0.contains(p) && !$0.2 }?.1 ?? hits.first { $0.0.contains(p) }?.1
    }

    // MARK: Rich text

    var bodyAttributes: [NSAttributedString.Key: Any] {
        [.font: st.bodyFont, .foregroundColor: EditorColors.text, .paragraphStyle: para(st.lineHeight)]
    }

    var quietAttributes: [NSAttributedString.Key: Any] {
        [.font: st.footnoteFont, .foregroundColor: EditorColors.faint, .paragraphStyle: para(st.footnoteLineHeight)]
    }

    func para(_ lh: CGFloat, align: NSTextAlignment = .natural) -> NSParagraphStyle {
        let ps = NSMutableParagraphStyle()
        ps.minimumLineHeight = lh
        ps.maximumLineHeight = lh
        ps.alignment = align
        return ps
    }

    /// Rich text as the editor shows inline Markdown; lines of only quiet
    /// parts are footnote-sized.
    func rich(_ r: Dataview.Rich, base: [NSAttributedString.Key: Any], width: CGFloat?, align: NSTextAlignment = .natural) -> RenderedText {
        let out = NSMutableAttributedString()
        for (i, parts) in r.visualLines.enumerated() {
            if i > 0 { out.append(NSAttributedString(string: "\n", attributes: base)) }
            let allQuiet = parts.allSatisfy(\.quiet)
            var lineBase = allQuiet ? quietAttributes : base
            if align != .natural, let lh = (lineBase[.paragraphStyle] as? NSParagraphStyle)?.minimumLineHeight {
                lineBase[.paragraphStyle] = para(lh, align: align)
            }
            for part in parts { out.append(inline(part, base: lineBase)) }
        }
        return RenderedText(out, width: width)
    }

    /// One part's Markdown, styled and with hidden marks dropped.
    func inline(_ part: Dataview.Part, base: [NSAttributedString.Key: Any]) -> NSAttributedString {
        let s = displayed(part.md, base: base)
        let m = NSMutableAttributedString(attributedString: s)
        let all = NSRange(location: 0, length: m.length)
        let font = (base[.font] as? NSFont) ?? st.bodyFont
        if part.bold { m.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .boldFontMask), range: all) }
        if part.italic { m.addAttribute(.font, value: NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask), range: all) }
        if part.strike { m.addAttribute(.strikethroughStyle, value: NSUnderlineStyle.single.rawValue, range: all) }
        if part.mark { m.addAttribute(.backgroundColor, value: EditorColors.highlight(dark: dark), range: all) }
        if part.code {
            m.addAttribute(.font, value: NSFont.monospacedSystemFont(ofSize: font.pointSize * 12 / 13, weight: .regular), range: all)
            m.addAttribute(.konijnPill, value: EditorColors.codeBackground, range: all)
        }
        if part.quiet {
            // Quiet all through: tags and links too, without pills.
            m.addAttribute(.foregroundColor, value: EditorColors.faint, range: all)
            if !part.code { m.removeAttribute(.konijnPill, range: all) }
        }
        return m
    }

    /// Inline Markdown styled by the editor's own rules (nothing revealed),
    /// then flattened: hidden marks dropped, replacements written out.
    func displayed(_ md: String, base: [NSAttributedString.Key: Any], taskLine: Bool = false) -> NSAttributedString {
        let ns = md as NSString
        let doc = Markdown.parse(ns)
        let styled = NSMutableAttributedString(string: md, attributes: base)
        let input = StyleInput(text: ns, doc: doc, selection: nil, style: st, dark: dark, resolver: resolver, folded: [], today: today, width: width)
        let styler = Styler(input)
        if let line = doc.lines.first {
            styler.inlines(line, within: line.range, styled)
            if taskLine { styler.taskFields(line, styled) }
        }
        let out = NSMutableAttributedString()
        styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attrs, r, _ in
            if attrs[.konijnHidden] != nil { return }
            if let rep = attrs[.konijnReplace] as? Replacement {
                var full = NSRange()
                _ = styled.attribute(.konijnReplace, at: r.location, longestEffectiveRange: &full, in: NSRange(location: 0, length: styled.length))
                guard full.location == r.location, case let .text(t) = rep.content else { return }
                out.append(t)
                return
            }
            var a = attrs
            a[.konijnLine] = nil
            a[.konijnRevealed] = nil
            out.append(NSAttributedString(string: ns.substring(with: r), attributes: a))
        }
        return out
    }

    // MARK: Nodes

    func layoutNode(_ node: Dataview.Node, _ y: CGFloat) -> CGFloat {
        switch node {
        case let .table(headers, rows):
            return table(headers, rows, y)
        case let .list(items, ordered):
            var cursor = y
            list(items, level: 0, ordered: ordered, &cursor)
            return cursor - y
        case let .tasks(groups):
            var cursor = y
            for (gi, g) in groups.enumerated() {
                if let title = g.title {
                    if gi > 0 { cursor += 4 }
                    var b = bodyAttributes
                    b[.font] = NSFont.systemFont(ofSize: st.bodySize, weight: .bold)
                    let t = rich(title, base: b, width: width)
                    place(t, 0, cursor)
                    cursor += t.size.height + 2
                }
                for item in g.items { task(item, level: 0, &cursor) }
            }
            return cursor - y
        case let .header(level, text):
            var b = bodyAttributes
            b[.font] = st.headingFont(level)
            b[.paragraphStyle] = para(st.headingLineHeight(level))
            if level >= 6 { b[.foregroundColor] = EditorColors.faint }
            let t = rich(text, base: b, width: width)
            place(t, 0, y)
            return t.size.height
        case let .paragraph(text):
            let t = rich(text, base: bodyAttributes, width: width)
            place(t, 0, y)
            return t.size.height
        case let .error(message):
            let pad: CGFloat = 8
            let a: [NSAttributedString.Key: Any] = [.font: st.calloutFont, .foregroundColor: EditorColors.red, .paragraphStyle: para(st.calloutLineHeight)]
            let t = RenderedText(NSAttributedString(string: message, attributes: a), width: width - pad * 2)
            let h = t.size.height + pad * 2
            items.append(.rect(NSRect(x: 0, y: y, width: width, height: h), EditorColors.red.withAlphaComponent(dark ? 0.14 : 0.08), radius: 6))
            items.append(.text(t, NSPoint(x: pad, y: y + pad)))
            return h
        case .empty:
            if reading { return 0 }
            let t = RenderedText(NSAttributedString(string: "No results", attributes: [.font: st.footnoteFont, .foregroundColor: EditorColors.muted]), width: nil)
            items.append(.text(t, NSPoint(x: 0, y: y + 2)))
            return st.footnoteLineHeight + 4
        }
    }

    /// Place a text and record its links.
    func place(_ t: RenderedText, _ x: CGFloat, _ y: CGFloat) {
        items.append(.text(t, NSPoint(x: x, y: y)))
        for (r, kind) in t.links() {
            hits.append((r.offsetBy(dx: x, dy: y), .link(kind), false))
        }
    }

    func table(_ headers: [Dataview.Rich], _ rows: [[Dataview.Rich]], _ y: CGFloat) -> CGFloat {
        let cols = max(rows.map(\.count).max() ?? 0, headers.count, 1)
        // A list with a detail on the right reads without a header row.
        let quietLast = cols >= 2
        let showHeader = cols >= 3 && headers.contains { !$0.isBlank }
        let quiet: [NSAttributedString.Key: Any] = [.font: st.calloutFont, .foregroundColor: EditorColors.faint, .paragraphStyle: para(st.calloutLineHeight)]
        func base(_ c: Int) -> [NSAttributedString.Key: Any] { quietLast && c == cols - 1 ? quiet : bodyAttributes }
        let rows = rows.map { r in r.enumerated().map { c, cell in quietLast && c == cols - 1 ? cell.map { var p = $0; p.quiet = true; return p } : cell } }
        let headerBase = quietAttributes
        // Natural widths, unwrapped.
        var natural = [CGFloat](repeating: 24, count: cols)
        for r in rows {
            for c in 0..<cols {
                let t = rich(c < r.count ? r[c] : [], base: base(c), width: nil)
                natural[c] = max(natural[c], t.size.width + rowPadX * 2)
            }
        }
        if showHeader {
            for (c, h) in headers.prefix(cols).enumerated() {
                natural[c] = max(natural[c], rich(h, base: headerBase, width: nil).size.width + rowPadX * 2)
            }
        }
        // Fill the column: the first column takes what is left, or gives up
        // what is missing first, down to a third of the width.
        var widths = natural
        let total = widths.reduce(0, +)
        if total < width {
            widths[0] += width - total
        } else if total > width {
            var excess = total - width
            let floor = max(width / 3, 80)
            let give = min(max(widths[0] - floor, 0), excess)
            widths[0] -= give
            excess -= give
            if excess > 0 {
                let minW: CGFloat = 56
                let shrinkable = widths.dropFirst().map { max($0 - minW, 0) }.reduce(0, +)
                if shrinkable > 0 {
                    for i in 1..<widths.count {
                        let share = max(widths[i] - minW, 0) / shrinkable
                        widths[i] = max(widths[i] - excess * share, minW)
                    }
                }
            }
        }
        var colX: [CGFloat] = []
        var acc: CGFloat = 0
        for w in widths {
            colX.append(acc)
            acc += w
        }
        let tableW = min(acc, width)
        var cursor = y
        if showHeader {
            var hMax: CGFloat = 0
            for c in 0..<cols {
                let right = quietLast && c == cols - 1
                let t = rich(c < headers.count ? headers[c] : [], base: headerBase, width: widths[c] - rowPadX * 2, align: right ? .right : .natural)
                place(t, colX[c] + rowPadX, cursor + 2)
                hMax = max(hMax, t.size.height)
            }
            cursor += hMax + 6
            items.append(.rect(NSRect(x: 0, y: cursor - 2, width: tableW, height: 1), EditorColors.border, radius: 0))
            cursor += rowGap
        }
        for (ri, row) in rows.enumerated() {
            let texts = (0..<cols).map { c in
                rich(c < row.count ? row[c] : [], base: base(c), width: max(widths[c] - rowPadX * 2, 20), align: quietLast && c == cols - 1 ? .right : .natural)
            }
            let contentH = max(texts.map(\.size.height).max() ?? 0, st.lineHeight)
            let rowH = contentH + rowPadY * 2
            for (c, t) in texts.enumerated() {
                // Cells shorter than the row sit in its middle.
                let top = cursor + rowPadY + ((contentH - t.size.height) / 2).rounded()
                place(t, colX[c] + rowPadX, top)
            }
            // The whole row opens the note its first cell links to.
            if let action = texts.first?.firstLink ?? texts.lazy.compactMap(\.firstLink).first {
                hits.append((NSRect(x: 0, y: cursor, width: tableW, height: rowH), .link(action), true))
            }
            cursor += rowH
            if ri + 1 < rows.count { cursor += rowGap }
        }
        return cursor - y
    }

    func list(_ items: [Dataview.Item], level: Int, ordered: Bool, _ cursor: inout CGFloat) {
        let lh = st.lineHeight
        for (i, item) in items.enumerated() {
            let gx = EditorStyle.indent * CGFloat(level)
            let x = gx + EditorStyle.indent
            if !item.text.isBlank {
                if ordered {
                    let n = NSAttributedString(string: "\(i + 1).", attributes: [.font: st.bodyFont, .foregroundColor: EditorColors.faint, .paragraphStyle: para(lh)])
                    let t = RenderedText(n, width: nil)
                    self.items.append(.text(t, NSPoint(x: x - t.size.width - 7, y: cursor)))
                } else {
                    self.items.append(.dot(NSPoint(x: gx + EditorStyle.indent / 2 - 2, y: cursor + lh / 2), EditorColors.faint))
                }
                let t = rich(item.text, base: bodyAttributes, width: max(width - x, 40))
                place(t, x, cursor)
                cursor += max(t.size.height, lh)
            }
            list(item.children, level: level + 1, ordered: false, &cursor)
        }
    }

    func task(_ item: Dataview.TaskItem, level: Int, _ cursor: inout CGFloat) {
        let lh = st.lineHeight
        let gx = EditorStyle.indent * CGFloat(level)
        let x = gx + EditorStyle.indent
        if let status = item.status {
            let box = NSRect(x: gx + (EditorStyle.indent - checkboxSize) / 2 - 2, y: cursor + (lh - checkboxSize) / 2, width: checkboxSize, height: checkboxSize)
            items.append(.checkbox(box, checked: status != " "))
            hits.append((box.insetBy(dx: -3, dy: -3), .toggleTask(path: item.path, line: item.line, raw: item.raw), false))
        } else {
            items.append(.dot(NSPoint(x: gx + EditorStyle.indent / 2 - 2, y: cursor + lh / 2), EditorColors.faint))
        }
        var base = bodyAttributes
        if item.isChecked {
            base[.foregroundColor] = EditorColors.faint
            base[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
        }
        // The text as the editor shows a task: its Tasks fields quiet.
        let line = "- [\(item.status ?? " ")] \(item.text)"
        let full = displayed(line, base: base, taskLine: item.status != nil)
        let prefix = ("- [\(item.status ?? " ")] " as NSString).length
        let shown = full.length >= prefix && full.string.hasPrefix("- [") ? full.attributedSubstring(from: NSRange(location: prefix, length: full.length - prefix)) : full
        let t = RenderedText(shown, width: max(width - x, 40))
        place(t, x, cursor)
        cursor += max(t.size.height, lh)
        for child in item.children { task(child, level: level + 1, &cursor) }
    }
}
#endif
