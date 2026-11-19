// src/plugins/host.rs tests, and more of the plugin thread: loading,
// failures, timers, the state mirror, vault events.

import Foundation
import Testing
@testable import KonijnPlugins

@Test func loadsAPluginAndRunsItsCommand() async throws {
    let h = HostHarness()
    let code = """
        const { Plugin } = require("konijn");
        module.exports = class extends Plugin {
          onload() {
            this.addCommand({ id: "hello", name: "Hello", icon: "hand.wave", hotkeys: ["cmd-shift-enter"], run: (ctx) => {
              this.app.ui.notice("hi from " + ctx.source + " " + this.app.date.addDays("2026-11-13", 1));
              setTimeout(() => this.app.ui.notice("later"), 10);
            }});
          }
        };
        """
    h.load("test", code)
    let register = try await h.outbox.request()
    #expect(register.method == "commands.register")
    #expect(register.args["id"] == "test.hello")
    #expect(register.args["hotkeys"]?[0] == "cmd-shift-enter")
    #expect(register.args["icon"] == "hand.wave")
    #expect(try await h.outbox.status() == .running)
    h.host.send(.command(plugin: "test", id: "test.hello", source: "palette", args: nil))
    let notice = try await h.outbox.request()
    #expect(notice.method == "ui.notice")
    #expect(notice.args["message"] == "hi from palette 2026-11-14")
    #expect(try await h.outbox.request().args["message"] == "later")
    h.host.send(.unload(plugin: "test"))
    #expect(try await h.outbox.status() == .stopped)
}

@Test func asyncCallsGetTheirRepliesAndErrorsAreReported() async throws {
    let h = HostHarness()
    let code = """
        const { Plugin, PermissionError } = require("konijn");
        module.exports = class extends Plugin {
          async onload() {
            const text = await this.app.vault.read("a.md");
            this.app.ui.notice("read " + text);
            try { await this.app.vault.read("b.md"); } catch (e) { this.app.ui.notice("denied " + (e instanceof PermissionError)); }
            await this.saveData({ n: 1 });
            this.app.ui.notice("data " + JSON.stringify(await this.loadData()));
            throw new Error("boom");
          }
        };
        """
    h.load("t2", code)
    let first = try await h.outbox.request()
    #expect(first.method == "vault.read")
    h.host.send(.reply(plugin: "t2", call: first.call, result: .success("hello")))
    #expect(try await h.outbox.request().args["message"] == "read hello")
    let second = try await h.outbox.request()
    h.host.send(.reply(plugin: "t2", call: second.call, result: .failure(.permission("vault"))))
    #expect(try await h.outbox.request().args["message"] == "denied true")
    #expect(try await h.outbox.request().args["message"] == #"data {"n":1}"#)
    #expect(try await h.outbox.status() == .failed("boom"))
    #expect(read(h.dir.appending(path: "data-t2/data.json")) == "{\n  \"n\": 1\n}")
}

@Test func aStuckPluginIsStopped() async throws {
    let h = HostHarness()
    h.load("t3", plugin(#"onload() { this.addCommand({ id: "spin", name: "Spin", run: () => { while (true) {} } }); }"#))
    _ = try await h.outbox.request()
    #expect(try await h.outbox.status() == .running)
    h.host.send(.command(plugin: "t3", id: "t3.spin", source: "hotkey", args: nil))
    let status = try await h.outbox.status()
    guard case .failed(let m) = status else {
        Issue.record("expected a failure, got \(status)")
        return
    }
    #expect(m == "stopped: its code ran for more than 0.5 seconds")
    #expect(h.log("t3").contains("stopped: its code ran for more than 0.5 seconds"))
    // It is gone: no onunload, nothing more delivered.
    h.host.send(.command(plugin: "t3", id: "t3.spin", source: "hotkey", args: nil))
    h.host.send(.unload(plugin: "t3"))
    #expect(try await h.outbox.isQuiet())
}

@Test func datesFormatAndParse() async throws {
    let h = HostHarness()
    h.host.send(.state(Mirror(locale: "ru-RU")))
    let code = plugin("""
          onload() {
            const d = this.app.date;
            this.app.ui.notice([
              d.format("2026-11-13", "YYYY-MM-DD"),
              d.format("2026-11-13", "dddd, D MMMM YYYY"),
              d.format("2026-11-13", "MMMM", { locale: "en-US" }),
              d.format("2026-03-01", "YYYY/MM/[Week] WW"),
              d.parse("2026-11-13", "YYYY-MM-DD"),
              d.parse("2026/11/2026-11-13", "YYYY/MM/YYYY-MM-DD"),
              d.parse("13 ноября 2026", "D MMMM YYYY"),
              d.parse("2026-02-30", "YYYY-MM-DD"),
              d.parse("notes", "YYYY-MM-DD"),
              d.weekday("2026-11-13"),
            ].join(" | "));
          }
        """)
    h.load("t4", code)
    #expect(try await h.outbox.request().args["message"]
        == "2026-11-13 | пятница, 13 ноября 2026 | November | 2026/03/Week 09 | 2026-11-13 | 2026-11-13 | 2026-11-13 |  |  | 5")
}

@Test func moreDatePatterns() async throws {
    let h = HostHarness()
    h.host.send(.state(Mirror(locale: "en-US")))
    let code = plugin("""
          onload() {
            const d = this.app.date;
            const t = new Date(2026, 0, 2, 15, 4, 5);
            this.app.ui.notice([
              d.format("2026-11-01", "Do MMM YY, ddd dd d E"),
              d.format("2026-11-02", "Do"), d.format("2026-11-03", "Do"), d.format("2026-11-11", "Do"),
              d.format(t, "HH:mm:ss h:m:s A a hh"),
              d.format("2026-01-01", "W [W]W"),
              d.parse("1st Nov 26", "Do MMM YY"),
              d.parse("Sunday, 1 November 2026", "dddd, D MMMM YYYY"),
              d.fromDate(d.toDate("2024-02-29")),
              d.addDays("2026-12-31", 1), d.addDays("2026-03-01", -1),
              d.today() === d.fromDate(new Date()),
            ].join(" | "));
            try { d.toDate("13.11.2026"); } catch (e) { this.app.ui.notice(e.name + ": " + e.message); }
          }
        """)
    h.load("dates", code)
    #expect(try await h.outbox.request().args["message"]
        == "1st Nov 26, Sun Su 0 7 | 2nd | 3rd | 11th | 15:04:05 3:4:5 PM pm 03 | 1 W1 | 2026-11-01 | 2026-11-01 | 2024-02-29 | 2027-01-01 | 2026-02-28 | true")
    #expect(try await h.outbox.request().args["message"] == "TypeError: not a day: 13.11.2026")
}

@Test func loadFailuresAreReported() async throws {
    let h = HostHarness()
    h.load("bad", "this is not javascript")
    guard case .failed(let m) = try await h.outbox.status() else { throw TestFailure("expected a failure") }
    #expect(m.hasPrefix("main.js: SyntaxError"))
    #expect(!m.contains("\n"))
    #expect(h.log("bad").contains("error main.js: SyntaxError"))

    h.load("none", "module.exports = 42;")
    #expect(try await h.outbox.status() == .failed("main.js must export a Plugin class (module.exports or export default)"))

    h.load("req", #"require("left-pad");"#)
    #expect(try await h.outbox.status() == .failed(#"Cannot find module "left-pad": bundle it into main.js (only "konijn" is provided)"#))

    // `export default` (exports.default) works too.
    h.load("esm", #"const { Plugin } = require("larch"); exports.default = class extends Plugin { onload() { this.app.ui.notice(this.manifest.id); } };"#)
    #expect(try await h.outbox.request().args["message"] == "esm")
    #expect(try await h.outbox.status() == .running)
}

@Test func unloadRunsOnunloadAndDisposers() async throws {
    let h = HostHarness()
    let code = plugin("""
          onload() {
            this.register(() => this.app.ui.notice("first"));
            this.registerEvent({ dispose: () => this.app.ui.notice("second") });
            this.registerInterval(() => this.app.ui.notice("tick"), 20);
          }
          onunload() { this.app.ui.notice("unload"); }
        """)
    h.load("u", code)
    #expect(try await h.outbox.status() == .running)
    #expect(try await h.outbox.request().args["message"] == "tick")
    #expect(try await h.outbox.request().args["message"] == "tick")
    h.host.send(.unload(plugin: "u"))
    var messages: [String] = []
    while true {
        let m = try await h.outbox.next()
        if case .status(_, _, let s) = m {
            #expect(s == .stopped)
            break
        }
        if case .request(_, _, _, _, let args) = m, let text = args["message"]?.string, text != "tick" { messages.append(text) }
    }
    // onunload, then the disposers in reverse order.
    #expect(messages == ["unload", "second", "first"])
    #expect(try await h.outbox.isQuiet(for: 0.1))
}

@Test func loadingAgainReplacesTheOldOne() async throws {
    let h = HostHarness()
    h.load("again", plugin(#"onload() { setTimeout(() => this.app.ui.notice("old timer"), 150); } onunload() { this.app.ui.notice("old unload"); }"#))
    #expect(try await h.outbox.status() == .running)
    h.load("again", plugin(#"onload() { this.app.ui.notice("new"); }"#))
    #expect(try await h.outbox.request().args["message"] == "old unload")
    #expect(try await h.outbox.status() == .stopped)
    #expect(try await h.outbox.request().args["message"] == "new")
    #expect(try await h.outbox.status() == .running)
    // The old load's timer died with it.
    #expect(try await h.outbox.isQuiet(for: 0.3))
}

@Test func timersAndIntervals() async throws {
    let h = HostHarness()
    let code = plugin("""
          onload() {
            let n = 0;
            const id = setInterval(() => { n++; this.app.ui.notice("i" + n); if (n === 3) clearInterval(id); }, 5);
            const t = setTimeout(() => this.app.ui.notice("cancelled"), 5);
            clearTimeout(t);
            setTimeout(() => this.app.ui.notice("b"), 160);
            setTimeout(() => this.app.ui.notice("a"), 120);
            queueMicrotask(() => this.app.ui.notice("micro"));
            setTimeout(() => { throw new Error("in a timer"); }, 200);
          }
        """)
    h.load("timers", code)
    var messages: [String] = []
    while messages.count < 7 {
        let m = try await h.outbox.next()
        if case .request(_, _, _, let method, let args) = m {
            messages.append(method == "ui.error" ? "error: " + (args["message"]?.string ?? "") : args["message"]?.string ?? "")
        }
    }
    #expect(messages == ["micro", "i1", "i2", "i3", "a", "b", "error: in a timer"])
    #expect(h.log("timers").contains("error Timer: Error: in a timer"))
}

@Test func syncCallsReadTheMirror() async throws {
    let h = HostHarness()
    let vault = tempDir()
    write("# One\n[[Two]] #tag\n", to: vault.appending(path: "notes/One.md"))
    write("x", to: vault.appending(path: "Two.md"))
    write("hidden", to: vault.appending(path: ".git/config"))
    write("pkg", to: vault.appending(path: "node_modules/x.js"))
    var m = Mirror(version: "0.2.0", root: vault, locale: "de-DE", dark: true)
    m.workspace = ["vault": ["name": "V", "path": .string(vault.path)], "mode": "editing"]
    m.editor = EditorMirror(note: Support.noteRef("notes/One.md"), text: "# One\n[[Two]] #tag\n", version: 7, anchor: 2, head: 4, focused: true, dirty: true)
    m.commands = [PluginCommandInfo(id: "go.back", name: "Back", owner: "konijn", hotkeys: ["cmd-["]).json]
    m.shortcuts = [PluginShortcut(keys: "cmd-[", command: "go.back", context: ""),
                   PluginShortcut(keys: "alt-cmd-left", command: "go.back", context: ""),
                   PluginShortcut(keys: "cmd-shift-left", command: "text.select-line-start", context: "Editor"),
                   PluginShortcut(keys: "cmd-shift-left", command: "daily-notes.previous", context: "Workspace")]
    h.host.send(.state(m))
    let code = plugin("""
          onload() {
            const a = this.app, e = a.editor;
            const out = {
              version: a.version, locale: a.system.locale, dark: a.system.dark, platform: a.system.platform,
              mode: a.workspace.mode, vault: a.workspace.vault.name,
              note: e.note.title, text: e.text, ver: e.version, sel: e.selection, lines: e.lineCount, line0: e.line(0), line9: e.line(9),
              focused: e.focused, dirty: e.dirty, off: e.offsetAt({ line: 1, ch: 2 }), pos: e.positionAt(8), got: e.get({ from: { line: 1, ch: 0 }, to: { line: 1, ch: 7 } }),
              files: a.vault.files().map((f) => f.path), notes: a.vault.notes("notes").map((f) => f.stem), folders: a.vault.folders(),
              shallow: a.vault.files({ folder: "notes", recursive: false, ext: ".MD" }).length,
              exists: [a.vault.exists("Two.md"), a.vault.exists("notes"), a.vault.exists("nope.md"), a.vault.exists("../x")],
              stat: a.vault.stat("Two.md").size, statFolder: a.vault.stat("notes") === undefined,
              resolve: a.vault.resolveLink("Two#x", "notes/One.md"), link: a.vault.linkTo("notes/One.md"),
              headings: a.metadata.headings("notes/One.md"), tags: a.metadata.tags("notes/One.md"),
              links: a.metadata.links("notes/One.md").map((l) => l.path),
              commands: a.commands.list().map((c) => c.id), get: a.commands.get("go.back").name,
              hotkeys: a.keymap.hotkeys("go.back"),
              forEditor: a.keymap.commandFor("shift-cmd-left", "editor"), forVault: a.keymap.commandFor("cmd-shift-left"),
              none: a.keymap.commandFor("cmd-y") === undefined,
              display: [a.keymap.display("cmd-shift-left"), a.keymap.display("alt-cmd-d"), a.keymap.display("cmd-k cmd-d"), a.keymap.display("ctrl-enter"), a.keymap.display("cmd--")],
              planner: a.planner.visible, api: require("konijn").apiVersion,
            };
            this.app.ui.notice(JSON.stringify(out));
          }
        """)
    h.load("reader", code)
    let r = try await h.outbox.request()
    let out = try #require(JSONValue.parse(r.args["message"]?.string ?? ""))
    #expect(out["version"] == "0.2.0")
    #expect(out["locale"] == "de-DE")
    #expect(out["dark"] == true)
    #expect(out["platform"]?.string == HostRuntime.platform)
    #expect(out["mode"] == "editing")
    #expect(out["vault"] == "V")
    #expect(out["note"] == "One")
    #expect(out["ver"] == 7)
    #expect(out["sel"] == ["anchor": ["line": 0, "ch": 2], "head": ["line": 0, "ch": 4]])
    #expect(out["lines"] == 3)
    #expect(out["line0"] == "# One")
    #expect(out["line9"] == "")
    #expect(out["focused"] == true)
    #expect(out["dirty"] == true)
    #expect(out["off"] == 8)
    #expect(out["pos"] == ["line": 1, "ch": 2])
    #expect(out["got"] == "[[Two]]")
    #expect(out["files"] == ["Two.md", "notes/One.md"])
    #expect(out["notes"] == ["One"])
    #expect(out["folders"] == ["notes"])
    #expect(out["shallow"] == 1)
    #expect(out["exists"] == [true, true, false, false])
    #expect(out["stat"] == 1)
    #expect(out["statFolder"] == true)
    #expect(out["resolve"] == "Two.md")
    #expect(out["link"] == "One")
    #expect(out["headings"] == [["level": 1, "text": "One", "line": 0]])
    #expect(out["tags"] == ["tag"])
    #expect(out["links"] == ["Two.md"])
    #expect(out["commands"] == ["go.back"])
    #expect(out["get"] == "Back")
    #expect(out["hotkeys"] == ["cmd-[", "alt-cmd-left"])
    #expect(out["forEditor"] == "daily-notes.previous")
    #expect(out["forVault"] == "daily-notes.previous")
    #expect(out["none"] == true)
    #expect(out["display"] == ["⇧⌘←", "⌥⌘D", "⌘K ⌘D", "⌃↩", "⌘-"])
    #expect(out["planner"] == false)
    #expect(out["api"] == "1.0")
}

@Test func permissionsAreCheckedOnThePluginThread() async throws {
    let h = HostHarness()
    let vault = tempDir()
    write("---\ntags: [a]\n---\nx", to: vault.appending(path: "Other.md"))
    var m = Mirror(root: vault)
    m.editor = EditorMirror(note: Support.noteRef("Open.md"), text: "---\nk: v\n---\n# H\n", version: 1)
    h.host.send(.state(m))
    let code = plugin("""
          onload() {
            const md = this.app.metadata, out = [];
            out.push(JSON.stringify(md.properties("Open.md")));
            out.push(JSON.stringify(md.headings("/Open.md")));
            for (const f of [() => md.properties("Other.md"), () => md.backlinks("Open.md"), () => md.allTags()]) {
              try { f(); out.push("allowed"); } catch (e) { out.push(e.name + " " + e.permission + " " + (e instanceof PermissionError) + " " + e.message); }
            }
            this.app.ui.notice(out.join(" | "));
          }
        """, imports: "Plugin, PermissionError")
    h.load("noperm", code)
    let denied = #"PermissionError vault true This needs the "vault" permission in manifest.json"#
    #expect(try await h.outbox.request().args["message"]?.string
        == #"{"k":"v"} | [{"level":1,"text":"H","line":3}] | \#(denied) | \#(denied) | \#(denied)"#)
}

@Test func metadataWithTheVaultPermission() async throws {
    let h = HostHarness()
    let vault = tempDir()
    write("---\ntags: [home, trip]\ndate: 2026-11-13\nn: 3\nflag: yes\nempty:\n---\n# A\nsee [[B]] #idea\n", to: vault.appending(path: "A.md"))
    write("back to [[A]] #idea #other\n", to: vault.appending(path: "B.md"))
    write("[x](A.md) #idea\n", to: vault.appending(path: "sub/C.md"))
    h.host.send(.state(Mirror(root: vault)))
    let code = plugin("""
          onload() {
            const md = this.app.metadata;
            this.app.ui.notice(JSON.stringify({
              props: md.properties("A.md"), missing: md.properties("Nope.md") === undefined, noHeadings: md.headings("Nope.md"),
              backlinks: md.backlinks("A.md"), allTags: md.allTags(),
            }));
          }
        """)
    h.load("meta", code, permissions: ["vault"])
    let out = try #require(JSONValue.parse(try await h.outbox.request().args["message"]?.string ?? ""))
    #expect(out["props"] == ["tags": ["home", "trip"], "date": "2026-11-13", "n": 3, "flag": true, "empty": .null])
    #expect(out["missing"] == true)
    #expect(out["noHeadings"] == [])
    #expect(out["backlinks"] == ["B.md", "sub/C.md"])
    #expect(out["allTags"] == [["tag": "idea", "count": 3], ["tag": "home", "count": 1], ["tag": "other", "count": 1], ["tag": "trip", "count": 1]])
}

@Test func watchedVaultChangesBecomeEvents() async throws {
    let h = HostHarness()
    let vault = tempDir()
    write("a", to: vault.appending(path: "a.md"))
    write("b", to: vault.appending(path: "b.txt"))
    write("c", to: vault.appending(path: "c.md"))
    h.host.send(.state(Mirror(root: vault)))
    let code = plugin("""
          onload() {
            const n = (kind) => (f, old) => this.app.ui.notice(kind + " " + f.path + (old ? " from " + old : ""));
            for (const k of ["create", "modify", "delete", "rename"]) this.registerEvent(this.app.vault.on(k, n(k)));
            this.app.metadata.on("change", (p) => this.app.ui.notice("meta " + p));
          }
        """)
    h.load("watch", code)
    #expect(try await h.outbox.status() == .running)
    try FileManager.default.moveItem(at: vault.appending(path: "a.md"), to: vault.appending(path: "moved.md"))
    try FileManager.default.removeItem(at: vault.appending(path: "c.md"))
    write("new", to: vault.appending(path: "new.md"))
    write("bigger", to: vault.appending(path: "b.txt"))
    h.host.send(.vaultChanged)
    var events: [String] = []
    for _ in 0..<6 {
        let r = try await h.outbox.request()
        events.append(r.args["message"]?.string ?? "")
    }
    #expect(events == ["rename moved.md from a.md", "meta moved.md", "create new.md", "meta new.md", "delete c.md", "modify b.txt"])
    #expect(try await h.outbox.isQuiet(for: 0.4))
}

@Test func uriAndSettingMessages() async throws {
    let h = HostHarness()
    let code = plugin("""
          options = this.settings({ name: { type: "text", title: "Name", default: "x" }, n: { type: "number", title: "N", default: 1 } });
          onload() {
            this.registerUriHandler("/go/", (params) => this.app.ui.notice("go " + JSON.stringify(params) + " " + this.options.name));
            this.registerUriHandler("", () => this.app.ui.notice("root"));
            this.options.on("change", (key) => this.app.ui.notice("changed " + key + " " + this.options[key]));
            try { this.settings({}); } catch (e) { this.app.ui.notice(e.message); }
          }
        """)
    h.host.send(.load(LoadSpec(manifest: Manifest(id: "links", name: "Links"), code: code, dataDir: h.dir, settings: JSONObject([("name", "saved")]))))
    let schema = try await h.outbox.request()
    #expect(schema.method == "settings.schema")
    #expect(schema.args["schema"]?.object?.keys == ["name", "n"])
    #expect(try await h.outbox.request().args["message"] == "settings() can only be called once")
    #expect(try await h.outbox.status() == .running)
    h.host.send(.uri(plugin: "links", path: "go", params: JSONObject([("day", "2026-11-20")])))
    #expect(try await h.outbox.request().args["message"] == #"go {"day":"2026-11-20"} saved"#)
    h.host.send(.uri(plugin: "links", path: "", params: JSONObject()))
    #expect(try await h.outbox.request().args["message"] == "root")
    h.host.send(.setting(plugin: "links", key: "n", value: 5))
    #expect(try await h.outbox.request().args["message"] == "changed n 5")
    // Undeclared keys are ignored; unknown links are logged.
    h.host.send(.setting(plugin: "links", key: "other", value: 1))
    h.host.send(.uri(plugin: "links", path: "nope", params: JSONObject()))
    #expect(try await h.outbox.isQuiet())
    #expect(h.log("links").contains("warn  No handler for konijn://plugin/links/nope"))
}

@Test func errorsInHandlersAreReported() async throws {
    let h = HostHarness()
    let code = plugin("""
          onload() {
            this.addCommand({ id: "throw", name: "T", run: () => { throw new Error("sync boom"); } });
            this.addCommand({ id: "reject", name: "R", run: async () => { throw new Error("async boom"); } });
            this.app.workspace.on("note-open", () => { throw new Error("event boom"); });
            this.addCommand({ id: "unhandled", name: "U", run: () => { Promise.reject(new Error("nobody")); } });
            console.log("hello", { a: 1 }, [2], undefined, () => 1);
            console.info("info"); console.warn("warn"); console.debug("debug");
            this.log("via log");
          }
        """)
    h.load("errs", code)
    for _ in 0..<3 { _ = try await h.outbox.request() }
    #expect(try await h.outbox.status() == .running)
    for (id, message) in [("throw", "sync boom"), ("reject", "async boom"), ("unhandled", "nobody")] {
        h.host.send(.command(plugin: "errs", id: "errs.\(id)", source: "hotkey", args: nil))
        let r = try await h.outbox.request()
        #expect(r.method == "ui.error")
        #expect(r.call == 0)
        #expect(r.args["message"]?.string == message)
    }
    h.host.send(.event(name: "workspace:note-open", args: [.null]))
    #expect(try await h.outbox.request().args["message"] == "event boom")
    let log = h.log("errs")
    #expect(log.contains(#"log   hello {"a":1} [2] undefined [Function anonymous]"#))
    #expect(log.contains("info  info"))
    #expect(log.contains("warn  warn"))
    #expect(log.contains("log   debug"))
    #expect(log.contains("log   via log"))
    #expect(log.contains("error Command throw: Error: sync boom"))
    #expect(log.contains("error Unhandled rejection: Error: nobody"))
    #expect(log.contains("error workspace:note-open: Error: event boom"))
    let first = try #require(log.split(separator: "\n").first)
    #expect(first.wholeMatch(of: /\d\d:\d\d:\d\d\.\d\d\d log   hello .*/) != nil)
}

@Test func notYetAvailableParts() async throws {
    let h = HostHarness()
    let code = plugin("""
          async onload() {
            const out = [];
            for (const f of [() => this.app.tasks.query(), () => this.app.reminders.syncing, () => this.app.calendar.events(),
                             () => this.app.vault.readBinary("a"), () => this.app.ui.menu([]), () => this.app.system.fetch("x")]) {
              try { f(); out.push("ran"); } catch (e) { out.push(e.message); }
            }
            this.app.ui.notice(out.join(" | "));
            try { await this.app.commands.run("x.y"); } catch (e) { this.app.ui.notice(e.message); }
          }
        """)
    h.load("later", code)
    #expect(try await h.outbox.request().args["message"]
        == "app.tasks is not available in this version of Konijn yet | app.reminders is not available in this version of Konijn yet | app.calendar is not available in this version of Konijn yet | vault.readBinary is not available in this version of Konijn yet | app.ui.menu is not available in this version of Konijn yet | app.system.fetch is not available in this version of Konijn yet")
    let run = try await h.outbox.request()
    #expect(run.method == "commands.run")
    h.host.send(.reply(plugin: "later", call: run.call, result: .failure(.failed("no command x.y"))))
    #expect(try await h.outbox.request().args["message"] == "no command x.y")
}

@Test func unknownSyncCallsAreErrors() {
    let runtime = HostRuntime(options: testOptions(tempDir()), mailbox: Mailbox(), outbox: { _ in })
    guard case .failure(let e) = runtime.syncCall(1, "app.info", .null) else { Issue.record("expected a failure"); return }
    #expect(e == .failed("unknown plugin"))
    runtime.infos[1] = PluginInfo(id: "p", generation: 1, permissions: [], dataDir: tempDir(), log: nil)
    guard case .failure(let u) = runtime.syncCall(1, "app.nope", .null) else { Issue.record("expected a failure"); return }
    #expect(u == .failed("unknown call app.nope"))
    // Without a vault, listings are empty and lookups find nothing.
    guard case .success(.json(let files)) = runtime.syncCall(1, "vault.files", .null) else { Issue.record("files"); return }
    #expect(files == [])
    guard case .success(.json(let exists)) = runtime.syncCall(1, "vault.exists", ["path": "a.md"]) else { Issue.record("exists"); return }
    #expect(exists == false)
    guard case .success(.json(let props)) = runtime.syncCall(1, "metadata.properties", ["path": "a.md"]) else { Issue.record("props"); return }
    #expect(props == .null)
    guard case .success(.json(let headings)) = runtime.syncCall(1, "metadata.headings", ["path": "a.md"]) else { Issue.record("headings"); return }
    #expect(headings == [])
    guard case .success(.json(let info)) = runtime.syncCall(1, "app.info", .null) else { Issue.record("info"); return }
    #expect(info["platform"]?.string == HostRuntime.platform)
    guard case .failure(let p) = runtime.syncCall(1, "metadata.allTags", .null) else { Issue.record("allTags"); return }
    #expect(p == .permission("vault"))
}

@Test func shutdownUnloadsEveryPlugin() async throws {
    let dir = tempDir()
    let outbox = Outbox()
    let host = PluginHost(options: testOptions(dir)) { outbox.push($0) }
    host.send(.load(LoadSpec(manifest: Manifest(id: "a", name: "A"), code: plugin(#"onunload() { this.app.ui.notice("bye a"); }"#), dataDir: dir, settings: JSONObject())))
    host.send(.load(LoadSpec(manifest: Manifest(id: "b", name: "B"), code: plugin(#"onunload() { this.app.ui.notice("bye b"); }"#), dataDir: dir, settings: JSONObject())))
    #expect(try await outbox.status() == .running)
    #expect(try await outbox.status() == .running)
    host.shutdown(wait: 2)
    var seen: [String] = []
    while let m = try? await outbox.next(timeout: 0.3) {
        switch m {
        case .request(_, _, _, _, let args): seen.append(args["message"]?.string ?? "")
        case .status(let p, _, let s): seen.append("\(p) \(s)")
        }
    }
    #expect(seen == ["bye a", "a stopped", "bye b", "b stopped"])
}

@Test func settingsNamesAndEvents() async throws {
    let h = HostHarness()
    h.load("s", plugin(#"""
          onload() {
            const n = (s) => this.app.ui.notice(String(s));
            try { this.settings({ on: { type: "switch", default: true } }); } catch (e) { n(e.message); }
            const v = this.settings({ name: { type: "text", default: "x" } });
            try { v.on("changed", () => {}); } catch (e) { n(e.message); }
            n(v.name);
            this.saveData(undefined).then(() => n("saved"), (e) => n("save failed"));
          }
        """#))
    #expect(try await h.outbox.request().args["message"] == #"a setting can't be called "on": the values object has a method of that name"#)
    _ = try await h.outbox.request() // settings.schema
    #expect(try await h.outbox.request().args["message"] == #"settings have no "changed" event (only "change")"#)
    #expect(try await h.outbox.request().args["message"] == "x")
    #expect(try await h.outbox.request().args["message"] == "saved")
}

@Test func aFailedOnloadCleansUpAndGoes() async throws {
    let h = HostHarness()
    h.load("f", plugin(#"""
          async onload() {
            setInterval(() => this.app.ui.notice("tick"), 20);
            this.register(() => this.app.ui.notice("cleanup"));
            await null;
            throw new Error("boom");
          }
          onunload() { this.app.ui.notice("unload"); }
        """#))
    #expect(try await h.outbox.request().args["message"] == "unload")
    #expect(try await h.outbox.request().args["message"] == "cleanup")
    #expect(try await h.outbox.status() == .failed("boom"))
    // Its timer died with it, and events no longer reach it.
    h.host.send(.event(name: "workspace:note-open", args: [.null]))
    #expect(try await h.outbox.isQuiet(for: 0.2))
}
