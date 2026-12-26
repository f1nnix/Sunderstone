// How a note made of what was shared is called and what is written in it.

public import Foundation

public enum ShareNames {
    /// A name a file can have in a folder of notes; nil: none is left. A dot
    /// at the start would hide it.
    public static func file(_ name: String) -> String? {
        let s = String(name.map { "/\\:".contains($0) || $0.isNewline ? "-" : $0 }).trimmingCharacters(in: .whitespacesAndNewlines)
        let ext = (s as NSString).pathExtension
        var stem = ext.isEmpty ? s : (s as NSString).deletingPathExtension
        stem = String(stem.drop { $0 == "." || $0 == " " })
        while stem.utf8.count + ext.utf8.count > 230 { stem.removeLast() }
        guard !stem.isEmpty else { return nil }
        return ext.isEmpty ? stem : stem + "." + ext
    }

    /// Markdown under any of its names is a note: `.md`.
    public static func isMarkdown(_ name: String) -> Bool { ["md", "markdown", "mdown", "mkd", "mkdn", "mdwn"].contains((name as NSString).pathExtension.lowercased()) }

    /// Texts and links that came together are one note: its name (nil:
    /// nothing in it to call it by) and its text.
    public static func note(of parts: [SharedPart]) -> (name: String?, text: String)? {
        var texts: [String] = [], links: [(URL, String?)] = []
        for p in parts {
            switch p {
            case .text(let t): if !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { texts.append(t) }
            case .link(let u, let title): links.append((u, title?.trimmingCharacters(in: .whitespacesAndNewlines)))
            case .file: break
            }
        }
        // Some apps say the link once more as text.
        texts.removeAll { t in links.contains { $0.0.absoluteString == t.trimmingCharacters(in: .whitespacesAndNewlines) } }
        guard !texts.isEmpty || !links.isEmpty else { return nil }
        let title = links.lazy.compactMap { $0.1.flatMap(short) }.first ?? texts.first.flatMap(short) ?? links.first?.0.host()
        let body = texts + links.map { u, title in
            guard let title, !title.isEmpty else { return "<\(u.absoluteString)>" }
            let label = title.replacing(/\s+/, with: " ").replacing("\\", with: "\\\\").replacing("[", with: "\\[").replacing("]", with: "\\]")
            return "[\(label)](\(u.absoluteString.replacing("(", with: "%28").replacing(")", with: "%29")))"
        }
        return (title.flatMap(file), body.joined(separator: "\n\n") + (body.last?.hasSuffix("\n") == true ? "" : "\n"))
    }

    /// The first line with words in it, without Markdown's marks and what a
    /// link to the note can't have, about sixty characters of it.
    static func short(_ text: String) -> String? {
        for line in text.split(whereSeparator: \.isNewline) {
            var s = line.trimmingCharacters(in: .whitespaces)
            s = s.replacing(/^(#{1,6}\s+|>\s*|[-*+]\s+(\[.\]\s+)?|\d+[.)]\s+)/, with: "").replacing(/[*`\[\]#^]/, with: "").replacing("|", with: "-").replacing(/\s+/, with: " ").trimmingCharacters(in: .whitespaces)
            guard s.contains(where: { $0.isLetter || $0.isNumber }) else { continue }
            if s.count > 60 {
                let cut = s.prefix(60)
                s = String(cut[..<(cut.lastIndex(of: " ").flatMap { cut.distance(from: cut.startIndex, to: $0) > 30 ? $0 : nil } ?? cut.endIndex)])
            }
            return s.trimmingCharacters(in: CharacterSet(charactersIn: " .,:;-"))
        }
        return nil
    }
}
