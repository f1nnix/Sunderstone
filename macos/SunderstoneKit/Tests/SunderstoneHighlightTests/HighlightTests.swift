import Foundation
import SunderstoneHighlight
import Testing

// Ported from the tests in crates/markdown/src/highlight.rs, plus non-ASCII
// cases that pin down UTF-16 offsets.

/// A token as text, for readable expectations.
struct Tok: Equatable, CustomStringConvertible {
    let text: String
    let kind: TokenKind

    init(_ text: String, _ kind: TokenKind) {
        self.text = text
        self.kind = kind
    }

    var description: String { "(\(text.debugDescription), .\(kind))" }
}

/// Why `tokens` are not sorted, non-overlapping, non-empty ranges inside
/// `units` that keep surrogate pairs whole; `nil` if they are fine.
func tokenProblem(_ units: [UInt16], _ tokens: [HighlightToken]) -> String? {
    var last = 0
    for t in tokens {
        let r = t.range
        if r.lowerBound >= r.upperBound {
            return "empty token \(r)"
        }
        if r.lowerBound < last {
            return "overlap/unsorted \(r)"
        }
        if r.upperBound > units.count {
            return "\(r) past the end (\(units.count))"
        }
        for e in [r.lowerBound, r.upperBound] where e > 0 && e < units.count {
            if UTF16.isLeadSurrogate(units[e - 1]) && UTF16.isTrailSurrogate(units[e]) {
                return "\(r) splits a surrogate pair"
            }
        }
        last = r.upperBound
    }
    return nil
}

func check(_ line: String, _ tokens: [HighlightToken], sourceLocation: SourceLocation = #_sourceLocation) {
    if let problem = tokenProblem(Array(line.utf16), tokens) {
        Issue.record("\(problem) in \(line.debugDescription)", sourceLocation: sourceLocation)
    }
}

func toks(
    _ lang: String,
    _ line: String,
    _ st: inout HighlightState,
    sourceLocation: SourceLocation = #_sourceLocation
) -> [Tok] {
    let t = highlightLine(line, lang: lang, state: &st)
    check(line, t, sourceLocation: sourceLocation)
    let u = Array(line.utf16)
    return t.map { Tok(String(decoding: u[$0.range], as: UTF16.self), $0.kind) }
}

func one(_ lang: String, _ line: String, sourceLocation: SourceLocation = #_sourceLocation) -> [Tok] {
    var st = HighlightState()
    return toks(lang, line, &st, sourceLocation: sourceLocation)
}

func has(_ lang: String, _ line: String, _ text: String, _ kind: TokenKind) -> Bool {
    one(lang, line).contains(Tok(text, kind))
}

/// Tokens as (UTF-16 range, kind) pairs.
func ranges(_ lang: String, _ line: String) -> [HighlightToken] {
    var st = HighlightState()
    let t = highlightLine(line, lang: lang, state: &st)
    check(line, t)
    return t
}

func tok(_ r: Range<Int>, _ kind: TokenKind) -> HighlightToken {
    HighlightToken(range: r, kind: kind)
}

@Suite struct HighlightTests {
    @Test func rustTokens() {
        let l = ##"    pub fn render(&self) -> String { format!("# {}", self.title) } // done"##
        #expect(has("rust", l, "pub", .keyword))
        #expect(has("rust", l, "fn", .keyword))
        #expect(has("rust", l, "render", .function))
        #expect(has("rust", l, "String", .type))
        #expect(has("rust", l, "format!", .function))
        #expect(has("rust", l, "\"# {}\"", .string))
        #expect(has("rust", l, "title", .property))
        #expect(has("rust", l, "// done", .comment))
        #expect(has("rust", "#[derive(Debug, Clone)]", "#[derive(Debug, Clone)]", .attribute))
        #expect(has("rust", "let c = 'x'; fn f<'a>() {}", "'x'", .string))
        #expect(has("rust", "let c = 'x'; fn f<'a>() {}", "'a", .attribute))
        #expect(has("rust", "let x = 0xFF_u8 + 1.5e3;", "0xFF_u8", .number))
        #expect(has("rust", "let x = 0xFF_u8 + 1.5e3;", "1.5e3", .number))
        #expect(has("rust", "for i in 0..10 {}", "0", .number))
        #expect(has("rust", "Some(x) => None,", "Some", .constant))
        #expect(has("rust", "const MAX_LEN: usize = 3;", "MAX_LEN", .constant))
    }

    @Test func swiftPythonJSGo() {
        #expect(has("swift", "struct Note: Identifiable {", "Note", .type))
        #expect(has("swift", "    @State var title: String // name", "@State", .attribute))
        #expect(has("swift", "    let id = UUID()", "UUID", .type))
        #expect(has("swift", "    let x = MAX_SIZE", "MAX_SIZE", .constant))
        #expect(has("python", "def greet(name): # hi", "greet", .function))
        #expect(has("python", "def greet(name): # hi", "# hi", .comment))
        #expect(has("python", "x = None if True else 1", "None", .constant))
        #expect(has("py", "@app.route('/')", "@app", .attribute))
        #expect(has("js", "const x = `tpl ${a}` + 'b';", "`tpl ${a}`", .string))
        #expect(has("javascript", "function foo() { return null; }", "foo", .function))
        #expect(has("ts", "interface Props { a: string }", "string", .type))
        #expect(has("go", "func main() { fmt.Println(\"hi\") }", "Println", .function))
        #expect(has("go", "var x int64 = 1", "int64", .type))
    }

    @Test func otherLanguages() {
        #expect(has("c", "#include <stdio.h>", "#include", .attribute))
        #expect(has("c", "#include <stdio.h>", "<stdio.h>", .string))
        #expect(has("cpp", "std::vector<int> v; // c", "int", .type))
        #expect(has("java", "@Override public void run() {}", "@Override", .attribute))
        #expect(has("kotlin", "fun main() { val x = 1 }", "main", .function))
        #expect(has("ruby", "def hello; puts :sym; end", ":sym", .constant))
        #expect(has("php", "$name = 'x';", "$name", .property))
        #expect(has("cs", "public class Foo { }", "Foo", .type))
        #expect(has("bash", "git commit -m \"msg\" --amend # c", "git", .function))
        #expect(has("bash", "git commit -m \"msg\" --amend # c", "--amend", .attribute))
        #expect(has("sh", "echo $HOME ${PATH}", "$HOME", .property))
        #expect(has("sh", "echo a#b # real", "# real", .comment))
        #expect(!has("sh", "echo a#b # real", "#b # real", .comment))
        #expect(has("sql", "SELECT id FROM users WHERE x = 'a' -- c", "SELECT", .keyword))
        #expect(has("sql", "select count(*) from t", "count", .function))
        #expect(has("sql", "SELECT id FROM users WHERE x = 'a' -- c", "-- c", .comment))
    }

    @Test func dataFormats() {
        let j = #"{"key": "value", "n": -1.5, "ok": true}"#
        #expect(has("json", j, #""key""#, .property))
        #expect(has("json", j, #""value""#, .string))
        #expect(has("json", j, "-1.5", .number))
        #expect(has("json", j, "true", .constant))
        #expect(has("yaml", "  name: Sunderstone # app", "name", .property))
        #expect(has("yaml", "  name: Sunderstone # app", "# app", .comment))
        #expect(has("yml", "- item: 42", "42", .number))
        #expect(has("yaml", "enabled: yes", "yes", .constant))
        #expect(has("toml", "[package]", "package", .type))
        #expect(has("toml", "name = \"sunderstone\" # n", "name", .property))
        #expect(has("toml", "version = 2", "2", .number))
        #expect(has("html", #"<a href="x">link</a>"#, "a", .tag))
        #expect(has("html", #"<a href="x">link</a>"#, "href", .attribute))
        #expect(has("html", #"<a href="x">link</a>"#, "\"x\"", .string))
        #expect(has("xml", "<?xml version=\"1.0\"?>", "xml", .keyword))
        #expect(has("css", "  color: #fff; margin: 10px;", "color", .property))
        #expect(has("css", "  color: #fff; margin: 10px;", "#fff", .number))
        #expect(has("css", "  color: #fff; margin: 10px;", "10px", .number))
        #expect(has("css", ".note:hover {", ".note", .type))
        #expect(has("scss", "@media (max-width: 600px) {", "@media", .keyword))
        #expect(has("md", "# Title", "# Title", .keyword))
        #expect(has("markdown", "Use `code` and **bold** [[Link]]", "`code`", .string))
        #expect(has("markdown", "Use `code` and **bold** [[Link]]", "**bold**", .type))
        #expect(has("diff", "+added line", "+added line", .string))
        #expect(has("diff", "-removed", "-removed", .attribute))
        #expect(has("diff", "@@ -1,2 +1,3 @@ fn x", "@@ -1,2 +1,3 @@", .function))
    }

    @Test func genericFallback() {
        #expect(has("unknownlang", "x = \"s\" // c", "\"s\"", .string))
        #expect(has("", "x = 42 # c", "42", .number))
        #expect(has("", "x = 42 # c", "# c", .comment))
        #expect(has("whatever", "a // c", "// c", .comment))
    }

    @Test func multiLineState() throws {
        var st = HighlightState()
        var t = toks("rust", "let a = 1; /* start", &st)
        #expect(t.last == Tok("/* start", .comment))
        t = toks("rust", "still /* nested */ comment", &st)
        #expect(t == [Tok("still /* nested */ comment", .comment)])
        t = toks("rust", "end */ let b = 2;", &st)
        #expect(t.first == Tok("end */", .comment))
        #expect(t.contains(Tok("let", .keyword)))
        #expect(st == HighlightState())

        st = HighlightState()
        _ = toks("python", "s = \"\"\"doc", &st)
        #expect(toks("python", "middle # not a comment", &st) == [Tok("middle # not a comment", .string)])
        t = toks("python", "end\"\"\" + x", &st)
        #expect(t.first == Tok("end\"\"\"", .string))

        st = HighlightState()
        _ = toks("js", "const s = `line one", &st)
        t = toks("js", "two` + 1", &st)
        #expect(t.first == Tok("two`", .string))
        #expect(t.contains(Tok("1", .number)))

        st = HighlightState()
        _ = toks("html", "<!-- a", &st)
        #expect(toks("html", "b --> <p>", &st).first == Tok("b -->", .comment))
        st = HighlightState()
        _ = toks("html", "<div", &st)
        #expect(toks("html", "  class=\"x\">", &st).contains(Tok("class", .attribute)))

        st = HighlightState()
        _ = toks("css", "/* a", &st)
        #expect(toks("css", "b */ p {", &st).first == Tok("b */", .comment))
    }

    /// Rust's `utf8_and_garbage`: odd and partial input in every language
    /// never yields out-of-range, overlapping or pair-splitting tokens.
    @Test func utf16AndGarbage() {
        let langs = [
            "rust", "swift", "js", "ts", "python", "go", "c", "cpp", "java", "kotlin", "ruby", "php", "cs", "bash",
            "json", "yaml", "toml", "sql", "html", "css", "scss", "md", "diff", "zzz",
        ]
        let lines = [
            "let имя = \"привет\"; // комментарий 🎉",
            "'", "\"", "`", "'\\", "/*", "*/", "<!--", "<", "<a", "&", "#", "#[", "$", "${", "@", "0x", ".5", "1e", "-",
            "--", "\\", "'é'", "'🎉", "#!/bin/sh", "a:b:c", "[[", "**", "@@", "\u{FEFF}x", "x\ty\r",
        ]
        for lang in langs {
            var st = HighlightState()
            for l in lines {
                check(l, highlightLine(l, lang: lang, state: &st))
            }
        }
    }

    // MARK: - Beyond the Rust tests

    @Test func nonASCIIOffsetsAreUTF16() {
        #expect(ranges("rust", "let имя = \"привет\"; // комментарий 🎉") == [
            tok(0..<3, .keyword), tok(8..<9, .operator), tok(10..<18, .string), tok(18..<19, .punctuation),
            tok(20..<37, .comment),
        ])
        // The emoji is two code units, so everything after it shifts by two.
        #expect(ranges("js", "const s = \"🎉\"; let n = 42;") == [
            tok(0..<5, .keyword), tok(8..<9, .operator), tok(10..<14, .string), tok(14..<15, .punctuation),
            tok(16..<19, .keyword), tok(22..<23, .operator), tok(24..<26, .number), tok(26..<27, .punctuation),
        ])
        #expect(ranges("rust", "let c = 'é'; let d = '🎉';") == [
            tok(0..<3, .keyword), tok(6..<7, .operator), tok(8..<11, .string), tok(11..<12, .punctuation),
            tok(13..<16, .keyword), tok(19..<20, .operator), tok(21..<25, .string), tok(25..<26, .punctuation),
        ])
        #expect(ranges("yaml", "名前: 値 # コメント") == [
            tok(0..<2, .property), tok(2..<3, .punctuation), tok(6..<12, .comment),
        ])
        #expect(ranges("md", "# Заголовок") == [tok(0..<11, .keyword)])
        #expect(ranges("html", "<p title=\"ü\">ñ &amp; ö</p>") == [
            tok(0..<1, .punctuation), tok(1..<2, .tag), tok(3..<8, .attribute), tok(8..<9, .operator),
            tok(9..<12, .string), tok(12..<13, .punctuation), tok(15..<20, .constant), tok(22..<24, .punctuation),
            tok(24..<25, .tag), tok(25..<26, .punctuation),
        ])
        #expect(ranges("sh", "echo \"привет\" $ПУТЬ # к") == [
            tok(0..<4, .function), tok(5..<13, .string), tok(14..<19, .property), tok(20..<23, .comment),
        ])
    }

    @Test func nonASCIIIdentifiers() {
        #expect(one("rust", "fn ψ<'α>() {}").prefix(4) == [
            Tok("fn", .keyword), Tok("ψ", .function), Tok("<", .operator), Tok("'α", .attribute),
        ])
        let swift = one("swift", "let x = Жук(ЖЖ) + Ж")
        #expect(swift.contains(Tok("Жук", .type)))
        #expect(swift.contains(Tok("ЖЖ", .constant)))
        // A single capital is a type, like `T`; Rust's byte-length check
        // made a lone non-ASCII capital a constant.
        #expect(swift.contains(Tok("Ж", .type)))
        #expect(one("swift", "let 日本 = \"東京\" // コメント") == [
            Tok("let", .keyword), Tok("=", .operator), Tok("\"東京\"", .string), Tok("// コメント", .comment),
        ])
        #expect(one("toml", "имя = \"значение\" # комм") == [
            Tok("имя", .property), Tok("=", .operator), Tok("\"значение\"", .string), Tok("# комм", .comment),
        ])
        #expect(has("json", "{\"ключ\": \"значение\"}", "\"ключ\"", .property))
        #expect(has("sql", "SELECT имя FROM т WHERE x = 'é' -- к", "-- к", .comment))
        #expect(has("diff", "+добавлено", "+добавлено", .string))
    }

    @Test func nonASCIIMultiLineString() {
        var st = HighlightState()
        #expect(toks("python", "s = \"\"\"Ünïcödé", &st).last == Tok("\"\"\"Ünïcödé", .string))
        #expect(toks("python", "still ✓ inside", &st) == [Tok("still ✓ inside", .string)])
        #expect(toks("python", "end\"\"\" + \"é\"", &st) == [
            Tok("end\"\"\"", .string), Tok("+", .operator), Tok("\"é\"", .string),
        ])
        #expect(st == HighlightState())
    }

    @Test func cssImportantAfterUnicodeSpace() {
        #expect(has("css", "color: red ! important;", "! important", .keyword))
        // Rust ended this token 9 bytes after the ASCII whitespace, i.e. inside
        // `important`; here it always ends right after it.
        #expect(has("css", "color: red !\u{A0}important;", "!\u{A0}important", .keyword))
    }

    /// Token ranges index the line's `NSString` directly.
    @Test func rangesAreNSStringRanges() {
        let line = "let ключ = \"🎉 значение\"; // ✓ готово"
        let ns = line as NSString
        let u = Array(line.utf16)
        var st = HighlightState()
        let t = highlightLine(line, lang: "rust", state: &st)
        #expect(!t.isEmpty)
        for token in t {
            #expect(ns.substring(with: NSRange(token.range)) == String(decoding: u[token.range], as: UTF16.self))
        }
        #expect(t.last.map { ns.substring(with: NSRange($0.range)) } == "// ✓ готово")
    }

    @Test func utf16EntryPointsAgree() {
        let line = "def f(x): return \"ünï\" # ✓"
        var a = HighlightState()
        var b = HighlightState()
        var c = HighlightState()
        let units = Array(line.utf16)
        let fromString = highlightLine(line, lang: "python", state: &a)
        let fromArray = highlightLine(utf16: units, lang: "python", state: &b)
        let fromBuffer = units.withUnsafeBufferPointer { highlightLine(utf16: $0, lang: "python", state: &c) }
        #expect(fromString == fromArray)
        #expect(fromString == fromBuffer)
    }

    @Test func aBlockAtOnceMatchesItsLinesOneByOne() {
        let lines = ["/* open", "still comment */ let s = \"x\";", "fn f() -> u32 { 42 } // 🦔", "", "let r = r#\"raw", "\"#;"]
        let text = lines.joined(separator: "\n")
        let units = Array(text.utf16)
        var ranges: [Range<Int>] = []
        var at = 0
        for l in lines {
            ranges.append(at..<(at + l.utf16.count))
            at += l.utf16.count + 1
        }
        var one = HighlightState()
        let expected = lines.map { highlightLine($0, lang: "rust", state: &one) }
        var all = HighlightState()
        let got = units.withUnsafeBufferPointer { highlightLines(utf16: $0, lines: ranges, lang: "rust", state: &all) }
        #expect(got == expected)
        #expect(all == one)
        // A subset of the lines (as the editor passes a block's code lines).
        var some = HighlightState()
        let tail = units.withUnsafeBufferPointer { highlightLines(utf16: $0, lines: Array(ranges[2...]), lang: "rust", state: &some) }
        var fresh = HighlightState()
        #expect(tail == lines[2...].map { highlightLine($0, lang: "rust", state: &fresh) })
        // A bridged NSString substring gives what a native string gives.
        let ns = NSMutableString(string: text)
        var bridged = HighlightState(), native = HighlightState()
        #expect(highlightLine(ns.substring(with: NSRange(location: ranges[2].lowerBound, length: ranges[2].count)), lang: "rust", state: &bridged)
            == highlightLine(lines[2], lang: "rust", state: &native))
    }

    @Test func loneSurrogatesAreTolerated() {
        // A lone lead surrogate, then ` "a"`.
        var st = HighlightState()
        #expect(highlightLine(utf16: [0xD83C, 0x20, 0x22, 0x61, 0x22], lang: "js", state: &st) == [
            tok(2..<5, .string),
        ])
        let garbage: [[UInt16]] = [
            [0xD800], [0xDC00], [0xDC00, 0xD800], [0x27, 0xD800], [0x27, 0xD83C, 0xDF89], [0x24, 0xD800],
            [0x40, 0xDFFF, 0x61], [0x23, 0xD800, 0x20, 0x61], [0x61, 0xD800, 0x62], [0x3C, 0x61, 0x20, 0xD800, 0x3D],
        ]
        let langs = ["rust", "swift", "js", "python", "c", "ruby", "php", "sh", "sql", "json", "yaml", "toml", "html",
                     "css", "scss", "md", "diff", ""]
        for lang in langs {
            var st = HighlightState()
            for g in garbage {
                let t = highlightLine(utf16: g, lang: lang, state: &st)
                #expect(tokenProblem(g, t) == nil, "\(lang) \(g)")
            }
        }
    }

    @Test func languageNamesAreTrimmedAndCaseInsensitive() {
        let line = "def f(): return None # c"
        #expect(one("  Python\t", line) == one("python", line))
        #expect(one("PY", line) == one("python", line))
        #expect(one("Objective-C", "#include <x.h>") == one("c", "#include <x.h>"))
        // Unknown, non-ASCII or over-long names fall back to the generic rules.
        #expect(one("питон", line) == one("zzz", line))
        #expect(one("averyveryverylongname", line) == one("zzz", line))
    }

    @Test func stateIsAValue() {
        var st = HighlightState()
        _ = highlightLine("/* open", lang: "c", state: &st)
        let saved = st
        #expect(saved != HighlightState())
        _ = highlightLine("close */", lang: "c", state: &st)
        #expect(st == HighlightState())
        // Re-highlighting from a saved state gives the same result.
        var again = saved
        #expect(highlightLine("still */ int x;", lang: "c", state: &again).first == tok(0..<8, .comment))
        #expect(saved != HighlightState())
    }
}
