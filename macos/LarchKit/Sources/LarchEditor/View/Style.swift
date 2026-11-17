#if os(macOS)
// Typography, colours and geometry of the editor (docs/spec-editor.md §2.2–2.4).
// Sizes scale with the text zoom; fixed paddings and indents do not.

public import AppKit

/// The text zoom steps of View ▸ Zoom In / Out.
public let textScaleSteps: [Double] = [0.75, 0.85, 0.92, 1.0, 1.1, 1.2, 1.35, 1.5, 1.75]

public struct EditorStyle: Sendable {
    public var scale: CGFloat
    /// Where the inline title sits, from the top of the text view (below
    /// any toolbar inset).
    public var titleTop: CGFloat = 46
    /// The height a title takes beyond one line (it wraps).
    public var titleExtra: CGFloat = 0
    /// The title and headings 1–3 in New York (docs/design-crest.md §3.4).
    public var serifHeadings = true

    public init(scale: CGFloat = 1, titleTop: CGFloat = 46, serifHeadings: Bool = true) {
        self.scale = scale
        self.titleTop = titleTop
        self.serifHeadings = serifHeadings
    }

    // MARK: Sizes

    public var bodySize: CGFloat { 13 * scale }
    public var lineHeight: CGFloat { (13 * scale * 1.5).rounded() }
    public var monoSize: CGFloat { 12 * scale }
    public var monoLineHeight: CGFloat { (12 * scale * 1.4).rounded() }
    public var calloutSize: CGFloat { 12 * scale }
    public var calloutLineHeight: CGFloat { (12 * scale * 1.4).rounded() }
    public var footnoteSize: CGFloat { 11 * scale }
    public var footnoteLineHeight: CGFloat { (11 * scale * 1.3).rounded() }
    public var cellLineHeight: CGFloat { (bodySize * 1.35).rounded() }

    public func headingSize(_ level: Int) -> CGFloat {
        let pt: CGFloat = switch level {
        case 1: 26
        case 2: 22
        case 3: 17
        case 4: 15
        default: 13
        }
        return pt * scale
    }

    public func headingLineHeight(_ level: Int) -> CGFloat {
        max((headingSize(level) * 1.22).rounded(), lineHeight)
    }

    /// Space above a heading, in line heights (×0.4 right under another heading).
    public func headingSpaceAbove(_ level: Int) -> CGFloat {
        let lh: CGFloat = switch level {
        case 1: 2.0
        case 2: 1.6
        case 3: 1.3
        default: 1.0
        }
        return lh * lineHeight
    }

    public func headingSpaceBelow(_ level: Int) -> CGFloat {
        (level <= 3 ? 0.4 : 0.2) * lineHeight
    }

    // MARK: Geometry (not scaled)

    public static let indent: CGFloat = 22
    public static let quoteIndent: CGFloat = 16
    public static let codePadX: CGFloat = 12
    public static let codePadY: CGFloat = 8
    public static let calloutPadX: CGFloat = 12
    public static let calloutPadY: CGFloat = 8
    public static let cellPadX: CGFloat = 10
    public static let cellPadY: CGFloat = 4
    public static let propertyKeyColumn: CGFloat = 120

    /// From the top of the text view to the first line.
    public var topInset: CGFloat { titleTop + (32 * scale).rounded() + titleExtra + lineHeight }

    /// The text column's width limit with "readable line length": 40 em,
    /// about 70 characters, so it follows the text size.
    public var readableWidth: CGFloat { (40 * bodySize).rounded() }

    // MARK: Fonts

    public var bodyFont: NSFont { .systemFont(ofSize: bodySize) }
    public var monoFont: NSFont { .monospacedSystemFont(ofSize: monoSize, weight: .regular) }
    public var calloutFont: NSFont { .systemFont(ofSize: calloutSize) }
    public var footnoteFont: NSFont { .systemFont(ofSize: footnoteSize) }
    /// Headings 1–3 share the title's voice (New York semibold when serif
    /// headings are on); 4–6 stay in SF, where a small serif would get lost.
    public func headingFont(_ level: Int) -> NSFont {
        serifHeadings && level <= 3 ? Self.serif(headingSize(level)) : .systemFont(ofSize: headingSize(level), weight: .bold)
    }
    /// The note title: Large Title, scaled with the text size.
    public var titleFont: NSFont {
        let size = NSFont.style(.largeTitle).pointSize * scale
        return serifHeadings ? Self.serif(size) : .systemFont(ofSize: size, weight: .bold)
    }

    /// New York semibold (the system serif; a serif bold is too heavy at
    /// these sizes).
    static func serif(_ size: CGFloat) -> NSFont {
        let sf = NSFont.systemFont(ofSize: size, weight: .semibold)
        guard let descriptor = sf.fontDescriptor.withDesign(.serif) else { return sf }
        return NSFont(descriptor: descriptor, size: size) ?? sf
    }
}

/// The editor's colours: AppKit's semantic colours, so they follow light and
/// dark mode, Increase Contrast and the accent colour by themselves.
public enum EditorColors {
    public static var text: NSColor { .textColor }
    /// Revealed Markdown marks.
    public static var mark: NSColor { .tertiaryLabelColor }
    public static var faint: NSColor { .secondaryLabelColor }
    public static var muted: NSColor { .tertiaryLabelColor }
    public static var link: NSColor { .linkColor }
    public static var unresolvedLink: NSColor { .linkColor.withAlphaComponent(0.55) }
    public static var accent: NSColor { .controlAccentColor }
    public static var accentSoft: NSColor { .controlAccentColor.withAlphaComponent(0.16) }
    public static var codeBackground: NSColor { .tertiarySystemFill }
    public static var tableHeaderBackground: NSColor { .quaternarySystemFill }
    public static var border: NSColor { .separatorColor }
    public static var red: NSColor { .systemRed }
    public static var orange: NSColor { .systemOrange }

    public static func highlight(dark: Bool) -> NSColor {
        NSColor.systemYellow.withAlphaComponent(dark ? 0.32 : 0.38)
    }

    /// The tint of a callout type.
    public static func callout(_ type: String) -> NSColor {
        switch type {
        case "abstract", "summary", "tldr": .systemCyan
        case "tip", "hint", "important": .systemTeal
        case "success", "check", "done": .systemGreen
        case "question", "help", "faq", "warning", "caution", "attention": .systemOrange
        case "failure", "fail", "missing", "danger", "error", "bug": .systemRed
        case "example": .systemPurple
        case "quote", "cite": .systemGray
        default: .systemBlue
        }
    }
}

/// The glyph a callout type shows in its header.
public func calloutIcon(_ type: String) -> String {
    switch type {
    case "abstract", "summary", "tldr": "≡"
    case "info": "ℹ"
    case "todo": "☑"
    case "tip", "hint", "important": "✦"
    case "success", "check", "done": "✓"
    case "question", "help", "faq": "?"
    case "warning", "caution", "attention": "!"
    case "failure", "fail", "missing": "✕"
    case "danger", "error": "⚡"
    case "bug": "✱"
    case "example": "☰"
    case "quote", "cite": "❝"
    default: "✎"
    }
}

/// The title a callout shows when it has none: `note` → `Note`.
public func defaultCalloutTitle(_ type: String) -> String {
    guard let i = type.firstIndex(where: { $0.isASCII && $0.isLetter }) else { return type }
    return type.replacingCharacters(in: i...i, with: type[i].uppercased())
}
#endif
