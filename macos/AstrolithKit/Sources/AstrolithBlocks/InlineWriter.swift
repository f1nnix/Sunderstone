// `RichText` → Markdown.
//
// Written plainly first, then read back: if the note would not read the same
// (a `*` the user typed as a star, a mark Markdown can't put there), the line
// is written again with escapes, then with other marks. The text itself is
// never lost; formatting Markdown has no way to write is.

public enum InlineWriter {
    public static func write(_ rich: RichText) -> String {
        let lines = rich.lines
        return lines.map(writeLine).joined(separator: "\n")
    }

    private static func writeLine(_ line: RichText) -> String {
        if line.isEmpty { return "" }
        let plain = emit(line, Style())
        if reads(plain, as: line) { return plain }
        for style in [Style(escapes: true), Style(escapes: true, otherItalic: true), Style(escapes: true, otherItalic: true, otherBold: true)] {
            let text = emit(line, style)
            if reads(text, as: line) { return text }
        }
        // Without the marks that can't be written here: on one run, then one
        // kind at a time.
        if line.runs.count <= 16 {
            for i in line.runs.indices where !line.runs[i].marks.isEmpty {
                var runs = line.runs
                runs[i].marks = runs[i].marks.intersection(.code)
                let less = RichText(runs)
                let text = emit(less, Style(escapes: true))
                if reads(text, as: less) { return text }
            }
        }
        for dropped in [Marks.italic, .highlight, .strike, .bold, [.bold, .italic, .strike, .highlight]] {
            let less = RichText(line.runs.map { Run($0.text, $0.marks.subtracting(dropped), span: $0.span) })
            let text = emit(less, Style(escapes: true))
            if reads(text, as: less) { return text }
        }
        return emit(line, Style(escapes: true))
    }

    private static func reads(_ source: String, as line: RichText) -> Bool {
        InlineParser.parse(source).text.means(line)
    }

    private struct Style {
        var escapes = false
        var otherItalic = false
        var otherBold = false
    }

    private enum Item: Equatable {
        case bold(String), italic(String), strike, highlight
        case code
        case wiki(target: String, plain: Bool)
        case link(destination: String)
        case raw

        var isHard: Bool {
            switch self {
            case .bold, .italic, .strike, .highlight: false
            case .code, .wiki, .link, .raw: true
            }
        }
        /// Nothing inside is syntax.
        var isVerbatim: Bool { self == .code || self == .raw }
    }

    private struct Interval {
        var item: Item
        var lo: Int
        var hi: Int
    }

    private static func emit(_ line: RichText, _ style: Style) -> String {
        var chars: [Character] = []
        var marks: [Marks] = []
        var hard: [Interval] = []
        for r in line.runs {
            let lo = chars.count
            chars.append(contentsOf: r.text)
            marks.append(contentsOf: repeatElement(r.marks, count: chars.count - lo))
            func extend(_ item: Item, same: (Item) -> Bool) {
                if let last = hard.last, last.hi == lo, same(last.item) { hard[hard.count - 1].hi = chars.count } else { hard.append(Interval(item: item, lo: lo, hi: chars.count)) }
            }
            switch r.span {
            case .raw: extend(.raw) { $0 == .raw }
            case .wiki(let target):
                extend(.wiki(target: target, plain: false)) { if case .wiki(target, _) = $0 { true } else { false } }
            case .link(let destination):
                extend(.link(destination: destination)) { $0 == .link(destination: destination) }
            case nil: break
            }
        }
        for i in hard.indices {
            if case .wiki(let target, _) = hard[i].item {
                hard[i].item = .wiki(target: target, plain: String(chars[hard[i].lo..<hard[i].hi]) == target)
            }
        }
        func isSpace(_ i: Int) -> Bool { chars[i] == " " || chars[i] == "\t" || chars[i] == "\u{A0}" }
        func spans(_ mark: Marks) -> [(Int, Int)] {
            var out: [(Int, Int)] = [], i = 0
            while i < chars.count {
                guard marks[i].contains(mark) else { i += 1; continue }
                var j = i
                while j < chars.count, marks[j].contains(mark) { j += 1 }
                out.append((i, j))
                i = j
            }
            return out
        }
        // Code inside a link stays inside it, and is cut at its edges.
        let links = hard
        for (lo, hi) in spans(.code) {
            for (a, b) in cut(lo, hi, at: links) where !links.contains(where: { $0.item == .raw && $0.lo <= a && b <= $0.hi }) {
                hard.append(Interval(item: .code, lo: a, hi: b))
            }
        }
        var soft: [Interval] = []
        func add(_ mark: Marks, _ make: (Int) -> Item) {
            for (lo, hi) in spans(mark) {
                for (a, b) in cut(lo, hi, at: hard) {
                    var a = a, b = b
                    while a < b, isSpace(a) { a += 1 }
                    while b > a, isSpace(b - 1) { b -= 1 }
                    // Part of a code span can't be bold.
                    if a >= b || hard.contains(where: { $0.item.isVerbatim && $0.lo <= a && b <= $0.hi && !($0.lo == a && $0.hi == b) }) { continue }
                    soft.append(Interval(item: make(a), lo: a, hi: b))
                }
            }
        }
        add(.bold) { .bold(marks[$0].contains(.underscoreBold) != style.otherBold ? "__" : "**") }
        add(.italic) { .italic(marks[$0].contains(.underscoreItalic) != style.otherItalic ? "_" : "*") }
        add(.strike) { _ in .strike }
        add(.highlight) { _ in .highlight }
        soft = nested(soft, isSpace: isSpace)

        // The longer one outside; at the same place, marks outside links.
        let all = (soft + hard).sorted {
            if $0.lo != $1.lo { return $0.lo < $1.lo }
            if $0.hi != $1.hi { return $0.hi > $1.hi }
            if $0.item.isHard != $1.item.isHard { return !$0.item.isHard }
            return $1.item == .code && $0.item != .code
        }
        var out = "", stack: [Interval] = [], next = 0
        for i in 0...chars.count {
            while let top = stack.last, top.hi == i {
                out += close(top.item, content: chars[top.lo..<top.hi])
                stack.removeLast()
            }
            guard i < chars.count else { break }
            while next < all.count, all[next].lo == i {
                out += open(all[next].item, content: chars[all[next].lo..<all[next].hi])
                stack.append(all[next])
                next += 1
            }
            if style.escapes, !stack.contains(where: { $0.item.isVerbatim }), special.contains(chars[i]) {
                if case .wiki = stack.last(where: { $0.item.isHard })?.item {} else { out += "\\" }
            }
            out.append(chars[i])
        }
        return out
    }

    private static let special: Set<Character> = ["\\", "`", "*", "_", "~", "=", "[", "]", "$", "%", "^", "!"]

    /// `lo..<hi` in pieces that don't cross the edge of any of `edges`.
    private static func cut(_ lo: Int, _ hi: Int, at edges: [Interval]) -> [(Int, Int)] {
        var points: Set<Int> = [lo, hi]
        for e in edges where e.lo < hi && lo < e.hi && !(lo <= e.lo && e.hi <= hi) && !(e.lo <= lo && hi <= e.hi) {
            if lo < e.lo { points.insert(e.lo) }
            if e.hi < hi { points.insert(e.hi) }
        }
        let p = points.sorted()
        return zip(p, p.dropFirst()).map { ($0, $1) }
    }

    /// Overlapping marks cut so that each is inside or outside every other.
    private static func nested(_ marks: [Interval], isSpace: (Int) -> Bool) -> [Interval] {
        var queue = marks.sorted { ($0.lo, -$0.hi) < ($1.lo, -$1.hi) }
        var out: [Interval] = []
        while !queue.isEmpty {
            let m = queue.removeFirst()
            if let c = out.first(where: { $0.lo < m.lo && m.lo < $0.hi && $0.hi < m.hi }) {
                var b = c.hi, a = c.hi
                while b > m.lo, isSpace(b - 1) { b -= 1 }
                while a < m.hi, isSpace(a) { a += 1 }
                if m.lo < b { queue.insert(Interval(item: m.item, lo: m.lo, hi: b), at: 0) }
                if a < m.hi { queue.append(Interval(item: m.item, lo: a, hi: m.hi)) }
                queue.sort { ($0.lo, -$0.hi) < ($1.lo, -$1.hi) }
            } else {
                out.append(m)
            }
        }
        return out
    }

    private static func open(_ item: Item, content: ArraySlice<Character>) -> String {
        switch item {
        case .bold(let d), .italic(let d): d
        case .strike: "~~"
        case .highlight: "=="
        case .code: fence(content) + (pads(content) ? " " : "")
        case .wiki(_, true): "[["
        case .wiki(let target, false): "[[" + target + "|"
        case .link: "["
        case .raw: ""
        }
    }

    private static func close(_ item: Item, content: ArraySlice<Character>) -> String {
        switch item {
        case .bold(let d), .italic(let d): d
        case .strike: "~~"
        case .highlight: "=="
        case .code: (pads(content) ? " " : "") + fence(content)
        case .wiki: "]]"
        case .link(let destination): "](" + destination + ")"
        case .raw: ""
        }
    }

    private static func fence(_ content: ArraySlice<Character>) -> String {
        var longest = 0, run = 0
        for c in content {
            run = c == "`" ? run + 1 : 0
            longest = max(longest, run)
        }
        return String(repeating: "`", count: longest + 1)
    }

    private static func pads(_ content: ArraySlice<Character>) -> Bool {
        content.first == "`" || content.last == "`" || (content.first == " " && content.last == " " && content.contains { $0 != " " })
    }
}
