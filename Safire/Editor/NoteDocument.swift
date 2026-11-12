import AppKit

/// Shared, mutable state of an open note: the text storage, the parsed model and persistence.
/// Several editor controllers (tabs/splits) may display the same document.
final class NoteDocument: NSObject, NSTextStorageDelegate {
    let storage = NSTextStorage()
    let model = MarkdownModel()
    let undoManager = UndoManager()
    let styler: MarkdownStyler
    private(set) var url: URL?
    weak var vault: Vault?

    private(set) var isDirty = false
    private var lastSavedText = ""
    private var saveWork: DispatchWorkItem?
    private var isLoading = false
    private let controllers = NSHashTable<EditorController>.weakObjects()
    /// Called after each text change (debounced consumers do their own throttling).
    var onTextChange: [UUID: () -> Void] = [:]
    /// Transient documents (embeds, previews) never write to disk.
    let isTransient: Bool

    init(url: URL?, text: String, vault: Vault?, transient: Bool = false) {
        self.url = url
        self.vault = vault
        self.isTransient = transient
        self.styler = MarkdownStyler(theme: ThemeStore.shared.theme)
        super.init()
        styler.propertiesDisplay = AppSettings.shared.propertiesDisplay
        storage.delegate = self
        styler.resolveWiki = { [weak self] target in
            guard let self, let vault = self.vault else { return true }
            return vault.resolve(link: target, from: self.url) != nil
        }
        setText(text, markClean: true)
    }

    var text: String { storage.string }
    var nsText: NSString { storage.mutableString }

    var title: String { url?.deletingPathExtension().lastPathComponent ?? "Untitled" }

    func attach(_ c: EditorController) { controllers.add(c) }
    func detach(_ c: EditorController) { controllers.remove(c) }
    var attachedControllers: [EditorController] { controllers.allObjects }

    // MARK: Loading

    func setText(_ text: String, markClean: Bool) {
        isLoading = true
        storage.beginEditing()
        storage.replaceCharacters(in: NSRange(location: 0, length: storage.length), with: text)
        storage.endEditing()
        applyPendingStyles()
        isLoading = false
        if markClean {
            isDirty = false
            lastSavedText = text
        }
    }

    func reloadFromDisk() {
        guard let url, !isDirty, !isTransient else { return }
        guard let disk = try? String(contentsOf: url, encoding: .utf8), disk != text else { return }
        let sels = controllers.allObjects.map { $0.textView?.selectedRange() }
        setText(disk, markClean: true)
        undoManager.removeAllActions()
        for (c, sel) in zip(controllers.allObjects, sels) {
            if let sel, let tv = c.textView {
                tv.setSelectedRange(NSRange(location: min(sel.location, storage.length), length: 0))
            }
        }
    }

    func moved(to newURL: URL) {
        url = newURL
    }

    // MARK: Styling

    /// Full re-parse and restyle (theme/settings/vault index changes).
    func restyleAll() {
        styler.theme = ThemeStore.shared.theme
        styler.invalidateCaches()
        styler.propertiesDisplay = AppSettings.shared.propertiesDisplay
        let parser = BlockParser(nsText, tabSize: styler.theme.tabSize)
        let blocks = parser.parse()
        storage.beginEditing()
        for b in blocks { styler.style(b, in: storage, ns: nsText) }
        model.blocks = blocks
        storage.endEditing()
        for c in controllers.allObjects { c.documentDidRestyle() }
    }

    func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        reparse(edited: editedRange, delta: delta)
        for c in controllers.allObjects { c.documentDidEdit(range: editedRange, delta: delta) }
        if !pendingScheduled {
            pendingScheduled = true
            DispatchQueue.main.async { [weak self] in self?.applyPendingStyles() }
        }
        if !isLoading { markDirty() }
        for cb in onTextChange.values { cb() }
    }

    private var pendingStyle: [MDBlock] = []
    private var pendingScheduled = false

    /// Applies text attributes to blocks re-parsed by the last edit(s).
    func applyPendingStyles() {
        pendingScheduled = false
        guard !pendingStyle.isEmpty else { return }
        let live = Set(model.blocks.map { ObjectIdentifier($0) })
        let blocks = pendingStyle.filter { live.contains(ObjectIdentifier($0)) && !$0.styled }
        pendingStyle.removeAll()
        guard !blocks.isEmpty else { return }
        let ns = nsText
        storage.beginEditing()
        for b in blocks where b.range.max <= ns.length { styler.style(b, in: storage, ns: ns) }
        storage.endEditing()
        for c in controllers.allObjects { c.documentDidApplyStyles(blocks.map { $0.range }) }
    }

    private func sameKind(_ a: MDBlock, _ b: MDBlock) -> Bool {
        guard a.kind == b.kind, a.lines.count == b.lines.count else { return false }
        if a.kind == .callout { return a.callout?.type == b.callout?.type && a.callout?.fold == b.callout?.fold }
        return true
    }

    private func reparse(edited: NSRange, delta: Int) {
        let ns = nsText
        let parser = BlockParser(ns, tabSize: styler.theme.tabSize)
        let newBlocks = parser.parse()
        let old = model.blocks
        let editStartOld = edited.location
        let editEndOld = edited.max - delta

        var p = 0
        if !old.isEmpty {
            while p < old.count && p < newBlocks.count {
                let o = old[p], nb = newBlocks[p]
                if o.styled && o.range == nb.range && o.range.max < editStartOld && sameKind(o, nb) { p += 1 } else { break }
            }
        }
        var sfx = 0
        if !old.isEmpty {
            while sfx < old.count - p && sfx < newBlocks.count - p {
                let o = old[old.count - 1 - sfx], nb = newBlocks[newBlocks.count - 1 - sfx]
                if o.styled && o.range.location > editEndOld && o.range.location + delta == nb.range.location
                    && o.range.length == nb.range.length && sameKind(o, nb) {
                    sfx += 1
                } else { break }
            }
        }
        var result: [MDBlock] = []
        result.reserveCapacity(newBlocks.count)
        result.append(contentsOf: old[0..<p])
        let middle = newBlocks[p..<(newBlocks.count - sfx)]
        // Attributes are applied after the edit completes (see applyPendingStyles): changing attributes
        // while the storage processes a character edit widens its edited range and NSTextView would
        // then misplace the insertion point.
        for b in middle { b.styled = false }
        pendingStyle.append(contentsOf: middle)
        result.append(contentsOf: middle)
        if sfx > 0 {
            for o in old[(old.count - sfx)...] {
                o.shift(delta)
                result.append(o)
            }
        }
        model.blocks = result
    }

    // MARK: Saving

    private func markDirty() {
        guard !isTransient else { return }
        isDirty = text != lastSavedText
        scheduleSave()
    }

    private func scheduleSave() {
        saveWork?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.save() }
        saveWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8, execute: work)
    }

    @discardableResult
    func save() -> Bool {
        saveWork?.cancel()
        guard !isTransient, let url, isDirty else { return true }
        let snapshot = text
        do {
            try snapshot.write(to: url, atomically: true, encoding: .utf8)
            lastSavedText = snapshot
            isDirty = false
            vault?.noteDidSave(url: url, text: snapshot)
            return true
        } catch {
            NSLog("Safire: failed to save \(url.path): \(error)")
            return false
        }
    }
}
