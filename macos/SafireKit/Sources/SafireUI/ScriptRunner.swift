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
import SafireEditor
import SafireCore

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
                if ProcessInfo.processInfo.environment["SAFIRE_SCRIPT_TRACE"] != nil { FileHandle.standardError.write(Data("> \(c)\n".utf8)) }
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
                case "caret": tv.setSelectedRange(NSRange(location: Int(arg) ?? 0, length: 0))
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
                    try? await Task.sleep(for: .milliseconds(Int(ProcessInfo.processInfo.environment["SAFIRE_KEYSNOW_WAIT"] ?? "600") ?? 600))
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
                    print("DEBUG insets=\(main.editor.scrollView.contentInsets) titleTop=\(main.editor.textView.style.titleTop)")
                case "name": scenario = arg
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
                        let h = prop == .null || prop == .controlCharacter && tv.textStorage!.attribute(.init("SafireHidden"), at: ci, effectiveRange: nil) != nil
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
                case "summary": print("SUMMARY \(passed) passed, \(failed) failed")
                case "quit": NSApp.terminate(nil)
                default: print("safire script: unknown command \(name)")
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

/// `a|b` / `«ab»` → text and selection (UTF-16).
func unmark(_ s: String) -> (String, NSRange) {
    let raw = s.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
    // Tables use "‸" for the caret, since "|" is their pipe.
    let caret: Character = raw.contains("‸") ? "‸" : "|"
    var out = ""
    var a: Int?, b: Int?
    for ch in raw {
        switch ch {
        case caret: a = out.utf16.count; b = a
        case "«": a = out.utf16.count
        case "»": b = out.utf16.count
        default: out.append(ch)
        }
    }
    let x = a ?? out.utf16.count, y = b ?? x
    return (out, NSRange(location: min(x, y), length: abs(y - x)))
}

/// The text with the selection marked like `unmark` reads it.
func mark(_ text: String, _ r: NSRange, caret: String) -> String {
    let ns = NSMutableString(string: text)
    if r.length == 0 {
        ns.insert(caret, at: r.location)
    } else {
        ns.insert("»", at: NSMaxRange(r))
        ns.insert("«", at: r.location)
    }
    return ns as String
}

/// Synthesised mouse clicks.
@MainActor
enum MousePoster {
    static func click(at point: NSPoint, view: NSView) {
        guard let window = view.window,
              let down = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                            windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
              let up = NSEvent.mouseEvent(with: .leftMouseUp, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                          windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 0) else { return }
        // The up event waits in the queue for a text tracking loop, if any.
        NSApp.postEvent(up, atStart: false)
        view.mouseDown(with: down)
    }
}
