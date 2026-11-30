// Typography, colours and geometry of the editor (docs/spec-editor.md §2.2–2.4).
// Sizes scale with the text zoom; fixed paddings and indents do not.

public import KonijnPlatform
import CoreText
import Foundation

/// The text zoom steps of View ▸ Zoom In / Out.
public let textScaleSteps: [Double] = [0.75, 0.85, 0.92, 1.0, 1.1, 1.2, 1.35, 1.5, 1.75]

public struct EditorStyle: Sendable {
    public var scale: CGFloat
    /// From the top of the text view to the first line (the note's name is
    /// in the window's bar, not over the text).
    public var topInset: CGFloat = 30
    /// Headings 1–3 in New York, the system serif (Settings ▸ Appearance ▸
    /// Serif headings).
    public var serifHeadings = true

    public init(scale: CGFloat = 1, topInset: CGFloat = 30, serifHeadings: Bool = true) {
        self.scale = scale
        self.topInset = topInset
        self.serifHeadings = serifHeadings
    }

    // MARK: Sizes

    // The body at 15 pt with a 1.6 line height (24 pt): room to read and
    // write in; the rest follows it on the same rhythm (issue #6).
    /// The body's size at scale 1 (iOS scales it to its own body size).
    public static let baseBodySize: CGFloat = 15
    public var bodySize: CGFloat { Self.baseBodySize * scale }
    public var lineHeight: CGFloat { (bodySize * 1.6).rounded() }
    public var monoSize: CGFloat { 13 * scale }
    public var monoLineHeight: CGFloat { (13 * scale * 1.5).rounded() }
    public var calloutSize: CGFloat { 14 * scale }
    public var calloutLineHeight: CGFloat { (14 * scale * 1.5).rounded() }
    public var footnoteSize: CGFloat { 12 * scale }
    public var footnoteLineHeight: CGFloat { (12 * scale * 1.4).rounded() }
    public var cellLineHeight: CGFloat { (bodySize * 1.45).rounded() }

    public func headingSize(_ level: Int) -> CGFloat {
        let pt: CGFloat = switch level {
        case 1: 28
        case 2: 23
        case 3: 19
        case 4: 17
        default: 15
        }
        return pt * scale
    }

    public func headingLineHeight(_ level: Int) -> CGFloat {
        max((headingSize(level) * 1.25).rounded(), lineHeight)
    }

    /// Space above a heading, in line heights (×0.4 right under another heading).
    public func headingSpaceAbove(_ level: Int) -> CGFloat {
        let lh: CGFloat = switch level {
        case 1: 1.5
        case 2: 1.3
        case 3: 1.1
        default: 0.9
        }
        return (lh * lineHeight).rounded()
    }

    public func headingSpaceBelow(_ level: Int) -> CGFloat {
        ((level <= 3 ? 0.35 : 0.2) * lineHeight).rounded()
    }

    // MARK: Geometry (not scaled)

    public static let indent: CGFloat = 22
    /// Between a hanging mark and the text's edge.
    public static let hangGap: CGFloat = 6
    /// The least leading margin of a note's column: the hanging marks and
    /// a fold chevron left of them.
    public static let hangMargin: CGFloat = 44
    public static let quoteIndent: CGFloat = 16
    public static let codePadX: CGFloat = 14
    public static let codePadY: CGFloat = 10
    public static let calloutPadX: CGFloat = 14
    public static let calloutPadY: CGFloat = 10
    public static let cellPadX: CGFloat = 12
    public static let cellPadY: CGFloat = 6
    public static let propertyKeyColumn: CGFloat = 120

    /// The text column's width limit with "readable line length": 36 em,
    /// about 70 characters, so it follows the text size.
    public var readableWidth: CGFloat { (36 * bodySize).rounded() }

    // MARK: Fonts

    public var bodyFont: NSFont {
        FontOverride.body.flatMap { FontOverride.font($0, bodySize, .regular) } ?? .systemFont(ofSize: bodySize)
    }
    public var monoFont: NSFont { .monospacedSystemFont(ofSize: monoSize, weight: .regular) }
    public var calloutFont: NSFont { .systemFont(ofSize: calloutSize) }
    public var footnoteFont: NSFont { .systemFont(ofSize: footnoteSize) }
    /// Headings 1–3 in New York semibold when serif headings are on; 4–6
    /// stay in SF, where a small serif would get lost.
    public func headingFont(_ level: Int) -> NSFont {
        if let family = FontOverride.headings, let f = FontOverride.font(family, headingSize(level), .semibold) { return f }
        return serifHeadings && level <= 3 ? Self.serif(headingSize(level)) : .systemFont(ofSize: headingSize(level), weight: .bold)
    }
    /// New York semibold (the system serif; a serif bold is too heavy at
    /// these sizes).
    static func serif(_ size: CGFloat) -> NSFont {
        let sf = NSFont.systemFont(ofSize: size, weight: .semibold)
        guard let descriptor = sf.fontDescriptor.withDesign(.serif) else { return sf }
        return NSFont(descriptor: descriptor, size: size) ?? sf
    }
}

/// Fonts other than the editor's for a run, to compare typefaces (the
/// samples of issue #6): `--font-dir DIR` registers the fonts in DIR for the
/// process, `--font-headings FAMILY` and `--font-body FAMILY` use them (or
/// any installed family). Not a setting: nothing is saved.
public enum FontOverride {
    public static let headings: String? = { _ = registered; return argument("--font-headings") }()
    public static let body: String? = { _ = registered; return argument("--font-body") }()

    private static let registered: Bool = { _ = registeredNames; return true }()

    /// The registered fonts' PostScript names (their named instances
    /// too), by family.
    private static let registeredNames: [String: [String]] = {
        guard let dir = argument("--font-dir"),
              let files = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [:] }
        var names: [String: [String]] = [:]
        for f in files.sorted() where f.hasSuffix(".ttf") || f.hasSuffix(".otf") {
            let url = URL(fileURLWithPath: dir).appendingPathComponent(f) as CFURL
            CTFontManagerRegisterFontsForURL(url, .process, nil)
            for d in (CTFontManagerCreateFontDescriptorsFromURL(url) as? [CTFontDescriptor]) ?? [] {
                guard let family = CTFontDescriptorCopyAttribute(d, kCTFontFamilyNameAttribute) as? String,
                      let name = CTFontDescriptorCopyAttribute(d, kCTFontNameAttribute) as? String else { continue }
                names[family, default: []].append(name)
            }
        }
        return names
    }()

    /// The members of `family`, by PostScript name.
    static func members(_ family: String) -> [String] {
        if let names = registeredNames[family] { return names }
        #if os(macOS)
        return (NSFontManager.shared.availableMembers(ofFontFamily: family) ?? []).compactMap { $0.first as? String }
        #else
        return UIFont.fontNames(forFamilyName: family)
        #endif
    }

    /// The member of `family` for `weight`, by its name (a static family's
    /// fonts don't always say their weight): Regular or Roman for the text,
    /// SemiBold, else Medium, else Bold for headings; never an italic.
    static func member(_ family: String, _ weight: NSFont.Weight) -> String? {
        let names = members(family).filter { !$0.lowercased().contains("italic") }
        let wanted = weight == .regular ? ["regular", "roman", "book", "text"] : ["semibold", "medium", "bold"]
        for w in wanted {
            if let n = names.first(where: { $0.split(separator: "-").last.map { $0.lowercased() == w || $0.lowercased().hasSuffix("_" + w) } ?? false }) { return n }
        }
        return weight == .regular ? names.first { !$0.contains("-") } ?? names.first : nil
    }

    static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// `family` at `size` and `weight` (nil: no such family). `System`,
    /// `System Mono` and `New York` are the system's own.
    static func font(_ family: String, _ size: CGFloat, _ weight: NSFont.Weight) -> NSFont? {
        switch family {
        case "System": return .systemFont(ofSize: size, weight: weight)
        case "System Mono": return .monospacedSystemFont(ofSize: size, weight: weight)
        case "New York":
            let sf = NSFont.systemFont(ofSize: size, weight: weight)
            guard let d = sf.fontDescriptor.withDesign(.serif) else { return sf }
            #if os(macOS)
            return NSFont(descriptor: d, size: size) ?? sf
            #else
            return UIFont(descriptor: d, size: size)
            #endif
        default: break
        }
        if let name = member(family, weight), let f = NSFont(name: name, size: size) { return f }
        let d = NSFontDescriptor(fontAttributes: [.family: family, .traits: [NSFontDescriptor.TraitKey.weight: weight]])
        #if os(macOS)
        guard let f = NSFont(descriptor: d, size: size), f.familyName == family else { return nil }
        #else
        let f = UIFont(descriptor: d, size: size)
        guard f.familyName == family else { return nil }
        #endif
        return f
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
