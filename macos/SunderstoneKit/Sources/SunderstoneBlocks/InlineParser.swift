// Markdown inside a block → `RichText`.

import SunderstoneMarkdown

/// Text that only looks different: nothing in the source is hidden for it.
public struct Decoration: Hashable, Sendable {
    public enum Kind: Hashable, Sendable { case tag, url(String), blockID, html }
    public var kind: Kind
    /// In the shown text, UTF-16.
    public var range: Range<Int>
}

public struct ParsedText: Hashable, Sendable {
    public var text: RichText
    public var decorations: [Decoration]
}

public enum InlineParser {
    /// Parses a block's text (one or more lines). Block syntax at the start
    /// of a line (`# `, `- `) is plain text here: a block's type is known
    /// from its block, not from its text.
    public static func parse(_ source: String) -> ParsedText {
        // Most text has no syntax at all.
        if !source.utf8.contains(where: { triggers[Int($0)] }) {
            return ParsedText(text: RichText(source), decorations: [])
        }
        // A word in front of each line keeps the parser from seeing blocks.
        let lead = "x "
        var padded = ""
        padded.reserveCapacity(source.utf8.count + 16)
        var first = true
        for line in source.split(separator: "\n", omittingEmptySubsequences: false) {
            if !first { padded += "\n" }
            first = false
            padded += lead
            padded += line
        }
        let units = Array(padded.utf16)
        let doc = Markdown.parse(padded)
        var out = ParsedText(text: RichText(), decorations: [])
        for (n, line) in doc.lines.enumerated() {
            if n > 0 { out.text.append(Run("\n")) }
            parseLine(units, (line.range.lowerBound + 2)..<max(line.range.upperBound, line.range.lowerBound + 2), line.inlines, into: &out)
        }
        return out
    }

    /// Bytes that can start or be part of inline syntax.
    private static let triggers: [Bool] = {
        var t = [Bool](repeating: false, count: 256)
        for c in "\\`*_~=[]$%#<>^:!".utf8 { t[Int(c)] = true }
        return t
    }()

    private struct Cell: Equatable {
        var hidden = false
        var marks: Marks = []
        var span: Span?
        /// Tells links next to each other apart.
        var link = 0
    }

    private static func parseLine(_ units: [UInt16], _ range: Range<Int>, _ inlines: [Inline], into out: inout ParsedText) {
        let base = range.lowerBound
        if inlines.isEmpty {
            out.text.append(Run(String(decoding: units[range], as: UTF16.self)))
            return
        }
        var cells = [Cell](repeating: Cell(), count: range.count)
        func text(_ r: Range<Int>) -> String { String(decoding: units[r.clamped(to: range)], as: UTF16.self) }
        func each(_ r: Range<Int>, _ body: (inout Cell) -> Void) {
            for i in r.clamped(to: range) { body(&cells[i - base]) }
        }
        func hide(_ marks: [Range<Int>]) { for m in marks { each(m) { $0.hidden = true } } }

        var decorations: [(Decoration.Kind, Range<Int>)] = []
        var rawEnd = base
        for (n, inline) in inlines.enumerated() {
            // Inside syntax that shows as it is, nothing else applies.
            if inline.range.lowerBound < rawEnd { continue }
            let underscore = inline.range.lowerBound < range.upperBound && units[inline.range.lowerBound] == 0x5F
            switch inline.kind {
            case .strong:
                each(inline.content) { $0.marks.formUnion(underscore ? [.bold, .underscoreBold] : .bold) }
                hide(inline.marks)
            case .emphasis:
                each(inline.content) { $0.marks.formUnion(underscore ? [.italic, .underscoreItalic] : .italic) }
                hide(inline.marks)
            case .strike:
                each(inline.content) { $0.marks.formUnion(.strike) }
                hide(inline.marks)
            case .highlight:
                each(inline.content) { $0.marks.formUnion(.highlight) }
                hide(inline.marks)
            case .code:
                each(inline.content) { $0.marks.formUnion(.code) }
                hide(inline.marks)
            case .escape:
                hide(inline.marks)
            case .wikiLink(_, _, false) where !inline.content.isEmpty:
                let inner = (inline.range.lowerBound + 2)..<max(inline.range.upperBound - 2, inline.range.lowerBound + 2)
                let whole = text(inner)
                let target = inline.content == inner ? whole : text(inner.lowerBound..<max(inner.lowerBound, inline.content.lowerBound - 1))
                each(inline.content) { $0.span = .wiki(target: target); $0.link = n + 1 }
                hide(inline.marks)
            case .link where !inline.content.isEmpty:
                let destination = text(min(inline.content.upperBound + 2, inline.range.upperBound)..<max(inline.range.upperBound - 1, min(inline.content.upperBound + 2, inline.range.upperBound)))
                each(inline.content) { $0.span = .link(destination: destination); $0.link = n + 1 }
                hide(inline.marks)
            case .tag: decorations.append((.tag, inline.range))
            case .url(let url): decorations.append((.url(url), inline.range))
            case .blockId: decorations.append((.blockID, inline.range))
            case .html: decorations.append((.html, inline.range))
            case .math, .comment, .wikiLink, .link, .image, .autolink, .footnoteRef, .inlineFootnote:
                each(inline.range) { $0.span = .raw }
                rawEnd = inline.range.upperBound
            }
        }

        let shownBase = out.text.length
        var shown = [Int](repeating: 0, count: range.count + 1)
        var count = 0, i = 0
        while i < cells.count {
            shown[i] = count
            if cells[i].hidden { i += 1; continue }
            var j = i + 1
            while j < cells.count, cells[j] == cells[i] { shown[j] = count + j - i; j += 1 }
            out.text.append(Run(text((base + i)..<(base + j)), cells[i].marks, span: cells[i].span))
            count += j - i
            i = j
        }
        shown[cells.count] = count
        for (kind, r) in decorations {
            let c = r.clamped(to: range)
            let lo = shown[c.lowerBound - base], hi = shown[c.upperBound - base]
            if lo < hi { out.decorations.append(Decoration(kind: kind, range: (shownBase + lo)..<(shownBase + hi))) }
        }
    }
}
