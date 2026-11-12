import AppKit

extension NSColor {
    static func dynamic(light: NSColor, dark: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        }
    }

    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
                  green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255,
                  alpha: alpha)
    }

    convenience init(rgb r: Int, _ g: Int, _ b: Int, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat(r) / 255, green: CGFloat(g) / 255, blue: CGFloat(b) / 255, alpha: alpha)
    }
}

/// Palette used by the editor. All colors are dynamic and adapt to light/dark appearance.
enum Palette {
    static let text = NSColor.textColor
    static let muted = NSColor.secondaryLabelColor
    static let faint = NSColor.tertiaryLabelColor
    static let accent = NSColor.dynamic(light: NSColor(hex: 0x7852EE), dark: NSColor(hex: 0xA68AF9))
    static let link = NSColor.dynamic(light: NSColor(hex: 0x6B4BDB), dark: NSColor(hex: 0xA88BFA))
    static let unresolvedLink = NSColor.dynamic(light: NSColor(hex: 0x6B4BDB, alpha: 0.6), dark: NSColor(hex: 0xA88BFA, alpha: 0.6))
    static let codeBackground = NSColor.dynamic(light: NSColor(hex: 0xF5F5F6), dark: NSColor(hex: 0x262629))
    static let inlineCodeBackground = NSColor.dynamic(light: NSColor(hex: 0xEFEFF1), dark: NSColor(hex: 0x2E2E32))
    static let codeText = NSColor.dynamic(light: NSColor(hex: 0x383A42), dark: NSColor(hex: 0xDCDCDC))
    static let inlineCodeText = NSColor.dynamic(light: NSColor(hex: 0xC2185B), dark: NSColor(hex: 0xF08DB0))
    static let highlight = NSColor.dynamic(light: NSColor(rgb: 255, 208, 0, alpha: 0.42), dark: NSColor(rgb: 255, 208, 0, alpha: 0.32))
    static let tagBackground = NSColor.dynamic(light: NSColor(hex: 0x7852EE, alpha: 0.10), dark: NSColor(hex: 0xA68AF9, alpha: 0.16))
    static let tagText = NSColor.dynamic(light: NSColor(hex: 0x6B4BDB), dark: NSColor(hex: 0xB9A2FB))
    static let border = NSColor.dynamic(light: NSColor(hex: 0xE0E0E3), dark: NSColor(hex: 0x3A3A3E))
    static let tableHeader = NSColor.dynamic(light: NSColor(hex: 0xF6F6F8), dark: NSColor(hex: 0x29292D))
    static let quoteBar = NSColor.dynamic(light: NSColor(hex: 0x7852EE), dark: NSColor(hex: 0xA68AF9))
    static let math = NSColor.dynamic(light: NSColor(hex: 0x1F6FB2), dark: NSColor(hex: 0x7CB7F0))
    static let comment = NSColor.dynamic(light: NSColor(hex: 0x8A8A8E), dark: NSColor(hex: 0x76767A))
    static let checkboxBorder = NSColor.dynamic(light: NSColor(hex: 0xB4B4BA), dark: NSColor(hex: 0x6A6A70))
    static let foldIndicator = NSColor.dynamic(light: NSColor(hex: 0xEDEBF7), dark: NSColor(hex: 0x34313F))

    static let highlightColors: [String: NSColor] = [
        "🔴": NSColor(rgb: 233, 49, 71, alpha: 0.28),
        "🟠": NSColor(rgb: 236, 117, 0, alpha: 0.28),
        "🟡": NSColor(rgb: 255, 208, 0, alpha: 0.40),
        "🟢": NSColor(rgb: 8, 185, 78, alpha: 0.25),
        "🔵": NSColor(rgb: 8, 109, 221, alpha: 0.22),
        "🟣": NSColor(rgb: 120, 82, 238, alpha: 0.24),
    ]
}

/// Callout catalogue (types, aliases, colors and SF Symbol icons).
enum CalloutStyle {
    struct Info {
        let canonical: String
        let color: NSColor
        let symbol: String
    }

    private static let aliases: [String: String] = [
        "summary": "abstract", "tldr": "abstract",
        "hint": "tip", "important": "tip",
        "check": "success", "done": "success",
        "help": "question", "faq": "question",
        "caution": "warning", "attention": "warning",
        "fail": "failure", "missing": "failure",
        "error": "danger",
        "cite": "quote",
    ]

    private static let table: [String: Info] = [
        "note": Info(canonical: "note", color: NSColor(rgb: 8, 109, 221), symbol: "pencil"),
        "abstract": Info(canonical: "abstract", color: NSColor(rgb: 0, 191, 188), symbol: "list.clipboard"),
        "info": Info(canonical: "info", color: NSColor(rgb: 8, 109, 221), symbol: "info.circle"),
        "todo": Info(canonical: "todo", color: NSColor(rgb: 8, 109, 221), symbol: "checkmark.circle"),
        "tip": Info(canonical: "tip", color: NSColor(rgb: 0, 191, 188), symbol: "flame"),
        "success": Info(canonical: "success", color: NSColor(rgb: 8, 185, 78), symbol: "checkmark"),
        "question": Info(canonical: "question", color: NSColor(rgb: 236, 117, 0), symbol: "questionmark.circle"),
        "warning": Info(canonical: "warning", color: NSColor(rgb: 236, 117, 0), symbol: "exclamationmark.triangle"),
        "failure": Info(canonical: "failure", color: NSColor(rgb: 233, 49, 71), symbol: "xmark"),
        "danger": Info(canonical: "danger", color: NSColor(rgb: 233, 49, 71), symbol: "bolt"),
        "bug": Info(canonical: "bug", color: NSColor(rgb: 233, 49, 71), symbol: "ladybug"),
        "example": Info(canonical: "example", color: NSColor(rgb: 120, 82, 238), symbol: "list.bullet"),
        "quote": Info(canonical: "quote", color: NSColor(rgb: 158, 158, 158), symbol: "quote.opening"),
    ]

    static let allTypes = ["note", "abstract", "info", "todo", "tip", "success", "question", "warning", "failure", "danger", "bug", "example", "quote"]

    static func info(for rawType: String) -> Info {
        let t = rawType.lowercased()
        let key = aliases[t] ?? t
        return table[key] ?? table["note"]!
    }
}

/// Font metrics and sizes for the editor, derived from settings.
final class EditorTheme {
    let fontSize: CGFloat
    let textFont: NSFont
    let monoFont: NSFont
    let lineSpacing: CGFloat
    let indentWidth: CGFloat
    let bulletWidth: CGFloat
    let checkboxWidth: CGFloat
    let quoteIndent: CGFloat
    let quoteBarGap: CGFloat
    let calloutPad: CGFloat
    let codePad: CGFloat
    let tablePad: CGFloat
    let propertyKeyWidth: CGFloat
    let tabSize: Int

    private var headingFonts: [Int: NSFont] = [:]

    static let headingScale: [CGFloat] = [1.802, 1.602, 1.424, 1.266, 1.125, 1.0]

    init(fontSize: CGFloat, fontFamily: String, monoFamily: String, tabSize: Int) {
        self.fontSize = fontSize
        if fontFamily.isEmpty || fontFamily == "System" {
            textFont = NSFont.systemFont(ofSize: fontSize)
        } else if fontFamily == "Serif" {
            let base = NSFont.systemFont(ofSize: fontSize)
            if let d = base.fontDescriptor.withDesign(.serif), let f = NSFont(descriptor: d, size: fontSize) {
                textFont = f
            } else {
                textFont = base
            }
        } else {
            textFont = NSFont(name: fontFamily, size: fontSize) ?? NSFont.systemFont(ofSize: fontSize)
        }
        let monoSize = (fontSize * 0.88).rounded()
        if monoFamily.isEmpty || monoFamily == "System" {
            monoFont = NSFont.monospacedSystemFont(ofSize: monoSize, weight: .regular)
        } else {
            monoFont = NSFont(name: monoFamily, size: monoSize) ?? NSFont.monospacedSystemFont(ofSize: monoSize, weight: .regular)
        }
        self.tabSize = max(1, tabSize)
        lineSpacing = (fontSize * 0.38).rounded()
        indentWidth = (fontSize * 1.75).rounded()
        bulletWidth = (fontSize * 1.25).rounded()
        checkboxWidth = (fontSize * 1.6).rounded()
        quoteIndent = (fontSize * 1.25).rounded()
        quoteBarGap = 9
        calloutPad = 14
        codePad = 14
        tablePad = 10
        propertyKeyWidth = (fontSize * 9).rounded()
    }

    func headingFont(_ level: Int) -> NSFont {
        if let f = headingFonts[level] { return f }
        let scale = EditorTheme.headingScale[max(0, min(5, level - 1))]
        let size = (fontSize * scale).rounded()
        let weight: NSFont.Weight = level <= 1 ? .bold : .semibold
        var f = NSFont.systemFont(ofSize: size, weight: weight)
        if textFont.familyName != NSFont.systemFont(ofSize: 12).familyName {
            let d = textFont.fontDescriptor.withSymbolicTraits(.bold)
            f = NSFont(descriptor: d, size: size) ?? f
        }
        headingFonts[level] = f
        return f
    }

    func smallFont(_ factor: CGFloat = 0.8) -> NSFont {
        NSFont(descriptor: textFont.fontDescriptor, size: (fontSize * factor).rounded()) ?? textFont
    }
}

extension NSFont {
    func adding(_ traits: NSFontDescriptor.SymbolicTraits) -> NSFont {
        let merged = fontDescriptor.symbolicTraits.union(traits)
        let d = fontDescriptor.withSymbolicTraits(merged)
        if let f = NSFont(descriptor: d, size: pointSize), f.fontDescriptor.symbolicTraits.isSuperset(of: traits) {
            return f
        }
        // Fallback through font manager (works for fonts without explicit traits).
        var f: NSFont = self
        if traits.contains(.bold) { f = NSFontManager.shared.convert(f, toHaveTrait: .boldFontMask) }
        if traits.contains(.italic) { f = NSFontManager.shared.convert(f, toHaveTrait: .italicFontMask) }
        return f
    }

    func withSize(_ size: CGFloat) -> NSFont {
        NSFont(descriptor: fontDescriptor, size: size) ?? self
    }

    var lineHeight: CGFloat { ceil(ascender - descender + leading) }
}
