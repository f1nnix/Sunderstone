// KonijnDataview: ```dataviewjs (JavaScript) and ```dataview (DQL) blocks,
// run by Konijn itself against its own index of the vault (a port of
// src/dataview in the Rust app; docs/dataview.md describes what blocks can do).
//
// * `DataviewService` (main actor) is what the app and editor use: set the
//   vault, report vault changes, ask for a block's output (cached, re-run
//   when stale), toggle a task shown in a result. `outputDidChange` and
//   `version` say when to lay blocks out again.
// * `Dataview.Output` is what a block shows: tables, lists, task lists,
//   headers, paragraphs, errors and "No results", with text as inline
//   Markdown in parts (Output.swift).
// * The engine (Engine.swift) is one thread with a 16 MB stack and its own
//   JavaScriptCore virtual machine running JS/runtime.js (the Rust runtime,
//   unchanged), over the index (Index.swift, Meta.swift).

public import KonijnMarkdown

/// Dataview and DataviewJS, built into Konijn.
public enum Dataview {
    /// The language of a Dataview code block.
    public enum Language: String, Sendable, Hashable, CaseIterable {
        /// ` ```dataviewjs ` (JavaScript with the `dv` API).
        case js = "dataviewjs"
        /// ` ```dataview ` (a DQL query).
        case query = "dataview"

        /// The block language a code fence names (KonijnMarkdown's lowercase
        /// `lang`), if it is one of Dataview's. ` ```tasks ` is not.
        public init?(fence: String) {
            self.init(rawValue: fence)
        }

        /// The fence name, also the quiet label shown while there is no output.
        public var fence: String { rawValue }
    }

    /// The language and source of a fenced Dataview block, as outputs are
    /// keyed: the lines between the fences joined with `\n` (to the end of
    /// the note when the block isn't closed). `nil` for any other block.
    /// `units` is the UTF-16 text `doc` was parsed from. (Rust:
    /// `layout_dataview` in src/editor/layout/dataview.rs.)
    public static func block(_ block: Block, in doc: Document, units: [UInt16]) -> (language: Language, source: String)? {
        guard case .code(let lang, let closed) = block.kind, let language = Language(fence: lang) else { return nil }
        let start = block.lines.lowerBound
        let end = closed ? block.lines.upperBound - 1 : block.lines.upperBound
        let source = (start + 1..<max(end, start + 1))
            .map { String(decoding: units[doc.lines[$0].range], as: UTF16.self) }
            .joined(separator: "\n")
        return (language, source)
    }
}
