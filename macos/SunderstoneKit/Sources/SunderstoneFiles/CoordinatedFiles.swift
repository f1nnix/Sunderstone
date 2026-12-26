#if os(iOS)
// The vault's files on iOS, for the Rust core (sunderstone-ffi files.rs).
//
// A vault on iOS is a folder the app may reach only while it holds its
// security scope (a folder picked in Files: iCloud Drive, On My iPhone, a
// File Provider such as OpenCloud), or one of its own (On My iPhone ▸
// Sunderstone, iCloud Drive ▸ Sunderstone). iCloud Drive and File Providers want
// every read and write coordinated (NSFileCoordinator): a coordinated read
// waits for the provider's writes and downloads a file that is only in the
// cloud, and a coordinated write tells the provider, so it syncs at once.
//
// `CoordinatedFiles` is the core's file system there: each operation says
// what it touches and how (`FileOperation.accesses`), is coordinated so,
// and inside the coordination carries itself out on the disk as the Mac
// does (`runLocally`: the core's stable reads, atomic writes, stamps and
// names, so nothing is done twice). The Trash is the exception: iOS has
// none for most such folders, so an item goes to the system's (iCloud
// Drive's Recently Deleted) where the volume has one, else to the vault's
// own `.trash`, as Obsidian does. Scans and stamps are metadata-only
// reads: they never download a vault's attachments.
//
// `PresenterWatcher` stands in for the core's FSEvents watcher: a file
// presenter over the vault folder (`PresenterVaultMonitor`) hears the
// coordinated writes of iCloud Drive, File Providers and the Files app,
// and hands the paths to the core's `WatchSink` for its watch generation;
// the core takes it from there (hidden paths dropped, open notes checked,
// a rescan for structure). A suspended app may not be told: the app also
// says `Activated` when it comes back to the foreground, and the core
// polls the open notes every second and rescans every ten. The app's own
// writes are coordinated with the presenter, so they aren't echoed.

public import Foundation
public import SunderstoneRust
import SunderstoneCore
import os

public final class CoordinatedFiles: SunderstoneRust.FileSystem, @unchecked Sendable {
    private let lock = NSLock()
    private var _root: String?
    private weak var _presenter: (any NSFilePresenter)?
    static let log = Logger(subsystem: "com.sunderstone.Sunderstone", category: "files")

    public init() {}

    /// The open vault's folder (its `.trash`).
    public var root: String? {
        get { lock.withLock { _root } }
        set { lock.withLock { _root = newValue } }
    }

    /// The vault's presenter, so the app's own writes aren't told to it.
    var presenter: (any NSFilePresenter)? {
        get { lock.withLock { _presenter } }
        set { lock.withLock { _presenter = newValue } }
    }

    public func execute(op: FileOperation) -> FileResult {
        let result = op.kind() == .trash ? trash(op) : coordinate(op.accesses(), around: op) { op.runLocally() }
        if let why = result.failure() { Self.log.error("\(op.describe(), privacy: .public): \(why, privacy: .public)") }
        return result
    }

    // MARK: - Coordination

    static func reading(_ intent: FileIntent) -> NSFileCoordinator.ReadingOptions? {
        switch intent {
        case .read: []
        case .metadata: .immediatelyAvailableMetadataOnly
        case .write, .create, .move, .delete: nil
        }
    }

    static func writing(_ intent: FileIntent) -> NSFileCoordinator.WritingOptions {
        switch intent {
        case .write: .forReplacing
        case .move: .forMoving
        case .delete: .forDeleting
        case .create, .read, .metadata: []
        }
    }

    /// `body` with coordinated access to `accesses` (at most two); a move
    /// is told to the coordinator.
    private func coordinate(_ accesses: [FileAccess], around op: FileOperation, _ body: () -> FileResult) -> FileResult {
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        var failure: NSError?
        var result: FileResult?
        func url(_ a: FileAccess) -> URL { URL(filePath: a.path) }
        switch accesses.count {
        case 1:
            let a = accesses[0]
            if let options = Self.reading(a.intent) {
                coordinator.coordinate(readingItemAt: url(a), options: options, error: &failure) { _ in result = body() }
            } else {
                coordinator.coordinate(writingItemAt: url(a), options: Self.writing(a.intent), error: &failure) { _ in result = body() }
            }
        case 2:
            let (a, b) = (accesses[0], accesses[1])
            if let read = Self.reading(a.intent) {
                coordinator.coordinate(readingItemAt: url(a), options: read, writingItemAt: url(b), options: Self.writing(b.intent),
                                       error: &failure) { _, _ in result = body() }
            } else {
                coordinator.coordinate(writingItemAt: url(a), options: Self.writing(a.intent), writingItemAt: url(b),
                                       options: Self.writing(b.intent), error: &failure) { _, _ in
                    let moving = a.intent == .move
                    if moving { coordinator.item(at: url(a), willMoveTo: url(b)) }
                    let r = body()
                    if moving, r.failure() == nil, !r.isNotFound() { coordinator.item(at: url(a), didMoveTo: url(b)) }
                    result = r
                }
            }
        default:
            result = body()
        }
        if let result { return result }
        return Self.result(failure, path: op.path())
    }

    /// What a coordination that didn't run says.
    static func result(_ error: NSError?, path: String) -> FileResult {
        guard let error else { return .failed(message: "\((path as NSString).lastPathComponent): couldn’t be reached") }
        if error.domain == NSCocoaErrorDomain, [NSFileNoSuchFileError, NSFileReadNoSuchFileError].contains(error.code) { return .notFound() }
        return .failed(message: "\((path as NSString).lastPathComponent): \(error.localizedDescription)")
    }

    // MARK: - The Trash

    /// The system's Trash where the volume has one, else the vault's
    /// `.trash` (numbered when the name is taken).
    private func trash(_ op: FileOperation) -> FileResult {
        let path = op.path()
        let url = URL(filePath: path)
        let fm = FileManager.default
        guard (try? fm.attributesOfItem(atPath: path)) != nil else { return .notFound() }
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        var failure: NSError?
        #if !targetEnvironment(simulator)
        // (Not on a simulator: its system Trash would be the Mac's.)
        var trashed = false
        coordinator.coordinate(writingItemAt: url, options: .forDeleting, error: &failure) { u in
            trashed = (try? fm.trashItem(at: u, resultingItemURL: nil)) != nil
        }
        if trashed { return .trashed() }
        #endif
        guard let root else { return .failed(message: "“\(url.lastPathComponent)” can’t be moved to the Trash here") }
        let dir = URL(filePath: root, directoryHint: .isDirectory).appending(path: ".trash", directoryHint: .isDirectory)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
        } catch {
            return .failed(message: "“\(url.lastPathComponent)” can’t be moved to the Trash: \(error.localizedDescription)")
        }
        let target = Self.free(in: dir, for: url.lastPathComponent)
        var moved: (any Error)?
        failure = nil
        coordinator.coordinate(writingItemAt: url, options: .forMoving, writingItemAt: target, options: .forReplacing, error: &failure) { from, to in
            do {
                coordinator.item(at: from, willMoveTo: to)
                try fm.moveItem(at: from, to: to)
                coordinator.item(at: from, didMoveTo: to)
            } catch {
                moved = error
            }
        }
        if let moved { return .failed(message: "“\(url.lastPathComponent)” can’t be moved to the Trash: \(moved.localizedDescription)") }
        if failure != nil { return Self.result(failure, path: path) }
        return .trashed()
    }

    /// `name` in `dir`, else `name 1`, `name 2`… (before the extension).
    static func free(in dir: URL, for name: String) -> URL {
        let ext = (name as NSString).pathExtension
        let stem = ext.isEmpty ? name : (name as NSString).deletingPathExtension
        var n = 0
        while true {
            let candidate = n == 0 ? name : (ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)")
            let url = dir.appending(path: candidate)
            if !FileManager.default.fileExists(atPath: url.path(percentEncoded: false)) { return url }
            n += 1
        }
    }
}

/// The core's vault watcher on iOS: a file presenter per watch.
public final class PresenterWatcher: SunderstoneRust.FolderWatcher, @unchecked Sendable {
    private let lock = NSLock()
    private var current: (id: UInt64, monitor: PresenterVaultMonitor)?
    let files: CoordinatedFiles

    public init(files: CoordinatedFiles) {
        self.files = files
    }

    public func start(root: String, sink: WatchSink) -> Bool {
        let monitor = PresenterVaultMonitor(root: URL(filePath: root, directoryHint: .isDirectory)) { change in
            if change.resync {
                sink.resync()
            } else {
                // A presenter can't tell an edit from a new file: the core
                // checks (an open note's change rescans nothing).
                sink.changed(structure: true, paths: change.paths)
            }
        }
        lock.withLock { current = (sink.id(), monitor) }
        files.presenter = monitor
        return true
    }

    public func stop(sink: WatchSink) {
        let id = sink.id()
        lock.withLock {
            if current?.id == id { current = nil }
        }
    }
}
#endif
