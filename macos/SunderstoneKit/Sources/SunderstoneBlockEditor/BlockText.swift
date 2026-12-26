// A block's text for TextKit, and back.
//
// Drawn blocks and the one being edited go through the same `TextStack`, so
// going into a block and out of it can't move a line. Line heights are set
// by the layout manager, not by fonts: a line is as high as the style says,
// whatever is in it.

#if canImport(UIKit)
import SunderstoneBlocks
import SunderstoneHighlight
import UIKit

extension NSAttributedString.Key {
    /// `Marks.rawValue` of the text.
    static let blockMarks = NSAttributedString.Key("sunderstone.marks")
    /// `SpanBox`: a link or raw syntax.
    static let blockSpan = NSAttributedString.Key("sunderstone.span")
    /// `UIColor` behind the text, with round corners.
    static let blockFill = NSAttributedString.Key("sunderstone.fill")
    /// `LinkBox`: a tag or an address in plain text.
    static let blockLink = NSAttributedString.Key("sunderstone.link")
}

final class SpanBox: NSObject {
    let span: Span
    init(_ span: Span) { self.span = span }
    override func isEqual(_ object: Any?) -> Bool { (object as? SpanBox)?.span == span }
    override var hash: Int { span.hashValue }
}

enum BlockText {
    /// `colors` false: for measuring only.
    static func make(_ block: NoteBlock, _ style: EditorStyle, colors: Bool = true) -> NSAttributedString {
        let parsed = block.parsed
        return make(parsed.text, parsed.decorations, block.type, style, colors: colors)
    }

    static func make(_ rich: RichText, _ decorations: [Decoration], _ type: BlockType, _ style: EditorStyle, _ align: NSTextAlignment = .natural, colors: Bool = true) -> NSAttributedString {
        let out = NSMutableAttributedString()
        for r in rich.runs { out.append(NSAttributedString(string: r.text, attributes: attributes(r.marks, r.span, type, style, align))) }
        if colors, case .code(let info) = type { highlight(out, info, style, most: 60000) }
        for d in decorations {
            let range = NSRange(d.range)
            guard range.upperBound <= out.length else { continue }
            switch d.kind {
            case .tag: out.addAttributes([.foregroundColor: style.tag, .blockLink: LinkBox(.tag(String((out.string as NSString).substring(with: range).drop { $0 == "#" })))], range: range)
            case .url(let url): out.addAttributes([.foregroundColor: style.accent, .blockLink: LinkBox(.url(url))], range: range)
            case .blockID, .html: out.addAttribute(.foregroundColor, value: style.faint, range: range)
            }
        }
        return out
    }

    /// The colours of a program's text.
    static func highlight(_ out: NSMutableAttributedString, _ info: String, _ style: EditorStyle, most: Int) {
        let lang = info.prefix { !$0.isWhitespace && $0 != "{" }.lowercased()
        guard !lang.isEmpty, out.length > 0, out.length < most else { return }
        let units = Array(out.string.utf16)
        var lines: [Range<Int>] = [], from = 0
        for i in 0...units.count where i == units.count || units[i] == 0x0A {
            lines.append(from..<i)
            from = i + 1
        }
        var state = HighlightState()
        let found = units.withUnsafeBufferPointer { highlightLines(utf16: $0, lines: lines, lang: lang, state: &state) }
        for (line, tokens) in zip(lines, found) {
            for t in tokens {
                guard let color = style.color(t.kind) else { continue }
                out.addAttribute(.foregroundColor, value: color, range: NSRange(location: line.lowerBound + t.range.lowerBound, length: t.range.count))
            }
        }
    }

    static func attributes(_ marks: Marks, _ span: Span?, _ type: BlockType, _ style: EditorStyle, _ align: NSTextAlignment = .natural) -> [NSAttributedString.Key: Any] {
        let t = style.text(type)
        var a: [NSAttributedString.Key: Any] = [
            .font: style.font(size: t.size, weight: marks.contains(.bold) ? (t.weight == .regular ? .semibold : .heavy) : t.weight, italic: marks.contains(.italic), mono: t.mono || marks.contains(.code)),
            .foregroundColor: style.textColor(type),
        ]
        if align != .natural {
            let p = NSMutableParagraphStyle()
            p.alignment = align
            a[.paragraphStyle] = p
        }
        let kept = marks.rawValue
        if kept != 0 { a[.blockMarks] = kept }
        if marks.contains(.strike) { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if case .task(let state) = type, state == "x" || state == "X" { a[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if marks.contains(.code) { a[.blockFill] = style.fill }
        if marks.contains(.highlight) { a[.blockFill] = style.highlight }
        if let span {
            a[.blockSpan] = SpanBox(span)
            switch span {
            case .wiki, .link: a[.foregroundColor] = style.accent
            case .raw: a[.foregroundColor] = style.dim
            }
        }
        return a
    }

    /// The formatted text in TextKit storage.
    static func rich(_ text: NSAttributedString) -> RichText {
        var out = RichText()
        let s = text.string as NSString
        text.enumerateAttributes(in: NSRange(location: 0, length: text.length)) { a, r, _ in
            out.append(Run(s.substring(with: r), Marks(rawValue: a[.blockMarks] as? Int ?? 0), span: (a[.blockSpan] as? SpanBox)?.span))
        }
        return out
    }
}

extension NSRange {
    init(_ r: Range<Int>) { self.init(location: r.lowerBound, length: r.count) }
    var range: Range<Int> { location..<(location + length) }
}

/// A value several threads use.
final class Locked<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func with<T>(_ body: (inout Value) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

/// Lines of one height, with fills behind code and highlights.
final class BlockLayoutManager: NSLayoutManager, NSLayoutManagerDelegate {
    var lineHeight: CGFloat = 24
    /// The font the baseline is set by.
    var font = UIFont.systemFont(ofSize: 15)

    override init() {
        super.init()
        delegate = self
        usesFontLeading = false
    }

    required init?(coder: NSCoder) { fatalError() }

    private var baseline: CGFloat { ((lineHeight - font.ascender + font.descender) / 2 + font.ascender).rounded() }

    func layoutManager(_ manager: NSLayoutManager, shouldSetLineFragmentRect rect: UnsafeMutablePointer<CGRect>, lineFragmentUsedRect used: UnsafeMutablePointer<CGRect>, baselineOffset: UnsafeMutablePointer<CGFloat>, in container: NSTextContainer, forGlyphRange glyphs: NSRange) -> Bool {
        rect.pointee.size.height = lineHeight
        used.pointee.size.height = lineHeight
        baselineOffset.pointee = baseline
        return true
    }

    override func setExtraLineFragmentRect(_ rect: CGRect, usedRect: CGRect, textContainer container: NSTextContainer) {
        var rect = rect, used = usedRect
        rect.size.height = lineHeight
        used.size.height = lineHeight
        super.setExtraLineFragmentRect(rect, usedRect: used, textContainer: container)
    }

    override func drawBackground(forGlyphRange glyphs: NSRange, at origin: CGPoint) {
        super.drawBackground(forGlyphRange: glyphs, at: origin)
        guard let storage = textStorage, storage.length > 0, let container = textContainers.first else { return }
        let chars = characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        storage.enumerateAttribute(.blockFill, in: chars) { value, r, _ in
            guard let color = value as? UIColor else { return }
            color.setFill()
            // Line by line, as far as the text goes and not to the line's end.
            let all = glyphRange(forCharacterRange: r, actualCharacterRange: nil)
            enumerateLineFragments(forGlyphRange: all) { _, used, _, line, _ in
                let rect = self.boundingRect(forGlyphRange: NSIntersectionRange(all, line), in: container).intersection(used)
                guard rect.width > 0 else { return }
                let box = CGRect(x: rect.minX - 2, y: rect.minY + 2, width: rect.width + 4, height: rect.height - 4).offsetBy(dx: origin.x, dy: origin.y)
                UIBezierPath(roundedRect: box, cornerRadius: Corner.mark).fill()
            }
        }
    }
}

/// As wide as the editor says and without an end. A text view would make it
/// as high as itself, and a new line would have no place.
final class BlockTextContainer: NSTextContainer {
    var width: CGFloat = 100 {
        didSet { if width != oldValue { super.size = CGSize(width: width, height: .greatestFiniteMagnitude) } }
    }

    init() { super.init(size: CGSize(width: 100, height: CGFloat.greatestFiniteMagnitude)) }
    required init(coder: NSCoder) { fatalError() }

    override var size: CGSize {
        get { super.size }
        set {}
    }
}

/// TextKit for one block.
final class TextStack {
    let storage = NSTextStorage()
    let manager = BlockLayoutManager()
    let container = BlockTextContainer()

    init() {
        container.lineFragmentPadding = 0
        container.widthTracksTextView = false
        container.heightTracksTextView = false
        manager.addTextContainer(container)
        storage.addLayoutManager(manager)
    }

    func set(_ text: NSAttributedString, _ type: BlockType, _ style: EditorStyle, width: CGFloat) {
        let t = style.text(type)
        manager.lineHeight = t.lineHeight
        manager.font = style.font(size: t.size, weight: t.weight, mono: t.mono)
        container.width = width
        storage.setAttributedString(text)
    }

    /// Height of the text; at least one line.
    var height: CGFloat {
        manager.ensureLayout(for: container)
        return max(manager.usedRect(for: container).maxY, manager.lineHeight)
    }
}

/// Heights of blocks. Each thread uses its own.
final class Measurer {
    let style: EditorStyle
    let images: ImageStore
    private let stack = TextStack()

    init(style: EditorStyle, images: ImageStore) {
        self.style = style
        self.images = images
    }

    /// Height of the whole block, `column` wide at depth 0.
    func height(_ b: NoteBlock, column: CGFloat) -> CGFloat {
        let width = column - CGFloat(b.depth) * style.indentStep
        switch b.type {
        case .rule: return 22
        case .image(let ref): return images.shownSize(ref, width: width).height + 2 * style.padY
        case .table: return TableLayout.of(b, width: width, style).height + 2 * style.padY
        case .embed(let ref): return height(ref, width: width) + 2 * style.padY
        case .frontmatter: return CGFloat(EditorStyle.propertyRows(NoteProperty.read(b.text).count).lines) * style.propertyHeight + 12 + 2 * style.padY
        default: break
        }
        let inset = style.inset(b.type)
        stack.set(BlockText.make(b, style, colors: false), b.type, style, width: max(40, width - inset.left - inset.right))
        return stack.height + inset.top + inset.bottom + 2 * style.padY
    }

    /// A quick guess, close enough for a scroll bar.
    func estimate(_ b: NoteBlock, column: CGFloat) -> CGFloat {
        switch b.type {
        case .rule, .image, .frontmatter: return height(b, column: column)
        case .embed(let ref): return guess(ref, width: column - CGFloat(b.depth) * style.indentStep) + 2 * style.padY
        case .table: return CGFloat(max(1, b.text.utf8.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) })) * (style.lineHeight + style.cellPad.top + style.cellPad.bottom) + 2 * style.padY
        default: break
        }
        let t = style.text(b.type), inset = style.inset(b.type)
        let width = max(40, column - CGFloat(b.depth) * style.indentStep - inset.left - inset.right)
        let perLine = max(8, width / (t.size * (t.mono ? 0.62 : 0.52)))
        var lines: CGFloat = 0
        for l in b.text.utf8.split(separator: 0x0A, omittingEmptySubsequences: false) {
            // Two bytes to a letter in most of what isn't ASCII.
            let wide = l.first(where: { $0 >= 0x80 }) != nil
            lines += max(1, (CGFloat(l.count) * (wide ? 0.56 : 1) / perLine).rounded(.up))
        }
        return lines * t.lineHeight + inset.top + inset.bottom + 2 * style.padY
    }
}
#endif
