#if os(macOS)
// konijn:// links (and larch:// and safire:// ones from before the renames): plugin
// handlers and tasks (docs/spec-app.md §1.5).

public import Foundation

@MainActor
public final class URLRouter {
    public static let shared = URLRouter()

    /// `konijn://plugin/<id>/<path>?query`: the plugin manager's handler.
    public var pluginHandler: ((URL) -> Bool)? {
        didSet { replay() }
    }
    /// `konijn://task/<blockId>`: show the task in its note.
    public var taskHandler: ((String) -> Void)? {
        didSet { replay() }
    }
    /// Links that came before their handler was set (a link that launched
    /// the app arrives before the window and plugins exist).
    private var waiting: [URL] = []

    public func handle(_ url: URL) {
        // `larch://`, `safire://`: links made under the app's older names
        // (reminders made then carry them).
        guard let scheme = url.scheme?.lowercased(), ["konijn", "larch", "safire"].contains(scheme) else { return }
        let host = url.host(percentEncoded: false)?.lowercased()
        if host == "plugin" {
            guard let pluginHandler else { return waiting.append(url) }
            if pluginHandler(url) { return }
        }
        if host == "task", let id = URLRouter.blockID(url) {
            guard let taskHandler else { return waiting.append(url) }
            taskHandler(id)
        }
    }

    private func replay() {
        let links = waiting
        waiting = []
        links.forEach(handle)
    }

    /// The block id of `konijn://task/<id>`: ASCII letters, digits and "-".
    static func blockID(_ url: URL) -> String? {
        var id = url.path(percentEncoded: false)
        while id.hasPrefix("/") { id.removeFirst() }
        while id.hasSuffix("/") { id.removeLast() }
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return id
    }
}
#endif
