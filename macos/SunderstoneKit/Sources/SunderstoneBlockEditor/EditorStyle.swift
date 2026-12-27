// Sizes and colours of the editor (docs/tz-v1.md, sections 6 and 7).

#if canImport(UIKit)
import SunderstoneBlocks
import SunderstoneHighlight
public import UIKit

/// The corners there are. All of them are the continuous ones: a bezier path
/// of a rounded rectangle has them itself, a layer has to be told.
public enum Corner {
    /// The page's panel, a card in a grid.
    public static let host: CGFloat = 10
    /// What floats, and the one filled button.
    public static let floating: CGFloat = 9
    public static let palette: CGFloat = 12
    /// A callout, code, a file, a table.
    public static let block: CGFloat = 8
    /// Rows, buttons, tabs, fields.
    public static let control: CGFloat = 7
    /// An item of a small menu.
    public static let item: CGFloat = 6
    public static let key: CGFloat = 5
    /// Inside a text: a checkbox, code, a place found, a picture.
    public static let mark: CGFloat = 4
}

extension CALayer {
    public func round(_ r: CGFloat) {
        cornerRadius = r
        cornerCurve = .continuous
    }

    /// The look of the small things that float: menus, messages. The colour
    /// of the edge is the theme's `line`.
    public func float() {
        round(Corner.floating)
        shadowOpacity = 0.22
        shadowRadius = 14
        shadowOffset = CGSize(width: 0, height: 5)
        borderWidth = 0.5
    }
}

public struct EditorStyle: Sendable {
    public let theme: Theme
    /// Every style made has its own: views compare it to know a new look.
    let serial: Int
    private static let made = Locked(0)

    /// Under a page and its lists; behind it, where the folders are; under
    /// what floats.
    public let host, background, floating: UIColor
    public let text, headings, dim, faint, accent, selection, fill, line, highlight: UIColor
    /// The picked row; a row under the pointer.
    public let row, over: UIColor
    /// The picked row of a panel: the panel is lighter than the page.
    public let picked: UIColor
    /// As icons have them, and as text does: darker on a light page.
    private let facets, inks: [UIColor]

    public let bodySize: CGFloat
    public let lineHeight: CGFloat
    public let codeSize: CGFloat
    public let codeLineHeight: CGFloat
    public let columnWidth: CGFloat
    /// How much larger than usual everything beside the text is: as much as
    /// the text, when the user has linked the sizes, or 1.
    public let scale: CGFloat
    public let indentStep: CGFloat
    /// From an item's edge to its text.
    public let markerWidth: CGFloat
    /// Around a block's text; the fill of a selected block covers it.
    public let padX: CGFloat = 7
    public let padY: CGFloat = 1
    public let topMargin: CGFloat
    /// Inside a cell of a table.
    let cellPad: UIEdgeInsets

    /// `zoom`: of the text; `phone`: a little larger, as phones have it;
    /// `linked`: all other sizes follow that of the text.
    public init(theme: Theme = .standard, zoom: CGFloat = 1, phone: Bool = false, linked: Bool = false) {
        self.theme = theme
        serial = Self.made.with { $0 += 1; return $0 }
        let l = Shades(theme.light, dark: false), d = Shades(theme.dark, dark: true)
        func color(_ k: KeyPath<Shades, UIColor>) -> UIColor {
            let l = l[keyPath: k], d = d[keyPath: k]
            return UIColor { $0.userInterfaceStyle == .dark ? d : l }
        }
        host = color(\.host)
        background = color(\.background)
        floating = color(\.floating)
        text = color(\.text)
        headings = color(\.headings)
        dim = color(\.dim)
        faint = color(\.faint)
        accent = color(\.accent)
        selection = color(\.selection)
        fill = color(\.fill)
        line = color(\.line)
        highlight = color(\.highlight)
        row = color(\.row)
        over = color(\.over)
        picked = color(\.picked)
        let black = RGB(theme.light.text) ?? RGB(r: 0, g: 0, b: 0)
        let given = zip(theme.light.facets ?? [], theme.dark.facets ?? []).compactMap { l, d in RGB(l).flatMap { l in RGB(d).map { (l, $0) } } }
        func both(_ l: RGB, _ d: RGB) -> UIColor {
            let l = l.color, d = d.color
            return UIColor { $0.userInterfaceStyle == .dark ? d : l }
        }
        facets = given.map(both)
        inks = given.map { both($0.mixed(black, 0.25), $1) }
        bodySize = ((theme.size + (phone ? 1 : 0)) * zoom * 2).rounded() / 2
        lineHeight = (bodySize * theme.lineHeight).rounded()
        codeSize = ((bodySize - 2) * 2).rounded() / 2
        codeLineHeight = (codeSize * 1.54).rounded()
        let scale = linked ? bodySize / (Theme.standard.size + (phone ? 1 : 0)) : 1
        self.scale = scale
        func scaled(_ v: CGFloat) -> CGFloat { Self.scaled(v, scale) }
        columnWidth = (theme.columnWidth * (linked ? scale : max(1, zoom))).rounded()
        indentStep = scaled(26)
        markerWidth = scaled(26)
        cellPad = UIEdgeInsets(top: scaled(6), left: scaled(10), bottom: scaled(6), right: scaled(10))
        topMargin = phone ? 20 : 40
    }

    /// A size of the usual text, to halves of a point.
    public func scaled(_ v: CGFloat) -> CGFloat { Self.scaled(v, scale) }
    private static func scaled(_ v: CGFloat, _ by: CGFloat) -> CGFloat { by == 1 ? v : (v * by * 2).rounded() / 2 }

    /// For views that have none yet.
    static let plain = EditorStyle()

    /// Slightly larger, for a phone.
    public static var phone: EditorStyle { EditorStyle(phone: true) }

    // MARK: Colours with a place of their own

    /// nil: the theme is of one colour.
    public func color(_ f: Facet) -> UIColor? { facets.count == Facet.allCases.count ? facets[f.rawValue] : nil }
    private func ink(_ f: Facet) -> UIColor? { inks.count == Facet.allCases.count ? inks[f.rawValue] : nil }

    /// Of the `n`-th folder: down the folders the colours go round the icon.
    public func folder(_ n: Int) -> UIColor? { color(Facet.allCases[n % Facet.allCases.count]) }

    var tag: UIColor { ink(.pink) ?? accent }

    /// What went wrong. A theme of one colour has none for it, and takes the
    /// standard one's: it has to be seen for what it is.
    public var error: UIColor { ink(.coral) ?? Self.plain.ink(.coral)! }

    /// By what a callout is for, in Obsidian's words.
    func callout(_ kind: String) -> (title: UIColor, fill: UIColor) {
        let f: Facet = switch kind {
        case "tip", "hint", "important": .pink
        case "question", "help", "faq", "example", "success", "check", "done": .violet
        case "warning", "caution", "attention": .amber
        case "danger", "error", "bug", "failure", "fail", "missing": .coral
        case "quote", "cite": .orange
        default: .indigo
        }
        guard let c = color(f), let ink = ink(f) else { return (accent, fill) }
        return (ink, UIColor { c.resolvedColor(with: $0).withAlphaComponent($0.userInterfaceStyle == .dark ? 0.13 : 0.08) })
    }

    // MARK: Fonts

    private struct FontKey: Hashable { var family: String, size: CGFloat, weight: CGFloat, italic: Bool }
    private static let fonts = Locked<[FontKey: UIFont]>([:])

    public func font(size: CGFloat, weight: UIFont.Weight, italic: Bool = false, mono: Bool = false) -> UIFont {
        // Letters of a monospaced font look larger than others.
        let size = mono && size >= 15 ? size - 1.5 : size
        let key = FontKey(family: mono ? theme.codeFont : theme.font, size: size, weight: weight.rawValue, italic: italic)
        if let f = Self.fonts.with({ $0[key] }) { return f }
        var f = Self.make(key.family, size, weight)
        if italic, let d = f.fontDescriptor.withSymbolicTraits(f.fontDescriptor.symbolicTraits.union(.traitItalic)) { f = UIFont(descriptor: d, size: 0) }
        Self.fonts.with { $0[key] = f }
        return f
    }

    private static func make(_ family: String, _ size: CGFloat, _ weight: UIFont.Weight) -> UIFont {
        let system = UIFont.systemFont(ofSize: size, weight: weight)
        func design(_ d: UIFontDescriptor.SystemDesign) -> UIFont { system.fontDescriptor.withDesign(d).map { UIFont(descriptor: $0, size: size) } ?? system }
        switch family {
        case "", "system": return system
        case "serif": return design(.serif)
        case "rounded": return design(.rounded)
        case "mono": return UIFont.monospacedSystemFont(ofSize: size, weight: weight)
        default:
            guard UIFont.familyNames.contains(family) else { return system }
            return UIFont(descriptor: UIFontDescriptor(fontAttributes: [.family: family, .traits: [UIFontDescriptor.TraitKey.weight: weight]]), size: size)
        }
    }

    /// Small numbers that change in place: pages, the time.
    var digits: UIFont { .monospacedDigitSystemFont(ofSize: max(11, scaled(12)), weight: .regular) }

    /// The note's name, for what shows one outside the editor.
    public var titleFont: UIFont { font(size: text(.title).size, weight: .bold) }
    public var titleColor: UIColor { headings }

    /// The card of an embedded note or file; a line of the properties.
    var cardHeight: CGFloat { lineHeight + smallLine + scaled(22) }
    var smallLine: CGFloat { (bodySize * 1.35).rounded() }
    var propertyHeight: CGFloat { (bodySize * 1.75).rounded() }

    /// A long list of properties shows its first ones and how many more
    /// there are; all of them are in the panel on the right.
    static func propertyRows(_ count: Int) -> (shown: Int, lines: Int) { count <= 5 ? (count, max(1, count)) : (4, 5) }

    // MARK: Per block

    struct Text {
        var size: CGFloat
        var weight: UIFont.Weight
        var mono = false
        var lineHeight: CGFloat
    }

    func text(_ type: BlockType) -> Text {
        switch type {
        case .title: Text(size: (bodySize * 2).rounded(), weight: .bold, lineHeight: (bodySize * 2 * 1.26).rounded())
        case .heading(1): Text(size: (bodySize * 1.6).rounded(), weight: .bold, lineHeight: (bodySize * 1.6 * 1.34).rounded())
        case .heading(2): Text(size: (bodySize * 1.2).rounded(), weight: .semibold, lineHeight: max(lineHeight, (bodySize * 1.2 * 1.44).rounded()))
        case .heading(3): Text(size: bodySize + 1, weight: .semibold, lineHeight: lineHeight)
        case .heading: Text(size: bodySize, weight: .semibold, lineHeight: lineHeight)
        case .code, .math, .comment, .frontmatter, .other: Text(size: codeSize, weight: .regular, mono: true, lineHeight: codeLineHeight)
        default: Text(size: bodySize, weight: .regular, lineHeight: lineHeight)
        }
    }

    func textColor(_ type: BlockType) -> UIColor {
        switch type {
        case .title, .heading: headings
        case .comment, .frontmatter, .other: dim
        case .task(let state) where state != " ": dim
        default: text
        }
    }

    /// Colours of code; nil: the text's own.
    func color(_ kind: TokenKind) -> UIColor? {
        switch kind {
        case .keyword, .tag: Self.pair(0xD98AC9, 0xA3358F)
        case .string: Self.pair(0x9CC58B, 0x3D7A2A)
        case .number, .constant: Self.pair(0xD9A772, 0xA05A12)
        case .type: Self.pair(0x7CC4C0, 0x1D7F7A)
        case .function: Self.pair(0x7FB2E5, 0x2A66AE)
        case .attribute, .property: Self.pair(0xC3B07A, 0x7A6413)
        case .comment: faint
        case .operator, .punctuation: dim
        }
    }

    private static let pairs = Locked<[UInt64: UIColor]>([:])
    private static func pair(_ dark: UInt32, _ light: UInt32) -> UIColor {
        pairs.with { all in
            let key = UInt64(dark) << 32 | UInt64(light)
            if let c = all[key] { return c }
            func rgb(_ v: UInt32) -> UIColor { UIColor(red: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255, blue: CGFloat(v & 255) / 255, alpha: 1) }
            let d = rgb(dark), l = rgb(light)
            let c = UIColor { $0.userInterfaceStyle == .dark ? d : l }
            all[key] = c
            return c
        }
    }

    /// From the block's content edge to its text.
    func inset(_ type: BlockType) -> UIEdgeInsets {
        switch type {
        case .bullet, .ordered, .task: UIEdgeInsets(top: 0, left: markerWidth, bottom: 0, right: 0)
        case .quote: UIEdgeInsets(top: 0, left: boxSide, bottom: 0, right: 0)
        case .callout: UIEdgeInsets(top: calloutHead - boxTop, left: boxSide, bottom: boxTop, right: boxSide)
        case .code, .math, .frontmatter: UIEdgeInsets(top: boxTop, left: boxSide, bottom: boxTop, right: boxSide)
        default: .zero
        }
    }

    /// Between a filled block's edge and its text.
    var boxSide: CGFloat { scaled(14) }
    var boxTop: CGFloat { scaled(10) }

    /// A callout's title with the space around it: all of a folded one.
    var calloutHead: CGFloat { lineHeight + 2 * boxTop }

    /// Empty space over a block. Folded headings stand closer together: they
    /// are a list of what is in the note.
    func space(above type: BlockType, after previous: BlockType?, listed: Bool = false) -> CGFloat { previous.map { scaled(Self.space(type, $0, listed)) } ?? 0 }

    private static func space(_ type: BlockType, _ previous: BlockType, _ listed: Bool) -> CGFloat {
        if previous == .title { return 14 }
        if listed, case .heading(let above) = previous, case .heading(let level) = type, level >= above { return level == 1 ? 14 : 10 }
        switch type {
        case .heading(1): return 30
        case .heading(2): return 26
        case .heading: return 20
        default: break
        }
        if case .heading = previous { return 8 }
        return type.isList && previous.isList ? 2 : 10
    }
}
#endif
