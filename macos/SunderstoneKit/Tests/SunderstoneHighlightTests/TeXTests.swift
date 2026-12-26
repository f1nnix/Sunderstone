import SunderstoneHighlight
import Testing

// Ported from the tests in crates/markdown/src/math.rs, plus non-ASCII cases.

/// Compares scalar by scalar: `String ==` would accept canonically
/// equivalent output (`=` + U+0338 for `≠`).
func expectTeX(_ tex: String, _ expected: String, sourceLocation: SourceLocation = #_sourceLocation) {
    let got = renderTeX(tex)
    #expect(
        got.unicodeScalars.elementsEqual(expected.unicodeScalars),
        "\(tex.debugDescription) rendered \(got.debugDescription), expected \(expected.debugDescription)",
        sourceLocation: sourceLocation
    )
}

@Suite struct TeXTests {
    @Test func greekAndOperators() {
        expectTeX(#"\alpha + \beta"#, "α + β")
        expectTeX(#"\Gamma \leq \Omega"#, "Γ ≤ Ω")
        expectTeX(#"a \times b \cdot c"#, "a × b · c")
        expectTeX(#"x \in \mathbb{R}"#, "x ∈ ℝ")
        expectTeX(#"A \subseteq B \cup C"#, "A ⊆ B ∪ C")
        expectTeX(#"f \to g \Rightarrow h"#, "f → g ⇒ h")
        expectTeX(#"\sum \prod \int \infty \partial \nabla"#, "∑ ∏ ∫ ∞ ∂ ∇")
    }

    @Test func scripts() {
        expectTeX("x^2", "x²")
        expectTeX("x_i", "xᵢ")
        expectTeX("x^{n+1}", "xⁿ⁺¹")
        expectTeX("a_{ij}", "aᵢⱼ")
        expectTeX(#"e^{-x^2}"#, "e⁻ˣ²")
        expectTeX(#"e^{i\pi}"#, "e^(iπ)")
        expectTeX(#"\int_0^\infty"#, "∫₀∞")
        expectTeX(#"x_\alpha"#, "xα")
        expectTeX(#"\sum_{i=1}^{n} i"#, "∑ᵢ₌₁ⁿ i")
        expectTeX("x_{a,b}", "x_(a,b)")
        expectTeX("x^", "x")
    }

    @Test func fractionsAndRoots() {
        expectTeX(#"\frac{1}{2}"#, "1⁄2")
        expectTeX(#"\frac{a}{b}"#, "a⁄b")
        expectTeX(#"\frac{a+b}{c}"#, "(a+b)/c")
        expectTeX(#"\frac{a+b}{c-d}"#, "(a+b)/(c−d)")
        expectTeX(#"\frac{\sqrt{\pi}}{2}"#, "√π⁄2")
        expectTeX(#"\frac12"#, "1⁄2")
        expectTeX(#"\sqrt{x}"#, "√x")
        expectTeX(#"\sqrt{x+y}"#, "√(x+y)")
        expectTeX(#"\sqrt[3]{x}"#, "∛x")
        expectTeX(#"\sqrt{a^2+b^2}"#, "√(a²+b²)")
    }

    @Test func fontsTextAndDelimiters() {
        expectTeX(#"\mathbb{N} \mathbb{Z} \mathbb{Q} \mathbb{C}"#, "ℕ ℤ ℚ ℂ")
        expectTeX(#"\text{if } x > 0"#, "if x > 0")
        expectTeX(#"\mathrm{d}x"#, "dx")
        expectTeX(#"\mathbf{v}"#, "v")
        expectTeX(#"\operatorname{rank} A"#, "rank A")
        expectTeX(#"\left( x \right)"#, "( x )")
        expectTeX(#"\left\{ x \right."#, "{ x")
        expectTeX(#"\{a\}"#, "{a}")
        expectTeX(#"\mathcal{L}"#, "ℒ")
        expectTeX(#"\hat{x}"#, "x\u{0302}")
    }

    @Test func spacingBracesUnknown() {
        expectTeX(#"a\,b"#, "a\u{2009}b")
        expectTeX(#"a\quad b"#, "a\u{2003} b")
        expectTeX(#"a\!b"#, "ab")
        expectTeX("{a}{b}", "ab")
        expectTeX(#"\foo"#, "foo")
        expectTeX(#"\sin x + \log y"#, "sin x + log y")
        expectTeX(#"\not= \not\in"#, "≠ ∉")
        expectTeX("  a   b  ", "a b")
        expectTeX(#"a \\ b"#, "a ; b")
        #expect(!renderTeX("a\nb").contains("\n"))
    }

    @Test func sampleFormula() {
        expectTeX(#"\int_0^\infty e^{-x^2}\,dx = \frac{\sqrt{\pi}}{2}"#, "∫₀∞ e⁻ˣ²\u{2009}dx = √π⁄2")
        expectTeX(#"e^{i\pi} + 1 = 0"#, "e^(iπ) + 1 = 0")
    }

    @Test func hostileInputDoesNotCrash() {
        let deep = String(repeating: "{", count: 10_000) + String(repeating: "}", count: 10_000)
        _ = renderTeX(deep)
        _ = renderTeX(String(repeating: #"\sqrt"#, count: 5_000))
        _ = renderTeX(String(repeating: "x^", count: 5_000))
        for s in ["\\", "^", "_", "{", "}", #"\frac"#, #"\frac{"#, #"\sqrt["#, #"\left"#, #"\begin{"#, "\\\\\\"] {
            _ = renderTeX(s)
        }
    }

    // MARK: - Beyond the Rust tests

    @Test func nonASCIIText() {
        expectTeX(#"\text{café} + \alpha"#, "café + α")
        expectTeX("x^{é}", "xé")
        expectTeX("x^{éa}", "x^(éa)")
        expectTeX("x_{ж}", "xж")
        expectTeX("α^2 + β_1", "α² + β₁")
        expectTeX(#"\frac{α}{β}"#, "α⁄β")
        expectTeX(#"\frac{日}{本+1}"#, "日/(本+1)")
        expectTeX(#"\sqrt{日本}"#, "√日本")
        expectTeX(#"\hat{é}"#, "\u{E9}\u{0302}")
        expectTeX(#"\mathcal{Ж}"#, "Ж")
    }

    @Test func astralLetters() {
        expectTeX(#"\mathbb{R}^n"#, "ℝⁿ")
        expectTeX(#"\mathbb{A}"#, "\u{1D538}")
        expectTeX(#"\mathbb{1}"#, "\u{1D7D9}")
        expectTeX(#"\mathfrak{g}"#, "\u{1D524}")
        expectTeX(#"\mathcal{A}"#, "\u{1D49C}")
    }

    @Test func commandNamesMatchExactly() {
        expectTeX(#"a\;b"#, "a b")
        // U+037E GREEK QUESTION MARK is canonically equivalent to ";", but it is
        // not the `\;` command: it prints itself, as in Rust.
        expectTeX("a\\\u{037E}b", "a\u{037E}b")
        // A negation is precomposed only for the exact relation.
        expectTeX(#"\not\notin"#, "∉\u{0338}")
    }

    @Test func unicodeWhitespaceIsTrimmed() {
        expectTeX(#"\quad x"#, "x")
        expectTeX("\u{3000}x\u{A0}", "x")
        expectTeX("\\frac{ a }{\u{2003}b }", "a⁄b")
    }
}
