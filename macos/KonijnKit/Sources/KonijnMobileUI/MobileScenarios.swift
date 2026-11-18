#if os(iOS)
// Editor scenarios on iOS: `--script FILE` runs the scenarios of the Mac's
// macos/Tests/editor-scenarios.txt that iOS can act out (typing, Return,
// Delete, Tab, Shift-Tab) through the same UITextView a person types into,
// prints PASS / FAIL / SKIP per scenario and a SUMMARY, and quits. Arrows
// and Escape move the caret or work the link list; scenarios with other Mac
// keys (⌘, ⌥), clicks, menus or layout checks are skipped, as are ones
// marked `platform:mac`.

import SwiftUI
import KonijnCore
import KonijnEditor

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

    static func run(path: String, editor: MobileEditorController) async {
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
        exit(failed > 0 ? 1 : 0)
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

/// A bare editor for `--script` runs.
struct ScenarioHost: UIViewControllerRepresentable {
    let path: String
    let vault: String?

    func makeUIViewController(context: Context) -> MobileEditorController {
        let editor = MobileEditorController()
        if let vault, let (_, index) = try? Vault.open(URL(filePath: vault)) {
            editor.resolver = index
            editor.completions = { index.complete($0, limit: 8) }
        }
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            await MobileScenarios.run(path: path, editor: editor)
        }
        return editor
    }

    func updateUIViewController(_ editor: MobileEditorController, context: Context) {}
}
#endif
