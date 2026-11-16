// The output model: reading what runtime.js renders, and the helpers the
// renderer uses.

import Foundation
import Testing
import SafireMarkdown
@testable import SafireDataview

@Test func decodesEveryNodeType() {
    let json = #"""
    {"nodes":[
      {"t":"table","headers":[[{"md":"A"}]],"rows":[[[{"md":"[[x.md|x]]","quiet":true,"line":false,"extra":1}],[]]]},
      {"t":"list","items":[{"text":[{"md":"a","bold":true}],"children":[{"text":[{"md":"b"}]}]}],"ordered":true},
      {"t":"list","items":[]},
      {"t":"tasks","groups":[{"title":null,"items":[{"text":"T","status":"x","path":"n.md","line":3,"raw":"- [x] T","children":[{"text":"c","status":null}]}]},{"title":[{"md":"G"}]}]},
      {"t":"header","level":2,"text":[{"md":"H","italic":true,"strike":true,"code":true,"mark":true}]},
      {"t":"paragraph","text":[]},
      {"t":"error","message":"bad"},
      {"t":"empty","what":"task"}
    ]}
    """#
    let out = Dataview.Output.parse(json)
    #expect(out.nodes == [
        .table(headers: [[Dataview.Part(md: "A")]], rows: [[[Dataview.Part(md: "[[x.md|x]]", quiet: true)], []]]),
        .list(items: [Dataview.Item(text: [Dataview.Part(md: "a", bold: true)], children: [Dataview.Item(text: [Dataview.Part(md: "b")])])], ordered: true),
        .list(items: [], ordered: false),
        .tasks(groups: [
            Dataview.TaskGroup(title: nil, items: [
                Dataview.TaskItem(text: "T", status: "x", path: "n.md", line: 3, raw: "- [x] T", children: [Dataview.TaskItem(text: "c")]),
            ]),
            Dataview.TaskGroup(title: [Dataview.Part(md: "G")], items: []),
        ]),
        .header(level: 2, text: [Dataview.Part(md: "H", italic: true, strike: true, code: true, mark: true)]),
        .paragraph(text: []),
        .error(message: "bad"),
        .empty(what: "task"),
    ])
    #expect(Dataview.Output.parse("{}").nodes == [])
}

@Test func unreadableOutputIsAnError() {
    for json in ["", "nope", #"{"nodes":[{"t":"chart"}]}"#, #"{"nodes":[{"t":"table","rows":[]}]}"#, #"{"nodes":[{"text":[]}]}"#,
                 #"{"nodes":[{"t":"header","level":300,"text":[]}]}"#, #"{"nodes":[{"t":"tasks","groups":[{"items":[{"line":-1}]}]}]}"#] {
        let out = Dataview.Output.parse(json)
        guard out.nodes.count == 1, case .error(let message) = out.nodes[0] else {
            Issue.record("\(json): \(out)")
            continue
        }
        #expect(message.hasPrefix("Safire couldn't read what the block rendered: "), "\(message)")
    }
    let unknown = Dataview.Output.parse(#"{"nodes":[{"t":"chart"}]}"#)
    #expect(unknown == .error("Safire couldn't read what the block rendered: unknown variant `chart`, expected one of `table`, `list`, `tasks`, `header`, `paragraph`, `error`, `empty` at .nodes[0].t"))
    let missing = Dataview.Output.parse(#"{"nodes":[{"t":"table","rows":[]}]}"#)
    #expect(missing == .error("Safire couldn't read what the block rendered: missing field `headers` at .nodes[0]"))
}

@Test func visualLines() {
    let rich: Dataview.Rich = [
        Dataview.Part(md: "a\nb", bold: true), Dataview.Part(md: "c"), Dataview.Part(md: "d", quiet: true, line: true),
        Dataview.Part(md: "", line: true), Dataview.Part(md: "\n\ne\n"),
    ]
    #expect(rich.visualLines == [
        [Dataview.Part(md: "a", bold: true)],
        [Dataview.Part(md: "b", bold: true), Dataview.Part(md: "c")],
        [Dataview.Part(md: "d", quiet: true)],
        [Dataview.Part(md: "e")],
    ])
    #expect(([] as Dataview.Rich).visualLines == [])
    #expect([Dataview.Part(md: " \t"), Dataview.Part(md: "\u{3000}")].isBlank)
    #expect(![Dataview.Part(md: " x ")].isBlank)
    #expect([Dataview.Part(md: "a"), Dataview.Part(md: "b", line: true)].markdown == "a\nb")
}

@Test func languages() {
    #expect(Dataview.Language(fence: "dataviewjs") == .js)
    #expect(Dataview.Language(fence: "dataview") == .query)
    #expect(Dataview.Language(fence: "tasks") == nil)
    #expect(Dataview.Language(fence: "DataviewJS") == nil)
    #expect(Dataview.Language.js.fence == "dataviewjs")
    #expect(Dataview.TaskItem(status: "x").isChecked)
    #expect(!Dataview.TaskItem(status: " ").isChecked)
    #expect(!Dataview.TaskItem(status: nil).isChecked)
}

@Test func systemLocaleIsALanguageTag() {
    let tag = Dataview.systemLocale()
    #expect(!tag.isEmpty)
    #expect(!tag.contains("_") && !tag.contains("@"))
}

@Test func blockSourceAsTheEditorKeysIt() {
    let text = "# N\n```dataviewjs\nconst a = 1;\n\ndv.paragraph(a)\n```\n```js\nx\n```\n```dataview\n```\n```dataview\nLIST\nFROM \"x\""
    let u = Array(text.utf16)
    let doc = Markdown.parse(utf16: u)
    let found = doc.blocks.compactMap { Dataview.block($0, in: doc, units: u) }
    #expect(found.map(\.language) == [.js, .query, .query])
    #expect(found.map(\.source) == ["const a = 1;\n\ndv.paragraph(a)", "", "LIST\nFROM \"x\""])
}
