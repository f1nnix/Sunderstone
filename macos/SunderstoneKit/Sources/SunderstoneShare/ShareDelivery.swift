// What was shared, put into a folder of notes: Markdown as a note, any other
// file as it is, texts and links as a note of their own. Nothing in the
// folder is ever replaced.

public import Foundation

public struct ShareDelivery: Sendable {
    /// Where things go, and what a note without a name is called.
    public let folder: URL
    public let untitled: String

    public init(folder: URL, untitled: String) {
        self.folder = folder
        self.untitled = untitled
    }

    /// What is in the folder now, in the order it came, and whether any of
    /// it wasn't before; the names of what couldn't be put there.
    public struct Result: Equatable, Sendable {
        public var made: [URL] = []
        public var isNew = false
        public var failed: [String] = []
        public init() {}
    }

    public func deliver(_ parts: [SharedPart], from parcel: URL) -> Result {
        var r = Result()
        for case .file(let path) in parts { take(parcel.appending(path: path), into: &r) }
        if let note = ShareNames.note(of: parts) {
            put(note.name ?? untitled, into: &r) { try write(note.text, named: note.name ?? untitled) }
        }
        return r
    }

    public func deliver(_ file: URL) -> Result {
        var r = Result()
        take(file, into: &r)
        return r
    }

    private func take(_ file: URL, into r: inout Result) {
        put(file.lastPathComponent, into: &r) { try copy(file) }
    }

    private func put(_ name: String, into r: inout Result, _ make: () throws -> (url: URL, taken: Bool)) {
        do {
            let to = try make()
            r.made.append(to.url)
            if !to.taken { r.isNew = true }
        } catch { r.failed.append(name) }
    }

    /// The same file shared again is the one already there. Coordinated, as
    /// iCloud Drive wants it: a file that is only in the cloud comes first.
    private func copy(_ file: URL) throws -> (url: URL, taken: Bool) {
        var name = ShareNames.file(file.lastPathComponent) ?? untitled
        if ShareNames.isMarkdown(name) { name = (name as NSString).deletingPathExtension + ".md" }
        return try coordinated(reading: file) { from in
            let to = free(name) { FileManager.default.contentsEqual(atPath: path(from), andPath: path($0)) }
            if to.taken { return to }
            try coordinated(writing: to.url) { u in
                try FileManager.default.copyItem(at: from, to: u)
                // It came now, whenever it was written.
                try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: path(u))
            }
            return to
        }
    }

    private func write(_ text: String, named name: String) throws -> (url: URL, taken: Bool) {
        let data = Data(text.utf8)
        let to = free(name + ".md") { (try? Data(contentsOf: $0)) == data }
        if !to.taken { try coordinated(writing: to.url) { try data.write(to: $0, options: .withoutOverwriting) } }
        return to
    }

    /// `name`, else `name 1`, `name 2`…; `taken`: the one there is `same`.
    private func free(_ name: String, same: (URL) -> Bool) -> (url: URL, taken: Bool) {
        let ext = (name as NSString).pathExtension, stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var n = 0
        while true {
            let u = folder.appending(path: (n == 0 ? stem : "\(stem) \(n)") + (ext.isEmpty ? "" : "." + ext))
            if !FileManager.default.fileExists(atPath: path(u)) { return (u, false) }
            if same(u) { return (u, true) }
            n += 1
        }
    }

    private func path(_ u: URL) -> String { u.path(percentEncoded: false) }

    private func coordinated<T>(reading u: URL, _ body: (URL) throws -> T) throws -> T {
        var failure: NSError?, result: Swift.Result<T, any Error>?
        NSFileCoordinator().coordinate(readingItemAt: u, options: .withoutChanges, error: &failure) { at in result = Swift.Result { try body(at) } }
        guard let result else { throw failure ?? CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private func coordinated(writing u: URL, _ body: (URL) throws -> Void) throws {
        var failure: NSError?, result: Swift.Result<Void, any Error>?
        NSFileCoordinator().coordinate(writingItemAt: u, options: .forReplacing, error: &failure) { at in result = Swift.Result { try body(at) } }
        guard let result else { throw failure ?? CocoaError(.fileWriteUnknown) }
        try result.get()
    }
}
