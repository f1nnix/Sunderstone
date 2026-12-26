import Foundation
import SunderstoneMarkdown
import Testing

// ----- helpers ---------------------------------------------------------------

/// The text of a UTF-16 range.
func slice(_ text: String, _ r: Range<Int>) -> String {
    let u = Array(text.utf16)
    return String(decoding: u[r], as: UTF16.self)
}

/// Structural invariants every parse result must satisfy; returns the first
/// violation.
func invariantViolation(_ text: String, _ d: Document) -> String? {
    let u = Array(text.utf16)
    func boundary(_ i: Int) -> Bool {
        i <= 0 || i >= u.count || !(u[i - 1] & 0xFC00 == 0xD800 && u[i] & 0xFC00 == 0xDC00)
    }
    if d.lines.isEmpty { return "no lines" }
    var pos = 0
    for (i, l) in d.lines.enumerated() {
        var ctx: String { "line \(i) \(l) of \(String(text.prefix(200)).debugDescription)" }
        guard l.range.lowerBound == pos else { return "line start \(ctx)" }
        guard l.range.upperBound <= u.count else { return "line end \(ctx)" }
        if u[l.range].contains(0x0A) { return "newline in line \(ctx)" }
        pos = l.range.upperBound + 1
        func within(_ r: Range<Int>, _ what: String) -> String? {
            if !(r.lowerBound >= l.range.lowerBound && r.upperBound <= l.range.upperBound) {
                return "\(what) \(r) outside line \(l.range): \(ctx)"
            }
            if !(boundary(r.lowerBound) && boundary(r.upperBound)) { return "\(what) \(r) splits a surrogate pair: \(ctx)" }
            return nil
        }
        if let v = within(l.content, "content") { return v }
        if let q = l.quote {
            if let v = within(q.range, "quote") { return v }
            if q.depth < 1 || q.range.lowerBound != l.range.lowerBound { return "quote \(ctx)" }
            if l.content.lowerBound < q.range.upperBound { return "content before quote prefix: \(ctx)" }
        }
        if (l.kind == .listItem) != (l.list != nil) { return "list marker \(ctx)" }
        if let m = l.list {
            for (r, w) in [(m.indent, "indent"), (m.marker, "marker"), (m.prefix, "prefix")] {
                if let v = within(r, w) { return v }
            }
            if m.prefix.upperBound != l.content.lowerBound { return "prefix end \(ctx)" }
            if !(m.indent.upperBound <= m.marker.lowerBound && m.marker.upperBound <= m.prefix.upperBound) { return "marker order \(ctx)" }
            if let t = m.task {
                if let v = within(t.range, "task") { return v }
                if !(t.range.lowerBound >= m.marker.upperBound && t.range.upperBound <= m.prefix.upperBound) { return "task \(ctx)" }
            }
        }
        switch l.kind {
        case .heading(let level, let marker, let closing):
            if !(1...6).contains(level) { return "level \(ctx)" }
            if let v = within(marker, "heading marker") { return v }
            if marker.upperBound != l.content.lowerBound { return "heading marker end \(ctx)" }
            if let c = closing {
                if let v = within(c, "closing") { return v }
                if c.lowerBound < l.content.upperBound { return "closing \(ctx)" }
            }
        case .calloutHeader(_, _, let marker, let title):
            if let v = within(marker, "callout marker") ?? within(title, "callout title") { return v }
            if marker.upperBound > title.lowerBound || title != l.content { return "callout \(ctx)" }
        case .math(let tex):
            if let v = within(tex, "tex") { return v }
        case .frontmatter(let key, let value, let item):
            for r in [key, value, item].compactMap({ $0 }) {
                if let v = within(r, "frontmatter") { return v }
            }
        case .tableRow(_, let cells, let pipes):
            if cells.isEmpty { return "no cells \(ctx)" }
            for c in cells {
                if let v = within(c, "cell") { return v }
            }
            for p in pipes {
                if let v = within(p, "pipe") { return v }
                if p.count != 1 || u[p.lowerBound] != 0x7C { return "pipe \(ctx)" }
            }
            for k in 1..<max(cells.count, 1) where cells[k - 1].upperBound > cells[k].lowerBound { return "cells \(ctx)" }
        case .footnoteDef(let label):
            if let v = within(label, "label") { return v }
            if label.upperBound != l.content.lowerBound { return "label end \(ctx)" }
        default:
            break
        }
        var last = 0
        for x in l.inlines {
            if let v = within(x.range, "inline") { return v }
            if x.range.lowerBound < last { return "inlines unsorted: \(ctx)" }
            last = x.range.lowerBound
            if !(x.content.lowerBound >= x.range.lowerBound && x.content.upperBound <= x.range.upperBound) {
                return "content outside inline \(x): \(ctx)"
            }
            if !(boundary(x.content.lowerBound) && boundary(x.content.upperBound)) { return "inline content boundary \(ctx)" }
            var mlast = x.range.lowerBound
            for m in x.marks {
                if !(m.lowerBound >= mlast && m.upperBound <= x.range.upperBound) { return "mark \(m) of \(x): \(ctx)" }
                if !(boundary(m.lowerBound) && boundary(m.upperBound)) { return "mark boundary \(ctx)" }
                mlast = m.upperBound
            }
        }
        for (a, x) in l.inlines.enumerated() {
            for y in l.inlines[(a + 1)...] {
                let disjoint = x.range.upperBound <= y.range.lowerBound || y.range.upperBound <= x.range.lowerBound
                let nested =
                    (x.range.lowerBound <= y.range.lowerBound && y.range.upperBound <= x.range.upperBound)
                    || (y.range.lowerBound <= x.range.lowerBound && x.range.upperBound <= y.range.upperBound)
                if !(disjoint || nested) { return "overlapping inlines \(x) \(y): \(ctx)" }
            }
        }
        if let b = l.block {
            if !(b < d.blocks.count && d.blocks[b].lines.contains(i)) { return "block index \(ctx)" }
        }
    }
    if pos != u.count + 1 { return "lines don't cover the text" }
    for (k, b) in d.blocks.enumerated() {
        if !(b.lines.lowerBound < b.lines.upperBound && b.lines.upperBound <= d.lines.count) { return "block \(k) lines" }
        if b.range.lowerBound != d.lines[b.lines.lowerBound].range.lowerBound { return "block \(k) start" }
        if b.range.upperBound != d.lines[b.lines.upperBound - 1].range.upperBound { return "block \(k) end" }
        for j in b.lines {
            guard let owner = d.lines[j].block else { return "block member without block index: block \(k) line \(j)" }
            let o = d.blocks[owner].lines
            if !(owner == k || (o.lowerBound <= b.lines.lowerBound && b.lines.upperBound <= o.upperBound)) {
                return "block \(k) line \(j)"
            }
        }
    }
    return nil
}

/// Parse and check the invariants.
func doc(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) -> Document {
    let d = Markdown.parse(text)
    let v = invariantViolation(text, d)
    #expect(v == nil, sourceLocation: sourceLocation)
    return d
}

/// An inline's kind with its full text and content text.
struct Span: Equatable, CustomStringConvertible {
    var kind: InlineKind
    var text: String
    var content: String

    init(_ kind: InlineKind, _ text: String, _ content: String) {
        self.kind = kind
        self.text = text
        self.content = content
    }

    var description: String { "(\(kind), \(text.debugDescription), \(content.debugDescription))" }
}

/// Inline kinds with their full text and content text for a one-line paragraph.
func spans(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) -> [Span] {
    let d = doc(text, sourceLocation: sourceLocation)
    return d.lines[0].inlines.map { Span($0.kind, slice(text, $0.range), slice(text, $0.content)) }
}

func marks(_ text: String, _ idx: Int, sourceLocation: SourceLocation = #_sourceLocation) -> [String] {
    let d = doc(text, sourceLocation: sourceLocation)
    return d.lines[0].inlines[idx].marks.map { slice(text, $0) }
}

func kindsOf(_ text: String, sourceLocation: SourceLocation = #_sourceLocation) -> [InlineKind] {
    spans(text, sourceLocation: sourceLocation).map(\.kind)
}

// ----- pattern helpers -------------------------------------------------------

extension LineKind {
    var heading: (level: Int, marker: Range<Int>, closing: Range<Int>?)? {
        if case let .heading(l, m, c) = self { (l, m, c) } else { nil }
    }
    var frontmatter: (key: Range<Int>?, value: Range<Int>?, item: Range<Int>?)? {
        if case let .frontmatter(k, v, i) = self { (k, v, i) } else { nil }
    }
    var tableRow: (header: Bool, cells: [Range<Int>], pipes: [Range<Int>])? {
        if case let .tableRow(h, c, p) = self { (h, c, p) } else { nil }
    }
    var callout: (callout: String, fold: Character?, marker: Range<Int>, title: Range<Int>)? {
        if case let .calloutHeader(c, f, m, t) = self { (c, f, m, t) } else { nil }
    }
    var tex: Range<Int>? {
        if case let .math(t) = self { t } else { nil }
    }
    var footnoteLabel: Range<Int>? {
        if case let .footnoteDef(l) = self { l } else { nil }
    }
    var isEmbed: Bool {
        if case .embed = self { true } else { false }
    }
    var isClosingFence: Bool {
        if case .codeFence(open: false, _) = self { true } else { false }
    }
    var isOpeningFence: Bool {
        if case .codeFence(open: true, _) = self { true } else { false }
    }
}

extension InlineKind {
    var isWikiLink: Bool {
        if case .wikiLink = self { true } else { false }
    }
    var isImage: Bool {
        if case .image = self { true } else { false }
    }
    var isAutolink: Bool {
        if case .autolink = self { true } else { false }
    }
}

extension BlockKind {
    var isMath: Bool {
        if case .math = self { true } else { false }
    }
    var isTable: Bool {
        if case .table = self { true } else { false }
    }
}

/// The SampleVault notes, found by walking up from this file.
func sampleVault() -> [(path: String, text: String)] {
    var dir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    var root: URL? = nil
    for _ in 0..<8 {
        let candidate = dir.appendingPathComponent("SampleVault")
        if FileManager.default.fileExists(atPath: candidate.path) {
            root = candidate
            break
        }
        dir = dir.deletingLastPathComponent()
    }
    guard let root else { return [] }
    var out: [(String, String)] = []
    if let e = FileManager.default.enumerator(at: root.resolvingSymlinksInPath(), includingPropertiesForKeys: nil) {
        for case let url as URL in e where url.pathExtension == "md" {
            if let t = try? String(contentsOf: url, encoding: .utf8) { out.append((url.path, t)) }
        }
    }
    return out.sorted { $0.0 < $1.0 }
}

/// How much longer timed work may take: the iOS simulator's debug builds,
/// beside the other tests, parse several times slower than macOS.
#if os(iOS)
let timeScale: Double = 4
#else
let timeScale: Double = 1
#endif
