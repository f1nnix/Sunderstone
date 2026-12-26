#if targetEnvironment(macCatalyst)
// The notes' folder of a Mac Catalyst app, for the Rust core. The core is
// built for iOS there: it has no Trash, and its own watcher would keep every
// file open. The rest it does on the disk as on macOS.

public import Foundation
public import SunderstoneRust
import Darwin

public final class MacFiles: SunderstoneRust.FileSystem, Sendable {
    public init() {}

    public func execute(op: FileOperation) -> FileResult {
        guard op.kind() == .trash else { return op.runLocally() }
        let url = URL(filePath: op.path())
        guard (try? FileManager.default.attributesOfItem(atPath: op.path())) != nil else { return .notFound() }
        do {
            try FileManager.default.trashItem(at: url, resultingItemURL: nil)
            return .trashed()
        } catch {
            return .failed(message: "\(url.lastPathComponent): \(error.localizedDescription)")
        }
    }
}

/// FSEvents over the folder. The framework is there in a Catalyst app, its
/// headers aren't, so the calls are looked up.
public final class EventsWatcher: SunderstoneRust.FolderWatcher, @unchecked Sendable {
    private let lock = NSLock()
    private var streams: [UInt64: Stream] = [:]

    public init() {}

    public func start(root: String, sink: WatchSink) -> Bool {
        guard let s = Stream(root: root, sink: sink) else { return false }
        lock.withLock { streams[sink.id()] = s }
        return true
    }

    public func stop(sink: WatchSink) {
        let old = lock.withLock { streams.removeValue(forKey: sink.id()) }
        old?.stop()
    }

    private final class Stream {
        private let ref: OpaquePointer
        private let sink: Unmanaged<Box>
        private static let queue = DispatchQueue(label: "com.sunderstone.events")

        final class Box: Sendable {
            let sink: WatchSink
            init(_ s: WatchSink) { sink = s }
        }

        private struct Context {
            var version = 0
            var info: UnsafeMutableRawPointer?
            var retain: UnsafeRawPointer?
            var release: UnsafeRawPointer?
            var describe: UnsafeRawPointer?
        }
        private typealias Callback = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?, Int, UnsafeMutableRawPointer, UnsafePointer<UInt32>, UnsafePointer<UInt64>) -> Void
        private typealias Create = @convention(c) (CFAllocator?, Callback, UnsafeRawPointer?, CFArray, UInt64, Double, UInt32) -> OpaquePointer?
        private typealias SetQueue = @convention(c) (OpaquePointer, DispatchQueue) -> Void
        private typealias Start = @convention(c) (OpaquePointer) -> UInt8
        private typealias Plain = @convention(c) (OpaquePointer) -> Void

        private static func call<T>(_ name: String, _: T.Type) -> T? {
            guard let h = dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY), let p = dlsym(h, name) else { return nil }
            return unsafeBitCast(p, to: T.self)
        }

        init?(root: String, sink: WatchSink) {
            guard let create = Self.call("FSEventStreamCreate", Create.self), let setQueue = Self.call("FSEventStreamSetDispatchQueue", SetQueue.self), let start = Self.call("FSEventStreamStart", Start.self) else { return nil }
            let box = Unmanaged.passRetained(Box(sink))
            var context = Context(info: box.toOpaque())
            let callback: Callback = { _, info, count, paths, flags, _ in
                guard let info else { return }
                let sink = Unmanaged<Box>.fromOpaque(info).takeUnretainedValue().sink
                let list = Unmanaged<CFArray>.fromOpaque(paths).takeUnretainedValue() as NSArray
                var changed: [String] = [], structure = false
                for i in 0..<count {
                    // Must scan subdirectories, dropped events, the root moved.
                    if flags[i] & 0x27 != 0 { return sink.resync() }
                    // Created, removed or renamed; a file replaced by an
                    // atomic save is one too, and the core tells them apart.
                    if flags[i] & 0x0000_0b00 != 0 { structure = true }
                    if let p = list[i] as? String { changed.append(p) }
                }
                sink.changed(structure: structure, paths: changed)
            }
            // The paths as CFStrings, at once, each file, and not the app's own writes.
            let flags: UInt32 = 0x1 | 0x2 | 0x10 | 0x8 | 0x4
            guard let ref = withUnsafePointer(to: &context, { create(nil, callback, UnsafeRawPointer($0), [root] as CFArray, UInt64.max, 0.15, flags) }) else {
                box.release()
                return nil
            }
            self.ref = ref
            self.sink = box
            setQueue(ref, Self.queue)
            guard start(ref) != 0 else { return nil }
        }

        func stop() {
            Self.call("FSEventStreamStop", Plain.self)?(ref)
            Self.call("FSEventStreamInvalidate", Plain.self)?(ref)
            Self.call("FSEventStreamRelease", Plain.self)?(ref)
            // A callback may still be on its way.
            let box = sink
            Self.queue.asyncAfter(deadline: .now() + 1) { box.release() }
        }
    }
}
#endif
