// The Dataview thread: one JavaScriptCore context (its own virtual machine,
// so its own heap, separate from plugins) running `runtime.js`, and the
// vault's page index (Rust: src/dataview/engine.rs).
//
// The service sends messages: the vault, "files changed", and blocks to
// run. Each run answers through `onDone` with the block's output, once the
// block's code has finished (it may `await`), or with what it rendered so
// far and an error when it takes too long.
//
// Threading: everything JavaScriptCore and the index touch lives on the
// engine's thread (16 MB stack, named `konijn-dataview`) and never leaves
// it; the outside world only talks to it through the `Inbox`.

public import Foundation
import Darwin
import JavaScriptCore

/// A result whose failure needn't be an `Error`.
private enum Outcome<Value, Failure> {
    case success(Value)
    case failure(Failure)
}

extension Dataview {
    /// How long a block may run.
    public struct Limits: Sendable, Equatable {
        /// Seconds one synchronous stretch of a block's code may run before
        /// it is stopped ("Stopped: the code ran for more than 5 seconds").
        public var timeLimit: Double
        /// How long a block may wait (on timers or promises) before it is
        /// given up, showing what it drew so far and an error.
        public var deadline: Duration

        public init(timeLimit: Double, deadline: Duration) {
            self.timeLimit = timeLimit
            self.deadline = deadline
        }

        /// The app's limits: 5 s of running, 15 s overall.
        public static let standard = Limits(timeLimit: 5, deadline: .seconds(15))
        /// The Rust tests' limits: 1 s and 3 s.
        public static let testing = Limits(timeLimit: 1, deadline: .seconds(3))
    }

    /// The locale JavaScript's `Intl` gets: the system's, as a language tag
    /// (`en_US@rg=nlzzzz` → `en-US`).
    public static func systemLocale() -> String {
        let id = Locale.current.identifier
        let tag = (id.rustSplit("@").first ?? "en_US").rustReplacing("_", with: "-")
        return tag.isEmpty ? "en-US" : tag
    }

    /// Run one block in a vault on a fresh engine and wait for its output
    /// (scripts and tests; the app uses `DataviewService`).
    /// `note` is the vault-relative path of the note the block is in.
    public static func run(
        vault root: URL, note: String, language: Language, source: String,
        locale: String = "en-US", limits: Limits = .standard
    ) async -> Output {
        let box = OutputBox()
        return await withCheckedContinuation { continuation in
            box.continuation = continuation
            let engine = Engine(limits: limits) { _, output in box.resume(output) }
            box.engine = engine
            engine.send(.vault(root: root, locale: locale))
            engine.send(.run(Engine.Job(id: 1, path: note, language: language, source: source)))
        }
    }
}

/// Holds `Dataview.run`'s continuation (and keeps its engine alive) until
/// the answer comes.
private final class OutputBox: @unchecked Sendable {
    private let lock = NSLock()
    var continuation: CheckedContinuation<Dataview.Output, Never>?
    var engine: Engine?

    func resume(_ output: Dataview.Output) {
        lock.lock()
        let c = continuation
        continuation = nil
        let e = engine
        engine = nil
        lock.unlock()
        c?.resume(returning: output)
        _ = e
    }
}

/// The Dataview engine: a thread with a JavaScriptCore context and the index.
final class Engine: Sendable {
    struct Job: Sendable, Equatable {
        var id: UInt64
        /// The note the block is in, vault-relative.
        var path: String
        var language: Dataview.Language
        var source: String
    }

    enum Message: Sendable {
        case vault(root: URL?, locale: String)
        /// Files may have changed: list the vault again before the next run.
        case changed
        case run(Job)
    }

    private let inbox = Inbox()

    /// Start the thread. `onDone(job, output)` is called on the engine
    /// thread for every job.
    init(limits: Dataview.Limits = .standard, onDone: @escaping @Sendable (UInt64, Dataview.Output) -> Void) {
        let inbox = self.inbox
        let thread = Thread {
            EngineLoop(inbox: inbox, limits: limits, onDone: onDone).run()
        }
        thread.name = "konijn-dataview"
        // JavaScriptCore runs on this thread's stack.
        thread.stackSize = 16 * 1024 * 1024
        thread.start()
    }

    func send(_ message: Message) {
        inbox.send(message)
    }

    deinit {
        // The thread finishes what it was sent, then ends.
        inbox.close()
    }
}

/// Messages for the engine thread.
private final class Inbox: @unchecked Sendable {
    enum Received {
        case message(Engine.Message)
        case timeout
        case closed
    }

    private let condition = NSCondition()
    private var queue: [Engine.Message] = []
    private var closed = false

    func send(_ message: Engine.Message) {
        condition.lock()
        if !closed {
            queue.append(message)
            condition.signal()
        }
        condition.unlock()
    }

    func close() {
        condition.lock()
        closed = true
        condition.signal()
        condition.unlock()
    }

    /// The next message, waiting until `deadline` at most (forever when nil).
    func receive(until deadline: ContinuousClock.Instant?) -> Received {
        condition.lock()
        defer { condition.unlock() }
        while queue.isEmpty {
            if closed { return .closed }
            if let deadline {
                let left = ContinuousClock.now.duration(to: deadline)
                if left <= .zero { return .timeout }
                let (s, atto) = left.components
                _ = condition.wait(until: Date(timeIntervalSinceNow: Double(s) + Double(atto) / 1e18))
            } else {
                condition.wait()
            }
        }
        return .message(queue.removeFirst())
    }
}

// ----- state the native functions use --------------------------------------------

/// Engine-thread state shared with the JavaScript natives and the time
/// limit callback.
private final class EngineState {
    var index: Index?
    var finished: [(id: UInt64, json: String)] = []
    var timers: [(at: ContinuousClock.Instant, id: UInt64)] = []
    var stopped = false

    /// `stopped`, cleared.
    func takeStopped() -> Bool {
        defer { stopped = false }
        return stopped
    }

    /// The earliest timer due at `now`, removed.
    func popDue(_ now: ContinuousClock.Instant) -> UInt64? {
        guard let i = timers.indices.min(by: { (timers[$0].at, timers[$0].id) < (timers[$1].at, timers[$1].id) }),
              timers[i].at <= now
        else { return nil }
        return timers.remove(at: i).id
    }
}

private typealias ShouldTerminate = @convention(c) (JSContextRef?, UnsafeMutableRawPointer?) -> Bool
private typealias SetTimeLimit = @convention(c) (JSContextGroupRef?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void

/// `JSContextGroupSetExecutionTimeLimit` (JSContextRefPrivate.h: exported by
/// the framework, not declared in its public headers).
private let setExecutionTimeLimit: SetTimeLimit? = {
    let handle = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_NOW)
    guard let sym = dlsym(handle ?? UnsafeMutableRawPointer(bitPattern: -2), "JSContextGroupSetExecutionTimeLimit") else { return nil }
    return unsafeBitCast(sym, to: SetTimeLimit.self)
}()

/// Called when a stretch of code ran too long: note it, and stop it.
nonisolated(unsafe) private let timeLimitReached: ShouldTerminate = { _, info in
    if let info {
        Unmanaged<EngineState>.fromOpaque(info).takeUnretainedValue().stopped = true
    }
    return true
}

/// runtime.js, from the bundle.
private let runtimeSource: String? = {
    guard let url = Bundle.module.url(forResource: "runtime", withExtension: "js", subdirectory: "JS") else { return nil }
    return try? String(contentsOf: url, encoding: .utf8)
}()

private let logging: Bool = {
    #if DEBUG
        return true
    #else
        return ProcessInfo.processInfo.environment["KONIJN_PLUGIN_LOG"] != nil
    #endif
}()

private let inspectable: Bool = {
    #if DEBUG
        return true
    #else
        return ProcessInfo.processInfo.environment["KONIJN_INSPECT"] != nil
    #endif
}()

// ----- the JavaScript side ---------------------------------------------------------

/// A JavaScript string (C API).
private func jsString(_ s: String) -> JSStringRef {
    let u = Array(s.utf16)
    return u.withUnsafeBufferPointer { JSStringCreateWithCharacters($0.baseAddress, u.count) }
}

/// The context with runtime.js loaded: its `run`, `fire` and `abort`.
private final class Runtime {
    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    let context: JSContext
    private let runFunction: JSValue
    private let fireFunction: JSValue
    private let abortFunction: JSValue

    init(state: EngineState, locale: String, timeLimit: Double) throws {
        guard let vm = JSVirtualMachine(), let context = JSContext(virtualMachine: vm) else {
            throw Failure(description: "no JavaScript context")
        }
        self.context = context
        context.name = "Konijn Dataview"
        context.isInspectable = inspectable
        setExecutionTimeLimit?(JSContextGetGroup(context.jsGlobalContextRef), timeLimit, timeLimitReached, Unmanaged.passUnretained(state).toOpaque())

        let native = JSValue(newObjectIn: context)!
        func define(_ name: String, _ block: Any) {
            native.setObject(block, forKeyedSubscript: name as NSString)
        }
        func arguments() -> [JSValue] {
            (JSContext.currentArguments() as? [JSValue]) ?? []
        }
        func undefined() -> JSValue { JSValue(undefinedIn: JSContext.current()) }

        // `native.gen()`: the index generation.
        define("gen", { () -> JSValue in
            JSValue(double: Double(state.index?.generation ?? 0), in: JSContext.current())
        } as @convention(block) () -> JSValue)

        // `native.index(since)`: records changed after `since`, as parsed JSON.
        define("index", { () -> JSValue in
            let a = arguments()
            let n = a.first?.toDouble() ?? 0
            let since: UInt64 = n.isFinite && n >= 0 ? (n >= 1.8e19 ? .max : UInt64(n)) : 0
            let text = state.index?.since(since) ?? #"{"gen":0,"full":true,"pages":[],"removed":[],"folders":[],"files":[]}"#
            return Runtime.parseJSON(text, in: JSContext.current())
        } as @convention(block) () -> JSValue)

        // `native.read(path)`: a file's text, or undefined.
        define("read", { () -> JSValue in
            let path = arguments().first?.toString() ?? ""
            guard let text = state.index?.read(path) else { return undefined() }
            return JSValue(object: text, in: JSContext.current())
        } as @convention(block) () -> JSValue)

        // `native.resolve(link, from)`: the path a link points to, or undefined.
        define("resolve", { () -> JSValue in
            let a = arguments()
            let link = a.first?.toString() ?? ""
            let from = a.count > 1 && a[1].isString ? a[1].toString() : nil
            guard let index = state.index, let found = resolveLink(index.table, link, from: from) else { return undefined() }
            return JSValue(object: found, in: JSContext.current())
        } as @convention(block) () -> JSValue)

        // `native.done(job, json)`: a block finished.
        define("done", { () -> JSValue in
            let a = arguments()
            let n = a.first?.toDouble() ?? 0
            let id: UInt64 = n.isFinite && n >= 0 ? (n >= 1.8e19 ? .max : UInt64(n)) : 0
            state.finished.append((id, a.count > 1 ? a[1].toString() ?? "" : ""))
            return undefined()
        } as @convention(block) () -> JSValue)

        // `native.timer(id, ms)`: call `fire(id)` after `ms` (0–60 s).
        define("timer", { () -> JSValue in
            let a = arguments()
            let n = a.first?.toDouble() ?? 0
            let id: UInt64 = n.isFinite && n >= 0 ? (n >= 1.8e19 ? .max : UInt64(n)) : 0
            var ms = a.count > 1 ? a[1].toDouble() : 0
            if !ms.isFinite { ms = 0 }
            ms = min(max(ms, 0), 60_000)
            state.timers.append((ContinuousClock.now + .milliseconds(Int64(ms)), id))
            return undefined()
        } as @convention(block) () -> JSValue)

        // `native.log(level, text)`: `console.log` from a block.
        define("log", { () -> JSValue in
            if logging {
                let a = arguments()
                let level = a.first?.toString() ?? ""
                let text = a.count > 1 ? a[1].toString() ?? "" : ""
                FileHandle.standardError.write(Data("[dataview] \(level) \(text)\n".utf8))
            }
            return undefined()
        } as @convention(block) () -> JSValue)

        // `native.compile(code, url)`: evaluate `code` as a script named `url`
        // (so errors in it name their file and line); throws what it throws.
        define("compile", { () -> JSValue in
            let a = arguments()
            let code = a.first?.toString() ?? ""
            let url = a.count > 1 ? a[1].toString() ?? "" : ""
            let ctx = JSContext.current()!
            switch Runtime.evaluate(code, url: url, in: ctx) {
            case .success(let v): return v
            case .failure(let e):
                ctx.exception = e
                return undefined()
            }
        } as @convention(block) () -> JSValue)

        native.setObject(locale, forKeyedSubscript: "locale" as NSString)

        guard let source = runtimeSource else { throw Failure(description: "runtime.js is missing from the bundle") }
        let factory: JSValue
        switch Runtime.evaluate(source, url: "konijn://dataview/runtime.js", in: context) {
        case .success(let f): factory = f
        case .failure(let e): throw Failure(description: Runtime.describe(e))
        }
        guard factory.isObject else { throw Failure(description: "runtime") }
        let api: JSValue
        switch Runtime.call(factory, [native], in: context) {
        case .success(let o): api = o
        case .failure(let e): throw Failure(description: e)
        }
        guard api.isObject else { throw Failure(description: "runtime") }
        func get(_ name: String) throws -> JSValue {
            guard let f = api.objectForKeyedSubscript(name), f.isObject else { throw Failure(description: "runtime.\(name)") }
            return f
        }
        runFunction = try get("run")
        fireFunction = try get("fire")
        abortFunction = try get("abort")
    }

    // ----- calls into the runtime -------------------------------------------------

    /// `run(job, path, lang, source)`.
    func run(_ job: Engine.Job) -> Outcome<JSValue, String> {
        Runtime.call(runFunction, [number(job.id), string(job.path), string(job.language.rawValue), string(job.source)], in: context)
    }

    /// `fire(timer)`.
    func fire(_ id: UInt64) {
        _ = Runtime.call(fireFunction, [number(id)], in: context)
    }

    /// `abort(job, message)`: the output so far (JSON) with the error.
    func abort(_ id: UInt64, _ message: String) -> String {
        switch Runtime.call(abortFunction, [number(id), string(message)], in: context) {
        case .success(let v): v.toString() ?? ""
        case .failure: ""
        }
    }

    private func number(_ n: UInt64) -> JSValue { JSValue(double: Double(n), in: context) }
    private func string(_ s: String) -> JSValue { JSValue(object: s, in: context) }

    // ----- C API helpers ----------------------------------------------------------

    /// `f(args…)`; the exception's text (and stack) if it threw.
    static func call(_ f: JSValue, _ args: [JSValue], in context: JSContext) -> Outcome<JSValue, String> {
        let ctx = context.jsGlobalContextRef
        var exception: JSValueRef?
        guard let object = JSValueToObject(ctx, f.jsValueRef, nil) else { return .failure("not a function") }
        let argv: [JSValueRef?] = args.map { $0.jsValueRef }
        let r = argv.withUnsafeBufferPointer { JSObjectCallAsFunction(ctx, object, nil, argv.count, $0.baseAddress, &exception) }
        if let exception {
            return .failure(describe(JSValue(jsValueRef: exception, in: context)))
        }
        return .success(JSValue(jsValueRef: r, in: context))
    }

    /// Run a script with `url` as its name (in stack traces and errors);
    /// the exception it threw on failure.
    static func evaluate(_ source: String, url: String, in context: JSContext) -> Outcome<JSValue, JSValue> {
        let script = jsString(source)
        let name = jsString(url)
        defer {
            JSStringRelease(script)
            JSStringRelease(name)
        }
        var exception: JSValueRef?
        let r = JSEvaluateScript(context.jsGlobalContextRef, script, nil, name, 1, &exception)
        if let exception {
            return .failure(JSValue(jsValueRef: exception, in: context))
        }
        return .success(JSValue(jsValueRef: r, in: context))
    }

    /// JSON text as a JavaScript value (undefined if it isn't JSON).
    static func parseJSON(_ text: String, in context: JSContext) -> JSValue {
        let s = jsString(text)
        defer { JSStringRelease(s) }
        guard let v = JSValueMakeFromJSONString(context.jsGlobalContextRef, s) else { return JSValue(undefinedIn: context) }
        return JSValue(jsValueRef: v, in: context)
    }

    /// An exception as text: its message and, for errors, its stack.
    static func describe(_ exception: JSValue) -> String {
        let message = exception.toString() ?? ""
        if exception.isObject, let stack = exception.objectForKeyedSubscript("stack"), stack.isString,
           let s = stack.toString(), !s.isEmpty {
            return "\(message)\n\(s)"
        }
        return message
    }
}

// ----- the loop ----------------------------------------------------------------------

private final class EngineLoop {
    let inbox: Inbox
    let limits: Dataview.Limits
    let onDone: @Sendable (UInt64, Dataview.Output) -> Void
    let state = EngineState()
    var runtime: Runtime?
    var locale = "en-US"
    /// Blocks still waiting (on timers), with their note and when they're
    /// given up.
    var waiting: [UInt64: (path: String, deadline: ContinuousClock.Instant)] = [:]
    /// Blocks of a note that has a block waiting: they start when it is
    /// done. (runtime.js gives a timer to the first unfinished block of the
    /// note it is set in, so two blocks of a note waiting at once would mix
    /// up their timers and one would hang: the Rust engine runs them
    /// together and has that problem.)
    var queued: [Engine.Job] = []

    init(inbox: Inbox, limits: Dataview.Limits, onDone: @escaping @Sendable (UInt64, Dataview.Output) -> Void) {
        self.inbox = inbox
        self.limits = limits
        self.onDone = onDone
    }

    func run() {
        while autoreleasepool(invoking: step) {}
        runtime = nil
    }

    /// One message (or timeout); false when the inbox closed.
    private func step() -> Bool {
        let nextTimer = state.timers.map(\.at).min()
        let nextDeadline = waiting.values.map(\.deadline).min()
        let next = [nextTimer, nextDeadline].compactMap { $0 }.min()
        let message: Engine.Message?
        switch inbox.receive(until: next) {
        case .closed: return false
        case .timeout: message = nil
        case .message(let m): message = m
        }
        switch message {
        case .vault(let root, let l)?:
            locale = l
            runtime = nil
            waiting.removeAll()
            queued.removeAll()
            state.index = root.map { Index(root: $0) }
            state.timers.removeAll()
            state.finished.removeAll()
        case .changed?:
            state.index?.dirty = true
        case .run(let job)?:
            if waiting.values.contains(where: { $0.path == job.path }) {
                queued.append(job)
            } else if !start(job) {
                return true
            }
        case nil:
            break
        }
        // Timers that are due (those due now: timers they set wait for the
        // next turn, so a block that keeps setting 0 ms timers still meets
        // its deadline).
        if let r = runtime {
            let now = ContinuousClock.now
            while let id = state.popDue(now) {
                r.fire(id)
                _ = state.takeStopped()
            }
        }
        answer()
        return true
    }

    /// Answer the blocks that finished and those that waited too long, and
    /// start queued blocks whose note is free.
    private func answer() {
        while true {
            let finished = state.finished
            state.finished.removeAll()
            for (id, json) in finished {
                waiting[id] = nil
                onDone(id, .parse(json))
            }
            let now = ContinuousClock.now
            for id in waiting.filter({ $0.value.deadline <= now }).keys.sorted() {
                waiting[id] = nil
                guard let r = runtime else { continue }
                let partial = r.abort(id, "The block didn’t finish within \(limits.deadline.components.seconds) seconds")
                onDone(id, .parse(partial))
            }
            guard let i = queued.firstIndex(where: { job in !waiting.values.contains { $0.path == job.path } }) else { return }
            _ = start(queued.remove(at: i))
        }
    }

    /// Start a block; false when it was answered right away with an error.
    private func start(_ job: Engine.Job) -> Bool {
        guard let index = state.index else {
            onDone(job.id, .error("No vault is open"))
            return false
        }
        index.touch(job.path)
        index.refresh()
        if runtime == nil {
            do {
                runtime = try Runtime(state: state, locale: locale, timeLimit: limits.timeLimit)
            } catch {
                onDone(job.id, .error("Konijn’s Dataview runtime failed to start: \(error)"))
                return false
            }
        }
        let started = runtime!.run(job)
        if state.takeStopped() {
            onDone(job.id, .error("Stopped: the code ran for more than \(String(format: "%.0f", limits.timeLimit)) seconds"))
            return false
        }
        if case .failure(let e) = started {
            onDone(job.id, .error(e))
            return false
        }
        waiting[job.id] = (job.path, ContinuousClock.now + limits.deadline)
        return true
    }
}
