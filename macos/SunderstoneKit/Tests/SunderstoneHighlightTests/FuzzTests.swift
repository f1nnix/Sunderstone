import SunderstoneHighlight
import Testing

// The highlighter and TeX half of `fuzz_no_panics` in
// crates/markdown/src/parse/tests.rs: the same PRNG, seed and pieces. The
// Rust test took lines from the Markdown parser; here a document is split at
// "\n" (SunderstoneHighlight does not depend on the parser), and every token list
// is also checked for valid ranges.

/// Small deterministic PRNG (xorshift64*).
struct Rng {
    var state: UInt64

    mutating func next() -> UInt64 {
        state ^= state >> 12
        state ^= state << 25
        state ^= state >> 27
        return state &* 0x2545_F491_4F6C_DD1D
    }

    mutating func below(_ n: Int) -> Int {
        Int(next() % UInt64(n))
    }
}

let pieces = [
    "*", "**", "_", "__", "~", "~~", "=", "==", "`", "``", "$", "$$", "%", "%%", "[", "]", "[[", "]]", "(", ")", "!",
    "#", "^", "|", "\\", "<", ">", "-", "+", ":", ".", " ", " ", "  ", "\t", "\n", "\n", "\r", "a", "b", "word", "1",
    "x", "й", "Ж", "🎉", "é", "> ", "- ", "1. ", "```", "~~~", "---", "[!note]", "http://", "https://a.b/",
    "[ ]", "[x]", "{", "}", "/", "@", "&", "'", "\"", "<b>", "</b>", "<!--", "-->", "[^1]", "^[", "a@b.c", "..",
]

func randomDoc(_ rng: inout Rng, _ max: Int) -> String {
    let len = rng.below(max) + 1
    return (0..<len).map { _ in pieces[rng.below(pieces.count)] }.joined()
}

/// Lines split at LF only (`"\r\n"` is one `Character`, so split scalars).
func lines(_ doc: String) -> [String] {
    doc.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).map { String($0) }
}

@Suite struct FuzzTests {
    @Test func fuzzNoCrashes() {
        var rng = Rng(state: 0x9E37_79B9_7F4A_7C15)
        let langs = ["rust", "python", "html", "css", "yaml", "toml", "json", "sh", "md", "x"]
        for _ in 0..<4000 {
            let doc = randomDoc(&rng, 120)
            for line in lines(doc) {
                let units = Array(line.utf16)
                // As in Rust: one state per line, shared by every language.
                var st = HighlightState()
                for lang in langs {
                    let t = highlightLine(utf16: units, lang: lang, state: &st)
                    if let problem = tokenProblem(units, t) {
                        Issue.record("\(lang): \(problem) in \(line.debugDescription)")
                    }
                }
                let tex = renderTeX(line)
                if tex.unicodeScalars.contains("\n") {
                    Issue.record("newline in TeX output for \(line.debugDescription)")
                }
            }
        }
    }

    /// Every language over whole random documents, carrying state from line to
    /// line the way the editor does.
    @Test func fuzzBlocksInEveryLanguage() {
        var rng = Rng(state: 0x1234_5678_9ABC_DEF1)
        let langs = [
            "rust", "swift", "js", "ts", "python", "go", "c", "cpp", "java", "kotlin", "ruby", "php", "cs", "bash",
            "sql", "dataview", "json", "yaml", "toml", "html", "css", "scss", "md", "diff", "",
        ]
        for _ in 0..<300 {
            let doc = randomDoc(&rng, 200)
            let ls = lines(doc).map { Array($0.utf16) }
            for lang in langs {
                var st = HighlightState()
                for units in ls {
                    let t = highlightLine(utf16: units, lang: lang, state: &st)
                    if let problem = tokenProblem(units, t) {
                        Issue.record("\(lang): \(problem) in \(String(decoding: units, as: UTF16.self).debugDescription)")
                    }
                }
            }
        }
    }

    /// The pathological single lines from the Rust fuzz test.
    @Test func pathologicalLines() {
        let docs = [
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
            String(repeating: "/*", count: 3000),
            String(repeating: "\"\"\"", count: 2000),
            String(repeating: "🎉", count: 3000),
        ]
        let langs = ["rust", "swift", "js", "python", "c", "ruby", "sh", "sql", "json", "yaml", "toml", "html", "css",
                     "scss", "md", "diff", "x"]
        for doc in docs {
            for line in lines(doc) {
                let units = Array(line.utf16)
                for lang in langs {
                    var st = HighlightState()
                    let t = highlightLine(utf16: units, lang: lang, state: &st)
                    #expect(tokenProblem(units, t) == nil, "\(lang)")
                }
                _ = renderTeX(line)
            }
        }
    }
}
