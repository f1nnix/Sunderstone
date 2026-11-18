// src/plugins/jsc.rs tests, plus the private-API lookups.

import Foundation
import JavaScriptCore
import Testing
@testable import KonijnPlugins

private func jsonText(_ c: ScriptContext, _ v: JSValue) -> String? {
    guard !v.isUndefined, let s = JSValueCreateJSONString(c.context.jsGlobalContextRef, v.jsValueRef, 0, nil) else { return nil }
    defer { JSStringRelease(s) }
    return JSStringCopyCFString(nil, s) as String
}

@Test func evaluatesAndConverts() throws {
    let c = ScriptContext(name: "test", timeLimit: 2, inspectable: false)
    let v = try c.eval("({ a: [1, 'два', true], b: null })", url: "test.js").get()
    #expect(jsonText(c, v) == #"{"a":[1,"два",true],"b":null}"#)
    let s = try c.eval("'émoji 🎉'.length", url: "test.js").get()
    #expect(s.toDouble() == 8)
    guard case .failure(let err) = c.eval("null.x", url: "test.js") else {
        Issue.record("expected an exception")
        return
    }
    #expect(err.text.contains("TypeError"))
    let parsed = c.json(#"{"x": "y"}"#)
    #expect(parsed.objectForKeyedSubscript("x").toString() == "y")
    #expect(c.json("not json").isUndefined)
}

@Test func promiseJobsRunWhenTheCallReturns() throws {
    let c = ScriptContext(name: "test", timeLimit: 2, inspectable: false)
    _ = try c.eval("globalThis.log = []; Promise.resolve().then(() => log.push('then')); log.push('sync');", url: "t.js").get()
    let v = try c.eval("log.join(',')", url: "t.js").get()
    #expect(v.toString() == "sync,then")
}

@Test func runawayCodeIsStopped() throws {
    #expect(JSCPrivate.setTimeLimit != nil, "JSContextGroupSetExecutionTimeLimit is missing")
    let c = ScriptContext(name: "test", timeLimit: 0.2, inspectable: false)
    let started = Date()
    guard case .failure = c.eval("while (true) {}", url: "loop.js") else {
        Issue.record("the loop should have been stopped")
        return
    }
    #expect(Date().timeIntervalSince(started) < 2 * timeScale)
    #expect(c.stopped.take())
    #expect(!c.stopped.take())
    // The context still works afterwards.
    #expect(try c.eval("1 + 1", url: "t.js").get().toDouble() == 2)
}

@Test func exceptionsCarryTheirStack() throws {
    let c = ScriptContext(name: "test", timeLimit: 2, inspectable: false)
    guard case .failure(let e) = c.eval("function f() { throw new Error('boom'); }\nf();", url: "konijn-plugin://x/main.js") else {
        Issue.record("expected an exception")
        return
    }
    #expect(e.firstLine == "Error: boom")
    #expect(e.text.contains("konijn-plugin://x/main.js"))
    // A thrown string has no stack.
    guard case .failure(let s) = c.eval("throw 'plain'", url: "t.js") else { return }
    #expect(s.text == "plain")
}

@Test func unhandledRejectionsReachTheCallback() throws {
    #expect(JSCPrivate.setUnhandledRejectionCallback != nil, "JSGlobalContextSetUnhandledRejectionCallback is missing")
    let c = ScriptContext(name: "test", timeLimit: 2, inspectable: false)
    let handler = try c.eval("globalThis.seen = []; (function (promise, reason) { seen.push(String(reason)); })", url: "t.js").get()
    c.onUnhandledRejection(handler)
    _ = try c.eval("Promise.reject('nope'); Promise.reject('handled').catch(() => {});", url: "t.js").get()
    let seen = try c.eval("seen.join(',')", url: "t.js").get()
    #expect(seen.toString() == "nope")
}
