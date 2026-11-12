import AppKit
import UniformTypeIdentifiers

/// Menu item that runs a closure.
final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void
    init(_ title: String, key: String = "", _ handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: key)
        self.target = self
    }
    required init(coder: NSCoder) { fatalError() }
    @objc private func run() { handler() }
}

extension EditorController {
    var editable: Bool { mode != .reading && textView != nil }
    var nsText: NSString { document.nsText }
    var selection: NSRange { textView?.selectedRange() ?? NSRange(location: 0, length: 0) }
    var indentUnit: String { AppSettings.shared.useTabs ? "\t" : String(repeating: " ", count: theme.tabSize) }

    private func char(_ i: Int) -> unichar? { i >= 0 && i < nsText.length ? nsText.character(at: i) : nil }

    /// Groups several replacements into a single undo step.
    func editGroup(_ body: () -> Void) {
        let um = document.undoManager
        um.beginUndoGrouping()
        body()
        um.endUndoGrouping()
    }

    func insertAtSelection(_ s: String, caretOffset: Int? = nil) {
        let sel = selection
        let len = (s as NSString).length
        replace(sel, with: s, select: NSRange(location: sel.location + (caretOffset ?? len), length: 0))
    }

    /// Full line ranges (without terminators) covered by the selection.
    func selectedLineRanges() -> [NSRange] {
        let sel = selection
        var result: [NSRange] = []
        var start = 0, end = 0, contentsEnd = 0
        var loc = sel.location
        let last = sel.length > 0 ? sel.max - 1 : sel.location
        repeat {
            nsText.getLineStart(&start, end: &end, contentsEnd: &contentsEnd, for: NSRange(location: Swift.min(loc, nsText.length), length: 0))
            result.append(NSRange(location: start, length: contentsEnd - start))
            if end <= loc { break }
            loc = end
        } while loc <= last && loc < nsText.length
        return result
    }

    // MARK: Newline

    func handleNewline(shift: Bool) -> Bool {
        guard editable else { return false }
        let sel = selection
        let loc = sel.location
        guard let b = model.block(containing: loc), let l = b.line(containing: loc) else { return false }
        let ns = nsText

        if shift {
            if let li = l.list {
                let indent = ns.substring(with: li.indentRange) + String(repeating: " ", count: Swift.max(2, li.contentStart - li.markerRange.location))
                insertAtSelection("\n" + indent)
                return true
            }
            return false
        }

        switch b.kind {
        case .list, .quote, .callout:
            guard AppSettings.shared.smartLists || b.kind != .list else { return false }
            let quotePrefix = l.quotePrefix.length > 0 ? normalizedQuotePrefix(l.quoteDepth) : ""
            if let li = l.list {
                guard loc >= li.contentStart || loc == l.range.max else { return false }
                let content = NSRange(location: li.contentStart, length: Swift.max(0, l.range.max - li.contentStart))
                let empty = ns.substring(with: content).trimmingCharacters(in: .whitespaces).isEmpty
                if empty && sel.length == 0 {
                    if li.indentRange.length > 0 {
                        outdentLine(at: l.range.location)
                    } else {
                        replace(NSRange(location: li.indentRange.location, length: l.range.max - li.indentRange.location), with: "",
                                select: NSRange(location: li.indentRange.location, length: 0))
                    }
                    return true
                }
                var prefix = ns.substring(with: li.indentRange)
                if li.ordered {
                    prefix += "\(li.number + 1)\(Character(UnicodeScalar(li.delimiter)!)) "
                } else {
                    prefix += String(Character(UnicodeScalar(li.bullet)!)) + " "
                }
                if li.task != nil { prefix += "[ ] " }
                editGroup {
                    insertAtSelection("\n" + quotePrefix + prefix)
                    if li.ordered { renumberList(at: selection.location) }
                }
                return true
            }
            if b.kind == .list { return false }
            // quote / callout continuation
            let content = ns.substring(with: l.content).trimmingCharacters(in: .whitespaces)
            if content.isEmpty && sel.length == 0 && !(b.kind == .callout && l === b.lines.first) {
                replace(l.range, with: "", select: NSRange(location: l.range.location, length: 0))
                return true
            }
            insertAtSelection("\n" + quotePrefix)
            return true
        case .code:
            let lineStr = ns.substring(with: NSRange(location: l.range.location, length: loc - l.range.location))
            let ws = String(lineStr.prefix { $0 == " " || $0 == "\t" })
            if !ws.isEmpty && !l.isFence {
                insertAtSelection("\n" + ws)
                return true
            }
            return false
        case .table:
            return insertTableRowBelow()
        default:
            return false
        }
    }

    private func normalizedQuotePrefix(_ depth: Int) -> String {
        String(repeating: "> ", count: depth)
    }

    func renumberList(at location: Int) {
        guard let b = model.block(containing: location), b.kind == .list || b.kind == .quote else { return }
        var counters: [Int: Int] = [:]
        var edits: [(NSRange, String)] = []
        var lastLevel = -1
        for l in b.lines {
            guard let li = l.list else { continue }
            if li.level < lastLevel { for k in counters.keys where k > li.level { counters[k] = nil } }
            lastLevel = li.level
            guard li.ordered else { counters[li.level] = nil; continue }
            if let n = counters[li.level] {
                let expected = n + 1
                counters[li.level] = expected
                if li.number != expected {
                    let numRange = NSRange(location: li.markerRange.location, length: li.markerRange.length - 1)
                    edits.append((numRange, "\(expected)"))
                }
            } else {
                counters[li.level] = li.number
            }
        }
        let sel = selection
        var shift = 0
        for (r, s) in edits.reversed() {
            replace(r, with: s)
            if r.location < sel.location { shift += (s as NSString).length - r.length }
        }
        if !edits.isEmpty { textView?.setSelectedRange(NSRange(location: sel.location + shift, length: sel.length)) }
    }

    // MARK: Tab / indentation

    func handleTab(backward: Bool) -> Bool {
        guard editable else { return false }
        let sel = selection
        if let b = model.block(containing: sel.location), b.kind == .table {
            moveToCell(forward: !backward)
            return true
        }
        let lines = selectedLineRanges()
        let touchesList = lines.contains { r in model.line(containing: r.location)?.list != nil }
        if touchesList || lines.count > 1 {
            var targets = lines.map { $0.location }
            if lines.count == 1, let b = model.block(containing: sel.location), let li = b.lineIndex(containing: sel.location), let item = b.lines[li].list {
                var j = li + 1
                while j < b.lines.count {
                    if let o = b.lines[j].list, o.level <= item.level { break }
                    targets.append(b.lines[j].range.location)
                    j += 1
                }
            }
            editGroup {
                for start in targets.reversed() {
                    if backward { outdentLine(at: start) } else { indentLine(at: start) }
                }
            }
            if lines.count > 1 {
                let first = model.line(containing: lines[0].location)?.range.location ?? lines[0].location
                let lastLine = selectedLineRanges().last ?? lines[0]
                textView?.setSelectedRange(NSRange(location: first, length: lastLine.max - first))
            }
            return true
        }
        if backward {
            outdentLine(at: lines.first?.location ?? sel.location)
            return true
        }
        insertAtSelection(indentUnit)
        return true
    }

    private func indentInsertionPoint(lineStart: Int) -> Int {
        if let l = model.line(containing: lineStart) {
            if let li = l.list { return li.indentRange.location }
            return l.content.location
        }
        return lineStart
    }

    func indentLine(at lineStart: Int) {
        let p = indentInsertionPoint(lineStart: lineStart)
        let sel = selection
        replace(NSRange(location: p, length: 0), with: indentUnit)
        let d = (indentUnit as NSString).length
        textView?.setSelectedRange(NSRange(location: sel.location >= p ? sel.location + d : sel.location, length: sel.length))
    }

    func outdentLine(at lineStart: Int) {
        let p = indentInsertionPoint(lineStart: lineStart)
        var n = 0
        if char(p) == 9 { n = 1 } else {
            while n < theme.tabSize, char(p + n) == 32 { n += 1 }
        }
        guard n > 0 else { return }
        let sel = selection
        replace(NSRange(location: p, length: n), with: "")
        var loc = sel.location
        if loc > p { loc = Swift.max(p, loc - n) }
        textView?.setSelectedRange(NSRange(location: loc, length: sel.length))
    }

    // MARK: Delete

    private static let pairs: [unichar: unichar] = [40: 41, 91: 93, 123: 125, 34: 34, 96: 96, 42: 42, 61: 61, 36: 36]

    func handleDeleteBackward() -> Bool {
        guard editable else { return false }
        let sel = selection
        guard sel.length == 0, sel.location > 0 else { return false }
        let loc = sel.location
        if AppSettings.shared.autoPairBrackets, let prev = char(loc - 1), let next = char(loc), EditorController.pairs[prev] == next, prev != 42, prev != 61 {
            replace(NSRange(location: loc - 1, length: 2), with: "", select: NSRange(location: loc - 1, length: 0))
            return true
        }
        guard mode == .live, let b = model.block(containing: loc) else { return false }
        if b.kind == .table, char(loc - 1) == 124 {
            textView?.setSelectedRange(NSRange(location: loc - 1, length: 0))
            return true
        }
        if let l = b.line(containing: loc), let li = l.list, loc == li.contentStart {
            if li.task != nil, let tr = li.taskRange {
                replace(NSRange(location: tr.location, length: li.contentStart - tr.location), with: "", select: NSRange(location: tr.location, length: 0))
            } else if li.indentRange.length > 0 {
                outdentLine(at: l.range.location)
            } else {
                replace(NSRange(location: li.markerRange.location, length: li.contentStart - li.markerRange.location), with: "",
                        select: NSRange(location: li.markerRange.location, length: 0))
            }
            return true
        }
        return false
    }

    func handleDeleteForward() -> Bool {
        guard editable, mode == .live else { return false }
        let sel = selection
        guard sel.length == 0, let b = model.block(containing: sel.location), b.kind == .table, char(sel.location) == 124 else { return false }
        textView?.setSelectedRange(NSRange(location: sel.location + 1, length: 0))
        return true
    }

    // MARK: Typing

    private static let wrapPairs: [String: (String, String)] = [
        "*": ("*", "*"), "_": ("_", "_"), "`": ("`", "`"), "=": ("=", "="), "~": ("~", "~"), "$": ("$", "$"),
        "[": ("[", "]"), "(": ("(", ")"), "\"": ("\"", "\""), "{": ("{", "}"), "%": ("%", "%"),
    ]
    private static let openPairs: [String: String] = ["(": ")", "[": "]", "{": "}", "\"": "\"", "`": "`"]
    private static let closers: Set<String> = [")", "]", "}", "\"", "`"]

    func handleInsert(_ s: String, replacementRange: NSRange) -> Bool {
        guard editable, let tv = textView, !tv.hasMarkedText() else { return false }
        let settings = AppSettings.shared
        let sel = replacementRange.location != NSNotFound ? replacementRange : tv.selectedRange()
        guard (s as NSString).length == 1 else { return false }

        if sel.length > 0, settings.autoPairMarkdown || settings.autoPairBrackets, let (open, close) = EditorController.wrapPairs[s] {
            let isBracket = EditorController.openPairs[s] != nil
            if (isBracket && settings.autoPairBrackets) || (!isBracket && settings.autoPairMarkdown) {
                let inner = nsText.substring(with: sel)
                replace(sel, with: open + inner + close, select: NSRange(location: sel.location + (open as NSString).length, length: sel.length))
                return true
            }
        }
        guard sel.length == 0, settings.autoPairBrackets else { return false }
        let loc = sel.location
        let nextChar = char(loc).map { String(Character(UnicodeScalar($0) ?? " ")) }
        if EditorController.closers.contains(s), nextChar == s {
            tv.setSelectedRange(NSRange(location: loc + 1, length: 0))
            return true
        }
        if let close = EditorController.openPairs[s] {
            let nextOK = nextChar == nil || nextChar == "\n" || nextChar == " " || nextChar == "\t" || EditorController.closers.contains(nextChar!) || nextChar == "|"
            guard nextOK else { return false }
            if s == "\"" || s == "`" {
                if let p = char(loc - 1), let scalar = UnicodeScalar(p), CharacterSet.alphanumerics.contains(scalar) { return false }
            }
            replace(sel, with: s + close, select: NSRange(location: loc + 1, length: 0))
            return true
        }
        return false
    }

    // MARK: Copy line

    func copyCurrentLine(cut: Bool) {
        let ns = nsText
        let sel = selection
        let full = ns.lineRange(for: NSRange(location: Swift.min(sel.location, ns.length), length: 0))
        guard full.length > 0 else { return }
        var str = ns.substring(with: full)
        if !str.hasSuffix("\n") { str += "\n" }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(str, forType: .string)
        if cut, editable { replace(full, with: "", select: NSRange(location: full.location, length: 0)) }
    }

    // MARK: Paste & drop

    func handlePaste() -> Bool {
        guard editable else { return false }
        let pb = NSPasteboard.general
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty,
           pb.string(forType: .string) == nil || urls.count > 0 && pb.types?.contains(.fileURL) == true {
            insertFiles(urls, at: selection)
            return true
        }
        if pb.string(forType: .string) == nil, let data = pb.data(forType: .png) ?? pb.data(forType: .tiff) {
            pasteImageData(data)
            return true
        }
        if let s = pb.string(forType: .string) {
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            let sel = selection
            if sel.length > 0, !trimmed.contains(" "), let u = URL(string: trimmed), let scheme = u.scheme, ["http", "https", "mailto", "obsidian", "file"].contains(scheme) {
                let text = nsText.substring(with: sel)
                replace(sel, with: "[\(text)](\(trimmed))", select: NSRange(location: sel.location + (text as NSString).length + (trimmed as NSString).length + 4, length: 0))
                return true
            }
            if AppSettings.shared.convertPastedHTML, let html = pb.string(forType: .html), let md = HTMLConverter.markdown(fromHTML: html), !md.isEmpty {
                insertAtSelection(md)
                return true
            }
        }
        return false
    }

    private func pasteImageData(_ data: Data) {
        guard let vault = document.vault, let rep = NSBitmapImageRep(data: data), let png = rep.representation(using: .png, properties: [:]) else { return }
        let f = DateFormatter()
        f.dateFormat = "yyyyMMddHHmmss"
        let name = "Pasted image \(f.string(from: Date())).png"
        if let url = vault.writeAttachment(data: png, preferredName: name, near: document.url) {
            insertAtSelection("![[\(url.lastPathComponent)]]")
        }
    }

    func insertFiles(_ urls: [URL], at range: NSRange) {
        guard let vault = document.vault else { return }
        var parts: [String] = []
        for u in urls {
            var target = u
            if !vault.contains(u) {
                guard let copied = vault.importAttachment(from: u, near: document.url) else { continue }
                target = copied
            }
            parts.append(vault.linkText(for: target, from: document.url, embed: Vault.isEmbeddable(target)))
        }
        guard !parts.isEmpty else { return }
        let s = parts.joined(separator: "\n")
        replace(range, with: s, select: NSRange(location: range.location + (s as NSString).length, length: 0))
    }

    func handleDrop(_ info: NSDraggingInfo) -> Bool {
        guard editable, let tv = textView else { return false }
        let pb = info.draggingPasteboard
        guard let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty else { return false }
        let p = tv.convert(info.draggingLocation, from: nil)
        let idx = tv.characterIndexForInsertion(at: p)
        tv.window?.makeFirstResponder(tv)
        insertFiles(urls, at: NSRange(location: idx, length: 0))
        return true
    }

    // MARK: Formatting commands

    func toggleWrap(_ marker: String) {
        guard editable else { return }
        let sel = selection
        let m = marker as NSString
        let ml = m.length
        let ns = nsText
        if sel.length > 0 {
            if sel.location >= ml, sel.max + ml <= ns.length,
               ns.substring(with: NSRange(location: sel.location - ml, length: ml)) == marker,
               ns.substring(with: NSRange(location: sel.max, length: ml)) == marker {
                let outer = NSRange(location: sel.location - ml, length: sel.length + 2 * ml)
                replace(outer, with: ns.substring(with: sel), select: NSRange(location: sel.location - ml, length: sel.length))
                return
            }
            let s = ns.substring(with: sel)
            if s.hasPrefix(marker), s.hasSuffix(marker), (s as NSString).length >= 2 * ml {
                let inner = (s as NSString).substring(with: NSRange(location: ml, length: (s as NSString).length - 2 * ml))
                replace(sel, with: inner, select: NSRange(location: sel.location, length: (inner as NSString).length))
                return
            }
            replace(sel, with: marker + s + marker, select: NSRange(location: sel.location + ml, length: sel.length))
            return
        }
        // no selection: unwrap the enclosing element of this kind, or insert an empty pair
        if let l = model.line(containing: sel.location) {
            let tokens = InlineParser.parse(ns, range: l.range)
            for t in tokens where t.range.location <= sel.location && t.range.max >= sel.location {
                guard let first = t.markers.first, ns.substring(with: first) == marker || (marker == "*" && ns.substring(with: first) == "_") else { continue }
                let inner = ns.substring(with: t.content)
                replace(t.range, with: inner, select: NSRange(location: Swift.max(t.range.location, sel.location - first.length), length: 0))
                return
            }
        }
        replace(sel, with: marker + marker, select: NSRange(location: sel.location + ml, length: 0))
    }

    func insertMarkdownLink() {
        guard editable else { return }
        let sel = selection
        let s = nsText.substring(with: sel)
        if sel.length == 0 {
            replace(sel, with: "[]()", select: NSRange(location: sel.location + 1, length: 0))
        } else if let u = URL(string: s), u.scheme != nil, !s.contains(" ") {
            replace(sel, with: "[](\(s))", select: NSRange(location: sel.location + 1, length: 0))
        } else {
            replace(sel, with: "[\(s)]()", select: NSRange(location: sel.location + (s as NSString).length + 3, length: 0))
        }
    }

    func insertWikiLink() {
        guard editable else { return }
        let sel = selection
        let s = nsText.substring(with: sel)
        replace(sel, with: "[[\(s)]]", select: NSRange(location: sel.location + 2 + (s as NSString).length, length: 0))
    }

    /// Replaces each selected line through a transform of (line text, model line).
    private func transformLines(_ f: (String, MDLine?) -> String) {
        guard editable else { return }
        let lines = selectedLineRanges()
        guard let first = lines.first, let last = lines.last else { return }
        let whole = NSRange(location: first.location, length: last.max - first.location)
        let out = lines.map { f(nsText.substring(with: $0), model.line(containing: $0.location)) }.joined(separator: "\n")
        let wasEmptySel = selection.length == 0
        let caretOffset = selection.location - first.location
        replace(whole, with: out, select: wasEmptySel && lines.count == 1
                ? NSRange(location: first.location + Swift.max(0, Swift.min((out as NSString).length, caretOffset + (out as NSString).length - whole.length)), length: 0)
                : NSRange(location: first.location, length: (out as NSString).length))
    }

    private static let headingPrefix = try! NSRegularExpression(pattern: "^(#{1,6})\\s+")
    private static let listPrefix = try! NSRegularExpression(pattern: "^(\\s*)([-*+]|\\d+[.)])\\s+(\\[.\\]\\s+)?")

    private func strip(_ re: NSRegularExpression, _ s: String) -> (String, String) {
        let ns = s as NSString
        if let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) {
            return (ns.substring(with: m.range), ns.substring(from: m.range.max))
        }
        return ("", s)
    }

    func setHeading(_ level: Int) {
        transformLines { line, _ in
            let (prefix, rest) = strip(EditorController.headingPrefix, line)
            let current = prefix.filter { $0 == "#" }.count
            if level == 0 || current == level { return rest }
            return String(repeating: "#", count: level) + " " + rest
        }
    }

    enum ListKind { case bullet, ordered, task }

    func toggleList(_ kind: ListKind) {
        var n = 0
        transformLines { line, _ in
            let ns = line as NSString
            let m = EditorController.listPrefix.firstMatch(in: line, range: NSRange(location: 0, length: ns.length))
            let indent = m.map { ns.substring(with: $0.range(at: 1)) } ?? String(line.prefix { $0 == " " || $0 == "\t" })
            let rest = m.map { ns.substring(from: $0.range.max) } ?? String(line.dropFirst(indent.count))
            let marker = m.map { ns.substring(with: $0.range(at: 2)) }
            let isTask = m.map { $0.range(at: 3).location != NSNotFound } ?? false
            let isOrdered = marker.map { $0.first?.isNumber ?? false } ?? false
            switch kind {
            case .bullet:
                if marker != nil && !isOrdered && !isTask { return indent + rest }
                return indent + "- " + rest
            case .ordered:
                if isOrdered { return indent + rest }
                n += 1
                return indent + "\(n). " + rest
            case .task:
                if isTask { return indent + rest }
                return indent + "- [ ] " + rest
            }
        }
    }

    /// Cmd+L / Cmd+Enter: make a checklist item or toggle its state.
    func toggleChecklist() {
        guard editable else { return }
        let lines = selectedLineRanges()
        if lines.count == 1, let l = model.line(containing: lines[0].location), let li = l.list, li.task != nil {
            toggleTask(at: li.markerRange.location)
            return
        }
        toggleList(.task)
    }

    func toggleQuote() {
        transformLines { line, _ in
            if line.hasPrefix("> ") { return String(line.dropFirst(2)) }
            if line.hasPrefix(">") { return String(line.dropFirst(1)) }
            return "> " + line
        }
    }

    func toggleComment() {
        guard editable else { return }
        if selection.length > 0 { toggleWrap("%%"); return }
        let lines = selectedLineRanges()
        guard let r = lines.first else { return }
        let s = nsText.substring(with: r)
        if s.hasPrefix("%%") && s.hasSuffix("%%") && s.count >= 4 {
            replace(r, with: String(s.dropFirst(2).dropLast(2)))
        } else {
            replace(r, with: "%%" + s + "%%", select: NSRange(location: r.location + (s as NSString).length + 2, length: 0))
        }
    }

    func moveLines(up: Bool) {
        guard editable else { return }
        let ns = nsText
        let sel = selection
        let lines = selectedLineRanges()
        guard let first = lines.first, let last = lines.last else { return }
        let block = ns.lineRange(for: NSRange(location: first.location, length: last.max - first.location))
        if up {
            guard block.location > 0 else { return }
            let prev = ns.lineRange(for: NSRange(location: block.location - 1, length: 0))
            var a = ns.substring(with: block)
            var b = ns.substring(with: prev)
            if !a.hasSuffix("\n") { a += "\n"; b = String(b.dropLast()) }
            let combined = NSRange(location: prev.location, length: block.max - prev.location)
            replace(combined, with: a + b, select: NSRange(location: sel.location - prev.length, length: sel.length))
        } else {
            guard block.max < ns.length else { return }
            let next = ns.lineRange(for: NSRange(location: block.max, length: 0))
            var a = ns.substring(with: block)
            var b = ns.substring(with: next)
            if !b.hasSuffix("\n") { b += "\n"; a = String(a.dropLast()) }
            let combined = NSRange(location: block.location, length: next.max - block.location)
            replace(combined, with: b + a, select: NSRange(location: sel.location + (b as NSString).length, length: sel.length))
        }
    }

    func duplicateLines() {
        guard editable else { return }
        let ns = nsText
        let lines = selectedLineRanges()
        guard let first = lines.first, let last = lines.last else { return }
        let r = NSRange(location: first.location, length: last.max - first.location)
        let s = ns.substring(with: r)
        let sel = selection
        replace(NSRange(location: r.max, length: 0), with: "\n" + s, select: NSRange(location: sel.location + (s as NSString).length + 1, length: sel.length))
    }

    func deleteLines() {
        guard editable else { return }
        let ns = nsText
        let lines = selectedLineRanges()
        guard let first = lines.first, let last = lines.last else { return }
        var r = ns.lineRange(for: NSRange(location: first.location, length: last.max - first.location))
        if r.max == ns.length, r.location > 0, !(ns.substring(with: r).hasSuffix("\n")) { r = NSRange(location: r.location - 1, length: r.length + 1) }
        replace(r, with: "", select: NSRange(location: Swift.min(r.location, ns.length - r.length), length: 0))
    }

    // MARK: Insert snippets

    private func ensureBlankLineBefore() -> String {
        let loc = selection.location
        guard loc > 0 else { return "" }
        let ns = nsText
        let line = ns.lineRange(for: NSRange(location: loc, length: 0))
        let before = ns.substring(with: NSRange(location: line.location, length: loc - line.location))
        if !before.trimmingCharacters(in: .whitespaces).isEmpty { return "\n\n" }
        if line.location > 0 {
            let prev = ns.lineRange(for: NSRange(location: line.location - 1, length: 0))
            if !ns.substring(with: prev).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return "\n" }
        }
        return ""
    }

    func insertTable(columns: Int = 2, rows: Int = 2) {
        guard editable else { return }
        let lead = ensureBlankLineBefore()
        var lines: [String] = []
        lines.append("| " + (1...columns).map { "Column \($0)" }.joined(separator: " | ") + " |")
        lines.append("| " + (1...columns).map { _ in "--------" }.joined(separator: " | ") + " |")
        for _ in 0..<rows { lines.append("| " + (1...columns).map { _ in "        " }.joined(separator: " | ") + " |") }
        let s = lead + lines.joined(separator: "\n") + "\n"
        let sel = selection
        replace(sel, with: s, select: NSRange(location: sel.location + (lead as NSString).length + 2, length: 8))
    }

    func insertCallout(_ type: String = "note") {
        guard editable else { return }
        let sel = selection
        if sel.length > 0 {
            let body = nsText.substring(with: sel).components(separatedBy: "\n").map { "> " + $0 }.joined(separator: "\n")
            let head = "> [!\(type)] "
            replace(sel, with: head + "\n" + body, select: NSRange(location: sel.location + (head as NSString).length, length: 0))
        } else {
            let lead = ensureBlankLineBefore()
            let head = lead + "> [!\(type)] "
            replace(sel, with: head + "\n> ", select: NSRange(location: sel.location + (head as NSString).length, length: 0))
        }
    }

    func insertCodeBlock() {
        guard editable else { return }
        let sel = selection
        let inner = nsText.substring(with: sel)
        let lead = ensureBlankLineBefore()
        let s = lead + "```\n" + inner + (inner.isEmpty || inner.hasSuffix("\n") ? "" : "\n") + "```\n"
        replace(sel, with: s, select: NSRange(location: sel.location + (lead as NSString).length + 3, length: 0))
    }

    func insertMathBlock() {
        guard editable else { return }
        let sel = selection
        let lead = ensureBlankLineBefore()
        let s = lead + "$$\n\n$$\n"
        replace(sel, with: s, select: NSRange(location: sel.location + (lead as NSString).length + 3, length: 0))
    }

    func insertHorizontalRule() {
        guard editable else { return }
        let lead = ensureBlankLineBefore()
        insertAtSelection(lead + "---\n")
    }

    func insertFootnote() {
        guard editable else { return }
        let ns = nsText
        var n = 1
        while ns.range(of: "[^\(n)]").location != NSNotFound { n += 1 }
        let sel = selection
        let ref = "[^\(n)]"
        let def = (ns.hasSuffix("\n") ? "\n" : "\n\n") + "[^\(n)]: "
        editGroup {
            replace(NSRange(location: ns.length, length: 0), with: def)
            replace(NSRange(location: sel.max, length: 0), with: ref)
        }
        textView?.setSelectedRange(NSRange(location: nsText.length, length: 0))
        textView?.scrollRangeToVisible(NSRange(location: nsText.length, length: 0))
    }

    func insertDate(format: String) {
        let f = DateFormatter()
        f.dateFormat = format
        insertAtSelection(f.string(from: Date()))
    }

    func addProperty() {
        guard editable else { return }
        let ns = nsText
        if let fm = model.blocks.first, fm.kind == .frontmatter, let close = fm.lines.last {
            replace(NSRange(location: close.range.location, length: 0), with: "\n", select: nil)
            replace(NSRange(location: close.range.location, length: 0), with: "", select: NSRange(location: close.range.location, length: 0))
            textView?.setSelectedRange(NSRange(location: close.range.location, length: 0))
            return
        }
        let s = "---\n\n---\n"
        replace(NSRange(location: 0, length: 0), with: s, select: NSRange(location: 4, length: 0))
        _ = ns
    }

    // MARK: Tables

    struct TableContext {
        let block: MDBlock
        let rowIndex: Int      // index in table.rows
        let cellIndex: Int
    }

    func tableContext(at loc: Int) -> TableContext? {
        guard let b = model.block(containing: loc), b.kind == .table, let t = b.table, let li = b.lineIndex(containing: loc) else { return nil }
        guard let ri = t.rows.firstIndex(where: { $0.lineIndex == li }) else { return nil }
        let row = t.rows[ri]
        var ci = 0
        for (k, c) in row.cells.enumerated() where loc >= c.location { ci = k }
        return TableContext(block: b, rowIndex: ri, cellIndex: Swift.min(ci, Swift.max(0, row.cells.count - 1)))
    }

    private func caretInCell(_ c: NSRange) -> NSRange {
        let ns = nsText
        var s = c.location, e = c.max
        while s < e && ns.character(at: s) == 32 { s += 1 }
        while e > s && ns.character(at: e - 1) == 32 { e -= 1 }
        if s == e { return NSRange(location: Swift.min(c.location + 1, c.max), length: 0) }
        return NSRange(location: s, length: e - s)
    }

    func moveToCell(forward: Bool) {
        guard let ctx = tableContext(at: selection.location), let t = ctx.block.table else { return }
        let rows = t.rows.filter { $0.kind != .delimiter }
        guard let flat = rows.firstIndex(where: { $0.lineIndex == t.rows[ctx.rowIndex].lineIndex }) else { return }
        var r = flat, c = ctx.cellIndex
        if forward {
            c += 1
            if c >= rows[r].cells.count { c = 0; r += 1 }
            if r >= rows.count {
                _ = insertTableRowBelow()
                return
            }
        } else {
            c -= 1
            if c < 0 { r -= 1; if r < 0 { return }; c = rows[r].cells.count - 1 }
        }
        guard c < rows[r].cells.count else { return }
        textView?.setSelectedRange(caretInCell(rows[r].cells[c]))
    }

    /// Reads the table into a grid of trimmed cell strings.
    private func readTable(_ b: MDBlock) -> (header: [String], aligns: [NSTextAlignment], body: [[String]])? {
        guard let t = b.table else { return nil }
        let ns = nsText
        func cells(_ row: TableRow) -> [String] { row.cells.map { ns.substring(with: $0).trimmingCharacters(in: .whitespaces) } }
        guard let headerRow = t.rows.first(where: { $0.kind == .header }) else { return nil }
        let body = t.rows.filter { $0.kind == .body }.map(cells)
        return (cells(headerRow), t.alignments, body)
    }

    private func renderTable(header: [String], aligns: [NSTextAlignment], body: [[String]]) -> String {
        let cols = Swift.max(header.count, body.map { $0.count }.max() ?? 0)
        func cell(_ row: [String], _ k: Int) -> String { k < row.count ? row[k] : "" }
        var widths = [Int](repeating: 3, count: cols)
        for k in 0..<cols {
            widths[k] = Swift.max(widths[k], cell(header, k).count)
            for r in body { widths[k] = Swift.max(widths[k], cell(r, k).count) }
        }
        func pad(_ s: String, _ w: Int, _ a: NSTextAlignment) -> String {
            let extra = Swift.max(0, w - s.count)
            switch a {
            case .right: return String(repeating: " ", count: extra) + s
            case .center: return String(repeating: " ", count: extra / 2) + s + String(repeating: " ", count: extra - extra / 2)
            default: return s + String(repeating: " ", count: extra)
            }
        }
        func align(_ k: Int) -> NSTextAlignment { k < aligns.count ? aligns[k] : .left }
        var lines: [String] = []
        lines.append("| " + (0..<cols).map { pad(cell(header, $0), widths[$0], align($0)) }.joined(separator: " | ") + " |")
        lines.append("| " + (0..<cols).map { k -> String in
            let w = widths[k]
            switch align(k) {
            case .center: return ":" + String(repeating: "-", count: Swift.max(1, w - 2)) + ":"
            case .right: return String(repeating: "-", count: Swift.max(1, w - 1)) + ":"
            case .left: return ":" + String(repeating: "-", count: Swift.max(1, w - 1))
            default: return String(repeating: "-", count: w)
            }
        }.joined(separator: " | ") + " |")
        for r in body { lines.append("| " + (0..<cols).map { pad(cell(r, $0), widths[$0], align($0)) }.joined(separator: " | ") + " |") }
        return lines.joined(separator: "\n")
    }

    /// Applies a mutation to the table under the caret and puts the caret into (row, col) of the result
    /// (row -1 = header, 0... = body rows).
    func editTable(_ mutate: (inout [String], inout [NSTextAlignment], inout [[String]], Int, Int) -> (Int, Int)) {
        guard editable, let ctx = tableContext(at: selection.location), var data = readTable(ctx.block), let t = ctx.block.table else { return }
        let row = t.rows[ctx.rowIndex]
        let bodyRows = t.rows.filter { $0.kind == .body }
        let currentRow = row.kind == .header ? -1 : (bodyRows.firstIndex { $0.lineIndex == row.lineIndex } ?? 0)
        let target = mutate(&data.header, &data.aligns, &data.body, currentRow, ctx.cellIndex)
        let text = renderTable(header: data.header, aligns: data.aligns, body: data.body)
        let lastLine = ctx.block.lines.last!
        let range = NSRange(location: ctx.block.range.location, length: lastLine.range.max - ctx.block.range.location)
        replace(range, with: text)
        // place caret
        if let nb = model.block(containing: range.location), let nt = nb.table {
            let rows = nt.rows.filter { $0.kind != .delimiter }
            let ri = Swift.max(0, Swift.min(rows.count - 1, target.0 + 1))
            if ri < rows.count, !rows[ri].cells.isEmpty {
                let ci = Swift.max(0, Swift.min(rows[ri].cells.count - 1, target.1))
                textView?.setSelectedRange(caretInCell(rows[ri].cells[ci]))
            }
        }
    }

    func insertTableRowBelow() -> Bool {
        guard tableContext(at: selection.location) != nil else { return false }
        editTable { header, _, body, r, c in
            body.insert([String](repeating: "", count: header.count), at: r + 1)
            return (r + 1, 0)
        }
        return true
    }

    func tableAddRow(above: Bool) {
        editTable { header, _, body, r, c in
            let idx = above ? Swift.max(0, r) : r + 1
            body.insert([String](repeating: "", count: header.count), at: Swift.min(idx, body.count))
            return (Swift.min(idx, body.count - 1), c)
        }
    }

    func tableDeleteRow() {
        editTable { _, _, body, r, c in
            if r >= 0 && r < body.count { body.remove(at: r) }
            return (Swift.min(r, body.count - 1), c)
        }
    }

    func tableMoveRow(up: Bool) {
        editTable { _, _, body, r, c in
            guard r >= 0 else { return (r, c) }
            let to = up ? r - 1 : r + 1
            guard to >= 0 && to < body.count else { return (r, c) }
            body.swapAt(r, to)
            return (to, c)
        }
    }

    func tableAddColumn(left: Bool) {
        editTable { header, aligns, body, r, c in
            let idx = left ? c : c + 1
            header.insert("", at: Swift.min(idx, header.count))
            while aligns.count < header.count - 1 { aligns.append(.natural) }
            aligns.insert(.natural, at: Swift.min(idx, aligns.count))
            for i in body.indices {
                while body[i].count < header.count - 1 { body[i].append("") }
                body[i].insert("", at: Swift.min(idx, body[i].count))
            }
            return (r, idx)
        }
    }

    func tableDeleteColumn() {
        editTable { header, aligns, body, r, c in
            guard header.count > 1 else { return (r, c) }
            if c < header.count { header.remove(at: c) }
            if c < aligns.count { aligns.remove(at: c) }
            for i in body.indices where c < body[i].count { body[i].remove(at: c) }
            return (r, Swift.max(0, c - 1))
        }
    }

    func tableMoveColumn(left: Bool) {
        editTable { header, aligns, body, r, c in
            let to = left ? c - 1 : c + 1
            guard to >= 0 && to < header.count else { return (r, c) }
            header.swapAt(c, to)
            while aligns.count < header.count { aligns.append(.left) }
            aligns.swapAt(c, to)
            for i in body.indices {
                while body[i].count < header.count { body[i].append("") }
                body[i].swapAt(c, to)
            }
            return (r, to)
        }
    }

    func tableAlign(_ a: NSTextAlignment) {
        editTable { header, aligns, _, r, c in
            while aligns.count < header.count { aligns.append(.left) }
            if c < aligns.count { aligns[c] = a }
            return (r, c)
        }
    }

    func tableSort(ascending: Bool) {
        editTable { _, _, body, r, c in
            body.sort { a, b in
                let x = c < a.count ? a[c] : "", y = c < b.count ? b[c] : ""
                if let dx = Double(x), let dy = Double(y) { return ascending ? dx < dy : dx > dy }
                let res = x.localizedStandardCompare(y)
                return ascending ? res == .orderedAscending : res == .orderedDescending
            }
            return (r, c)
        }
    }

    func formatTable() {
        editTable { _, _, _, r, c in (r, c) }
    }

    // MARK: Context menu

    func contextMenu(base: NSMenu?, event: NSEvent) -> NSMenu? {
        let menu = NSMenu()
        guard let tv = textView else { return base }
        let p = tv.convert(event.locationInWindow, from: nil)
        if let c = characterIndex(at: p), let b = model.block(containing: c), let l = b.links.first(where: { $0.range.contains(index: c) }) {
            menu.addItem(ClosureMenuItem("Open link") { [weak self] in self?.follow(l.target, newTab: false) })
            if case .wiki = l.target {
                menu.addItem(ClosureMenuItem("Open in new tab") { [weak self] in self?.follow(l.target, newTab: true) })
            }
            if case .url(let u) = l.target {
                menu.addItem(ClosureMenuItem("Copy URL") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(u, forType: .string)
                })
            }
            menu.addItem(.separator())
        }
        if editable {
            if tableContext(at: selection.location) != nil {
                let t = NSMenu(title: "Table")
                t.addItem(ClosureMenuItem("Add row above") { [weak self] in self?.tableAddRow(above: true) })
                t.addItem(ClosureMenuItem("Add row below") { [weak self] in self?.tableAddRow(above: false) })
                t.addItem(ClosureMenuItem("Delete row") { [weak self] in self?.tableDeleteRow() })
                t.addItem(ClosureMenuItem("Move row up") { [weak self] in self?.tableMoveRow(up: true) })
                t.addItem(ClosureMenuItem("Move row down") { [weak self] in self?.tableMoveRow(up: false) })
                t.addItem(.separator())
                t.addItem(ClosureMenuItem("Add column left") { [weak self] in self?.tableAddColumn(left: true) })
                t.addItem(ClosureMenuItem("Add column right") { [weak self] in self?.tableAddColumn(left: false) })
                t.addItem(ClosureMenuItem("Delete column") { [weak self] in self?.tableDeleteColumn() })
                t.addItem(ClosureMenuItem("Move column left") { [weak self] in self?.tableMoveColumn(left: true) })
                t.addItem(ClosureMenuItem("Move column right") { [weak self] in self?.tableMoveColumn(left: false) })
                t.addItem(.separator())
                t.addItem(ClosureMenuItem("Align left") { [weak self] in self?.tableAlign(.left) })
                t.addItem(ClosureMenuItem("Align center") { [weak self] in self?.tableAlign(.center) })
                t.addItem(ClosureMenuItem("Align right") { [weak self] in self?.tableAlign(.right) })
                t.addItem(.separator())
                t.addItem(ClosureMenuItem("Sort ascending") { [weak self] in self?.tableSort(ascending: true) })
                t.addItem(ClosureMenuItem("Sort descending") { [weak self] in self?.tableSort(ascending: false) })
                t.addItem(ClosureMenuItem("Format table") { [weak self] in self?.formatTable() })
                let item = NSMenuItem(title: "Table", action: nil, keyEquivalent: "")
                item.submenu = t
                menu.addItem(item)
                menu.addItem(.separator())
            }
            if let b = model.block(containing: selection.location), b.kind == .callout {
                let cm = NSMenu(title: "Callout type")
                for type in CalloutStyle.allTypes {
                    cm.addItem(ClosureMenuItem(type.capitalized) { [weak self] in self?.setCalloutType(b, type) })
                }
                let item = NSMenuItem(title: "Change callout type", action: nil, keyEquivalent: "")
                item.submenu = cm
                menu.addItem(item)
                menu.addItem(.separator())
            }
            let fmt = NSMenu(title: "Format")
            fmt.addItem(ClosureMenuItem("Bold") { [weak self] in self?.toggleWrap("**") })
            fmt.addItem(ClosureMenuItem("Italic") { [weak self] in self?.toggleWrap("*") })
            fmt.addItem(ClosureMenuItem("Strikethrough") { [weak self] in self?.toggleWrap("~~") })
            fmt.addItem(ClosureMenuItem("Highlight") { [weak self] in self?.toggleWrap("==") })
            fmt.addItem(ClosureMenuItem("Code") { [weak self] in self?.toggleWrap("`") })
            fmt.addItem(ClosureMenuItem("Math") { [weak self] in self?.toggleWrap("$") })
            fmt.addItem(ClosureMenuItem("Comment") { [weak self] in self?.toggleComment() })
            let fmtItem = NSMenuItem(title: "Format", action: nil, keyEquivalent: "")
            fmtItem.submenu = fmt
            menu.addItem(fmtItem)

            let para = NSMenu(title: "Paragraph")
            for lvl in 1...6 { para.addItem(ClosureMenuItem("Heading \(lvl)") { [weak self] in self?.setHeading(lvl) }) }
            para.addItem(ClosureMenuItem("Body") { [weak self] in self?.setHeading(0) })
            para.addItem(.separator())
            para.addItem(ClosureMenuItem("Bullet list") { [weak self] in self?.toggleList(.bullet) })
            para.addItem(ClosureMenuItem("Numbered list") { [weak self] in self?.toggleList(.ordered) })
            para.addItem(ClosureMenuItem("Task list") { [weak self] in self?.toggleList(.task) })
            para.addItem(ClosureMenuItem("Quote") { [weak self] in self?.toggleQuote() })
            let paraItem = NSMenuItem(title: "Paragraph", action: nil, keyEquivalent: "")
            paraItem.submenu = para
            menu.addItem(paraItem)

            let ins = NSMenu(title: "Insert")
            ins.addItem(ClosureMenuItem("Internal link") { [weak self] in self?.insertWikiLink() })
            ins.addItem(ClosureMenuItem("Markdown link") { [weak self] in self?.insertMarkdownLink() })
            ins.addItem(ClosureMenuItem("Table") { [weak self] in self?.insertTable() })
            ins.addItem(ClosureMenuItem("Callout") { [weak self] in self?.insertCallout() })
            ins.addItem(ClosureMenuItem("Code block") { [weak self] in self?.insertCodeBlock() })
            ins.addItem(ClosureMenuItem("Math block") { [weak self] in self?.insertMathBlock() })
            ins.addItem(ClosureMenuItem("Horizontal rule") { [weak self] in self?.insertHorizontalRule() })
            ins.addItem(ClosureMenuItem("Footnote") { [weak self] in self?.insertFootnote() })
            let insItem = NSMenuItem(title: "Insert", action: nil, keyEquivalent: "")
            insItem.submenu = ins
            menu.addItem(insItem)
            menu.addItem(.separator())
        }
        menu.addItem(ClosureMenuItem("Toggle fold") { [weak self] in self?.toggleFoldAtCursor() })
        menu.addItem(ClosureMenuItem("Fold all") { [weak self] in self?.setAllFolds(true) })
        menu.addItem(ClosureMenuItem("Unfold all") { [weak self] in self?.setAllFolds(false) })
        menu.addItem(.separator())
        if let base {
            for item in base.items {
                base.removeItem(item)
                menu.addItem(item)
            }
        }
        return menu
    }

    private func setCalloutType(_ b: MDBlock, _ type: String) {
        guard let c = b.callout else { return }
        let fold = c.fold.map { String(Character(UnicodeScalar($0)!)) } ?? ""
        replace(c.markerRange, with: "[!\(type)]\(fold)", keepSelection: true)
    }
}
