// A block: what the editor shows and moves as one thing, and the lines of
// the file it stands for.

import SunderstoneMarkdown

public enum BlockType: Hashable, Sendable {
    /// The note's name, above its text. It isn't in the file.
    case title
    case paragraph
    case heading(Int)
    case bullet
    case ordered
    /// The character in the box: a space when it's open.
    case task(Character)
    case quote
    /// `[!note]- Title`, as written.
    case callout(header: String)
    /// What follows the opening fence.
    case code(info: String)
    case image(ImageReference)
    /// `![](a.png, b.png)`: pictures beside each other.
    case gallery([String])
    /// `![[Note]]` or another file that isn't a picture.
    case embed(FileReference)
    case rule
    case table
    case math
    case comment
    case frontmatter
    /// Anything else, shown and kept as it is written.
    case other

    public var isList: Bool {
        switch self {
        case .bullet, .ordered, .task: true
        default: false
        }
    }

    /// Whether the text has formatting (else it is shown as written).
    public var isRich: Bool {
        switch self {
        case .paragraph, .heading, .bullet, .ordered, .task, .quote, .callout: true
        case .title, .code, .image, .gallery, .embed, .rule, .table, .math, .comment, .frontmatter, .other: false
        }
    }

    /// Whether Return never makes a second line in it.
    public var isOneLine: Bool {
        switch self {
        case .title, .heading: true
        default: false
        }
    }

    /// Whether the block has text to put a caret in. A table's cells have;
    /// front matter is changed as properties.
    public var isEditable: Bool {
        switch self {
        case .image, .gallery, .embed, .rule, .table, .frontmatter: false
        default: true
        }
    }
}

public struct ImageReference: Hashable, Sendable {
    public var target: String
    public var width: Int?
    public var height: Int?

    static let extensions: Set<String> = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "tif", "tiff", "bmp", "avif", "jxl", "svg"]
    public static func isImage(_ target: String) -> Bool {
        guard let dot = target.lastIndex(of: ".") else { return false }
        return extensions.contains(target[target.index(after: dot)...].lowercased())
    }
}

public struct NoteBlock: Identifiable, Hashable, Sendable {
    public typealias ID = Int

    public let id: ID
    public private(set) var type: BlockType
    /// Nesting in a list; 0 at the edge of the page.
    public private(set) var depth: Int
    /// The text without the block's own syntax, inline Markdown included.
    public private(set) var text: String
    /// White space in front of the block's lines.
    public private(set) var indent: String
    /// `-`, `*`, `12.` …
    public private(set) var marker: String
    /// The block's lines in the file, byte for byte; nil once it changed.
    public private(set) var source: String?
    /// What stands between the block before and this one in the file.
    public internal(set) var gap: String

    init(id: ID, type: BlockType, depth: Int, text: String, indent: String, marker: String, source: String?, gap: String) {
        self.id = id
        self.type = type
        self.depth = depth
        self.text = text
        self.indent = indent
        self.marker = marker
        self.source = source
        self.gap = gap
    }

    /// A new block, not in any file yet.
    public init(_ type: BlockType, _ text: String = "", depth: Int = 0) {
        self.init(id: NoteBlock.nextID(), type: type, depth: depth, text: text, indent: "", marker: type.isList ? "-" : "", source: nil, gap: "")
    }

    func with(id: ID) -> NoteBlock { NoteBlock(id: id, type: type, depth: depth, text: text, indent: indent, marker: marker, source: source, gap: gap) }

    /// The same content as another block (a copy).
    public func copy() -> NoteBlock {
        NoteBlock(id: NoteBlock.nextID(), type: type, depth: depth, text: text, indent: indent, marker: marker, source: source, gap: "")
    }

    private static let ids = Counter()
    static func nextID() -> ID { ids.next() }

    /// The text as the editor shows it.
    public var parsed: ParsedText {
        type.isRich ? InlineParser.parse(text) : ParsedText(text: RichText(text), decorations: [])
    }

    // MARK: Changes

    public mutating func setText(_ new: String) {
        guard new != text else { return }
        text = new
        source = nil
    }

    public mutating func setRich(_ rich: RichText) {
        guard type.isRich else { return setText(rich.string) }
        guard !parsed.text.means(rich) else { return }
        setText(InlineWriter.write(rich))
    }

    public mutating func setType(_ new: BlockType) {
        guard new != type else { return }
        if new.isList, !type.isList { marker = "-" }
        if new == .ordered { marker = "1." } else if case .ordered = type, new.isList { marker = "-" }
        type = new
        // A heading is one line.
        if case .heading = new { text = text.replacingOccurrences(of: "\n", with: " ") }
        source = nil
    }

    mutating func setPlace(depth: Int, indent: String) {
        guard depth != self.depth || indent != self.indent else { return }
        self.depth = depth
        self.indent = indent
        source = nil
    }

    /// Stands where `other` does: same depth and white space, and the same
    /// bullet or the next number.
    mutating func adoptPlace(of other: NoteBlock) {
        depth = other.depth
        indent = other.indent
        guard type.isList, !other.marker.isEmpty else { return }
        if let n = other.number { marker = "\(n + 1)" + other.marker.suffix(1) } else { marker = other.marker }
    }

    mutating func setMarker(_ new: String) {
        guard new != marker else { return }
        marker = new
        source = nil
    }

    /// The number an ordered item shows.
    public var number: Int? {
        guard case .ordered = type else { return nil }
        return Int(marker.dropLast())
    }

    // MARK: Markdown

    /// The block's lines for the file.
    public var markdown: String {
        if let source { return source }
        let plain = written { $0 }
        guard type.isRich, startsLikeSyntax else { return plain }
        // The text could read as another block (`# `, `1. `): then its first
        // character is escaped.
        if reads(plain) { return plain }
        let escaped = written(Self.escapeStart)
        return reads(escaped) ? escaped : plain
    }

    private func reads(_ markdown: String) -> Bool {
        let blocks = BlockReader.read(markdown).blocks
        guard blocks.count == 1 else { return false }
        return blocks[0].type == type && blocks[0].parsed.text.means(parsed.text)
    }

    private var startsLikeSyntax: Bool {
        if case .heading = type, text.hasSuffix("#") { return true }
        return text.split(separator: "\n", omittingEmptySubsequences: false).contains { line in
            guard let c = line.first(where: { $0 != " " && $0 != "\t" })?.asciiValue else { return false }
            return "#->+*|`~$%!=[<^\\".utf8.contains(c) || (0x30...0x39).contains(c) || line.contains("|") || line.first == " " || line.first == "\t"
        }
    }

    private static func escapeStart(_ line: String) -> String {
        guard let i = line.firstIndex(where: { $0 != " " && $0 != "\t" }) else { return line }
        if line[i].isASCII, line[i].isNumber, let j = line[i...].firstIndex(where: { !$0.isNumber }), line[j] == "." || line[j] == ")" {
            return line[..<j] + "\\" + line[j...]
        }
        if line[i].isASCII, line[i].isPunctuation || line[i].isSymbol, line[i] != "\\" { return line[..<i] + "\\" + line[i...] }
        if let bar = line.firstIndex(of: "|") { return line[..<bar] + "\\" + line[bar...] }
        return line
    }

    private func written(_ guarded: (String) -> String) -> String {
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        func join(_ make: (Int, String) -> String) -> String {
            lines.enumerated().map { make($0.offset, $0.element) }.joined(separator: "\n")
        }
        switch type {
        case .title:
            return "# " + text
        case .paragraph:
            return join { indent + guarded($1) }
        case .heading(let level):
            return String(repeating: "#", count: level) + " " + guarded(lines.joined(separator: " "))
        case .bullet, .ordered, .task:
            var lead = indent + marker + " "
            if case .task(let state) = type { lead += "[\(state)] " }
            let hang = indent + String(repeating: " ", count: max(marker.count + 1, 2))
            return join { $0 == 0 ? lead + guarded($1) : hang + guarded($1) }
        case .quote:
            return join { $1.isEmpty ? indent + ">" : indent + "> " + $1 }
        case .callout(let header):
            return indent + "> " + header + (text.isEmpty ? "" : "\n" + join { $1.isEmpty ? indent + ">" : indent + "> " + $1 })
        case .code(let info):
            var longest = 0, run = 0
            for c in text {
                run = c == "`" ? run + 1 : 0
                longest = max(longest, run)
            }
            let fence = String(repeating: "`", count: max(3, longest + 1))
            return indent + fence + info + "\n" + (text.isEmpty ? "" : join { $1.isEmpty ? "" : indent + $1 } + "\n") + indent + fence
        case .rule:
            return "---"
        case .image, .gallery, .embed, .table, .math, .comment, .frontmatter, .other:
            return text
        }
    }
}

/// Ids for blocks, from any thread.
final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func next() -> Int {
        lock.lock()
        defer { lock.unlock() }
        value += 1
        return value
    }
}

import Foundation
