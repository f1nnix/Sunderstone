// The look (docs/tz-v1.md, section 7), done as in Rex: a few colours for the
// light and the dark, and every other shade is computed from them. Kept in
// `.sunderstone/theme.json` of the notes' folder.

#if canImport(UIKit)
public import Foundation
public import UIKit

public struct Theme: Codable, Equatable, Sendable {
    public struct Colors: Codable, Equatable, Sendable {
        /// Under the page and the lists.
        public var host: String
        public var text: String
        public var accent: String
        /// Behind selected blocks; computed from the accent if not given.
        public var selection: String?
        /// Behind the folders, around the page.
        public var background: String?
        public var highlight: String?
        public var headings: String?
        /// More colours, for a theme that isn't of one: `Facet`'s, in its
        /// order. Without them the accent stands for all.
        public var facets: [String]?

        /// In the file they are called as they were at first.
        private enum CodingKeys: String, CodingKey { case host = "background", text, accent, selection, background = "window", highlight, headings, facets }

        public init(_ host: String, _ text: String, _ accent: String, selection: String? = nil, background: String? = nil, highlight: String? = nil, headings: String? = nil, facets: [String]? = nil) {
            self.host = host
            self.text = text
            self.accent = accent
            self.selection = selection
            self.background = background
            self.highlight = highlight
            self.headings = headings
            self.facets = facets
        }
    }

    public var name: String
    /// `system`, `serif`, `rounded`, `mono`, or the name of an installed font.
    public var font: String
    public var codeFont: String
    public var size: Double
    /// Of a line, in sizes of the text.
    public var lineHeight: Double
    public var columnWidth: Double
    public var light: Colors
    public var dark: Colors

    public init(name: String, font: String = "system", codeFont: String = "mono", size: Double = 15, lineHeight: Double = 1.6, columnWidth: Double = 620, light: Colors, dark: Colors) {
        self.name = name
        self.font = font
        self.codeFont = codeFont
        self.size = size
        self.lineHeight = lineHeight
        self.columnWidth = columnWidth
        self.light = light
        self.dark = dark
    }

    /// A file written by hand may have only some of the keys.
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        let d = Theme.standard
        func get<T: Decodable>(_ k: CodingKeys, _ or: T) -> T { (try? c.decodeIfPresent(T.self, forKey: k)) ?? or }
        name = get(.name, "Своя")
        font = get(.font, d.font)
        codeFont = get(.codeFont, d.codeFont)
        size = min(max(get(.size, d.size), 9), 32)
        lineHeight = min(max(get(.lineHeight, d.lineHeight), 1.1), 2.6)
        columnWidth = min(max(get(.columnWidth, d.columnWidth), 320), 1600)
        light = get(.light, d.light)
        dark = get(.dark, d.dark)
    }

    /// The colours of the icon, quietened: each keeps to a place of its own,
    /// and the page, the text and the headings stay out of it.
    public static let standard = Theme(
        name: "Огранка",
        light: Colors("#FEFEFE", "#242129", "#6B48D6", background: "#F4F3F6", highlight: "#FCE9BF",
                      facets: ["#BF7A0A", "#D2601F", "#D9475A", "#C9459A", "#8D5BD9", "#625CDB"]),
        dark: Colors("#1C1B20", "#E6E3EB", "#AD9BF7", background: "#151418", highlight: "#574521",
                     facets: ["#E3B062", "#EC9468", "#EE838A", "#E48ABD", "#BB9BF2", "#9FA0F3"]))

    /// Ready ones to start from.
    public static let ready: [Theme] = [
        standard,
        Theme(name: "Сосна",
              light: Colors("#FCFDFB", "#1E2A24", "#2E7D5B", background: "#EBF0EC"),
              dark: Colors("#1D2522", "#DDE7E1", "#6FC29B", background: "#161D1A")),
        Theme(name: "Лёд",
              light: Colors("#FFFFFE", "#1F2123", "#1F86B8", selection: "#DCECF4", background: "#EFEEEC", highlight: "#FBEFB4"),
              dark: Colors("#222425", "#ECECEC", "#5FB3DC", selection: "#23343B", background: "#1C2023", highlight: "#5C5226")),
        Theme(name: "Бумага", font: "serif", size: 16, lineHeight: 1.65, columnWidth: 600,
              light: Colors("#FBF8F1", "#33302A", "#A0522D", background: "#EFEAE0"),
              dark: Colors("#262320", "#E6DFD3", "#D89B6A", background: "#1E1B19")),
        Theme(name: "Графит",
              light: Colors("#FFFFFF", "#1C1C1E", "#3A3A3C", selection: "#E8E8EA", background: "#F2F2F3"),
              dark: Colors("#1C1C1E", "#E8E8EA", "#C7C7CC", selection: "#33343A", background: "#141416")),
        Theme(name: "Ночь",
              light: Colors("#FAFBFF", "#24283B", "#4C5FD5", background: "#E9ECF6"),
              dark: Colors("#1A1B26", "#C8D0F0", "#8AA0F8", background: "#14151E")),
        Theme(name: "Контраст",
              light: Colors("#FFFFFF", "#000000", "#0050D0", background: "#ECECEC"),
              dark: Colors("#000000", "#FFFFFF", "#66B3FF", background: "#101010")),
    ]
}

/// The six colours of the icon, clockwise.
public enum Facet: Int, CaseIterable, Sendable { case amber, orange, coral, pink, violet, indigo }

/// The shades made of a theme's few colours.
struct Shades {
    var host, background, floating, text, accent, selection, highlight, headings, dim, faint, fill, line, picked, row, over: UIColor

    init(_ c: Theme.Colors, dark: Bool) {
        let d = dark ? Theme.standard.dark : Theme.standard.light
        let back = RGB(c.host) ?? RGB(d.host)!, ink = RGB(c.text) ?? RGB(d.text)!, mark = RGB(c.accent) ?? RGB(d.accent)!
        let black = RGB(r: 0, g: 0, b: 0), white = RGB(r: 1, g: 1, b: 1)
        host = back.color
        text = ink.color
        accent = mark.color
        let chosen = c.selection.flatMap(RGB.init) ?? back.mixed(mark, dark ? 0.2 : 0.15)
        selection = chosen.color
        background = (c.background.flatMap(RGB.init) ?? (dark ? back.mixed(black, 0.18) : back.mixed(ink, 0.07))).color
        highlight = (c.highlight.flatMap(RGB.init) ?? back.mixed(RGB(r: 0.95, g: 0.77, b: 0.13), dark ? 0.32 : 0.35)).color
        headings = (c.headings.flatMap(RGB.init) ?? ink).color
        // Small text is read at a contrast of 4.5. Where the theme's text is
        // soft, a little more of it goes in; not so much that second lines
        // look like the first.
        let parts = (dark ? 57 : 62)...80
        dim = parts.lazy.map { back.mixed(ink, CGFloat($0) / 100).color }.first { $0.contrast(back.color) >= 4.5 } ?? back.mixed(ink, 0.8).color
        faint = back.mixed(ink, dark ? 0.3 : 0.35).color
        fill = back.mixed(ink, 0.05).color
        line = back.mixed(ink, dark ? 0.125 : 0.15).color
        floating = (dark ? back.mixed(white, 0.05) : back.mixed(white, 0.6)).color
        picked = back.mixed(mark, dark ? 0.28 : 0.15).color
        row = ink.color.withAlphaComponent(dark ? 0.07 : 0.06)
        over = ink.color.withAlphaComponent((dark ? 0.07 : 0.06) * 0.55)
    }
}

struct RGB {
    var r, g, b: CGFloat
    init(r: CGFloat, g: CGFloat, b: CGFloat) { (self.r, self.g, self.b) = (r, g, b) }

    /// `#RRGGBB`, `RRGGBB` or `#RGB`.
    init?(_ hex: String) {
        var s = hex.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6, let v = UInt32(s, radix: 16) else { return nil }
        self.init(r: CGFloat(v >> 16 & 255) / 255, g: CGFloat(v >> 8 & 255) / 255, b: CGFloat(v & 255) / 255)
    }

    func mixed(_ o: RGB, _ part: CGFloat) -> RGB { RGB(r: r + (o.r - r) * part, g: g + (o.g - g) * part, b: b + (o.b - b) * part) }
    var color: UIColor { UIColor(red: r, green: g, blue: b, alpha: 1) }

    /// How bright it looks, 0 to 1.
    private var light: CGFloat {
        func linear(_ v: CGFloat) -> CGFloat { v <= 0.04045 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
    }

    /// From 1 to 21, as WCAG counts it.
    func contrast(_ o: RGB) -> CGFloat { (max(light, o.light) + 0.05) / (min(light, o.light) + 0.05) }
}

extension UIColor {
    /// `#RRGGBB`, for the theme's file.
    public var hex: String {
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0
        getRed(&r, green: &g, blue: &b, alpha: nil)
        func byte(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02X%02X%02X", byte(r), byte(g), byte(b))
    }

    /// With another colour that isn't clear either, from 1 to 21.
    public func contrast(_ o: UIColor) -> CGFloat {
        guard let a = RGB(hex), let b = RGB(o.hex) else { return 1 }
        return a.contrast(b)
    }

    public convenience init?(hex: String) {
        guard let c = RGB(hex) else { return nil }
        self.init(red: c.r, green: c.g, blue: c.b, alpha: 1)
    }
}
#endif
