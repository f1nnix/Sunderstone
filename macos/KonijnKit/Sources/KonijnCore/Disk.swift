// Reading and writing note files.
//
// * Reads retry while another program is still writing the file, so a
//   half-written note is never loaded.
// * The text format (UTF-8 BOM, CRLF line endings) is detected on read and
//   restored on write, so notes keep their bytes the way other tools wrote
//   them. Files that are not valid UTF-8 are flagged so they are never saved
//   back (that would corrupt them).
// * Writes are atomic and go through FileManager's replaceItemAt, the system
//   "safe save" that also keeps the file's creation date, permissions and
//   extended attributes (Finder tags).
// * Reads and writes can be coordinated (NSFileCoordinator, `coordinated`):
//   on iOS vaults live in iCloud Drive or File Provider folders (OpenCloud
//   and the like), where coordination downloads a file that is only a
//   placeholder before it is read and tells the provider about a write.
//   It is off for now everywhere: on the iOS simulator many concurrent
//   coordinated writes (the sync tests) sometimes stall for seconds. The
//   iOS app turns it on once that is understood and checked on a device.

public import Foundation
import Darwin

/// Identity of a file that survives renames and moves within a volume.
/// Encoded as `[dev, ino]`, like the Rust app's `(u64, u64)`.
public struct FileID: Hashable, Sendable, Codable {
    public var dev: UInt64
    public var ino: UInt64

    public init(dev: UInt64, ino: UInt64) {
        self.dev = dev
        self.ino = ino
    }

    public init(from decoder: any Decoder) throws {
        var c = try decoder.unkeyedContainer()
        dev = try c.decode(UInt64.self)
        ino = try c.decode(UInt64.self)
    }

    public func encode(to encoder: any Encoder) throws {
        var c = encoder.unkeyedContainer()
        try c.encode(dev)
        try c.encode(ino)
    }
}

/// A cheap fingerprint of a file's state on disk.
///
/// It changes whenever the file is written, replaced or touched: `ctime`
/// cannot be set by user tools, so even writers that restore `mtime`
/// (rsync -t, some sync clients) are noticed.
public struct Stamp: Hashable, Sendable {
    public var dev: UInt64
    public var ino: UInt64
    public var length: UInt64
    public var mtime: timespec
    public var ctime: timespec

    public var id: FileID { FileID(dev: dev, ino: ino) }

    /// Modification time in seconds since 1970.
    public var modified: Double { Double(mtime.tv_sec) + Double(mtime.tv_nsec) / 1e9 }

    /// The stamp of the file at `url` (following symlinks).
    public static func of(_ url: URL) throws -> Stamp {
        var st = stat()
        guard stat(url.path(percentEncoded: false), &st) == 0 else {
            throw CocoaError(.fileReadNoSuchFile, userInfo: [NSFilePathErrorKey: url.path(percentEncoded: false)])
        }
        return Stamp(st)
    }

    init(_ st: stat) {
        dev = UInt64(bitPattern: Int64(st.st_dev))
        ino = st.st_ino
        length = UInt64(st.st_size)
        mtime = st.st_mtimespec
        ctime = st.st_ctimespec
    }

    public static func == (a: Stamp, b: Stamp) -> Bool {
        a.dev == b.dev && a.ino == b.ino && a.length == b.length
            && a.mtime.tv_sec == b.mtime.tv_sec && a.mtime.tv_nsec == b.mtime.tv_nsec
            && a.ctime.tv_sec == b.ctime.tv_sec && a.ctime.tv_nsec == b.ctime.tv_nsec
    }

    public func hash(into h: inout Hasher) {
        h.combine(dev)
        h.combine(ino)
        h.combine(length)
        h.combine(mtime.tv_sec)
        h.combine(mtime.tv_nsec)
        h.combine(ctime.tv_sec)
        h.combine(ctime.tv_nsec)
    }
}

/// How the text was stored, so it can be written back the same way.
public struct TextFormat: Equatable, Sendable {
    public var bom = false
    public var crlf = false

    public init(bom: Bool = false, crlf: Bool = false) {
        self.bom = bom
        self.crlf = crlf
    }
}

public struct NoteFile: Sendable {
    /// Text with "\n" line endings and no BOM.
    public var text: String
    public var format: TextFormat
    /// The bytes were not valid UTF-8; `text` is a lossy rendering and must
    /// not be written back.
    public var lossy: Bool
    public var stamp: Stamp
}

public enum Disk {
    static let bom: [UInt8] = [0xEF, 0xBB, 0xBF]

    /// Whether note reads, writes and deletions are coordinated.
    nonisolated(unsafe) public static var coordinated = false

    /// The app's own vault presenter, handed to the coordinator. The system
    /// may still tell a folder's presenter about the app's own writes inside
    /// it; the workspace compares stamps, so such an echo changes nothing.
    nonisolated(unsafe) public static weak var presenter: (any NSFilePresenter)?

    /// Run `body` with coordinated access to `url` (if `coordinated`).
    static func coordinate<T>(_ url: URL, writing: NSFileCoordinator.WritingOptions? = nil, coordinated: Bool,
                              presenter: (any NSFilePresenter)?, _ body: (URL) throws -> T) throws -> T {
        guard coordinated else { return try body(url) }
        var failure: NSError?
        var result: Result<T, any Error>?
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        if let writing {
            coordinator.coordinate(writingItemAt: url, options: writing, error: &failure) { url in result = Result { try body(url) } }
        } else {
            coordinator.coordinate(readingItemAt: url, options: [], error: &failure) { url in result = Result { try body(url) } }
        }
        if let failure { throw failure }
        guard let result else { throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path(percentEncoded: false)]) }
        return try result.get()
    }

    public static func decode(_ data: Data) -> (text: String, format: TextFormat, lossy: Bool) {
        var bytes = data[...]
        let hasBOM = bytes.starts(with: bom)
        if hasBOM { bytes = bytes.dropFirst(3) }
        var text: String
        var lossy = false
        if let s = String(validating: bytes, as: UTF8.self) {
            text = s
        } else {
            text = String(decoding: bytes, as: UTF8.self)
            lossy = true
        }
        let crlf = text.utf8.contains(13) && text.contains("\r\n")
        if crlf { text = text.replacing("\r\n", with: "\n") }
        return (text, TextFormat(bom: hasBOM, crlf: crlf), lossy)
    }

    public static func encode(_ text: String, _ format: TextFormat) -> Data {
        let body = format.crlf ? text.replacing("\n", with: "\r\n") : text
        var data = Data()
        data.reserveCapacity(body.utf8.count + 3)
        if format.bom { data.append(contentsOf: bom) }
        data.append(contentsOf: body.utf8)
        return data
    }

    /// Read a note. If the file changes while it is being read (another
    /// program is writing it), wait a moment and read again.
    public static func readNote(_ url: URL) throws -> NoteFile {
        try readNote(url, coordinated: coordinated, presenter: presenter)
    }

    static func readNote(_ url: URL, coordinated: Bool, presenter: (any NSFilePresenter)?) throws -> NoteFile {
        try coordinate(url, coordinated: coordinated, presenter: presenter) { try readNoteNow($0) }
    }

    private static func readNoteNow(_ url: URL) throws -> NoteFile {
        var last: (Data, Stamp)?
        for attempt in 0..<6 {
            let before = try Stamp.of(url)
            let data = try Data(contentsOf: url)
            let after = try Stamp.of(url)
            last = (data, after)
            if before == after && after.length == UInt64(data.count) { break }
            usleep(useconds_t(10_000 * (attempt + 1)))
        }
        let (data, stamp) = last!
        let (text, format, lossy) = decode(data)
        return NoteFile(text: text, format: format, lossy: lossy, stamp: stamp)
    }

    /// Write a note atomically and return its new stamp.
    @discardableResult
    public static func writeNote(_ url: URL, text: String, format: TextFormat) throws -> Stamp {
        try writeNote(url, text: text, format: format, coordinated: coordinated, presenter: presenter)
    }

    @discardableResult
    static func writeNote(_ url: URL, text: String, format: TextFormat, coordinated: Bool, presenter: (any NSFilePresenter)?) throws -> Stamp {
        let data = encode(text, format)
        return try coordinate(url, writing: .forReplacing, coordinated: coordinated, presenter: presenter) { try writeNow($0, data) }
    }

    private static func writeNow(_ url: URL, _ data: Data) throws -> Stamp {
        let fm = FileManager.default
        if fm.fileExists(atPath: url.path(percentEncoded: false)) {
            do {
                try safeReplace(url, data)
                return try Stamp.of(url)
            } catch {
                NSLog("konijn: safe save of %@ failed (%@); writing via rename", url.path(percentEncoded: false), "\(error)")
            }
        }
        try writeViaRename(url, data)
        return try Stamp.of(url)
    }

    /// Write to a temporary file next to `url`, flush it to disk, then rename
    /// it over `url` (atomic on the same volume).
    static func writeViaRename(_ url: URL, _ data: Data) throws {
        let dir = url.deletingLastPathComponent()
        let nonce = UInt64(Date().timeIntervalSince1970 * 1e9)
        let tmp = dir.appending(path: ".\(url.lastPathComponent).konijn-\(getpid())-\(nonce).tmp")
        do {
            try data.write(to: tmp)
            let handle = try FileHandle(forWritingTo: tmp)
            try handle.synchronize()
            try handle.close()
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)),
               let perms = attrs[.posixPermissions] {
                try? FileManager.default.setAttributes([.posixPermissions: perms], ofItemAtPath: tmp.path(percentEncoded: false))
            }
            guard rename(tmp.path(percentEncoded: false), url.path(percentEncoded: false)) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        } catch {
            try? FileManager.default.removeItem(at: tmp)
            throw error
        }
    }

    /// The system safe save: write the new contents into a temporary
    /// item-replacement folder on the same volume, then let FileManager swap
    /// it in, keeping the original's creation date, permissions and
    /// extended attributes.
    static func safeReplace(_ url: URL, _ data: Data) throws {
        let fm = FileManager.default
        let tmpDir = try fm.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        defer { try? fm.removeItem(at: tmpDir) }
        let tmp = tmpDir.appending(path: url.lastPathComponent)
        try data.write(to: tmp)
        let handle = try FileHandle(forWritingTo: tmp)
        try handle.synchronize()
        try handle.close()
        _ = try fm.replaceItemAt(url, withItemAt: tmp)
    }

    /// Move a file or folder to the Trash.
    public static func moveToTrash(_ url: URL) throws {
        try coordinate(url, writing: .forDeleting, coordinated: coordinated, presenter: presenter) {
            try FileManager.default.trashItem(at: $0, resultingItemURL: nil)
        }
    }

    /// `Note (conflict 2026-11-12 15.30.12).md` next to `url`, not yet taken.
    public static func conflictCopy(of url: URL) -> URL {
        let dir = url.deletingLastPathComponent()
        let stem = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension.isEmpty ? "md" : url.pathExtension
        let stamp = localTimestamp()
        var candidate = dir.appending(path: "\(stem) (conflict \(stamp)).\(ext)")
        var n = 2
        while FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false)) {
            candidate = dir.appending(path: "\(stem) (conflict \(stamp) \(n)).\(ext)")
            n += 1
        }
        return candidate
    }

    /// Local date and time as `2026-11-12 15.30.12` (safe in file names).
    public static func localTimestamp(_ date: Date = Date()) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        func two(_ v: Int?) -> String { String(format: "%02d", v ?? 0) }
        return "\(String(format: "%04d", c.year ?? 0))-\(two(c.month))-\(two(c.day)) \(two(c.hour)).\(two(c.minute)).\(two(c.second))"
    }
}
