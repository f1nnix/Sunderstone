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

    public init(scale: CGFloat = 1, topInset: CGFloat = 30) {
        self.scale = scale
        self.topInset = topInset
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

    /// Inter at Regular: the text, callouts, footnotes, table cells.
    public var bodyFont: NSFont { NoteFont.font(bodySize, .regular) }
    public var monoFont: NSFont { .monospacedSystemFont(ofSize: monoSize, weight: .regular) }
    public var calloutFont: NSFont { NoteFont.font(calloutSize, .regular) }
    public var footnoteFont: NSFont { NoteFont.font(footnoteSize, .regular) }
    /// Inter SemiBold at every level (a bold is too heavy at these sizes).
    public func headingFont(_ level: Int) -> NSFont { NoteFont.font(headingSize(level), .semibold) }
}

/// Inter, the notes' typeface (issue #6): Latin with its accents and
/// Cyrillic, upright and italic, every weight. Bundled (Resources/Fonts,
/// SIL Open Font License 1.1 in OFL.txt there) and registered for the
/// process the first time a note needs it. Its optical sizes follow the
/// point size by themselves (the `opsz` axis), so headings get Inter
/// Display's tighter shapes. Code stays in SF Mono, the app's chrome in SF.
public enum NoteFont {
    public static let family = "Inter"

    /// Inter at `size` and `weight` (Regular, SemiBold or Bold); the system
    /// font if the bundled one couldn't be registered.
    public static func font(_ size: CGFloat, _ weight: NSFont.Weight) -> NSFont {
        if let name = names[weight], let f = NSFont(name: name, size: size) { return f }
        return .systemFont(ofSize: size, weight: weight)
    }

    /// The PostScript names of the weights the editor uses, matched once
    /// (by name a font comes from the cache; a descriptor is matched anew).
    private static let names: [NSFont.Weight: String] = {
        for url in Bundle.module.urls(forResourcesWithExtension: "ttf", subdirectory: "Fonts") ?? [] {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
        var names: [NSFont.Weight: String] = [:]
        for weight in [NSFont.Weight.regular, .semibold, .bold] {
            let d = NSFontDescriptor(fontAttributes: [.family: family, .traits: [NSFontDescriptor.TraitKey.weight: weight]])
            #if os(macOS)
            let f = NSFont(descriptor: d, size: 12)
            #else
            let f: NSFont? = UIFont(descriptor: d, size: 12)
            #endif
            if let f, f.familyName == family { names[weight] = f.fontName }
        }
        return names
    }()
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
