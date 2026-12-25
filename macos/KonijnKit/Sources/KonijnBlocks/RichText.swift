// The text of a block as the editor shows it: no Markdown marks, only runs
// of text with what applies to them. `InlineParser` makes it from Markdown,
// `InlineWriter` turns it back.

/// Formatting of a run of text.
public struct Marks: OptionSet, Hashable, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let bold = Marks(rawValue: 1)
    public static let italic = Marks(rawValue: 2)
    public static let strike = Marks(rawValue: 4)
    public static let highlight = Marks(rawValue: 8)
    public static let code = Marks(rawValue: 16)
    /// How the note wrote it (`__x__`, `_x_`), kept when the block is
    /// written again. Not formatting of its own.
    public static let underscoreBold = Marks(rawValue: 32)
    public static let underscoreItalic = Marks(rawValue: 64)

    /// Without how it was written.
    public var formatting: Marks { subtracting([.underscoreBold, .underscoreItalic]) }
}

/// What a run is besides formatted text.
public enum Span: Hashable, Sendable {
    /// `[[target|text]]`; the target with its `#heading`.
    case wiki(target: String)
    /// `[text](destination)`; everything between the round brackets.
    case link(destination: String)
    /// Syntax shown as it is written (`$x$`, `[^1]`, `![[a.png]]`, `%%…%%`).
    case raw
}

/// A piece of text with one formatting.
public struct Run: Hashable, Sendable {
    public var text: String
    public var marks: Marks
    public var span: Span?

    public init(_ text: String, _ marks: Marks = [], span: Span? = nil) {
        self.text = text
        self.marks = marks
        self.span = span
    }
}

/// Formatted text. Neighbouring runs differ; none is empty.
public struct RichText: Hashable, Sendable {
    public private(set) var runs: [Run] = []

    public init() {}
    public init(_ text: String) { append(Run(text)) }
    public init(_ runs: [Run]) { for r in runs { append(r) } }

    public mutating func append(_ run: Run) {
        guard !run.text.isEmpty else { return }
        if let last = runs.last, last.marks == run.marks, last.span == run.span {
            runs[runs.count - 1].text += run.text
        } else {
            runs.append(run)
        }
    }

    public mutating func append(_ other: RichText) { for r in other.runs { append(r) } }

    public var string: String { runs.reduce(into: "") { $0 += $1.text } }
    public var isEmpty: Bool { runs.isEmpty }
    /// UTF-16 length, as `NSRange` counts.
    public var length: Int { runs.reduce(0) { $0 + $1.text.utf16.count } }

    /// The part in `range` (UTF-16).
    public func slice(_ range: Range<Int>) -> RichText {
        var out = RichText(), at = 0
        for r in runs {
            let n = r.text.utf16.count
            let lo = max(range.lowerBound, at), hi = min(range.upperBound, at + n)
            if lo < hi {
                let u = r.text.utf16
                let a = u.index(u.startIndex, offsetBy: lo - at), b = u.index(u.startIndex, offsetBy: hi - at)
                out.append(Run(String(r.text[a..<b]), r.marks, span: r.span))
            }
            at += n
        }
        return out
    }

    /// The text line by line (without the newlines).
    public var lines: [RichText] {
        var out = [RichText()]
        for r in runs {
            var first = true
            for part in r.text.split(separator: "\n", omittingEmptySubsequences: false) {
                if !first { out.append(RichText()) }
                first = false
                out[out.count - 1].append(Run(String(part), r.marks, span: r.span))
            }
        }
        return out
    }

    /// Whether both read the same: text, formatting (spaces have none that
    /// shows) and links.
    public func means(_ other: RichText) -> Bool {
        let a = units(), b = other.units()
        return a.count == b.count && zip(a, b).allSatisfy { $0 == $1 }
    }

    private struct Unit: Equatable {
        var unit: UInt16
        var marks: Marks
        var span: Span?
    }

    private func units() -> [Unit] {
        var out: [Unit] = []
        out.reserveCapacity(length)
        for r in runs {
            for u in r.text.utf16 {
                let space = u == 0x20 || u == 0x09 || u == 0x0A || u == 0xA0
                let marks = r.marks.formatting
                out.append(Unit(unit: u, marks: space ? marks.intersection(.code) : marks, span: r.span))
            }
        }
        return out
    }
}
