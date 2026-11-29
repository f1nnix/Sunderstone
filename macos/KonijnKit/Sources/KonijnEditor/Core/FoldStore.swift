// Which blocks of a note are folded, kept between launches (both apps): per
// note file, each folded item's or heading's line and its text then, so the
// fold finds its line again when lines above it came or went. View state
// only: the note's text never changes for it.

public import Foundation
public import KonijnMarkdown

public enum FoldStore {
    static let key = "KonijnFolds"
    /// Notes kept at most (the least recently folded go first).
    static let limit = 400

    struct Entry: Codable {
        var lines: [Int]
        var texts: [String]
        var at: Double
    }

    nonisolated(unsafe) static var defaults = UserDefaults.standard

    static func load() -> [String: Entry] {
        guard let data = defaults.data(forKey: key) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    static func save(_ all: [String: Entry]) {
        var all = all
        if all.count > limit {
            for (k, _) in all.sorted(by: { $0.value.at < $1.value.at }).prefix(all.count - limit) { all[k] = nil }
        }
        if let data = try? JSONEncoder().encode(all) { defaults.set(data, forKey: key) }
    }

    /// Remember the folded items and headings (`starts`: their line starts)
    /// of `note`.
    public static func remember(_ starts: Set<Int>, of note: URL, model m: TextModel) {
        var lines: [Int] = []
        var texts: [String] = []
        for at in starts.sorted() where at <= m.length {
            let li = m.lineOf(at)
            guard m.lineRange(li).lowerBound == at, m.canFold(line: li) else { continue }
            lines.append(li)
            texts.append(m.lineText(li).trimmingCharacters(in: .whitespaces))
        }
        var all = load()
        all[note.path] = lines.isEmpty ? nil : Entry(lines: lines, texts: texts, at: Date().timeIntervalSince1970)
        save(all)
    }

    /// The line starts of `note`'s folded items and headings, found again
    /// in `m`.
    public static func folds(of note: URL, model m: TextModel) -> Set<Int> {
        guard let e = load()[note.path] else { return [] }
        let o = m.outline
        let headings = (0..<m.lineCount).filter { HeadingFolds.isHeading(m.doc, $0) }
        var out = Set<Int>()
        for (li, text) in zip(e.lines, e.texts) {
            let found = text.hasPrefix("#") ? TextModel.findLine(m, among: headings, line: li, text: text) : TextModel.findItemLine(m, o, line: li, text: text)
            guard let found else { continue }
            out.insert(m.lineRange(found).lowerBound)
        }
        return out
    }
}

extension TextModel {
    /// The item line that was `line` with `text` (trimmed): that line if it
    /// still has the text, else the nearest item line that has it, else
    /// `line` if it is an item; nil otherwise.
    public static func findItemLine(_ m: TextModel, _ o: Outline, line: Int, text: String) -> Int? {
        findLine(m, among: o.items.map(\.line), line: line, text: text)
    }

    /// The line of `candidates` (in order) that was `line` with `text`, as
    /// `findItemLine` finds an item.
    static func findLine(_ m: TextModel, among candidates: [Int], line: Int, text: String) -> Int? {
        let trimmed = { (li: Int) in m.lineText(li).trimmingCharacters(in: .whitespaces) }
        let isOne = { (li: Int) in li >= 0 && li < m.lineCount && candidates.contains(li) }
        if isOne(line), trimmed(line) == text { return line }
        let same = candidates.filter { trimmed($0) == text }
        if let best = same.min(by: { abs($0 - line) < abs($1 - line) }) { return best }
        if isOne(line) { return line }
        return nil
    }
}
