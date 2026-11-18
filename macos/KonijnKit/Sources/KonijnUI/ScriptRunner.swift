#if os(macOS)
// `--script "cmd;cmd;…"`: drive the app for tests and screenshots. Scripted
// runs are ephemeral: they never save settings, state or shortcuts, and
// never touch Reminders or Calendar.
//
// Commands: wait:MS · run:COMMAND-ID · open:PATH · caret:N · select:A-B ·
// type:TEXT · key:SELECTOR (an NSResponder action, e.g. insertNewline:) ·
// keys:KEY KEY… (real key events) · undo · redo ·
// state (prints the note, selection and text) · png:PATH · quit
//
// Scenarios (`--script-file FILE`, one command per line, `#` comments):
// `name:NAME` · `text:TEXT` (sets the note; `\n` newlines, `|` caret,
// `«…»` selection) · `expect:TEXT` (prints PASS/FAIL against the note).

import AppKit
import KonijnEditor
import KonijnCore

@MainActor
enum ScriptRunner {
    static func run(_ script: String, main: MainWindowController) {
        var commands = script.split(separator: ";").map { String($0).trimmingCharacters(in: .whitespaces) }
        if script.hasPrefix("@"), let file = try? String(contentsOfFile: String(script.dropFirst()), encoding: .utf8) {
            commands = file.split(separator: "\n").map { String($0) }.filter { !$0.hasPrefix("#") && !$0.trimmingCharacters(in: .whitespaces).isEmpty }
        }
        var scenario = ""
        var passed = 0, failed = 0
        // Launched from a shell, the app isn't active, so menu actions find
        // no key window; scripted runs take focus.
        NSApp.activate(ignoringOtherApps: true)
        main.window?.makeKeyAndOrderFront(nil)
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(700))
            for c in commands {
                let (name, arg) = c.split(separator: ":", maxSplits: 1).map(String.init).splitPair()
                let tv = main.editor.textView!
                if ProcessInfo.processInfo.environment["KONIJN_SCRIPT_TRACE"] != nil { FileHandle.standardError.write(Data("> \(c)\n".utf8)) }
                switch name {
                case "wait": try? await Task.sleep(for: .milliseconds(Int(arg) ?? 100))
                case "run": CommandRegistry.shared.run(arg, source: .api)
                case "open":
                    let url = arg.hasPrefix("/") ? URL(filePath: arg) : (main.vault?.root.appending(path: arg) ?? URL(filePath: arg))
                    main.open(url)
                case "defaults":
                    // Default settings for this run (nothing is saved: ephemeral).
                    var d = Settings()
                    d.vault = AppServices.shared.settings.vault
                    AppServices.shared.settings = d
                case "setting":
                    // One setting for this run (nothing is saved): `setting:planner_reminders=true`,
                    // the key as in settings.json, the value as JSON.
                    let kv = arg.split(separator: "=", maxSplits: 1).map(String.init)
                    if kv.count == 2,
                       let data = try? JSONEncoder().encode(AppServices.shared.settings),
                       var dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                       let value = try? JSONSerialization.jsonObject(with: Data(kv[1].utf8), options: .fragmentsAllowed) {
                        dict[kv[0]] = value
                        if let changed = try? JSONSerialization.data(withJSONObject: dict),
                           let settings = try? JSONDecoder().decode(KonijnCore.Settings.self, from: changed) {
                            AppServices.shared.settings = settings
                        }
                    }
                case "plannerselect":
                    // Select the Days row titled ARG and give the lists the keyboard.
                    if let planner = PlannerController.of(main),
                       let key = planner.snapshot.days.rows.first(where: { $0.task?.title == arg || $0.reminder?.title == arg })?.key {
                        planner.userSelected(PlannerSelection(column: .days, key: key))
                        planner.focusLists()
                    } else {
                        print("NO PLANNER ROW \(arg)")
                    }
                case "plannerdump":
                    // The Days column in short, the selection marked with ">", done with "x".
                    if let planner = PlannerController.of(main) {
                        let sel = planner.selection?.key
                        let lines = planner.snapshot.days.rows.compactMap { row -> String? in
                            let mark = row.key != nil && row.key == sel ? ">" : " "
                            switch row {
                            case .dayHeader(let t, _, _): return "= \(t)"
                            case .task(let t): return "\(mark)- [\(t.isOpen ? " " : "x")] \(t.title)"
                            case .reminder(let r):
                                return "\(mark)* (\(r.isOpen ? " " : "x")) \(r.title) [\(r.list?.title ?? "?")] \(r.details.map(\.text).joined(separator: " "))"
                            case .event(let e): return "  @ \(e.title)"
                            default: return nil
                            }
                        }
                        print("PLANNER \(arg)\n" + lines.prefix(Int(arg) ?? 30).joined(separator: "\n"))
                    }
                case "caret": tv.setSelectedRange(NSRange(location: Int(arg) ?? 0, length: 0))
                case "tablescroll":
                    // `tablescroll:DX`: scroll the wide table at the caret sideways.
                    let offset = tv.scrollTable(at: tv.selectedRange().location, by: CGFloat(Double(arg) ?? 0))
                    print("TABLE offset \(offset.map { "\(Int($0))" } ?? "none")")
                case "tableoffset":
                    // `tableoffset`: print the scroll of the wide table at the caret.
                    print("TABLE offset \(tv.scrollTable(at: tv.selectedRange().location, by: 0).map { "\(Int($0))" } ?? "none")")
                case "swipe":
                    // `swipe:DX`: a sideways trackpad scroll of DX points over the
                    // middle of the caret's line, through the text view's scrollWheel.
                    let top = NSScreen.screens.first?.frame.maxY ?? 0
                    if let window = tv.window, let lm = tv.layoutManager,
                       let cg = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: Int32(Double(arg) ?? 0), wheel3: 0) {
                        // Over the middle of the text column, on the caret's line.
                        let line = lm.lineFragmentRect(forGlyphAt: lm.glyphIndexForCharacter(at: tv.selectedRange().location), effectiveRange: nil)
                        let inView = NSPoint(x: tv.visibleRect.midX, y: line.midY + tv.textContainerOrigin.y)
                        let onScreen = window.convertPoint(toScreen: tv.convert(inView, to: nil))
                        cg.location = CGPoint(x: onScreen.x, y: top - onScreen.y)
                        cg.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
                        for field in [91, 92] { if let f = CGEventField(rawValue: UInt32(field)) { cg.setIntegerValueField(f, value: Int64(window.windowNumber)) } }
                        if let e = NSEvent(cgEvent: cg) { tv.scrollWheel(with: e) }
                    }
                case "tableexpect":
                    // `tableexpect:0`, `tableexpect:>0` or `tableexpect:none`: the
                    // sideways scroll of the table at the caret (none: not a wide table).
                    let got = tv.scrollTable(at: tv.selectedRange().location, by: 0)
                    let ok: Bool = switch arg {
                    case "none": got == nil
                    case ">0": (got ?? 0) > 0
                    default: got.map { abs($0 - CGFloat(Double(arg) ?? -1)) < 1 } ?? false
                    }
                    if ok { passed += 1; print("PASS \(scenario) (table \(arg))") } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want table offset \(arg)\n  got  \(got.map { "\(Int($0))" } ?? "none")")
                    }
                case "select":
                    let p = arg.split(separator: "-").compactMap { Int($0) }
                    if p.count == 2 { tv.setSelectedRange(NSRange(location: min(p[0], p[1]), length: abs(p[1] - p[0]))) }
                case "type": tv.insertText(arg, replacementRange: NSRange(location: NSNotFound, length: 0))
                case "key": tv.doCommand(by: NSSelectorFromString(arg))
                case "keys":
                    // Real key events through the event queue, one run loop
                    // turn each (undo groups by event, as with a keyboard).
                    for k in arg.split(separator: " ", omittingEmptySubsequences: true) {
                        KeyPoster.post(String(k), window: main.window!)
                        try? await Task.sleep(for: .milliseconds(40))
                    }
                case "keysnow":
                    // All at once: for UI with its own event loop (the
                    // completion list), which the script can't wait inside.
                    for k in arg.split(separator: " ", omittingEmptySubsequences: true) {
                        KeyPoster.post(String(k), window: main.window!)
                    }
                    try? await Task.sleep(for: .milliseconds(Int(ProcessInfo.processInfo.environment["KONIJN_KEYSNOW_WAIT"] ?? "600") ?? 600))
                case "state":
                    print("STATE note=\(main.editor.url?.lastPathComponent ?? "-") dirty=\(main.editor.isDirty) sel=\(tv.selectedRange())")
                    print("TEXT \(main.editor.noteText.debugDescription)")
                case "png":
                    if let view = main.window?.contentView, let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) {
                        view.cacheDisplay(in: view.bounds, to: rep)
                        try? rep.representation(using: .png, properties: [:])?.write(to: URL(filePath: arg))
                    }
                case "mark":
                    // IME composition: marked text, then what it looks like.
                    tv.setMarkedText(arg, selectedRange: NSRange(location: (arg as NSString).length, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
                    let m = tv.markedRange()
                    let attrs = m.length > 0 ? tv.textStorage!.attributes(at: m.location, effectiveRange: nil) : [:]
                    let temp = m.length > 0 ? tv.layoutManager!.temporaryAttributes(atCharacterIndex: m.location, effectiveRange: nil) : [:]
                    _ = attrs
                    print("MARKED range=\(m) underlined=\(temp[.underlineStyle] != nil)")
                case "unmark":
                    tv.insertText(tv.textStorage!.attributedSubstring(from: tv.markedRange()).string, replacementRange: tv.markedRange())
                case "undo": main.editor.textView.undoManager?.undo()
                case "redo": main.editor.textView.undoManager?.redo()
                case "menu":
                    let item = NSApp.mainMenu?.item(withTitle: "Edit")?.submenu?.item(withTitle: arg)
                    print("MENU \(arg) key=\(item?.keyEquivalent.debugDescription ?? "nil") mods=\(item?.keyEquivalentModifierMask.rawValue ?? 0) action=\(item?.action.map(NSStringFromSelector) ?? "nil") target=\(String(describing: NSApp.target(forAction: item?.action ?? #selector(NSResponder.noResponder(for:)), to: nil, from: item)))")
                    print("APP active=\(NSApp.isActive) key=\(NSApp.keyWindow?.title ?? "nil") main=\(NSApp.mainWindow?.title ?? "nil") fr=\(String(describing: main.window?.firstResponder)) responds=\(main.window?.responds(to: Selector(("undo:"))) ?? false)")
                    print("UNDO canUndo=\(main.window?.undoManager?.canUndo ?? false) tv=\(main.editor.textView.undoManager?.canUndo ?? false)")
                case "sbclick", "sbdouble":
                    // A real click (or double click) on the sidebar row named ARG.
                    let ov = main.sidebar.outline
                    if let row = sidebarRow(ov, arg) {
                        let r = ov.rect(ofRow: row)
                        let p = ov.convert(NSPoint(x: r.minX + 60, y: r.midY), to: nil)
                        if let w = ov.window {
                            MousePoster.post(at: p, window: w, count: 1)
                            if name == "sbdouble" { MousePoster.post(at: p, window: w, count: 2) }
                            try? await Task.sleep(for: .milliseconds(250))
                        }
                    } else {
                        print("NO ROW \(arg)")
                    }
                case "clicktitle":
                    // A real click on the note's name in the bar.
                    let f = main.content.bar.titleField
                    if let w = f.window, !f.isHidden {
                        let p = f.convert(NSPoint(x: f.bounds.midX, y: f.bounds.midY), to: nil)
                        MousePoster.post(at: p, window: w)
                        try? await Task.sleep(for: .milliseconds(250))
                    } else {
                        print("NO TITLE")
                    }
                case "opentab":
                    // Open a note in a new tab (as ⌘↩ does).
                    let url = arg.hasPrefix("/") ? URL(filePath: arg) : (main.vault?.root.appending(path: arg) ?? URL(filePath: arg))
                    main.open(url, inNewTab: true)
                case "tab":
                    // Choose tab N (from 1), timed.
                    let start = Date()
                    main.selectTab((Int(arg) ?? 1) - 1)
                    let ms = Date().timeIntervalSince(start) * 1000
                    print("TAB \(arg) \(String(format: "%.1f", ms)) ms")
                case "clicktab":
                    // A real click on tab N (from 1).
                    let bar = main.content.bar
                    let i = (Int(arg) ?? 1) - 1
                    if bar.tabViews.indices.contains(i), let w = bar.window {
                        let t = bar.tabViews[i]
                        MousePoster.post(at: t.convert(NSPoint(x: t.bounds.midX, y: t.bounds.midY), to: nil), window: w)
                        try? await Task.sleep(for: .milliseconds(250))
                    } else {
                        print("NO TAB \(arg)")
                    }
                case "closetab":
                    main.closeTab(at: arg.isEmpty ? main.active : (Int(arg) ?? 1) - 1)
                case "barexpect":
                    // MODE(empty/title/tabs)|NAMES(a,b)|CHOSEN(from 1; none: -)
                    let bar = main.content.bar
                    let got: [String] = switch bar.content {
                    case .empty: ["empty", "", "-"]
                    case let .title(n): ["title", n, "1"]
                    case let .tabs(n, a): ["tabs", n.joined(separator: ","), a.map { String($0 + 1) } ?? "-"]
                    }
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    var ok = true
                    for (i, want) in parts.enumerated() where i < got.count && !want.isEmpty && want != got[i] { ok = false }
                    if ok { passed += 1; print("PASS \(scenario) (bar \(arg))") } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want bar \(arg)\n  got  \(got.joined(separator: "|"))")
                    }
                case "scrolly":
                    // Print the note's scroll position (top of the content under the toolbar = 0).
                    let sv = main.editor.scrollView!
                    print("SCROLLY \(arg) \(Int((sv.contentView.bounds.origin.y + sv.contentInsets.top).rounded()))")
                case "titleexpect":
                    // TEXT|EDITING(yes/no): the note's name in the bar.
                    let f = main.content.bar.titleField
                    let editing = f.currentEditor() != nil && f.window?.firstResponder === f.currentEditor()
                    let text = f.currentEditor()?.string ?? f.stringValue
                    let got = [text, editing ? "yes" : "no"]
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    var ok = true
                    for (i, want) in parts.enumerated() where i < got.count && !want.isEmpty && want != got[i] { ok = false }
                    if ok { passed += 1; print("PASS \(scenario) (title \(arg))") } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want title \(arg)\n  got  \(got.joined(separator: "|"))")
                    }
                case "sbfocus":
                    main.window?.makeFirstResponder(main.sidebar.outline)
                case "sbscroll":
                    // Scroll the sidebar to Y (points from the top).
                    if let sv = main.sidebar.outline.enclosingScrollView {
                        let y = (Double(arg) ?? 0) - sv.contentInsets.top
                        sv.contentView.scroll(to: NSPoint(x: 0, y: y))
                        sv.reflectScrolledClipView(sv.contentView)
                    }
                case "sbresize":
                    // Drag the sidebar's edge (the grip in the gap before the card) by DX points.
                    if let first = main.split.splitView.arrangedSubviews.first, let w = main.window, let dx = Double(arg) {
                        let start = main.split.splitView.convert(NSPoint(x: first.frame.maxX + 3, y: first.frame.midY), to: nil)
                        @MainActor func post(_ type: NSEvent.EventType, _ x: Double) {
                            if let e = NSEvent.mouseEvent(with: type, location: NSPoint(x: start.x + x, y: start.y), modifierFlags: [],
                                                          timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: w.windowNumber,
                                                          context: nil, eventNumber: 0, clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1) {
                                NSApp.postEvent(e, atStart: false)
                            }
                        }
                        post(.leftMouseDown, 0)
                        for i in 1...8 { post(.leftMouseDragged, dx * Double(i) / 8) }
                        post(.leftMouseUp, dx)
                        try? await Task.sleep(for: .milliseconds(300))
                    }
                case "sbwidth":
                    // The sidebar's width, ±1 pt (0 when it is collapsed).
                    let item = main.split.splitViewItems.first
                    let got = item?.isCollapsed == true ? 0 : Double(main.split.splitView.arrangedSubviews.first?.frame.width ?? -1)
                    if let want = Double(arg), abs(got - want) <= 1 { passed += 1; print("PASS \(scenario) (sidebar width \(arg))") } else {
                        failed += 1
                        print("FAIL \(scenario): sidebar width \(got), expected \(arg)")
                    }
                case "sbexpect":
                    // SELECTED|OPEN|EXPANDED,FOLDERS|SCROLL — "-" for none; parts may be left out.
                    let ov = main.sidebar.outline
                    let parts = arg.split(separator: "|", omittingEmptySubsequences: false).map(String.init)
                    let sel = (ov.selectedRow >= 0 ? (ov.item(atRow: ov.selectedRow) as? SidebarItem)?.name : nil) ?? "-"
                    let open = main.editor.url?.deletingPathExtension().lastPathComponent ?? "-"
                    var expanded: [String] = []
                    for row in 0..<ov.numberOfRows {
                        if let i = ov.item(atRow: row) as? SidebarItem, i.isFolder, ov.isItemExpanded(i) { expanded.append(i.name) }
                    }
                    let sv = ov.enclosingScrollView
                    let y = Int(((sv?.contentView.bounds.origin.y ?? 0) + (sv?.contentInsets.top ?? 0)).rounded())
                    let got = [sel, open, expanded.isEmpty ? "-" : expanded.joined(separator: ","), String(y)]
                    var ok = true
                    for (i, want) in parts.enumerated() where i < got.count && !want.isEmpty && want != got[i] { ok = false }
                    if ok { passed += 1; print("PASS \(scenario) (sidebar \(arg))") } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want sidebar \(arg)\n  got  \(got.joined(separator: "|"))")
                    }
                case "notice":
                    main.notice(arg, timeout: 30)
                case "settings":
                    // Open Settings on page N (0-based).
                    if let app = NSApp.delegate as? AppDelegate {
                        app.showSettings(nil)
                        if let n = Int(arg), let tabs = app.settingsWindow?.contentViewController as? NSTabViewController,
                           n < tabs.tabViewItems.count {
                            tabs.selectedTabViewItemIndex = n
                        }
                    }
                case "debug":
                    let w = main.window!
                    print("DEBUG toolbar items=\(w.toolbar?.items.map(\.itemIdentifier.rawValue) ?? []) visible=\(w.toolbar?.isVisible ?? false) style=\(w.toolbarStyle.rawValue)")
                    print("DEBUG insets=\(main.editor.scrollView.contentInsets) topInset=\(main.editor.textView.style.topInset)")
                case "name": scenario = arg
                case "platform": break  // `platform:mac`: not on iOS (yet); runs here
                case "text":
                    let (t, sel) = unmark(arg)
                    main.editor.loadForTest(t, selection: sel)
                case "expect":
                    let got = mark(main.editor.noteText, tv.selectedRange(), caret: arg.contains("‸") ? "‸" : "|")
                    let want = arg.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
                    if got == want {
                        passed += 1
                        print("PASS \(scenario)")
                    } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want: \(want.debugDescription)\n  got:  \(got.debugDescription)")
                    }
                case "note":
                    // The open note's file name.
                    let got = main.editor.url?.lastPathComponent ?? "-"
                    if got == arg { passed += 1; print("PASS \(scenario)") } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want note: \(arg)\n  got note:  \(got)")
                    }
                case "mode":
                    let got = main.editor.mode == .reading ? "reading" : "editing"
                    if got == arg { passed += 1; print("PASS \(scenario)") } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want mode: \(arg)\n  got mode:  \(got)")
                    }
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
                    if ok { passed += 1; print("PASS \(scenario) (\(name) \(arg))") } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want \(name): \(arg) in \(mark(main.editor.noteText, tv.selectedRange(), caret: "|").debugDescription)")
                    }
                case "rowh":
                    // The height line L takes on screen (its fragments, spaces included).
                    let p = arg.split(separator: ":")
                    let li = Int(p.first ?? "0") ?? 0, want = Double(p.last ?? "0") ?? 0
                    let got = main.editor.lineHeightOnScreen(li)
                    if abs(got - want) < 0.6 { passed += 1; print("PASS \(scenario) (line \(li) \(want))") } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want line \(li) height \(want)\n  got \(got)")
                    }
                case "click", "clickbox", "clickchevron", "clickprop":
                    // A mouse click on character N, or on line N's checkbox,
                    // callout chevron or property checkbox.
                    let target: EditorController.ClickTarget? = Int(arg).map { n in
                        switch name {
                        case "click": .character(n)
                        case "clickbox": .checkbox(line: n)
                        case "clickchevron": .chevron(line: n)
                        default: .property(line: n)
                        }
                    }
                    if let target, let p = main.editor.clickPoint(target) {
                        // Straight to the text view: an app launched from a
                        // shell isn't active, and its window would take the
                        // first click to activate itself.
                        MousePoster.click(at: tv.convert(p, to: nil), view: tv)
                        try? await Task.sleep(for: .milliseconds(200))
                    } else {
                        failed += 1
                        print("FAIL \(scenario)\n  no point for \(name) \(arg)")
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
                case "fileexpect":
                    // `fileexpect:NAME`: a file of that name is next to the open note.
                    let there = main.editor.url.map { FileManager.default.fileExists(atPath: $0.deletingLastPathComponent().appending(path: arg).path(percentEncoded: false)) } ?? false
                    if there { passed += 1; print("PASS \(scenario) (file \(arg))") } else {
                        failed += 1
                        print("FAIL \(scenario)\n  want file \(arg) next to the note")
                    }
                case "summary": print("SUMMARY \(passed) passed, \(failed) failed")
                case "quit": NSApp.terminate(nil)
                default: print("konijn script: unknown command \(name)")
                }
                try? await Task.sleep(for: .milliseconds(30))
            }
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

    static func post(_ spec: String, window: NSWindow) {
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

/// The first sidebar row whose name is `name` (folders or notes).
@MainActor
func sidebarRow(_ ov: NSOutlineView, _ name: String) -> Int? {
    (0..<ov.numberOfRows).first { (ov.item(atRow: $0) as? SidebarItem)?.name == name }
}
#endif
