// The few drawing and text types the editor's styling uses, on both
// platforms. On macOS they are AppKit's own; on iOS the AppKit names point
// at their UIKit counterparts (NSFont is UIFont, NSRect is CGRect…) and the
// calls that differ get small adapters below, so the styling, layout and
// drawing code (LarchEditor/View) is one code base for both.

#if os(macOS)
@_exported public import AppKit

public typealias PlatformFont = NSFont
public typealias PlatformColor = NSColor
public typealias PlatformImage = NSImage
public typealias PlatformBezierPath = NSBezierPath
public typealias TextStorageEditActions = NSTextStorageEditActions

/// The icon Finder shows for the file at `url`.
@MainActor
public func fileIcon(_ url: URL) -> NSImage {
    NSWorkspace.shared.icon(forFile: url.path(percentEncoded: false))
}
#else
@_exported public import UIKit

public typealias PlatformFont = UIFont
public typealias PlatformColor = UIColor
public typealias PlatformImage = UIImage
public typealias PlatformBezierPath = UIBezierPath
public typealias TextStorageEditActions = NSTextStorage.EditActions

public typealias NSFont = UIFont
public typealias NSColor = UIColor
public typealias NSImage = UIImage
public typealias NSBezierPath = UIBezierPath
public typealias NSRect = CGRect
public typealias NSPoint = CGPoint
public typealias NSSize = CGSize
public typealias NSFontDescriptor = UIFontDescriptor

// MARK: - Colours: AppKit's semantic names

extension UIColor {
    public static var textColor: UIColor { .label }
    public static var labelColor: UIColor { .label }
    public static var secondaryLabelColor: UIColor { .secondaryLabel }
    public static var tertiaryLabelColor: UIColor { .tertiaryLabel }
    public static var quaternaryLabelColor: UIColor { .quaternaryLabel }
    public static var linkColor: UIColor { .link }
    public static var controlAccentColor: UIColor { .tintColor }
    public static var separatorColor: UIColor { .separator }
    public static var textBackgroundColor: UIColor { .systemBackground }
    public static var windowBackgroundColor: UIColor { .systemBackground }
    public static var tertiarySystemFill: UIColor { .tertiarySystemFill }

    /// `NSColor(srgbRed:green:blue:alpha:)`.
    public convenience init(srgbRed r: CGFloat, green g: CGFloat, blue b: CGFloat, alpha a: CGFloat) {
        self.init(red: r, green: g, blue: b, alpha: a)
    }

    /// The colour's alpha (AppKit's `alphaComponent`).
    public var alphaComponent: CGFloat {
        var a: CGFloat = 0
        getRed(nil, green: nil, blue: nil, alpha: &a)
        return a
    }
}

// MARK: - Fonts

extension UIFont {
    /// AppKit's text styles, by their macOS names where they differ.
    public static func preferredFont(forTextStyle style: UIFont.TextStyle, options: [AnyHashable: Any] = [:]) -> UIFont {
        UIFont.preferredFont(forTextStyle: style, compatibleWith: nil)
    }
}

/// AppKit's font trait mask, for the traits the styler adds.
public struct NSFontTraitMask: OptionSet, Sendable {
    public let rawValue: UInt
    public init(rawValue: UInt) { self.rawValue = rawValue }
    public static let boldFontMask = NSFontTraitMask(rawValue: 1 << 1)
    public static let italicFontMask = NSFontTraitMask(rawValue: 1 << 0)
}

/// `NSFontManager.shared.convert(_:toHaveTrait:)` and `traits(of:)`,
/// through the font's descriptor.
public final class NSFontManager: Sendable {
    public static let shared = NSFontManager()

    public func traits(of font: UIFont) -> NSFontTraitMask {
        var mask: NSFontTraitMask = []
        let t = font.fontDescriptor.symbolicTraits
        if t.contains(.traitBold) { mask.insert(.boldFontMask) }
        if t.contains(.traitItalic) { mask.insert(.italicFontMask) }
        return mask
    }

    public func convert(_ font: UIFont, toHaveTrait trait: NSFontTraitMask) -> UIFont {
        var traits = font.fontDescriptor.symbolicTraits
        if trait.contains(.boldFontMask) { traits.insert(.traitBold) }
        if trait.contains(.italicFontMask) { traits.insert(.traitItalic) }
        guard let d = font.fontDescriptor.withSymbolicTraits(traits) else { return font }
        return UIFont(descriptor: d, size: font.pointSize)
    }
}

// MARK: - Drawing

extension UIBezierPath {
    /// `NSBezierPath(roundedRect:xRadius:yRadius:)`.
    public convenience init(roundedRect rect: CGRect, xRadius: CGFloat, yRadius: CGFloat) {
        self.init(roundedRect: rect, cornerRadius: min(xRadius, yRadius))
    }

    /// `NSBezierPath.move(to:)`/`line(to:)` spelling.
    public func line(to point: CGPoint) { addLine(to: point) }
}

extension CGRect {
    /// `NSRect.fill()`: fill with the current fill colour.
    public func fill() { UIRectFill(self) }
    /// `NSRect.clip()`: intersect the clip with this rectangle.
    public func clip() { UIRectClip(self) }
}

/// The current drawing context's state (`NSGraphicsContext`).
public enum NSGraphicsContext {
    public static func saveGraphicsState() { UIGraphicsGetCurrentContext()?.saveGState() }
    public static func restoreGraphicsState() { UIGraphicsGetCurrentContext()?.restoreGState() }
}

/// AppKit's compositing operations, as far as the editor uses them.
public enum NSCompositingOperation: Sendable { case sourceOver }

extension UIImage {
    /// `NSImage.draw(in:from:operation:fraction:respectFlipped:hints:)`.
    public func draw(in rect: CGRect, from: CGRect, operation: NSCompositingOperation, fraction: CGFloat,
                     respectFlipped: Bool, hints: [AnyHashable: Any]?) {
        draw(in: rect, blendMode: .normal, alpha: fraction)
    }

    /// `NSImage(systemSymbolName:accessibilityDescription:)`.
    public convenience init?(systemSymbolName name: String, accessibilityDescription: String?) {
        self.init(systemName: name)
    }
}

extension UIImage {
    /// `NSImage.withSymbolConfiguration(_:)`.
    public func withSymbolConfiguration(_ configuration: UIImage.SymbolConfiguration) -> UIImage? {
        withConfiguration(configuration)
    }
}

/// The icon the Files app shows for the file at `url`.
@MainActor
public func fileIcon(_ url: URL) -> UIImage {
    UIDocumentInteractionController(url: url).icons.last ?? UIImage(systemName: "doc") ?? UIImage()
}

extension NSAttributedString {
    /// `draw(with:options:)` without a string drawing context.
    public func draw(with rect: CGRect, options: NSStringDrawingOptions) {
        draw(with: rect, options: options, context: nil)
    }
}
#endif
