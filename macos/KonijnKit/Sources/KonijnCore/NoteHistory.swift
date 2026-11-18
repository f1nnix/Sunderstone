// Back and Forward: the notes opened, in order, for both platforms.

public import Foundation

public struct NoteHistory: Sendable, Equatable {
    public private(set) var urls: [URL] = []
    public private(set) var index = -1

    public init() {}

    public var current: URL? { urls.indices.contains(index) ? urls[index] : nil }

    /// A note was opened (not by Back or Forward): what was ahead is dropped.
    public mutating func record(_ url: URL) {
        if current == url { return }
        urls = Array(urls.prefix(index + 1))
        urls.append(url)
        index = urls.count - 1
    }

    /// The note `d` steps back (-1) or forward (1) that still exists, which
    /// becomes the current one; nil if there is none.
    public mutating func step(_ d: Int, exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }) -> URL? {
        var i = index + d
        while i >= 0, i < urls.count {
            if exists(urls[i]) {
                index = i
                return urls[i]
            }
            i += d
        }
        return nil
    }

    public func canStep(_ d: Int, exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) }) -> Bool {
        var copy = self
        return copy.step(d, exists: exists) != nil
    }

    /// A note or folder moved: entries for it (or under it) follow.
    public mutating func remap(from old: URL, to new: URL) {
        let o = old.standardizedFileURL.path(percentEncoded: false)
        let n = new.standardizedFileURL.path(percentEncoded: false)
        urls = urls.map { u in
            let p = u.standardizedFileURL.path(percentEncoded: false)
            if p == o { return new }
            if p.hasPrefix(o.hasSuffix("/") ? o : o + "/") { return URL(filePath: n + p.dropFirst(o.count)) }
            return u
        }
    }

    /// A note or folder is gone: its entries go; the last one left is current.
    public mutating func remove(_ url: URL) {
        let p = url.path(percentEncoded: false)
        urls.removeAll { $0.path(percentEncoded: false) == p || $0.path(percentEncoded: false).hasPrefix(p + "/") }
        index = urls.count - 1
    }

    public mutating func clear() {
        urls = []
        index = -1
    }
}
