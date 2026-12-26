//! Port of `TeXTests.swift` (the tests of the old Rust `math.rs`, plus
//! non-ASCII cases). Rust compares strings scalar by scalar already.

use sunderstone_markdown::render_tex;

#[track_caller]
fn expect_tex(tex: &str, expected: &str) {
    let got = render_tex(tex);
    assert_eq!(got, expected, "{tex:?} rendered {got:?}, expected {expected:?}");
}

#[test]
fn greek_and_operators() {
    expect_tex(r"\alpha + \beta", "α + β");
    expect_tex(r"\Gamma \leq \Omega", "Γ ≤ Ω");
    expect_tex(r"a \times b \cdot c", "a × b · c");
    expect_tex(r"x \in \mathbb{R}", "x ∈ ℝ");
    expect_tex(r"A \subseteq B \cup C", "A ⊆ B ∪ C");
    expect_tex(r"f \to g \Rightarrow h", "f → g ⇒ h");
    expect_tex(r"\sum \prod \int \infty \partial \nabla", "∑ ∏ ∫ ∞ ∂ ∇");
}

#[test]
fn scripts() {
    expect_tex("x^2", "x²");
    expect_tex("x_i", "xᵢ");
    expect_tex("x^{n+1}", "xⁿ⁺¹");
    expect_tex("a_{ij}", "aᵢⱼ");
    expect_tex(r"e^{-x^2}", "e⁻ˣ²");
    expect_tex(r"e^{i\pi}", "e^(iπ)");
    expect_tex(r"\int_0^\infty", "∫₀∞");
    expect_tex(r"x_\alpha", "xα");
    expect_tex(r"\sum_{i=1}^{n} i", "∑ᵢ₌₁ⁿ i");
    expect_tex("x_{a,b}", "x_(a,b)");
    expect_tex("x^", "x");
}

#[test]
fn fractions_and_roots() {
    expect_tex(r"\frac{1}{2}", "1⁄2");
    expect_tex(r"\frac{a}{b}", "a⁄b");
    expect_tex(r"\frac{a+b}{c}", "(a+b)/c");
    expect_tex(r"\frac{a+b}{c-d}", "(a+b)/(c−d)");
    expect_tex(r"\frac{\sqrt{\pi}}{2}", "√π⁄2");
    expect_tex(r"\frac12", "1⁄2");
    expect_tex(r"\sqrt{x}", "√x");
    expect_tex(r"\sqrt{x+y}", "√(x+y)");
    expect_tex(r"\sqrt[3]{x}", "∛x");
    expect_tex(r"\sqrt{a^2+b^2}", "√(a²+b²)");
}

#[test]
fn fonts_text_and_delimiters() {
    expect_tex(r"\mathbb{N} \mathbb{Z} \mathbb{Q} \mathbb{C}", "ℕ ℤ ℚ ℂ");
    expect_tex(r"\text{if } x > 0", "if x > 0");
    expect_tex(r"\mathrm{d}x", "dx");
    expect_tex(r"\mathbf{v}", "v");
    expect_tex(r"\operatorname{rank} A", "rank A");
    expect_tex(r"\left( x \right)", "( x )");
    expect_tex(r"\left\{ x \right.", "{ x");
    expect_tex(r"\{a\}", "{a}");
    expect_tex(r"\mathcal{L}", "ℒ");
    expect_tex(r"\hat{x}", "x\u{0302}");
}

#[test]
fn spacing_braces_unknown() {
    expect_tex(r"a\,b", "a\u{2009}b");
    expect_tex(r"a\quad b", "a\u{2003} b");
    expect_tex(r"a\!b", "ab");
    expect_tex("{a}{b}", "ab");
    expect_tex(r"\foo", "foo");
    expect_tex(r"\sin x + \log y", "sin x + log y");
    expect_tex(r"\not= \not\in", "≠ ∉");
    expect_tex("  a   b  ", "a b");
    expect_tex(r"a \\ b", "a ; b");
    assert!(!render_tex("a\nb").contains('\n'));
}

#[test]
fn sample_formula() {
    expect_tex(r"\int_0^\infty e^{-x^2}\,dx = \frac{\sqrt{\pi}}{2}", "∫₀∞ e⁻ˣ²\u{2009}dx = √π⁄2");
    expect_tex(r"e^{i\pi} + 1 = 0", "e^(iπ) + 1 = 0");
}

#[test]
fn hostile_input_does_not_crash() {
    let deep = "{".repeat(10_000) + &"}".repeat(10_000);
    let _ = render_tex(&deep);
    let _ = render_tex(&r"\sqrt".repeat(5_000));
    let _ = render_tex(&"x^".repeat(5_000));
    for s in ["\\", "^", "_", "{", "}", r"\frac", r"\frac{", r"\sqrt[", r"\left", r"\begin{", "\\\\\\"] {
        let _ = render_tex(s);
    }
}

// ----- beyond the old Rust tests ---------------------------------------------------

#[test]
fn non_ascii_text() {
    expect_tex(r"\text{café} + \alpha", "café + α");
    expect_tex("x^{é}", "xé");
    expect_tex("x^{éa}", "x^(éa)");
    expect_tex("x_{ж}", "xж");
    expect_tex("α^2 + β_1", "α² + β₁");
    expect_tex(r"\frac{α}{β}", "α⁄β");
    expect_tex(r"\frac{日}{本+1}", "日/(本+1)");
    expect_tex(r"\sqrt{日本}", "√日本");
    expect_tex(r"\hat{é}", "\u{E9}\u{0302}");
    expect_tex(r"\mathcal{Ж}", "Ж");
}

#[test]
fn astral_letters() {
    expect_tex(r"\mathbb{R}^n", "ℝⁿ");
    expect_tex(r"\mathbb{A}", "\u{1D538}");
    expect_tex(r"\mathbb{1}", "\u{1D7D9}");
    expect_tex(r"\mathfrak{g}", "\u{1D524}");
    expect_tex(r"\mathcal{A}", "\u{1D49C}");
}

#[test]
fn command_names_match_exactly() {
    expect_tex(r"a\;b", "a b");
    // U+037E GREEK QUESTION MARK is canonically equivalent to ";", but it is
    // not the `\;` command: it prints itself.
    expect_tex("a\\\u{037E}b", "a\u{037E}b");
    // A negation is precomposed only for the exact relation.
    expect_tex(r"\not\notin", "∉\u{0338}");
}

#[test]
fn unicode_whitespace_is_trimmed() {
    expect_tex(r"\quad x", "x");
    expect_tex("\u{3000}x\u{A0}", "x");
    expect_tex("\\frac{ a }{\u{2003}b }", "a⁄b");
}
