#if os(macOS)
// larch:// links (and safire:// ones from before the rename): plugin
// handlers and tasks (docs/spec-app.md §1.5).

public import Foundation

@MainActor
public final class URLRouter {
    public static let shared = URLRouter()

    /// `larch://plugin/<id>/<path>?query`: the plugin manager's handler.
    public var pluginHandler: ((URL) -> Bool)?
    /// `larch://task/<blockId>`: show the task in its note.
    public var taskHandler: ((String) -> Void)?

    public func handle(_ url: URL) {
        // `safire://`: links made before the app was renamed (reminders
        // made then carry them).
        guard let scheme = url.scheme?.lowercased(), scheme == "larch" || scheme == "safire" else { return }
        let host = url.host(percentEncoded: false)?.lowercased()
        if host == "plugin", pluginHandler?(url) == true { return }
        if host == "task", let id = URLRouter.blockID(url) {
            taskHandler?(id)
        }
    }

    /// The block id of `larch://task/<id>`: ASCII letters, digits and "-".
    static func blockID(_ url: URL) -> String? {
        var id = url.path(percentEncoded: false)
        while id.hasPrefix("/") { id.removeFirst() }
        while id.hasSuffix("/") { id.removeLast() }
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return id
    }
}
#endif
