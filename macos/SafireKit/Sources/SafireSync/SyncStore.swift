// Safire's record of the reminders it created: which task each one mirrors
// and the state both sides last agreed on (the base of the three-way sync).
// Rust `tasks/store.rs`, same file format and location:
//
//     ~/Library/Application Support/Safire/Reminders/<16-hex FNV-1a-64 of the vault path>.json
//
// written atomically. Keyed by the vault's path; a vault that was renamed or
// moved on the same volume is recognised by its folder identity
// (`vault_id`), so its links aren't lost (which would duplicate every
// reminder).

public import Foundation
public import SafireCore
public import SafireMarkdown
import Darwin

/// A task ↔ reminder pair and its last synced state.
public struct SyncLink: Sendable, Hashable, Codable {
    /// EKReminder `calendarItemIdentifier`.
    public var reminder: String
    /// `calendarItemExternalIdentifier`, used if the identifier changes.
    public var external: String?
    /// The list the reminder is in.
    public var list: String
    /// The note the task was last seen in, relative to the vault.
    public var path: String
    /// Whitespace-normalized.
    public var title: String
    public var day: LocalDate?
    public var done: Bool
    /// EventKit priority class: 0 none, 1 high, 5 medium, 9 low.
    public var priority: Int
    /// When the task was first found missing from the notes (unix seconds).
    public var mdMissingSince: Int64?
    /// When the reminder was first found missing.
    public var remMissingSince: Int64?

    public init(
        reminder: String, external: String? = nil, list: String, path: String, title: String, day: LocalDate? = nil,
        done: Bool = false, priority: Int = 0, mdMissingSince: Int64? = nil, remMissingSince: Int64? = nil
    ) {
        self.reminder = reminder
        self.external = external
        self.list = list
        self.path = path
        self.title = title
        self.day = day
        self.done = done
        self.priority = priority
        self.mdMissingSince = mdMissingSince
        self.remMissingSince = remMissingSince
    }

    enum CodingKeys: String, CodingKey {
        case reminder, external, list, path, title, day, done, priority
        case mdMissingSince = "md_missing_since"
        case remMissingSince = "rem_missing_since"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        reminder = try c.decode(String.self, forKey: .reminder)
        external = try c.decodeIfPresent(String.self, forKey: .external)
        list = try c.decode(String.self, forKey: .list)
        path = try c.decode(String.self, forKey: .path)
        title = try c.decode(String.self, forKey: .title)
        // chrono writes `NaiveDate` as "YYYY-MM-DD".
        day = try c.decodeIfPresent(String.self, forKey: .day).flatMap { LocalDate($0) }
        done = try c.decode(Bool.self, forKey: .done)
        priority = try c.decode(Int.self, forKey: .priority)
        mdMissingSince = try c.decodeIfPresent(Int64.self, forKey: .mdMissingSince)
        remMissingSince = try c.decodeIfPresent(Int64.self, forKey: .remMissingSince)
    }

    /// Every key, with `null`s, like serde writes it.
    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(reminder, forKey: .reminder)
        try c.encode(external, forKey: .external)
        try c.encode(list, forKey: .list)
        try c.encode(path, forKey: .path)
        try c.encode(title, forKey: .title)
        try c.encode(day?.description, forKey: .day)
        try c.encode(done, forKey: .done)
        try c.encode(priority, forKey: .priority)
        try c.encode(mdMissingSince, forKey: .mdMissingSince)
        try c.encode(remMissingSince, forKey: .remMissingSince)
    }
}

/// The links of one vault.
public struct SyncStore: Sendable, Equatable, Codable {
    public var version = 1
    /// The vault's canonical path (symlinks resolved, as Rust's `canonicalize`).
    public var vault: String
    /// The vault folder's identity, to follow renames and moves.
    public var vaultID: FileID?
    /// The Reminders list new reminders go to.
    public var list: String?
    /// Block id → link.
    public var links: [String: SyncLink] = [:]
    /// Block id → the list the task was planned into (from the planner),
    /// until the reminder is created or moved there.
    public var listChoices: [String: String] = [:]
    /// Where `save` writes (`nil`: in memory only).
    public private(set) var file: URL?
    /// The file of a renamed vault's store, removed once saved under the new name.
    var adopted: URL?

    /// An empty store kept in memory only (tests, the self-test).
    public init(vault: String) {
        self.vault = vault
    }

    enum CodingKeys: String, CodingKey {
        case version, vault, list, links
        case vaultID = "vault_id"
        case listChoices = "list_choices"
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decodeIfPresent(Int.self, forKey: .version) ?? 1
        vault = try c.decodeIfPresent(String.self, forKey: .vault) ?? ""
        vaultID = try c.decodeIfPresent(FileID.self, forKey: .vaultID)
        list = try c.decodeIfPresent(String.self, forKey: .list)
        links = try c.decodeIfPresent([String: SyncLink].self, forKey: .links) ?? [:]
        listChoices = try c.decodeIfPresent([String: String].self, forKey: .listChoices) ?? [:]
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(version, forKey: .version)
        try c.encode(vault, forKey: .vault)
        try c.encode(vaultID, forKey: .vaultID)
        try c.encode(list, forKey: .list)
        try c.encode(links, forKey: .links)
        try c.encode(listChoices, forKey: .listChoices)
    }

    /// `~/Library/Application Support/Safire/Reminders/`, or `nil` for
    /// scripted and test runs (`SupportFolder.ephemeral`), which keep their
    /// store in memory.
    public static var defaultDirectory: URL? {
        SupportFolder.ephemeral ? nil : SupportFolder.root.appending(path: "Reminders", directoryHint: .isDirectory)
    }

    /// The store for `vault` (empty if there is none yet).
    public static func load(vault: URL) -> SyncStore {
        load(in: defaultDirectory, vault: vault)
    }

    /// The store for `vault` in `directory` (`nil`: a store in memory).
    public static func load(in directory: URL?, vault: URL) -> SyncStore {
        let path = canonicalPath(vault)
        let vaultID = (try? Stamp.of(vault))?.id
        guard let directory else {
            var store = SyncStore(vault: path)
            store.vaultID = vaultID
            return store
        }
        let file = directory.appending(path: fileName(forVaultPath: path))
        var adopted: URL?
        var store = read(file)
        if store == nil, let vaultID {
            // The vault may have been renamed or moved: same folder, new path.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))) ?? []
            for name in names.sorted() {
                let other = directory.appending(path: name)
                if let s = read(other), s.vaultID == vaultID, !FileManager.default.fileExists(atPath: s.vault) {
                    adopted = other
                    store = s
                    break
                }
            }
        }
        var result = store ?? SyncStore(vault: path)
        result.version = 1
        result.vault = path
        result.vaultID = vaultID
        result.file = file
        result.adopted = adopted
        return result
    }

    private static func read(_ url: URL) -> SyncStore? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(SyncStore.self, from: data)
    }

    /// Make `list` the one new reminders go to. The reminders in the old one
    /// move there too (on the next pass); those planned into a list of their
    /// own stay put.
    public mutating func setDefaultList(_ list: String) {
        let old = self.list
        self.list = list
        guard let old, old != list else { return }
        for (id, link) in links where link.list == old && listChoices[id] == nil {
            listChoices[id] = list
        }
    }

    /// Write atomically (temp file + rename). A store in memory isn't written.
    public func save() throws {
        guard let file else { return }
        let dir = file.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        let tmp = dir.appending(path: file.lastPathComponent + ".tmp-\(getpid())")
        try data.write(to: tmp)
        guard rename(tmp.path(percentEncoded: false), file.path(percentEncoded: false)) == 0 else {
            let err = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            try? FileManager.default.removeItem(at: tmp)
            throw err
        }
        if let adopted, pathKey(adopted) != pathKey(file) {
            try? FileManager.default.removeItem(at: adopted)
        }
    }

    /// `<16 hex digits>.json`.
    static func fileName(forVaultPath path: String) -> String {
        let hex = String(fnv1a(path.utf8), radix: 16)
        return String(repeating: "0", count: max(0, 16 - hex.count)) + hex + ".json"
    }

    /// FNV-1a 64: stable across versions (unlike `Hasher`), and what the
    /// Rust app uses.
    static func fnv1a(_ bytes: some Sequence<UInt8>) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in bytes {
            h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3
        }
        return h
    }

    /// The path the kernel resolves `url` to (Rust `canonicalize`), so the
    /// file name matches the Rust app's for the same vault.
    static func canonicalPath(_ url: URL) -> String {
        let p = pathKey(url)
        guard let resolved = realpath(p, nil) else { return p }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}
