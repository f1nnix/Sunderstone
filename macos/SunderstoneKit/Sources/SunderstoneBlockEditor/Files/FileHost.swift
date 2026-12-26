// What blocks of files ask of the app, and how the reader likes them.

#if canImport(UIKit)
public import UIKit

/// How files are looked at: the same in every note, as in Obsidian.
public struct FileOptions: Codable, Equatable, Sendable {
    public enum Fit: String, Codable, CaseIterable, Sendable { case width, page }
    public enum Pages: String, Codable, CaseIterable, Sendable { case scroll, single, two }
    public var fit = Fit.width
    public var pages = Pages.scroll
    /// Pages in the colours of the theme.
    public var themed = false
    /// How fast a recording plays.
    public var speed: Float = 1

    public init() {}
}

@MainActor public enum FileHost {
    /// Shows the file over the whole pane.
    public static var open: (URL) -> Void = { _ in }
    /// In the program the system has for it.
    public static var openElsewhere: ((URL) -> Void)?
    /// In Finder, or in the Files app.
    public static var reveal: (URL) -> Void = { _ in }
    /// The link of a file in a note, without its brackets.
    public static var link: (URL) -> String = { $0.lastPathComponent }
    /// The view of a base; the editor has none of its own.
    public static var base: ((URL, String?) -> UIView)? { didSet { hasBases = base != nil } }
    /// Heights are measured on other threads.
    nonisolated(unsafe) static private(set) var hasBases = false

    public static var options = FileOptions() {
        didSet {
            guard options != oldValue else { return }
            onOptions(options)
            NotificationCenter.default.post(name: changed, object: nil)
        }
    }
    public static var onOptions: (FileOptions) -> Void = { _ in }
    static let changed = Notification.Name("sunderstone.files.options")

    /// Whoever plays, the others are silent.
    static weak var playing: (any FileBody)? { didSet { if let oldValue, oldValue !== playing { oldValue.pause() } } }

    /// The system's sheet.
    public static func share(_ things: [Any], from view: UIView) {
        guard let c = view.controller else { return }
        let a = UIActivityViewController(activityItems: things, applicationActivities: nil)
        a.popoverPresentationController?.sourceView = view
        a.popoverPresentationController?.sourceRect = view.bounds
        c.present(a, animated: true)
    }
}

extension UIView {
    /// The controller whose view this is in.
    var controller: UIViewController? {
        var r: UIResponder? = self
        while let now = r {
            if let c = now as? UIViewController { return c }
            r = now.next
        }
        return nil
    }
}
#endif
