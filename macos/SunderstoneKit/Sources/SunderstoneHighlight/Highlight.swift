// Per-line syntax highlighter for fenced code blocks, and TeX → Unicode.
//
// The tokenizers and the TeX renderer are the Rust core's
// (core/sunderstone-markdown: `highlight`, `tex`), reached through SunderstoneRust.
// Tokens cross packed (`u32` words, see `highlight_line_packed` in
// core/sunderstone-ffi/src/editor.rs) and are decoded here. They are sorted,
// non-overlapping ranges of UTF-16 code units into the line, so they map 1:1
// onto `NSString` ranges. `HighlightState` carries block comments,
// multi-line strings and open HTML tags across lines.

import Foundation
import SunderstoneRust

/// What a highlighted token is; the editor maps each kind to a colour.
/// The order is the Rust `TokenKind::ALL` order the packed tokens use.
public enum TokenKind: Sendable, Hashable, CaseIterable {
    case keyword
    case string
    case comment
    case number
    case type
    case function
    case constant
    case attribute
    case `operator`
    case punctuation
    case property
    case tag
}

/// One token of a highlighted line.
public struct HighlightToken: Sendable, Hashable {
    /// UTF-16 code-unit offsets relative to the start of the line (not the
    /// document): add the line's location to get an `NSString` range in the
    /// text storage.
    public var range: Range<Int>
    public var kind: TokenKind

    public init(range: Range<Int>, kind: TokenKind) {
        self.range = range
        self.kind = kind
    }
}

/// Carries multi-line state (block comments, multi-line strings, open HTML
/// tags) from one line of a code block to the next.
///
/// Start every code block with `HighlightState()` and pass the same value to
/// each of its lines in order. The default value means "nothing open".
public struct HighlightState: Sendable, Hashable {
    /// The Rust `HighlightState` as one number (`to_raw` / `from_raw`).
    var inner: UInt32

    public init() {
        inner = 0
    }
}

/// Tokenize one line of code.
///
/// - Parameters:
///   - line: The line's text, without its line break.
///   - lang: The fence's info string (`rust`, `py`, `json`, …), matched
///     case-insensitively; unknown or empty names get a generic highlighter.
///   - state: Multi-line state from the previous line of the same block;
///     updated for the next one.
/// - Returns: Sorted, non-overlapping, non-empty tokens whose ranges are
///   UTF-16 offsets into `line`.
public func highlightLine(_ line: String, lang: String, state: inout HighlightState) -> [HighlightToken] {
    // A bridged string (an NSString underneath) crosses faster as UTF-16.
    guard line.isContiguousUTF8 else { return highlightLine(utf16: Array(line.utf16), lang: lang, state: &state) }
    let packed = highlightLinePacked(line: line, lang: lang, state: state.inner)
    return decodeTokens(packed, state: &state)
}

/// Tokenize one line of code given as UTF-16 code units (for example the
/// characters of an `NSString` line range). Ranges are offsets into `line`.
public func highlightLine(utf16 line: [UInt16], lang: String, state: inout HighlightState) -> [HighlightToken] {
    line.withUnsafeBufferPointer { highlightLine(utf16: $0, lang: lang, state: &state) }
}

/// Tokenize one line of code given as UTF-16 code units. Ranges are offsets
/// into `line`. Lone surrogates are tolerated and treated as non-letters.
public func highlightLine(
    utf16 line: UnsafeBufferPointer<UInt16>,
    lang: String,
    state: inout HighlightState
) -> [HighlightToken] {
    highlightLines(utf16: line, lines: [0..<line.count], lang: lang, state: &state).first ?? []
}

/// Tokenize consecutive lines of one code block in one call: what styling a
/// block wants (one call per line costs more in crossing to Rust than the
/// highlighting itself).
///
/// - Parameters:
///   - units: UTF-16 code units holding the lines (a note's, or a block's).
///   - lines: Each line's range in `units`, without its line break, in the
///     block's order.
///   - state: The state before the first line; updated past the last one.
/// - Returns: Per line, its tokens (ranges relative to the line's start).
public func highlightLines(
    utf16 units: UnsafeBufferPointer<UInt16>,
    lines: [Range<Int>],
    lang: String,
    state: inout HighlightState
) -> [[HighlightToken]] {
    guard !lines.isEmpty else { return [] }
    // Only the span the lines cover crosses.
    let lo = max(0, lines.map(\.lowerBound).min() ?? 0)
    let hi = min(units.count, max(lo, lines.map(\.upperBound).max() ?? 0))
    let data = Data(buffer: UnsafeBufferPointer(rebasing: units[lo..<hi]))
    var bounds: [UInt32] = []
    bounds.reserveCapacity(lines.count * 2)
    for r in lines {
        bounds.append(UInt32(clamping: max(0, r.lowerBound - lo)))
        bounds.append(UInt32(clamping: max(0, r.upperBound - lo)))
    }
    let packed = highlightLinesPacked(units: data, lines: bounds, lang: lang, state: state.inner)
    return decodeLines(packed, count: lines.count, state: &state)
}
/// Approximate a TeX math expression with Unicode text (Greek letters,
/// operators, relations, arrows, big operators, `\frac`, `\sqrt`, scripts,
/// font commands, accents). The output never contains a newline.
public func renderTeX(_ tex: String) -> String {
    renderTex(tex: tex)
}

/// Words: the next state, the token count, then `start`, `end`, `kind` per token.
private func decodeTokens(_ packed: Data, state: inout HighlightState) -> [HighlightToken] {
    decodeLines(packed, count: 1, state: &state).first ?? []
}

/// `count` lines of words, one after the other (see `decodeTokens`).
private func decodeLines(_ packed: Data, count lines: Int, state: inout HighlightState) -> [[HighlightToken]] {
    packed.withUnsafeBytes { raw -> [[HighlightToken]] in
        let words = raw.count / 4
        @inline(__always) func word(_ i: Int) -> UInt32 {
            UInt32(littleEndian: raw.loadUnaligned(fromByteOffset: i * 4, as: UInt32.self))
        }
        let kinds = TokenKind.allCases
        var out: [[HighlightToken]] = []
        out.reserveCapacity(lines)
        var at = 0
        while out.count < lines, at + 2 <= words {
            state.inner = word(at)
            let count = min(Int(word(at + 1)), (words - at - 2) / 3)
            at += 2
            var tokens: [HighlightToken] = []
            tokens.reserveCapacity(count)
            for _ in 0..<count {
                let start = Int(word(at)), end = Int(word(at + 1)), kind = Int(word(at + 2))
                at += 3
                guard start <= end, kind < kinds.count else { continue }
                tokens.append(HighlightToken(range: start..<end, kind: kinds[kind]))
            }
            out.append(tokens)
        }
        while out.count < lines { out.append([]) }
        return out
    }
}
