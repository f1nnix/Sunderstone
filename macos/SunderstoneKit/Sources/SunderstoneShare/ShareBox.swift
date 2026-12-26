// What other apps share with Sunderstone, on its way into the folder of notes.
// The share extension can't reach that folder, so it leaves a parcel in a box
// both it and the app can open, and the app takes it from there. Foundation
// only: an extension is given little memory.

public import Foundation

/// A piece of what was shared.
public enum SharedPart: Codable, Equatable, Sendable {
    /// A file, by its path in the parcel.
    case file(String)
    case text(String)
    case link(URL, title: String?)
}

public struct ShareBox: Sendable {
    /// The App Group of the app and its extension.
    public static let group = "group.com.sunderstone.app"
    private static let list = "parts.json"
    public let folder: URL

    public init(folder: URL) { self.folder = folder }

    /// The one the app and its extension share; nil where the app isn't
    /// signed for it.
    public static var common: ShareBox? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group).map { ShareBox(folder: $0.appending(path: "Shared", directoryHint: .isDirectory)) }
    }

    /// A parcel being packed: the app doesn't see it until it is sent.
    public struct Parcel: Sendable {
        public let folder: URL
        fileprivate let id: String
        public private(set) var parts: [SharedPart] = []

        fileprivate init(in box: URL) throws {
            // By time, so they are taken in the order they were sent.
            id = "\(Int(Date().timeIntervalSince1970 * 1000))-\(UUID().uuidString)"
            folder = box.appending(path: "." + id, directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        public mutating func add(_ part: SharedPart) { parts.append(part) }

        /// A copy of a file; each has a folder of its own, so two of one
        /// name are both kept.
        public mutating func add(file: URL, named name: String? = nil) throws {
            let to = try place(name ?? file.lastPathComponent)
            try FileManager.default.copyItem(at: file, to: to.url)
            parts.append(.file(to.path))
        }

        public mutating func add(data: Data, named name: String) throws {
            let to = try place(name)
            try data.write(to: to.url)
            parts.append(.file(to.path))
        }

        private func place(_ name: String) throws -> (url: URL, path: String) {
            let path = "\(parts.count)/\(ShareNames.file(name) ?? "file")"
            let url = folder.appending(path: path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return (url, path)
        }
    }

    public func pack() throws -> Parcel { try Parcel(in: folder) }

    public func send(_ p: Parcel) throws {
        try JSONEncoder().encode(p.parts).write(to: p.folder.appending(path: Self.list))
        try FileManager.default.moveItem(at: p.folder, to: folder.appending(path: p.id, directoryHint: .isDirectory))
    }

    public func drop(_ p: Parcel) { try? FileManager.default.removeItem(at: p.folder) }

    /// The parcels that wait, the first one sent first.
    public func waiting() -> [(folder: URL, parts: [SharedPart])] {
        let all = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        return all.sorted { $0.lastPathComponent < $1.lastPathComponent }.compactMap { dir in
            guard let data = try? Data(contentsOf: dir.appending(path: Self.list)), let parts = try? JSONDecoder().decode([SharedPart].self, from: data) else { return nil }
            return (dir, parts)
        }
    }
}
