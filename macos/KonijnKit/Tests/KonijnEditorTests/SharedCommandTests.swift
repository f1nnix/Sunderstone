import Foundation
import Testing
@testable import KonijnEditor

// The editor commands both platforms share (EditorCommands), Bulleted
// List, and link completion's query and accept.

@Test func editorCommandIDsAreUniqueAndKeepTheirShortcuts() {
    let ids = EditorCommands.all.map(\.id)
    #expect(Set(ids).count == ids.count)
    #expect(EditorCommands.command("format.bold")?.defaults == ["cmd-b"])
    #expect(EditorCommands.command("format.toggle-task")?.defaults == ["cmd-l", "cmd-enter"])
    #expect(EditorCommands.command("format.heading-3")?.action == "setHeading3:")
    let tableOnly = EditorCommands.table.filter { !$0.inTable }
    #expect(tableOnly.isEmpty)
}

@Test func editorCommandsMakeTheirEdits() {
    let bold = EditorCommands.command("format.bold")!
    #expect(run("a «word» b", options: opts, bold.make) == "a **«word»** b")
    let h2 = EditorCommands.command("format.heading-2")!
    #expect(run("Title|", options: opts, h2.make) == "## Title|")
}

@Test func bulletedListTogglesLines() {
    #expect(run("one|", options: opts) { m, _ in m.toggleList() } == "- one|")
    #expect(run("- one|", options: opts) { m, _ in m.toggleList() } == "one|")
    #expect(run("- [ ] task|", options: opts) { m, _ in m.toggleList() } == "task|")
    #expect(run("|", options: opts) { m, _ in m.toggleList() } == "- |")
    // Lines that aren't all items become items; blank lines between stay.
    #expect(run("«a\n\n- b»", options: opts) { m, _ in m.toggleList() } == "- «a\n\n- b»")
    #expect(run("«- a\n\n- b»", options: opts) { m, _ in m.toggleList() } == "«a\n\nb»")
    #expect(run("# Head|", options: opts) { m, _ in m.toggleList() } == "# Head|")
}

@Test func linkQueryIsTheTextAfterOpenBrackets() {
    func query(_ s: String) -> String? {
        let (text, sel) = marked(s, caret: "‸")
        return TextModel(text, selection: sel).linkQuery?.text
    }
    #expect(query("See [[De‸") == "De")
    #expect(query("See [[‸]]") == "")
    #expect(query("See [[Demo]] ‸") == nil)
    #expect(query("See [[Demo|al‸") == nil)
    #expect(query("See [[Demo#He‸") == nil)
    #expect(query("[[a\nb‸") == nil)
}

@Test func acceptingALinkKeepsAliasAndBrackets() {
    func accept(_ s: String, _ name: String) -> String {
        run(s, options: opts, caret: "‸") { m, _ in m.acceptLink(name, start: m.linkQuery!.start) }
    }
    #expect(accept("See [[de‸", "Demo") == "See [[Demo]]‸")
    #expect(accept("See [[de‸]]", "Demo") == "See [[Demo]]‸")
    #expect(accept("See [[‸|y]]", "Demo") == "See [[Demo‸|y]]")
    #expect(accept("See [[x‸#Head]]", "Demo") == "See [[Demo‸#Head]]")
}
