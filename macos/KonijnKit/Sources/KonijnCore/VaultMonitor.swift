// Telling the workspace that the vault changed on disk, made by another
// program, another device's sync, or the Files app.
//
// A monitor only says *that* something changed. The workspace then looks at
// the disk itself (rescans the tree, compares the open note's stamp), so
// coalesced, reordered or missed notifications cannot leave it out of date.
//
// macOS watches with FSEvents (`VaultWatcher`), which sees every change.
// iOS has no FSEvents: a file presenter (`PresenterVaultMonitor`) hears the
// changes made through file coordination, which is how iCloud Drive, File
// Provider extensions (OpenCloud and the like) and the Files app write.
// Changes made while the app was suspended may not be told: the iOS app
// resyncs when it comes back to the foreground.

public import Foundation

public enum VaultSignal: Equatable, Sendable {
    /// Something changed. `structure` is set when files or folders may have
    /// been created, removed or renamed, so the tree must be rescanned.
    case changed(structure: Bool)
    /// The monitor lost track of changes (overflow, error, the vault folder
    /// itself moved): resync everything.
    case resync
}

/// Watches a vault folder while it is alive; stops when released.
public protocol VaultMonitor: AnyObject, Sendable {}

public enum VaultMonitors {
    /// The platform's monitor for the folder at `root` (FSEvents on macOS, a
    /// file presenter elsewhere), or nil if it can't watch it. `handler` gets
    /// the signals on the main actor, in batches.
    @MainActor
    public static func start(root: URL, handler: @escaping @MainActor ([VaultSignal]) -> Void) -> (any VaultMonitor)? {
        #if os(macOS)
        VaultWatcher(root: root, handler: handler)
        #else
        PresenterVaultMonitor(root: root, handler: handler)
        #endif
    }

    /// Whether `path` is inside a hidden folder or is a hidden file of the
    /// vault at `root` (.git, .obsidian, .trash, our own temp files): not
    /// shown, and noisy.
    static func isHiddenPath(_ path: String, root: String) -> Bool {
        let base = root.hasSuffix("/") ? root : root + "/"
        guard path.hasPrefix(base) else { return false }
        return path.dropFirst(base.count).split(separator: "/").contains { $0.hasPrefix(".") }
    }
}

/// A file presenter over the vault folder. Notifications arrive on its own
/// queue; they are batched for `latency` and handed to the main actor.
public final class PresenterVaultMonitor: NSObject, NSFilePresenter, VaultMonitor, @unchecked Sendable {
    public let presentedItemURL: URL?
    public let presentedItemOperationQueue: OperationQueue
    private let root: String
    private let latency: TimeInterval
    private let handler: @MainActor ([VaultSignal]) -> Void
    private let lock = NSLock()
    private var pending: [VaultSignal] = []
    private var scheduled = false

    /// Start presenting `root`.
    public init(root: URL, latency: TimeInterval = 0.06, handler: @escaping @MainActor ([VaultSignal]) -> Void) {
        let url = root.standardizedFileURL
        presentedItemURL = url
        self.root = url.path(percentEncoded: false)
        self.latency = latency
        self.handler = handler
        presentedItemOperationQueue = OperationQueue()
        presentedItemOperationQueue.maxConcurrentOperationCount = 1
        presentedItemOperationQueue.name = "Konijn vault presenter"
        super.init()
        NSFileCoordinator.addFilePresenter(self)
    }

    deinit {
        NSFileCoordinator.removeFilePresenter(self)
    }

    // MARK: - What the system tells the presenter

    public func presentedSubitemDidChange(at url: URL) {
        // Creation, deletion and content changes all arrive here.
        signal(.changed(structure: true), for: url)
    }

    public func presentedSubitemDidAppear(at url: URL) {
        signal(.changed(structure: true), for: url)
    }

    public func presentedSubitem(at oldURL: URL, didMoveTo newURL: URL) {
        signal(.changed(structure: true), for: oldURL, newURL)
    }

    public func accommodatePresentedSubitemDeletion(at url: URL, completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        signal(.changed(structure: true), for: url)
        completionHandler(nil)
    }

    public func presentedItemDidChange() {
        signal(.changed(structure: true))
    }

    public func presentedItemDidMove(to newURL: URL) {
        signal(.resync)
    }

    public func accommodatePresentedItemDeletion(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        signal(.resync)
        completionHandler(nil)
    }

    // MARK: - Batching

    /// Queue `s` unless every one of `urls` is hidden (then it's noise).
    private func signal(_ s: VaultSignal, for urls: URL...) {
        if !urls.isEmpty, urls.allSatisfy({ VaultMonitors.isHiddenPath($0.standardizedFileURL.path(percentEncoded: false), root: root) }) {
            return
        }
        lock.lock()
        if !pending.contains(s) { pending.append(s) }
        let schedule = !scheduled
        scheduled = true
        lock.unlock()
        guard schedule else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + latency) { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let batch = self.pending
            self.pending = []
            self.scheduled = false
            self.lock.unlock()
            if !batch.isEmpty { MainActor.assumeIsolated { self.handler(batch) } }
        }
    }
}
