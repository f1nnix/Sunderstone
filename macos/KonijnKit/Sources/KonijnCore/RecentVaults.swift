// The vaults opened on this device, newest first, for the vault picker.

public import Foundation

public struct RecentVault: Codable, Hashable, Sendable, Identifiable {
    public var location: VaultLocation
    public var name: String
    /// Its folder when it was last opened (two bookmarks of one folder are
    /// one vault).
    public var path: String

    public var id: String { path }

    public init(location: VaultLocation, name: String, path: String) {
        self.location = location
        self.name = name
        self.path = path
    }
}

public struct RecentVaults: Codable, Equatable, Sendable {
    public static let limit = 8
    public private(set) var vaults: [RecentVault]

    public init(_ vaults: [RecentVault] = []) {
        self.vaults = vaults
    }

    /// `vault` was opened: it comes first, once.
    public mutating func opened(_ vault: RecentVault) {
        vaults.removeAll { $0.path == vault.path || $0.location == vault.location }
        vaults.insert(vault, at: 0)
        if vaults.count > Self.limit { vaults.removeLast(vaults.count - Self.limit) }
    }

    /// Off the list (the vault itself stays where it is).
    public mutating func remove(_ id: RecentVault.ID) {
        vaults.removeAll { $0.id == id }
    }
}
