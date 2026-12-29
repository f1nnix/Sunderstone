// Where the note leads and what comes into it from outside: links, embedded
// notes, attachments, text changed by another program.

#if canImport(UIKit)
public import SunderstoneBlocks
public import UIKit
import UniformTypeIdentifiers

/// What a click in the text asks for.
public enum EditorLink: Hashable, Sendable {
    /// `[[target]]`, with its `#heading`.
    case note(String)
    case url(String)
    /// Without `#`.
    case tag(String)
}

/// Pasted or dropped, to be put among the note's files.
public enum EditorAttachment: Sendable {
    case file(URL)
    case image(Data, ext: String)
}

public struct EditorHeading: Hashable, Sendable, Identifiable {
    public var id: NoteBlock.ID
    public var level: Int
    public var title: String
}

extension BlockEditorView {
    // MARK: Links

    /// The link drawn at a point, if there's one right there.
    func link(at p: CGPoint) -> EditorLink? {
        guard let i = block(at: p.y, near: false) else { return nil }
        let b = document.blocks[i]
        if case .embed(let ref) = b.type {
            // A file that is seen is picked by a click; a card opens.
            guard fileKind(b)?.isShown != true, !isOnFile(p) else { return nil }
            return textFrame(i).insetBy(dx: -8, dy: 0).contains(p) ? Self.embedded(ref.target) : nil
        }
        var cell: CellIndex?
        if b.type == .table {
            let t = tableLayout(i), f = frame(i), q = CGPoint(x: p.x - f.minX - style.padX + shift(i), y: p.y - f.minY - style.padY)
            guard q.x >= 0, q.x <= t.width else { return nil }
            cell = t.index(at: q)
        } else if !b.type.isRich {
            return nil
        }
        let stack: TextStack
        if editedID == b.id, editedCell == cell { stack = textView.stack } else if let cell { guard let s = views[b.id]?.cell(cell) else { return nil }; stack = s } else { guard let s = views[b.id]?.stack else { return nil }; stack = s }
        guard stack.storage.length > 0 else { return nil }
        let f = textFrame(i, cell), q = CGPoint(x: p.x - f.minX, y: p.y - f.minY)
        _ = stack.height
        let glyph = stack.manager.glyphIndex(for: q, in: stack.container)
        guard stack.manager.boundingRect(forGlyphRange: NSRange(location: glyph, length: 1), in: stack.container).insetBy(dx: -1, dy: 0).contains(q) else { return nil }
        let n = stack.manager.characterIndexForGlyph(at: glyph)
        guard n < stack.storage.length else { return nil }
        let a = stack.storage.attributes(at: n, effectiveRange: nil)
        if let box = a[.blockLink] as? LinkBox { return box.link }
        switch (a[.blockSpan] as? SpanBox)?.span {
        case .wiki(let target): return .note(target)
        case .link(let destination): return Self.destination(destination)
        default: return nil
        }
    }

    static func embedded(_ target: String) -> EditorLink { target.contains("://") ? .url(target) : .note(target) }

    /// `(target "title")` → an address, or a note or file of the folder.
    static func destination(_ s: String) -> EditorLink? {
        var s = s.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("<"), let end = s.firstIndex(of: ">") { s = String(s[s.index(after: s.startIndex)..<end]) } else if let title = s.range(of: " \"") { s = String(s[..<title.lowerBound]) }
        guard !s.isEmpty else { return nil }
        if s.contains("://") || s.lowercased().hasPrefix("mailto:") || s.lowercased().hasPrefix("tel:") { return .url(s) }
        return .note(s.removingPercentEncoding ?? s)
    }

    // MARK: Places

    /// The note's headings, for its outline.
    public var headings: [EditorHeading] {
        document.blocks.compactMap { b in
            guard case .heading(let level) = b.type else { return nil }
            return EditorHeading(id: b.id, level: level, title: b.parsed.text.string)
        }
    }

    /// The heading the top of the screen is under.
    public var currentHeading: NoteBlock.ID? {
        guard !document.blocks.isEmpty else { return nil }
        let y = contentOffset.y + adjustedContentInset.top + 60
        var found: NoteBlock.ID?
        for (i, b) in document.blocks.enumerated() where !rows[i].hidden {
            if tops[i] > y { break }
            if case .heading = b.type { found = b.id }
        }
        return found
    }

    /// Brings a block to the top of the screen, without touching the place
    /// of the caret. It opens, if it's folded: what it has is wanted.
    public func bring(_ id: NoteBlock.ID, flash: Bool = true) {
        guard let i = document.index(of: id) else { return }
        refold(animated: false) { d in
            let shown = d.unfold(toShow: i)
            return d.fold([i], false) || shown
        }
        prepare(around: i)
        let from = contentOffset.y
        // The start of the text is shown with the name over it.
        scroll(to: i <= document.textStart ? scrollRange.lowerBound : min(max(tops[i] - adjustedContentInset.top - 24, scrollRange.lowerBound), scrollRange.upperBound), .user)
        glideNote(by: contentOffset.y - from)
        layoutIfNeeded()
        if flash { light(frame(i)) }
    }

    /// Goes to a heading by its text, as `[[Note#Heading]]` and
    /// `#Parent#Child` name it, or to `^block`.
    @discardableResult
    public func go(toHeading name: String) -> Bool {
        let want = name.split(separator: "#").last.map { Self.plainHeading(String($0)) } ?? ""
        guard !want.isEmpty else { return false }
        if want.hasPrefix("^") {
            guard let b = document.blocks.dropFirst(document.bodyStart).first(where: { $0.text.lowercased().hasSuffix(want) }) else { return false }
            bring(b.id)
            return true
        }
        guard let h = headings.first(where: { Self.plainHeading($0.title) == want }) else { return false }
        bring(h.id)
        return true
    }

    private static func plainHeading(_ s: String) -> String {
        s.lowercased().filter { !"#^[]|:\\".contains($0) || $0 == "^" }.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    /// Shows a line of the file (0-based): a search result, a back link.
    public func go(toLine line: Int) {
        guard let (i, _) = document.block(atLine: line) else { return }
        bring(document.blocks[i].id)
    }

    /// Shows where something is by a short light.
    func light(_ rect: CGRect) {
        let v = UIView(frame: rect)
        v.backgroundColor = style.accent.withAlphaComponent(0.18)
        v.layer.round(Corner.mark)
        v.isUserInteractionEnabled = false
        insertSubview(v, at: 0)
        UIView.animate(withDuration: 0.5, delay: 0.45, options: [.curveEaseOut, .allowUserInteraction]) { v.alpha = 0 } completion: { _ in v.removeFromSuperview() }
    }

    /// Exact heights around a block that isn't on screen yet.
    private func prepare(around i: Int) {
        measure(max(0, i - 8)..<min(rows.count, i + 40))
    }

    // MARK: Text from outside

    /// The note as another program or device wrote it: what the user looks
    /// at and the caret stay where they are.
    public func merge(_ text: String) {
        guard text != document.text else { return }
        let was = place, caretText = edited.map { field($0).parsed.text.string }
        panel.close()
        guard let change = keepingPlace({ document.merge(text) }) else { return }
        switch was {
        case .text(let id, let r):
            guard let i = document.index(of: id), document.blocks[i].type.isEditable else { return settle(near: change) }
            let new = document.blocks[i].parsed.text.string
            go(to: .text(id, Self.moved(r, from: caretText ?? new, to: new)), reveal: false)
        case .cell(let id, let at, let r):
            guard let i = document.index(of: id), document.blocks[i].type == .table else { return settle(near: change) }
            go(to: .cell(id, at, r), reveal: false)
        case .blocks(let a, let h):
            if document.index(of: a) == nil || document.index(of: h) == nil { settle(near: change) } else { paintSelection() }
        case nil: break
        }
    }

    /// Shows a change that isn't the user's: above what is on screen it
    /// moves nothing there.
    private func keepingPlace(_ body: () -> BlockChange?) -> BlockChange? {
        let top = topBlock
        let anchors = Array(document.blocks[top..<min(document.blocks.count, top + 60)].enumerated()).map { ($0.element.id, tops[top + $0.offset] - contentOffset.y) }
        guard let change = body() else { return nil }
        knownText = document.textVersion
        guard !change.isEmpty else { return change }
        let kept = anchors.first { document.index(of: $0.0) != nil }
        show(change, animated: change.at >= top)
        if let kept, let i = document.index(of: kept.0), change.at < top {
            scroll(to: tops[i] - kept.1, .keeping)
            tile()
        }
        return change
    }

    /// The block the user was in is gone.
    private func settle(near change: BlockChange) {
        let i = min(change.at, document.blocks.count - 1)
        go(to: .blocks(anchor: document.blocks[i].id, head: document.blocks[i].id), reveal: false)
    }

    /// Where a selection is after the text around it changed.
    private static func moved(_ r: Range<Int>, from old: String, to new: String) -> Range<Int> {
        let a = Array(old.utf16), b = Array(new.utf16), most = min(a.count, b.count)
        var head = 0
        while head < most, a[head] == b[head] { head += 1 }
        var tail = 0
        while tail < most - head, a[a.count - 1 - tail] == b[b.count - 1 - tail] { tail += 1 }
        func at(_ n: Int) -> Int { n <= head ? n : n >= a.count - tail ? n + b.count - a.count : min(n, b.count - tail) }
        let lo = max(0, min(at(r.lowerBound), b.count))
        return lo..<max(lo, min(at(r.upperBound), b.count))
    }

    /// Markdown where the user is: links to attached files, a template.
    public func insert(_ markdown: String) {
        guard !markdown.isEmpty, !readOnly else { return }
        // Not into the note's name, but right under it.
        if let p = place, let i = document.index(of: p.id), i < document.bodyStart, selection.map({ $0.count == 1 }) ?? true { return show(document.paste(markdown, after: 0..<1, before: place)) }
        switch place {
        case .text(let id, _):
            guard let i = document.index(of: id) else { return }
            show(document.paste(markdown, i, textView.selectedRange.range, before: place))
        case .cell:
            textView.insertText(markdown.replacingOccurrences(of: "\n", with: " "))
        case .blocks:
            guard let s = selection else { return }
            show(document.paste(markdown, after: s.lowerBound..<(s.upperBound + 1), before: place))
        case nil:
            let n = document.blocks.count
            show(document.paste(markdown, after: (n - 1)..<n, before: nil))
        }
    }

    /// The caret at the end of the note, or at its start when it's empty.
    public func startWriting() {
        guard !document.blocks.isEmpty, !readOnly else { return }
        let end = document.shown(document.blocks.count - 1), last = document.blocks[end]
        if canWrite(end) {
            let n = last.parsed.text.length
            go(to: .text(last.id, n..<n))
        } else {
            let new = NoteBlock(.paragraph), n = document.blocks.count, to = Place.text(new.id, 0..<0)
            show(Edit(change: document.replace(n..<n, with: [new], before: place, after: to), place: to))
        }
    }

    // MARK: Properties

    public var properties: [NoteProperty] { NoteProperty.read(document.frontmatter) }

    public func setProperty(_ key: String, _ value: NoteProperty.Value?) { setFrontmatter(NoteProperty.set(document.frontmatter, key, value)) }

    public func renameProperty(_ key: String, to new: String) { setFrontmatter(NoteProperty.rename(document.frontmatter, key, to: new)) }

    private func setFrontmatter(_ text: String) {
        guard let change = document.setFrontmatter(text, place: place) else { return }
        if !change.isEmpty { show(change, animated: true) }
        if let p = place, document.index(of: p.id) != nil { go(to: p, reveal: false) }
        changed()
    }

    /// Whether the properties are shown over the text, too.
    public func showProperties(_ on: Bool) {
        let was = place
        guard on != document.showsFrontmatter, keepingPlace({ document.showFrontmatter(on) }) != nil else { return }
        if let was, document.index(of: was.id) == nil {
            stopEditing()
            place = nil
        }
        paintSelection()
    }

    // MARK: Attachments

    /// Pictures and files of the clipboard, when it has no text.
    func pasteAttachments() -> Bool {
        let board = clipboard
        guard !board.hasStrings || board.hasImages else { return false }
        let files = (board.urls ?? []).filter(\.isFileURL)
        if !files.isEmpty {
            onAttach(files.map { .file($0) })
            return true
        }
        guard board.hasImages else { return false }
        for (type, ext) in [(UTType.png, "png"), (.jpeg, "jpg"), (.gif, "gif"), (.webP, "webp"), (.heic, "heic")] {
            if let data = board.data(forPasteboardType: type.identifier) {
                onAttach([.image(data, ext: ext)])
                return true
            }
        }
        guard let data = board.image?.pngData() else { return false }
        onAttach([.image(data, ext: "png")])
        return true
    }

    func setUpDrops() {
        addInteraction(UIDropInteraction(delegate: self))
        if UIDevice.current.userInterfaceIdiom == .mac { addInteraction(UIContextMenuInteraction(delegate: self)) }
    }
}

extension BlockEditorView: UIDropInteractionDelegate {
    public func dropInteraction(_ interaction: UIDropInteraction, canHandle session: any UIDropSession) -> Bool {
        !readOnly && session.hasItemsConforming(toTypeIdentifiers: [UTType.fileURL.identifier, UTType.image.identifier, UTType.data.identifier])
    }

    public func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: any UIDropSession) -> UIDropProposal {
        let p = session.location(in: self), i = max(block(at: p.y) ?? 0, document.textStart - 1), f = frame(i)
        let y = p.y > f.midY || i < document.textStart ? f.maxY + 3 : f.minY - 3
        let line = CGRect(x: frame(0).minX + style.padX, y: y - 1, width: column, height: 2)
        if dropLine.isHidden {
            dropLine.frame = line
            dropLine.isHidden = false
        } else {
            Motion.glide(dropLine, to: line)
        }
        return UIDropProposal(operation: .copy)
    }

    public func dropInteraction(_ interaction: UIDropInteraction, sessionDidExit session: any UIDropSession) { dropLine.isHidden = true }
    public func dropInteraction(_ interaction: UIDropInteraction, sessionDidEnd session: any UIDropSession) { dropLine.isHidden = true }

    public func dropInteraction(_ interaction: UIDropInteraction, performDrop session: any UIDropSession) {
        dropLine.isHidden = true
        let p = session.location(in: self)
        if let i = block(at: p.y) {
            let j = p.y > frame(i).midY || i == 0 ? i : i - 1
            go(to: .blocks(anchor: document.blocks[j].id, head: document.blocks[j].id), reveal: false)
        }
        for item in session.items {
            let from = item.itemProvider
            // A copy of the file, which the system deletes after this block.
            guard let type = from.registeredTypeIdentifiers.first(where: { UTType($0)?.conforms(to: .data) ?? false }) else { continue }
            let name = from.suggestedName
            _ = from.loadFileRepresentation(forTypeIdentifier: type) { [weak self] url, _ in
                guard let url else { return }
                let dir = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
                try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                var file = name ?? url.lastPathComponent
                if (file as NSString).pathExtension.isEmpty { file += "." + url.pathExtension }
                let to = dir.appending(path: file)
                guard (try? FileManager.default.copyItem(at: url, to: to)) != nil else { return }
                Task { @MainActor in self?.onAttach([.file(to)]) }
            }
        }
    }
}

extension BlockEditorView: UIContextMenuInteractionDelegate {
    public func contextMenuInteraction(_ interaction: UIContextMenuInteraction, configurationForMenuAtLocation p: CGPoint) -> UIContextMenuConfiguration? {
        guard !readOnly, let i = block(at: p.y, near: false), abs(p.x - frame(i).midX) < frame(i).width / 2 else { return nil }
        let id = document.blocks[i].id
        // The text being edited has the system's menu.
        if id == editedID, textView.frame.contains(p), document.blocks[i].type != .table { return nil }
        hovered = id
        if editedID != id, !(selection?.contains(i) ?? false) { go(to: .blocks(anchor: id, head: id), reveal: false) }
        let menu = blockMenu()
        guard let link = link(at: p) else { return UIContextMenuConfiguration(actionProvider: { _ in menu }) }
        let open = UIMenu(options: .displayInline, children: [
            UIAction(title: tr("Открыть ссылку"), image: UIImage(systemName: "arrow.up.right")) { [weak self] _ in self?.onOpen(link, false) },
            UIAction(title: tr("Открыть в новой вкладке"), image: UIImage(systemName: "plus.square.on.square")) { [weak self] _ in self?.onOpen(link, true) },
        ])
        return UIContextMenuConfiguration(actionProvider: { _ in UIMenu(children: [open] + menu.children) })
    }
}

final class LinkBox: NSObject {
    let link: EditorLink
    init(_ link: EditorLink) { self.link = link }
    override func isEqual(_ object: Any?) -> Bool { (object as? LinkBox)?.link == link }
    override var hash: Int { link.hashValue }
}
#endif
