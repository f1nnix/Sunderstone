public import Foundation

/// What the agents' bridge asks of an editor (`konijn editor select`),
/// worked out on the editor's text: a line's range, the next place a text
/// is, the line an offset is on. Lines are 1-based; offsets and ranges are
/// UTF-16, as `NSString` and the core count them.
public enum TextQueries {
    /// Line `line` of `text`, without its line break; nil before the first
    /// line or past the last (a text ending with a line break has no empty
    /// line after it; an empty text has one empty line).
    public static func lineRange(_ text: String, line: Int) -> NSRange? {
        guard line >= 1 else { return nil }
        let ns = text as NSString
        var start = 0
        for _ in 1..<line {
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: start, length: ns.length - start))
            guard nl.location != NSNotFound else { return nil }
            start = nl.location + 1
        }
        if start == ns.length && line > 1 { return nil }
        let nl = ns.range(of: "\n", options: [], range: NSRange(location: start, length: ns.length - start))
        let end = nl.location == NSNotFound ? ns.length : nl.location
        return NSRange(location: start, length: end - start)
    }

    /// How many lines `text` has (as `lineRange` counts them).
    public static func lineCount(_ text: String) -> Int {
        let ns = text as NSString
        var n = 1
        var at = 0
        while true {
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: at, length: ns.length - at))
            guard nl.location != NSNotFound else { return n }
            at = nl.location + 1
            if at == ns.length { return n }
            n += 1
        }
    }

    /// The next place `needle` is in `text` at or after `from` (case
    /// aside), else the first from the top; nil when it isn't there.
    public static func find(_ needle: String, in text: String, from: Int) -> NSRange? {
        guard !needle.isEmpty else { return nil }
        let ns = text as NSString
        let from = min(max(0, from), ns.length)
        let after = ns.range(of: needle, options: .caseInsensitive, range: NSRange(location: from, length: ns.length - from))
        if after.location != NSNotFound { return after }
        let any = ns.range(of: needle, options: .caseInsensitive)
        return any.location == NSNotFound ? nil : any
    }

    /// The line UTF-16 offset `offset` of `text` is on.
    public static func line(at offset: Int, in text: String) -> Int {
        let ns = text as NSString
        let end = min(max(0, offset), ns.length)
        var n = 1
        var at = 0
        while at < end {
            let nl = ns.range(of: "\n", options: [], range: NSRange(location: at, length: end - at))
            guard nl.location != NSNotFound else { break }
            n += 1
            at = nl.location + 1
        }
        return n
    }
}
