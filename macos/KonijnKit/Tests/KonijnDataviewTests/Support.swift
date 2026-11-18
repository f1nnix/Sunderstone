import Foundation
import Testing
@testable import KonijnDataview

/// A vault in a temporary folder with these files.
func makeVault(_ name: String, _ files: [(String, String)]) -> URL {
    let root = FileManager.default.temporaryDirectory.appending(path: "konijn-dataview-\(name)-\(getpid())", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: root)
    for (path, text) in files {
        let url = root.appending(path: path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
    }
    try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

func removeVault(_ root: URL) {
    try? FileManager.default.removeItem(at: root)
}

/// Run a block with the Rust tests' limits (1 s running, 3 s waiting).
func js(_ root: URL, _ note: String, _ source: String, limits: Dataview.Limits = .testing) async -> Dataview.Output {
    await Dataview.run(vault: root, note: note, language: .js, source: source, limits: limits)
}

func query(_ root: URL, _ note: String, _ source: String) async -> Dataview.Output {
    await Dataview.run(vault: root, note: note, language: .query, source: source, limits: .testing)
}

/// The Markdown of every part of a rich text, joined (a `line` part on a new line).
func md(_ r: Dataview.Rich) -> String {
    r.markdown
}

func paragraphs(_ out: Dataview.Output) -> [String] {
    out.nodes.map { n in
        switch n {
        case .paragraph(let text), .header(_, let text): md(text)
        case .error(let message): "ERROR \(message)"
        default: "\(n)"
        }
    }
}

/// The sample vault of src/dataview/tests.rs.
func sample(_ name: String) -> URL {
    makeVault(name, [
        ("daily/2026-11-14/2026-11-14.md", "# Day\n\n```dataviewjs\nawait dv.view(\"scripts/views/day-blocks\")\n```\n"),
        ("daily/2026-11-14/Call the bank.md", "---\ntags:\n  - money\n  - job/contoso\n---\n\n- [ ] Call [[Bank]] ⏳ 2026-11-14 ^k3x9qa\n- [x] Pay rent ✅ 2026-11-13\n  - [ ] Sub task\n\nmood:: fine\n"),
        ("daily/2026-11-14/Notes.md", "---\ntags:\n---\n\n## Idea\nSome **text** with #idea and [[Call the bank]].\nRating:: 9\n"),
        ("reading/Book.md", "---\nadded: 2026-10-15\nread: false\n---\n# Book\n"),
        ("reading/Old.md", "---\nadded: 2026-09-01\nread: true\n---\n"),
        ("Project.md", "---\nactive: true\n---\n"),
        ("Bank.md", ""),
        ("scripts/bad.js", "const a = 1;\nnull.x;\n"),
        ("scripts/views/day-blocks.js", "const cur = dv.current().file;\nconst pages = dv.pages(`\"${cur.folder}\"`).where(p => p.file.path !== cur.path).sort(p => p.file.name, 'asc');\nconst rows = [];\nfor (const p of pages) {\n  const t = await dv.app.vault.cachedRead(dv.app.vault.getAbstractFileByPath(p.file.path));\n  rows.push([`[[${p.file.path}|${p.file.name}]]` + `<span class=\"day-preview\">${t.split('\\n').filter(Boolean).length} lines</span>`, [...p.file.tags].join(' ')]);\n}\nif (rows.length) dv.table(['Блок', 'Теги'], rows);\n"),
    ])
}

/// `15 Oct` this year, `15 Oct 2026` in another (runtime.js `formatDate`).
func shortDate(_ day: Int, _ month: String, _ year: Int) -> String {
    let now = Calendar.current.component(.year, from: Date())
    return now == year ? "\(day) \(month)" : "\(day) \(month) \(year)"
}

/// How much longer waits may take: on the iOS simulator JavaScriptCore's
/// watchdog fires seconds after a time limit, not tenths, and code stuck
/// until then slows the tests running beside it.
#if os(iOS)
let timeScale: Double = 4
#else
let timeScale: Double = 1
#endif
