import AppKit

/// Small TeX-to-attributed-string renderer for inline and display math.
/// Supports the common subset used in notes: Greek letters and operators, ^/_ scripts,
/// \frac, \sqrt, \text / \mathrm / \mathbf / \mathbb / \mathcal, \left/\right, spacing commands.
enum MathRenderer {
    private static let symbols: [String: String] = [
        "alpha": "α", "beta": "β", "gamma": "γ", "delta": "δ", "epsilon": "ϵ", "varepsilon": "ε", "zeta": "ζ", "eta": "η",
        "theta": "θ", "vartheta": "ϑ", "iota": "ι", "kappa": "κ", "lambda": "λ", "mu": "μ", "nu": "ν", "xi": "ξ", "pi": "π",
        "varpi": "ϖ", "rho": "ρ", "varrho": "ϱ", "sigma": "σ", "varsigma": "ς", "tau": "τ", "upsilon": "υ", "phi": "ϕ",
        "varphi": "φ", "chi": "χ", "psi": "ψ", "omega": "ω",
        "Gamma": "Γ", "Delta": "Δ", "Theta": "Θ", "Lambda": "Λ", "Xi": "Ξ", "Pi": "Π", "Sigma": "Σ", "Upsilon": "Υ",
        "Phi": "Φ", "Psi": "Ψ", "Omega": "Ω",
        "infty": "∞", "partial": "∂", "nabla": "∇", "forall": "∀", "exists": "∃", "nexists": "∄", "emptyset": "∅",
        "varnothing": "∅", "in": "∈", "notin": "∉", "ni": "∋", "subset": "⊂", "supset": "⊃", "subseteq": "⊆", "supseteq": "⊇",
        "cup": "∪", "cap": "∩", "setminus": "∖", "land": "∧", "lor": "∨", "wedge": "∧", "vee": "∨", "neg": "¬", "lnot": "¬",
        "int": "∫", "iint": "∬", "iiint": "∭", "oint": "∮", "sum": "∑", "prod": "∏", "coprod": "∐",
        "pm": "±", "mp": "∓", "times": "×", "div": "÷", "cdot": "·", "ast": "∗", "star": "⋆", "circ": "∘", "bullet": "•",
        "oplus": "⊕", "otimes": "⊗", "odot": "⊙",
        "leq": "≤", "le": "≤", "geq": "≥", "ge": "≥", "neq": "≠", "ne": "≠", "approx": "≈", "equiv": "≡", "sim": "∼",
        "simeq": "≃", "cong": "≅", "propto": "∝", "ll": "≪", "gg": "≫", "perp": "⊥", "parallel": "∥", "mid": "∣",
        "to": "→", "rightarrow": "→", "leftarrow": "←", "gets": "←", "leftrightarrow": "↔", "Rightarrow": "⇒",
        "Leftarrow": "⇐", "Leftrightarrow": "⇔", "implies": "⟹", "iff": "⟺", "mapsto": "↦", "uparrow": "↑",
        "downarrow": "↓", "longrightarrow": "⟶", "longleftarrow": "⟵",
        "ldots": "…", "cdots": "⋯", "vdots": "⋮", "ddots": "⋱", "dots": "…",
        "angle": "∠", "triangle": "△", "square": "□", "degree": "°", "prime": "′", "hbar": "ℏ", "ell": "ℓ", "Re": "ℜ", "Im": "ℑ",
        "aleph": "ℵ", "langle": "⟨", "rangle": "⟩", "lfloor": "⌊", "rfloor": "⌋", "lceil": "⌈", "rceil": "⌉",
        "lbrace": "{", "rbrace": "}", "{": "{", "}": "}", "|": "‖", "%": "%", "$": "$", "#": "#", "&": "&", "_": "_",
        "sin": "sin", "cos": "cos", "tan": "tan", "cot": "cot", "sec": "sec", "csc": "csc", "log": "log", "ln": "ln",
        "exp": "exp", "lim": "lim", "max": "max", "min": "min", "sup": "sup", "inf": "inf", "det": "det", "arg": "arg",
        "deg": "deg", "dim": "dim", "gcd": "gcd", "arcsin": "arcsin", "arccos": "arccos", "arctan": "arctan",
        "sinh": "sinh", "cosh": "cosh", "tanh": "tanh", "mod": "mod", "bmod": "mod",
    ]
    private static let functionNames: Set<String> = ["sin", "cos", "tan", "cot", "sec", "csc", "log", "ln", "exp", "lim", "max", "min",
                                                     "sup", "inf", "det", "arg", "deg", "dim", "gcd", "arcsin", "arccos", "arctan",
                                                     "sinh", "cosh", "tanh", "mod", "bmod"]
    private static let spacing: [String: String] = [",": "\u{2009}", ":": "\u{205F}", ";": "\u{2005}", "!": "", " ": " ",
                                                    "quad": "\u{2003}", "qquad": "\u{2003}\u{2003}", "enspace": "\u{2002}"]
    private static let ignored: Set<String> = ["left", "right", "big", "Big", "bigg", "Bigg", "bigl", "bigr", "Bigl", "Bigr",
                                               "displaystyle", "textstyle", "limits", "nolimits", "middle"]
    private static let blackboard: [Character: String] = ["R": "ℝ", "N": "ℕ", "Z": "ℤ", "Q": "ℚ", "C": "ℂ", "P": "ℙ", "H": "ℍ", "E": "𝔼"]

    private struct Style {
        var size: CGFloat
        var offset: CGFloat
        var italic = true
        var bold = false
        var color: NSColor
        var family: String
    }

    static func render(_ tex: String, font: NSFont, color: NSColor) -> NSAttributedString {
        var p = Parser(Array(tex))
        let out = NSMutableAttributedString()
        let base = Style(size: font.pointSize, offset: 0, color: color, family: "Times New Roman")
        p.renderSequence(into: out, style: base, until: nil)
        return out
    }

    private struct Parser {
        let c: [Character]
        var i = 0
        init(_ c: [Character]) { self.c = c }

        func font(_ s: Style, upright: Bool = false) -> NSFont {
            var f = NSFont(name: s.family, size: s.size) ?? NSFont.systemFont(ofSize: s.size)
            var traits: NSFontDescriptor.SymbolicTraits = []
            if s.italic && !upright { traits.insert(.italic) }
            if s.bold { traits.insert(.bold) }
            if !traits.isEmpty { f = f.adding(traits) }
            return f
        }

        func emit(_ text: String, _ s: Style, into out: NSMutableAttributedString, upright: Bool = false) {
            guard !text.isEmpty else { return }
            out.append(NSAttributedString(string: text, attributes: [.font: font(s, upright: upright), .foregroundColor: s.color, .baselineOffset: s.offset]))
        }

        mutating func readCommand() -> String {
            var name = ""
            if i < c.count, !c[i].isLetter { name = String(c[i]); i += 1; return name }
            while i < c.count, c[i].isLetter { name.append(c[i]); i += 1 }
            return name
        }

        mutating func readRawGroup() -> String {
            skipSpaces()
            guard i < c.count else { return "" }
            if c[i] == "{" {
                var depth = 0
                var s = ""
                while i < c.count {
                    if c[i] == "{" { depth += 1; if depth == 1 { i += 1; continue } }
                    if c[i] == "}" { depth -= 1; if depth == 0 { i += 1; break } }
                    s.append(c[i]); i += 1
                }
                return s
            }
            let ch = c[i]
            i += 1
            return String(ch)
        }

        mutating func skipSpaces() { while i < c.count, c[i] == " " || c[i] == "\n" || c[i] == "\t" { i += 1 } }

        /// Renders one argument (a {group} or single token).
        mutating func renderArgument(into out: NSMutableAttributedString, style: Style) {
            skipSpaces()
            guard i < c.count else { return }
            if c[i] == "{" {
                i += 1
                renderSequence(into: out, style: style, until: "}")
            } else {
                renderAtom(into: out, style: style)
            }
        }

        mutating func renderSequence(into out: NSMutableAttributedString, style: Style, until end: Character?) {
            while i < c.count {
                if let end, c[i] == end { i += 1; return }
                renderAtom(into: out, style: style)
            }
        }

        mutating func renderAtom(into out: NSMutableAttributedString, style s: Style) {
            guard i < c.count else { return }
            let ch = c[i]
            switch ch {
            case " ", "\n", "\t":
                i += 1
            case "{":
                i += 1
                renderSequence(into: out, style: s, until: "}")
            case "}":
                i += 1
            case "^", "_":
                i += 1
                var sub = s
                sub.size = s.size * 0.7
                sub.offset = s.offset + (ch == "^" ? s.size * 0.42 : -s.size * 0.22)
                renderArgument(into: out, style: sub)
            case "\\":
                i += 1
                let name = readCommand()
                renderCommand(name, into: out, style: s)
            case "=", "<", ">", "+", "−", "-", "→":
                i += 1
                let sym = ch == "-" ? "−" : String(ch)
                let last = out.string.last
                let unary = (ch == "-" || ch == "+") && (last == nil || "([{=,".contains(last!) || last == "\u{2005}")
                emit(unary ? sym : "\u{2005}\(sym)\u{2005}", s, into: out, upright: true)
            case "&":
                i += 1
                emit("\u{2003}", s, into: out)
            default:
                i += 1
                if ch.isLetter { emit(String(ch), s, into: out) } else { emit(String(ch), s, into: out, upright: true) }
            }
        }

        mutating func renderCommand(_ name: String, into out: NSMutableAttributedString, style s: Style) {
            if name == "\\" { emit("  ", s, into: out); return }
            if let sp = MathRenderer.spacing[name] { emit(sp, s, into: out); return }
            if MathRenderer.ignored.contains(name) {
                // \left( → (
                skipSpaces()
                if (name == "left" || name == "right" || name.hasPrefix("big") || name.hasPrefix("Big")), i < c.count {
                    if c[i] == "\\" { i += 1; let n = readCommand(); if n != "." { renderCommand(n, into: out, style: s) } }
                    else if c[i] == "." { i += 1 }
                    else { emit(String(c[i]), s, into: out, upright: true); i += 1 }
                }
                return
            }
            switch name {
            case "frac", "dfrac", "tfrac":
                var num = s
                num.size = s.size * 0.75
                num.offset = s.offset + s.size * 0.38
                var den = s
                den.size = s.size * 0.75
                den.offset = s.offset - s.size * 0.12
                renderArgument(into: out, style: num)
                emit("⁄", s, into: out, upright: true)
                renderArgument(into: out, style: den)
            case "sqrt":
                skipSpaces()
                if i < c.count, c[i] == "[" {
                    var idx = ""
                    i += 1
                    while i < c.count, c[i] != "]" { idx.append(c[i]); i += 1 }
                    i += 1
                    var small = s
                    small.size = s.size * 0.6
                    small.offset = s.offset + s.size * 0.45
                    emit(idx, small, into: out, upright: true)
                }
                emit("√", s, into: out, upright: true)
                let inner = NSMutableAttributedString()
                renderArgument(into: inner, style: s)
                if inner.length > 1 {
                    emit("(", s, into: out, upright: true)
                    out.append(inner)
                    emit(")", s, into: out, upright: true)
                } else {
                    out.append(inner)
                }
            case "text", "textrm", "mathrm", "operatorname", "textit", "mbox":
                var t = s
                t.italic = name == "textit"
                t.family = name == "operatorname" || name == "mathrm" ? "Times New Roman" : "Helvetica Neue"
                let raw = readRawGroup()
                emit(raw, t, into: out, upright: name != "textit")
            case "mathbf", "textbf", "boldsymbol":
                var t = s
                t.bold = true
                renderArgument(into: out, style: t)
            case "mathbb":
                let raw = readRawGroup()
                emit(String(raw.map { MathRenderer.blackboard[$0] ?? String($0) }.joined()), s, into: out, upright: true)
            case "mathcal", "mathscr":
                let raw = readRawGroup()
                var t = s
                t.family = "Apple Chancery"
                emit(raw, t, into: out, upright: true)
            case "overline", "bar", "hat", "vec", "tilde", "dot", "underline", "widehat", "widetilde":
                let inner = NSMutableAttributedString()
                renderArgument(into: inner, style: s)
                let mark: String
                switch name {
                case "hat", "widehat": mark = "\u{0302}"
                case "vec": mark = "\u{20D7}"
                case "tilde", "widetilde": mark = "\u{0303}"
                case "dot": mark = "\u{0307}"
                case "underline": mark = "\u{0332}"
                default: mark = "\u{0305}"
                }
                let m = NSMutableAttributedString()
                inner.enumerateAttributes(in: NSRange(location: 0, length: inner.length)) { attrs, r, _ in
                    let str = (inner.string as NSString).substring(with: r)
                    m.append(NSAttributedString(string: str.map { String($0) + mark }.joined(), attributes: attrs))
                }
                out.append(m)
            case "begin", "end":
                _ = readRawGroup()
                if name == "begin" { emit(" ", s, into: out) }
            default:
                if let sym = MathRenderer.symbols[name] {
                    if MathRenderer.functionNames.contains(name) {
                        emit(sym, s, into: out, upright: true)
                        emit("\u{2009}", s, into: out)
                    } else if ["int", "iint", "iiint", "oint", "sum", "prod", "coprod"].contains(name) {
                        var big = s
                        big.size = s.size * 1.25
                        big.offset = s.offset - s.size * 0.1
                        emit(sym, big, into: out, upright: true)
                    } else if ["leq", "le", "geq", "ge", "neq", "ne", "approx", "equiv", "sim", "to", "rightarrow", "Rightarrow", "implies",
                                "iff", "in", "notin", "subset", "subseteq", "pm", "times", "cdot", "leftarrow", "mapsto", "cup", "cap"].contains(name) {
                        emit("\u{2005}\(sym)\u{2005}", s, into: out, upright: true)
                    } else {
                        emit(sym, s, into: out, upright: !(sym.count == 1 && sym.first!.isLetter))
                    }
                } else {
                    emit(name, s, into: out, upright: true)
                }
            }
        }
    }
}
