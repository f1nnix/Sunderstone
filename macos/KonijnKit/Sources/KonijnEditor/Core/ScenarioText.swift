// Scenario text: a note with its selection marked (`a|b`, `a‸b` where "|"
// is a table pipe, `«ab»`), as editor scenarios write it on both platforms.

public import Foundation

/// `a|b` / `«ab»` → text and selection (UTF-16).
public func unmark(_ s: String) -> (String, NSRange) {
    let raw = s.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
    // Tables use "‸" for the caret, since "|" is their pipe.
    let caret: Character = raw.contains("‸") ? "‸" : "|"
    var out = ""
    var a: Int?, b: Int?
    for ch in raw {
        switch ch {
        case caret: a = out.utf16.count; b = a
        case "«": a = out.utf16.count
        case "»": b = out.utf16.count
        default: out.append(ch)
        }
    }
    let x = a ?? out.utf16.count, y = b ?? x
    return (out, NSRange(location: min(x, y), length: abs(y - x)))
}

/// The text with the selection marked like `unmark` reads it.
public func mark(_ text: String, _ r: NSRange, caret: String) -> String {
    let ns = NSMutableString(string: text)
    if r.length == 0 {
        ns.insert(caret, at: r.location)
    } else {
        ns.insert("»", at: NSMaxRange(r))
        ns.insert("«", at: r.location)
    }
    return ns as String
}

