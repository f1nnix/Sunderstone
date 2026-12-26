import Foundation
import SunderstoneMarkdown
import Testing

// Ported from crates/markdown/src/parse/tests.rs: whole documents (the
// highlight_line / render_tex calls of the Rust fuzz test belong to
// SunderstoneHighlight and are not repeated here).

@Test func sampleVaultParses() {
    let notes = sampleVault()
    for (path, text) in notes {
        let d = Markdown.parse(text)
        #expect(invariantViolation(text, d) == nil, "\(path)")
        #expect(d.lines.count == text.utf16.filter { $0 == 0x0A }.count + 1, "\(path)")
    }
    if let (_, t) = notes.first(where: { $0.path.hasSuffix("/Formatting.md") }) {
        let d = Markdown.parse(t)
        #expect(d.blocks.contains { $0.kind.isMath })
        #expect(d.blocks.contains { $0.kind == .comment })
        let last = d.lines.last { $0.kind != .blank }
        #expect(last?.kind == .hr)
    }
    if let (_, t) = notes.first(where: { $0.path.hasSuffix("/Welcome.md") }) {
        let d = Markdown.parse(t)
        #expect(d.blocks[0].kind == .frontmatter)
        #expect(d.blocks.contains { $0.kind == .callout(callout: "tip", fold: nil) })
        #expect(d.blocks.contains { $0.kind == .code(lang: "swift", closed: true) })
        #expect(d.lines.contains { if case .embed(_, 160, _, _) = $0.kind { true } else { false } })
        #expect(d.lines.contains { $0.kind.footnoteLabel != nil })
    }
    if let (_, t) = notes.first(where: { $0.path.hasSuffix("/Tables.md") }) {
        let d = Markdown.parse(t)
        #expect(d.blocks.filter { $0.kind.isTable }.count == 2)
    }
}

/// Small deterministic PRNG (xorshift64*), as in the Rust test.
private struct Rng {
    var state: UInt64
    mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }
    mutating func below(_ n: Int) -> Int { Int(next() % UInt64(n)) }
}

private let pieces: [String] = [
    "*", "**", "_", "__", "~", "~~", "=", "==", "`", "``", "$", "$$", "%", "%%", "[", "]", "[[", "]]", "(", ")", "!",
    "#", "^", "|", "\\", "<", ">", "-", "+", ":", ".", " ", " ", "  ", "\t", "\n", "\n", "\r", "a", "b", "word", "1",
    "x", "й", "Ж", "🎉", "é", "> ", "- ", "1. ", "```", "~~~", "---", "[!note]", "http://", "https://a.b/",
    "[ ]", "[x]", "{", "}", "/", "@", "&", "'", "\"", "<b>", "</b>", "<!--", "-->", "[^1]", "^[", "a@b.c", "..",
]

private func randomDoc(_ rng: inout Rng, _ max: Int) -> String {
    let len = rng.below(max) + 1
    var s = ""
    for _ in 0..<len { s += pieces[rng.below(pieces.count)] }
    return s
}

@Test func fuzzNoCrashes() {
    var rng = Rng(state: 0x9E37_79B9_7F4A_7C15)
    var failures = 0
    for _ in 0..<4000 {
        let t = randomDoc(&rng, 120)
        let d = Markdown.parse(t)
        if let v = invariantViolation(t, d) {
            failures += 1
            if failures <= 5 { Issue.record("\(v)") }
        }
        // Task and plain-text helpers must cope with any line too.
        for l in d.lines {
            let line = slice(t, l.range)
            _ = Tasks.parseTask(line)
            if var tl = Tasks.TaskLine(line) {
                _ = Tasks.plainText(tl.description)
                tl.setPriority(.high)
                tl.setDate(.due, LocalDate(year: 2026, month: 1, day: 1))
                tl.setBlockId("abc")
                _ = tl.complete(on: LocalDate(year: 2026, month: 1, day: 2)!)
            }
        }
        _ = parseProperties(t)
    }
    #expect(failures == 0)
    // pathological single lines
    for t in [
        String(repeating: "`", count: 5000),
        String(repeating: "*", count: 5000),
        String(repeating: "[", count: 5000),
        String(repeating: "[[", count: 3000),
        String(repeating: "*a ", count: 3000),
        String(repeating: "$a ", count: 3000),
        String(repeating: "<a ", count: 3000),
        String(repeating: "%%", count: 3001),
        String(repeating: ">", count: 400),
        String(repeating: "- ", count: 500),
        String(repeating: "\t", count: 100) + "- x",
        String(repeating: "[a](", count: 2000),
        String(repeating: "^[", count: 2000),
        String(repeating: "\n", count: 1000),
        String(repeating: "%% open\n", count: 500),
        String(repeating: "$$\n", count: 501),
    ] {
        let d = Markdown.parse(t)
        #expect(invariantViolation(t, d) == nil)
    }
}

/// The Rust `parse_timing` benchmark: ~100 KB built from the sample vault.
@Test func parseTiming() {
    var base = sampleVault().map { $0.text + "\n\n" }.joined()
    base += """
        ## Section with *emphasis*, **strong**, `code` and [[Links|aliases]]

        A paragraph with ~~strike~~, ==highlight==, $x^2$, a [link](https://example.com) and #tags/nested.
        Another line referencing [^1] and https://bare.example.org/path?q=1, with <kbd>K</kbd>. ^block-1

        - [ ] task with **bold**
          - nested _item_ with `code`
            continuation text here
        1. ordered

        > [!note] Callout title
        > Body with *text* and [[link]].

        | a | b | c |
        |---|:-:|--:|
        | **x** | y | `z` |
        | 1 | 2 | 3 |

        ```rust
        fn main() { println!("hi"); }
        ```

        $$
        \\frac{a}{b}
        $$

        %%
        comment
        %%


        """
    var text = ""
    while text.utf8.count < 100 * 1024 { text += base }
    let units = Array(text.utf16)
    let d = Markdown.parse(utf16: units)
    #expect(invariantViolation(text, d) == nil)
    var best = Double.infinity
    for _ in 0..<10 {
        let t0 = ContinuousClock.now
        let d = Markdown.parse(utf16: units)
        let dt = ContinuousClock.now - t0
        best = min(best, Double(dt.components.attoseconds) / 1e15 + Double(dt.components.seconds) * 1000)
        withExtendedLifetime(d) {}
    }
    #if DEBUG
        let build = "debug"
    #else
        let build = "release"
    #endif
    print(
        "parse: \(text.utf8.count / 1024) KB, \(d.lines.count) lines, \(d.blocks.count) blocks in \(String(format: "%.3f", best)) ms (best of 10, \(build) build)"
    )
    #if !DEBUG
        #expect(best < 50, "parse too slow: \(best) ms")
    #endif
}

/// A generated 20,000-line note parses well within the editor's per-keystroke
/// budget (generous bound so debug builds pass too).
@Test func twentyThousandLines() {
    let block = [
        "## Heading with **bold** and #tag",
        "A paragraph with *emphasis*, `code`, [[Wiki Link|alias]] and https://example.com/path.",
        "- [ ] Task ⏫ 🔁 every week ⏳ 2026-11-14 📅 2026-11-20 ^abc123",
        "  - nested item with ==highlight== and $x^2$",
        "    continuation text, Привет мир 🎉 日本語",
        "> [!note] Callout",
        "> Body with [link](https://x.y) and ~~strike~~.",
        "",
        "| a | b |",
        "|---|:-:|",
        "| **x** | `y` |",
        "",
        "```swift",
        "let x = 1 // **not bold**",
        "```",
        "Plain words without any markup at all to keep it realistic",
        "1. ordered item with [^1] footnote",
        "%%comment%% and <kbd>K</kbd> ^block-id",
        "---",
        "",
    ]
    var lines: [String] = []
    lines.reserveCapacity(20_000)
    while lines.count < 20_000 { lines.append(contentsOf: block) }
    let text = lines.joined(separator: "\n")
    let units = Array(text.utf16)
    _ = Markdown.parse(utf16: units)  // warm up
    let t0 = ContinuousClock.now
    let d = Markdown.parse(text)
    let elapsed = ContinuousClock.now - t0
    #expect(d.lines.count == 20_000)
    print("parse: 20000 lines, \(units.count / 1024) K UTF-16 units in \(elapsed)")
    #expect(elapsed < .seconds(2 * timeScale), "parse too slow: \(elapsed)")
    #expect(invariantViolation(text, d) == nil)
}
