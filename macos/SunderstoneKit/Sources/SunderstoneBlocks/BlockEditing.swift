// What the keys do to blocks. No views here: every function takes a place,
// changes the document and says where the user is afterwards.

import Foundation

public struct Edit: Sendable {
    public var change: BlockChange
    public var place: Place

    public init(change: BlockChange, place: Place) {
        self.change = change
        self.place = place
    }
}

extension RichText {
    /// The text with `range` replaced.
    public func replacing(_ range: Range<Int>, with new: RichText) -> RichText {
        var out = slice(0..<range.lowerBound)
        out.append(new)
        out.append(slice(range.upperBound..<length))
        return out
    }

    /// Formatting shared by all of `range`.
    public func marks(in range: Range<Int>) -> Marks {
        let runs = slice(range).runs.filter { !$0.text.allSatisfy(\.isWhitespace) }
        guard let first = runs.first else { return [] }
        return runs.dropFirst().reduce(first.marks.formatting) { $0.intersection($1.marks) }
    }

    /// Adds `mark` to `range`, or takes it off when all of it has it.
    public func toggling(_ mark: Marks, in range: Range<Int>) -> RichText {
        let on = !marks(in: range).contains(mark)
        let styled = RichText(slice(range).runs.map { r in
            var m = r.marks
            if on { m.insert(mark) } else { m.subtract(mark) }
            if mark == .bold { m.remove(.underscoreBold) }
            if mark == .italic { m.remove(.underscoreItalic) }
            return Run(r.text, m, span: r.span)
        })
        return replacing(range, with: styled)
    }

    /// `range` as a link, or no longer one.
    public func linking(_ range: Range<Int>, to span: Span?) -> RichText {
        replacing(range, with: RichText(slice(range).runs.map { Run($0.text, $0.marks, span: span) }))
    }
}

extension BlockDocument {
    private func edit(_ range: Range<Int>, _ new: [NoteBlock], before: Place?, after: Place) -> Edit {
        Edit(change: replace(range, with: new, before: before, after: after), place: after)
    }

    private func caret(_ b: NoteBlock, _ at: Int) -> Place { .text(b.id, at..<at) }

    /// The type a block started after one of this type has.
    private static func following(_ type: BlockType) -> BlockType {
        switch type {
        case .bullet, .ordered: type
        case .task: .task(" ")
        default: .paragraph
        }
    }

    /// Only the user goes somewhere else.
    private func go(_ place: Place) -> Edit { Edit(change: BlockChange(at: bodyStart, old: [], new: []), place: place) }

    /// Where the first words after the name are written.
    private var firstText: Place {
        let b = blocks[min(textStart, blocks.count - 1)]
        return b.type.isEditable ? caret(b, 0) : .blocks(anchor: b.id, head: b.id)
    }

    // MARK: Return

    /// Return in the name: what is after the caret starts the text.
    private func breakTitle(_ selection: Range<Int>, before: Place?) -> Edit {
        var b = blocks[0]
        let t = RichText(b.text), at = textStart
        let left = t.slice(0..<selection.lowerBound).string, right = t.slice(selection.upperBound..<t.length).string
        // A name isn't pushed away from its place.
        if left.isEmpty, selection.isEmpty, !right.isEmpty { return go(firstText) }
        let empty = at < blocks.count && blocks[at].type == .paragraph && blocks[at].text.isEmpty
        b.setText(left)
        if right.isEmpty, empty {
            let next = caret(blocks[at], 0)
            return selection.isEmpty ? go(next) : edit(0..<1, [b], before: before, after: next)
        }
        var new = empty ? blocks[at] : NoteBlock(.paragraph)
        new.setRich(RichText(right))
        if selection.isEmpty, right.isEmpty { return edit(at..<at, [new], before: before, after: caret(new, 0)) }
        return edit(0..<(empty ? at + 1 : at), [b] + blocks[1..<at] + [new], before: before, after: caret(new, 0))
    }

    /// Return with `selection` in block `i`.
    public func breakBlock(_ i: Int, _ selection: Range<Int>, before: Place?) -> Edit {
        var b = blocks[i]
        if b.type == .title { return breakTitle(selection, before: before) }
        let rich = b.type.isRich ? b.parsed.text : RichText(b.text)
        switch b.type {
        case .quote, .callout, .code, .math, .comment, .frontmatter, .other:
            // Lines of one block. An empty last line leaves it.
            if selection.lowerBound == rich.length, rich.length > 0, rich.string.hasSuffix("\n") {
                let kept = rich.slice(0..<(rich.length - 1))
                if b.type.isRich { b.setRich(kept) } else { b.setText(kept.string) }
                let new = NoteBlock(.paragraph)
                return edit(i..<(i + 1), [b, new], before: before, after: caret(new, 0))
            }
            if b.text.isEmpty, b.type == .quote {
                b.setType(.paragraph)
                return edit(i..<(i + 1), [b], before: before, after: caret(b, 0))
            }
            let text = rich.replacing(selection, with: RichText("\n"))
            if b.type.isRich { b.setRich(text) } else { b.setText(text.string) }
            return edit(i..<(i + 1), [b], before: before, after: caret(b, selection.lowerBound + 1))
        default:
            break
        }
        // Return on an empty item leaves the list.
        if rich.isEmpty, b.type.isList {
            if b.depth > 0, let change = nest(i..<(i + 1), by: -1, place: before) { return Edit(change: change, place: caret(b, 0)) }
            b.setType(.paragraph)
            return edit(i..<(i + 1), [b], before: before, after: caret(b, 0))
        }
        let left = rich.slice(0..<selection.lowerBound), right = rich.slice(selection.upperBound..<rich.length)
        // After a folded item comes the next one, not one inside it.
        if b.type.isList, isFolded(i), selection.isEmpty, right.isEmpty {
            var new = NoteBlock(Self.following(b.type), depth: b.depth)
            new.adoptPlace(of: b)
            let end = under(i).upperBound
            return edit(end..<end, [new], before: before, after: caret(new, 0))
        }
        if left.isEmpty, !right.isEmpty {
            // The block goes down as it is; a new one appears above.
            var above = NoteBlock(Self.following(b.type), depth: b.depth)
            above.adoptPlace(of: b)
            if selection.count > 0 { b.setRich(right) }
            return edit(i..<(i + 1), [above, b], before: before, after: caret(b, 0))
        }
        var new = NoteBlock(Self.following(b.type), depth: b.depth)
        new.adoptPlace(of: b)
        // The new item becomes the first one under this item.
        if b.type.isList, i + 1 < blocks.count, blocks[i + 1].depth > b.depth, right.isEmpty, blocks[i + 1].type.isList {
            new = NoteBlock(Self.following(blocks[i + 1].type), depth: blocks[i + 1].depth)
            new.adoptPlace(of: blocks[i + 1])
        }
        new.setRich(right)
        b.setRich(left)
        return edit(i..<(i + 1), [b, new], before: before, after: caret(new, 0))
    }

    // MARK: Delete

    /// Backspace at the start of block `i`. nil: nothing to do.
    public func deleteAtStart(_ i: Int, before: Place?) -> Edit? {
        var b = blocks[i]
        if b.type == .title { return nil }
        if b.type.isList || b.depth > 0 {
            if b.depth > 0, let change = nest(i..<(i + 1), by: -1, place: before) { return Edit(change: change, place: caret(b, 0)) }
            b.setType(.paragraph)
            return edit(i..<(i + 1), [b], before: before, after: caret(b, 0))
        }
        switch b.type {
        case .heading, .quote, .callout:
            b.setType(.paragraph)
            return edit(i..<(i + 1), [b], before: before, after: caret(b, 0))
        case .paragraph:
            guard i > 0 else { return nil }
            return join(i - 1, before: before)
        default:
            guard b.text.isEmpty else { return nil }
            let new = NoteBlock(.paragraph)
            return edit(i..<(i + 1), [new], before: before, after: caret(new, 0))
        }
    }

    /// Delete at the end of block `i`.
    public func deleteAtEnd(_ i: Int, before: Place?) -> Edit? {
        i + 1 < blocks.count ? join(i, before: before) : nil
    }

    /// Blocks `i` and `i + 1` as one.
    private func join(_ i: Int, before: Place?) -> Edit? {
        var a = blocks[i]
        let b = blocks[i + 1]
        if a.type == .title {
            let end = caret(a, a.text.utf16.count)
            // The note's only line stays where it is.
            if b.text.isEmpty, b.type.isEditable, blocks.count == 2 { return go(end) }
            // Words go up into the name, as long as it's still one for a file.
            if b.type == .paragraph, !b.text.isEmpty {
                let words = b.parsed.text
                guard words.runs.allSatisfy({ $0.span == nil && $0.marks.formatting.isEmpty }), !words.string.contains("\n"), (a.text + words.string).utf8.count <= Self.longestTitle else { return go(end) }
                a.setText(a.text + words.string)
                return edit(0..<2, [a], before: before, after: end)
            }
            guard b.type.isEditable, b.text.isEmpty else { return go(end) }
        }
        if b.type.isEditable, b.text.isEmpty {
            let place = a.type.isEditable ? caret(a, a.parsed.text.length) : .blocks(anchor: a.id, head: a.id)
            return edit((i + 1)..<(i + 2), [], before: before, after: place)
        }
        if a.type == .paragraph, a.text.isEmpty { return edit(i..<(i + 1), [], before: before, after: caret(b, 0)) }
        guard a.type.isRich, b.type.isRich else { return nil }
        var rich = a.parsed.text
        let at = rich.length
        rich.append(b.parsed.text)
        a.setRich(rich)
        return edit(i..<(i + 2), [a], before: before, after: caret(a, at))
    }

    /// A file's name has 255 bytes; an extension and a number go there too.
    public static let longestTitle = 240

    /// Removes whole blocks; the one before them (or after) is selected.
    public func remove(_ range: Range<Int>, before: Place?) -> Edit? {
        guard let range = body(range).map(whole) else { return nil }
        let after: NoteBlock? = range.lowerBound > bodyStart ? blocks[shown(range.lowerBound - 1)] : (range.upperBound < blocks.count ? blocks[range.upperBound] : nil)
        if let after { return edit(range, [], before: before, after: .blocks(anchor: after.id, head: after.id)) }
        let new = NoteBlock(.paragraph)
        return edit(range, [new], before: before, after: caret(new, 0))
    }

    public func duplicate(_ range: Range<Int>, before: Place?) -> Edit? {
        guard let range = body(range).map(whole) else { return nil }
        let copies = blocks[range].map { $0.copy() }, last = shown(range.upperBound - 1) - range.lowerBound
        folds.formUnion(zip(blocks[range], copies).filter { folds.contains($0.0.id) }.map(\.1.id))
        return edit(range.upperBound..<range.upperBound, copies, before: before, after: .blocks(anchor: copies[0].id, head: copies[max(0, last)].id))
    }

    public func convert(_ range: Range<Int>, to type: BlockType, before: Place?) -> Edit? {
        guard let range = body(range) else { return nil }
        let new = range.map { i in
            var b = blocks[i]
            guard b.type.isEditable, !isHidden(i) else { return b }
            if !type.isRich, b.type.isRich { b.setText(b.parsed.text.string) }
            b.setType(type)
            return b
        }
        return edit(range, new, before: before, after: before ?? .blocks(anchor: new[0].id, head: new[shown(range.upperBound - 1) - range.lowerBound].id))
    }

    // MARK: Paste

    /// Markdown pasted over `selection` in block `i`.
    public func paste(_ markdown: String, _ i: Int, _ selection: Range<Int>, before: Place?) -> Edit {
        var b = blocks[i]
        let text = markdown.replacingOccurrences(of: "\r\n", with: "\n")
        if b.type == .title { return pasteTitle(text, selection, before: before) }
        guard b.type.isRich else {
            let new = RichText(b.text).replacing(selection, with: RichText(text)).string
            b.setText(new)
            return edit(i..<(i + 1), [b], before: before, after: caret(b, selection.lowerBound + text.utf16.count))
        }
        var new = pasted(text, depth: b.type.isList ? b.depth : 0, at: i + 1)
        let rich = b.parsed.text
        // Plain text goes into the block.
        if new.isEmpty || (new.count == 1 && new[0].type == .paragraph) {
            let piece = InlineParser.parse(text).text
            b.setRich(rich.replacing(selection, with: piece))
            return edit(i..<(i + 1), [b], before: before, after: caret(b, selection.lowerBound + piece.length))
        }
        let left = rich.slice(0..<selection.lowerBound), right = rich.slice(selection.upperBound..<rich.length)
        if !right.isEmpty {
            var rest = NoteBlock(Self.following(b.type), depth: b.depth)
            rest.adoptPlace(of: b)
            rest.setRich(right)
            new.append(rest)
        }
        let end = new[new.count - (right.isEmpty ? 1 : 2)]
        let place: Place = end.type.isEditable ? caret(end, end.parsed.text.length) : .blocks(anchor: end.id, head: end.id)
        if left.isEmpty { return edit(i..<(i + 1), new, before: before, after: place) }
        b.setRich(left)
        return edit(i..<(i + 1), [b] + new, before: before, after: place)
    }

    /// The first line goes into the name, the rest starts the text.
    private func pasteTitle(_ text: String, _ selection: Range<Int>, before: Place?) -> Edit {
        var b = blocks[0], new = pasted(text, depth: 0, at: textStart), words = ""
        let line = text.trimmingCharacters(in: .newlines)
        if !line.contains("\n") {
            // `2026. Plans` is a name, not a list.
            if case .heading = new.first?.type { words = new[0].parsed.text.string } else { words = InlineParser.parse(line).text.string }
            new = []
        } else if let first = new.first, first.type.isRich {
            let lines = first.parsed.text.string.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            words = String(lines[0])
            if lines.count == 1 { new.removeFirst() } else { new[0].setRich(first.parsed.text.slice((words.utf16.count + 1)..<first.parsed.text.length)) }
        }
        words = words.replacingOccurrences(of: "\t", with: " ")
        b.setText(RichText(b.text).replacing(selection, with: RichText(words)).string)
        let at = textStart
        guard let last = new.last else { return edit(0..<1, [b], before: before, after: caret(b, selection.lowerBound + words.utf16.count)) }
        let place: Place = last.type.isEditable ? caret(last, last.parsed.text.length) : .blocks(anchor: last.id, head: last.id)
        return edit(0..<at, [b] + blocks[1..<at] + new, before: before, after: place)
    }

    /// Markdown pasted after whole blocks.
    public func paste(_ markdown: String, after range: Range<Int>, before: Place?) -> Edit? {
        let range = whole(range)
        let last = blocks[range.upperBound - 1], at = max(range.upperBound, textStart)
        let new = pasted(markdown, depth: last.type.isList ? last.depth : 0, at: at)
        guard !new.isEmpty else { return nil }
        return edit(at..<at, new, before: before, after: .blocks(anchor: new[0].id, head: new[new.count - 1].id))
    }

    // MARK: Typing

    /// Markdown typed at the start of a block (`## `, `- `, `[] `) turns it
    /// into another kind. `typed` is the text up to the caret.
    public func shortcut(_ i: Int, typed: String, before: Place?) -> Edit? {
        var b = blocks[i]
        guard b.type.isRich else { return nil }
        let type: BlockType
        var marker: String?
        switch typed {
        case "# ", "## ", "### ", "#### ", "##### ", "###### ": type = .heading(typed.count - 1)
        case "- ", "* ", "+ ": type = .bullet
        case "[] ", "[ ] ": type = .task(" ")
        case "[x] ": type = .task("x")
        case "> ": type = .quote
        case "```": type = .code(info: "")
        case "---": type = .rule
        default:
            guard typed.hasSuffix(". ") || typed.hasSuffix(") "), let n = Int(typed.dropLast(2)), (0...999).contains(n) else { return nil }
            type = .ordered
            marker = String(typed.dropLast())
        }
        guard type != b.type, b.type == .paragraph || b.type.isList else { return nil }
        let rich = b.parsed.text
        let n = typed.utf16.count
        guard rich.slice(0..<min(n, rich.length)).string == typed else { return nil }
        let rest = rich.slice(n..<rich.length)
        if type == .rule {
            guard rest.isEmpty else { return nil }
            let next = NoteBlock(.paragraph)
            return edit(i..<(i + 1), [NoteBlock(.rule), next], before: before, after: caret(next, 0))
        }
        if type.isRich { b.setRich(rest) } else { b.setText(rest.string) }
        b.setType(type)
        if let marker { b.setMarker(marker) }
        return edit(i..<(i + 1), [b], before: before, after: caret(b, 0))
    }
}

/// Markdown marks typed around text (`**x**`, `[[x]]`) become formatting as
/// the last one is typed.
public enum InlineShortcut {
    /// `text` right after a character was typed before `caret`. nil when it
    /// closes nothing.
    public static func apply(_ text: RichText, caret: Int) -> (text: RichText, caret: Int)? {
        let whole = Array(text.string.utf16)
        guard caret > 0, caret <= whole.count, "*_~=`]$)".utf16.contains(whole[caret - 1]) else { return nil }
        var start = caret
        while start > 0, whole[start - 1] != 0x0A { start -= 1 }
        // Only text without code or links in it.
        let line = text.slice(start..<caret)
        var from = line.length
        for r in line.runs.reversed() {
            if r.span != nil || r.marks.contains(.code) { break }
            from -= r.text.utf16.count
        }
        let open = start + from
        let typed = String(decoding: whole[open..<caret], as: UTF16.self)

        func found(_ delimiter: String, word: Bool = false) -> Range<Int>? {
            let d = Array(delimiter.utf16), t = Array(typed.utf16)
            guard t.count > 2 * d.count, Array(t.suffix(d.count)) == d else { return nil }
            let end = t.count - d.count
            guard !space(t[end - 1]), t[end - 1] != d[0] else { return nil }
            var i = end - 1
            while i >= d.count {
                if Array(t[(i - d.count)..<i]) == d, !space(t[i]), t[i] != d[0] {
                    let outside: UInt16? = i - d.count > 0 ? t[i - d.count - 1] : nil
                    if outside == d[0] { return nil }
                    if word, let outside, !space(outside), !"([{\"'«".utf16.contains(outside) { return nil }
                    return i..<end
                }
                i -= 1
            }
            return nil
        }
        func space(_ u: UInt16) -> Bool { u == 0x20 || u == 0x09 || u == 0xA0 }
        func replace(_ outer: Range<Int>, _ new: RichText) -> (RichText, Int) {
            let r = (open + outer.lowerBound)..<(open + outer.upperBound)
            return (text.replacing(r, with: new), r.lowerBound + new.length)
        }
        func inner(_ r: Range<Int>) -> RichText { text.slice((open + r.lowerBound)..<(open + r.upperBound)) }

        for (d, mark, word) in [("**", Marks.bold, false), ("__", [.bold, .underscoreBold], true), ("~~", .strike, false), ("==", .highlight, false), ("*", .italic, false), ("_", [.italic, .underscoreItalic], true), ("`", .code, false)] as [(String, Marks, Bool)] {
            if let r = found(d, word: word) {
                let n = d.utf16.count
                return replace((r.lowerBound - n)..<(r.upperBound + n), RichText(inner(r).runs.map { Run($0.text, $0.marks.union(mark), span: $0.span) }))
            }
        }
        if let r = found("$") {
            return replace((r.lowerBound - 1)..<(r.upperBound + 1), RichText([Run("$" + inner(r).string + "$", span: .raw)]))
        }
        // `[[x]]`, `![[x]]`, `[^1]`, `[x](y)`: what the parser makes of it.
        if typed.hasSuffix("]]") || typed.hasSuffix(")") || typed.hasSuffix("]"), let bracket = typed.range(of: typed.hasSuffix("]]") ? "[[" : "[", options: .backwards) {
            var lo = typed.utf16.distance(from: typed.startIndex, to: bracket.lowerBound)
            if lo > 0, Array(typed.utf16)[lo - 1] == 0x21 { lo -= 1 }
            let source = String(decoding: Array(typed.utf16)[lo...], as: UTF16.self)
            let parsed = InlineParser.parse(source).text
            if parsed.runs.count == 1, let run = parsed.runs.first, run.span != nil {
                let marks = inner(lo..<(typed.utf16.count)).runs.first?.marks ?? []
                return replace(lo..<typed.utf16.count, RichText([Run(run.text, marks, span: run.span)]))
            }
        }
        return nil
    }
}
