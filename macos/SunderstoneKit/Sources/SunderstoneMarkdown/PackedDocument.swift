import Foundation

/// Reads the packed document `sunderstone-ffi` produces (`core/sunderstone-ffi/src/packed.rs`
/// documents the layout): little-endian `u32` words, then a table of strings.
enum PackedDocument {
    static let magic: UInt32 = 0x4B4D_4450
    static let none: UInt32 = .max

    static func decode(_ data: Data) -> Document? {
        data.withUnsafeBytes { raw -> Document? in
            if let base = raw.baseAddress, Int(bitPattern: base) % MemoryLayout<UInt32>.alignment == 0 {
                return decode(raw)
            }
            // Data's heap storage is aligned; a small or sliced one may not be.
            var words = [UInt32](repeating: 0, count: (raw.count + 3) / 4)
            words.withUnsafeMutableBytes { $0.copyMemory(from: raw) }
            return words.withUnsafeBytes { decode(UnsafeRawBufferPointer(rebasing: $0[0..<raw.count])) }
        }
    }

    private static func decode(_ raw: UnsafeRawBufferPointer) -> Document? {
        let count = raw.count / 4
        guard count >= 5 else { return nil }
        let w = raw.bindMemory(to: UInt32.self)
        guard w[0] == magic, w[1] == 1 else { return nil }
        var reader = Reader(w: w, n: count, i: 5)
        let lineCount = Int(w[2]), blockCount = Int(w[3]), stringCount = Int(w[4])
        var strings: [String] = []
        strings.reserveCapacity(stringCount)
        for _ in 0..<stringCount {
            let len = Int(reader.next())
            let start = reader.i * 4
            guard start + len <= raw.count else { return nil }
            strings.append(String(decoding: UnsafeRawBufferPointer(rebasing: raw[start..<start + len]), as: UTF8.self))
            reader.i += (len + 3) / 4
        }
        reader.strings = strings
        var lines: [Line] = []
        lines.reserveCapacity(lineCount)
        for _ in 0..<lineCount { lines.append(reader.line()) }
        var blocks: [Block] = []
        blocks.reserveCapacity(blockCount)
        for _ in 0..<blockCount { blocks.append(reader.block()) }
        return reader.bad ? nil : Document(lines: lines, blocks: blocks)
    }

    struct Reader {
        let w: UnsafeBufferPointer<UInt32>
        let n: Int
        var i: Int
        var strings: [String] = []
        var bad = false

        @inline(__always) mutating func next() -> UInt32 {
            guard i < n else { bad = true; return 0 }
            defer { i += 1 }
            return w[i]
        }
        @inline(__always) mutating func int() -> Int { Int(next()) }
        @inline(__always) mutating func bool() -> Bool { next() != 0 }
        @inline(__always) mutating func range() -> Range<Int> {
            let a = int(), b = int()
            return a <= b ? a..<b : a..<a
        }
        @inline(__always) mutating func optRange() -> Range<Int>? {
            let a = next(), b = next()
            if a == none { return nil }
            return Int(a)..<max(Int(a), Int(b))
        }
        mutating func ranges() -> [Range<Int>] {
            let c = int()
            var out: [Range<Int>] = []
            out.reserveCapacity(c)
            for _ in 0..<c { out.append(range()) }
            return out
        }
        mutating func string() -> String {
            let k = int()
            return k < strings.count ? strings[k] : ""
        }
        mutating func optString() -> String? {
            let k = next()
            if k == none { return nil }
            return Int(k) < strings.count ? strings[Int(k)] : ""
        }
        mutating func char() -> Character? {
            let v = next()
            guard v != none, let s = Unicode.Scalar(v) else { return nil }
            return Character(s)
        }
        mutating func optInt() -> Int? {
            let v = next()
            return v == none ? nil : Int(v)
        }

        mutating func line() -> Line {
            let range = self.range()
            let kind: LineKind
            switch next() {
            case 0: kind = .blank
            case 1: kind = .paragraph
            case 2: kind = .heading(level: int(), marker: self.range(), closing: optRange())
            case 3: kind = .listItem
            case 4: kind = .hr
            case 5: kind = .calloutHeader(callout: string(), fold: char(), marker: self.range(), title: self.range())
            case 6: kind = .codeFence(open: bool(), lang: string())
            case 7: kind = .code
            case 8: kind = .mathFence
            case 9: kind = .math(tex: self.range())
            case 10: kind = .commentFence
            case 11: kind = .comment
            case 12: kind = .frontmatterFence
            case 13: kind = .frontmatter(key: optRange(), value: optRange(), item: optRange())
            case 14: kind = .tableRow(header: bool(), cells: ranges(), pipes: ranges())
            case 15: kind = .tableDelimiter
            case 16: kind = .embed(target: string(), width: optInt(), height: optInt(), wiki: bool())
            case 17: kind = .footnoteDef(label: self.range())
            case 18:
                let n = int()
                var targets: [String] = []
                for _ in 0..<n { targets.append(string()) }
                kind = .gallery(targets: targets)
            default: bad = true; kind = .paragraph
            }
            var quote: QuotePrefix?
            if bool() { quote = QuotePrefix(depth: int(), range: self.range()) }
            var list: ListMarker?
            if bool() {
                let indent = self.range(), level = int(), marker = self.range()
                var ordered: UInt64?
                if bool() { let lo = UInt64(next()), hi = UInt64(next()); ordered = lo | hi << 32 }
                var task: TaskBox?
                if bool() { task = TaskBox(range: self.range(), state: char() ?? " ") }
                list = ListMarker(indent: indent, level: level, marker: marker, ordered: ordered, task: task, prefix: self.range())
            }
            let content = self.range()
            let block = optInt()
            let indentLevel = int()
            let inlineCount = int()
            var inlines: [Inline] = []
            inlines.reserveCapacity(inlineCount)
            for _ in 0..<inlineCount { inlines.append(inline()) }
            return Line(range: range, kind: kind, quote: quote, list: list, content: content,
                        inlines: inlines, block: block, indentLevel: indentLevel)
        }

        mutating func inline() -> Inline {
            let kind: InlineKind
            switch next() {
            case 0: kind = .strong
            case 1: kind = .emphasis
            case 2: kind = .strike
            case 3: kind = .highlight
            case 4: kind = .code
            case 5: kind = .math
            case 6: kind = .comment
            case 7: kind = .wikiLink(target: string(), heading: optString(), embed: bool())
            case 8: kind = .link(url: string())
            case 9: kind = .image(url: string())
            case 10: kind = .autolink(url: string())
            case 11: kind = .url(url: string())
            case 12: kind = .tag
            case 13: kind = .footnoteRef
            case 14: kind = .inlineFootnote
            case 15: kind = .escape
            case 16: kind = .blockId
            case 17: kind = .html
            default: bad = true; kind = .html
            }
            return Inline(kind: kind, range: self.range(), content: self.range(), marks: ranges())
        }

        mutating func block() -> Block {
            let kind: BlockKind
            switch next() {
            case 0: kind = .code(lang: string(), closed: bool())
            case 1: kind = .math(tex: string())
            case 2: kind = .comment
            case 3: kind = .frontmatter
            case 4:
                let c = int()
                var aligns: [Align] = []
                for _ in 0..<c {
                    switch next() {
                    case 1: aligns.append(.left)
                    case 2: aligns.append(.center)
                    case 3: aligns.append(.right)
                    default: aligns.append(.default)
                    }
                }
                kind = .table(aligns: aligns)
            case 5: kind = .callout(callout: string(), fold: char())
            case 6: kind = .quote
            default: bad = true; kind = .quote
            }
            return Block(kind: kind, lines: self.range(), range: self.range())
        }
    }
}
