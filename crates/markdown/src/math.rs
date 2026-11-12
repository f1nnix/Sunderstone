//! TeX → Unicode approximation for inline and display math.
//!
//! Not a TeX engine: it maps the common subset used in notes (Greek letters,
//! operators, relations, arrows, big operators, `\frac`, `\sqrt`, scripts,
//! font commands, accents) onto plain Unicode text. The output never
//! contains a newline.

/// Approximate a TeX math expression with Unicode text.
pub fn render_tex(tex: &str) -> String {
    let chars: Vec<char> = tex.chars().collect();
    let mut r = Renderer { c: &chars, i: 0, depth: 0 };
    let raw = r.seq(None);
    tidy(&raw)
}

/// Deepest `{…}` / argument nesting rendered structurally; anything deeper
/// is flattened (keeps hostile input from exhausting the stack).
const MAX_DEPTH: u32 = 48;

struct Renderer<'a> {
    c: &'a [char],
    i: usize,
    depth: u32,
}

impl Renderer<'_> {
    fn peek(&self) -> Option<char> {
        self.c.get(self.i).copied()
    }

    fn skip_ws(&mut self) {
        while self.peek().is_some_and(char::is_whitespace) {
            self.i += 1;
        }
    }

    /// Render atoms until `until` (consumed) or the end.
    fn seq(&mut self, until: Option<char>) -> String {
        let mut out = String::new();
        while let Some(ch) = self.peek() {
            if Some(ch) == until {
                self.i += 1;
                break;
            }
            self.atom(&mut out);
        }
        out
    }

    /// Body of a `{…}` group whose `{` was already consumed.
    fn group(&mut self) -> String {
        if self.depth >= MAX_DEPTH {
            let raw = self.raw_until_close();
            return raw.chars().filter(|&c| c != '{' && c != '}').collect();
        }
        self.depth += 1;
        let s = self.seq(Some('}'));
        self.depth -= 1;
        s
    }

    /// Raw text up to the matching `}` (consumed); inner braces kept.
    fn raw_until_close(&mut self) -> String {
        let mut depth = 0usize;
        let mut s = String::new();
        while let Some(ch) = self.peek() {
            self.i += 1;
            match ch {
                '{' => depth += 1,
                '}' if depth == 0 => break,
                '}' => depth -= 1,
                _ => {}
            }
            s.push(ch);
        }
        s
    }

    /// A raw argument: `{text}` or a single character.
    fn raw_arg(&mut self) -> String {
        self.skip_ws();
        match self.peek() {
            Some('{') => {
                self.i += 1;
                let raw = self.raw_until_close();
                raw.chars().filter(|&c| c != '{' && c != '}').collect()
            }
            Some(ch) => {
                self.i += 1;
                ch.to_string()
            }
            None => String::new(),
        }
    }

    /// A rendered argument: `{group}`, a command or a single character.
    fn arg(&mut self) -> String {
        self.skip_ws();
        let Some(ch) = self.peek() else { return String::new() };
        self.i += 1;
        match ch {
            '{' => self.group(),
            '\\' => {
                let mut s = String::new();
                if self.depth >= MAX_DEPTH {
                    let name = self.cmd_name();
                    s.push_str(symbol(&name).unwrap_or(&name));
                } else {
                    self.depth += 1;
                    let name = self.cmd_name();
                    self.command(&name, &mut s);
                    self.depth -= 1;
                }
                s
            }
            '-' => "−".into(),
            '\'' => "′".into(),
            c => c.to_string(),
        }
    }

    fn cmd_name(&mut self) -> String {
        let Some(ch) = self.peek() else { return String::new() };
        if ch.is_ascii_alphabetic() {
            let st = self.i;
            while self.peek().is_some_and(|c| c.is_ascii_alphabetic()) {
                self.i += 1;
            }
            self.c[st..self.i].iter().collect()
        } else {
            self.i += 1;
            ch.to_string()
        }
    }

    fn atom(&mut self, out: &mut String) {
        let Some(ch) = self.peek() else { return };
        self.i += 1;
        match ch {
            '{' => {
                let g = self.group();
                out.push_str(&g);
            }
            '}' => {}
            '^' | '_' => {
                let a = self.arg();
                out.push_str(&script(&a, ch == '^'));
            }
            '\\' => {
                let name = self.cmd_name();
                self.command(&name, out);
            }
            '~' | '&' => out.push(' '),
            '-' => out.push('−'),
            '\'' => out.push('′'),
            c if c.is_whitespace() => out.push(' '),
            c => out.push(c),
        }
    }

    /// `\left(` and friends: render the delimiter that follows.
    fn delimiter(&mut self, out: &mut String) {
        self.skip_ws();
        match self.peek() {
            Some('.') => self.i += 1,
            Some('\\') => {
                self.i += 1;
                let name = self.cmd_name();
                match name.as_str() {
                    "{" | "lbrace" => out.push('{'),
                    "}" | "rbrace" => out.push('}'),
                    "|" | "Vert" => out.push('‖'),
                    _ => out.push_str(symbol(&name).unwrap_or("")),
                }
            }
            Some(c) => {
                self.i += 1;
                out.push(c);
            }
            None => {}
        }
    }

    fn command(&mut self, name: &str, out: &mut String) {
        match name {
            "" => {}
            "\\" | "newline" | "cr" => out.push_str("; "),
            "," | "thinspace" => out.push('\u{2009}'),
            ":" | ">" | ";" | " " | "medspace" | "thickspace" | "enspace" | "space" => out.push(' '),
            "!" | "negthinspace" | "negmedspace" | "negthickspace" | "allowbreak" => {}
            "quad" => out.push('\u{2003}'),
            "qquad" => out.push_str("\u{2003}\u{2003}"),
            "left" | "right" | "middle" | "big" | "Big" | "bigg" | "Bigg" | "bigl" | "bigr" | "Bigl"
            | "Bigr" | "biggl" | "biggr" | "Biggl" | "Biggr" | "bigm" | "Bigm" => self.delimiter(out),
            "displaystyle" | "textstyle" | "scriptstyle" | "scriptscriptstyle" | "limits" | "nolimits"
            | "nonumber" | "notag" => {}
            "label" | "tag" => {
                let _ = self.raw_arg();
            }
            "frac" | "dfrac" | "tfrac" | "cfrac" => {
                let a = self.arg();
                let b = self.arg();
                out.push_str(&frac(&a, &b));
            }
            "binom" | "dbinom" | "tbinom" => {
                let a = self.arg();
                let b = self.arg();
                out.push_str(&format!("({} {})", a.trim(), b.trim()));
            }
            "sqrt" => {
                self.skip_ws();
                let mut index = String::new();
                if self.peek() == Some('[') {
                    self.i += 1;
                    while let Some(c) = self.peek() {
                        self.i += 1;
                        if c == ']' {
                            break;
                        }
                        index.push(c);
                    }
                }
                let a = self.arg();
                out.push_str(&sqrt(index.trim(), &a));
            }
            "text" | "textrm" | "textnormal" | "textit" | "textbf" | "textsf" | "texttt" | "textup"
            | "emph" | "mbox" | "hbox" => out.push_str(&self.raw_arg()),
            "mathrm" | "mathbf" | "mathit" | "mathsf" | "mathtt" | "mathnormal" | "boldsymbol" | "bm"
            | "pmb" | "mathop" | "boxed" | "fbox" | "overbrace" | "underbrace" | "operatorname"
            | "phantom" | "hphantom" | "vphantom" | "cancel" => {
                if self.peek() == Some('*') {
                    self.i += 1;
                }
                let a = self.arg();
                if !name.ends_with("phantom") {
                    out.push_str(&a);
                }
            }
            "mathbb" | "Bbb" | "mathds" => out.push_str(&self.raw_arg().chars().map(double_struck).collect::<String>()),
            "mathcal" | "mathscr" => out.push_str(&self.raw_arg().chars().map(script_letter).collect::<String>()),
            "mathfrak" => out.push_str(&self.raw_arg().chars().map(fraktur).collect::<String>()),
            "hat" | "widehat" | "bar" | "overline" | "vec" | "overrightarrow" | "dot" | "ddot" | "tilde"
            | "widetilde" | "underline" | "check" | "breve" | "acute" | "grave" => {
                let mark = match name {
                    "hat" | "widehat" => '\u{0302}',
                    "bar" => '\u{0304}',
                    "overline" => '\u{0305}',
                    "vec" | "overrightarrow" => '\u{20D7}',
                    "dot" => '\u{0307}',
                    "ddot" => '\u{0308}',
                    "tilde" | "widetilde" => '\u{0303}',
                    "underline" => '\u{0332}',
                    "check" => '\u{030C}',
                    "breve" => '\u{0306}',
                    "acute" => '\u{0301}',
                    _ => '\u{0300}',
                };
                let a = self.arg();
                for c in a.chars() {
                    out.push(c);
                    if !c.is_whitespace() {
                        out.push(mark);
                    }
                }
            }
            "not" => {
                let a = self.arg();
                out.push_str(&match a.as_str() {
                    "=" => "≠".to_string(),
                    "∈" => "∉".to_string(),
                    "⊂" => "⊄".to_string(),
                    "⊆" => "⊈".to_string(),
                    "≡" => "≢".to_string(),
                    "∼" => "≁".to_string(),
                    "<" => "≮".to_string(),
                    ">" => "≯".to_string(),
                    _ => format!("{a}\u{0338}"),
                });
            }
            "overset" | "underset" | "stackrel" => {
                let _ = self.arg();
                let b = self.arg();
                out.push_str(&b);
            }
            "color" => {
                let _ = self.raw_arg();
            }
            "textcolor" | "colorbox" => {
                let _ = self.raw_arg();
                let a = self.arg();
                out.push_str(&a);
            }
            "begin" => {
                let env = self.raw_arg();
                if env == "array" {
                    let _ = self.raw_arg();
                }
                out.push_str(env_delims(&env).0);
            }
            "end" => {
                let env = self.raw_arg();
                out.push_str(env_delims(&env).1);
            }
            "pmod" => {
                let a = self.arg();
                out.push_str(&format!(" (mod {})", a.trim()));
            }
            "bmod" | "mod" => out.push_str(" mod "),
            "{" | "}" | "%" | "$" | "#" | "&" | "_" => out.push_str(name),
            "|" => out.push('‖'),
            _ => out.push_str(symbol(name).unwrap_or(name)),
        }
    }
}

fn env_delims(env: &str) -> (&'static str, &'static str) {
    match env.trim_end_matches('*') {
        "pmatrix" => ("(", ")"),
        "bmatrix" => ("[", "]"),
        "Bmatrix" => ("{", "}"),
        "vmatrix" => ("|", "|"),
        "Vmatrix" => ("‖", "‖"),
        "cases" => ("{ ", ""),
        _ => ("", ""),
    }
}

/// Collapse runs of plain spaces and trim.
fn tidy(raw: &str) -> String {
    let mut out = String::with_capacity(raw.len());
    let mut prev_space = true;
    for c in raw.chars() {
        let c = if c == '\n' || c == '\r' || c == '\t' { ' ' } else { c };
        if c == ' ' {
            if !prev_space {
                out.push(' ');
            }
            prev_space = true;
        } else {
            out.push(c);
            prev_space = false;
        }
    }
    out.trim().to_string()
}

/// Characters that keep a rendered fragment "atomic" (no parentheses
/// needed around it in a fraction or root).
fn is_atom(s: &str) -> bool {
    !s.is_empty()
        && s.chars().all(|c| {
            c.is_alphanumeric()
                || "′.∞∂∇ℏ√∛∜".contains(c)
                || (superscript(c) == Some(c) && c != '*')
                || subscript(c) == Some(c)
        })
}

fn frac(a: &str, b: &str) -> String {
    let (a, b) = (a.trim(), b.trim());
    if is_atom(a) && is_atom(b) {
        return format!("{a}⁄{b}");
    }
    let wrap = |s: &str| if is_atom(s) { s.to_string() } else { format!("({s})") };
    format!("{}/{}", wrap(a), wrap(b))
}

fn sqrt(index: &str, a: &str) -> String {
    let a = a.trim();
    let root = match index {
        "" => "√".to_string(),
        "3" => "∛".to_string(),
        "4" => "∜".to_string(),
        i => format!("{}√", script(i, true)),
    };
    if is_atom(a) { format!("{root}{a}") } else { format!("{root}({a})") }
}

/// Super/subscript: Unicode script characters when every character maps;
/// otherwise a single character as-is and longer text as `^(…)` / `_(…)`.
fn script(s: &str, sup: bool) -> String {
    let t: String = s.chars().filter(|c| !c.is_whitespace()).collect();
    if t.is_empty() {
        return String::new();
    }
    let map = if sup { superscript } else { subscript };
    if let Some(m) = t.chars().map(map).collect::<Option<String>>() {
        return m;
    }
    if t.chars().count() == 1 {
        return t;
    }
    let mark = if sup { '^' } else { '_' };
    format!("{mark}({})", s.trim())
}

fn superscript(c: char) -> Option<char> {
    Some(match c {
        '0' => '⁰', '1' => '¹', '2' => '²', '3' => '³', '4' => '⁴',
        '5' => '⁵', '6' => '⁶', '7' => '⁷', '8' => '⁸', '9' => '⁹',
        '+' => '⁺', '-' | '−' => '⁻', '=' => '⁼', '(' => '⁽', ')' => '⁾',
        'a' => 'ᵃ', 'b' => 'ᵇ', 'c' => 'ᶜ', 'd' => 'ᵈ', 'e' => 'ᵉ', 'f' => 'ᶠ', 'g' => 'ᵍ',
        'h' => 'ʰ', 'i' => 'ⁱ', 'j' => 'ʲ', 'k' => 'ᵏ', 'l' => 'ˡ', 'm' => 'ᵐ', 'n' => 'ⁿ',
        'o' => 'ᵒ', 'p' => 'ᵖ', 'r' => 'ʳ', 's' => 'ˢ', 't' => 'ᵗ', 'u' => 'ᵘ', 'v' => 'ᵛ',
        'w' => 'ʷ', 'x' => 'ˣ', 'y' => 'ʸ', 'z' => 'ᶻ',
        'A' => 'ᴬ', 'B' => 'ᴮ', 'D' => 'ᴰ', 'E' => 'ᴱ', 'G' => 'ᴳ', 'H' => 'ᴴ', 'I' => 'ᴵ',
        'J' => 'ᴶ', 'K' => 'ᴷ', 'L' => 'ᴸ', 'M' => 'ᴹ', 'N' => 'ᴺ', 'O' => 'ᴼ', 'P' => 'ᴾ',
        'R' => 'ᴿ', 'T' => 'ᵀ', 'U' => 'ᵁ', 'V' => 'ⱽ', 'W' => 'ᵂ',
        'α' => 'ᵅ', 'β' => 'ᵝ', 'γ' => 'ᵞ', 'δ' => 'ᵟ', 'ε' | 'ϵ' => 'ᵋ', 'θ' => 'ᶿ',
        'ι' => 'ᶥ', 'φ' | 'ϕ' => 'ᵠ', 'χ' => 'ᵡ',
        '′' | '″' | '‴' | '∗' | '*' => c,
        '⁰' | '¹' | '²' | '³' | '⁴' | '⁵' | '⁶' | '⁷' | '⁸' | '⁹' | '⁺' | '⁻' | '⁼' | '⁽' | '⁾'
        | 'ᵃ' | 'ᵇ' | 'ᶜ' | 'ᵈ' | 'ᵉ' | 'ᶠ' | 'ᵍ' | 'ʰ' | 'ⁱ' | 'ʲ' | 'ᵏ' | 'ˡ' | 'ᵐ' | 'ⁿ'
        | 'ᵒ' | 'ᵖ' | 'ʳ' | 'ˢ' | 'ᵗ' | 'ᵘ' | 'ᵛ' | 'ʷ' | 'ˣ' | 'ʸ' | 'ᶻ' => c,
        _ => return None,
    })
}

fn subscript(c: char) -> Option<char> {
    Some(match c {
        '0' => '₀', '1' => '₁', '2' => '₂', '3' => '₃', '4' => '₄',
        '5' => '₅', '6' => '₆', '7' => '₇', '8' => '₈', '9' => '₉',
        '+' => '₊', '-' | '−' => '₋', '=' => '₌', '(' => '₍', ')' => '₎',
        'a' => 'ₐ', 'e' => 'ₑ', 'h' => 'ₕ', 'i' => 'ᵢ', 'j' => 'ⱼ', 'k' => 'ₖ', 'l' => 'ₗ',
        'm' => 'ₘ', 'n' => 'ₙ', 'o' => 'ₒ', 'p' => 'ₚ', 'r' => 'ᵣ', 's' => 'ₛ', 't' => 'ₜ',
        'u' => 'ᵤ', 'v' => 'ᵥ', 'x' => 'ₓ',
        'β' => 'ᵦ', 'γ' => 'ᵧ', 'ρ' => 'ᵨ', 'φ' | 'ϕ' => 'ᵩ', 'χ' => 'ᵪ',
        '₀' | '₁' | '₂' | '₃' | '₄' | '₅' | '₆' | '₇' | '₈' | '₉' | '₊' | '₋' | '₌' | '₍' | '₎'
        | 'ₐ' | 'ₑ' | 'ₕ' | 'ᵢ' | 'ⱼ' | 'ₖ' | 'ₗ' | 'ₘ' | 'ₙ' | 'ₒ' | 'ₚ' | 'ᵣ' | 'ₛ' | 'ₜ'
        | 'ᵤ' | 'ᵥ' | 'ₓ' => c,
        _ => return None,
    })
}

fn offset(base: u32, c: char, from: char) -> char {
    char::from_u32(base + (c as u32 - from as u32)).unwrap_or(c)
}

fn double_struck(c: char) -> char {
    match c {
        'C' => 'ℂ',
        'H' => 'ℍ',
        'N' => 'ℕ',
        'P' => 'ℙ',
        'Q' => 'ℚ',
        'R' => 'ℝ',
        'Z' => 'ℤ',
        'A'..='Z' => offset(0x1D538, c, 'A'),
        'a'..='z' => offset(0x1D552, c, 'a'),
        '0'..='9' => offset(0x1D7D8, c, '0'),
        _ => c,
    }
}

fn script_letter(c: char) -> char {
    match c {
        'B' => 'ℬ',
        'E' => 'ℰ',
        'F' => 'ℱ',
        'H' => 'ℋ',
        'I' => 'ℐ',
        'L' => 'ℒ',
        'M' => 'ℳ',
        'R' => 'ℛ',
        'e' => 'ℯ',
        'g' => 'ℊ',
        'o' => 'ℴ',
        'A'..='Z' => offset(0x1D49C, c, 'A'),
        'a'..='z' => offset(0x1D4B6, c, 'a'),
        _ => c,
    }
}

fn fraktur(c: char) -> char {
    match c {
        'C' => 'ℭ',
        'H' => 'ℌ',
        'I' => 'ℑ',
        'R' => 'ℜ',
        'Z' => 'ℨ',
        'A'..='Z' => offset(0x1D504, c, 'A'),
        'a'..='z' => offset(0x1D51E, c, 'a'),
        _ => c,
    }
}

/// Symbol commands (without the backslash).
fn symbol(name: &str) -> Option<&'static str> {
    Some(match name {
        // Greek
        "alpha" => "α", "beta" => "β", "gamma" => "γ", "delta" => "δ", "epsilon" => "ϵ",
        "varepsilon" => "ε", "zeta" => "ζ", "eta" => "η", "theta" => "θ", "vartheta" => "ϑ",
        "iota" => "ι", "kappa" => "κ", "varkappa" => "ϰ", "lambda" => "λ", "mu" => "μ", "nu" => "ν",
        "xi" => "ξ", "omicron" => "ο", "pi" => "π", "varpi" => "ϖ", "rho" => "ρ", "varrho" => "ϱ",
        "sigma" => "σ", "varsigma" => "ς", "tau" => "τ", "upsilon" => "υ", "phi" => "ϕ",
        "varphi" => "φ", "chi" => "χ", "psi" => "ψ", "omega" => "ω", "digamma" => "ϝ",
        "Gamma" => "Γ", "Delta" => "Δ", "Theta" => "Θ", "Lambda" => "Λ", "Xi" => "Ξ", "Pi" => "Π",
        "Sigma" => "Σ", "Upsilon" => "Υ", "Phi" => "Φ", "Psi" => "Ψ", "Omega" => "Ω",
        "varGamma" => "Γ", "varDelta" => "Δ", "varTheta" => "Θ", "varLambda" => "Λ", "varPi" => "Π",
        "varSigma" => "Σ", "varPhi" => "Φ", "varPsi" => "Ψ", "varOmega" => "Ω",
        // big operators
        "sum" => "∑", "prod" => "∏", "coprod" => "∐", "int" => "∫", "iint" => "∬", "iiint" => "∭",
        "oint" => "∮", "oiint" => "∯", "bigcup" => "⋃", "bigcap" => "⋂", "bigoplus" => "⨁",
        "bigotimes" => "⨂", "bigodot" => "⨀", "bigvee" => "⋁", "bigwedge" => "⋀", "biguplus" => "⨄",
        "bigsqcup" => "⨆",
        // binary operators
        "pm" => "±", "mp" => "∓", "times" => "×", "div" => "÷", "cdot" => "·", "ast" => "∗",
        "star" => "⋆", "circ" => "∘", "bullet" => "•", "oplus" => "⊕", "ominus" => "⊖",
        "otimes" => "⊗", "oslash" => "⊘", "odot" => "⊙", "wedge" => "∧", "land" => "∧", "vee" => "∨",
        "lor" => "∨", "cap" => "∩", "cup" => "∪", "setminus" => "∖", "smallsetminus" => "∖",
        "sqcap" => "⊓", "sqcup" => "⊔", "uplus" => "⊎", "amalg" => "⨿", "dagger" => "†",
        "ddagger" => "‡", "wr" => "≀", "diamond" => "⋄", "bigtriangleup" => "△",
        "bigtriangledown" => "▽", "triangleleft" => "◁", "triangleright" => "▷", "cdotp" => "·",
        "ltimes" => "⋉", "rtimes" => "⋊", "boxplus" => "⊞", "boxtimes" => "⊠",
        // relations
        "leq" => "≤", "le" => "≤", "geq" => "≥", "ge" => "≥", "neq" => "≠", "ne" => "≠",
        "leqslant" => "⩽", "geqslant" => "⩾", "approx" => "≈", "approxeq" => "≊", "equiv" => "≡",
        "sim" => "∼", "simeq" => "≃", "cong" => "≅", "propto" => "∝", "ll" => "≪", "gg" => "≫",
        "lll" => "⋘", "ggg" => "⋙", "prec" => "≺", "succ" => "≻", "preceq" => "⪯", "succeq" => "⪰",
        "subset" => "⊂", "supset" => "⊃", "subseteq" => "⊆", "supseteq" => "⊇", "subsetneq" => "⊊",
        "supsetneq" => "⊋", "nsubseteq" => "⊈", "sqsubset" => "⊏", "sqsupset" => "⊐",
        "sqsubseteq" => "⊑", "sqsupseteq" => "⊒", "in" => "∈", "notin" => "∉", "ni" => "∋",
        "owns" => "∋", "perp" => "⊥", "parallel" => "∥", "nparallel" => "∦", "mid" => "∣",
        "nmid" => "∤", "models" => "⊨", "vdash" => "⊢", "dashv" => "⊣", "vDash" => "⊨",
        "asymp" => "≍", "doteq" => "≐", "bowtie" => "⋈", "lesssim" => "≲", "gtrsim" => "≳",
        "nless" => "≮", "ngtr" => "≯", "nleq" => "≰", "ngeq" => "≱", "nsim" => "≁", "ncong" => "≇",
        "triangleq" => "≜", "coloneqq" => "≔", "eqqcolon" => "≕", "coloneq" => "≔",
        // arrows
        "to" => "→", "rightarrow" => "→", "leftarrow" => "←", "gets" => "←",
        "leftrightarrow" => "↔", "Rightarrow" => "⇒", "Leftarrow" => "⇐", "Leftrightarrow" => "⇔",
        "implies" => "⟹", "impliedby" => "⟸", "iff" => "⟺", "mapsto" => "↦",
        "longrightarrow" => "⟶", "longleftarrow" => "⟵", "longleftrightarrow" => "⟷",
        "Longrightarrow" => "⟹", "Longleftarrow" => "⟸", "Longleftrightarrow" => "⟺",
        "longmapsto" => "⟼", "uparrow" => "↑", "downarrow" => "↓", "updownarrow" => "↕",
        "Uparrow" => "⇑", "Downarrow" => "⇓", "Updownarrow" => "⇕", "nearrow" => "↗",
        "searrow" => "↘", "swarrow" => "↙", "nwarrow" => "↖", "hookrightarrow" => "↪",
        "hookleftarrow" => "↩", "rightharpoonup" => "⇀", "rightharpoondown" => "⇁",
        "leftharpoonup" => "↼", "leftharpoondown" => "↽", "rightleftharpoons" => "⇌",
        "leftrightharpoons" => "⇋", "rightrightarrows" => "⇉", "leftleftarrows" => "⇇",
        "twoheadrightarrow" => "↠", "rightsquigarrow" => "⇝", "leadsto" => "⇝",
        "xrightarrow" => "→", "xleftarrow" => "←",
        // misc symbols
        "infty" => "∞", "partial" => "∂", "nabla" => "∇", "forall" => "∀", "exists" => "∃",
        "nexists" => "∄", "emptyset" => "∅", "varnothing" => "∅", "neg" => "¬", "lnot" => "¬",
        "top" => "⊤", "bot" => "⊥", "angle" => "∠", "measuredangle" => "∡", "triangle" => "△",
        "square" => "□", "Box" => "□", "blacksquare" => "■", "lozenge" => "◊", "clubsuit" => "♣",
        "diamondsuit" => "♢", "heartsuit" => "♡", "spadesuit" => "♠", "hbar" => "ℏ", "hslash" => "ℏ",
        "ell" => "ℓ", "Re" => "ℜ", "Im" => "ℑ", "wp" => "℘", "aleph" => "ℵ", "beth" => "ℶ",
        "gimel" => "ℷ", "prime" => "′", "degree" => "°", "circledR" => "®", "checkmark" => "✓",
        "therefore" => "∴", "because" => "∵", "flat" => "♭", "sharp" => "♯", "natural" => "♮",
        "imath" => "ı", "jmath" => "ȷ", "complement" => "∁", "surd" => "√", "dag" => "†",
        "S" => "§", "P" => "¶", "copyright" => "©", "pounds" => "£", "euro" => "€",
        "ldots" => "…", "cdots" => "⋯", "vdots" => "⋮", "ddots" => "⋱", "dots" => "…",
        "dotsc" => "…", "dotsb" => "⋯", "dotsm" => "⋯", "dotsi" => "⋯", "dotso" => "…",
        // delimiters
        "langle" => "⟨", "rangle" => "⟩", "lfloor" => "⌊", "rfloor" => "⌋", "lceil" => "⌈",
        "rceil" => "⌉", "lbrace" => "{", "rbrace" => "}", "lbrack" => "[", "rbrack" => "]",
        "vert" => "|", "Vert" => "‖", "lvert" => "|", "rvert" => "|", "lVert" => "‖", "rVert" => "‖",
        "backslash" => "\\", "colon" => ":", "ulcorner" => "⌜", "urcorner" => "⌝",
        "llcorner" => "⌞", "lrcorner" => "⌟",
        // operators written as words
        "liminf" => "lim inf", "limsup" => "lim sup", "injlim" => "inj lim", "projlim" => "proj lim",
        _ => return None,
    })
}

#[cfg(test)]
mod tests {
    use super::render_tex as r;

    #[test]
    fn greek_and_operators() {
        assert_eq!(r(r"\alpha + \beta"), "α + β");
        assert_eq!(r(r"\Gamma \leq \Omega"), "Γ ≤ Ω");
        assert_eq!(r(r"a \times b \cdot c"), "a × b · c");
        assert_eq!(r(r"x \in \mathbb{R}"), "x ∈ ℝ");
        assert_eq!(r(r"A \subseteq B \cup C"), "A ⊆ B ∪ C");
        assert_eq!(r(r"f \to g \Rightarrow h"), "f → g ⇒ h");
        assert_eq!(r(r"\sum \prod \int \infty \partial \nabla"), "∑ ∏ ∫ ∞ ∂ ∇");
    }

    #[test]
    fn scripts() {
        assert_eq!(r("x^2"), "x²");
        assert_eq!(r("x_i"), "xᵢ");
        assert_eq!(r("x^{n+1}"), "xⁿ⁺¹");
        assert_eq!(r("a_{ij}"), "aᵢⱼ");
        assert_eq!(r(r"e^{-x^2}"), "e⁻ˣ²");
        assert_eq!(r(r"e^{i\pi}"), "e^(iπ)");
        assert_eq!(r(r"\int_0^\infty"), "∫₀∞");
        assert_eq!(r(r"x_\alpha"), "xα");
        assert_eq!(r(r"\sum_{i=1}^{n} i"), "∑ᵢ₌₁ⁿ i");
        assert_eq!(r("x_{a,b}"), "x_(a,b)");
        assert_eq!(r("x^"), "x");
    }

    #[test]
    fn fractions_and_roots() {
        assert_eq!(r(r"\frac{1}{2}"), "1⁄2");
        assert_eq!(r(r"\frac{a}{b}"), "a⁄b");
        assert_eq!(r(r"\frac{a+b}{c}"), "(a+b)/c");
        assert_eq!(r(r"\frac{a+b}{c-d}"), "(a+b)/(c−d)");
        assert_eq!(r(r"\frac{\sqrt{\pi}}{2}"), "√π⁄2");
        assert_eq!(r(r"\frac12"), "1⁄2");
        assert_eq!(r(r"\sqrt{x}"), "√x");
        assert_eq!(r(r"\sqrt{x+y}"), "√(x+y)");
        assert_eq!(r(r"\sqrt[3]{x}"), "∛x");
        assert_eq!(r(r"\sqrt{a^2+b^2}"), "√(a²+b²)");
    }

    #[test]
    fn fonts_text_and_delimiters() {
        assert_eq!(r(r"\mathbb{N} \mathbb{Z} \mathbb{Q} \mathbb{C}"), "ℕ ℤ ℚ ℂ");
        assert_eq!(r(r"\text{if } x > 0"), "if x > 0");
        assert_eq!(r(r"\mathrm{d}x"), "dx");
        assert_eq!(r(r"\mathbf{v}"), "v");
        assert_eq!(r(r"\operatorname{rank} A"), "rank A");
        assert_eq!(r(r"\left( x \right)"), "( x )");
        assert_eq!(r(r"\left\{ x \right."), "{ x");
        assert_eq!(r(r"\{a\}"), "{a}");
        assert_eq!(r(r"\mathcal{L}"), "ℒ");
        assert_eq!(r(r"\hat{x}"), "x\u{0302}");
    }

    #[test]
    fn spacing_braces_unknown() {
        assert_eq!(r(r"a\,b"), "a\u{2009}b");
        assert_eq!(r(r"a\quad b"), "a\u{2003} b");
        assert_eq!(r(r"a\!b"), "ab");
        assert_eq!(r("{a}{b}"), "ab");
        assert_eq!(r(r"\foo"), "foo");
        assert_eq!(r(r"\sin x + \log y"), "sin x + log y");
        assert_eq!(r(r"\not= \not\in"), "≠ ∉");
        assert_eq!(r("  a   b  "), "a b");
        assert_eq!(r(r"a \\ b"), "a ; b");
        assert!(!r("a\nb").contains('\n'));
    }

    #[test]
    fn sample_formula() {
        assert_eq!(
            r(r"\int_0^\infty e^{-x^2}\,dx = \frac{\sqrt{\pi}}{2}"),
            "∫₀∞ e⁻ˣ²\u{2009}dx = √π⁄2"
        );
        assert_eq!(r(r"e^{i\pi} + 1 = 0"), "e^(iπ) + 1 = 0");
    }

    #[test]
    fn hostile_input_does_not_panic() {
        let deep = "{".repeat(10_000) + &"}".repeat(10_000);
        let _ = r(&deep);
        let deep_args = r"\sqrt".repeat(5_000);
        let _ = r(&deep_args);
        let scripts = "x^".repeat(5_000);
        let _ = r(&scripts);
        for s in ["\\", "^", "_", "{", "}", r"\frac", r"\frac{", r"\sqrt[", r"\left", r"\begin{", "\\\\\\"] {
            let _ = r(s);
        }
    }
}
