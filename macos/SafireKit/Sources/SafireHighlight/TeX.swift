// TeX → Unicode approximation for inline and display math.
//
// Not a TeX engine: it maps the common subset used in notes (Greek letters,
// operators, relations, arrows, big operators, `\frac`, `\sqrt`, scripts,
// font commands, accents) onto plain Unicode text. The output never
// contains a newline.
//
// Ported from crates/markdown/src/math.rs. It works on Unicode scalars (Rust
// `char`s) and compares them exactly, never by canonical equivalence the way
// `String ==` does.

/// Approximate a TeX math expression with Unicode text.
public func renderTeX(_ tex: String) -> String {
    var r = TeXRenderer(c: Array(tex.unicodeScalars))
    let raw = r.seq(until: nil)
    return tidy(raw)
}

/// Rendered text as scalars.
private typealias Text = [Unicode.Scalar]

/// Deepest `{…}` / argument nesting rendered structurally; anything deeper
/// is flattened (keeps hostile input from exhausting the stack).
private let maxDepth: UInt32 = 48

private struct TeXRenderer {
    let c: [Unicode.Scalar]
    var i = 0
    var depth: UInt32 = 0

    init(c: [Unicode.Scalar]) {
        self.c = c
    }

    func peek() -> Unicode.Scalar? {
        i < c.count ? c[i] : nil
    }

    mutating func skipWs() {
        while let ch = peek(), ch.properties.isWhitespace {
            i += 1
        }
    }

    /// Render atoms until `until` (consumed) or the end.
    mutating func seq(until: Unicode.Scalar?) -> Text {
        var out = Text()
        while let ch = peek() {
            if ch == until {
                i += 1
                break
            }
            atom(&out)
        }
        return out
    }

    /// Body of a `{…}` group whose `{` was already consumed.
    mutating func group() -> Text {
        if depth >= maxDepth {
            return rawUntilClose().filter { $0 != "{" && $0 != "}" }
        }
        depth += 1
        let s = seq(until: "}")
        depth -= 1
        return s
    }

    /// Raw text up to the matching `}` (consumed); inner braces kept.
    mutating func rawUntilClose() -> Text {
        var level = 0
        var s = Text()
        while let ch = peek() {
            i += 1
            if ch == "{" {
                level += 1
            } else if ch == "}" {
                if level == 0 {
                    break
                }
                level -= 1
            }
            s.append(ch)
        }
        return s
    }

    /// A raw argument: `{text}` or a single character.
    mutating func rawArg() -> Text {
        skipWs()
        guard let ch = peek() else {
            return []
        }
        i += 1
        if ch == "{" {
            return rawUntilClose().filter { $0 != "{" && $0 != "}" }
        }
        return [ch]
    }

    /// A rendered argument: `{group}`, a command or a single character.
    mutating func arg() -> Text {
        skipWs()
        guard let ch = peek() else {
            return []
        }
        i += 1
        switch ch {
        case "{":
            return group()
        case "\\":
            var s = Text()
            if depth >= maxDepth {
                let name = cmdName()
                s.append(contentsOf: symbol(name) ?? name.text)
            } else {
                depth += 1
                let name = cmdName()
                command(name, &s)
                depth -= 1
            }
            return s
        case "-":
            return ["−"]
        case "'":
            return ["′"]
        default:
            return [ch]
        }
    }

    /// A command name: a run of ASCII letters, or one other character.
    mutating func cmdName() -> CommandName {
        guard let ch = peek() else {
            return CommandName(text: [])
        }
        if ch.isASCII && ch.properties.isAlphabetic {
            let st = i
            while let c = peek(), c.isASCII && c.properties.isAlphabetic {
                i += 1
            }
            return CommandName(text: Array(c[st..<i]))
        }
        i += 1
        return CommandName(text: [ch])
    }

    mutating func atom(_ out: inout Text) {
        guard let ch = peek() else {
            return
        }
        i += 1
        switch ch {
        case "{":
            out.append(contentsOf: group())
        case "}":
            break
        case "^", "_":
            let a = arg()
            out.append(contentsOf: script(a, sup: ch == "^"))
        case "\\":
            let name = cmdName()
            command(name, &out)
        case "~", "&":
            out.append(" ")
        case "-":
            out.append("−")
        case "'":
            out.append("′")
        default:
            out.append(ch.properties.isWhitespace ? " " : ch)
        }
    }

    /// `\left(` and friends: render the delimiter that follows.
    mutating func delimiter(_ out: inout Text) {
        skipWs()
        guard let ch = peek() else {
            return
        }
        i += 1
        switch ch {
        case ".":
            break
        case "\\":
            let name = cmdName()
            switch name.ascii {
            case "{", "lbrace": out.append("{")
            case "}", "rbrace": out.append("}")
            case "|", "Vert": out.append("‖")
            default: out.append(contentsOf: symbol(name) ?? [])
            }
        default:
            out.append(ch)
        }
    }

    mutating func command(_ name: CommandName, _ out: inout Text) {
        // Every command is ASCII; anything else falls through to "print the
        // name", as in Rust, without Swift's canonical-equivalence matching
        // (U+037E GREEK QUESTION MARK would otherwise equal ";").
        guard let ascii = name.ascii else {
            out.append(contentsOf: name.text)
            return
        }
        switch ascii {
        case "":
            break
        case "\\", "newline", "cr":
            out.append(contentsOf: "; ".unicodeScalars)
        case ",", "thinspace":
            out.append("\u{2009}")
        case ":", ">", ";", " ", "medspace", "thickspace", "enspace", "space":
            out.append(" ")
        case "!", "negthinspace", "negmedspace", "negthickspace", "allowbreak":
            break
        case "quad":
            out.append("\u{2003}")
        case "qquad":
            out.append(contentsOf: ["\u{2003}", "\u{2003}"])
        case "left", "right", "middle", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr", "biggl",
            "biggr", "Biggl", "Biggr", "bigm", "Bigm":
            delimiter(&out)
        case "displaystyle", "textstyle", "scriptstyle", "scriptscriptstyle", "limits", "nolimits", "nonumber",
            "notag":
            break
        case "label", "tag":
            _ = rawArg()
        case "frac", "dfrac", "tfrac", "cfrac":
            let a = arg()
            let b = arg()
            out.append(contentsOf: frac(a, b))
        case "binom", "dbinom", "tbinom":
            let a = arg()
            let b = arg()
            out.append("(")
            out.append(contentsOf: trim(a))
            out.append(" ")
            out.append(contentsOf: trim(b))
            out.append(")")
        case "sqrt":
            skipWs()
            var index = Text()
            if peek() == "[" {
                i += 1
                while let ch = peek() {
                    i += 1
                    if ch == "]" {
                        break
                    }
                    index.append(ch)
                }
            }
            let a = arg()
            out.append(contentsOf: sqrt(trim(index), a))
        case "text", "textrm", "textnormal", "textit", "textbf", "textsf", "texttt", "textup", "emph", "mbox",
            "hbox":
            out.append(contentsOf: rawArg())
        case "mathrm", "mathbf", "mathit", "mathsf", "mathtt", "mathnormal", "boldsymbol", "bm", "pmb", "mathop",
            "boxed", "fbox", "overbrace", "underbrace", "operatorname", "phantom", "hphantom", "vphantom",
            "cancel":
            if peek() == "*" {
                i += 1
            }
            let a = arg()
            if !ascii.hasSuffix("phantom") {
                out.append(contentsOf: a)
            }
        case "mathbb", "Bbb", "mathds":
            out.append(contentsOf: rawArg().map(doubleStruck))
        case "mathcal", "mathscr":
            out.append(contentsOf: rawArg().map(scriptLetter))
        case "mathfrak":
            out.append(contentsOf: rawArg().map(fraktur))
        case "hat", "widehat", "bar", "overline", "vec", "overrightarrow", "dot", "ddot", "tilde", "widetilde",
            "underline", "check", "breve", "acute", "grave":
            let mark: Unicode.Scalar
            switch ascii {
            case "hat", "widehat": mark = "\u{0302}"
            case "bar": mark = "\u{0304}"
            case "overline": mark = "\u{0305}"
            case "vec", "overrightarrow": mark = "\u{20D7}"
            case "dot": mark = "\u{0307}"
            case "ddot": mark = "\u{0308}"
            case "tilde", "widetilde": mark = "\u{0303}"
            case "underline": mark = "\u{0332}"
            case "check": mark = "\u{030C}"
            case "breve": mark = "\u{0306}"
            case "acute": mark = "\u{0301}"
            default: mark = "\u{0300}"
            }
            for ch in arg() {
                out.append(ch)
                if !ch.properties.isWhitespace {
                    out.append(mark)
                }
            }
        case "not":
            let a = arg()
            if a.count == 1, let negated = negations[a[0]] {
                out.append(negated)
            } else {
                out.append(contentsOf: a)
                out.append("\u{0338}")
            }
        case "overset", "underset", "stackrel":
            _ = arg()
            out.append(contentsOf: arg())
        case "color":
            _ = rawArg()
        case "textcolor", "colorbox":
            _ = rawArg()
            out.append(contentsOf: arg())
        case "begin":
            let env = rawArg()
            if env == Array("array".unicodeScalars) {
                _ = rawArg()
            }
            out.append(contentsOf: envDelims(env).open.unicodeScalars)
        case "end":
            out.append(contentsOf: envDelims(rawArg()).close.unicodeScalars)
        case "pmod":
            let a = arg()
            out.append(contentsOf: " (mod ".unicodeScalars)
            out.append(contentsOf: trim(a))
            out.append(")")
        case "bmod", "mod":
            out.append(contentsOf: " mod ".unicodeScalars)
        case "{", "}", "%", "$", "#", "&", "_":
            out.append(contentsOf: name.text)
        case "|":
            out.append("‖")
        default:
            out.append(contentsOf: symbol(name) ?? name.text)
        }
    }
}

/// A command name as scanned, plus its `String` form when it is ASCII (every
/// command is), for switching.
private struct CommandName {
    let text: Text
    let ascii: String?

    init(text: Text) {
        self.text = text
        ascii = text.allSatisfy(\.isASCII) ? String(String.UnicodeScalarView(text)) : nil
    }
}

/// `\not` applied to a relation with a precomposed negation.
private let negations: [Unicode.Scalar: Unicode.Scalar] = [
    "=": "≠", "∈": "∉", "⊂": "⊄", "⊆": "⊈", "≡": "≢", "∼": "≁", "<": "≮", ">": "≯",
]

private func envDelims(_ env: Text) -> (open: String, close: String) {
    var e = env[...]
    while e.last == "*" {
        e.removeLast()
    }
    switch e.allSatisfy(\.isASCII) ? String(String.UnicodeScalarView(e)) : "" {
    case "pmatrix": return ("(", ")")
    case "bmatrix": return ("[", "]")
    case "Bmatrix": return ("{", "}")
    case "vmatrix": return ("|", "|")
    case "Vmatrix": return ("‖", "‖")
    case "cases": return ("{ ", "")
    default: return ("", "")
    }
}

/// `s` without leading and trailing Unicode whitespace (`str::trim`).
private func trim(_ s: Text) -> ArraySlice<Unicode.Scalar> {
    var lo = s.startIndex
    var hi = s.endIndex
    while lo < hi && s[lo].properties.isWhitespace {
        lo += 1
    }
    while hi > lo && s[hi - 1].properties.isWhitespace {
        hi -= 1
    }
    return s[lo..<hi]
}

/// Collapse runs of plain spaces and trim.
private func tidy(_ raw: Text) -> String {
    var out = Text()
    out.reserveCapacity(raw.count)
    var prevSpace = true
    for var c in raw {
        if c == "\n" || c == "\r" || c == "\t" {
            c = " "
        }
        if c == " " {
            if !prevSpace {
                out.append(" ")
            }
            prevSpace = true
        } else {
            out.append(c)
            prevSpace = false
        }
    }
    return String(String.UnicodeScalarView(trim(out)))
}

/// Characters that keep a rendered fragment "atomic" (no parentheses
/// needed around it in a fraction or root).
private func isAtom(_ s: ArraySlice<Unicode.Scalar>) -> Bool {
    !s.isEmpty
        && s.allSatisfy { c in
            isAlphanumeric(c)
                || "′.∞∂∇ℏ√∛∜".unicodeScalars.contains(c)
                || (superscriptOf(c) == c && c != "*")
                || subscriptOf(c) == c
        }
}

private func frac(_ a: Text, _ b: Text) -> Text {
    let (a, b) = (trim(a), trim(b))
    if isAtom(a) && isAtom(b) {
        return Array(a) + ["⁄"] + Array(b)
    }
    func wrap(_ s: ArraySlice<Unicode.Scalar>) -> Text {
        isAtom(s) ? Array(s) : ["("] + Array(s) + [")"]
    }
    return wrap(a) + ["/"] + wrap(b)
}

private func sqrt(_ index: ArraySlice<Unicode.Scalar>, _ a: Text) -> Text {
    let a = trim(a)
    let root: Text
    if index.isEmpty {
        root = ["√"]
    } else if index.elementsEqual(["3"]) {
        root = ["∛"]
    } else if index.elementsEqual(["4"]) {
        root = ["∜"]
    } else {
        root = script(Array(index), sup: true) + ["√"]
    }
    return isAtom(a) ? root + Array(a) : root + ["("] + Array(a) + [")"]
}

/// Super/subscript: Unicode script characters when every character maps;
/// otherwise a single character as-is and longer text as `^(…)` / `_(…)`.
private func script(_ s: Text, sup: Bool) -> Text {
    let t = s.filter { !$0.properties.isWhitespace }
    if t.isEmpty {
        return []
    }
    let map = sup ? superscriptOf : subscriptOf
    var mapped = Text()
    mapped.reserveCapacity(t.count)
    for c in t {
        guard let m = map(c) else {
            break
        }
        mapped.append(m)
    }
    if mapped.count == t.count {
        return mapped
    }
    if t.count == 1 {
        return t
    }
    return [sup ? "^" : "_", "("] + Array(trim(s)) + [")"]
}

private func superscriptOf(_ c: Unicode.Scalar) -> Unicode.Scalar? {
    superscripts[c]
}

private func subscriptOf(_ c: Unicode.Scalar) -> Unicode.Scalar? {
    subscripts[c]
}

private let superscripts: [Unicode.Scalar: Unicode.Scalar] = {
    var m: [Unicode.Scalar: Unicode.Scalar] = [
        "0": "⁰", "1": "¹", "2": "²", "3": "³", "4": "⁴",
        "5": "⁵", "6": "⁶", "7": "⁷", "8": "⁸", "9": "⁹",
        "+": "⁺", "-": "⁻", "−": "⁻", "=": "⁼", "(": "⁽", ")": "⁾",
        "a": "ᵃ", "b": "ᵇ", "c": "ᶜ", "d": "ᵈ", "e": "ᵉ", "f": "ᶠ", "g": "ᵍ",
        "h": "ʰ", "i": "ⁱ", "j": "ʲ", "k": "ᵏ", "l": "ˡ", "m": "ᵐ", "n": "ⁿ",
        "o": "ᵒ", "p": "ᵖ", "r": "ʳ", "s": "ˢ", "t": "ᵗ", "u": "ᵘ", "v": "ᵛ",
        "w": "ʷ", "x": "ˣ", "y": "ʸ", "z": "ᶻ",
        "A": "ᴬ", "B": "ᴮ", "D": "ᴰ", "E": "ᴱ", "G": "ᴳ", "H": "ᴴ", "I": "ᴵ",
        "J": "ᴶ", "K": "ᴷ", "L": "ᴸ", "M": "ᴹ", "N": "ᴺ", "O": "ᴼ", "P": "ᴾ",
        "R": "ᴿ", "T": "ᵀ", "U": "ᵁ", "V": "ⱽ", "W": "ᵂ",
        "α": "ᵅ", "β": "ᵝ", "γ": "ᵞ", "δ": "ᵟ", "ε": "ᵋ", "ϵ": "ᵋ", "θ": "ᶿ",
        "ι": "ᶥ", "φ": "ᵠ", "ϕ": "ᵠ", "χ": "ᵡ",
    ]
    // Characters that already are superscripts map to themselves.
    for c in "′″‴∗*⁰¹²³⁴⁵⁶⁷⁸⁹⁺⁻⁼⁽⁾ᵃᵇᶜᵈᵉᶠᵍʰⁱʲᵏˡᵐⁿᵒᵖʳˢᵗᵘᵛʷˣʸᶻ".unicodeScalars {
        m[c] = c
    }
    return m
}()

private let subscripts: [Unicode.Scalar: Unicode.Scalar] = {
    var m: [Unicode.Scalar: Unicode.Scalar] = [
        "0": "₀", "1": "₁", "2": "₂", "3": "₃", "4": "₄",
        "5": "₅", "6": "₆", "7": "₇", "8": "₈", "9": "₉",
        "+": "₊", "-": "₋", "−": "₋", "=": "₌", "(": "₍", ")": "₎",
        "a": "ₐ", "e": "ₑ", "h": "ₕ", "i": "ᵢ", "j": "ⱼ", "k": "ₖ", "l": "ₗ",
        "m": "ₘ", "n": "ₙ", "o": "ₒ", "p": "ₚ", "r": "ᵣ", "s": "ₛ", "t": "ₜ",
        "u": "ᵤ", "v": "ᵥ", "x": "ₓ",
        "β": "ᵦ", "γ": "ᵧ", "ρ": "ᵨ", "φ": "ᵩ", "ϕ": "ᵩ", "χ": "ᵪ",
    ]
    for c in "₀₁₂₃₄₅₆₇₈₉₊₋₌₍₎ₐₑₕᵢⱼₖₗₘₙₒₚᵣₛₜᵤᵥₓ".unicodeScalars {
        m[c] = c
    }
    return m
}()

private func offset(_ base: UInt32, _ c: Unicode.Scalar, _ from: Unicode.Scalar) -> Unicode.Scalar {
    Unicode.Scalar(base + (c.value - from.value)) ?? c
}

@inline(__always)
private func inRange(_ c: Unicode.Scalar, _ lo: Unicode.Scalar, _ hi: Unicode.Scalar) -> Bool {
    c.value >= lo.value && c.value <= hi.value
}

private func doubleStruck(_ c: Unicode.Scalar) -> Unicode.Scalar {
    switch c {
    case "C": return "ℂ"
    case "H": return "ℍ"
    case "N": return "ℕ"
    case "P": return "ℙ"
    case "Q": return "ℚ"
    case "R": return "ℝ"
    case "Z": return "ℤ"
    case _ where inRange(c, "A", "Z"): return offset(0x1D538, c, "A")
    case _ where inRange(c, "a", "z"): return offset(0x1D552, c, "a")
    case _ where inRange(c, "0", "9"): return offset(0x1D7D8, c, "0")
    default: return c
    }
}

private func scriptLetter(_ c: Unicode.Scalar) -> Unicode.Scalar {
    switch c {
    case "B": return "ℬ"
    case "E": return "ℰ"
    case "F": return "ℱ"
    case "H": return "ℋ"
    case "I": return "ℐ"
    case "L": return "ℒ"
    case "M": return "ℳ"
    case "R": return "ℛ"
    case "e": return "ℯ"
    case "g": return "ℊ"
    case "o": return "ℴ"
    case _ where inRange(c, "A", "Z"): return offset(0x1D49C, c, "A")
    case _ where inRange(c, "a", "z"): return offset(0x1D4B6, c, "a")
    default: return c
    }
}

private func fraktur(_ c: Unicode.Scalar) -> Unicode.Scalar {
    switch c {
    case "C": return "ℭ"
    case "H": return "ℌ"
    case "I": return "ℑ"
    case "R": return "ℜ"
    case "Z": return "ℨ"
    case _ where inRange(c, "A", "Z"): return offset(0x1D504, c, "A")
    case _ where inRange(c, "a", "z"): return offset(0x1D51E, c, "a")
    default: return c
    }
}

/// The rendering of a symbol command (without the backslash).
private func symbol(_ name: CommandName) -> Text? {
    guard let ascii = name.ascii, let s = symbols[ascii] else {
        return nil
    }
    return Array(s.unicodeScalars)
}

private let symbols: [String: String] = [
    // Greek
    "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ",
    "varepsilon": "ε", "zeta": "ζ", "eta": "η", "theta": "θ", "vartheta": "ϑ",
    "iota": "ι", "kappa": "κ", "varkappa": "ϰ", "lambda": "λ", "mu": "μ", "nu": "ν",
    "xi": "ξ", "omicron": "ο", "pi": "π", "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ",
    "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ", "phi": "ϕ",
    "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω", "digamma": "ϝ",
    "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π",
    "Sigma": "Σ", "Upsilon": "Υ", "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
    "varGamma": "Γ", "varDelta": "Δ", "varTheta": "Θ", "varLambda": "Λ", "varPi": "Π",
    "varSigma": "Σ", "varPhi": "Φ", "varPsi": "Ψ", "varOmega": "Ω",
    // big operators
    "sum": "∑", "prod": "∏", "coprod": "∐", "int": "∫", "iint": "∬", "iiint": "∭",
    "oint": "∮", "oiint": "∯", "bigcup": "⋃", "bigcap": "⋂", "bigoplus": "⨁",
    "bigotimes": "⨂", "bigodot": "⨀", "bigvee": "⋁", "bigwedge": "⋀", "biguplus": "⨄",
    "bigsqcup": "⨆",
    // binary operators
    "pm": "±", "mp": "∓", "times": "×", "div": "÷", "cdot": "·", "ast": "∗",
    "star": "⋆", "circ": "∘", "bullet": "•", "oplus": "⊕", "ominus": "⊖",
    "otimes": "⊗", "oslash": "⊘", "odot": "⊙", "wedge": "∧", "land": "∧", "vee": "∨",
    "lor": "∨", "cap": "∩", "cup": "∪", "setminus": "∖", "smallsetminus": "∖",
    "sqcap": "⊓", "sqcup": "⊔", "uplus": "⊎", "amalg": "⨿", "dagger": "†",
    "ddagger": "‡", "wr": "≀", "diamond": "⋄", "bigtriangleup": "△",
    "bigtriangledown": "▽", "triangleleft": "◁", "triangleright": "▷", "cdotp": "·",
    "ltimes": "⋉", "rtimes": "⋊", "boxplus": "⊞", "boxtimes": "⊠",
    // relations
    "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠",
    "leqslant": "⩽", "geqslant": "⩾", "approx": "≈", "approxeq": "≊", "equiv": "≡",
    "sim": "∼", "simeq": "≃", "cong": "≅", "propto": "∝", "ll": "≪", "gg": "≫",
    "lll": "⋘", "ggg": "⋙", "prec": "≺", "succ": "≻", "preceq": "⪯", "succeq": "⪰",
    "subset": "⊂", "supset": "⊃", "subseteq": "⊆", "supseteq": "⊇", "subsetneq": "⊊",
    "supsetneq": "⊋", "nsubseteq": "⊈", "sqsubset": "⊏", "sqsupset": "⊐",
    "sqsubseteq": "⊑", "sqsupseteq": "⊒", "in": "∈", "notin": "∉", "ni": "∋",
    "owns": "∋", "perp": "⊥", "parallel": "∥", "nparallel": "∦", "mid": "∣",
    "nmid": "∤", "models": "⊨", "vdash": "⊢", "dashv": "⊣", "vDash": "⊨",
    "asymp": "≍", "doteq": "≐", "bowtie": "⋈", "lesssim": "≲", "gtrsim": "≳",
    "nless": "≮", "ngtr": "≯", "nleq": "≰", "ngeq": "≱", "nsim": "≁", "ncong": "≇",
    "triangleq": "≜", "coloneqq": "≔", "eqqcolon": "≕", "coloneq": "≔",
    // arrows
    "to": "→", "rightarrow": "→", "leftarrow": "←", "gets": "←",
    "leftrightarrow": "↔", "Rightarrow": "⇒", "Leftarrow": "⇐", "Leftrightarrow": "⇔",
    "implies": "⟹", "impliedby": "⟸", "iff": "⟺", "mapsto": "↦",
    "longrightarrow": "⟶", "longleftarrow": "⟵", "longleftrightarrow": "⟷",
    "Longrightarrow": "⟹", "Longleftarrow": "⟸", "Longleftrightarrow": "⟺",
    "longmapsto": "⟼", "uparrow": "↑", "downarrow": "↓", "updownarrow": "↕",
    "Uparrow": "⇑", "Downarrow": "⇓", "Updownarrow": "⇕", "nearrow": "↗",
    "searrow": "↘", "swarrow": "↙", "nwarrow": "↖", "hookrightarrow": "↪",
    "hookleftarrow": "↩", "rightharpoonup": "⇀", "rightharpoondown": "⇁",
    "leftharpoonup": "↼", "leftharpoondown": "↽", "rightleftharpoons": "⇌",
    "leftrightharpoons": "⇋", "rightrightarrows": "⇉", "leftleftarrows": "⇇",
    "twoheadrightarrow": "↠", "rightsquigarrow": "⇝", "leadsto": "⇝",
    "xrightarrow": "→", "xleftarrow": "←",
    // misc symbols
    "infty": "∞", "partial": "∂", "nabla": "∇", "forall": "∀", "exists": "∃",
    "nexists": "∄", "emptyset": "∅", "varnothing": "∅", "neg": "¬", "lnot": "¬",
    "top": "⊤", "bot": "⊥", "angle": "∠", "measuredangle": "∡", "triangle": "△",
    "square": "□", "Box": "□", "blacksquare": "■", "lozenge": "◊", "clubsuit": "♣",
    "diamondsuit": "♢", "heartsuit": "♡", "spadesuit": "♠", "hbar": "ℏ", "hslash": "ℏ",
    "ell": "ℓ", "Re": "ℜ", "Im": "ℑ", "wp": "℘", "aleph": "ℵ", "beth": "ℶ",
    "gimel": "ℷ", "prime": "′", "degree": "°", "circledR": "®", "checkmark": "✓",
    "therefore": "∴", "because": "∵", "flat": "♭", "sharp": "♯", "natural": "♮",
    "imath": "ı", "jmath": "ȷ", "complement": "∁", "surd": "√", "dag": "†",
    "S": "§", "P": "¶", "copyright": "©", "pounds": "£", "euro": "€",
    "ldots": "…", "cdots": "⋯", "vdots": "⋮", "ddots": "⋱", "dots": "…",
    "dotsc": "…", "dotsb": "⋯", "dotsm": "⋯", "dotsi": "⋯", "dotso": "…",
    // delimiters
    "langle": "⟨", "rangle": "⟩", "lfloor": "⌊", "rfloor": "⌋", "lceil": "⌈",
    "rceil": "⌉", "lbrace": "{", "rbrace": "}", "lbrack": "[", "rbrack": "]",
    "vert": "|", "Vert": "‖", "lvert": "|", "rvert": "|", "lVert": "‖", "rVert": "‖",
    "backslash": "\\", "colon": ":", "ulcorner": "⌜", "urcorner": "⌝",
    "llcorner": "⌞", "lrcorner": "⌟",
    // operators written as words
    "liminf": "lim inf", "limsup": "lim sup", "injlim": "inj lim", "projlim": "proj lim",
]
