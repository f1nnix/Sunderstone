// What a Dataview block shows: the output model the editor draws in place of
// a ```dataview / ```dataviewjs block (Rust: `Output`, `Node`, `Part`, …
// in src/dataview/mod.rs, drawn by src/editor/layout/dataview.rs).
//
// Text in the output is *rich*: a list of parts, each a piece of inline
// Markdown (`[[path|name]]` links, `**bold**`, `#tags`, `` `code` ``) with
// flags. The renderer parses each part's `md` with SafireMarkdown and styles
// it like the editor's own inline Markdown, plus the part's flags.

import Foundation

extension Dataview {
    /// What a block rendered, in order. Empty before anything is drawn
    /// (the editor then shows the quiet `dataview`/`dataviewjs` label in
    /// Live Preview and nothing in Reading view).
    public struct Output: Sendable, Equatable {
        public var nodes: [Node]

        public init(nodes: [Node] = []) {
            self.nodes = nodes
        }

        /// An output that is just an error.
        public static func error(_ message: String) -> Output {
            Output(nodes: [.error(message: message)])
        }
    }

    /// One piece of output. Nodes are drawn top to bottom, 8 pt apart; a
    /// node that draws nothing leaves no gap.
    public enum Node: Sendable, Equatable {
        /// `dv.table`, `TABLE`. Rows may have fewer cells than there are
        /// columns (columns = max(row lengths, header count, 1)). The
        /// renderer shows the header row only for 3+ columns with a
        /// non-blank header, makes the last column (of 2+) quiet and
        /// right-aligned, and opens the first link of a row when it is clicked.
        case table(headers: [Rich], rows: [[Rich]])
        /// `dv.list`, `LIST`: bullets, or numbers when `ordered`.
        case list(items: [Item], ordered: Bool)
        /// `dv.taskList`, `TASK`: groups (one per note when grouped by
        /// file, titled with a link to it), each with its tasks.
        case tasks(groups: [TaskGroup])
        /// `dv.header`, `<h1>`–`<h6>`: bold at the heading size (level 6 faint).
        case header(level: Int, text: Rich)
        /// `dv.paragraph`, `dv.span`, text and inline elements.
        case paragraph(text: Rich)
        /// An error, drawn in a red-tinted box (e.g. `ReferenceError: Can't
        /// find variable: x (line 3)`).
        case error(message: String)
        /// A query that found nothing (`what`: "table", "list", "task"):
        /// a quiet "No results" in Live Preview, nothing in Reading view.
        case empty(what: String)
    }

    /// Text with inline Markdown, in parts.
    public typealias Rich = [Part]

    /// A piece of rich text.
    public struct Part: Sendable, Equatable {
        /// Inline Markdown (may contain `\n`: each piece is a visual line).
        public var md: String
        /// Smaller and fainter (`<small>`, `<span class="…-preview">`, the
        /// null value `-`).
        public var quiet: Bool
        /// Starts a new visual line.
        public var line: Bool
        public var bold: Bool
        public var italic: Bool
        public var strike: Bool
        public var code: Bool
        /// Highlighted (`<mark>`).
        public var mark: Bool

        public init(
            md: String = "", quiet: Bool = false, line: Bool = false, bold: Bool = false, italic: Bool = false,
            strike: Bool = false, code: Bool = false, mark: Bool = false
        ) {
            self.md = md
            self.quiet = quiet
            self.line = line
            self.bold = bold
            self.italic = italic
            self.strike = strike
            self.code = code
            self.mark = mark
        }
    }

    /// A list item, with its nested items.
    public struct Item: Sendable, Equatable {
        public var text: Rich
        public var children: [Item]

        public init(text: Rich = [], children: [Item] = []) {
            self.text = text
            self.children = children
        }
    }

    /// Tasks of one note (or one `GROUP BY` key).
    public struct TaskGroup: Sendable, Equatable {
        /// The note the tasks are in (a link), or the group key; `nil` when
        /// not grouped.
        public var title: Rich?
        public var items: [TaskItem]

        public init(title: Rich? = nil, items: [TaskItem] = []) {
            self.title = title
            self.items = items
        }
    }

    /// A task (or a plain list item under one) in a task list. Its checkbox
    /// toggles the real task: `DataviewService.toggleTask(path:line:raw:)`.
    public struct TaskItem: Sendable, Equatable {
        /// The item's text after its box, as written (Tasks fields included;
        /// the renderer shows them quietly as the editor does).
        public var text: String
        /// The character in the box; `nil` for a plain list item (drawn as
        /// a bullet, no checkbox).
        public var status: String?
        /// The note it is in, vault-relative.
        public var path: String
        /// Its line in that note (0-based).
        public var line: Int
        /// The whole line as written (to find it again when checking it off).
        public var raw: String
        public var children: [TaskItem]

        public init(text: String = "", status: String? = nil, path: String = "", line: Int = 0, raw: String = "", children: [TaskItem] = []) {
            self.text = text
            self.status = status
            self.path = path
            self.line = line
            self.raw = raw
            self.children = children
        }

        /// The box is checked (any status but a space).
        public var isChecked: Bool { status.map { $0 != " " } ?? false }
    }
}

extension Array where Element == Dataview.Part {
    /// The parts one entry per visual line: a part with `line` starts a new
    /// one, and so does each `\n` in a part's Markdown; empty pieces and
    /// empty lines are dropped. Returned parts have `line == false`.
    /// (Rust `visual_lines` in src/editor/layout/dataview.rs.)
    public var visualLines: [[Dataview.Part]] {
        var lines: [[Dataview.Part]] = []
        for part in self {
            for (i, piece) in part.md.unicodeScalars.split(separator: "\n", omittingEmptySubsequences: false).enumerated() {
                if lines.isEmpty || (part.line && i == 0) || i > 0 {
                    lines.append([])
                }
                if !piece.isEmpty {
                    var p = part
                    p.md = String(String.UnicodeScalarView(piece))
                    p.line = false
                    lines[lines.count - 1].append(p)
                }
            }
        }
        return lines.filter { !$0.isEmpty }
    }

    /// Only whitespace (a header that is no header).
    public var isBlank: Bool {
        allSatisfy { $0.md.rustTrimmed.isEmpty }
    }

    /// The Markdown of every part, a part with `line` on a new line.
    public var markdown: String {
        map { $0.line ? "\n\($0.md)" : $0.md }.joined()
    }
}

// ----- decoding what runtime.js renders ----------------------------------------
//
// runtime.js sends `{ nodes: [...] }` with `t` naming the node type, as the
// Rust side reads it with serde (`#[serde(tag = "t", rename_all = "lowercase")]`,
// defaults where the Rust struct has them).

extension Dataview.Output {
    /// The output from runtime.js's JSON, or an error output saying what
    /// couldn't be read.
    static func parse(_ json: String) -> Dataview.Output {
        do {
            return try JSONDecoder().decode(Dataview.Output.self, from: Data(json.utf8))
        } catch {
            return .error("Safire couldn't read what the block rendered: \(describe(error))")
        }
    }

    private static func describe(_ error: any Error) -> String {
        func path(_ keys: [any CodingKey]) -> String {
            keys.isEmpty ? "" : " at " + keys.map { $0.intValue.map { "[\($0)]" } ?? ".\($0.stringValue)" }.joined()
        }
        switch error as? DecodingError {
        case .keyNotFound(let key, let c)?: return "missing field `\(key.stringValue)`\(path(c.codingPath))"
        case .typeMismatch(let type, let c)?: return "invalid type, expected \(type)\(path(c.codingPath))"
        case .valueNotFound(let type, let c)?: return "invalid type: null, expected \(type)\(path(c.codingPath))"
        case .dataCorrupted(let c)?:
            if c.codingPath.isEmpty { return "EOF or invalid JSON: \(c.debugDescription)" }
            return "\(c.debugDescription)\(path(c.codingPath))"
        default: return "\(error)"
        }
    }
}

private struct Keys: CodingKey {
    var stringValue: String
    var intValue: Int? { nil }
    init(_ s: String) { stringValue = s }
    init?(stringValue: String) { self.stringValue = stringValue }
    init?(intValue: Int) { nil }
}

extension KeyedDecodingContainer where K == Keys {
    fileprivate func get<T: Decodable>(_ key: String, _: T.Type = T.self) throws -> T {
        try decode(T.self, forKey: Keys(key))
    }

    fileprivate func get<T: Decodable>(_ key: String, default value: T) throws -> T {
        try decodeIfPresent(T.self, forKey: Keys(key)) ?? value
    }
}

extension Dataview.Output: Decodable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        nodes = try c.get("nodes", default: [])
    }
}

extension Dataview.Node: Decodable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let t: String = try c.get("t")
        switch t {
        case "table": self = .table(headers: try c.get("headers"), rows: try c.get("rows"))
        case "list": self = .list(items: try c.get("items"), ordered: try c.get("ordered", default: false))
        case "tasks": self = .tasks(groups: try c.get("groups"))
        case "header": self = .header(level: Int(try c.get("level", UInt8.self)), text: try c.get("text"))
        case "paragraph": self = .paragraph(text: try c.get("text"))
        case "error": self = .error(message: try c.get("message"))
        case "empty": self = .empty(what: try c.get("what"))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: Keys("t"), in: c,
                debugDescription: "unknown variant `\(t)`, expected one of `table`, `list`, `tasks`, `header`, `paragraph`, `error`, `empty`")
        }
    }
}

extension Dataview.Part: Decodable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(
            md: try c.get("md", default: ""), quiet: try c.get("quiet", default: false), line: try c.get("line", default: false),
            bold: try c.get("bold", default: false), italic: try c.get("italic", default: false),
            strike: try c.get("strike", default: false), code: try c.get("code", default: false), mark: try c.get("mark", default: false))
    }
}

extension Dataview.Item: Decodable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(text: try c.get("text", default: []), children: try c.get("children", default: []))
    }
}

extension Dataview.TaskGroup: Decodable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(title: try c.decodeIfPresent(Dataview.Rich.self, forKey: Keys("title")), items: try c.get("items", default: []))
    }
}

extension Dataview.TaskItem: Decodable {
    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        self.init(
            text: try c.get("text", default: ""), status: try c.decodeIfPresent(String.self, forKey: Keys("status")),
            path: try c.get("path", default: ""), line: Int(try c.get("line", default: UInt(0))),
            raw: try c.get("raw", default: ""), children: try c.get("children", default: []))
    }
}
