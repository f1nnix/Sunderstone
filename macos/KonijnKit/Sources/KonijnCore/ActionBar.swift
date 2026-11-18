// The actions the user keeps at hand — iOS's bar under the notes: which,
// and in what order. Ids are commands' (AppCommands, plugins' commands,
// `list.search`). One whose command isn't there now (its plugin not loaded
// yet, or gone) keeps its place and isn't shown.

public import Foundation

public struct ActionBar: Equatable, Sendable {
    public var ids: [String]

    /// Search, the palette and a new note (in the vault's root).
    public static let defaults = ["list.search", "file.command-palette", "file.new-note"]

    public init(ids: [String] = ActionBar.defaults) {
        var seen = Set<String>()
        self.ids = ids.filter { seen.insert($0).inserted }
    }

    /// The bar's actions that are there now, in the bar's order.
    public func shown<T>(_ available: [T], id: (T) -> String) -> [T] {
        let byID = Dictionary(available.map { (id($0), $0) }, uniquingKeysWith: { a, _ in a })
        return ids.compactMap { byID[$0] }
    }

    /// The actions there are that the bar doesn't have, as listed.
    public func others<T>(_ available: [T], id: (T) -> String) -> [T] {
        let have = Set(ids)
        return available.filter { !have.contains(id($0)) }
    }

    /// Add an action at the end.
    public mutating func add(_ id: String) {
        if !ids.contains(id) { ids.append(id) }
    }

    public mutating func remove(_ id: String) {
        ids.removeAll { $0 == id }
    }

    /// The shown actions, in a new order: they take the places the shown
    /// ones had, and the hidden ones keep theirs.
    public mutating func reorder(_ shown: [String]) {
        let moving = Set(shown)
        guard moving.count == shown.count, moving.isSubset(of: ids) else { return }
        var next = shown.makeIterator()
        ids = ids.map { moving.contains($0) ? next.next()! : $0 }
    }

    // MARK: Kept per device

    public static let defaultsKey = "KonijnActionBar"

    public static func load(_ defaults: UserDefaults = .standard) -> ActionBar {
        ActionBar(ids: defaults.stringArray(forKey: defaultsKey) ?? ActionBar.defaults)
    }

    public func save(_ defaults: UserDefaults = .standard) {
        if ids == ActionBar.defaults { defaults.removeObject(forKey: Self.defaultsKey) } else { defaults.set(ids, forKey: Self.defaultsKey) }
    }
}
