#if os(macOS)
// `--script "cmd;cmd;…"` or `--script @FILE`: drive the app for tests and
// screenshots. Scripted runs start the core with an ephemeral support
// folder: they never save settings, state or shortcuts.
//
// Commands: wait:MS · run:COMMAND-ID · open:PATH · opentab:PATH · caret:N ·
// select:A-B · type:TEXT · key:SELECTOR · keys:KEY KEY… (real key events) ·
// undo · redo · property:KEY=VALUE · state · png:PATH · echo:TEXT · menus ·
// quit · shot:NAME[|panel|settings] (prints `SHOT NAME WINDOW-NUMBER` and
// waits, for a capture by window id) · disk…:PATH|… (files in the vault,
// behind the app's back) · winaction:SELECTOR (an AppKit window action) ·
// settings:PAGE, settings…, clipboardexpect, agentcommandexpect (the
// Settings window: see `settingsCommand`) · pane…
// (the inspector's panes: see `paneCommand`) · agent:PROMPT, approval…,
// notify…, opened…, background:yes/no (agents and the bridge: see
// `bridgeCommand`) ·
// intent…, windowsvisible, headlessexpect, reopen, diskexists,
// diskcontains, stagedexpect (Shortcuts actions, performed in-process: see
// `intentCommand`) · skipunless:speech|nospeech (the rest of the scenario
// only where Konijn may (not) transcribe). `{today}` in a command is
// today's date (YYYY-MM-DD), `{yesterday}` the day before.
//
// Scenarios (one command per line, `#` comments): `name:NAME` ·
// `text:TEXT` (sets the note; `\n` newlines, `|` caret, `«…»` selection) ·
// `expect:TEXT` (PASS/FAIL against the note) and the other checks below.
// Checks of what the core decides (the note, the sidebar, the windows)
// wait up to two seconds for it to agree.

import AppKit
import KonijnRust
import KonijnEditor
import KonijnCore
import KonijnMarkdown
import KonijnIntents

@MainActor
enum ScriptRunner {
    static func run(_ script: String, store: AppStore) {
        var commands = script.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespaces) }
        if script.hasPrefix("@"), let file = try? String(contentsOfFile: String(script.dropFirst()), encoding: .utf8) {
            commands = file.split(separator: "\n").map { String($0) }.filter { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        // Line by line, so a log is complete however the run ends.
        setvbuf(stdout, nil, _IOLBF, 0)
        var scenario = ""
        var passed = 0, failed = 0
        func pass(_ what: String = "") {
            passed += 1
            print("PASS \(scenario)\(what.isEmpty ? "" : " (\(what))")")
        }
        func fail(_ details: String) {
            failed += 1
            print("FAIL \(scenario)\n  \(details)")
        }
        Task { @MainActor in
            if store.headless {
                // A background launch (`--background-launch`): nothing is
                // shown or brought forward; the vault is enough.
                _ = await poll(15) { store.snapshot.ready && (store.snapshot.vault != nil || store.launch.vault == nil) }
            } else {
                // The vault and its note come from the core first.
                _ = await poll(15) { store.activeWindow?.content.hasNote == true || (store.snapshot.ready && store.snapshot.vault == nil && store.activeWindow != nil) }
                // Launched from a shell, the app isn't active, so menu actions
                // find no key window; scripted runs take focus.
                NSApp.activate(ignoringOtherApps: true)
                store.activeWindow?.window?.makeKeyAndOrderFront(nil)
            }
            try? await Task.sleep(for: .milliseconds(700))
            let days = scriptDays()
            var skipping = false
            for raw in commands {
                let c = raw.replacingOccurrences(of: "{today}", with: days.today).replacingOccurrences(of: "{yesterday}", with: days.yesterday)
                let (name, arg) = c.split(separator: ":", maxSplits: 1).map(String.init).splitPair()
                // `skipunless`: the rest of the scenario is left out.
                if name == "name" { skipping = false }
                if skipping, name != "summary", name != "quit" { continue }
                if name == "skipunless" {
                    if let why = await skipReason(arg) {
                        skipping = true
                        print("SKIP \(scenario): \(why)")
                    }
                    continue
                }
                // Shortcuts actions need no window (a background launch shows none).
                if ["intent", "intentexpect", "windowsvisible", "headlessexpect", "diskexists", "diskcontains", "stagedexpect", "reopen"].contains(name) {
                    await intentCommand(name, arg, store: store, pass: pass, fail: fail)
                    try? await Task.sleep(for: .milliseconds(30))
                    continue
                }
                // Nor do these (a run without a vault may have no window).
                switch name {
                case "name": scenario = arg
                case "summary": print("SUMMARY \(passed) passed, \(failed) failed")
                case "quit": AppDelegate.terminateSoon()
                case "echo": print(arg)  // a marker in the log (screenshot sweeps wait for it)
                case "wait": try? await Task.sleep(for: .milliseconds(Int(arg) ?? 100))
                default: break
                }
                if ["name", "summary", "quit", "echo", "wait"].contains(name) {
                    try? await Task.sleep(for: .milliseconds(30))
                    continue
                }
                guard let main = store.activeWindow ?? store.orderedWindows.first else {
                    print("konijn script: no window for \(c)")
                    continue
                }
                let editor = main.content.editor
                let tv = editor.textView!
                if ProcessInfo.processInfo.environment["KONIJN_SCRIPT_TRACE"] != nil { FileHandle.standardError.write(Data("> \(c)\n".utf8)) }
                switch name {
                case "run":
                    if !store.run(arg) {
                        print("konijn script: can't run \(arg)")
                    }
                    await settle(store)
                case "open", "opentab":
                    store.flushEditors()
                    store.send(.window(window: main.id, input: .open(path: arg, newWindow: name == "opentab")))
                    if !(await poll(3) { isShowing(store, arg) }) { print("konijn script: \(arg) didn't open") }
                    await settle(store)
                case "defaults":
                    // A scripted run starts from the default settings already.
                    break
                case "setting":
                    // One setting for this run (nothing is saved): `setting:serif_headings=false`.
                    let kv = arg.split(separator: "=", maxSplits: 1).map(String.init)
                    if kv.count == 2, let edit = settingsEdit(kv[0], kv[1]) {
                        store.edit(edit)
                        await settle(store)
                    } else {
                        print("konijn script: unknown setting \(arg)")
                    }
                case "property":
                    // `property:KEY=VALUE` (no value: removed): the note's
                    // frontmatter changed from outside the text, as a pane
                    // or the core changes it, in Reading view too.
                    let kv = arg.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                    editor.setPropertyAnywhere(kv[0], kv.count > 1 ? kv[1] : "")
                case "frontmatter":
                    // `frontmatter:shown|hidden`: Show Front Matter in Note.
                    editor.showsFrontmatter = arg == "shown"
                case "caret": tv.setSelectedRange(NSRange(location: Int(arg) ?? 0, length: 0))
                case "tablescroll":
                    // `tablescroll:DX`: scroll the wide table at the caret sideways.
                    let offset = tv.scrollTable(at: tv.selectedRange().location, by: CGFloat(Double(arg) ?? 0))
                    print("TABLE offset \(offset.map { "\(Int($0))" } ?? "none")")
                case "tableoffset":
                    print("TABLE offset \(tv.scrollTable(at: tv.selectedRange().location, by: 0).map { "\(Int($0))" } ?? "none")")
                case "swipe":
                    // `swipe:DX`: a sideways trackpad scroll of DX points over the
                    // middle of the caret's line, through the text view's scrollWheel.
                    let top = NSScreen.screens.first?.frame.maxY ?? 0
                    if let window = tv.window, let lm = tv.layoutManager,
                       let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: Int32(Double(arg) ?? 0), wheel3: 0) {
                        let line = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: tv.selectedRange().location), effectiveRange: nil)
                        let inView = NSPoint(x: tv.visibleRect.midX, y: line.midY + tv.textContainerOrigin.y)
                        let onScreen = window.convertPoint(toScreen: tv.convert(inView, to: nil))
                        cg.location = CGPoint(x: onScreen.x, y: top - onScreen.y)
                        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                        for field in [91, 92] { if let f = CGEventField(rawValue: UInt32(field)) { cg.setIntegerValueField(f, value: Int64(window.windowNumber)) } }
                        if let e = NSEvent(cgEvent: cg) { tv.scrollWheel(with: e) }
                    }
                case "tableexpect":
                    let got = tv.scrollTable(at: tv.selectedRange().location, by: 0)
                    let ok: Bool = switch arg {
                    case "none": got == nil
                    case ">0": (got ?? 0) > 0
                    default: got.map { abs($0 - CGFloat(Double(arg) ?? -1)) < 1 } ?? false
                    }
                    if ok { pass("table \(arg)") } else { fail("want table offset \(arg)\n  got  \(got.map { "\(Int($0))" } ?? "none")") }
                case "select":
                    let p = arg.split(separator: "-").compactMap { Int($0) }
                    if p.count == 2 { tv.setSelectedRange(NSRange(location: min(p[0], p[1]), length: abs(p[1] - p[0]))) }
                case "type": tv.insertText(arg, replacementRange: NSRange(location: NSNotFound, length: 0))
                case "key": tv.doCommand(by: NSSelectorFromString(arg))
                case "keys":
                    // Real key events through the event queue, one run loop
                    // turn each (undo groups by event, as with a keyboard).
                    for k in arg.split(separator: " ", omittingEmptySubsequences: true) {
                        KeyPoster.post(String(k), window: main.window)
                        try? await Task.sleep(for: .milliseconds(40))
                    }
                case "keysnow":
                    // All at once: for UI with its own event loop (the
                    // completion list), which the script can't wait inside.
                    for k in arg.split(separator: " ", omittingEmptySubsequences: true) {
                        KeyPoster.post(String(k), window: main.window)
                    }
                    try? await Task.sleep(for: .milliseconds(Int(ProcessInfo.processInfo.environment["KONIJN_KEYSNOW_WAIT"] ?? "600") ?? 600))
                case "blocks":
                    // Block mode's selected blocks: their first lines, `A` or
                    // `A-B` (0-based); `-`: not in block mode.
                    let got = editor.blockSelectionLines ?? "-"
                    if got == arg { pass("blocks \(arg)") } else { fail("want blocks \(arg)\n  got  \(got)") }
                case "focusbar":
                    // The focused block's path as the bar shows it (`›`
                    // between items; empty: no bar).
                    let bar = main.content.focusBar
                    let got = bar.isHidden ? "" : bar.titles.joined(separator: " › ")
                    if got == arg { pass("focus bar") } else { fail("want focus bar \(arg.debugDescription)\n  got \(got.debugDescription)") }
                case "state":
                    print("STATE note=\(editor.url?.lastPathComponent ?? "-") dirty=\(editor.isDirty) sel=\(tv.selectedRange())")
                    print("TEXT \(editor.noteText.debugDescription)")
                case "png", "panelpng":
                    // The window's content (panelpng: the switcher panel's) drawn by the app itself.
                    let w = name == "panelpng" ? store.switcher : main.window
                    if let view = w?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: arg))
                    }
                case "mark":
                    // IME composition: marked text, then what it looks like.
                    tv.setMarkedText(arg, selectedRange: NSRange(location: (arg as NSString).length, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                    let m = tv.markedRange()
                    let temp = m.length > 0 ? tv.layoutManager!.temporaryAttributes(atCharacterIndex: m.location, effectiveRange: nil) : [:]
                    print("MARKED range=\(m) underlined=\(temp[.underlineStyle] != nil)")
                case "unmark":
                    tv.insertText(tv.textStorage!.attributedSubstring(from: tv.markedRange()).string, replacementRange: tv.markedRange())
                case "undo": tv.undoManager?.undo()
                case "redo": tv.undoManager?.redo()
                case "menu":
                    let item = NSApp.mainMenu?.item(withTitle: "Edit")?.submenu?.item(withTitle: arg)
                    print("MENU \(arg) key=\(item?.keyEquivalent.debugDescription ?? "nil") mods=\(item?.keyEquivalentModifierMask.rawValue ?? 0) action=\(item?.action.map(NSStringFromSelector) ?? "nil")")
                    print("APP active=\(NSApp.isActive) key=\(NSApp.keyWindow?.title ?? "nil") fr=\(String(describing: main.window?.firstResponder))")
                case "sbclick", "sbdouble":
                    // A real click (or double click) on the sidebar row named ARG.
                    let ov = main.sidebar.outline
                    if let row = sidebarRow(ov, arg), let w = ov.window {
                        let r = ov.rect(ofRow: row)
                        let p = ov.convert(NSPoint(x: r.minX + 60, y: r.midY), to: nil)
                        MousePoster.post(at: p, window: w, count: 1)
                        if name == "sbdouble" { MousePoster.post(at: p, window: w, count: 2) }
                        try? await Task.sleep(for: .milliseconds(250))
                        await settle(store)
                    } else {
                        print("NO ROW \(arg)")
                    }
                case "clicktitle":
                    // The note's name: File ▸ Rename… (the native title can't be clicked into).
                    store.run("file.rename")
                    if !(await poll(2) { store.activeWindow?.rename?.isEditing == true }) { print("NO TITLE") }
                case "tab", "clicktab":
                    // Tab N (from 1) of the window's tab group, chosen as a
                    // click on the tab bar chooses it.
                    let windows = store.orderedWindows
                    let i = (Int(arg) ?? 1) - 1
                    guard windows.indices.contains(i), let w = windows[i].window else {
                        print("NO TAB \(arg)")
                        break
                    }
                    let start = Date()
                    w.makeKeyAndOrderFront(nil)
                    _ = await poll(2) { store.snapshot.activeWindow == windows[i].id }
                    if name == "tab" { print("TAB \(arg) \(String(format: "%.1f", Date().timeIntervalSince(start) * 1000)) ms") }
                    await settle(store)
                case "closetab":
                    // The tab's close button (Close Tab when no number).
                    let windows = store.orderedWindows
                    let target = arg.isEmpty ? main : windows.indices.contains((Int(arg) ?? 1) - 1) ? windows[(Int(arg) ?? 1) - 1] : nil
                    if let target {
                        let id = target.id
                        target.window?.performClose(nil)
                        _ = await poll(2) { store.windows[id] == nil }
                        await settle(store)
                    } else {
                        print("NO TAB \(arg)")
                    }
                case "barexpect":
                    // MODE(empty/title/tabs)|NAMES(a,b)|CHOSEN(from 1; none: -), from
                    // the native windows: one is a title, more are tabs.
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    var got: [String] = []
                    let ok = await poll(2) {
                        got = barState(store)
                        return matches(parts, got)
                    }
                    if ok { pass("bar \(arg)") } else { fail("want bar \(arg)\n  got  \(got.joined(separator: "|"))") }
                case "scrolly":
                    let sv = editor.scrollView!
                    print("SCROLLY \(arg) \(Int((sv.contentView.bounds.origin.y + sv.contentInsets.top).rounded()))")
                case "titleexpect":
                    // TEXT|EDITING(yes/no): the note's name, as the window's title
                    // or in the rename field while it is edited.
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    var got: [String] = []
                    let ok = await poll(2) {
                        let w = store.activeWindow
                        if let r = w?.rename, r.isEditing {
                            got = [r.field.currentEditor()?.string ?? r.field.stringValue, "yes"]
                        } else {
                            got = [w?.window?.title ?? "-", "no"]
                        }
                        return matches(parts, got)
                    }
                    if ok { pass("title \(arg)") } else { fail("want title \(arg)\n  got  \(got.joined(separator: "|"))") }
                case "sbfocus":
                    main.window?.makeFirstResponder(main.sidebar.outline)
                    store.updateFocus()
                case "sbscroll":
                    if let sv = main.sidebar.outline.enclosingScrollView {
                        let y = (Double(arg) ?? 0) - sv.contentInsets.top
                        sv.contentView.scroll(to: NSPoint(x: 0, y: y))
                        sv.reflectScrolledClipView(sv.contentView)
                    }
                case "sbresize":
                    // Drag the sidebar's edge (the split view's divider) by DX points.
                    let splitView = main.split.splitView
                    if let first = splitView.arrangedSubviews.first, let w = main.window, let dx = Double(arg) {
                        let x = first.isHidden ? 0 : first.frame.maxX + splitView.dividerThickness / 2
                        let start = splitView.convert(NSPoint(x: x, y: first.frame.midY), to: nil)
                        @MainActor func post(_ type: NSEvent.EventType, _ d: Double) {
                            if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x + d, y: start.y), modifierFlags: [],
                                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                          context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                                NSApp.postEvent(e, atStart: false)
                            }
                        }
                        post(.leftMouseDown, 0)
                        for i in 1...8 { post(.leftMouseDragged, dx * Double(i) / 8) }
                        post(.leftMouseUp, dx)
                        try? await Task.sleep(for: .milliseconds(300))
                        await settle(store)
                    }
                case "sbwidth":
                    // The sidebar's width, ±1 pt (0 when it is collapsed).
                    let want = Double(arg) ?? -1
                    var got = -1.0
                    let ok = await poll(1.5) {
                        let item = main.split.splitViewItems.first
                        got = item?.isCollapsed == true ? 0 : Double(main.split.splitView.arrangedSubviews.first?.frame.width ?? -1)
                        return abs(got - want) <= 1
                    }
                    if ok { pass("sidebar width \(arg)") } else { fail("sidebar width \(got), expected \(arg)") }
                case "sbexpect":
                    // SELECTED|OPEN|EXPANDED,FOLDERS|SCROLL — "-" for none; parts may be left out.
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    var got: [String] = []
                    let ok = await poll(2) {
                        got = sidebarState(store)
                        return matches(parts, got)
                    }
                    if ok { pass("sidebar \(arg)") } else { fail("want sidebar \(arg)\n  got  \(got.joined(separator: "|"))") }
                case "notice":
                    main.showNotice(NoticeItem(id: 0, text: arg, symbol: nil))
                case "noticeexpect":
                    // The notice in the key window's subtitle ("-": none).
                    var got = "-"
                    let ok = await poll(5) {
                        got = store.activeWindow?.shownNotice.map(NoteWindowController.subtitle) ?? "-"
                        return got == arg && (arg == "-" || store.activeWindow?.window?.subtitle == got)
                    }
                    if ok { pass("notice \(arg)") } else { fail("want notice \(arg)\n  got  \(got)") }
                case "switcherexpect":
                    // KIND|QUERY|SELECTED(from 0, - for none)|FIRST ROWS(titles, comma)|SHOWN(yes/no):
                    // the panel as drawn.
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    var got: [String] = []
                    let ok = await poll(2) {
                        got = switcherState(store, rows: parts.count > 3 ? parts[3].split(separator: ",").count : 0)
                        return matches(parts, got)
                    }
                    if ok { pass("switcher \(arg)") } else { fail("want switcher \(arg)\n  got  \(got.joined(separator: "|"))") }
                case "searchexpect":
                    // MODE(titles/full)|PLACE(all, the folder's name, - when there is none)|ROW 0's LINE:
                    // Search Notes' row under the field, and the first row's line (full text).
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    var got: [String] = []
                    let ok = await poll(2) {
                        got = searchState(store)
                        return matches(parts, got)
                    }
                    if ok { pass("search \(arg)") } else { fail("want search \(arg)\n  got  \(got.joined(separator: "|"))") }
                case "switcherclick":
                    // A click on row N (from 0) of the panel.
                    if let panel = store.switcher, let row = Int(arg), row < panel.table.numberOfRows {
                        let r = panel.table.rect(ofRow: row)
                        MousePoster.post(at: panel.table.convert(NSPoint(x: r.midX, y: r.midY), to: nil), window: panel)
                        try? await Task.sleep(for: .milliseconds(150))
                        await settle(store)
                    } else {
                        print("NO SWITCHER ROW \(arg)")
                    }
                case "bannerexpect":
                    // SYMBOL(warning/trash/lock)|MESSAGE (its start)|BUTTONS(comma) — "-" for no banner.
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    var got: [String] = []
                    let ok = await poll(4) {
                        got = bannerState(store)
                        if parts == ["-"] { return got == ["-"] }
                        guard got.count == 3, parts.count >= 2 else { return false }
                        return (parts[0].isEmpty || parts[0] == got[0]) && got[1].hasPrefix(parts[1])
                            && (parts.count < 3 || parts[2] == got[2])
                    }
                    if ok { pass("banner \(arg)") } else { fail("want banner \(arg)\n  got  \(got.joined(separator: "|"))") }
                case "bannerclick":
                    // The banner's button titled ARG, clicked.
                    if let b = store.activeWindow?.content.banner, !b.isHidden, let button = b.button(arg) {
                        button.performClick(nil)
                        await settle(store)
                    } else {
                        print("NO BANNER BUTTON \(arg)")
                    }
                case "diskwrite", "disklatin1":
                    // PATH|TEXT (`\n` newlines), written behind the app's back
                    // (disklatin1: as ISO Latin 1, which isn't UTF-8).
                    let (path, text) = arg.split(separator: "|", maxSplits: 1).map(String.init).splitPair()
                    if let url = vaultURL(store, path) {
                        let t = text.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
                        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
                        let data = name == "disklatin1" ? t.data(using: .isoLatin1) : Data(t.utf8)
                        do { try data?.write(to: url) } catch { print("konijn script: can't write \(path): \(error)") }
                    }
                case "diskdelete":
                    if let url = vaultURL(store, arg) {
                        do { try FileManager.default.removeItem(at: url) } catch { print("konijn script: can't delete \(arg): \(error)") }
                    }
                case "diskchmod":
                    // PATH|MODE (octal), e.g. a folder made read-only so a save fails.
                    let (path, mode) = arg.split(separator: "|").map(String.init).splitPair()
                    if let url = vaultURL(store, path), let m = Int(mode, radix: 8) {
                        do { try FileManager.default.setAttributes([.posixPermissions: m], ofItemAtPath: url.path(percentEncoded: false)) }
                        catch { print("konijn script: can't chmod \(path): \(error)") }
                    }
                case "diskexpect":
                    // PATH|TEXT on disk (its start; "-": no such file).
                    let (path, text) = arg.split(separator: "|", maxSplits: 1).map(String.init).splitPair()
                    let want = text.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
                    var got = "-"
                    let ok = await poll(4) {
                        got = vaultURL(store, path).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "-"
                        return want == "-" ? got == "-" : got.hasPrefix(want)
                    }
                    if ok { pass("disk \(path)") } else { fail("want \(path) on disk: \(want.debugDescription)\n  got  \(got.debugDescription)") }
                case "sbmenuexpect":
                    // ROW|ITEMS: the sidebar's context menu on the row named ROW
                    // ("-": the empty area), its titles with "—" for separators;
                    // `ROW › ITEM`: that item's submenu.
                    let (path, items) = arg.split(separator: "|", maxSplits: 1).map(String.init).splitPair()
                    let steps = path.components(separatedBy: " › ")
                    let row = steps[0]
                    let ov = main.sidebar.outline
                    let menu = NSMenu()
                    main.sidebar.fillMenu(menu, row: row == "-" ? -1 : sidebarRow(ov, row) ?? -1)
                    var shown = menu.items
                    for step in steps.dropFirst() { shown = shown.first { $0.title == step }?.submenu?.items ?? [] }
                    let got = shown.map { $0.isSeparatorItem ? "—" : $0.title }.joined(separator: ",")
                    if got == items { pass("menu \(path)") } else { fail("want menu \(items)\n  got  \(got)") }
                case "sbmenu":
                    // ROW|TITLE: choose an item of the row's context menu
                    // ("-": the empty area's; `A › B`: B in A's submenu).
                    let (row, title) = arg.split(separator: "|", maxSplits: 1).map(String.init).splitPair()
                    let menu = NSMenu()
                    main.sidebar.fillMenu(menu, row: row == "-" ? -1 : sidebarRow(main.sidebar.outline, row) ?? -1)
                    var found: NSMenuItem?
                    var level = menu.items
                    for step in title.components(separatedBy: " › ") {
                        found = level.first { $0.title == step }
                        level = found?.submenu?.items ?? []
                    }
                    if let item = found, let action = item.action {
                        NSApp.sendAction(action, to: item.target, from: item)
                        await settle(store)
                    } else {
                        print("NO MENU ITEM \(title)")
                    }
                case "winaction":
                    // An AppKit window action on the key window: moveTabToNewWindow:,
                    // mergeAllWindows:, selectNextTab:…
                    if let w = NSApp.keyWindow ?? main.window, !w.tryToPerform(NSSelectorFromString(arg), with: nil) {
                        print("konijn script: \(arg) not performed")
                    }
                    try? await Task.sleep(for: .milliseconds(300))
                    await settle(store)
                case "tabmove":
                    // FROM-TO (from 1): the key window's tab group reordered, as
                    // a tab dragged along the tab bar.
                    let p = arg.split(separator: "-").compactMap { Int($0) }
                    if p.count == 2, let group = (NSApp.keyWindow ?? main.window)?.tabGroup, group.windows.indices.contains(p[0] - 1) {
                        let w = group.windows[p[0] - 1]
                        let selected = group.selectedWindow
                        group.removeWindow(w)
                        group.insertWindow(w, at: min(p[1] - 1, group.windows.count))
                        if let selected { group.selectedWindow = selected }
                        try? await Task.sleep(for: .milliseconds(200))
                        await settle(store)
                    } else {
                        print("NO TAB \(arg)")
                    }
                case "windowsexpect":
                    // CORE WINDOWS|NATIVE TAB GROUPS|KEY WINDOW'S TITLE|ITS TABS (titles).
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    var got: [String] = []
                    let ok = await poll(2) {
                        let ws = store.orderedWindows.compactMap(\.window)
                        var groups: [ObjectIdentifier] = []
                        for w in ws {
                            let id = w.tabGroup.map(ObjectIdentifier.init) ?? ObjectIdentifier(w)
                            if !groups.contains(id) { groups.append(id) }
                        }
                        let key = NSApp.keyWindow
                        let tabs = (key?.tabGroup?.windows ?? key.map { [$0] } ?? []).map(\.title).joined(separator: ",")
                        got = [String(store.snapshot.windows.count), String(groups.count), key?.title ?? "-", tabs]
                        return matches(parts, got)
                    }
                    if ok { pass("windows \(arg)") } else { fail("want windows \(arg)\n  got  \(got.joined(separator: "|"))") }
                case "shot":
                    // NAME|WHICH: a capture by window number, taken outside
                    // (the main window, the switcher panel, Settings).
                    let (shot, which) = arg.split(separator: "|").map(String.init).splitPair()
                    let w: NSWindow? = switch which {
                    case "panel": store.switcher
                    case "sheet": store.approvals.window
                    case "settings": (NSApp.delegate as? AppDelegate)?.settingsWindow?.window
                    default: store.activeWindow?.window
                    }
                    try? await Task.sleep(for: .milliseconds(400))
                    print("SHOT \(shot) \(w?.windowNumber ?? 0)")
                    try? await Task.sleep(for: .milliseconds(1500))
                case "settings":
                    // Open Settings on page N (0-based) or the page titled ARG.
                    if let app = NSApp.delegate as? AppDelegate {
                        app.showSettings(nil)
                        if let tabs = app.settingsWindow?.contentViewController as? NSTabViewController,
                           let n = Int(arg) ?? tabs.tabViewItems.firstIndex(where: { $0.label == arg }), n < tabs.tabViewItems.count {
                            tabs.selectedTabViewItemIndex = n
                        }
                        _ = await poll(2) { app.settingsWindow?.window?.isKeyWindow == true }
                        try? await Task.sleep(for: .milliseconds(300))
                    }
                case "debug":
                    let w = main.window!
                    print("DEBUG toolbar items=\(w.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []) visible=\(w.toolbar?.isVisible ?? false) style=\(w.toolbarStyle.rawValue)")
                    print("DEBUG insets=\(editor.scrollView.contentInsets) topInset=\(tv.style.topInset) windows=\(store.orderedWindows.map(\.id)) active=\(store.snapshot.activeWindow ?? 0)")
                    if let p = store.switcher, p.isVisible {
                        print("DEBUG switcher frame=\(p.frame) fitting=\(p.contentView?.fittingSize ?? .zero) list=\(p.scroll.frame) field=\(p.field.frame) rows=\(p.rows.count) parent=\(main.window?.frame ?? .zero)")
                    }
                case "platform": break  // `platform:mac`: not on iOS (yet); runs here
                case "text":
                    let (t, sel) = unmark(arg)
                    editor.loadForTest(t, selection: sel)
                case "expect":
                    let got = mark(editor.noteText, tv.selectedRange(), caret: arg.contains("‸") ? "‸" : "|")
                    let want = arg.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
                    if got == want { pass() } else { fail("want: \(want.debugDescription)\n  got:  \(got.debugDescription)") }
                case "note":
                    // The open note's file name (`NAME*`: its start).
                    var got = "-"
                    let ok = await poll(2) {
                        got = store.activeWindow?.snapshot.note.map { ($0.path as NSString).lastPathComponent } ?? "-"
                        let same = arg.hasSuffix("*") ? got.hasPrefix(arg.dropLast()) : got == arg
                        return same && store.activeWindow?.content.noteID == store.activeWindow?.snapshot.note?.id
                    }
                    if ok { pass() } else { fail("want note: \(arg)\n  got note:  \(got)") }
                case "mode":
                    var got = ""
                    let ok = await poll(2) {
                        got = (store.activeWindow?.content.editor.mode ?? .editing) == .reading ? "reading" : "editing"
                        return got == arg
                    }
                    if ok { pass() } else { fail("want mode: \(arg)\n  got mode:  \(got)") }
                case "hidden", "shown":
                    // Whether the characters A or A-B get no glyphs (hidden marks).
                    let p = arg.split(separator: "-").compactMap { Int($0) }
                    let r = p.count == 2 ? p[0]..<p[1] : (p.first ?? 0)..<((p.first ?? 0) + 1)
                    let lm = tv.layoutManager!
                    var allHidden = true, anyHidden = false
                    for ci in r where ci < tv.textStorage!.length {
                        let gi = lm.glyphIndexForCharacter(at: ci)
                        let prop = lm.propertyForGlyph(at: gi)
                        let h = prop == .null || prop == .controlCharacter && tv.textStorage!.attribute(.init("KonijnHidden"), at: ci, effectiveRange: nil) != nil
                        allHidden = allHidden && h
                        anyHidden = anyHidden || h
                    }
                    let ok = name == "hidden" ? allHidden : !anyHidden
                    if ok { pass("\(name) \(arg)") } else { fail("want \(name): \(arg) in \(mark(editor.noteText, tv.selectedRange(), caret: "|").debugDescription)") }
                case "rowh":
                    // The height line L takes on screen (its fragments, spaces included).
                    // (`L:>0`: it shows.)
                    let p = arg.split(separator: ":")
                    let li = Int(p.first ?? "0") ?? 0
                    let more = p.last?.hasPrefix(">") == true
                    let want = Double((p.last ?? "0").drop { $0 == ">" }) ?? 0
                    let got = editor.lineHeightOnScreen(li)
                    if more ? got > want + 0.5 : abs(got - want) < 0.6 { pass("line \(li) \(more ? ">" : "")\(want)") } else { fail("want line \(li) height \(more ? ">" : "")\(want)\n  got \(got)") }
                case "hang":
                    // `hang:L:TEXT`: line L's marks hang in the margin reading
                    // TEXT (`-`: none).
                    let p = arg.split(separator: ":", maxSplits: 1).map(String.init)
                    let li = Int(p.first ?? "0") ?? 0
                    let got = editor.hangOnLine(li) ?? "-"
                    if got == (p.count > 1 ? p[1] : "-") { pass("hang \(arg)") } else { fail("want hang \(arg)\n  got \(got)") }
                case "textx":
                    // `textx:N:X`: character N is drawn X from the column's left edge.
                    let p = arg.split(separator: ":")
                    let n = Int(p.first ?? "0") ?? 0, want = Double(p.last ?? "0") ?? 0
                    let got = editor.xOnScreen(n)
                    if abs(got - want) < 0.6 { pass("x of \(n) \(want)") } else { fail("want x of \(n) \(want)\n  got \(got)") }
                case "click", "clickbox", "clickchevron", "clickprop", "clickbullet", "clickfold":
                    // A mouse click on character N, or on line N's checkbox,
                    // callout chevron, property checkbox, bullet (focus) or
                    // fold chevron (left of the bullet).
                    let target: EditorController.ClickTarget? = Int(arg).map { n in
                        switch name {
                        case "click": .character(n)
                        case "clickbox": .checkbox(line: n)
                        case "clickchevron": .chevron(line: n)
                        case "clickbullet": .bullet(line: n)
                        case "clickfold": .itemChevron(line: n)
                        default: .property(line: n)
                        }
                    }
                    if let target, let p = editor.clickPoint(target) {
                        // Straight to the text view: an app launched from a
                        // shell isn't active, and its window would take the
                        // first click to activate itself.
                        MousePoster.click(at: tv.convert(p, to: nil), view: tv)
                        try? await Task.sleep(for: .milliseconds(200))
                    } else {
                        fail("no point for \(name) \(arg)")
                    }
                case "frags":
                    let lm = tv.layoutManager!
                    let str = tv.string as NSString
                    lm.enumerateLineFragments(forGlyphRange: NSRange(location: 0, length: lm.numberOfGlyphs)) { r, _, _, g, _ in
                        let c = lm.characterRange(forGlyphRange: g, actualGlyphRange: nil)
                        print(String(format: "FRAG y=%.1f h=%.1f ", r.minY, r.height) + str.substring(with: c).replacingOccurrences(of: "\n", with: "⏎"))
                    }
                case "paste":
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(arg.replacingOccurrences(of: "\\r", with: "\r").replacingOccurrences(of: "\\n", with: "\n"), forType: .string)
                    tv.paste(nil)
                case "pastefile":
                    // `pastefile:PATH`: a file copied in Finder, pasted (PATH
                    // relative to the working directory).
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.writeObjects([URL(filePath: arg).absoluteURL as NSURL])
                    tv.paste(nil)
                    // The core copies it in and answers with the link.
                    if !(await poll(3) { !editor.awaitsAttachments }) { print("konijn script: no answer for \(arg)") }
                case "dropfile", "dropimage":
                    // A file (PATH, relative to the working directory) or a small
                    // picture dropped at the caret, without the clipboard.
                    let item: PastedItem = name == "dropfile" ? .file(URL(filePath: arg).absoluteURL) : .image(tinyPNG(), ext: "png")
                    if !editor.attach([item], at: tv.selectedRange(), fallback: nil, cleanup: nil) { print("konijn script: no attach") }
                    if !(await poll(3) { !editor.awaitsAttachments }) { print("konijn script: no answer for \(name)") }
                case "notecontains":
                    // TEXT is in the note (`\n` newlines).
                    let want = arg.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
                    if editor.noteText.contains(want) { pass("contains \(arg)") } else { fail("want \(want.debugDescription) in\n  \(editor.noteText.debugDescription)") }
                case "fileexpect":
                    // `fileexpect:NAME`: a file of that name is next to the open note
                    // (the core copies it in, then answers).
                    let there = await poll(3) {
                        editor.url.map { FileManager.default.fileExists(atPath: $0.deletingLastPathComponent().appending(path: arg).path(percentEncoded: false)) } ?? false
                    }
                    if there { pass("file \(arg)") } else { fail("want file \(arg) next to the note") }
                case "menus":
                    // The menu bar: each item with its key equivalent and state.
                    for top in NSApp.mainMenu?.items ?? [] {
                        top.submenu?.update()
                        print("MENU \(top.title)")
                        func dump(_ m: NSMenu?, _ indent: String) {
                            for i in m?.items ?? [] {
                                if i.isSeparatorItem { print("\(indent)—"); continue }
                                let mods = i.keyEquivalentModifierMask
                                let key = i.keyEquivalent.isEmpty ? "" : " [\(mods.contains(.control) ? "⌃" : "")\(mods.contains(.option) ? "⌥" : "")\(mods.contains(.shift) ? "⇧" : "")\(mods.contains(.command) ? "⌘" : "")\(i.keyEquivalent.debugDescription)]"
                                print("\(indent)\(i.title)\(key)\(i.isEnabled ? "" : " (disabled)")\(i.state == .on ? " ✓" : "")")
                                if let sub = i.submenu { sub.update(); dump(sub, indent + "  ") }
                            }
                        }
                        dump(top.submenu, "  ")
                    }
                case _ where name.hasPrefix("settings") || name == "clipboardexpect" || name == "agentcommandexpect":
                    await settingsCommand(name, arg, store: store, pass: pass, fail: fail)
                case _ where name.hasPrefix("pane") || name == "inspector" || name.hasPrefix("contents") || name.hasPrefix("propert"):
                    await paneCommand(name, arg, main: main, store: store, pass: pass, fail: fail)
                case _ where name == "agent" || name == "background" || name.hasPrefix("approval") || name.hasPrefix("notify")
                    || name.hasPrefix("opened") || name.hasPrefix("agentrun")
                    || name.hasPrefix("attention"):
                    await bridgeCommand(name, arg, store: store, pass: pass, fail: fail)
                default: print("konijn script: unknown command \(name)")
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
        }
    }

    /// The Settings window, as drawn (`settings:PAGE` opens it):
    /// `settingspage:TITLE` (the page shown) · `settingsfield:LABEL|TEXT`
    /// (the text field LABEL shows TEXT) · `settingstype:LABEL|TEXT` (the
    /// field's text replaced by TEXT, typed, then Return) ·
    /// `settingsbutton:TITLE|enabled/disabled` · `settingsclick:TITLE` (the
    /// button pressed) · `settingstext:TEXT` (the page shows TEXT) ·
    /// `settingsdump` (its controls, for writing checks). And around it:
    /// `clipboardexpect:TEXT` (the clipboard's text; `{app}` is the running
    /// app's bundle) · `agentcommandexpect:LINE|custom/default|PERMISSION MODE` (the core's
    /// `agent_command`, its arguments joined by spaces).
    static func settingsCommand(_ name: String, _ arg: String, store: AppStore,
                                pass: (String) -> Void, fail: (String) -> Void) async {
        let parts = arg.split(separator: "|", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
        let window = (NSApp.delegate as? AppDelegate)?.settingsWindow?.window
        let tabs = window?.contentViewController as? NSTabViewController
        var page: NSTabViewItem?
        if let tabs, tabs.tabViewItems.indices.contains(tabs.selectedTabViewItemIndex) { page = tabs.tabViewItems[tabs.selectedTabViewItemIndex] }
        let controls: () -> [SettingsControl] = {
            guard let view = page?.viewController?.view else { return [] }
            return settingsControls(view)
        }
        switch name {
        case "settingspage":
            var got = "-"
            let ok = await poll(2) {
                got = window?.isVisible == true ? (page?.label ?? "-") : "-"
                return got == arg && window?.title == arg
            }
            if ok { pass("settings page \(arg)") } else { fail("want settings page \(arg)\n  got  \(got) (window \(window?.title ?? "-"))") }
        case "settingsfield":
            guard parts.count == 2 else { return fail("settingsfield needs LABEL|TEXT") }
            var got = "-"
            let ok = await poll(2) {
                got = controls().first { $0.kind == .field && $0.label == parts[0] }?.text ?? "-"
                return got == parts[1]
            }
            if ok { pass("settings field \(parts[0])") } else { fail("want field \(parts[0]): \(parts[1].debugDescription)\n  got  \(got.debugDescription)") }
        case "settingstype":
            guard parts.count == 2, let window, let field = controls().first(where: { $0.kind == .field && $0.label == parts[0] }) else {
                return fail("no settings field \(parts.first ?? "")")
            }
            field.focus(window)
            _ = await poll(1) { window.firstResponder is NSTextView }
            if let editor = window.firstResponder as? NSTextView {
                editor.selectAll(nil)
                editor.insertText(parts[1], replacementRange: editor.selectedRange())
            }
            KeyPoster.post("enter", window: window)
            try? await Task.sleep(for: .milliseconds(100))
            await settle(store)
        case "settingsbutton":
            guard parts.count == 2 else { return fail("settingsbutton needs TITLE|enabled/disabled") }
            var got = "-"
            let ok = await poll(2) {
                got = controls().first { $0.kind == .button && $0.label == parts[0] }.map { $0.enabled ? "enabled" : "disabled" } ?? "-"
                return got == parts[1]
            }
            if ok { pass("settings button \(arg)") } else { fail("want button \(arg)\n  got  \(got)") }
        case "settingsclick":
            if let button = controls().first(where: { $0.kind == .button && $0.label == arg }) {
                button.press()
                try? await Task.sleep(for: .milliseconds(100))
                await settle(store)
            } else {
                fail("no settings button \(arg)")
            }
        case "settingstext":
            var got: [String] = []
            let ok = await poll(2) {
                got = controls().filter { $0.kind == .text }.map(\.text)
                return got.contains { $0.contains(arg) }
            }
            if ok { pass("settings text \(arg)") } else { fail("want \(arg.debugDescription) on the page\n  got  \(got)") }
        case "settingsdump":
            for c in controls() { print("SETTINGS \(c.kind) \(c.label.debugDescription) \(c.text.debugDescription) \(c.enabled ? "enabled" : "disabled") \(c.made)") }
            let responder = window?.firstResponder
            print("SETTINGS first responder \(responder.map { String(describing: type(of: $0)) } ?? "-") \((responder as? NSTextView)?.string.debugDescription ?? "")")
        case "clipboardexpect":
            let want = arg.replacingOccurrences(of: "{app}", with: Bundle.main.bundlePath)
            let got = NSPasteboard.general.string(forType: .string) ?? "-"
            if got == want { pass("clipboard") } else { fail("want clipboard \(want.debugDescription)\n  got  \(got.debugDescription)") }
        case "agentcommandexpect":
            // LINE|custom/default|MODE: every part apart (the others take one split).
            let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
            var got: [String] = []
            let ok = await poll(2) {
                got = [store.settings.agentCommand.joined(separator: " "), store.settings.agentCommandCustom ? "custom" : "default",
                       store.settings.agentPermissionMode]
                return matches(parts, got)
            }
            if ok { pass("agent command \(arg)") } else { fail("want agent command \(arg)\n  got  \(got.joined(separator: "|"))") }
        default: break
        }
    }

    /// A control of a Settings page, as AppKit or accessibility sees it.
    struct SettingsControl {
        enum Kind { case field, button, text }
        var kind: Kind
        var label: String
        var text: String
        var enabled: Bool
        var focus: (NSWindow) -> Void
        var press: () -> Void
        /// The class AppKit or SwiftUI made it of (`settingsdump`).
        var made = ""
    }

    /// The controls of a page: AppKit's views where SwiftUI draws with them,
    /// else the accessibility elements SwiftUI makes (read by key: they may
    /// be of any class); a control without a label of its own takes its
    /// row's, the text before it.
    static func settingsControls(_ root: NSView) -> [SettingsControl] {
        var out: [SettingsControl] = []
        var lastText = ""
        func ax<T>(_ o: NSObject, _ getter: String, _ key: String? = nil) -> T? {
            o.responds(to: Selector(getter)) ? o.value(forKey: key ?? getter) as? T : nil
        }
        func visit(_ element: Any) {
            guard let e = element as? NSObject else { return }
            let role: String = ax(e, "accessibilityRole") ?? ""
            let title: String = ax(e, "accessibilityTitle") ?? ""
            let axLabel: String = ax(e, "accessibilityLabel") ?? ""
            let name = !axLabel.isEmpty ? axLabel : !title.isEmpty ? title : lastText
            let enabled: Bool = ax(e, "isAccessibilityEnabled", "accessibilityEnabled") ?? true
            // A text field may come as its cell (SwiftUI's), its view behind it.
            let field = e as? NSTextField ?? (e as? NSCell)?.controlView as? NSTextField
            let value: String? = field?.stringValue ?? ax(e, "accessibilityValue")
            let textField = NSAccessibility.Role.textField.rawValue, staticText = NSAccessibility.Role.staticText.rawValue
            if role == textField, field?.isEditable ?? true {
                out.append(SettingsControl(kind: .field, label: name, text: value ?? "", enabled: enabled, focus: { window in
                    if let field { window.makeFirstResponder(field) } else { e.setValue(true, forKey: "accessibilityFocused") }
                }, press: {}))
            } else if role == NSAccessibility.Role.button.rawValue || role == NSAccessibility.Role.link.rawValue {
                out.append(SettingsControl(kind: .button, label: name, text: name, enabled: enabled, focus: { _ in }, press: {
                    let press = #selector(NSAccessibilityElement.accessibilityPerformPress)
                    if let b = e as? NSButton { b.performClick(nil) } else if e.responds(to: press) { _ = e.perform(press) }
                }))
            } else if role == staticText || role == textField {
                let text = value ?? axLabel
                out.append(SettingsControl(kind: .text, label: name, text: text, enabled: enabled, focus: { _ in }, press: {}))
                lastText = text
            }
            if !out.isEmpty, out[out.count - 1].made.isEmpty { out[out.count - 1].made = String(describing: type(of: e)) }
            let children: [Any] = ax(e, "accessibilityChildren") ?? []
            for child in children { visit(child) }
        }
        visit(root)
        return out
    }

    /// The inspector's panes, in the key window:
    /// `paneexpect:TITLES|CHOSEN|PINNED|INSPECTOR(shown/hidden)|TOGGLE(yes/no)`
    /// (TITLES: the panes'; CHOSEN: the chosen tab's title, a pane's or
    /// Contents)
    /// (titles comma-separated in order, "-" for none; empty parts aren't
    /// checked) · `panetext:TITLE|TEXT` (the pane's text, `\n` newlines) ·
    /// `panecontains:TITLE|TEXT` · `paneembeds:TITLE|SOURCES` (its embeds'
    /// notes in order; a missing one as `!LINK`, when drawn as not found) ·
    /// `paneclickbox:TITLE|TEXT` (a click on the checkbox of the line with
    /// TEXT) · `paneclicklink:TITLE|TEXT` (a click on TEXT) ·
    /// `panetype:TITLE|AT|TEXT` (the caret at AT, a number or `end` or
    /// `after:TEXT`, and TEXT typed) · `paneflush` (typing handed over now)
    /// · `panetab:TITLE` (a click on its tab) · `panemenu:TITLE|ITEM`
    /// · `panemenuexpect:TITLE|ITEMS` ("—" separators, `(off)` disabled) ·
    /// `panesource:TITLE|N` (a click on embed N's mark) · `paneundo:TITLE` ·
    /// `inspector:toggle` (the toolbar's inspector button) ·
    /// `contentsexpect:H1 TITLE|H2 TITLE…` (the note's headings in Contents)
    /// · `contentsclick:TITLE` (a click on its row) ·
    /// `propertiesexpect:KEY=VALUE|…` · `propertyedit:KEY|VALUE` ·
    /// `propertyclick:KEY` · `propertyadd:NAME` · `propertyremove:KEY`
    /// (Properties: see there). Empty parts
    /// aren't checked. Clicking or typing in a pane chooses its tab first,
    /// as a person would.
    static func paneCommand(_ name: String, _ arg: String, main: NoteWindowController, store: AppStore,
                            pass: (String) -> Void, fail: (String) -> Void) async {
        let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        let unescape = { (t: String) in t.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t") }
        func section(_ title: String) async -> PaneSection? {
            var s: PaneSection?
            _ = await poll(6) {
                s = store.activeWindow?.inspector.section(titled: title)
                return (s?.shownVersion ?? 0) != 0
            }
            if s == nil { print("NO PANE \(title)") }
            return s
        }
        /// The pane titled `title`, its tab chosen (to click or type in it).
        func shownSection(_ title: String) async -> PaneSection? {
            guard let s = await section(title) else { return nil }
            if main.inspector.selectedID != .pane(s.paneID) {
                main.inspector.select(.pane(s.paneID), byUser: false, chosen: true)
                try? await Task.sleep(for: .milliseconds(150))
            }
            return s
        }
        func paneSection(_ title: String, shown: Bool = false) async -> PaneSection? {
            shown ? await shownSection(title) : await section(title)
        }
        switch name {
        case "paneexpect":
            var got: [String] = []
            let ok = await poll(4) {
                got = paneState(store)
                return matches(parts, got)
            }
            if ok { pass("panes \(arg)") } else { fail("want panes \(arg)\n  got  \(got.joined(separator: "|"))") }
        case "panetext", "panecontains":
            guard parts.count >= 2, let s = await section(parts[0]) else { return }
            let want = unescape(parts[1...].joined(separator: "|"))
            var got = ""
            let ok = await poll(4) {
                got = s.editor.noteText
                return name == "panetext" ? got == want : got.contains(want)
            }
            if ok { pass("\(name) \(parts[0])") } else { fail("want \(name) \(want.debugDescription)\n  got  \(got.debugDescription)") }
        case "paneembeds":
            guard parts.count >= 2, let s = await paneSection(parts[0]) else { return }
            var got = ""
            let ok = await poll(4) {
                got = s.embeds.map { e in
                    guard e.missing else { return e.title }
                    // Drawn as not found: the closing brackets replaced.
                    let storage = s.editor.textView.textStorage!
                    let close = NSMaxRange(e.range) - 1
                    let drawn = close < storage.length && storage.attribute(.init("KonijnReplace"), at: close, effectiveRange: nil) != nil
                    return (drawn ? "!" : "?") + e.link
                }.joined(separator: ",")
                return got == parts[1]
            }
            if ok { pass("embeds \(parts[0])") } else { fail("want embeds \(parts[1])\n  got  \(got)") }
        case "paneclickbox", "paneclicklink":
            guard parts.count >= 2, let s = await paneSection(parts[0], shown: true) else { return }
            let editor = s.editor, tv = editor.textView!
            let at = (editor.noteText as NSString).range(of: unescape(parts[1])).location
            guard at != NSNotFound else { return fail("no \(parts[1].debugDescription) in pane \(parts[0])") }
            let target: EditorController.ClickTarget
            if name == "paneclickbox" {
                guard let li = editor.doc.lines.firstIndex(where: { $0.range.lowerBound <= at && at <= $0.range.upperBound }) else { return }
                target = .checkbox(line: li)
            } else {
                target = .character(at)
            }
            guard let p = editor.clickPoint(target) else { return fail("no point for \(name) \(arg)") }
            tv.scrollToVisible(NSRect(x: p.x, y: p.y - 20, width: 1, height: 40))
            MousePoster.click(at: tv.convert(p, to: nil), view: tv)
            try? await Task.sleep(for: .milliseconds(200))
            await settle(store)
        case "panetype":
            guard parts.count >= 3, let s = await paneSection(parts[0], shown: true) else { return }
            let tv = s.editor.textView!
            let ns = s.editor.noteText as NSString
            var at = ns.length
            if parts[1].hasPrefix("after:") {
                let r = ns.range(of: unescape(String(parts[1].dropFirst(6))))
                guard r.location != NSNotFound else { return fail("no \(parts[1]) in pane \(parts[0])") }
                at = NSMaxRange(r)
            } else if parts[1] != "end" {
                at = min(Int(parts[1]) ?? 0, ns.length)
            }
            main.window?.makeFirstResponder(tv)
            tv.setSelectedRange(NSRange(location: at, length: 0))
            for ch in unescape(parts[2...].joined(separator: "|")) {
                if ch == "\n" { tv.insertNewline(nil) } else { tv.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0)) }
            }
        case "paneflush":
            store.flushEditors()
            await settle(store)
        case "panetab":
            // A pane's tab, or one of the inspector's own (Contents).
            var tab = main.inspector.page(titled: arg)?.tab
            if tab == nil, let s = await section(arg) { tab = s.tab }
            guard let tab, let b = main.inspector.tabBar.button(tab) else { return print("NO TAB \(arg)") }
            b.performClick(nil)
            await settle(store)
        case "contentsexpect":
            // The note's headings in Contents: `H<level> <title>` joined by
            // `|` (`-`: none).
            var got = ""
            let ok = await poll(3) {
                let h = main.inspector.contents.headings
                got = h.isEmpty ? "-" : h.map { "H\($0.level) \($0.title)" }.joined(separator: "|")
                return got == arg
            }
            if ok { pass("contents") } else { fail("want contents \(arg)\n  got  \(got)") }
        case "propertiesexpect":
            // The note's properties in Properties: `KEY=VALUE` joined by `|`
            // (a list as `a, b`, a checkbox `true`/`false`; `-`: none).
            var got = ""
            let ok = await poll(3) {
                let p = main.inspector.properties.properties
                got = p.isEmpty ? "-" : p.map { "\($0.key)=\($0.shown)" }.joined(separator: "|")
                return got == arg
            }
            if ok { pass("properties") } else { fail("want properties \(arg)\n  got  \(got)") }
        case "propertyedit", "propertyclick", "propertyadd", "propertyremove":
            // KEY|VALUE: typed into its field, then Return · KEY: a click on
            // its checkbox · NAME: Add Property, the name typed, Return ·
            // KEY: its row's Remove Property. (Properties chosen first.)
            if main.inspector.selectedID != .properties {
                main.inspector.select(.properties, byUser: false, chosen: true)
                try? await Task.sleep(for: .milliseconds(150))
            }
            let props = main.inspector.properties
            func typeInto(_ field: NSTextField, _ text: String) {
                // (Focusing a field being edited would end its editing first.)
                if field.currentEditor() == nil { main.window?.makeFirstResponder(field) }
                guard let fe = field.currentEditor() as? NSTextView else { return }
                fe.selectAll(nil)
                fe.insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
                fe.insertNewline(nil)
            }
            switch name {
            case "propertyadd":
                props.addProperty()
                try? await Task.sleep(for: .milliseconds(100))
                guard let field = main.window?.firstResponder as? NSTextView, let f = field.delegate as? NSTextField else { return fail("no name field") }
                typeInto(f, arg)
            default:
                guard let r = props.row(parts[0]) else { return fail("no property \(parts[0]) in Properties") }
                switch name {
                case "propertyedit": typeInto(r.field, parts.count > 1 ? parts[1...].joined(separator: "|") : "")
                case "propertyclick": r.box.performClick(nil)
                default:
                    guard let item = props.menu(for: r)?.items.first(where: { $0.title == "Remove Property" }), let action = item.action else { return fail("no Remove Property") }
                    NSApp.sendAction(action, to: item.target, from: item)
                }
            }
            try? await Task.sleep(for: .milliseconds(200))
            await settle(store)
        case "contentsclick":
            // A click on the heading titled TITLE (Contents chosen first).
            if main.inspector.selectedID != .contents {
                main.inspector.select(.contents, byUser: false, chosen: true)
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard let r = main.inspector.contents.row(titled: arg) else { return fail("no heading \(arg.debugDescription) in Contents") }
            r.scrollToVisible(r.bounds)
            guard let w = r.window else { return fail("Contents isn't on screen") }
            MousePoster.post(at: r.convert(NSPoint(x: r.bounds.midX, y: r.bounds.midY), to: nil), window: w)
            try? await Task.sleep(for: .milliseconds(300))
            await settle(store)
        case "panemenu":
            // A pane's menu, or the menu of one of the inspector's own tabs.
            var page: (any InspectorPage)? = main.inspector.page(titled: parts[0])
            if page == nil, parts.count >= 2 { page = await section(parts[0]) }
            guard parts.count >= 2, let s = page else { return }
            let menu = NSMenu()
            s.fillMenu(menu)
            if let item = menu.items.first(where: { $0.title == parts[1] }) {
                if item.isEnabled, let action = item.action {
                    NSApp.sendAction(action, to: item.target, from: item)
                } else {
                    print("MENU ITEM DISABLED \(parts[1])")
                }
                await settle(store)
            } else {
                print("NO MENU ITEM \(parts[1])")
            }
        case "panemenuexpect":
            guard parts.count >= 2, let s = await section(parts[0]) else { return }
            let menu = NSMenu()
            s.fillMenu(menu)
            let got = menu.items.map { $0.isSeparatorItem ? "—" : $0.title + ($0.isEnabled ? "" : " (off)") }.joined(separator: ",")
            if got == parts[1] { pass("pane menu \(parts[0])") } else { fail("want pane menu \(parts[1])\n  got  \(got)") }
        case "panesource":
            guard parts.count >= 2, let s = await paneSection(parts[0]) else { return }
            _ = await shownSection(parts[0])
            let marks = s.editor.textView.subviews.compactMap { $0 as? EmbedMarkView }.filter { !$0.isHidden }.sorted { $0.frame.minY < $1.frame.minY }
            guard let n = Int(parts[1]), marks.indices.contains(n) else { return fail("no mark \(parts[1]) in pane \(parts[0]) (\(marks.count))") }
            let m = marks[n]
            let p = m.convert(NSPoint(x: m.bounds.midX, y: m.bounds.midY), to: nil)
            if let up = NSEvent.mouseEvent(with: .leftMouseUp, location: p, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                           windowNumber: m.window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 0) {
                m.mouseUp(with: up)
            }
            await settle(store)
        case "panemenushow":
            // TITLE|NAME: the pane's menu, open under its button (for a
            // capture: prints `SHOT NAME-window`, `SHOT NAME-menu` and
            // `MENUAT NAME DX DY`, the menu's place in the window's capture),
            // then closed.
            guard parts.count >= 2, let s = await paneSection(parts[0]) else { return }
            let menu = NSMenu()
            s.fillMenu(menu)
            // From the run loop, not a main-queue block: the menu's
            // tracking loop then still lets this script run.
            shownMenu = (menu, s)
            RunLoop.main.perform(inModes: [.default]) {
                MainActor.assumeIsolated {
                    guard let (menu, section) = ScriptRunner.shownMenu else { return }
                    section.popUp(menu)
                }
            }
            try? await Task.sleep(for: .milliseconds(700))
            let infos = (CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]) ?? []
            let mine = infos.filter { ($0[kCGWindowOwnerPID as String] as? Int32) == getpid() }
            func frame(_ i: [String: Any]) -> CGRect {
                CGRect(dictionaryRepresentation: (i[kCGWindowBounds as String] as! CFDictionary)) ?? .zero
            }
            let windowNumber = main.window?.windowNumber ?? 0
            if ProcessInfo.processInfo.environment["KONIJN_SCRIPT_TRACE"] != nil {
                for i in mine { print("WINDOW \(i[kCGWindowNumber as String] ?? 0) layer=\(i[kCGWindowLayer as String] ?? 0) \(frame(i)) \(i[kCGWindowName as String] ?? "")") }
            }
            if let w = mine.first(where: { ($0[kCGWindowNumber as String] as? Int) == windowNumber }),
               let m = mine.first(where: { ($0[kCGWindowLayer as String] as? Int ?? 0) > 0 && frame($0).height > 60 }) {
                let wf = frame(w), mf = frame(m)
                print("MENUAT \(parts[1]) \(Int(mf.minX - wf.minX)) \(Int(mf.minY - wf.minY))")
                print("SHOT \(parts[1])-window \(windowNumber)")
                print("SHOT \(parts[1])-menu \(m[kCGWindowNumber as String] as? Int ?? 0)")
            } else {
                print("NO MENU WINDOW")
            }
            try? await Task.sleep(for: .milliseconds(1500))
            menu.cancelTracking()
            shownMenu = nil
            try? await Task.sleep(for: .milliseconds(300))
        case "paneundo":
            guard let s = await paneSection(arg) else { return }
            s.editor.textView.undoManager?.undo()
        case "inspector":
            if arg == "toggle" {
                main.split.toggleInspector(nil)
                try? await Task.sleep(for: .milliseconds(400))
                await settle(store)
            }
        default:
            print("konijn script: unknown command \(name)")
        }
    }

    /// Agents and the bridge: `agent:PROMPT` (a run in the active note's
    /// folder, by the agent command a `setting:` gave) ·
    /// `approvalexpect:TITLE|TEXT|DETAILS|BUTTONS|WHERE` (the agent's
    /// question on screen: its alert's title, text (`\n` newlines; its
    /// start), details (its start, `-` for none), buttons (comma), `sheet`
    /// (on the active window), `elsewhere` or `modal`; `-` alone: no
    /// question shown; empty parts aren't
    /// checked) · `approvalclick:BUTTON` · `notifyexpect:TITLE|SUBTITLE|BODY|LIVE`
    /// (a notification recorded, `-` for no title or subtitle; LIVE `yes`:
    /// not withdrawn; `-` alone: none) · `notifyclear` ·
    /// `attentionexpect:N` (Dock bounces outstanding) · `background:yes/no`
    /// (approvals act as if Konijn were in the background) ·
    /// `openedexpect:URL` (a link Konijn opened in another app, recorded:
    /// the Claude app's; compared percent-decoded, `\n` a newline, each `*`
    /// any run of characters; `-`: none) ·
    /// `openedclear`. A notification's link is a fifth part of
    /// `notifyexpect`. Runs in the background: `agentrunexpect:TITLE|STATE|RESULT`
    /// (the newest run titled TITLE: `starting`, `running`, `done`, `done
    /// with an error`, `failed` or `cancelled`; text its result has, `\n`
    /// newlines; empty parts aren't checked) · `agentruncancel:TITLE` (as
    /// `konijn agent cancel` does).
    static func bridgeCommand(_ name: String, _ arg: String, store: AppStore,
                              pass: (String) -> Void, fail: (String) -> Void) async {
        let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        switch name {
        case "agent":
            store.flushEditors()
            store.send(.agent(input: .start(folder: nil, skill: nil, prompt: arg, note: nil)))
            await settle(store)
        case "approvalexpect":
            var got: [String] = []
            let ok = await poll(8) {
                got = store.approvals.state
                if parts == ["-"] || got == ["-"] { return parts == got }
                for (i, w) in parts.enumerated() where i < got.count && !w.isEmpty {
                    let same = i == 1 || i == 2 ? got[i].hasPrefix(w) : got[i] == w
                    if !same { return false }
                }
                return true
            }
            if ok { pass("approval \(arg)") } else { fail("want approval \(arg)\n  got  \(got.joined(separator: "|"))") }
        case "approvalclick":
            // Once it is on screen (a sheet slides in).
            _ = await poll(4) { store.approvals.window?.isVisible == true }
            if let b = store.approvals.button(arg) {
                b.performClick(nil)
                await settle(store)
            } else {
                print("NO APPROVAL BUTTON \(arg)")
            }
        case "notifyexpect":
            var got = "-"
            let ok = await poll(6) {
                let all = SystemNotifications.shared.recorded
                let fields = { (n: SystemNotifications.Posted) in [n.title ?? "-", n.subtitle ?? "-", n.body, n.live ? "yes" : "no", n.open ?? "-"] }
                got = all.isEmpty ? "-" : all.map { fields($0).joined(separator: "|") }.joined(separator: " ; ")
                if parts == ["-"] { return all.isEmpty }
                return all.contains { matches(parts, fields($0)) }
            }
            if ok { pass("notification \(arg)") } else { fail("want notification \(arg)\n  got  \(got)") }
        case "notifyclear":
            SystemNotifications.shared.clearRecorded()
        case "openedexpect":
            var got = "-"
            let want = arg.replacingOccurrences(of: "\\n", with: "\n")
            let ok = await poll(4) {
                let all = ExternalLinks.opened.map { $0.removingPercentEncoding ?? $0 }
                got = all.isEmpty ? "-" : all.map(\.debugDescription).joined(separator: " ; ")
                if arg == "-" { return all.isEmpty }
                return all.contains { globMatches(want, $0) }
            }
            if ok { pass("opened \(arg)") } else { fail("want opened \(arg)\n  got  \(got)") }
        case "openedclear":
            ExternalLinks.clearRecorded()
        case "agentrunexpect":
            var got = "no run"
            let ok = await poll(8) {
                guard let r = store.core.agentRuns().first(where: { $0.title == parts[0] }) else { return false }
                let state = switch r.state {
                case .starting: "starting"
                case .running: "running"
                case let .done(ok): ok ? "done" : "done with an error"
                case .failed: "failed"
                case .cancelled: "cancelled"
                }
                got = "\(state)|\(r.result ?? "-")"
                let want = parts.dropFirst().map { $0.replacingOccurrences(of: "\\n", with: "\n") }
                return (want.first.map { $0.isEmpty || $0 == state } ?? true)
                    && (want.count < 2 || want[1].isEmpty || (r.result ?? "").contains(want[1]))
            }
            if ok { pass("run \(arg)") } else { fail("want run \(arg)\n  got  \(got.debugDescription)") }
        case "agentruncancel":
            guard let r = store.core.agentRuns().first(where: { $0.title == arg }) else { return print("NO RUN \(arg)") }
            store.send(.agent(input: .cancel(run: r.id)))
            await settle(store)
        case "attentionexpect":
            var got = -1
            let ok = await poll(4) {
                got = SystemNotifications.shared.attentionRequests
                return got == Int(arg)
            }
            if ok { pass("attention \(arg)") } else { fail("want attention \(arg)\n  got  \(got)") }
        case "background":
            store.approvals.pretendBackground = arg == "yes"
        default:
            print("konijn script: unknown command \(name)")
        }
    }

    /// Shortcuts actions, performed in-process as Shortcuts would
    /// (macos/Intents/ScriptedIntents.swift): `intent:NAME KEY=VALUE|KEY=VALUE`
    /// (`\n` newlines; prints `INTENT NAME = VALUE` or `INTENT NAME ! MESSAGE`) ·
    /// `intentexpect:WANT`, the last one's value: TEXT exactly (`=TEXT` if
    /// it starts with one of these marks), `^TEXT` its start, `~TEXT` in it,
    /// `-` none, `error:TEXT` it failed with a message starting so;
    /// `dialog:WANT`: what it said besides (Add Voice Note) ·
    /// `windowsvisible:N` (windows on screen) · `headlessexpect:yes/no` (a
    /// background launch still hiding its windows) · `reopen` (the Dock
    /// icon clicked) · `diskexists:PATH|yes/no`
    /// · `diskcontains:PATH|TEXT` · `stagedexpect:N` (temporary folders of
    /// files from Shortcuts left).
    static func intentCommand(_ name: String, _ arg: String, store: AppStore,
                              pass: (String) -> Void, fail: (String) -> Void) async {
        let unescape = { (t: String) in t.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t") }
        switch name {
        case "intent":
            let (intent, rest) = arg.split(separator: " ", maxSplits: 1).map(String.init).splitPair()
            var parameters: [String: String] = [:]
            for part in rest.split(separator: "|") {
                let (k, v) = part.split(separator: "=", maxSplits: 1).map(String.init).splitPair()
                parameters[k.trimmingCharacters(in: .whitespaces)] = unescape(v)
            }
            guard let perform = KonijnIntents.scripted else {
                print("konijn script: no intents in this app")
                return
            }
            do {
                let r = try await perform(intent, parameters)
                lastIntent = (r.value, r.dialog, nil)
                print("INTENT \(intent) = \((r.value ?? "-").debugDescription)\(r.dialog.map { " (\($0.debugDescription))" } ?? "")")
            } catch {
                let message = (error as? KonijnIntentError)?.message ?? error.localizedDescription
                lastIntent = (nil, nil, message)
                print("INTENT \(intent) ! \(message)")
            }
            // An action that shows Konijn: for a real one, macOS brings the
            // app forward (Shortcuts yields to it), which `NSApp.activate()`
            // alone can't do while another app is active (a run in CI on a
            // Mac in use). Stand in for that, as `reopen` does.
            if !store.headless, !NSApp.isActive { NSApp.activate(ignoringOtherApps: true) }
        case "intentexpect":
            guard let last = lastIntent else { return fail("no intent ran") }
            let dialog = arg.hasPrefix("dialog:")
            let want = unescape(dialog ? String(arg.dropFirst(7)) : arg)
            let got = dialog ? last.dialog : last.value
            let ok: Bool
            if want.hasPrefix("error:") {
                ok = last.error?.hasPrefix(String(want.dropFirst(6))) == true
            } else if last.error != nil {
                ok = false
            } else if want.hasPrefix("=") {
                ok = got == String(want.dropFirst())
            } else if want == "-" {
                ok = got == nil || got == ""
            } else if want.hasPrefix("^") {
                ok = got?.hasPrefix(String(want.dropFirst())) == true
            } else if want.hasPrefix("~") {
                ok = got?.contains(String(want.dropFirst())) == true
            } else {
                ok = got == want
            }
            let shown = last.error.map { "failed: \($0)" } ?? (got ?? "-")
            if ok { pass("intent \(arg)") } else { fail("want intent \(want.debugDescription)\n  got  \(shown.debugDescription)") }
        case "windowsvisible":
            var got: [NSWindow] = []
            let ok = await poll(1) {
                got = NSApp.windows.filter(\.isVisible)
                return got.count == Int(arg)
            }
            if ok { pass("\(arg) windows on screen") } else { fail("want \(arg) windows on screen\n  got  \(got.map { "\(type(of: $0)) \($0.title.debugDescription)" })") }
        case "reopen":
            // The Dock icon clicked: macOS sends the app a reopen event (to
            // itself here), then it comes forward.
            let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEReopenApplication),
                                               targetDescriptor: .currentProcess(), returnID: AEReturnID(kAutoGenerateReturnID),
                                               transactionID: AETransactionID(kAnyTransactionID))
            do { _ = try event.sendEvent(options: [.noReply], timeout: 2) } catch { print("konijn script: no reopen: \(error)") }
            _ = await poll(3) { !store.headless }
            NSApp.activate(ignoringOtherApps: true)
            await settle(store)
        case "headlessexpect":
            let want = arg == "yes"
            if store.headless == want { pass("headless \(arg)") } else { fail("want headless \(arg)\n  got  \(store.headless ? "yes" : "no")") }
        case "diskcontains":
            // PATH|TEXT: the file on disk has TEXT (`\n` newlines) somewhere.
            let (path, text) = arg.split(separator: "|", maxSplits: 1).map(String.init).splitPair()
            let want = unescape(text)
            var got = "-"
            let ok = await poll(4) {
                got = vaultURL(store, path).flatMap { try? String(contentsOf: $0, encoding: .utf8) } ?? "-"
                return got.contains(want)
            }
            if ok { pass("disk \(path) has \(text)") } else { fail("want \(want.debugDescription) in \(path)\n  got  \(got.debugDescription)") }
        case "stagedexpect":
            // N folders of files handed over from Shortcuts (their data) left behind.
            let dir = FileManager.default.temporaryDirectory
            let left = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false))) ?? [])
                .filter { $0.hasPrefix("Konijn-shortcut-") }
            if left.count == Int(arg) { pass("\(arg) staged") } else { fail("want \(arg) staged folders\n  got  \(left)") }
        case "diskexists":
            let (path, wanted) = arg.split(separator: "|", maxSplits: 1).map(String.init).splitPair()
            var there = false
            let ok = await poll(4) {
                there = vaultURL(store, path).map { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) } ?? false
                return there == (wanted != "no")
            }
            if ok { pass("disk \(path) \(wanted)") } else { fail("want \(path) on disk: \(wanted)\n  got  \(there ? "yes" : "no")") }
        default:
            print("konijn script: unknown command \(name)")
        }
    }

    /// The last `intent:`: its value, what it said, or why it failed.
    static var lastIntent: (value: String?, dialog: String?, error: String?)?

    /// `skipunless:WHAT`: why the rest of the scenario can't run here, or
    /// nil. `speech`: Konijn may transcribe on this Mac (allowed, a model
    /// installed); `nospeech`: it may not be allowed.
    static func skipReason(_ what: String) async -> String? {
        switch what {
        case "speech":
            return await VoiceTranscriber.unavailable()
        case "nospeech":
            return VoiceTranscriber.allowed ? "Konijn is allowed to use speech recognition here" : nil
        default:
            return "unknown condition \(what)"
        }
    }

    /// Today and yesterday, `YYYY-MM-DD` (local time), for `{today}` / `{yesterday}`.
    static func scriptDays() -> (today: String, yesterday: String) {
        let f = DateFormatter()
        f.calendar = Calendar(identifier: .gregorian)
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let now = Date()
        return (f.string(from: now), f.string(from: Calendar.current.date(byAdding: .day, value: -1, to: now) ?? now))
    }

    /// The pane menu `panemenushow` opened.
    static var shownMenu: (NSMenu, PaneSection)?

    /// TITLES|COLLAPSED|PINNED|INSPECTOR|TOGGLE of the key window's panes.
    static func paneState(_ store: AppStore) -> [String] {
        guard let w = store.activeWindow else { return [] }
        let sections = w.inspector.sections
        func list(_ s: [PaneSection]) -> String { s.isEmpty ? "-" : s.map(\.item.title).joined(separator: ",") }
        return [list(sections), w.inspector.selectedPage?.tabTitle ?? "-", list(sections.filter(\.item.pinned)),
                w.inspectorItem.isCollapsed ? "hidden" : "shown", w.inspectorToggleShown ? "yes" : "no"]
    }

    /// Until `check` holds, or `seconds` pass.
    static func poll(_ seconds: Double, _ check: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while true {
            if check() { return true }
            if Date() > deadline { return false }
            try? await Task.sleep(for: .milliseconds(20))
        }
    }

    /// Lets what was sent reach the core and its snapshot come back.
    static func settle(_ store: AppStore) async {
        let start = store.refreshes
        _ = await poll(0.5) { store.refreshes > start }
        try? await Task.sleep(for: .milliseconds(50))
    }

    /// The active window shows `path` (vault-relative or absolute), loaded.
    static func isShowing(_ store: AppStore, _ path: String) -> Bool {
        guard let w = store.activeWindow, let n = w.snapshot.note else { return false }
        return (n.path == path || n.absPath == path) && w.content.noteID == n.id
    }

    /// Wanted parts against what is there; empty parts aren't checked.
    /// `text` is `pattern`, each `*` in it any run of characters.
    static func globMatches(_ pattern: String, _ text: String) -> Bool {
        let pieces = pattern.components(separatedBy: "*")
        guard pieces.count > 1 else { return pattern == text }
        guard text.hasPrefix(pieces[0]), text.hasSuffix(pieces[pieces.count - 1]),
              text.count >= pieces[0].count + pieces[pieces.count - 1].count else { return false }
        var rest = text.dropFirst(pieces[0].count).dropLast(pieces[pieces.count - 1].count)
        for piece in pieces.dropFirst().dropLast() where !piece.isEmpty {
            guard let r = rest.range(of: piece) else { return false }
            rest = rest[r.upperBound...]
        }
        return true
    }

    static func matches(_ want: [String], _ got: [String]) -> Bool {
        for (i, w) in want.enumerated() where i < got.count && !w.isEmpty && w != got[i] { return false }
        return true
    }

    /// The old note bar's state from the native windows: one window is its
    /// title, more are tabs (their titles, the chosen one from 1).
    static func barState(_ store: AppStore) -> [String] {
        let windows = store.snapshot.windows
        let active = windows.firstIndex { $0.id == store.snapshot.activeWindow }.map { String($0 + 1) } ?? "-"
        if windows.count > 1 { return ["tabs", windows.map(\.title).joined(separator: ","), active] }
        guard let w = windows.first, w.note != nil else { return ["empty", "", "-"] }
        return ["title", w.title, "1"]
    }

    /// KIND|QUERY|SELECTED|ROWS|SHOWN of the switcher panel.
    static func switcherState(_ store: AppStore, rows count: Int) -> [String] {
        guard let p = store.switcher, p.isVisible else { return ["-", "", "-", "", "no"] }
        let kind = switch p.kind {
        case .notes: "notes"
        case .commands: p.prompt ? "prompt" : "commands"
        case .days: "days"
        case nil: "-"
        }
        let sel = p.table.selectedRow >= 0 ? String(p.table.selectedRow) : "-"
        let titles = p.rows.prefix(count).map(\.title).joined(separator: ",")
        return [kind, p.field.stringValue, sel, titles, p.isKeyWindow ? "yes" : "no"]
    }

    /// MODE|PLACE|ROW 0'S LINE of Search Notes (`searchexpect`).
    static func searchState(_ store: AppStore) -> [String] {
        guard let p = store.switcher, p.isVisible, p.kind == .notes else { return ["-", "-", ""] }
        let mode = p.mode.selectedSegment == 1 ? "full" : "titles"
        let place = p.place.isHidden ? "-" : p.place.selectedSegment == 1 ? (p.place.label(forSegment: 1) ?? "") : "all"
        return [mode, place, p.rows.first?.subtitle ?? ""]
    }

    /// SYMBOL|MESSAGE|BUTTONS of the key window's banner, or "-".
    static func bannerState(_ store: AppStore) -> [String] {
        guard let b = store.activeWindow?.content.banner, !b.isHidden, let shown = b.shown else { return ["-"] }
        let symbol = switch shown.symbol {
        case .warning: "warning"
        case .trash: "trash"
        case .lock: "lock"
        }
        return [symbol, shown.message, b.buttonTitles.joined(separator: ",")]
    }

    /// A path in the open vault.
    static func vaultURL(_ store: AppStore, _ path: String) -> URL? {
        guard let root = store.snapshot.vault?.root else { return nil }
        return URL(filePath: root, directoryHint: .isDirectory).appending(path: path)
    }

    /// SELECTED|OPEN|EXPANDED|SCROLL of the key window's sidebar.
    static func sidebarState(_ store: AppStore) -> [String] {
        guard let main = store.activeWindow else { return [] }
        let ov = main.sidebar.outline
        let sel = (ov.selectedRow >= 0 ? (ov.item(atRow: ov.selectedRow) as? SidebarNode)?.name : nil) ?? "-"
        let open = main.snapshot.note?.title ?? "-"
        var expanded: [String] = []
        for row in 0..<ov.numberOfRows {
            if let n = ov.item(atRow: row) as? SidebarNode, n.isFolder, ov.isItemExpanded(n) { expanded.append(n.name) }
        }
        let sv = ov.enclosingScrollView
        let y = Int(((sv?.contentView.bounds.origin.y ?? 0) + (sv?.contentInsets.top ?? 0)).rounded())
        return [sel, open, expanded.isEmpty ? "-" : expanded.joined(separator: ","), String(y)]
    }

    /// `setting:KEY=VALUE` with the keys of settings.json.
    static func settingsEdit(_ key: String, _ value: String) -> SettingsEdit? {
        let bool = value == "true"
        let text = value.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
        switch key {
        case "theme": return .theme(theme: text)
        case "text_scale": return Double(value).map { .textScale(scale: $0) }
        case "readable_line_length": return .readableLineLength(on: bool)
        case "default_view": return .defaultView(view: text)
        case "auto_pair": return .autoPair(on: bool)
        case "indent": return .indent(indent: text)
        case "new_note_location": return .newNoteLocation(location: text)
        case "attachment_location": return .attachmentLocation(location: text)
        case "attachments_folder": return .attachmentsFolder(folder: text)
        case "serif_headings": return .serifHeadings(on: bool)
        case "daily_folder": return .dailyFolder(folder: text)
        case "daily_format": return .dailyFormat(format: text)
        case "daily_template": return .dailyTemplate(template: text)
        case "agent_command":
            // `PROGRAM ARG…` (a relative program: from the working
            // directory, e.g. a fake agent in Tests/Fixtures); empty: the default.
            var words = value.split(separator: " ").map(String.init)
            if let first = words.first, !first.hasPrefix("/") { words[0] = URL(filePath: first).absoluteURL.path(percentEncoded: false) }
            return .agentCommand(command: words.isEmpty ? nil : words)
        default: return nil
        }
    }
}

extension Array where Element == String {
    func splitPair() -> (String, String) { (first ?? "", count > 1 ? self[1] : "") }
}

/// Synthesised key presses: `x`, `enter`, `cmd-z`, `shift-left`, `space`…
@MainActor
enum KeyPoster {
    static let named: [String: (UInt16, Int)] = [
        "enter": (36, 13), "tab": (48, 9), "space": (49, 32), "backspace": (51, 127), "escape": (53, 27),
        "delete": (117, NSDeleteFunctionKey), "left": (123, NSLeftArrowFunctionKey), "right": (124, NSRightArrowFunctionKey),
        "down": (125, NSDownArrowFunctionKey), "up": (126, NSUpArrowFunctionKey), "home": (115, NSHomeFunctionKey),
        "end": (119, NSEndFunctionKey), "pageup": (116, NSPageUpFunctionKey), "pagedown": (121, NSPageDownFunctionKey),
    ]
    static let letters: [Character: UInt16] = [
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14,
        "r": 15, "y": 16, "t": 17, "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23, "=": 24, "9": 25, "7": 26, "-": 27,
        "8": 28, "0": 29, "]": 30, "o": 31, "u": 32, "[": 33, "i": 34, "p": 35, "l": 37, "j": 38, "'": 39, "k": 40, ";": 41,
        "\\": 42, ",": 43, "/": 44, "n": 45, "m": 46, ".": 47, "`": 50,
    ]

    /// To the key window (a popover's or a sheet's when one is up).
    static func post(_ spec: String, window fallback: NSWindow?) {
        guard let window = NSApp.keyWindow ?? fallback else { return }
        guard let stroke = KeyStroke(parsing: spec == "-" ? "-" : spec) ?? (spec.count == 1 ? KeyStroke(key: spec) : nil) else { return }
        var flags: NSEvent.ModifierFlags = []
        if stroke.command { flags.insert(.command) }
        if stroke.option { flags.insert(.option) }
        if stroke.control { flags.insert(.control) }
        if stroke.shift { flags.insert(.shift) }
        let chars: String
        let code: UInt16
        if stroke.key == "tab", stroke.shift {
            code = 48
            chars = "\u{19}"  // backtab
        } else if let (c, u) = named[stroke.key] {
            code = c
            chars = String(UnicodeScalar(u)!)
            if u >= 0xF700 { flags.insert([.function, .numericPad]) }
        } else {
            let ch = stroke.key.first!
            code = letters[Character(ch.lowercased())] ?? 0
            chars = stroke.shift ? stroke.key.uppercased() : stroke.key
        }
        // ⇧ with ⌘ or ⌃ on a character key (⇧⌘W): AppKit's menus match such
        // a press on its key code as the keyboard layout reads it, so it
        // comes as the system makes it from the key code.
        if stroke.shift, stroke.command || stroke.control, stroke.key.count == 1, letters[Character(stroke.key)] != nil {
            var cgFlags: CGEventFlags = [.maskShift]
            if stroke.command { cgFlags.insert(.maskCommand) }
            if stroke.option { cgFlags.insert(.maskAlternate) }
            if stroke.control { cgFlags.insert(.maskControl) }
            for down in [true, false] {
                guard let cg = CGEvent(keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: down) else { continue }
                cg.flags = cgFlags
                if let e = NSEvent(cgEvent: cg) { NSApp.postEvent(e, atStart: false) }
            }
            return
        }
        let typed = (stroke.command || stroke.control) ? stroke.key : chars
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            if let e = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: window.windowNumber, context: nil, characters: typed,
                                        charactersIgnoringModifiers: stroke.key.count == 1 ? stroke.key : chars, isARepeat: false, keyCode: code) {
                NSApp.postEvent(e, atStart: false)
            }
        }
    }
}

/// Synthesised mouse clicks.
@MainActor
enum MousePoster {
    /// Down and up through the event queue, as the window server delivers
    /// them (tables track clicks in `NSWindow.sendEvent`).
    static func post(at point: NSPoint, window: NSWindow, count: Int = 1) {
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            if let e = NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count,
                                          pressure: type == .leftMouseDown ? 1 : 0) {
                NSApp.postEvent(e, atStart: false)
            }
        }
    }

    static func click(at point: NSPoint, view: NSView, count: Int = 1) {
        guard let window = view.window,
              let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: count, pressure: 0) else { return }
        // The up event waits in the queue for a text tracking loop, if any.
        NSApp.postEvent(up, atStart: false)
        view.mouseDown(with: down)
    }
}

extension EditorController {
    /// Set frontmatter property `key` to `value` (empty: remove it) as an
    /// edit from outside the text makes it, in Reading view too, without
    /// moving the view.
    func setPropertyAnywhere(_ key: String, _ value: String) {
        let text = noteText
        applyAnywhere(value.isEmpty ? removeProperty(text, key: key) : setProperty(text, key: key, value: value))
    }
}

/// A 2×2 PNG.
@MainActor
func tinyPNG() -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 2, pixelsHigh: 2, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
    return rep?.representation(using: .png, properties: [:]) ?? Data()
}

/// The first sidebar row whose name is `name` (folders or notes).
@MainActor
func sidebarRow(_ ov: NSOutlineView, _ name: String) -> Int? {
    (0..<ov.numberOfRows).first { (ov.item(atRow: $0) as? SidebarNode)?.name == name }
}
#endif
