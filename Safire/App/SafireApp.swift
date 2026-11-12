import SwiftUI
import AppKit

@Observable
final class AppModel {
    static let shared = AppModel()
    var vault: Vault?
    var workspace: Workspace?
    var showQuickSwitcher = false
    var showCommandPalette = false
    var showTemplatePicker = false
    var quickSwitcherSeed = ""
    var recentVaults: [String] = UserDefaults.standard.stringArray(forKey: "recentVaults") ?? []

    func openVault(_ url: URL) {
        vault?.saveAll()
        workspace?.saveState()
        let v = Vault(root: url)
        vault = v
        workspace = Workspace(vault: v)
        let path = url.standardizedFileURL.path
        recentVaults.removeAll { $0 == path }
        recentVaults.insert(path, at: 0)
        UserDefaults.standard.set(recentVaults, forKey: "recentVaults")
        UserDefaults.standard.set(path, forKey: "lastVault")
        NSApp.keyWindow?.title = v.name
    }

    func chooseVault() {
        let p = NSOpenPanel()
        p.canChooseDirectories = true
        p.canChooseFiles = false
        p.canCreateDirectories = true
        p.prompt = "Open as vault"
        p.message = "Choose a folder of Markdown notes"
        if p.runModal() == .OK, let u = p.url { openVault(u) }
    }

    func createVault() {
        let p = NSSavePanel()
        p.prompt = "Create vault"
        p.nameFieldStringValue = "My Vault"
        p.canCreateDirectories = true
        if p.runModal() == .OK, let u = p.url {
            try? FileManager.default.createDirectory(at: u, withIntermediateDirectories: true)
            try? "# Welcome\n\nThis is your new vault. Start writing!\n".write(to: u.appendingPathComponent("Welcome.md"), atomically: true, encoding: .utf8)
            openVault(u)
        }
    }

    func closeVault() {
        vault?.saveAll()
        workspace?.saveState()
        workspace = nil
        vault = nil
        UserDefaults.standard.removeObject(forKey: "lastVault")
    }

    // MARK: Editor helpers

    var editor: EditorController? { workspace?.activeEditor }

    func zoom(_ delta: Double) {
        let s = AppSettings.shared
        s.fontSize = min(32, max(10, s.fontSize + delta))
    }

    func insertTemplate(_ url: URL) {
        guard let e = editor, let v = vault, let t = v.text(of: url) else { return }
        let title = e.document.title
        e.insertAtSelection(Templates.apply(t, title: title))
    }

    func findInNote(_ action: NSTextFinder.Action) {
        guard let tv = editor?.textView else { return }
        let item = NSMenuItem()
        item.tag = action.rawValue
        tv.window?.makeFirstResponder(tv)
        tv.performTextFinderAction(item)
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        AppSettings.shared.applyAppearance()
        let d = UserDefaults.standard
        let app = AppModel.shared
        if let path = d.string(forKey: "SafireVault") {
            app.openVault(URL(fileURLWithPath: path))
        } else if let last = d.string(forKey: "lastVault"), FileManager.default.fileExists(atPath: last) {
            app.openVault(URL(fileURLWithPath: last))
        }
        if let open = d.string(forKey: "SafireOpen"), let v = app.vault {
            DispatchQueue.main.async { app.workspace?.open(v.root.appendingPathComponent(open)) }
        }
        Snapshotter.runIfRequested()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    func applicationWillTerminate(_ notification: Notification) {
        AppModel.shared.vault?.saveAll()
        AppModel.shared.workspace?.saveState()
    }

    func applicationDidResignActive(_ notification: Notification) {
        AppModel.shared.vault?.saveAll()
    }
}

/// Debug helper: `-SafireSnapshot /path/out.png` renders the main window to a PNG and quits.
enum Snapshotter {
    static func runIfRequested() {
        let d = UserDefaults.standard
        guard let out = d.string(forKey: "SafireSnapshot") else { return }
        let delay = d.double(forKey: "SafireSnapshotDelay") > 0 ? d.double(forKey: "SafireSnapshotDelay") : 2.5
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            if let size = d.string(forKey: "SafireWindowSize"), let w = NSApp.windows.first(where: { $0.isVisible }) {
                let parts = size.split(separator: "x").compactMap { Double($0) }
                if parts.count == 2 { w.setFrame(NSRect(x: 60, y: 60, width: parts[0], height: parts[1]), display: true) }
            }
            if let mode = d.string(forKey: "SafireMode"), let m = EditorMode(rawValue: mode) { AppModel.shared.workspace?.setMode(m) }
            if d.object(forKey: "SafireCursor") != nil, let e = AppModel.shared.editor {
                let loc = d.integer(forKey: "SafireCursor")
                e.textView?.window?.makeFirstResponder(e.textView)
                e.textView?.setSelectedRange(NSRange(location: min(loc, e.storage.length), length: 0))
            }
            if let scroll = d.string(forKey: "SafireScrollTo"), let e = AppModel.shared.editor {
                let r = e.document.nsText.range(of: scroll)
                if r.location != NSNotFound { e.reveal(range: NSRange(location: r.location, length: 0), select: d.object(forKey: "SafireCursor") == nil) }
            }
            if let cmd = d.string(forKey: "SafireCommand") { runCommand(cmd) }
            if let script = d.string(forKey: "SafireScript") { runScript(script) }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            capture(to: out)
            if !d.bool(forKey: "SafireStayOpen") { NSApp.terminate(nil) }
        }
    }

    static func runCommand(_ cmd: String) {
        let app = AppModel.shared
        for c in cmd.split(separator: ",") {
            switch c {
            case "graph": app.workspace?.openGraph()
            case "palette": app.showCommandPalette = true
            case "switcher": app.showQuickSwitcher = true
            case "foldall": app.editor?.setAllFolds(true)
            case "foldcursor": app.editor?.toggleFoldAtCursor()
            case "split": app.workspace?.splitRight()
            case "right-outline": app.workspace?.show(.outline)
            case "right-props": app.workspace?.show(.properties)
            case "right-graph": app.workspace?.show(.localGraph)
            case "right-tags": app.workspace?.show(.tags)
            case "left-search": app.workspace?.searchFor("tag:#project")
            case "suggest":
                if let e = app.editor { e.insertAtSelection("[[Fe") }
            default: break
            }
        }
    }

    /// Drives the focused editor through its real NSTextView entry points.
    /// Steps separated by "|": find:TEXT (caret after TEXT), sel:TEXT, type:TEXT, key:newline|tab|backtab|backspace|left|right|up|down,
    /// cmd:NAME (see runCommand), dump:PATH (writes the note text).
    static func runScript(_ script: String) {
        guard let e = AppModel.shared.editor, let tv = e.textView else { return }
        tv.window?.makeFirstResponder(tv)
        for step in script.components(separatedBy: "|") {
            let parts = step.split(separator: ":", maxSplits: 1).map(String.init)
            let op = parts[0], arg = parts.count > 1 ? parts[1] : ""
            let ns = e.document.nsText
            switch op {
            case "find":
                let r = ns.range(of: arg)
                if r.location != NSNotFound { tv.setSelectedRange(NSRange(location: r.max, length: 0)) }
            case "at":
                let r = ns.range(of: arg)
                if r.location != NSNotFound { tv.setSelectedRange(NSRange(location: r.location, length: 0)) }
            case "sel":
                let r = ns.range(of: arg)
                if r.location != NSNotFound { tv.setSelectedRange(r) }
            case "type":
                let t0 = CFAbsoluteTimeGetCurrent()
                for ch in arg {
                    tv.insertText(String(ch), replacementRange: NSRange(location: NSNotFound, length: 0))
                    // include layout/display work in the measurement
                    e.layoutManager.ensureLayout(forCharacterRange: NSRange(location: tv.selectedRange().location, length: 0))
                    tv.displayIfNeeded()
                }
                let dt = (CFAbsoluteTimeGetCurrent() - t0) * 1000 / Double(max(1, arg.count))
                FileHandle.standardError.write("SAFIRE-TIMING type avg \(String(format: "%.2f", dt)) ms/char over \(arg.count) chars, doc \(e.storage.length) chars\n".data(using: .utf8)!)
            case "key":
                switch arg {
                case "newline": tv.insertNewline(nil)
                case "tab": tv.insertTab(nil)
                case "backtab": tv.insertBacktab(nil)
                case "backspace": tv.deleteBackward(nil)
                case "left": tv.moveLeft(nil)
                case "right": tv.moveRight(nil)
                case "up": tv.moveUp(nil)
                case "down": tv.moveDown(nil)
                case "enter-suggest": _ = e.suggestions.accept()
                default: break
                }
            case "cmd":
                runCommand(arg)
            case "dump":
                try? e.document.text.write(toFile: arg, atomically: true, encoding: .utf8)
            default: break
            }
        }
    }

    /// Captures a window exactly as composited by the window server (works even when it is covered).
    private static func screencapture(_ windowNumber: Int, _ path: String) -> Bool {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        p.arguments = ["-x", "-o", "-l", "\(windowNumber)", path]
        do { try p.run(); p.waitUntilExit() } catch { return false }
        return p.terminationStatus == 0 && FileManager.default.fileExists(atPath: path)
    }

    static func capture(to path: String) {
        guard let w = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil }), let frameView = w.contentView?.superview ?? w.contentView else { return }
        try? FileManager.default.removeItem(atPath: path)
        if screencapture(w.windowNumber, path) {
            for (i, child) in (w.childWindows ?? []).enumerated() where child.isVisible {
                _ = screencapture(child.windowNumber, path.replacingOccurrences(of: ".png", with: "-child\(i).png"))
            }
            return
        }
        let bounds = frameView.bounds
        guard let rep = frameView.bitmapImageRepForCachingDisplay(in: bounds) else { return }
        frameView.cacheDisplay(in: bounds, to: rep)
        // overlay child windows (suggestion popups)
        if let data = rep.representation(using: .png, properties: [:]) {
            try? data.write(to: URL(fileURLWithPath: path))
        }
        for (i, child) in (w.childWindows ?? []).enumerated() {
            child.contentView?.layoutSubtreeIfNeeded()
            child.display()
            guard let cv = child.contentView, let r = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) else { continue }
            cv.cacheDisplay(in: cv.bounds, to: r)
            if let data = r.representation(using: .png, properties: [:]) {
                try? data.write(to: URL(fileURLWithPath: path.replacingOccurrences(of: ".png", with: "-child\(i).png")))
            }
        }
    }
}

@main
struct SafireApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @State private var app = AppModel.shared
    @State private var settings = AppSettings.shared

    var body: some Scene {
        Window("Safire", id: "main") {
            ContentView()
                .environment(app)
                .environment(settings)
                .frame(minWidth: 720, minHeight: 420)
        }
        .defaultSize(width: 1280, height: 820)
        .commands { SafireCommands(app: app) }

        Settings {
            SettingsView()
                .environment(app)
                .environment(settings)
        }
    }
}

struct SafireCommands: Commands {
    let app: AppModel

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Note") { app.workspace?.createNote() }.keyboardShortcut("n")
            Button("New Note in New Tab") { app.workspace?.createNote(newTab: true) }.keyboardShortcut("n", modifiers: [.command, .shift])
            Button("New Tab") { app.workspace?.newTab() }.keyboardShortcut("t")
            Button("Open Today's Daily Note") { app.workspace?.openDailyNote() }.keyboardShortcut("d", modifiers: [.command, .option])
            Divider()
            Button("Open Vault…") { app.chooseVault() }.keyboardShortcut("o", modifiers: [.command, .shift])
            Button("Create Vault…") { app.createVault() }
            Button("Close Vault") { app.closeVault() }.disabled(app.vault == nil)
            Divider()
            Button("Close Tab") { app.workspace?.closeActiveTab() }.keyboardShortcut("w")
            Button("Reopen Closed Tab") { app.workspace?.reopenClosedTab() }.keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Save") { app.editor?.document.save() }.keyboardShortcut("s")
        }
        CommandGroup(replacing: .textEditing) {
            Button("Find…") { app.findInNote(.showFindInterface) }.keyboardShortcut("f")
            Button("Find and Replace…") { app.findInNote(.showReplaceInterface) }.keyboardShortcut("f", modifiers: [.command, .option])
            Button("Find Next") { app.findInNote(.nextMatch) }.keyboardShortcut("g")
            Button("Find Previous") { app.findInNote(.previousMatch) }.keyboardShortcut("g", modifiers: [.command, .shift])
            Divider()
            Button("Search in Vault") { app.workspace?.searchFor(app.editor.map { e in e.document.nsText.substring(with: e.selection) } ?? "") }
                .keyboardShortcut("f", modifiers: [.command, .shift])
            Divider()
            Button("Move Line Up") { app.editor?.moveLines(up: true) }.keyboardShortcut(.upArrow, modifiers: [.command, .control])
            Button("Move Line Down") { app.editor?.moveLines(up: false) }.keyboardShortcut(.downArrow, modifiers: [.command, .control])
            Button("Duplicate Line") { app.editor?.duplicateLines() }.keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Delete Line") { app.editor?.deleteLines() }.keyboardShortcut("k", modifiers: [.command, .shift])
        }
        CommandMenu("Format") {
            Button("Bold") { app.editor?.toggleWrap("**") }.keyboardShortcut("b")
            Button("Italic") { app.editor?.toggleWrap("*") }.keyboardShortcut("i")
            Button("Strikethrough") { app.editor?.toggleWrap("~~") }.keyboardShortcut("x", modifiers: [.command, .shift])
            Button("Highlight") { app.editor?.toggleWrap("==") }.keyboardShortcut("h", modifiers: [.command, .shift])
            Button("Inline Code") { app.editor?.toggleWrap("`") }.keyboardShortcut("c", modifiers: [.command, .shift])
            Button("Inline Math") { app.editor?.toggleWrap("$") }.keyboardShortcut("m", modifiers: [.command, .shift])
            Button("Toggle Comment") { app.editor?.toggleComment() }.keyboardShortcut("/")
            Divider()
            Button("Insert Markdown Link") { app.editor?.insertMarkdownLink() }.keyboardShortcut("k")
            Button("Insert Internal Link") { app.editor?.insertWikiLink() }.keyboardShortcut("l", modifiers: [.command, .shift])
            Divider()
            ForEach(1...6, id: \.self) { lvl in
                Button("Heading \(lvl)") { app.editor?.setHeading(lvl) }.keyboardShortcut(KeyEquivalent(Character("\(lvl)")), modifiers: [.command, .option])
            }
            Button("Body Text") { app.editor?.setHeading(0) }.keyboardShortcut("0", modifiers: [.command, .option])
            Divider()
            Button("Bullet List") { app.editor?.toggleList(.bullet) }.keyboardShortcut("8", modifiers: [.command, .shift])
            Button("Numbered List") { app.editor?.toggleList(.ordered) }.keyboardShortcut("7", modifiers: [.command, .shift])
            Button("Toggle Checklist") { app.editor?.toggleChecklist() }.keyboardShortcut("l")
            Button("Toggle Checkbox") { app.editor?.toggleChecklist() }.keyboardShortcut(.return, modifiers: [.command])
            Button("Quote") { app.editor?.toggleQuote() }.keyboardShortcut("'", modifiers: [.command, .shift])
            Divider()
            Button("Insert Table") { app.editor?.insertTable() }.keyboardShortcut("t", modifiers: [.command, .option])
            Button("Insert Callout") { app.editor?.insertCallout() }.keyboardShortcut("c", modifiers: [.command, .option])
            Button("Insert Code Block") { app.editor?.insertCodeBlock() }.keyboardShortcut("k", modifiers: [.command, .option])
            Button("Insert Math Block") { app.editor?.insertMathBlock() }
            Button("Insert Horizontal Rule") { app.editor?.insertHorizontalRule() }
            Button("Insert Footnote") { app.editor?.insertFootnote() }
            Button("Insert Template…") { app.showTemplatePicker = true }
            Button("Insert Current Date") { app.editor?.insertDate(format: AppSettings.shared.templateDateFormat) }
            Button("Insert Current Time") { app.editor?.insertDate(format: AppSettings.shared.templateTimeFormat) }
            Button("Add File Property") { app.editor?.addProperty() }.keyboardShortcut(";")
            Divider()
            Button("Toggle Fold") { app.editor?.toggleFoldAtCursor() }.keyboardShortcut("[", modifiers: [.command, .option])
            Button("Fold All") { app.editor?.setAllFolds(true) }.keyboardShortcut("[", modifiers: [.command, .option, .control])
            Button("Unfold All") { app.editor?.setAllFolds(false) }.keyboardShortcut("]", modifiers: [.command, .option, .control])
        }
        CommandGroup(after: .toolbar) {
            Button("Toggle Reading View") { app.workspace?.toggleReading() }.keyboardShortcut("e")
            Button("Toggle Live Preview / Source Mode") { app.workspace?.toggleSourceMode() }.keyboardShortcut("e", modifiers: [.command, .shift])
            Divider()
            Button("Quick Switcher") { app.showQuickSwitcher.toggle() }.keyboardShortcut("o")
            Button("Command Palette") { app.showCommandPalette.toggle() }.keyboardShortcut("p")
            Button("Graph View") { app.workspace?.openGraph() }.keyboardShortcut("g", modifiers: [.command, .shift])
            Divider()
            Button("Toggle Right Sidebar") { app.workspace?.rightVisible.toggle() }.keyboardShortcut("s", modifiers: [.command, .control, .shift])
            Button("Split Right") { app.workspace?.splitRight() }.keyboardShortcut("\\")
            Divider()
            Button("Navigate Back") { app.workspace?.goBack() }.keyboardShortcut(.leftArrow, modifiers: [.command, .option])
            Button("Navigate Forward") { app.workspace?.goForward() }.keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Next Tab") { app.workspace?.cycleTab(1) }.keyboardShortcut(.tab, modifiers: [.control])
            Button("Previous Tab") { app.workspace?.cycleTab(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift])
            ForEach(1...8, id: \.self) { i in
                Button("Go to Tab \(i)") { app.workspace?.selectTab(index: i - 1) }.keyboardShortcut(KeyEquivalent(Character("\(i)")))
            }
            Button("Go to Last Tab") { app.workspace?.selectTab(index: -1) }.keyboardShortcut("9")
            Divider()
            Button("Zoom In") { app.zoom(1) }.keyboardShortcut("=")
            Button("Zoom Out") { app.zoom(-1) }.keyboardShortcut("-")
            Button("Actual Size") { AppSettings.shared.fontSize = 16 }.keyboardShortcut("0")
        }
    }
}
