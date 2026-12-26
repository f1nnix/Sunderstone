// A file in a note: `![[Report.pdf#page=3&height=400]]`. What it is goes by
// its extension; what follows `#` is written as Obsidian writes it.

public import Foundation

/// How a file is shown inside a note.
public enum FileKind: Hashable, Sendable {
    /// Another note, by its name.
    case note
    /// An address in the web.
    case web
    case pdf, video, audio
    /// A picture by itself; in a note it's a block of its own.
    case image
    /// Values in lines: CSV.
    case table
    /// Read as it is, with the colours of this language; "" has none.
    case text(language: String)
    case canvas, base
    /// Nothing to see inside: a card with its name.
    case other

    public init(_ path: String) {
        if path.contains("://") { self = .web; return }
        let name = (path as NSString).lastPathComponent, ext = (name as NSString).pathExtension.lowercased()
        self = switch ext {
        case "pdf": .pdf
        case "mp4", "m4v", "mov", "qt", "3gp", "3g2": .video
        case "mp3", "m4a", "m4b", "aac", "wav", "flac", "aif", "aiff", "caf", "ogg", "oga", "opus", "amr": .audio
        case "csv", "tsv", "tab": .table
        case "canvas": .canvas
        case _ where ImageReference.extensions.contains(ext): .image
        case "base": .base
        case "", "md": Self.nameless[name.lowercased()].map { .text(language: $0) } ?? .note
        default: Self.languages[ext].map { .text(language: $0) } ?? (Self.isExtension(ext) ? .other : .note)
        }
    }

    /// Whether there's something to look at, and not only a card.
    public var isShown: Bool {
        switch self {
        case .pdf, .video, .audio, .image, .table, .text, .canvas, .base: true
        case .note, .web, .other: false
        }
    }

    /// `Mr. Smith` and `v1.5 plan` are names of notes.
    private static func isExtension(_ s: String) -> Bool { s.utf8.count <= 12 && s.utf8.allSatisfy { ($0 | 0x20 >= 0x61 && $0 | 0x20 <= 0x7A) || ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x5F || $0 == 0x2D } && s.contains { $0.isLetter } }

    private static let nameless = ["makefile": "make", "dockerfile": "dockerfile", "license": "", "readme": ""]
    private static let languages: [String: String] = {
        var all = ["txt": "", "text": "", "log": "", "srt": "", "vtt": "", "lrc": "", "org": "", "rst": "", "adoc": "", "bib": "tex", "sty": "tex", "cls": "tex", "jsonl": "json", "json5": "json", "geojson": "json", "webmanifest": "json", "plist": "xml", "rss": "xml", "opml": "xml", "xsd": "xml", "htm": "html", "mjs": "js", "cjs": "js", "yml": "yaml", "h": "c", "cc": "cpp", "cxx": "cpp", "hpp": "cpp", "hh": "cpp", "mm": "objc", "m": "objc", "cs": "csharp", "kts": "kotlin", "kt": "kotlin", "rs": "rust", "rb": "ruby", "pl": "perl", "ps1": "powershell", "zsh": "bash", "fish": "bash", "command": "bash", "conf": "ini", "cfg": "ini", "properties": "ini", "env": "bash", "patch": "diff", "ex": "elixir", "exs": "elixir", "hs": "haskell", "jl": "julia", "tf": "hcl", "gql": "graphql"]
        for same in ["json", "xml", "html", "css", "scss", "less", "js", "jsx", "ts", "tsx", "vue", "svelte", "yaml", "toml", "ini", "sql", "sh", "bash", "bat", "py", "go", "swift", "java", "scala", "groovy", "gradle", "php", "lua", "r", "dart", "zig", "c", "cpp", "tex", "diff", "nix", "clj", "elm", "erl", "ml", "fs", "vb", "asm", "graphql", "proto", "hcl"] { all[same] = same }
        return all
    }()
}

public struct FileReference: Hashable, Sendable {
    /// As the note has it, with what follows `#`.
    public var target: String
    /// `|600`, `|600x400`.
    public var width: Int?
    public var height: Int?

    public init(_ target: String, width: Int? = nil, height: Int? = nil) {
        self.target = target
        self.width = width
        self.height = height
    }

    /// What follows the name in `![[name#page=3|600]]`: a link to a note has no use for it.
    static func part(_ line: String) -> Substring {
        guard let hash = line.firstIndex(of: "#") else { return "" }
        let rest = line[hash...]
        return rest[..<(rest.firstIndex(of: "|") ?? rest.range(of: "]]", options: .backwards)?.lowerBound ?? rest.endIndex)]
    }

    /// The file itself.
    public var path: String { isWeb ? target : target.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? target }
    public var name: String { (path as NSString).lastPathComponent }
    public var kind: FileKind { FileKind(path) }
    private var isWeb: Bool { target.contains("://") }

    private var options: [Substring] {
        guard !isWeb, let hash = target.firstIndex(of: "#") else { return [] }
        return target[target.index(after: hash)...].split(separator: "&")
    }

    private func option(_ key: String) -> String? { options.first { $0.hasPrefix(key + "=") }.map { String($0.dropFirst(key.count + 1)) } }

    /// `#page=3`, from 1.
    public var page: Int? { option("page").flatMap { Int($0) }.flatMap { $0 > 0 ? $0 : nil } }
    /// The height of the whole block: `#height=400`, or the second number after `|`.
    public var shownHeight: Int? { (option("height").flatMap { Int($0) } ?? height).flatMap { $0 > 0 ? $0 : nil } }
    /// `#t=90`, `#t=1:30`: where a recording starts, in seconds.
    public var start: Double? {
        guard let t = option("t")?.split(separator: ",").first else { return nil }
        let parts = t.split(separator: ":").map { Double($0) }
        guard !parts.isEmpty, parts.count <= 3, !parts.contains(nil) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1! }
    }
    /// `#View`: the view of a base.
    public var view: String? { options.count == 1 && !options[0].contains("=") ? String(options[0]).removingPercentEncoding : nil }

    /// A link of the note with another value after `#`; nil takes it away.
    /// Everything else in the line stays as it is written.
    static func changing(_ line: String, _ key: String, to value: String?) -> String? {
        let from: String.Index, end: String.Index
        if let open = line.range(of: "![[") {
            from = open.upperBound
            guard let close = line.range(of: "]]", range: from..<line.endIndex)?.lowerBound else { return nil }
            end = line[from..<close].firstIndex(of: "|") ?? close
        } else if line.contains("!["), let open = line.range(of: "](") {
            if line[open.upperBound...].hasPrefix("<") {
                from = line.index(after: open.upperBound)
                guard let close = line[from...].firstIndex(of: ">") else { return nil }
                end = close
            } else {
                from = open.upperBound
                guard let close = line[from...].firstIndex(where: { $0 == " " }) ?? line.lastIndex(of: ")"), close >= from else { return nil }
                end = close
            }
        } else {
            return nil
        }
        let target = line[from..<end], hash = target.firstIndex(of: "#")
        var list = hash.map { target[target.index(after: $0)...].split(separator: "&").map(String.init) } ?? []
        let new = value.map { key + "=" + $0 }
        if let i = list.firstIndex(where: { $0.hasPrefix(key + "=") }) {
            if let new { list[i] = new } else { list.remove(at: i) }
        } else if let new {
            list.append(new)
        }
        return line[..<from] + target[..<(hash ?? target.endIndex)] + (list.isEmpty ? "" : "#" + list.joined(separator: "&")) + line[end...]
    }
}

extension BlockDocument {
    /// The file of block `i` with another page or height, in its link.
    public func setFile(_ i: Int, _ key: String, to value: Int?, place: Place?) -> BlockChange? {
        guard case .embed = blocks[i].type, let line = FileReference.changing(blocks[i].text, key, to: value.map(String.init)), line != blocks[i].text,
            case .embed(let new)? = BlockReader.read(line).blocks.first?.type
        else { return nil }
        let b = blocks[i]
        return replace(i..<(i + 1), with: [NoteBlock(id: b.id, type: .embed(new), depth: b.depth, text: line, indent: b.indent, marker: b.marker, source: nil, gap: b.gap)], before: place, after: place)
    }
}
