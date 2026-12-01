#if os(iOS)
// Scripted runs on iOS (macos/script/ios-scenarios.sh):
//
// `--script FILE --vault FOLDER`: the scenarios of the Mac's
// macos/Tests/editor-scenarios.txt that iOS can act out (typing, Return,
// Delete, Tab, Shift-Tab) through the same UITextView a person types into,
// links resolved by the core with FOLDER open; PASS / FAIL / SKIP per
// scenario and a SUMMARY. Arrows and Escape move the caret or work the link
// list; scenarios with other Mac keys (⌘, ⌥), clicks, menus or layout
// checks are skipped, as are ones marked `platform:mac`.
//
// `--checks VAULT` then: the app on the core with VAULT open (a copy of
// Tests/PanesVault): the list, a note opened and edited (saved to disk), a
// change on disk reaching the editor, the panes and a tick in one, Quick
// Open, Today's Note, the bar under the notes, a Shortcuts capture and the
// Trash; CHECK PASS / FAIL and a CHECKS line. Then the app quits.

import SwiftUI
import UIKit
import KonijnRust
import KonijnCore
import KonijnEditor
import KonijnIntents

@MainActor
enum MobileScenarios {
    static let simpleKeys: Set<String> = ["enter", "backspace", "tab", "shift-tab", "space", "left", "right", "up", "down", "escape"]

    struct Scenario {
        var name: String
        var lines: [(String, String)]
    }

    static func parse(_ file: String) -> [Scenario] {
        var out: [Scenario] = []
        for raw in file.split(separator: "\n", omittingEmptySubsequences: true) {
            let line = String(raw)
            guard !line.hasPrefix("#"), !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            let parts = line.split(separator: ":", maxSplits: 1).map(String.init)
            let (name, arg) = (parts[0], parts.count > 1 ? parts[1] : "")
            if name == "name" {
                out.append(Scenario(name: arg, lines: []))
            } else if !out.isEmpty {
                out[out.count - 1].lines.append((name, arg))
            }
        }
        return out
    }

    /// Why iOS can't act out `s`, or nil if it can.
    static func unsupported(_ s: Scenario) -> String? {
        for (name, arg) in s.lines {
            switch name {
            case "text", "expect", "type": continue
            case "platform": if arg != "ios" { return "platform \(arg)" }
            case "keys":
                for k in arg.split(separator: " ") where !(simpleKeys.contains(String(k)) || k.count == 1) {
                    return "key \(k)"
                }
            default: return name
            }
        }
        return nil
    }

    /// The scripted run: the editor scenarios, then the app's checks.
    static func start(_ store: MobileStore) async {
        guard let path = RootView.argument("--script") else { return }
        let editor = MobileEditorController()
        if let vault = RootView.argument("--vault") {
            let root = MobileVault.path(of: URL(filePath: vault, directoryHint: .isDirectory))
            store.send(.openVault(path: root, note: nil))
            if !(await store.waitForVault(root, timeout: .seconds(15))) { print("SCRIPT the core didn't open \(root)") }
            editor.resolver = store.links
            editor.completions = { q in store.core.completeLinks(query: q, limit: 8).map(\.name) }
        }
        store.scenarioEditor = editor
        try? await Task.sleep(for: .milliseconds(800))
        let failed = await run(path: path, editor: editor)
        var checksFailed = 0
        if let vault = RootView.argument("--checks") {
            store.scenarioEditor = nil
            checksFailed = await AppChecks(store: store, root: MobileVault.path(of: URL(filePath: vault, directoryHint: .isDirectory))).run()
        }
        fflush(stdout)
        exit(failed > 0 || checksFailed > 0 ? 1 : 0)
    }

    /// The editor scenarios; how many failed.
    static func run(path: String, editor: MobileEditorController) async -> Int {
        guard let file = try? String(contentsOfFile: path, encoding: .utf8) else {
            print("SCRIPT can't read \(path)")
            exit(2)
        }
        editor.textView.becomeFirstResponder()
        try? await Task.sleep(for: .milliseconds(600))
        var passed = 0, failed = 0, skipped = 0
        for s in parse(file) {
            if let why = unsupported(s) {
                skipped += 1
                print("SKIP \(s.name) (\(why))")
                continue
            }
            for (name, arg) in s.lines {
                switch name {
                case "text":
                    let (t, sel) = unmark(arg)
                    editor.loadForTest(t, selection: sel)
                case "type":
                    type(arg, editor)
                case "keys":
                    for k in arg.split(separator: " ").map(String.init) { press(k, editor) }
                case "expect":
                    let got = mark(editor.noteText, editor.textView.selectedRange, caret: arg.contains("‸") ? "‸" : "|")
                    let want = arg.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
                    if got == want {
                        passed += 1
                        print("PASS \(s.name)")
                    } else {
                        failed += 1
                        print("FAIL \(s.name)\n  want: \(want.debugDescription)\n  got:  \(got.debugDescription)")
                    }
                default: break
                }
                await Task.yield()
            }
        }
        print("SUMMARY \(passed) passed, \(failed) failed, \(skipped) skipped")
        fflush(stdout)
        return failed
    }

    /// A key, as the keyboard sends it: the text view asks its delegate
    /// first (which is where the editor's commands take over), then inserts.
    static func press(_ key: String, _ editor: MobileEditorController) {
        switch key {
        case "enter": type("\n", editor)
        case "tab": type("\t", editor)
        case "space": type(" ", editor)
        case "backspace": deleteBackward(editor)
        case "shift-tab": editor.run("text.outdent")
        case "left", "right", "up", "down", "escape": editor.press(key)
        default: type(key, editor)
        }
    }

    static func type(_ text: String, _ editor: MobileEditorController) {
        let tv = editor.textView!
        if editor.textView(tv, shouldChangeTextIn: tv.selectedRange, replacementText: text) { tv.insertText(text) }
    }

    static func deleteBackward(_ editor: MobileEditorController) {
        let tv = editor.textView!
        var r = tv.selectedRange
        if r.length == 0 {
            guard r.location > 0 else { return }
            r = (tv.text as NSString).rangeOfComposedCharacterSequence(at: r.location - 1)
        }
        if editor.textView(tv, shouldChangeTextIn: r, replacementText: "") { tv.deleteBackward() }
    }
}

/// The app's checks on a copy of Tests/PanesVault (`--checks`).
@MainActor
final class AppChecks {
    let store: MobileStore
    let root: String
    var passed = 0
    var failed = 0

    init(store: MobileStore, root: String) {
        self.store = store
        self.root = root
    }

    func disk(_ rel: String) -> String {
        (try? String(contentsOfFile: root + "/" + rel, encoding: .utf8)) ?? ""
    }

    /// Until `done` holds (a snapshot taken each time), or `seconds` pass.
    func until(_ seconds: Double = 6, _ done: () -> Bool) async -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        while Date() < deadline {
            store.refresh()
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(50))
        }
        store.refresh()
        return done()
    }

    func check(_ name: String, _ ok: Bool, _ why: @autoclosure () -> String = "") {
        if ok {
            passed += 1
            print("CHECK PASS \(name)")
        } else {
            failed += 1
            print("CHECK FAIL \(name): \(why())")
        }
        fflush(stdout)
    }

    /// The day's note path: `YYYY-MM-DD.md` (the default format).
    static var today: String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: Date())
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// Writes `text` into `rel` as another device's sync would: coordinated.
    func coordinatedWrite(_ rel: String, _ text: String) {
        var failure: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: URL(filePath: root + "/" + rel), options: .forReplacing, error: &failure) { url in
            try? Data(text.utf8).write(to: url)
        }
    }

    func run() async -> Int {
        let editor = store.note.editor

        await store.vaults.open(.path(root), recent: false, note: "Home.md")
        check("the vault opens through the core", store.snapshot.vault?.root == root && !store.vaults.choosing,
              "vault \(store.snapshot.vault?.root ?? "none"), error \(store.vaults.error ?? "none")")
        let names = store.outline.map(\.name)
        check("the list is the core's tree", names.contains("Projects") && names.contains("Tasks") && names.contains("Home"), "\(names)")

        store.open("Tasks.md")
        var opened = await until { store.note.notePath == "Tasks.md" && editor.noteText == disk("Tasks.md") }
        check("a note opens in the editor", opened, "note \(store.note.notePath ?? "none"): \(editor.noteText.debugDescription)")

        // Typing, as the keyboard does, at the end; autosave hands it over.
        editor.focus()
        try? await Task.sleep(for: .milliseconds(300))
        editor.setSelection(.caret(editor.noteText.utf16.count), reveal: true)
        MobileScenarios.type("Water the plants", editor)
        let saved = await until(4) { disk("Tasks.md").contains("Water the plants") }
        check("typing saves the note to disk", saved, disk("Tasks.md").debugDescription)
        editor.endEditing()

        // Another device's change, coordinated as iCloud Drive writes.
        let theirs = disk("Tasks.md") + "\n- [ ] From the Mac\n"
        coordinatedWrite("Tasks.md", theirs)
        let heard = await until(6) { editor.noteText.contains("From the Mac") }
        check("a change on disk reaches the open note", heard, editor.noteText.debugDescription)

        // The vault's panes show beside every note.
        store.open("Home.md")
        opened = await until { store.note.notePath == "Home.md" }
        let titles = store.windowPanes.map(\.title)
        check("the vault's panes are listed", opened && titles.contains("Picture of the day") && titles.contains("News"), "\(titles)")
        store.showingPanes = true
        let picture = store.windowPanes.first { $0.title == "Picture of the day" }
        let section = picture.flatMap { store.section($0.id) }

        // Each pane a tab: only the chosen one shows.
        let firstID = store.windowPanes.first?.id
        check("the panes are tabs, the first chosen at first", store.shownPane?.id == firstID, "shown \(store.shownPane?.title ?? "none")")
        if let news = store.windowPanes.first(where: { $0.title == "News" }), let newsSection = store.section(news.id) {
            store.choosePane(news.id)
            let only = await until { newsSection.editor.viewIfLoaded?.window != nil && section?.editor.viewIfLoaded?.window == nil }
            check("a tab chosen shows its pane, and only it", store.shownPane?.title == "News" && only, "shown \(store.shownPane?.title ?? "none")")
        } else {
            check("a tab chosen shows its pane, and only it", false, "no News pane")
        }
        if let picture { store.choosePane(picture.id) }
        let shown = await until { section?.editor.noteText.contains("Three things today") == true }
        check("a pane's document shows in its editor", shown, section?.editor.noteText.debugDescription ?? "no section")

        // A tick in the pane's embed of Tasks: the note on disk.
        if let s = section, let at = s.editor.noteText.range(of: "- [ ] Buy milk") {
            let box = s.editor.noteText.utf16.distance(from: s.editor.noteText.utf16.startIndex, to: at.lowerBound.samePosition(in: s.editor.noteText.utf16)!) + 2
            s.editor.tapCheckbox(at: box)
            let ticked = await until { disk("Tasks.md").contains("- [x] Buy milk") }
            check("a tick in a pane edits the note it embeds", ticked, disk("Tasks.md").debugDescription)
        } else {
            check("a tick in a pane edits the note it embeds", false, "no Buy milk in the pane")
        }

        // Contents: the note's headings, a tab after the panes; a tap takes
        // the note to one.
        store.choose(.contents)
        let contentsListed = await until { store.shownTab == .contents && store.noteHeadings.map(\.title) == ["Home"] }
        check("Contents and Properties are tabs after the panes; Contents lists the note's headings",
              contentsListed && Array(store.windowTabs.suffix(2)) == [.contents, .properties],
              "tabs \(store.windowTabs), headings \(store.noteHeadings.map(\.title))")
        store.showHeading(0)
        let wentToHeading = await until { store.note.editor.textView.selectedRange.location == 6 }
        check("a heading chosen in Contents takes the note there", wentToHeading, "selection \(store.note.editor.textView.selectedRange)")
        store.showingPanes = false

        // Properties: the note's front matter, hidden in the note, set there.
        coordinatedWrite("Props.md", "---\ndone: false\n---\n# Props\n")
        _ = await until(6) { store.children(of: "").contains { $0.name == "Props" } }
        store.open("Props.md")
        let propsShown = await until { store.note.notePath == "Props.md" && store.noteProperties == [NoteProperty(key: "done", value: .bool(false))] }
        let session = store.note.editor.session
        session.layout.ensureLayout(for: session.container)
        let fenceHeight = session.layout.lineFragmentRect(forGlyphAt: 0, effectiveRange: nil).height
        check("Properties shows the note's front matter, which the note hides", propsShown && session.hiddenFrontmatterEnd != nil && fenceHeight < 0.5,
              "properties \(store.noteProperties), hides \(session.hidesFrontmatter), hidden \(Array(session.outlineView.hidden)), line 0 height \(fenceHeight)")
        if let done = store.noteProperties.first { store.setProperty(done, "true") }
        let propSet = await until(6) { disk("Props.md").contains("done: true") }
        check("a property set in Properties is saved in the note", propSet, disk("Props.md").debugDescription)
        store.open("Home.md")
        _ = await until { store.note.notePath == "Home.md" }

        // Add to Panes: the note's own pane, shown and chosen.
        store.send(.files(input: .addToPanes(path: "Quote.md")))
        let added = await until { store.showingPanes && store.shownPane?.title == "Quote" }
        check("Add to Panes shows the note's pane, chosen", added && disk(".konijn/panes/Quote.md") == "![[Quote]]\n",
              "shown \(store.shownPane?.title ?? "none"), file \(disk(".konijn/panes/Quote.md").debugDescription)")
        store.showingPanes = false

        // Quick Open is the core's switcher.
        store.run("file.open-note")
        let listed = await until { store.snapshot.switcher?.kind == .notes }
        store.send(.switcher(input: .query(query: "plan")))
        let found = await until { store.switcherRows.first?.title == "Plan" }
        store.send(.switcher(input: .confirm(newWindow: false)))
        opened = await until { store.note.notePath == "Projects/Plan.md" && store.snapshot.switcher == nil }
        check("Quick Open finds and opens a note", listed && found && opened, "rows \(store.switcherRows.map(\.title)), note \(store.note.notePath ?? "none")")

        // The list: a folder is a screen of its own, with what is in it.
        store.folderPath = [FolderRoute(path: "Projects")]
        let inside = store.children(of: "Projects").map(\.name)
        check("a folder's screen lists what is in it", inside == ["Plan"] && store.folderPath.count == 1, "\(inside)")
        store.folderPath = []

        // The list's search: in the notes' text, any case, the line marked;
        // nothing typed, the notes opened last.
        let hits = store.core.searchNotes(query: "OUTLINE", folder: nil, fullText: true, limit: 10)
        let hit = hits.first
        check("the list's search finds words in the notes' text", hit?.path == "Projects/Plan.md" && hit?.line == 2
              && hit?.snippet == "[ ] Draft the outline ^d1" && hit?.snippetMarks.first?.start == 14,
              "\(hits.map { "\($0.path):\($0.line ?? 0) \($0.snippet ?? "")" })")
        let recent = store.core.searchNotes(query: "", folder: nil, fullText: false, limit: 3).map(\.path)
        check("with nothing typed it lists the notes opened last", recent.first == "Projects/Plan.md", "\(recent)")
        let narrowed = store.core.searchNotes(query: "", folder: "Projects", fullText: false, limit: 10).map(\.path)
        check("a folder's search keeps to the folder", narrowed == ["Projects/Plan.md"], "\(narrowed)")

        // Today's Note: made (from the settings' folder and format) and opened.
        store.run("daily.today")
        let name = "\(Self.today).md"
        opened = await until { store.note.notePath?.hasSuffix(name) == true }
        let day = store.note.notePath ?? name
        check("Today’s Note makes and opens the day's note", opened && FileManager.default.fileExists(atPath: root + "/" + day),
              "note \(store.note.notePath ?? "none")")

        // The bar under the notes: the defaults in a scripted run, any
        // command added shows after them, nothing is kept; every command
        // it can hold has a symbol iOS has.
        let stored = UserDefaults.standard.stringArray(forKey: ActionBar.defaultsKey)
        let actions = store.barActions()
        let before = store.bar.shown(actions, id: \.id).map(\.id)
        store.bar.add("file.command-palette")
        let after = store.bar.shown(actions, id: \.id).map(\.id)
        store.bar.remove("file.command-palette")
        check("the bar is the user's: Today’s Note, Search, New Note, and a command added",
              before == ActionBar.defaults && after == ActionBar.defaults + ["file.command-palette"]
                  && UserDefaults.standard.stringArray(forKey: ActionBar.defaultsKey) == stored,
              "\(before) → \(after)")
        let blank = actions.filter { UIImage(systemName: $0.icon) == nil }.map(\.id)
        check("every command the bar can hold has a symbol", blank.isEmpty && actions.count > 40, "\(actions.count), no symbol: \(blank)")

        // A Shortcuts action (Add to Today), through the core's capture.
        if let host = KonijnIntents.host {
            let answer = await host.capture(.addToToday(text: "From Shortcuts", files: [], day: nil))
            let wrote = await until { disk(answer.path ?? day).contains("From Shortcuts\n") }
            check("a Shortcuts capture writes into today", answer.ok && answer.path == day && wrote, "\(answer), \(disk(day).debugDescription)")
        } else {
            check("a Shortcuts capture writes into today", false, "no intent host")
        }

        // The Trash: the vault's own (a simulator has no system Trash of its own).
        store.flush()
        store.send(.files(input: .trash(path: "Quote.md")))
        let trashed = await until {
            !FileManager.default.fileExists(atPath: root + "/Quote.md") && FileManager.default.fileExists(atPath: root + "/.trash/Quote.md")
                && !store.outline.contains { $0.name == "Quote" }
        }
        check("Move to Trash moves the note to the vault's .trash", trashed, "\(store.outline.map(\.name))")

        print("CHECKS \(passed) passed, \(failed) failed")
        fflush(stdout)
        return failed
    }
}
#endif
