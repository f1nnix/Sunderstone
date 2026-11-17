// Watching the vault folder for changes made by other programs.
//
// The watcher only says *that* something changed. The workspace then looks
// at the disk itself (rescans the tree, compares the open note's stamp), so
// coalesced, reordered or dropped events cannot leave the app out of date.

public import Foundation
import CoreServices

public enum VaultSignal: Equatable, Sendable {
    /// Something changed. `structure` is set when files or folders may have
    /// been created, removed or renamed, so the tree must be rescanned.
    case changed(structure: Bool)
    /// The watcher lost track of events (overflow, error): resync everything.
    case resync
}

/// An FSEvents stream over the vault. Signals arrive on the main queue in
/// batches, after a burst of events (a save, a git checkout) settles.
public final class VaultWatcher: @unchecked Sendable {
    private var stream: FSEventStreamRef?
    private let root: String
    private let handler: @MainActor ([VaultSignal]) -> Void

    /// Start watching `root`; nil if FSEvents refuses.
    public init?(root: URL, latency: TimeInterval = 0.06, handler: @escaping @MainActor ([VaultSignal]) -> Void) {
        self.root = root.path(percentEncoded: false)
        self.handler = handler
        var context = FSEventStreamContext(
            version: 0, info: Unmanaged.passUnretained(self).toOpaque(), retain: nil, release: nil, copyDescription: nil)
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        guard let stream = FSEventStreamCreate(
            nil,
            { _, info, count, paths, flags, _ in
                guard let info else { return }
                let watcher = Unmanaged<VaultWatcher>.fromOpaque(info).takeUnretainedValue()
                let paths = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
                var signals: [VaultSignal] = []
                for i in 0..<count {
                    if let s = VaultWatcher.classify(path: i < paths.count ? paths[i] : "", flags: flags[i], root: watcher.root) {
                        signals.append(s)
                    }
                }
                guard !signals.isEmpty else { return }
                let handler = watcher.handler
                MainActor.assumeIsolated { handler(signals) }
            },
            &context,
            [self.root] as CFArray,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            latency,
            flags
        ) else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, .main)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            return nil
        }
    }

    deinit {
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }

    /// What one FSEvents event means for the vault (nil: ignore it).
    static func classify(path: String, flags: FSEventStreamEventFlags, root: String) -> VaultSignal? {
        let f = Int(flags)
        if f & (kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped | kFSEventStreamEventFlagRootChanged) != 0 {
            return .resync
        }
        // Hidden folders (.git, .obsidian, .trash, our own temp files) are
        // not shown and can be very noisy.
        if isHiddenPath(path, root: root) { return nil }
        let structural = kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemRemoved | kFSEventStreamEventFlagItemRenamed
        let content = kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemInodeMetaMod | kFSEventStreamEventFlagItemXattrMod
            | kFSEventStreamEventFlagItemChangeOwner | kFSEventStreamEventFlagItemFinderInfoMod
        if f & structural != 0 { return .changed(structure: true) }
        if f & content != 0 { return .changed(structure: false) }
        // Unknown kinds: assume the worst.
        return .changed(structure: true)
    }

    static func isHiddenPath(_ path: String, root: String) -> Bool {
        let base = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(base) else { return false }
        return path.dropFirst(base.count).split(separator: "/").contains { $0.hasPrefix(".") }
    }
}
