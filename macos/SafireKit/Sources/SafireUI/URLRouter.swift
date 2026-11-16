// safire:// links: plugin handlers and tasks (docs/spec-app.md §1.5).

public import Foundation

@MainActor
public final class URLRouter {
    public static let shared = URLRouter()

    /// `safire://plugin/<id>/<path>?query`: the plugin manager's handler.
    public var pluginHandler: ((URL) -> Bool)?
    /// `safire://task/<blockId>`: show the task in its note.
    public var taskHandler: ((String) -> Void)?

    public func handle(_ url: URL) {
        guard url.scheme?.lowercased() == "safire" else { return }
        let host = url.host(percentEncoded: false)?.lowercased()
        if host == "plugin", pluginHandler?(url) == true { return }
        if host == "task", let id = URLRouter.blockID(url) {
            taskHandler?(id)
        }
    }

    /// The block id of `safire://task/<id>`: ASCII letters, digits and "-".
    static func blockID(_ url: URL) -> String? {
        var id = url.path(percentEncoded: false)
        while id.hasPrefix("/") { id.removeFirst() }
        while id.hasSuffix("/") { id.removeLast() }
        guard !id.isEmpty, id.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else { return nil }
        return id
    }
}
