#if os(macOS)
// Syntax colours of code blocks: Xcode's "Default (Light)" and
// "Default (Dark)" themes, as the Rust editor uses them.

public import AppKit
public import LarchHighlight

public enum CodeColors {
    static func hex(_ rgb: UInt32) -> NSColor {
        NSColor(srgbRed: CGFloat((rgb >> 16) & 0xFF) / 255, green: CGFloat((rgb >> 8) & 0xFF) / 255, blue: CGFloat(rgb & 0xFF) / 255, alpha: 1)
    }

    /// The colour of a token (nil: plain text colour).
    public static func color(_ kind: TokenKind, dark: Bool) -> NSColor? {
        switch kind {
        case .keyword: hex(dark ? 0xFC5FA3 : 0x9B2393)
        case .string: hex(dark ? 0xFC6A5D : 0xC41A16)
        case .comment: hex(dark ? 0x6C7986 : 0x5D6C79)
        case .number: hex(dark ? 0xD0BF69 : 0x1C00CF)
        case .type: hex(dark ? 0xD0A8FF : 0x3900A0)
        case .function: hex(dark ? 0x67B7A4 : 0x326D74)
        case .constant: hex(dark ? 0xA167E6 : 0x6C36A9)
        case .attribute: hex(dark ? 0xBF8555 : 0x815F03)
        case .property: hex(dark ? 0x67B7A4 : 0x326D74)
        case .tag: hex(dark ? 0x5DD8FF : 0x0B4F79)
        case .operator, .punctuation: nil
        }
    }

    /// Inline code and revealed inline math: the label colour, in mono.
    public static func inlineCode(dark: Bool) -> NSColor {
        .labelColor
    }
}
#endif
