// Wiki-link completion's text side (docs/spec-editor.md §6.3), for both
// platforms: the query typed after `[[`, and the edit that accepts a name.

public import Foundation

extension TextModel {
    /// `[[` before the caret on its line, and the query after it (no `]]`,
    /// `|` or `#` yet).
    public var linkQuery: (start: Int, text: String)? {
        let sel = selection.range
        guard sel.isEmpty else { return nil }
        let lr = lineRange(lineOf(sel.lowerBound))
        let before = slice(lr.lowerBound..<sel.lowerBound) as NSString
        let open = before.range(of: "[[", options: .backwards)
        guard open.location != NSNotFound else { return nil }
        let q = before.substring(from: open.location + 2)
        guard !q.contains("]]"), !q.contains("|"), !q.contains("#") else { return nil }
        return (lr.lowerBound + open.location + 2, q)
    }

    /// The name replaces the text from `start` up to the first `]]`, `|` or
    /// `#`, keeping an alias or heading and the closing brackets.
    public func acceptLink(_ name: String, start: Int) -> EditPlan {
        let lineEnd = lineRange(lineOf(start)).upperBound
        let rest = slice(start..<lineEnd) as NSString
        var stop: (Int, String)?
        for token in ["]]", "|", "#"] {
            let f = rest.range(of: token)
            if f.location != NSNotFound, stop.map({ f.location < $0.0 }) ?? true { stop = (f.location, token) }
        }
        let end = start + (stop?.0 ?? rest.length)
        let insert = stop == nil ? name + "]]" : name
        let caret: Int
        switch stop?.1 {
        case "|", "#": caret = start + name.utf16.count
        default: caret = start + name.utf16.count + 2
        }
        return .edit([TextEdit(start..<end, insert)], selection: .caret(caret), kind: .other)
    }
}
