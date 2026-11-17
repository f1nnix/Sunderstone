// A thin layer over JavaScriptCore (src/plugins/jsc.rs): one context per
// plugin, each on its own virtual machine (its own heap), used only on the
// thread that created it (the plugin thread).
//
// Two things the Rust host relied on are private API in JavaScriptCore
// (JSContextRefPrivate.h): the execution time limit that stops runaway
// code, and the callback for promises rejected with no handler. They are
// looked up at run time; without them plugins still run, just unprotected.

import Foundation
import JavaScriptCore
import Darwin

/// JavaScriptCore's private functions, if this system has them.
enum JSCPrivate {
    typealias ShouldTerminate = @convention(c) (OpaquePointer?, UnsafeMutableRawPointer?) -> Bool
    typealias SetTimeLimit = @convention(c) (OpaquePointer?, Double, ShouldTerminate?, UnsafeMutableRawPointer?) -> Void
    typealias SetRejectionCallback = @convention(c) (OpaquePointer?, OpaquePointer?, UnsafeMutablePointer<OpaquePointer?>?) -> Void

    static let setTimeLimit: SetTimeLimit? = symbol("JSContextGroupSetExecutionTimeLimit")
    static let setUnhandledRejectionCallback: SetRejectionCallback? = symbol("JSGlobalContextSetUnhandledRejectionCallback")

    private static func symbol<T>(_ name: String) -> T? {
        let handle = dlopen("/System/Library/Frameworks/JavaScriptCore.framework/JavaScriptCore", RTLD_NOW | RTLD_NOLOAD)
            ?? UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let p = dlsym(handle, name) else { return nil }
        return unsafeBitCast(p, to: T.self)
    }
}

/// Set (from JavaScriptCore's watchdog) when a context's code ran past its
/// time limit.
final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false

    func set() { lock.withLock { value = true } }

    /// Whether it was set; clears it.
    func take() -> Bool {
        lock.withLock {
            defer { value = false }
            return value
        }
    }
}

/// One plugin's JavaScript context.
final class ScriptContext {
    let context: JSContext
    let stopped = StopFlag()

    /// A new context named `name` (Safari's Web Inspector shows it when
    /// `inspectable`). Any single run of its code that takes longer than
    /// `timeLimit` seconds is stopped.
    init(name: String, timeLimit: Double, inspectable: Bool) {
        context = JSContext(virtualMachine: JSVirtualMachine())
        context.name = name
        context.isInspectable = inspectable
        context.exceptionHandler = { ctx, exception in ctx?.exception = exception }
        if let setLimit = JSCPrivate.setTimeLimit, timeLimit > 0 {
            let group = JSContextGetGroup(context.jsGlobalContextRef)
            setLimit(group, timeLimit, { _, info in
                if let info { Unmanaged<StopFlag>.fromOpaque(info).takeUnretainedValue().set() }
                return true
            }, Unmanaged.passUnretained(stopped).toOpaque())
        }
    }

    deinit {
        // The watchdog's callback points at `stopped`: take the limit off
        // before the flag goes.
        if let setLimit = JSCPrivate.setTimeLimit {
            setLimit(JSContextGetGroup(context.jsGlobalContextRef), .infinity, nil, nil)
        }
    }

    var undefined: JSValue { JSValue(undefinedIn: context) }

    func string(_ s: String) -> JSValue { JSValue(object: s, in: context) }

    /// A value from JSON text (`undefined` if it doesn't parse).
    func json(_ text: String) -> JSValue {
        let s = JSStringCreateWithCFString(text as CFString)
        defer { JSStringRelease(s) }
        guard let v = JSValueMakeFromJSONString(context.jsGlobalContextRef, s) else { return undefined }
        return JSValue(jsValueRef: v, in: context)
    }

    func json(_ value: JSONValue) -> JSValue { json(value.serialized()) }

    /// Run a script with `url` as its name in stack traces; the exception's
    /// text (and stack) if it threw.
    func eval(_ source: String, url: String) -> Result<JSValue, ScriptError> {
        let result = context.evaluateScript(source, withSourceURL: URL(string: url))
        if let e = takeException() { return .failure(e) }
        return .success(result ?? undefined)
    }

    /// Call `f(args…)`.
    @discardableResult
    func call(_ f: JSValue, _ args: [Any]) -> Result<JSValue, ScriptError> {
        let result = f.call(withArguments: args)
        if let e = takeException() { return .failure(e) }
        return .success(result ?? undefined)
    }

    private func takeException() -> ScriptError? {
        guard let e = context.exception else { return nil }
        context.exception = nil
        return ScriptError(text: ScriptContext.describe(e))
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

    /// Call `function(promise, reason)` for promises rejected with no handler.
    func onUnhandledRejection(_ function: JSValue) {
        guard let set = JSCPrivate.setUnhandledRejectionCallback,
              let object = JSValueToObject(context.jsGlobalContextRef, function.jsValueRef, nil)
        else { return }
        set(context.jsGlobalContextRef, object, nil)
    }

    func collectGarbage() {
        JSGarbageCollect(context.jsGlobalContextRef)
    }
}

struct ScriptError: Error, Equatable {
    var text: String
    var firstLine: String { String(text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first ?? "") }
}
