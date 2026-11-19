// The plugin thread. Every plugin's JavaScript runs
// here, each plugin in its own JavaScriptCore context on its own virtual
// machine, so a slow or stuck plugin never holds up the app.
//
// Konijn (the main thread, `PluginManager`) sends `ToHost` messages:
// plugins to load, replies, events and a `Mirror` of its state, which
// plugins read synchronously. Plugins answer with `FromHost` messages:
// requests that Konijn carries out the way a user action would be.
//
// The host also answers what it can by itself, off the main thread:
// listing and watching the vault's files, reading notes' metadata, and the
// plugin's own data file.

public import Foundation
import JavaScriptCore
import KonijnCore

/// How the plugin system runs.
public struct PluginOptions: Sendable {
    /// How long one run of a plugin's code may take before it is stopped (seconds).
    public var timeLimit: Double = 5
    /// Where `<id>.log` files go.
    public var logFolder: URL
    /// Echo log lines to stderr (debug builds, `KONIJN_PLUGIN_LOG`).
    public var echoLogs: Bool
    /// Contexts show up in Safari's Web Inspector (debug builds, `KONIJN_INSPECT`).
    public var inspectable: Bool
    /// The language tag plugins see (`app.system.locale`), e.g. `en-US`.
    public var locale: String
    /// How often enabled vault plugins are checked for a changed `main.js`
    /// (nil: never).
    public var autoReloadInterval: TimeInterval? = 1
    /// How long a listing of the vault is trusted without news of a change.
    public var listingFreshness: TimeInterval = 1
    /// How long after a change the vault is listed again for watchers.
    public var vaultChangeDelay: TimeInterval = 0.25

    public init(timeLimit: Double = 5, logFolder: URL, echoLogs: Bool = false, inspectable: Bool = false,
                locale: String = PluginOptions.systemLocale(), autoReloadInterval: TimeInterval? = 1) {
        self.timeLimit = timeLimit
        self.logFolder = logFolder
        self.echoLogs = echoLogs
        self.inspectable = inspectable
        self.locale = locale
        self.autoReloadInterval = autoReloadInterval
    }

    /// The app's options: logs in `~/Library/Logs/Konijn/Plugins` (a
    /// temporary folder when `SupportFolder.ephemeral`).
    public static var standard: PluginOptions {
        let env = ProcessInfo.processInfo.environment
        #if DEBUG
        let debug = true
        #else
        let debug = false
        #endif
        return PluginOptions(logFolder: PluginLogs.defaultFolder(ephemeral: SupportFolder.ephemeral),
                             echoLogs: debug || env["KONIJN_PLUGIN_LOG"] != nil,
                             inspectable: debug || env["KONIJN_INSPECT"] != nil)
    }

    /// The system's language as a tag JavaScript's Intl accepts:
    /// `en_US@rg=nlzzzz` → `en-US`.
    public static func systemLocale() -> String {
        let id = Locale.current.identifier
        let tag = (id.split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? "en_US")
            .replacing("_", with: "-")
        return tag.isEmpty ? "en-US" : tag
    }
}

/// What a plugin loads with.
struct LoadSpec: Sendable {
    var manifest: Manifest
    var code: String
    /// The plugin's folder in the vault (`.konijn/plugins/<id>`): its data and settings.
    var dataDir: URL
    var settings: JSONObject
    /// Tells this load of the plugin from earlier ones: its requests, status
    /// and replies carry it.
    var generation = 0
}

/// What the editor shows, as plugins see it. Offsets are UTF-16.
struct EditorMirror: Sendable, Equatable {
    /// `{ path, title }` or `null`.
    var note: JSONValue = .null
    var text = ""
    var version = 0
    var anchor = 0
    var head = 0
    var focused = false
    var dirty = false

    var notePath: String? { note["path"]?.string }
}

/// One active shortcut: keys (canonical), the command, its key context.
public struct PluginShortcut: Sendable, Equatable {
    public var keys: String
    public var command: String
    /// `Editor`, `Workspace`, `Editor || FindBar`, … (`""`: everywhere).
    public var context: String

    public init(keys: String, command: String, context: String) {
        self.keys = keys
        self.command = command
        self.context = context
    }
}

/// Konijn's state, copied to the plugin thread whenever it changes.
struct Mirror: Sendable {
    var version = ""
    var root: URL?
    /// `{ vault, activeNote, mode, view, sidebarVisible, history }`.
    var workspace: JSONValue = .null
    var editor = EditorMirror()
    var locale = "en-US"
    var dark = false
    /// `{ id, name, owner, hotkeys, when }` of every command.
    var commands: [JSONValue] = []
    /// Active shortcuts, weakest layer first.
    var shortcuts: [PluginShortcut] = []
}

enum ToHost: Sendable {
    case load(LoadSpec)
    case unload(plugin: String)
    /// To the load of the plugin that asked (dropped if it has gone).
    case reply(plugin: String, generation: Int = 0, call: UInt64, result: Result<JSONValue, PluginAPIError>)
    case state(Mirror)
    /// To every plugin, or to one.
    case event(name: String, args: JSONValue, plugin: String? = nil)
    case command(plugin: String, id: String, source: String, args: JSONValue?)
    case uri(plugin: String, path: String, params: JSONObject)
    case setting(plugin: String, key: String, value: JSONValue)
    /// Files may have changed (a rescan, a watcher signal, a write).
    case vaultChanged
}

enum HostStatus: Sendable, Equatable {
    case running
    case failed(String)
    case stopped
}

enum FromHost: Sendable {
    /// `call` 0 wants no reply. `generation`: the load that asked (`LoadSpec`).
    case request(plugin: String, generation: Int, call: UInt64, method: String, args: JSONValue)
    case status(plugin: String, generation: Int, status: HostStatus)
}

/// A queue of messages for the plugin thread.
final class Mailbox<T: Sendable>: @unchecked Sendable {
    private let cond = NSCondition()
    private var items: [T] = []
    private var head = 0
    private var closed = false

    enum Received {
        case message(T)
        case timeout
        case closed
    }

    func send(_ m: T) {
        cond.lock()
        if !closed {
            items.append(m)
            cond.signal()
        }
        cond.unlock()
    }

    /// No more messages; the receiver gets what is queued, then `.closed`.
    func close() {
        cond.lock()
        closed = true
        cond.broadcast()
        cond.unlock()
    }

    func receive(until deadline: Date?) -> Received {
        cond.lock()
        defer { cond.unlock() }
        while head == items.count {
            if closed { return .closed }
            if let deadline {
                if !cond.wait(until: deadline), head == items.count { return closed ? .closed : .timeout }
            } else {
                cond.wait()
            }
        }
        let m = items[head]
        head += 1
        if head > 64, head * 2 > items.count {
            items.removeFirst(head)
            head = 0
        }
        return .message(m)
    }
}

/// The plugin thread: send it messages; it answers through `outbox` (on
/// the plugin thread: hop to where you need them).
final class PluginHost: Sendable {
    private let mailbox = Mailbox<ToHost>()
    private let finished = DispatchSemaphore(value: 0)

    init(options: PluginOptions, outbox: @escaping @Sendable (FromHost) -> Void) {
        let runtime = HostRuntime(options: options, mailbox: mailbox, outbox: outbox)
        let finished = finished
        let thread = Thread {
            runtime.run()
            finished.signal()
        }
        thread.name = "konijn-plugins"
        // JavaScriptCore runs on this thread's stack.
        thread.stackSize = 16 << 20
        thread.start()
    }

    deinit {
        mailbox.close()
    }

    func send(_ m: ToHost) {
        mailbox.send(m)
    }

    /// Unload every plugin (their `onunload` runs) and end the thread;
    /// with `wait`, block up to that many seconds until it has.
    func shutdown(wait: TimeInterval? = nil) {
        mailbox.close()
        if let wait { _ = finished.wait(timeout: .now() + wait) }
    }
}

// MARK: - The thread's state

/// What the native functions know about a loaded plugin.
final class PluginInfo {
    let id: String
    let generation: Int
    let permissions: [String]
    let dataDir: URL
    let log: FileHandle?

    init(id: String, generation: Int, permissions: [String], dataDir: URL, log: FileHandle?) {
        self.id = id
        self.generation = generation
        self.permissions = permissions
        self.dataDir = dataDir
        self.log = log
    }

    func may(_ permission: String) -> Bool { permissions.contains(permission) }
}

/// A plugin whose code is loaded.
struct Loaded {
    var id: String
    /// Tells two loads of the same plugin apart (timers, watchers).
    var serial: Int
    /// The manager's number for this load (`LoadSpec.generation`).
    var generation: Int
    var script: ScriptContext
    /// The prelude's `{ receive, start, unhandled }`.
    var api: JSValue
    var receive: JSValue
}

struct HostTimer {
    var at: Date
    var seq: UInt64
    var serial: Int
    var id: UInt64
}

/// Everything the plugin thread owns. Only ever used on that thread.
final class HostRuntime: @unchecked Sendable {
    let options: PluginOptions
    let mailbox: Mailbox<ToHost>
    let outbox: @Sendable (FromHost) -> Void

    var mirror = Mirror()
    var infos: [Int: PluginInfo] = [:]
    var loaded: [Loaded] = []
    var timers: [HostTimer] = []
    var timerSeq: UInt64 = 0
    var nextSerial = 1
    /// The vault's files as last listed (nil: list again when asked).
    var files: VaultFiles?
    /// Plugins listening for file changes: diff the vault when it changes.
    var watchers: [Int] = []
    /// The listing watchers last heard of, which the next one is diffed
    /// against (kept apart from `files`, which a change throws away).
    var watched: VaultFiles?
    /// Loads whose `onload` failed: dropped once their code has returned.
    var failedLoads: Set<Int> = []
    var meta = MetaCache()
    /// When to list the vault again (changes come in bursts).
    var vaultDue: Date?
    let clock: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss.SSS"
        return f
    }()

    init(options: PluginOptions, mailbox: Mailbox<ToHost>, outbox: @escaping @Sendable (FromHost) -> Void) {
        self.options = options
        self.mailbox = mailbox
        self.outbox = outbox
    }

    func run() {
        var done = false
        while !done {
            autoreleasepool {
                let next = [timers.first?.at, vaultDue].compactMap { $0 }.min()
                switch mailbox.receive(until: next) {
                case .message(let m): handle(m)
                case .timeout: break
                case .closed:
                    done = true
                    return
                }
                fireTimers()
                if let due = vaultDue, due <= Date() {
                    vaultDue = nil
                    relistVault()
                }
            }
        }
        autoreleasepool {
            for l in loaded {
                loaded.removeAll { $0.serial == l.serial }
                unload(l, status: .stopped)
            }
        }
    }

    func handle(_ m: ToHost) {
        switch m {
        case .load(let spec):
            load(spec)
        case .unload(let plugin):
            if let ix = loaded.firstIndex(where: { $0.id == plugin }) {
                let l = loaded.remove(at: ix)
                unload(l, status: .stopped)
            }
        case .reply(let plugin, let generation, let call, let result):
            let payload: JSONValue
            switch result {
            case .success(let value): payload = ["id": .number(Double(call)), "ok": true, "value": value]
            case .failure(.permission(let p)):
                payload = ["id": .number(Double(call)), "ok": false, "error": .string(PluginAPIError.permission(p).message), "permission": .string(p)]
            case .failure(.failed(let e)): payload = ["id": .number(Double(call)), "ok": false, "error": .string(e)]
            }
            guard loaded.contains(where: { $0.id == plugin && $0.generation == generation }) else { return }
            deliver(plugin, "reply", payload)
        case .state(let new):
            let rootChanged = mirror.root?.standardizedFileURL != new.root?.standardizedFileURL
            mirror = new
            if rootChanged {
                files = nil
                watched = nil
                meta = MetaCache()
                vaultDue = nil
            }
        case .event(let name, let args, let plugin):
            let payload: JSONValue = ["name": .string(name), "args": args]
            for id in loaded.map(\.id) where plugin == nil || plugin == id { deliver(id, "event", payload) }
        case .command(let plugin, let id, let source, let args):
            let prefix = "\(plugin)."
            let short = id.hasPrefix(prefix) ? String(id.dropFirst(prefix.count)) : id
            deliver(plugin, "command", ["id": .string(short), "source": .string(source), "args": args ?? .null])
        case .uri(let plugin, let path, let params):
            deliver(plugin, "uri", ["path": .string(path), "params": .object(params)])
        case .setting(let plugin, let key, let value):
            deliver(plugin, "setting", ["key": .string(key), "value": value])
        case .vaultChanged:
            // Reads list again; watchers hear of the change a moment later.
            files = nil
            if !watchers.isEmpty, vaultDue == nil {
                vaultDue = Date().addingTimeInterval(options.vaultChangeDelay)
            }
        }
    }

    // MARK: Loading

    func load(_ spec: LoadSpec) {
        let id = spec.manifest.id
        if let ix = loaded.firstIndex(where: { $0.id == id }) {
            let l = loaded.remove(at: ix)
            unload(l, status: .stopped)
        }
        let script = ScriptContext(name: "Konijn plugin: \(spec.manifest.name)", timeLimit: options.timeLimit, inspectable: options.inspectable)
        let serial = nextSerial
        nextSerial += 1
        infos[serial] = PluginInfo(id: id, generation: spec.generation, permissions: spec.manifest.permissions,
                                   dataDir: spec.dataDir, log: openLog(id))
        func fail(_ message: String) {
            if let p = infos[serial] { writeLog(p, "error", message) }
            infos[serial] = nil
            outbox(.status(plugin: id, generation: spec.generation, status: .failed(ScriptError(text: message).firstLine)))
        }
        // The natives, then the prelude.
        let native = installNatives(script.context, serial: serial)
        let api: JSValue
        switch script.eval(PluginResources.prelude, url: "konijn://prelude.js") {
        case .failure(let e):
            return fail("Konijn’s plugin runtime failed to start: \(e.text)")
        case .success(let f):
            guard f.isObject else { return fail("Konijn’s plugin runtime failed to start: prelude") }
            switch script.call(f, [native]) {
            case .failure(let e): return fail("Konijn’s plugin runtime failed to start: \(e.text)")
            case .success(let o):
                guard o.isObject else { return fail("Konijn’s plugin runtime failed to start: prelude") }
                api = o
            }
        }
        guard let receive = api.objectForKeyedSubscript("receive"), receive.isObject,
              let start = api.objectForKeyedSubscript("start"), start.isObject
        else { return fail("Konijn’s plugin runtime is broken") }
        if let unhandled = api.objectForKeyedSubscript("unhandled"), unhandled.isObject {
            script.onUnhandledRejection(unhandled)
        }
        let source = "(function (module, exports, require) {\n\(spec.code)\n})"
        let factory: JSValue
        switch script.eval(source, url: "konijn-plugin://\(id)/\(spec.manifest.mainFile)") {
        case .failure(let e): return fail("\(spec.manifest.mainFile): \(e.text)")
        case .success(let f): factory = f
        }
        let manifest = spec.manifest.json.serialized()
        let settings = JSONValue.object(spec.settings).serialized(sortedKeys: true)
        loaded.append(Loaded(id: id, serial: serial, generation: spec.generation, script: script, api: api, receive: receive))
        if case .failure(let e) = script.call(start, [factory, manifest, settings]) {
            log(id, "error", e.text)
        }
        checkStopped()
    }

    func unload(_ l: Loaded, status: HostStatus) {
        _ = l.script.call(l.receive, ["unload", l.script.json("{}")])
        checkStopped()
        forget(l.serial)
        outbox(.status(plugin: l.id, generation: l.generation, status: status))
        l.script.collectGarbage()
    }

    /// Drop what the thread keeps for one load of a plugin.
    func forget(_ serial: Int) {
        infos[serial] = nil
        failedLoads.remove(serial)
        watchers.removeAll { $0 == serial }
        if watchers.isEmpty { watched = nil }
        timers.removeAll { $0.serial == serial }
    }

    /// Call the plugin's `receive(kind, payload)`.
    func deliver(_ plugin: String, _ kind: String, _ payload: JSONValue) {
        guard let l = loaded.first(where: { $0.id == plugin }) else { return }
        if case .failure(let e) = l.script.call(l.receive, [kind, l.script.json(payload)]) {
            log(l.id, "error", e.text)
        }
        checkStopped()
    }

    /// A plugin ran past the time limit: it is stopped, without `onunload`
    /// (its code can't be trusted to return), and shows as stopped in
    /// Settings ▸ Plugins; it stays on, so it starts again with the next
    /// reload or launch. A plugin whose `onload` failed (it has already
    /// cleaned up and reported it) is dropped too.
    func checkStopped() {
        while let ix = loaded.firstIndex(where: { $0.script.stopped.take() }) {
            let l = loaded.remove(at: ix)
            let message = "stopped: its code ran for more than \(JSONValue.format(options.timeLimit)) seconds"
            log(l.id, "error", message)
            forget(l.serial)
            outbox(.status(plugin: l.id, generation: l.generation, status: .failed(message)))
        }
        while let ix = loaded.firstIndex(where: { failedLoads.contains($0.serial) }) {
            let l = loaded.remove(at: ix)
            forget(l.serial)
            l.script.collectGarbage()
        }
    }

    func fireTimers() {
        while let t = timers.first, t.at <= Date() {
            timers.removeFirst()
            guard let plugin = loaded.first(where: { $0.serial == t.serial })?.id else { continue }
            deliver(plugin, "timer", ["id": .number(Double(t.id))])
        }
    }

    func addTimer(serial: Int, id: UInt64, ms: Double) {
        timerSeq += 1
        let t = HostTimer(at: Date().addingTimeInterval(ms / 1000), seq: timerSeq, serial: serial, id: id)
        let ix = timers.firstIndex { ($0.at, $0.seq) > (t.at, t.seq) } ?? timers.count
        timers.insert(t, at: ix)
    }

    // MARK: The vault's files

    /// The vault's files, listed again if the last listing may be stale.
    func listing(_ root: URL) -> VaultFiles {
        if let f = files, Date().timeIntervalSince(f.listed) <= options.listingFreshness { return f }
        let f = listVault(root)
        files = f
        return f
    }

    /// List the vault again and tell watching plugins what changed.
    func relistVault() {
        guard let root = mirror.root else { return }
        let new = listVault(root)
        let old = watched
        files = new
        watched = new
        guard let old else { return }
        for (name, args) in diffListings(old.files, new.files) {
            let payload: JSONValue = ["name": .string(name), "args": args]
            for l in loaded where watchers.contains(l.serial) {
                deliver(l.id, "event", payload)
            }
        }
    }

    // MARK: Logs

    func openLog(_ id: String) -> FileHandle? {
        let url = options.logFolder.appending(path: "\(id).log")
        try? FileManager.default.createDirectory(at: options.logFolder, withIntermediateDirectories: true)
        guard FileManager.default.createFile(atPath: url.path(percentEncoded: false), contents: nil) else { return nil }
        return FileHandle(forWritingAtPath: url.path(percentEncoded: false))
    }

    func writeLog(_ p: PluginInfo, _ level: String, _ text: String) {
        let padded = level.count < 5 ? level + String(repeating: " ", count: 5 - level.count) : level
        let line = "\(clock.string(from: Date())) \(padded) \(text)\n"
        if options.echoLogs { try? FileHandle.standardError.write(contentsOf: Data("[\(p.id)] \(line)".utf8)) }
        try? p.log?.write(contentsOf: Data(line.utf8))
    }

    func log(_ id: String, _ level: String, _ text: String) {
        if let p = infos.values.first(where: { $0.id == id }) { writeLog(p, level, text) }
    }
}

// MARK: - Native functions

extension HostRuntime {
    /// `native.call`, `native.send`, `native.log` and `native.timer`
    /// (the top of prelude.js), for the load numbered `serial`.
    func installNatives(_ context: JSContext, serial: Int) -> JSValue {
        let native = JSValue(newObjectIn: context)!
        let call: @convention(block) (JSValue?, JSValue?) -> JSValue? = { [unowned self] method, params in
            let ctx = JSContext.current()!
            let name = HostRuntime.text(method)
            let args = JSONValue.parse(HostRuntime.text(params)) ?? .null
            switch self.syncCall(serial, name, args) {
            case .success(.json(let v)):
                let s = JSStringCreateWithCFString(v.serialized() as CFString)
                defer { JSStringRelease(s) }
                guard let ref = JSValueMakeFromJSONString(ctx.jsGlobalContextRef, s) else { return JSValue(undefinedIn: ctx) }
                return JSValue(jsValueRef: ref, in: ctx)
            case .success(.text(let t)):
                return JSValue(object: t, in: ctx)
            case .failure(let e):
                let error = JSValue(newErrorFromMessage: e.message, in: ctx)
                if case .permission(let p) = e { error?.setValue(p, forProperty: "permission") }
                ctx.exception = error
                return JSValue(undefinedIn: ctx)
            }
        }
        let send: @convention(block) (JSValue?, JSValue?, JSValue?) -> Void = { [unowned self] method, params, id in
            let n = id?.toDouble() ?? 0
            let callID: UInt64 = n.isFinite && n > 0 ? UInt64(min(n, 1.8e19)) : 0
            guard let info = self.infos[serial] else { return }
            self.outbox(.request(plugin: info.id, generation: info.generation, call: callID, method: HostRuntime.text(method),
                                 args: JSONValue.parse(HostRuntime.text(params)) ?? .null))
        }
        let log: @convention(block) (JSValue?, JSValue?) -> Void = { [unowned self] level, text in
            guard let info = self.infos[serial] else { return }
            self.writeLog(info, HostRuntime.text(level), HostRuntime.text(text))
        }
        let timer: @convention(block) (JSValue?, JSValue?) -> Void = { [unowned self] id, ms in
            let n = id?.toDouble() ?? 0
            let timerID: UInt64 = n.isFinite && n > 0 ? UInt64(min(n, 1.8e19)) : 0
            var delay = ms?.toDouble() ?? 0
            if !delay.isFinite { delay = 0 }
            self.addTimer(serial: serial, id: timerID, ms: min(max(delay, 0), 1e9))
        }
        native.setObject(unsafeBitCast(call, to: AnyObject.self), forKeyedSubscript: "call" as NSString)
        native.setObject(unsafeBitCast(send, to: AnyObject.self), forKeyedSubscript: "send" as NSString)
        native.setObject(unsafeBitCast(log, to: AnyObject.self), forKeyedSubscript: "log" as NSString)
        native.setObject(unsafeBitCast(timer, to: AnyObject.self), forKeyedSubscript: "timer" as NSString)
        return native
    }

    /// `String(v)` (`""` for a missing argument).
    static func text(_ v: JSValue?) -> String {
        guard let v, !v.isUndefined else { return "" }
        return v.toString() ?? ""
    }
}

// MARK: - Synchronous calls

/// What a synchronous call returns to JavaScript.
enum Answer {
    case json(JSONValue)
    /// A string handed to JavaScript as is (the editor's text).
    case text(String)
}

extension HostRuntime {
    func syncCall(_ serial: Int, _ method: String, _ params: JSONValue) -> Result<Answer, PluginAPIError> {
        guard let plugin = infos[serial] else { return .failure(.failed("unknown plugin")) }
        let m = mirror
        let root = m.root
        let openNote = m.editor.notePath
        func arg(_ key: String) -> String { params[key]?.string ?? "" }
        func needsVault(_ path: String) -> PluginAPIError? {
            path == openNote || plugin.may("vault") ? nil : .permission("vault")
        }
        func json(_ v: JSONValue) -> Result<Answer, PluginAPIError> { .success(.json(v)) }
        switch method {
        case "app.info":
            return json(["version": .string(m.version), "locale": .string(m.locale), "dark": .bool(m.dark), "platform": .string(HostRuntime.platform)])
        case "workspace.state":
            return json(m.workspace)
        case "editor.state":
            let e = m.editor
            return json(["note": e.note, "version": .int(e.version), "anchor": .int(e.anchor), "head": .int(e.head),
                         "focused": .bool(e.focused), "dirty": .bool(e.dirty)])
        case "editor.text":
            return .success(.text(m.editor.text))
        case "commands.list":
            return json(.array(m.commands))
        case "keymap.hotkeys":
            let id = arg("id")
            var keys: [String] = []
            for s in m.shortcuts where s.command == id && !keys.contains(s.keys) { keys.append(s.keys) }
            return json(.strings(keys))
        case "keymap.commandFor":
            let keys = HostRuntime.normalizeKeys(arg("keys"))
            let context = switch arg("when") {
            case "editor": "Editor"
            case "planner": "PlannerList"
            default: "Workspace"
            }
            let found = m.shortcuts.last { s in
                s.keys == keys && (s.context.isEmpty || s.context == "Workspace" || s.context.contains(context))
            }
            return json(.string(found?.command))
        case "vault.files":
            guard let root else { return json([]) }
            return json(.array(listing(root).files.map(\.json)))
        case "vault.folders":
            guard let root else { return json([]) }
            return json(.strings(listing(root).folders))
        case "vault.exists":
            guard let root else { return json(false) }
            guard case .success(let url) = vaultPath(root, arg("path")) else { return json(false) }
            return json(.bool(FileManager.default.fileExists(atPath: url.path(percentEncoded: false))))
        case "vault.stat":
            guard let root else { return json(.null) }
            let rel = trimmedPath(arg("path"))
            guard case .success(let url) = vaultPath(root, rel), let entry = statFile(url, rel: rel) else { return json(.null) }
            return json(entry.json)
        case "vault.resolveLink":
            guard let root else { return json(.null) }
            return json(.string(Meta.resolveLink(listing(root).files, arg("link"), from: params["from"]?.string)))
        case "vault.linkTo":
            guard let root else { return json(.null) }
            return json(.string(Meta.linkTo(listing(root).files, arg("path"))))
        case "metadata.properties", "metadata.headings", "metadata.links", "metadata.tags":
            guard let root else { return json(method == "metadata.properties" ? .null : []) }
            let path = trimmedPath(arg("path"))
            if let e = needsVault(path) { return .failure(e) }
            let text: String?
            if path == openNote {
                text = m.editor.text
            } else if case .success(let url) = vaultPath(root, path) {
                text = Meta.read(url)
            } else {
                text = nil
            }
            guard let text else { return json(method == "metadata.properties" ? .null : []) }
            switch method {
            case "metadata.properties": return json(Meta.propertiesJSON(text))
            case "metadata.headings": return json(Meta.headings(text))
            case "metadata.links": return json(Meta.linksJSON(listing(root).files, text, from: path))
            default: return json(.strings(Meta.tags(text)))
            }
        case "metadata.backlinks", "metadata.allTags":
            guard plugin.may("vault") else { return .failure(.permission("vault")) }
            guard let root else { return json([]) }
            let files = listing(root).files
            meta.refresh(root, files)
            return json(method == "metadata.backlinks" ? .strings(meta.backlinks(files, arg("path"))) : meta.allTags())
        case "data.load":
            let text = try? String(contentsOf: plugin.dataDir.appending(path: "data.json"), encoding: .utf8)
            return json(text.flatMap(JSONValue.parse) ?? .null)
        case "data.save":
            let data = params["data"] ?? .null
            do {
                try writeAtomic(plugin.dataDir.appending(path: "data.json"), data.fileText)
            } catch {
                return .failure(.failed("couldn’t save data: \(error.localizedDescription)"))
            }
            return json(.null)
        case "plugin.status":
            let running = arg("status") == "running"
            // A failed onload has cleaned up after itself (prelude.js
            // `start`): the load goes once its code returns.
            if !running { failedLoads.insert(serial) }
            outbox(.status(plugin: plugin.id, generation: plugin.generation, status: running ? .running : .failed(arg("message"))))
            return json(.null)
        case "events.watchVault":
            if !watchers.contains(serial) { watchers.append(serial) }
            if let root, watched == nil { watched = listing(root) }
            return json(.null)
        default:
            return .failure(.failed("unknown call \(method)"))
        }
    }

    /// `app.system.platform`.
    #if os(iOS)
    static let platform = "ios"
    #else
    static let platform = "macos"
    #endif

    /// `cmd-shift-d` and `shift-cmd-d` are the same shortcut (strokes that
    /// don't parse are dropped).
    static func normalizeKeys(_ keys: String) -> String {
        keys.split(whereSeparator: { $0.isWhitespace }).compactMap { KeyStroke(parsing: String($0))?.description }.joined(separator: " ")
    }
}
