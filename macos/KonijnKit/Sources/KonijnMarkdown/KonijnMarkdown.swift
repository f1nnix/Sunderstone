// KonijnMarkdown: the Obsidian-flavoured Markdown syntax model for the Konijn
// editor.
//
// * `Markdown.parse` turns a note into a line-oriented `Document`. The parser
//   is the Rust core's (core/konijn-markdown), reached through KonijnRust:
//   the document crosses packed (`PackedDocument`) and is decoded here.
// * `Tasks` reads and edits task lines in the Obsidian Tasks format.
// * `Properties` / `parseProperties` read and edit a note's frontmatter.
//
// Every range in the model is a `Range<Int>` of UTF-16 code units into the
// full document text, so it maps 1:1 to `NSRange` in TextKit.

public import Foundation
import KonijnRust

/// Entry points of the Markdown model.
public enum Markdown {
    /// Parse a note into its line-oriented syntax model.
    ///
    /// Ranges in the result are UTF-16 offsets into `text`.
    public static func parse(_ text: String) -> Document {
        // A native string crosses as UTF-8 at memory speed; a bridged one
        // (an NSString underneath) is faster in its own UTF-16.
        guard text.isContiguousUTF8 else { return parse(text as NSString) }
        return decode(parseMarkdownPacked(text: text)) { plainLines(text.utf16) }
    }

    /// Parse a note given as UTF-16 code units (e.g. from an `NSString`).
    /// Lone surrogates are tolerated (one unit each).
    public static func parse(utf16 units: [UInt16]) -> Document {
        let data = units.withUnsafeBytes { Data($0) }
        return decode(parseMarkdownPackedUtf16(units: data)) { plainLines(units) }
    }

    /// Parse the text of an `NSString` (e.g. `NSTextStorage.string`): its
    /// UTF-16 is copied out as it is, without bridging to a Swift `String`.
    public static func parse(_ string: NSString) -> Document {
        let n = string.length
        var data = Data(count: n * MemoryLayout<unichar>.size)
        if n > 0 {
            data.withUnsafeMutableBytes { raw in
                string.getCharacters(raw.baseAddress!.assumingMemoryBound(to: unichar.self), range: NSRange(location: 0, length: n))
            }
        }
        return decode(parseMarkdownPackedUtf16(units: data)) { plainLines((string as String).utf16) }
    }

    /// Pasted text as outline items `depth` tabs in, one line per string: a
    /// paragraph is an item (its other lines its continuation lines), a
    /// list keeps its nesting, a heading becomes an item, code, tables and
    /// quotes go under the item before them; blank lines and rules go.
    public static func outlineItems(_ text: String, depth: Int) -> [String] {
        KonijnRust.outlineItems(text: text, depth: UInt32(clamping: max(0, depth)))
    }

    /// A note made an outline (Format ▸ Convert to Outline): headings
    /// become blocks with what follows them under them, paragraphs blocks,
    /// code, tables and quotes the content of the block before them.
    public static func convertToOutline(_ text: String) -> String {
        outlineConvert(text: text)
    }

    private static func decode(_ packed: Data, fallback: () -> Document) -> Document {
        if let doc = PackedDocument.decode(packed) { return doc }
        // Only a Swift side out of step with the library gets here.
        assertionFailure("the packed Markdown model did not decode")
        return fallback()
    }

    /// Every line a paragraph (or blank): the fallback that keeps the line
    /// ranges right.
    static func plainLines<S: Sequence<UInt16>>(_ units: S) -> Document {
        var lines: [Line] = []
        var start = 0, i = 0, blank = true
        for u in units {
            if u == 0x0A {
                lines.append(Line(range: start..<i, kind: blank ? .blank : .paragraph, content: start..<i))
                start = i + 1
                blank = true
            } else if u != 0x20, u != 0x09, u != 0x0D {
                blank = false
            }
            i += 1
        }
        lines.append(Line(range: start..<i, kind: blank ? .blank : .paragraph, content: start..<i))
        return Document(lines: lines, blocks: [])
    }
}
