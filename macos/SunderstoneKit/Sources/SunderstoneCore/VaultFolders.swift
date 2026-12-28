// The folders where the app keeps vaults of its own, one folder per vault:
// On My iPhone ▸ Sunderstone (the app's Documents folder) and iCloud Drive ▸
// Sunderstone (the Documents folder of its iCloud container, which a Mac shows in
// Finder's iCloud Drive too). And how a vault's place reads, as Files names
// it.

public import Foundation

public enum VaultFolders {
    /// The app's iCloud container (its entitlements name it).
    public static let iCloudContainer = "iCloud.com.sunderstone.Sunderstone"

    /// On My iPhone ▸ Sunderstone.
    public static var local: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    /// iCloud Drive ▸ Sunderstone, or nil when iCloud Drive is off (or the app
    /// has no container). Blocks the first time, while iCloud sets the
    /// container up: call it off the main thread. `SUNDERSTONE_ICLOUD_ROOT`
    /// stands in for it (a simulator has no iCloud account; checks).
    public static func iCloud() -> URL? {
        let fm = FileManager.default
        if let root = ProcessInfo.processInfo.environment["SUNDERSTONE_ICLOUD_ROOT"], !root.isEmpty {
            let url = URL(filePath: root, directoryHint: .isDirectory)
            try? fm.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }
        guard let container = fm.url(forUbiquityContainerIdentifier: iCloudContainer) else { return nil }
        let documents = container.appending(path: "Documents", directoryHint: .isDirectory)
        try? fm.createDirectory(at: documents, withIntermediateDirectories: true)
        return documents
    }

    /// The vaults in `parent`: its folders, by name, in Files' order.
    public static func vaults(in parent: URL) -> [String] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: parent.path(percentEncoded: false))) ?? []
        return names.filter { name in
            var isDir: ObjCBool = false
            return !isHidden(name)
                && fm.fileExists(atPath: parent.appending(path: name).path(percentEncoded: false), isDirectory: &isDir)
                && isDir.boolValue
        }.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }

    /// A new, empty vault named `name` (trimmed) in `parent`: its folder's
    /// name.
    public static func create(_ name: String, in parent: URL) throws -> String {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { throw VaultFolderError.emptyName }
        guard !name.hasPrefix("."), !name.contains("/"), !name.contains(":") else { throw VaultFolderError.invalidName(name) }
        let fm = FileManager.default
        let taken = (try? fm.contentsOfDirectory(atPath: parent.path(percentEncoded: false))) ?? []
        // iCloud Drive (and the Mac) don't tell "Notes" from "notes".
        guard !taken.contains(where: { $0.lowercased() == name.lowercased() || CloudFiles.placeholderTarget($0)?.lowercased() == name.lowercased() }) else {
            throw VaultFolderError.exists(name)
        }
        try fm.createDirectory(at: parent.appending(path: name, directoryHint: .isDirectory), withIntermediateDirectories: true)
        return name
    }

    /// Where the folder at `path` is, as Files names it: "iCloud Drive ▸
    /// Writer", "On My iPhone ▸ Sunderstone", or "Files" for other places
    /// (another provider's). The vault's own folder isn't part of
    /// it. `local` is the app's Documents folder; `device` "iPhone" or
    /// "iPad".
    public static func place(of path: String, local: String, device: String) -> String {
        var parts = path.split(separator: "/").map(String.init)
        parts.removeLast()
        if let i = parts.firstIndex(of: "Mobile Documents"), i + 1 < parts.count {
            var shown = ["iCloud Drive"]
            let container = parts[i + 1]
            var rest = Array(parts[(i + 2)...])
            if container != "com~apple~CloudDocs" {
                // An app's own folder (iCloud~com~example~writer/Documents): its name.
                shown.append(container == "iCloud~com~sunderstone~Sunderstone" ? "Sunderstone" : appName(container))
                if rest.first == "Documents" { rest.removeFirst() }
            }
            return (shown + rest).joined(separator: " ▸ ")
        }
        let documents = local.split(separator: "/").map(String.init)
        if parts.count >= documents.count, Array(parts.prefix(documents.count)) == documents {
            return (["On My \(device)", "Sunderstone"] + parts.dropFirst(documents.count)).joined(separator: " ▸ ")
        }
        // In another app's folder there (or the folder itself), or in this
        // app's before an install moved it: which app can't be told.
        if localName(ofPath: path + "/x") != nil { return "On My \(device)" }
        return "Files"
    }

    /// The vault (its path under the folder) in an app's Documents folder
    /// that `path` names, nil if it isn't in one. Older builds remembered
    /// vaults there by path, which goes stale: the app's folder moves
    /// between installs.
    public static func localName(ofPath path: String) -> String? {
        let parts = path.split(separator: "/").map(String.init)
        guard let i = parts.firstIndex(of: "Application"), i >= 2,
              parts[i - 2] == "Containers", parts[i - 1] == "Data",
              i + 2 < parts.count, parts[i + 2] == "Documents", i + 3 < parts.count else { return nil }
        return parts[(i + 3)...].joined(separator: "/")
    }

    /// "iCloud~com~example~writer" → "Writer".
    static func appName(_ container: String) -> String {
        let last = container.split(separator: "~").last.map(String.init) ?? container
        return last.prefix(1).uppercased() + last.dropFirst()
    }
}

public enum VaultFolderError: Error, Equatable, Sendable, LocalizedError {
    case emptyName
    case invalidName(String)
    case exists(String)

    public var errorDescription: String? {
        switch self {
        case .emptyName: "A vault needs a name."
        case .invalidName: "A vault’s name can’t start with a dot or have “/” or “:” in it."
        case .exists(let name): "There’s already a vault called “\(name)” there."
        }
    }
}
