import Foundation
import Testing
@testable import KonijnPlugins

struct TestFailure: Error, CustomStringConvertible {
    var description: String
    init(_ d: String) { description = d }
}

/// A fresh, empty folder (symlinks resolved, so paths compare as the app's do).
func tempDir(_ name: String = #function) -> URL {
    let safe = name.filter { $0.isLetter || $0.isNumber }
    let dir = FileManager.default.temporaryDirectory
        .appending(path: "konijn-plugins-\(safe)-\(getpid())-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: dir)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.resolvingSymlinksInPath()
}

func write(_ text: String, to url: URL) {
    try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try! Data(text.utf8).write(to: url)
}

func read(_ url: URL) -> String? {
    try? String(contentsOf: url, encoding: .utf8)
}

/// Options for tests: a short time limit, logs in their own folder, no auto-reload.
func testOptions(_ logs: URL, timeLimit: Double = 0.5, locale: String = "en-US", autoReload: TimeInterval? = nil) -> PluginOptions {
    PluginOptions(timeLimit: timeLimit, logFolder: logs, echoLogs: false, inspectable: false, locale: locale, autoReloadInterval: autoReload)
}

/// Collects what the plugin thread sends.
final class Outbox: @unchecked Sendable {
    private let lock = NSLock()
    private var items: [FromHost] = []

    func push(_ m: FromHost) { lock.withLock { items.append(m) } }

    func next(timeout: Double = 5 * timeScale) async throws -> FromHost {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let m = lock.withLock({ items.isEmpty ? nil : items.removeFirst() }) { return m }
            try await Task.sleep(for: .milliseconds(5))
        }
        throw TestFailure("no message from the plugin host")
    }

    /// The next request (method and args), failing on anything else.
    func request(timeout: Double = 5 * timeScale) async throws -> (call: UInt64, method: String, args: JSONValue) {
        let m = try await next(timeout: timeout)
        guard case .request(_, _, let call, let method, let args) = m else { throw TestFailure("expected a request, got \(m)") }
        return (call, method, args)
    }

    func status(timeout: Double = 5 * timeScale) async throws -> HostStatus {
        let m = try await next(timeout: timeout)
        guard case .status(_, _, let status) = m else { throw TestFailure("expected a status, got \(m)") }
        return status
    }

    /// Nothing more arrives within `wait` seconds.
    func isQuiet(for wait: Double = 0.2) async throws -> Bool {
        try await Task.sleep(for: .milliseconds(Int(wait * 1000)))
        return lock.withLock { items.isEmpty }
    }
}

/// A plugin thread to talk to directly.
struct HostHarness {
    let host: PluginHost
    let outbox: Outbox
    let dir: URL

    init(_ name: String = #function, timeLimit: Double = 0.5) {
        dir = tempDir(name)
        let outbox = Outbox()
        self.outbox = outbox
        host = PluginHost(options: testOptions(dir.appending(path: "logs"), timeLimit: timeLimit)) { outbox.push($0) }
    }

    func spec(_ id: String, _ code: String, permissions: [String] = []) -> LoadSpec {
        LoadSpec(manifest: Manifest(id: id, name: id, version: "1", permissions: permissions), code: code,
                 dataDir: dir.appending(path: "data-\(id)"), settings: JSONObject())
    }

    func load(_ id: String, _ code: String, permissions: [String] = []) {
        host.send(.load(spec(id, code, permissions: permissions)))
    }

    func log(_ id: String) -> String { read(dir.appending(path: "logs/\(id).log")) ?? "" }
}

/// Wait (on the main actor, letting the main queue run) until `condition` holds.
@MainActor
func until(timeout: Double = 5 * timeScale, _ condition: () -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return condition()
}

/// Let the main queue and the plugin thread run for a while.
@MainActor
func settle(_ seconds: Double = 0.15) async {
    try? await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
}

/// A plugin's `main.js` from the body of its class.
func plugin(_ body: String, imports: String = "Plugin") -> String {
    """
    const { \(imports) } = require("konijn");
    module.exports = class extends Plugin {
    \(body)
    };
    """
}

/// How much longer waits may take: on the iOS simulator JavaScriptCore's
/// watchdog fires seconds after a time limit, not tenths, and code stuck
/// until then slows the tests running beside it.
#if os(iOS)
let timeScale: Double = 4
#else
let timeScale: Double = 1
#endif
