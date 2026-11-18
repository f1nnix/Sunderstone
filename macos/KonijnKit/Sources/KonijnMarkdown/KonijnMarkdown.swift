// KonijnMarkdown: the Obsidian-flavoured Markdown syntax model for the Konijn
// editor.
//
// * `Markdown.parse` turns a note into a line-oriented `Document`.
// * `Tasks` reads and edits task lines in the Obsidian Tasks format.
// * `Properties` / `parseProperties` read and edit a note's frontmatter.
//
// Every range in the model is a `Range<Int>` of UTF-16 code units into the
// full document text, so it maps 1:1 to `NSRange` in TextKit.

public import Foundation

/// Entry points of the Markdown model.
public enum Markdown {
    /// Parse a note into its line-oriented syntax model.
    ///
    /// Ranges in the result are UTF-16 offsets into `text`.
    public static func parse(_ text: String) -> Document {
        parse(utf16: Array(text.utf16))
    }

    /// Parse a note given as UTF-16 code units (e.g. from an `NSString`).
    public static func parse(utf16 units: [UInt16]) -> Document {
        if units.isEmpty {
            return Document(lines: [Line(range: 0..<0, kind: .blank, content: 0..<0)], blocks: [])
        }
        return units.withUnsafeBufferPointer { buf in
            var parser = BlockParser(buf.baseAddress!, count: buf.count)
            return parser.run()
        }
    }

    /// Parse the text of an `NSString` (e.g. `NSTextStorage.string`) without
    /// bridging it to a Swift `String` first.
    public static func parse(_ string: NSString) -> Document {
        let n = string.length
        var units = [UInt16](repeating: 0, count: n)
        if n > 0 {
            units.withUnsafeMutableBufferPointer { buf in
                string.getCharacters(buf.baseAddress!, range: NSRange(location: 0, length: n))
            }
        }
        return parse(utf16: units)
    }
}
