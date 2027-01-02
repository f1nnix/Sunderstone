// A note's text → blocks. Every character of the note ends up in exactly one
// block's `source`, one `gap` or the tail, so unchanged blocks write back
// what was there.

import SunderstoneMarkdown

public enum BlockReader {
    public struct Result: Sendable {
        public var blocks: [NoteBlock]
        /// What follows the last block.
        public var tail: String
    }

    public static func read(_ text: String) -> Result {
        let units = Array(text.utf16)
        let doc = Markdown.parse(text)
        func string(_ r: Range<Int>) -> String { String(decoding: units[r], as: UTF16.self) }
        let lines = doc.lines
        var blocks: [NoteBlock] = []
        var end = 0  // where the last block's source ends

        func add(_ type: BlockType, lines range: Range<Int>, depth: Int = 0, text: String, indent: String = "", marker: String = "") {
            let lo = lines[range.lowerBound].range.lowerBound, hi = lines[range.upperBound - 1].range.upperBound
            blocks.append(NoteBlock(id: NoteBlock.nextID(), type: type, depth: depth, text: text, indent: indent, marker: marker, source: string(lo..<hi), gap: string(end..<lo)))
            end = hi
        }
        /// White space at the start of a line.
        func leading(_ i: Int) -> Range<Int> {
            let r = lines[i].range
            var e = r.lowerBound
            while e < r.upperBound, units[e] == 0x20 || units[e] == 0x09 { e += 1 }
            return r.lowerBound..<e
        }
        /// Under a list item: how deep.
        func depthUnderList(_ indent: String) -> Int {
            guard !indent.isEmpty, let last = blocks.last, last.type.isList || last.depth > 0 else { return 0 }
            return last.type.isList ? last.depth + 1 : last.depth
        }

        var i = 0
        while i < lines.count {
            let line = lines[i]
            if let b = line.block {
                let block = doc.blocks[b]
                let range = i..<max(block.lines.upperBound, i + 1)
                let indent = string(leading(i))
                switch block.kind {
                case .quote, .callout:
                    var body: [String] = []
                    for l in range {
                        // One level of `>` off; what is deeper stays as text.
                        let r = lines[l].range
                        var s = leading(l).upperBound
                        if s < r.upperBound, units[s] == 0x3E { s += 1 }
                        if s < r.upperBound, units[s] == 0x20 { s += 1 }
                        body.append(string(s..<r.upperBound))
                    }
                    if case .callout = block.kind {
                        add(.callout(header: body[0]), lines: range, depth: depthUnderList(indent), text: body.dropFirst().joined(separator: "\n"), indent: indent)
                    } else {
                        add(.quote, lines: range, depth: depthUnderList(indent), text: body.joined(separator: "\n"), indent: indent)
                    }
                case .code(_, let closed):
                    let first = lines[i].range
                    var s = leading(i).upperBound
                    while s < first.upperBound, units[s] == 0x60 || units[s] == 0x7E { s += 1 }
                    let n = leading(i).count
                    let body = (range.lowerBound + 1)..<max(range.lowerBound + 1, closed ? range.upperBound - 1 : range.upperBound)
                    let text = body.map { l in
                        let r = lines[l].range
                        return string(min(r.lowerBound + min(n, leading(l).count), r.upperBound)..<r.upperBound)
                    }.joined(separator: "\n")
                    add(.code(info: string(s..<first.upperBound)), lines: range, depth: depthUnderList(indent), text: text, indent: indent)
                case .math: add(.math, lines: range, depth: depthUnderList(indent), text: string(lines[i].range.lowerBound..<lines[range.upperBound - 1].range.upperBound), indent: indent)
                case .comment: add(.comment, lines: range, text: string(lines[i].range.lowerBound..<lines[range.upperBound - 1].range.upperBound))
                case .frontmatter: add(.frontmatter, lines: range, text: string(lines[i].range.lowerBound..<lines[range.upperBound - 1].range.upperBound))
                case .table:
                    let text = string(lines[i].range.lowerBound..<lines[range.upperBound - 1].range.upperBound)
                    add(TableText(text) == nil ? .other : .table, lines: range, text: text)
                }
                i = range.upperBound
                continue
            }
            switch line.kind {
            case .blank:
                i += 1
            case .heading(let level, _, _):
                add(.heading(level), lines: i..<(i + 1), text: string(line.content))
                i += 1
            case .hr:
                add(.rule, lines: i..<(i + 1), text: string(line.range))
                i += 1
            case .embed(let target, let width, let height, _) where ImageReference.isImage(target):
                let indent = string(leading(i))
                add(.image(ImageReference(target: target, width: width, height: height)), lines: i..<(i + 1), depth: depthUnderList(indent), text: string(line.range), indent: indent)
                i += 1
            case .gallery(let targets) where targets.allSatisfy(ImageReference.isImage):
                let indent = string(leading(i))
                add(.gallery(targets), lines: i..<(i + 1), depth: depthUnderList(indent), text: string(line.range), indent: indent)
                i += 1
            case .embed(let target, let width, let height, let wiki):
                let indent = string(leading(i)), text = string(line.range)
                add(.embed(FileReference(wiki ? target + FileReference.part(text) : target, width: width, height: height)), lines: i..<(i + 1), depth: depthUnderList(indent), text: text, indent: indent)
                i += 1
            case .listItem:
                guard let list = line.list else { i += 1; continue }
                var text = string(line.content), j = i + 1
                // Lines that belong to the item, without a blank line between.
                while j < lines.count, lines[j].block == nil, case .paragraph = lines[j].kind, lines[j].indentLevel > list.level {
                    text += "\n" + string(leading(j).upperBound..<lines[j].range.upperBound)
                    j += 1
                }
                let type: BlockType = if let task = list.task { .task(task.state) } else if list.ordered != nil { .ordered } else { .bullet }
                add(type, lines: i..<j, depth: list.level, text: text, indent: string(list.indent), marker: string(list.marker))
                i = j
            case .paragraph:
                var j = i + 1
                while j < lines.count, lines[j].block == nil, case .paragraph = lines[j].kind, lines[j].indentLevel == line.indentLevel { j += 1 }
                let text = (i..<j).map { string(leading($0).upperBound..<lines[$0].range.upperBound) }.joined(separator: "\n")
                add(.paragraph, lines: i..<j, depth: line.indentLevel, text: text, indent: line.indentLevel > 0 ? string(leading(i)) : "")
                i = j
            default:
                add(.other, lines: i..<(i + 1), text: string(line.range))
                i += 1
            }
        }
        return Result(blocks: blocks, tail: string(end..<units.count))
    }
}
