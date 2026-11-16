// Keeping outputs (Rust: src/dataview/mod.rs): the editor asks for a block's
// output each time it lays the block out and gets the latest one at once;
// blocks run on the engine thread when first shown, when their source
// changes (a new key) and after vault changes.

public import Foundation
public import SafireMarkdown

/// Dataview for the app: outputs of ```dataview / ```dataviewjs blocks,
/// cached per (note, language, source) and run on the Dataview thread.
///
/// Main actor only. The JavaScript runs on the engine's own thread; results
/// come back to the main actor, and a result that differs from the cached
/// one bumps `version` and posts `outputDidChange`.
///
/// Rules (as in the Rust app):
/// - `output(note:language:source:)` returns the cached output (`nil` until
///   the first run finishes) and starts a run when the block hasn't run
///   since the vault last changed (unless one is under way).
/// - `vaultChanged()` (saves, watcher signals, plugin writes, task toggles):
///   300 ms after the last of a burst, the blocks of the note shown last
///   that were shown in the last 60 s run again; outputs not shown for
///   10 minutes are forgotten. Blocks of other notes run when shown.
/// - A result from a run that a newer one superseded is dropped.
@MainActor
public final class DataviewService {
    /// Posted (on the main thread, object: the service) when a block's
    /// output changed or the vault was switched. `userInfo[pathKey]` is the
    /// vault-relative path of the note whose block changed (absent for a
    /// vault switch). Editors showing that note lay their Dataview blocks
    /// out again.
    public static let outputDidChange = Notification.Name("SafireDataviewOutputDidChange")
    /// `userInfo` key of `outputDidChange`: the note's vault-relative path.
    public static let pathKey = "path"

    /// The app's service.
    public static let shared = DataviewService()

    /// When blocks run again after vault changes.
    public struct Timing: Sendable, Equatable {
        /// How long after a change the open note's blocks run (changes come in bursts).
        public var settle: Duration
        /// Only blocks shown this recently run again on a change.
        public var rerunWindow: Duration
        /// Outputs not shown for this long are forgotten.
        public var forget: Duration

        public init(settle: Duration = .milliseconds(300), rerunWindow: Duration = .seconds(60), forget: Duration = .seconds(600)) {
            self.settle = settle
            self.rerunWindow = rerunWindow
            self.forget = forget
        }
    }

    private struct Key: Hashable {
        var path: String
        var language: Dataview.Language
        var source: String
    }

    private struct Entry {
        var output: Dataview.Output?
        /// The vault generation the output (or the run under way) is for.
        var generation: UInt64 = 0
        var running = false
        var shown: ContinuousClock.Instant
        /// `freshOutput` callers waiting for the run under way.
        var waiters: [CheckedContinuation<Dataview.Output?, Never>] = []
    }

    /// The open vault's folder.
    public private(set) var root: URL?
    /// Bumped whenever a shown output changes (part of the editor's layout key).
    public private(set) var version: UInt64 = 0

    private let engine: Engine
    private let timing: Timing
    private let locale: String
    private let now: @MainActor () -> ContinuousClock.Instant
    /// Bumped when the vault changes; older outputs run again when shown.
    private var generation: UInt64 = 1
    private var entries: [Key: Entry] = [:]
    /// Run id → (entry key, generation).
    private var jobs: [UInt64: (key: Key, generation: UInt64)] = [:]
    private var nextJob: UInt64 = 1
    /// The note whose blocks were shown last.
    private var current: String?
    private var changePending = false
    /// Runs started (tests).
    private(set) var started = 0

    /// A service with its own Dataview thread.
    public convenience init(timing: Timing = Timing(), limits: Dataview.Limits = .standard, locale: String = Dataview.systemLocale()) {
        self.init(timing: timing, limits: limits, locale: locale, clock: { ContinuousClock.now })
    }

    init(timing: Timing, limits: Dataview.Limits, locale: String, clock: @escaping @MainActor () -> ContinuousClock.Instant) {
        self.timing = timing
        self.locale = locale
        self.now = clock
        let relay = Relay()
        engine = Engine(limits: limits) { id, output in
            Task { @MainActor in relay.service?.finished(id, output) }
        }
        relay.service = self
    }

    // ----- what the app tells it -------------------------------------------------

    /// The vault opened (or closed, `nil`): outputs of the old one are gone.
    public func setVault(_ root: URL?) {
        let root = root?.standardizedFileURL
        if self.root == root { return }
        self.root = root
        for e in entries.values { e.waiters.forEach { $0.resume(returning: nil) } }
        entries.removeAll()
        jobs.removeAll()
        current = nil
        version += 1
        generation += 1
        engine.send(.vault(root: root, locale: locale))
        NotificationCenter.default.post(name: Self.outputDidChange, object: self)
    }

    /// Files in the vault may have changed: the open note's blocks run
    /// again (soon, once for a burst of changes).
    public func vaultChanged() {
        engine.send(.changed)
        if changePending || entries.isEmpty { return }
        changePending = true
        let settle = timing.settle
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: settle)
            self?.settled()
        }
    }

    private func settled() {
        changePending = false
        generation += 1
        guard let current else { return }
        let t = now()
        let keys = entries.filter { $0.key.path == current && t - $0.value.shown < timing.rerunWindow }.map(\.key)
        for k in keys { start(k) }
        for (k, e) in entries where t - e.shown >= timing.forget {
            e.waiters.forEach { $0.resume(returning: nil) }
            entries[k] = nil
        }
    }

    // ----- what the editor asks --------------------------------------------------

    /// The output of a block in the note at `note` to show now: the latest
    /// one (`nil` before its first run has finished, or when the note isn't
    /// in the open vault). Runs the block if it hasn't run, or ran before
    /// the vault last changed. `source` is the block's text between its
    /// fences (lines joined with `\n`).
    public func output(note: URL, language: Dataview.Language, source: String) -> Dataview.Output? {
        guard let path = relativePath(note) else { return nil }
        let k = Key(path: path, language: language, source: source)
        let t = now()
        var e = entries[k] ?? Entry(shown: t)
        e.shown = t
        let stale = e.generation < generation && !e.running
        entries[k] = e
        current = path
        if stale { start(k) }
        return e.output
    }

    /// Like `output`, but waits for the run that is due or under way and
    /// returns its result (`nil` if the vault changed meanwhile or the
    /// note isn't in the vault).
    public func freshOutput(note: URL, language: Dataview.Language, source: String) async -> Dataview.Output? {
        let cached = output(note: note, language: language, source: source)
        guard let path = relativePath(note) else { return nil }
        let k = Key(path: path, language: language, source: source)
        guard let e = entries[k] else { return cached }
        let inFlight = jobs.values.contains { $0.key == k && $0.generation >= e.generation }
        if !inFlight { return e.output }
        return await withCheckedContinuation { c in
            entries[k]?.waiters.append(c)
        }
    }

    /// Check off or reopen a task shown in a result (its checkbox): find it
    /// in its note by `line` and `raw` (as `Dataview.TaskItem` carries
    /// them), complete it on `today` if open (✅ date, next occurrence of a
    /// recurring task above), else reopen it; then re-run blocks as after
    /// any vault change. Returns whether the task was found.
    ///
    /// The app saves the note first if an editor has it open with unsaved
    /// changes, and afterwards refreshes the planner and tells plugins, as
    /// the Rust workspace does.
    @discardableResult
    public func toggleTask(path: String, line: Int, raw: String, today: LocalDate = .today()) throws -> Bool {
        guard let root, let url = vaultPath(root, path), Tasks.parseTask(raw) != nil else { return false }
        defer { vaultChanged() }
        return try Dataview.toggleTask(in: url, line: line, raw: raw, today: today)
    }

    // ----- runs ------------------------------------------------------------------

    private func start(_ k: Key) {
        guard entries[k] != nil else { return }
        let id = nextJob
        nextJob += 1
        entries[k]!.running = true
        entries[k]!.generation = generation
        jobs[id] = (k, generation)
        started += 1
        engine.send(.run(Engine.Job(id: id, path: k.path, language: k.language, source: k.source)))
    }

    private func finished(_ id: UInt64, _ output: Dataview.Output) {
        guard let (k, generation) = jobs.removeValue(forKey: id), var e = entries[k] else { return }
        e.running = false
        if generation < e.generation {
            entries[k] = e
            return  // A newer run is on its way.
        }
        e.generation = generation
        let changed = e.output != output
        if changed {
            e.output = output
            version += 1
        }
        let waiters = e.waiters
        e.waiters = []
        entries[k] = e
        waiters.forEach { $0.resume(returning: output) }
        if changed {
            NotificationCenter.default.post(name: Self.outputDidChange, object: self, userInfo: [Self.pathKey: k.path])
        }
    }

    /// `note` relative to the vault (`/`-separated), or `nil` outside it.
    private func relativePath(_ note: URL) -> String? {
        guard let root else { return nil }
        let base = root.pathComponents
        let parts = note.standardizedFileURL.pathComponents
        guard parts.count >= base.count, Array(parts[..<base.count]) == base else { return nil }
        return parts[base.count...].joined(separator: "/")
    }
}

/// Lets the engine's callback reach the service without keeping it alive.
@MainActor
private final class Relay {
    weak var service: DataviewService?
}
