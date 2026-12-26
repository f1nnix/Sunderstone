// Hearing that the vault changed on disk on iOS: made by another device's
// sync, a File Provider, or the Files app.
//
// iOS has no FSEvents: a file presenter (`PresenterVaultMonitor`) hears the
// changes made through file coordination, which is how iCloud Drive, File
// Provider extensions (OpenCloud and the like) and the Files app write. It
// only says *that* something changed and where; the Rust core then looks at
// the disk itself (rescans the tree, compares the open notes' stamps), so
// coalesced, reordered or missed notifications cannot leave it out of date.
// Changes made while the app was suspended may not be told: the iOS app
// resyncs when it comes back to the foreground. (The Mac's watcher is the
// core's own, FSEvents through `notify`.)

public import Foundation

/// What a presenter heard, batched.
public struct VaultChange: Equatable, Sendable {
    /// Files or folders that changed (absolute paths, as the system names
    /// them: the real path of the folder, `/private/var/…` on a device).
    /// Empty when the folder itself changed.
    public var paths: [String]
    /// The presenter lost track (the folder moved or went): check everything.
    public var resync: Bool

    public init(paths: [String], resync: Bool) {
        self.paths = paths
        self.resync = resync
    }
}

/// A file presenter over the vault folder while it lives. Notifications
/// arrive on its own queue; they are batched for `latency` and handed to
/// `report` on a background queue. Nothing is filtered: hidden paths go
/// too (the core drops them, but its panes and skills).
public final class PresenterVaultMonitor: NSObject, NSFilePresenter, @unchecked Sendable {
    public let presentedItemURL: URL?
    public let presentedItemOperationQueue: OperationQueue
    private let latency: TimeInterval
    private let report: @Sendable (VaultChange) -> Void
    private let lock = NSLock()
    private var pending: [String] = []
    private var resync = false
    private var any = false
    private var scheduled = false

    /// Start presenting `root`.
    public init(root: URL, latency: TimeInterval = 0.06, report: @escaping @Sendable (VaultChange) -> Void) {
        presentedItemURL = root.standardizedFileURL
        self.latency = latency
        self.report = report
        presentedItemOperationQueue = OperationQueue()
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
        presentedItemOperationQueue.name = "Sunderstone vault presenter"
        super.init()
        NSFileCoordinator.addFilePresenter(self)
    }

    deinit {
        NSFileCoordinator.removeFilePresenter(self)
    }

    // MARK: - What the system tells the presenter

    public func presentedSubitemDidChange(at url: URL) {
        // Creation, deletion and content changes all arrive here.
        changed(url)
    }

    public func presentedSubitemDidAppear(at url: URL) {
        changed(url)
    }

    public func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) {
        changed(oldURL, newURL)
    }

    public func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        changed(url)
        completionHandler(nil)
    }

    public func presentedItemDidChange() {
        changed()
    }

    public func presentedItemDidMove(to newURL: URL) {
        lostTrack()
    }

    public func accommodatePresentedItemDeletion(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        lostTrack()
        completionHandler(nil)
    }

    // MARK: - Batching

    private func changed(_ urls: URL...) {
        queue { me in
            me.any = true
            for u in urls {
                let p = u.standardizedFileURL.path(percentEncoded: false)
                if !me.pending.contains(p) { me.pending.append(p) }
            }
        }
    }

    private func lostTrack() {
        queue { $0.resync = true }
    }

    private func queue(_ add: (PresenterVaultMonitor) -> Void) {
        lock.lock()
        add(self)
        let schedule = !scheduled
        scheduled = true
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + latency) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let change = VaultChange(paths: self.pending, resync: self.resync)
            let any = self.any || self.resync
            self.pending = []
            self.resync = false
            self.any = false
            self.scheduled = false
            self.lock.unlock()
            if any { self.report(change) }
        }
    }
}
