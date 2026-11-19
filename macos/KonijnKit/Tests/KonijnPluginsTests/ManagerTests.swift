// PluginManager: discovery, lifecycle, settings, links, events, and the
// asynchronous half of the API (src/plugins/mod.rs), against the fake app.

import Foundation
import Testing
@testable import KonijnPlugins

@MainActor @Test func discoversBuiltInAndVaultPlugins() async throws {
    let builtin = BuiltinPlugin(manifest: Manifest(id: "alpha", name: "Alpha builtin"), code: plugin("onload() {}"))
    let other = BuiltinPlugin(manifest: Manifest(id: "omega", name: "Omega"), code: plugin("onload() {}"))
    let rig = Rig(builtins: [builtin, other])
    rig.addPlugin("zeta", code: plugin("onload() {}"))
    rig.addPlugin("beta", code: plugin("onload() {}"), enable: false)
    rig.addPlugin("alpha", name: "Alpha in the vault", code: plugin("onload() {}"), enable: false)
    write(#"{ "id": "Bad", "name": "Bad" }"#, to: rig.url(".konijn/plugins/Bad/manifest.json"))
    write(#"{ "id": "other", "name": "Mismatch" }"#, to: rig.url(".konijn/plugins/mismatch/manifest.json"))
    write("{ nope", to: rig.url(".konijn/plugins/broken/manifest.json"))
    write("x", to: rig.url(".konijn/plugins/nomanifest/main.js"))
    write(#"{"k": 1}"#, to: rig.url(".konijn/plugins/zeta/settings.json"))
    try await rig.start("zeta")
    let m = rig.manager
    #expect(m.entries.map(\.id) == ["omega", "alpha", "beta", "zeta"])
    #expect(m.entries.map(\.builtin) == [true, false, false, false])
    #expect(m.entries.map(\.enabled) == [true, false, false, true])
    #expect(m.entry("alpha")?.manifest.name == "Alpha in the vault")
    #expect(m.entry("zeta")?.settings == JSONObject([("k", 1)]))
    #expect(m.entry("zeta")?.dir == rig.url(".konijn/plugins/zeta/"))
    #expect(m.entry("omega")?.dir == rig.url(".konijn/plugins/omega/"))
    #expect(await until { m.entry("omega")?.status == .running })
    #expect(m.entry("beta")?.status == .off)
    #expect(m.pluginsFolder == rig.url(".konijn/plugins/"))
    // Turning one on writes every plugin's state.
    m.setEnabled("beta", true)
    #expect(m.entry("beta")?.status == .starting)
    #expect(read(rig.url(".konijn/plugins.json")) == "{\n  \"alpha\": false,\n  \"beta\": true,\n  \"omega\": true,\n  \"zeta\": true\n}")
    #expect(await until { m.entry("beta")?.status == .running })
    // No vault: nothing.
    m.setVault(nil)
    #expect(m.entries.isEmpty)
    #expect(m.pluginsFolder == nil)
    #expect(m.folderChoices() == [PluginChoice(value: "", title: "Vault root")])
}

@MainActor @Test func aBadPluginsJSONTurnsEverythingToDefaults() async throws {
    let rig = Rig(builtins: [BuiltinPlugin(manifest: Manifest(id: "b", name: "B"), code: plugin("onload() {}"))])
    rig.addPlugin("v", code: plugin("onload() {}"))
    write(#"{"v": true, "b": "no"}"#, to: rig.url(".konijn/plugins.json"))
    rig.manager.setVault(rig.root)
    #expect(rig.manager.entries.map(\.enabled) == [true, false])
}

@MainActor @Test func failuresStopThePluginWithANotice() async throws {
    let rig = Rig(timeLimit: 0.3)
    rig.addPlugin("fails", name: "Fails", code: plugin(#"async onload() { this.addCommand({ id: "c", name: "C", run() {} }); await null; throw new Error("boom"); }"#))
    rig.addPlugin("spins", name: "Spins", code: plugin(#"onload() { this.addCommand({ id: "s", name: "S", run() { for (;;) {} } }); }"#))
    rig.addPlugin("nocode", name: "No Code", code: "")
    try FileManager.default.removeItem(at: rig.url(".konijn/plugins/nocode/main.js"))
    rig.addPlugin("syntax", name: "Syntax", code: "function (")
    try await rig.start("spins")
    let m = rig.manager
    #expect(await until { m.entry("fails")?.status == .failed("boom") })
    #expect(await rig.notice { $0 == "Fails stopped: boom" } != nil)
    #expect(m.entry("nocode")?.status == .failed("can’t read main.js"))
    #expect(rig.app.notices.contains("No Code stopped: can’t read main.js"))
    #expect(await until { m.entry("syntax")?.status.isActive == false })
    guard case .failed(let s)? = m.entry("syntax")?.status else { throw TestFailure("syntax") }
    #expect(s.hasPrefix("main.js: SyntaxError"))
    #expect(m.entry("syntax")?.statusText?.hasPrefix("Stopped: main.js: SyntaxError") == true)
    #expect(!rig.app.commands.contains { $0.plugin == "fails" })
    #expect(await until { rig.app.commands.contains { $0.id == "spins.s" } })
    #expect(m.runPluginCommand("spins.s", source: .hotkey))
    #expect(await until { m.entry("spins")?.status == .failed("stopped: its code ran for more than 0.3 seconds") })
    #expect(rig.app.notices.contains("Spins stopped: stopped: its code ran for more than 0.3 seconds"))
    #expect(!rig.app.commands.contains { $0.plugin == "spins" })
    #expect(!m.runPluginCommand("spins.s", source: .hotkey))
    // Its log tells why.
    #expect(read(m.logURL(for: "spins"))?.contains("error stopped: its code ran for more than 0.3 seconds") == true)
    // Reload brings it back.
    m.reload("spins")
    #expect(await until { m.entry("spins")?.status == .running })
}

@MainActor @Test func reloadsWhenTheCodeChanges() async throws {
    let rig = Rig(autoReload: 0.05)
    rig.addPlugin("dev", code: plugin(#"onload() { this.app.ui.notice("v1"); } onunload() { this.app.ui.notice("unload v1"); }"#))
    try await rig.start("dev")
    #expect(await rig.notice { $0 == "v1" } != nil)
    write(plugin(#"onload() { this.app.ui.notice("v2"); }"#), to: rig.url(".konijn/plugins/dev/main.js"))
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: rig.url(".konijn/plugins/dev/main.js").path)
    #expect(await rig.notice { $0 == "v2" } != nil)
    #expect(rig.app.notices == ["v1", "unload v1", "v2"])
    // Reload by hand runs onunload, then onload.
    rig.manager.reload("dev")
    #expect(await until { rig.app.notices.count == 4 })
    #expect(rig.app.notices.last == "v2")
    // Off: not reloaded.
    rig.manager.setEnabled("dev", false)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(10)], ofItemAtPath: rig.url(".konijn/plugins/dev/main.js").path)
    await settle(0.3)
    #expect(rig.app.notices.count == 4)
}

@MainActor @Test func settingsFlowBothWays() async throws {
    let rig = Rig()
    rig.addPlugin("s", code: plugin("""
          options = this.settings({
            flag: { type: "switch", title: "Flag", default: false },
            n: { type: "number", title: "N", min: 0, max: 9, default: 3 },
            pick: { type: "choice", title: "Pick", options: [{ value: "a", title: "A" }], default: "a" },
            dir: { type: "folder", title: "Folder", default: "" },
          });
          async onload() {
            this.options.on("change", (key) => this.app.ui.notice("changed " + key + "=" + JSON.stringify(this.options[key])));
            await this.options.set("n", 7);
            try { await this.options.set("nope", 1); } catch (e) { this.app.ui.notice(e.message); }
            this.app.ui.notice("done");
          }
        """))
    write("x", to: rig.url("Zeta/a.md"))
    write("x", to: rig.url("alpha/b.md"))
    write("x", to: rig.url("Alpha2/c.md"))
    try await rig.start("s")
    #expect(try await rig.results() == ["changed n=7", "no setting nope"])
    let m = rig.manager
    #expect(m.settings(of: "s").map(\.key) == ["flag", "n", "pick", "dir"])
    #expect(m.settingValue("s", "n") == 7)
    #expect(m.settingValue("s", "flag") == false)
    #expect(m.settingValue("s", "missing") == .null)
    #expect(read(rig.url(".konijn/plugins/s/settings.json")) == "{\n  \"n\": 7\n}")
    m.setSetting("s", "flag", true)
    #expect(await rig.notice { $0 == "changed flag=true" } != nil)
    #expect(m.folderChoices().map(\.value) == ["", "alpha", "Alpha2", "Zeta"])
    #expect(m.folderChoices().first?.title == "Vault root")
}

@MainActor @Test func linksGoToTheirPlugin() async throws {
    let rig = Rig()
    rig.addPlugin("t", code: plugin(#"onload() { this.registerUriHandler("some path", (p) => this.app.ui.notice("link " + JSON.stringify(p))); }"#))
    try await rig.start("t")
    #expect(rig.manager.openURL("konijn://plugin/t/some%20path/?a=1&b=x+y&a=2&flag&e=%E2%9C%93&&"))
    #expect(await rig.notice() == #"link {"a":"2","b":"x y","e":"✓","flag":""}"#)
    #expect(rig.manager.openURL(URL(string: "konijn://plugin/t/some%20path")!))
    #expect(await until { rig.app.notices.count == 2 })
    #expect(rig.app.notices.last == "link {}")
    #expect(rig.manager.openURL("konijn://plugin/missing/x"))
    #expect(rig.manager.openURL("safire://plugin/t/some%20path"))
    #expect(await until { rig.app.notices.count == 3 })
    #expect(rig.manager.openURL("larch://plugin/t/some%20path"))
    #expect(await until { rig.app.notices.count == 4 })
    #expect(!rig.manager.openURL("safire://task/abc"))
    #expect(!rig.manager.openURL("larch://task/abc"))
    #expect(!rig.manager.openURL("konijn://task/abc"))
    #expect(!rig.manager.openURL("https://example.com"))
}

@MainActor @Test func eventsFollowWhatHappens() async throws {
    let rig = Rig()
    rig.addPlugin("ev", code: plugin(#"""
          onload() {
            const a = this.app, n = (s) => a.ui.notice(s);
            a.workspace.on("note-open", (note) => n("open " + (note && note.path)));
            a.workspace.on("mode-change", (m) => n("mode " + m));
            a.workspace.on("view-change", (v) => n("view " + v));
            a.workspace.on("window-focus", () => n("focus"));
            a.editor.on("change", (e) => n("change " + (e.version === a.editor.version)));
            a.editor.on("selection", (s) => n("sel " + JSON.stringify(s)));
            a.editor.on("save", (note) => n("save " + note.title));
            a.system.on("appearance-change", (dark) => n("dark " + dark + " " + a.system.dark));
            a.commands.on("run", (e) => n("run " + e.id + " " + e.source));
            a.keymap.on("change", () => n("keymap"));
            n("ready");
          }
        """#))
    try await rig.start("ev")
    let app = rig.app
    #expect(await rig.notice { $0 == "ready" } != nil)
    // Whatever comes from starting up (the keymap) is done.
    await settle()
    app.notices = []
    write("one\ntwo", to: rig.url("N.md"))
    app.openNote(rig.url("N.md"))
    #expect(await until { app.notices == ["open N.md"] })
    app.setText("one\ntwo!")
    #expect(await until { app.notices.count == 3 })
    #expect(app.notices[1...] == ["change true", #"sel {"anchor":{"line":1,"ch":4},"head":{"line":1,"ch":4}}"#])
    app.notices = []
    app.setReadingMode(true)
    app.setPlannerVisible(true)
    #expect(await until { app.notices.count == 2 })
    #expect(Set(app.notices) == ["mode reading", "view planner"])
    app.notices = []
    app.saveNote()
    #expect(await until { app.notices == ["save N"] })
    app.notices = []
    rig.manager.windowFocused()
    app.isDarkAppearance = true
    rig.manager.appearanceChanged()
    rig.manager.commandRan("go.back", source: .palette)
    rig.manager.keymapChanged()
    #expect(await until { app.notices.count == 4 })
    #expect(app.notices == ["focus", "dark true true", "run go.back palette", "keymap"])
}

@MainActor @Test func commandsRunWhereTheyMay() async throws {
    let rig = Rig()
    rig.addPlugin("c", code: plugin(#"""
          onload() {
            for (const when of ["always", "vault", "note", "editor", "planner"]) {
              this.addCommand({ id: when, name: when, when, run: (ctx) => this.app.ui.notice(when + " " + ctx.source + " " + JSON.stringify(ctx.args)) });
            }
            this.addCommand({ id: "menu", name: "M", menu: [{ menu: "Go", group: "g" }, {}], hidden: true, hotkeys: ["cmd-shift-9", "cmd-q"], run() {} });
          }
        """#))
    try await rig.start("c")
    let m = rig.manager, app = rig.app
    #expect(await until { app.commands.count == 6 })
    let menu = try #require(app.commands.first { $0.id == "c.menu" })
    #expect(menu.menus == [PluginMenuPlacement(menu: "Go", group: "g"), PluginMenuPlacement(menu: "Plugins", group: nil)])
    #expect(menu.hidden)
    #expect(menu.hotkeys == ["cmd-shift-9", "cmd-q"])
    #expect(m.pluginCommands.map(\.id) == ["c.always", "c.vault", "c.note", "c.editor", "c.planner", "c.menu"])
    #expect(m.whenHolds(.always) && m.whenHolds(.vault))
    #expect(!m.whenHolds(.note) && !m.whenHolds(.editor) && !m.whenHolds(.planner))
    #expect(m.runPluginCommand("c.always", source: .menu))
    #expect(m.runPluginCommand("c.vault", source: .hotkey, args: ["x": 1]))
    #expect(!m.runPluginCommand("c.note", source: .hotkey))
    #expect(!m.runPluginCommand("c.nope", source: .hotkey))
    #expect(await until { app.notices.count == 2 })
    #expect(app.notices == ["always menu null", #"vault hotkey {"x":1}"#])
    write("", to: rig.url("N.md"))
    app.openNote(rig.url("N.md"))
    #expect(m.runPluginCommand("c.editor", source: .palette))
    app.plannerVisible = true
    #expect(!m.runPluginCommand("c.editor", source: .palette))
    #expect(m.runPluginCommand("c.planner", source: .palette))
    #expect(m.runPluginCommand("c.note", source: .palette))
    #expect(await until { app.notices.count == 5 })
    // cmd-q is protected: plugins can't take it.
    #expect(await until { m.mirror.shortcuts.contains { $0.command == "c.menu" } })
    #expect(m.mirror.shortcuts.filter { $0.command == "c.menu" }.map(\.keys) == ["cmd-shift-9"])
}

@MainActor @Test func theCommandsAPI() async throws {
    let rig = Rig()
    rig.addPlugin("t", code: plugin(#"""
          async onload() {
            const a = this.app, n = (s) => a.ui.notice(String(s));
            const h = this.addCommand({ id: "x", name: "X", run: (ctx) => n("ran x " + ctx.source + " " + JSON.stringify(ctx.args)) });
            n(h.id);
            try { this.addCommand({ id: "Bad Id", name: "B", run() {} }); } catch (e) { n(e.message); }
            try { this.addCommand({ id: "norun", name: "B" }); } catch (e) { n(e.message); }
            await a.commands.run("t.x", { k: 1 });
            await a.commands.run("go.back");
            try { await a.commands.run("nope"); } catch (e) { n(e.message); }
            n(a.commands.list().map((c) => c.id + ":" + c.owner).join(","));
            n(a.commands.get("t.x").name + " " + a.commands.get("t.x").when + " " + (a.commands.get("zzz") === undefined));
            h.setName("Y"); h.setEnabled(false); h.setChecked(true);
            try { await a.commands.run("t.x"); } catch (e) { n(e.message); }
            h.setEnabled(true);
            h.dispose();
            try { await a.commands.run("t.x"); } catch (e) { n(e.message); }
            n("done");
          }
        """#))
    try await rig.start("t")
    #expect(try await rig.results() == [
        "t.x", "a command needs an id of a-z, 0-9 and -", "a command needs a run function",
        #"ran x api {"k":1}"#,
        "no command nope",
        "go.back:konijn,file.save:konijn,text.select-line-start:konijn,t.x:t",
        "X always true",
        "t.x can’t run now",
        "no command t.x",
    ])
    #expect(rig.app.ranBuiltins == ["go.back"])
    #expect(rig.app.commands.isEmpty)
}

@MainActor @Test func theCommandUpdatesReachTheApp() async throws {
    let rig = Rig()
    rig.addPlugin("t", code: plugin(#"""
          onload() {
            const h = this.addCommand({ id: "x", name: "X", run() {} });
            h.setName("Renamed"); h.setChecked(true); h.setEnabled(false);
          }
        """#))
    try await rig.start("t")
    #expect(await until { rig.app.commands.first?.name == "Renamed" })
    let c = try #require(rig.app.commands.first)
    #expect((c.checked, c.enabled) == (true, false))
    #expect(rig.manager.pluginCommands.first == c)
    #expect(!rig.manager.runPluginCommand("t.x", source: .menu))
    // Stopping removes them.
    rig.manager.setEnabled("t", false)
    #expect(await until { rig.app.commands.isEmpty })
    #expect(rig.manager.pluginCommands.isEmpty)
}

@MainActor @Test func theWorkspaceAPI() async throws {
    let rig = Rig()
    write("first\nsecond 🎉\nthird", to: rig.url("A.md"))
    write("b", to: rig.url("sub/B.md"))
    rig.addPlugin("w", code: plugin(#"""
          async onload() {
            const a = this.app, ws = a.workspace, ed = a.editor, n = (s) => a.ui.notice(String(s));
            try { await ws.open("missing.md"); } catch (e) { n(e.message); }
            try { await ws.open("../x.md"); } catch (e) { n(e.message); }
            await ws.open("/A.md", { line: 1 });
            n(ed.note.path + " " + ws.activeNote.title + " " + JSON.stringify(ed.selection.head));
            await ws.open("A.md", { select: { from: { line: 0, ch: 1 }, to: { line: 1, ch: 9 } }, mode: "reading", focusTitle: true });
            n(ws.mode + " " + JSON.stringify(ed.selection));
            await ws.setMode("editing");
            n(ws.mode);
            await ws.showPlanner();
            n(ws.view + " " + a.planner.visible);
            await ws.showPlanner(false);
            n(ws.view);
            await a.planner.show("2026-11-13");
            await ed.focus();
            n(ws.view);
            await ws.setSidebarVisible(false);
            n(ws.sidebarVisible);
            await ws.revealInSidebar("sub/B.md");
            n(ws.sidebarVisible);
            await ws.open("sub/B.md");
            await ws.back();
            n(ed.note.path + " " + JSON.stringify(ws.history));
            await ws.forward();
            n(ed.note.path);
            try { await ws.openVault("/nonexistent/folder"); } catch (e) { n(e.message); }
            await ws.openVault(ws.vault.path);
            n(ws.vault.name === "\#(rig.root.lastPathComponent)");
            n("done");
          }
        """#))
    try await rig.start("w")
    let results = try await rig.results()
    #expect(results == [
        "no note missing.md",
        #"not a path in the vault: "../x.md""#,
        #"A.md A {"line":1,"ch":0}"#,
        #"reading {"anchor":{"line":0,"ch":1},"head":{"line":1,"ch":9}}"#,
        "editing",
        "planner true",
        "editor",
        "editor",
        "false",
        "true",
        #"A.md {"notes":["A.md","A.md","sub/B.md"],"index":1}"#,
        "sub/B.md",
        "not a folder",
        "true",
    ])
    let app = rig.app
    #expect(app.revealedLines == [1])
    #expect(app.titleFocused == 1)
    #expect(app.editorFocused == 1)
    #expect(app.sidebarRevealed == [rig.url("sub/B.md")])
    #expect(app.openedVaults == [rig.root])
    #expect(app.rescans >= 3)
}

@MainActor @Test func openingCanCreateANote() async throws {
    let rig = Rig()
    write("open", to: rig.url("Open.md"))
    rig.addPlugin("np", code: plugin(#"""
          async onload() {
            const n = (s) => this.app.ui.notice(String(s));
            try { await this.app.workspace.open("new/Denied.md", { create: true }); } catch (e) { n(e.name + " " + e.permission); }
            n(this.app.vault.exists("new/Denied.md"));
            n("done");
          }
        """#, imports: "Plugin"))
    rig.addPlugin("yp", permissions: ["vault"], code: plugin(#"""
          async onload() {
            await this.app.workspace.open("new/Made.md", { create: true });
            this.app.ui.notice("opened " + this.app.editor.note.path + " " + JSON.stringify(this.app.editor.text));
          }
        """#))
    try await rig.start("np")
    #expect(try await rig.results().filter { !$0.hasPrefix("opened") } == ["PermissionError vault", "false"])
    #expect(await rig.notice { $0.hasPrefix("opened") } == #"opened new/Made.md """#)
    #expect(read(rig.url("new/Made.md")) == "")
}

@MainActor @Test func theEditorAPI() async throws {
    let rig = Rig()
    write("one\ntwo 🎉\nthree", to: rig.url("A.md"))
    rig.addPlugin("e", code: plugin(#"""
          async onload() {
            const a = this.app, ed = a.editor, n = (s) => a.ui.notice(String(s));
            n((await ed.edit([])) + " " + ed.note);
            await a.workspace.open("A.md");
            const v = ed.version;
            n(await ed.edit([{ range: { from: { line: 0, ch: 0 }, to: { line: 0, ch: 3 } }, text: "ONE" }],
                            { selection: { anchor: { line: 0, ch: 3 }, head: { line: 0, ch: 3 } }, reveal: true }));
            n(JSON.stringify(ed.text) + " " + JSON.stringify(ed.selection.head) + " " + (ed.version > v) + " " + ed.dirty);
            n(await ed.edit([{ range: { from: { line: 0, ch: 0 }, to: { line: 0, ch: 1 } }, text: "x" }], { baseVersion: v }));
            // Inside a surrogate pair (rounds up to the character's end, as
            // workspace.open's select does); overlapping edits.
            n(ed.offsetAt({ line: 1, ch: 5 }) + " " + ed.offsetAt({ line: 1, ch: 4 }) + " " + ed.get({ from: { line: 1, ch: 3 }, to: { line: 1, ch: 5 } }));
            n(await ed.edit([{ range: { from: { line: 0, ch: 0 }, to: { line: 0, ch: 2 } }, text: "a" },
                             { range: { from: { line: 0, ch: 1 }, to: { line: 0, ch: 3 } }, text: "b" }]));
            // Several edits at once, given out of order.
            n(await ed.edit([{ range: { from: { line: 2, ch: 0 }, to: { line: 2, ch: 5 } }, text: "3" },
                             { range: { from: { line: 0, ch: 0 }, to: { line: 0, ch: 3 } }, text: "1" }]));
            n(JSON.stringify(ed.text));
            let calls = 0;
            n(await ed.transform((text, sel) => { calls++; return [{ range: { from: { line: 1, ch: 0 }, to: { line: 1, ch: 3 } }, text: text.split("\n")[1].slice(0, 3).toUpperCase() }]; }));
            n(await ed.transform(() => null));
            n(calls + " " + ed.line(1));
            await ed.setSelection({ line: 1, ch: 4 });
            n(JSON.stringify(ed.selection));
            await ed.setSelection({ anchor: { line: 0, ch: 0 }, head: { line: 0, ch: 1 } }, { reveal: false });
            n(await ed.replaceSelection("[x]", { select: "inserted" }));
            n(JSON.stringify(ed.text) + " " + JSON.stringify(ed.selection));
            n(await ed.replaceSelection(""));
            n(JSON.stringify(ed.text) + " " + JSON.stringify(ed.selection));
            await ed.scrollTo({ line: 2, ch: 0 }, "nearest");
            await ed.scrollTo({ line: 1, ch: 0 });
            await ed.save();
            n(ed.dirty);
            n("done");
          }
        """#))
    try await rig.start("e")
    #expect(try await rig.results() == [
        "false null",
        "true",
        #""ONE\ntwo 🎉\nthree" {"line":0,"ch":3} true true"#,
        "false",
        "10 8  🎉",
        "false",
        "true",
        #""1\ntwo 🎉\n3""#,
        "true",
        "true",
        "1 TWO 🎉",
        #"{"anchor":{"line":1,"ch":4},"head":{"line":1,"ch":4}}"#,
        "true",
        #""[x]\nTWO 🎉\n3" {"anchor":{"line":0,"ch":0},"head":{"line":0,"ch":3}}"#,
        "true",
        #""\nTWO 🎉\n3" {"anchor":{"line":0,"ch":0},"head":{"line":0,"ch":0}}"#,
        "false",
    ])
    #expect(rig.app.scrolls == ["8 nearest", "1 center"])
    #expect(read(rig.url("A.md")) == "\nTWO 🎉\n3")
    // A read-only note takes no edits.
    rig.app.readOnly = true
    rig.app.notices = []
    rig.manager.setEnabled("e", false)
    rig.addPlugin("ro", code: plugin(#"async onload() { this.app.ui.notice(await this.app.editor.edit([{ range: { from: { line: 0, ch: 0 }, to: { line: 0, ch: 0 } }, text: "x" }])); }"#))
    rig.manager.rediscover()
    #expect(await rig.notice() == "false")
}

@MainActor @Test func theVaultAPI() async throws {
    let rig = Rig()
    write("---\ntitle: A\n---\nbody", to: rig.url("A.md"))
    write("plain", to: rig.url("Other.md"))
    try Data([0xEF, 0xBB, 0xBF] + Array("bom\r\nline\r\n".utf8)).write(to: rig.url("Win.md"))
    try Data([0x63, 0x61, 0x66, 0xE9]).write(to: rig.url("Latin1.md"))
    rig.addPlugin("v", permissions: ["vault"], code: plugin(#"""
          async onload() {
            const a = this.app, v = a.vault, md = a.metadata, ed = a.editor, n = (s) => a.ui.notice(String(s));
            await a.workspace.open("A.md");
            a.ui.notice("typing");
            n(JSON.stringify(await v.read("A.md")));
            n(await v.read("Other.md"));
            try { await v.read("Missing.md"); } catch (e) { n(e.message.startsWith("Missing.md: ")); }
            try { await v.read("../etc/passwd"); } catch (e) { n(e.message); }
            n(await v.create("folder/New.md", "hello"));
            try { await v.create("folder/New.md"); } catch (e) { n(e.message); }
            n(await v.create("/folder/New.md", "x", { ifExists: "unique" }));
            n(await v.write("folder/New.md", "changed", { expect: "nope" }));
            n(await v.write("folder/New.md", "changed", { expect: "hello" }));
            n(await v.read("folder/New.md"));
            n(await v.modify("folder/New.md", (t) => t + "!"));
            n(await v.modify("folder/New.md", (t) => t));
            n(await v.write("Win.md", "new\ntext\n"));
            try { await v.write("Latin1.md", "x"); } catch (e) { n(e.message); }
            try { await v.write("Nope.md", "x"); } catch (e) { n("write missing"); }
            await v.createFolder("x/y/z");
            n(v.exists("x/y/z") + " " + v.folders().includes("x/y/z"));
            await v.rename("folder/New 2.md", "moved/Renamed.md");
            n(v.exists("moved/Renamed.md") + " " + v.exists("folder/New 2.md"));
            try { await v.rename("nope.md", "x.md"); } catch (e) { n(e.message); }
            try { await v.rename("moved/Renamed.md", "Other.md"); } catch (e) { n(e.message); }
            await v.trash("moved/Renamed.md");
            n(v.exists("moved/Renamed.md"));
            try { await v.trash("nope.md"); } catch (e) { n(e.message); }
            // The open note changes in the editor.
            n(await v.write("A.md", "---\ntitle: A\n---\nreplaced", { expect: ed.text }));
            n(JSON.stringify(ed.text) + " " + ed.dirty);
            await md.setProperty("A.md", "tags", ["a", "b c"]);
            await md.setProperty("A.md", "n", 3);
            n(JSON.stringify(ed.text));
            await md.removeProperty("A.md", "tags");
            await md.removeProperty("A.md", "title");
            await md.removeProperty("A.md", "n");
            n(JSON.stringify(ed.text));
            await md.setProperty("folder/New.md", "status", "done: yes");
            n(JSON.stringify(await v.read("folder/New.md")));
            n(JSON.stringify(md.properties("folder/New.md")));
            n("done");
          }
        """#))
    try await rig.start("v")
    let results = try await rig.results()
    #expect(results == [
        "typing",
        #""---\ntitle: A\n---\nbody""#,
        "plain",
        "true",
        #"not a path in the vault: "../etc/passwd""#,
        "folder/New.md",
        "folder/New.md already exists",
        "folder/New 2.md",
        "false",
        "true",
        "changed",
        "true",
        "false",
        "true",
        "Latin1.md is not UTF-8 text",
        "write missing",
        "true true",
        "true false",
        "no such file",
        "a file with that name already exists",
        "false",
        "no such file",
        "true",
        #""---\ntitle: A\n---\nreplaced" true"#,
        #""---\ntitle: A\ntags: [a, b c]\nn: 3\n---\nreplaced""#,
        #""replaced""#,
        #""---\nstatus: \"done: yes\"\n---\nchanged!""#,
        #"{"status":"done: yes"}"#,
    ])
    #expect(read(rig.url("folder/New.md")) == "---\nstatus: \"done: yes\"\n---\nchanged!")
    #expect(try Data(contentsOf: rig.url("Win.md")) == Data([0xEF, 0xBB, 0xBF] + Array("new\r\ntext\r\n".utf8)))
    #expect(try Data(contentsOf: rig.url("Latin1.md")) == Data([0x63, 0x61, 0x66, 0xE9]))
    #expect(Set(rig.app.changedFiles.map(\.lastPathComponent)).isSuperset(of: ["New.md", "New 2.md", "z", "Renamed.md", "Win.md", "A.md"]))
}

@MainActor @Test func vaultPermissionsOnTheAsyncSide() async throws {
    let rig = Rig()
    write("open", to: rig.url("Open.md"))
    write("other", to: rig.url("Other.md"))
    rig.app.openNote(rig.url("Open.md"))
    rig.addPlugin("p", code: plugin(#"""
          async onload() {
            const a = this.app, v = a.vault, n = (s) => a.ui.notice(String(s));
            n(await v.read("Open.md"));
            n(await v.write("Open.md", "mine"));
            await a.metadata.setProperty("Open.md", "k", true);
            n(JSON.stringify(a.editor.text));
            const attempts = [() => v.read("Other.md"), () => v.write("Other.md", "x"), () => v.create("New.md"), () => v.createFolder("f"),
                              () => v.rename("Open.md", "O.md"), () => v.trash("Open.md"), () => a.metadata.setProperty("Other.md", "k", 1),
                              () => a.metadata.removeProperty("Other.md", "k"), () => a.system.readClipboard(), () => a.system.writeClipboard("x")];
            const out = [];
            for (const f of attempts) {
              try { await f(); out.push("allowed"); } catch (e) { out.push((e instanceof PermissionError) + " " + e.permission); }
            }
            n(out.join(", "));
            n("done");
          }
        """#, imports: "Plugin, PermissionError"))
    try await rig.start("p")
    #expect(try await rig.results() == [
        "open",
        "true",
        #""---\nk: true\n---\nmine""#,
        "true vault, true vault, true vault, true vault, true vault, true vault, true vault, true vault, true clipboard, true clipboard",
    ])
    #expect(read(rig.url("Other.md")) == "other")
}

@MainActor @Test func theInterfaceAndSystemAPI() async throws {
    let rig = Rig()
    write("x", to: rig.url("A.md"))
    rig.app.pickAnswer = { _ in 1 }
    rig.app.promptAnswer = "typed"
    rig.app.confirmAnswer = false
    rig.app.clipboard = "from clipboard"
    rig.addPlugin("ui", name: "UI Plugin", permissions: ["clipboard"], code: plugin(#"""
          async onload() {
            const a = this.app, ui = a.ui, n = (s) => ui.notice(String(s));
            n(JSON.stringify(await ui.pick([{ title: "One", value: 1 }, { title: "Two", detail: "d", value: { x: 2 } }], { placeholder: "P", selected: 1 })));
            n(JSON.stringify(await ui.pick(() => [{ title: 3, value: "a" }, { title: "b", value: "b" }])));
            n(await ui.prompt({ title: "T", placeholder: "p", value: "v" }));
            n(await ui.confirm({ title: "Sure?", message: "Really", confirm: "Delete", destructive: true }));
            ui.notice("long", { timeout: 100000 });
            ui.notice("short", { timeout: 10 });
            ui.notice("ms", { timeout: 1500 });
            n(await a.system.readClipboard());
            await a.system.writeClipboard(42);
            await a.system.openUrl("https://example.com/?q=1");
            await a.system.revealInFinder("A.md");
            try { await a.system.revealInFinder("../A.md"); } catch (e) { n(e.message); }
            await a.workspace.open("A.md");
            await a.editor.save();
            n("done");
            setTimeout(() => { throw new Error("late"); }, 0);
          }
        """#))
    try await rig.start("ui")
    let app = rig.app
    let results = try await rig.results()
    #expect(results == [#"{"x":2}"#, #""b""#, "typed", "false", "long", "short", "ms", "from clipboard", #"not a path in the vault: "../A.md""#])
    let pick = try #require(app.lastPick)
    #expect(pick.items == [PluginPickItem(title: "3", detail: ""), PluginPickItem(title: "b", detail: "")])
    #expect(pick.placeholder == "Choose…")
    #expect(pick.selected == 0)
    #expect(app.lastPrompt?.title == "T")
    #expect(app.lastPrompt?.placeholder == "p")
    #expect(app.lastPrompt?.value == "v")
    #expect(app.lastConfirm == PluginConfirmation(title: "Sure?", message: "Really", confirm: "Delete", cancel: "Cancel", destructive: true))
    let i = try #require(app.notices.firstIndex(of: "long"))
    #expect(Array(app.timeouts[i...(i + 2)]) == [60, 0.5, 1.5])
    #expect(app.timeouts[0] == 4)
    #expect(app.clipboard == "42")
    #expect(app.externalURLs == ["https://example.com/?q=1"])
    #expect(app.finderReveals == [rig.url("A.md")])
    #expect(app.saves == 1)
    // Errors from plugin code show as a notice with the plugin's name.
    #expect(await rig.notice { $0 == "UI Plugin: late" } != nil)
}

@MainActor @Test func repliesSeeTheStateTheyCaused() async throws {
    let rig = Rig()
    write("a", to: rig.url("A.md"))
    write("b", to: rig.url("B.md"))
    rig.addPlugin("r", code: plugin(#"""
          async onload() {
            const out = [];
            for (const p of ["A.md", "B.md", "A.md"]) {
              await this.app.workspace.open(p);
              out.push(this.app.editor.note.path + "=" + this.app.editor.text);
            }
            await this.app.editor.replaceSelection("!");
            out.push(this.app.editor.text);
            this.app.ui.notice(out.join(" "));
            this.app.ui.notice("done");
          }
        """#))
    try await rig.start("r")
    #expect(try await rig.results() == ["A.md=a B.md=b A.md=a !a"])
}

@MainActor @Test func unknownRequestsAndStoppedPlugins() async throws {
    let rig = Rig()
    rig.addPlugin("u", code: plugin("onload() {}"))
    try await rig.start("u")
    let gen = try #require(rig.manager.generations["u"])
    guard case .failure(let e)? = rig.manager.request("u", gen, 1, "foo.bar", .null) else { throw TestFailure("expected a failure") }
    #expect(e == .failed("foo.bar is not available in this version of Konijn"))
    guard case .failure(let bad)? = rig.manager.request("u", gen, 0, "commands.register", ["id": "other.x"]) else { throw TestFailure("bad id") }
    #expect(bad == .failed("bad command id"))
    // Requests from a plugin that isn't running are dropped (once it has
    // finished unloading), and from an earlier load of a running one.
    rig.manager.setEnabled("u", false)
    #expect(await until { rig.manager.unloading.isEmpty })
    rig.manager.handle(.request(plugin: "u", generation: gen, call: 0, method: "ui.notice", args: ["message": "ghost"]))
    rig.manager.handle(.request(plugin: "nobody", generation: gen, call: 0, method: "ui.notice", args: ["message": "ghost"]))
    rig.manager.setEnabled("u", true)
    #expect(await until { rig.manager.entry("u")?.status == .running })
    rig.manager.handle(.request(plugin: "u", generation: gen, call: 0, method: "ui.notice", args: ["message": "old load"]))
    #expect(rig.app.notices.isEmpty)
}

@MainActor @Test func onunloadRequestsAreCarriedOutInTheirVault() async throws {
    let rig = Rig()
    rig.addPlugin("bye", permissions: ["vault"],
                  code: plugin(#"onunload() { this.app.ui.notice("bye"); this.app.vault.write("Bye.md", "written on unload"); }"#))
    write("", to: rig.url("Bye.md"))
    try await rig.start("bye")
    rig.manager.setEnabled("bye", false)
    #expect(await until { rig.app.notices == ["bye"] })
    #expect(await until { read(rig.url("Bye.md")) == "written on unload" })
    // Turned on again, then the vault closes: what onunload asks is
    // dropped, as the vault it ran in has gone.
    rig.manager.setEnabled("bye", true)
    #expect(await until { rig.manager.entry("bye")?.status == .running })
    rig.app.notices = []
    write("", to: rig.url("Bye.md"))
    rig.manager.setVault(nil)
    #expect(await until { rig.manager.unloading.isEmpty })
    #expect(rig.app.notices.isEmpty)
    #expect(read(rig.url("Bye.md")) == "")
}

@MainActor @Test func shutdownRunsOnunload() async throws {
    let rig = Rig()
    rig.addPlugin("bye", code: plugin(#"onunload() { this.app.ui.notice("bye"); }"#))
    try await rig.start("bye")
    rig.manager.shutdown(timeout: 2)
    #expect(await rig.notice { $0 == "bye" } != nil)
}

@MainActor @Test func syncsAreCoalescedAndSkippedWhenNothingChanged() async throws {
    let rig = Rig()
    rig.addPlugin("s", code: plugin(#"onload() { this.app.editor.on("change", (e) => this.app.ui.notice("v" + e.version)); }"#))
    write("x", to: rig.url("A.md"))
    try await rig.start("s")
    rig.app.openNote(rig.url("A.md"))
    await settle()
    for i in 0..<5 { rig.app.setText("text \(i)") }
    #expect(await until { !rig.app.notices.isEmpty })
    await settle()
    #expect(rig.app.notices == ["v\(rig.app.version)"])
    rig.manager.scheduleSync()
    await settle()
    #expect(rig.app.notices.count == 1)
}

@MainActor @Test func vaultOpenPlannerTrashAndRunEvents() async throws {
    let rig = Rig()
    write("x", to: rig.url("Locked.md"))
    write("x", to: rig.url("Gone.md"))
    rig.addPlugin("w", permissions: ["vault"], code: plugin(#"""
          onload() {
            const a = this.app, n = (s) => a.ui.notice(String(s));
            a.workspace.on("vault-open", (v) => n("vault " + (v.path === a.workspace.vault.path)));
            a.commands.on("run", (e) => n("run " + e.id + " " + e.source));
            this.addCommand({ id: "x", name: "X", run: () => n("ran x") });
            this.registerUriHandler("hi", (p) => n("link " + p.who));
            this.addCommand({ id: "go", name: "Go", run: async () => {
              await a.planner.show("2026-12-24");
              try { await a.planner.show("someday"); } catch (e) { n(e.message); }
              try { await a.vault.trash("Locked.md"); } catch (e) { n(e.message); }
              await a.vault.trash("Gone.md");
              await a.commands.run("w.x");
              await a.commands.run("go.back");
              n("done");
            } });
          }
        """#))
    // A link that arrives while the plugin starts waits for it.
    rig.manager.setVault(rig.root)
    #expect(rig.manager.entry("w")?.status == .starting)
    #expect(rig.manager.openURL("konijn://plugin/w/hi?who=me"))
    #expect(await until { rig.manager.entry("w")?.status == .running })
    #expect(await until { rig.app.notices.count == 2 })
    #expect(rig.app.notices == ["vault true", "link me"])
    rig.app.notices = []
    #expect(rig.manager.runPluginCommand("w.go", source: .menu))
    #expect(try await rig.results() == [
        "run w.go menu",
        "not a day: someday",
        "Locked.md is locked",
        "run w.x api", "ran x",
        "run go.back api",
    ])
    #expect(rig.app.plannerDays == ["2026-12-24"])
    #expect(rig.app.plannerVisible)
    #expect(read(rig.url("Gone.md")) == nil)
}
