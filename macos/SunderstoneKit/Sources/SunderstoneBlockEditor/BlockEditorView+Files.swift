// The files of a note: PDF, films, sound, texts. Their views are only
// there for the blocks on the screen and a few that just left it.

#if canImport(UIKit)
public import SunderstoneBlocks
public import UIKit

extension BlockEditorView {
    /// The file shown by a block, if there's one on the screen.
    public func fileView(_ id: NoteBlock.ID) -> FileBlockView? { fileViews[id] }

    /// Where a block is in the note (for tests).
    public func rectOfBlock(_ i: Int) -> CGRect { frame(i) }
    /// Its height is the real one, and not a guess (for tests).
    public func isMeasured(_ i: Int) -> Bool { rows[i].exact }

    /// Where its pictures are in it, those that are drawn by now (for tests).
    public func pictures(_ i: Int) -> [CGRect] { views[document.blocks[i].id]?.drawnPictures ?? [] }

    /// The menu at the caret and the format bar (for tests).
    public var menu: (isOpen: Bool, seen: CGFloat, lit: [CGFloat]) { (panel.isShown, panel.seen, panel.lit) }
    public var formatBar: (isOpen: Bool, seen: CGFloat, lit: [CGFloat]) { (bar.isShown, bar.seen, bar.lit) }

    /// Whether the block is a view, and not drawn.
    func fileKind(_ b: NoteBlock) -> FileKind? {
        guard case .embed(let ref) = b.type else { return nil }
        return images.shownKind(ref)
    }

    /// Puts the files into their blocks; called at every step of scrolling.
    func placeFiles(_ shown: [Int]) {
        var some = false
        for i in shown {
            let b = document.blocks[i]
            guard let v = views[b.id] else { continue }
            guard case .embed(let ref) = b.type, fileKind(b) != nil, let facts = images.facts(ref) else {
                // It was a file until this change.
                if v.file != nil {
                    v.letGo()
                    dropFile(b.id)
                }
                continue
            }
            some = true
            let f: FileBlockView
            if let known = fileViews[b.id], known.facts == facts, known.ref.path == ref.path {
                f = known
                if f.ref != ref { f.take(ref) }
                if f.style.serial != style.serial { f.colors(style) }
            } else {
                dropFile(b.id)
                f = FileBlockView(ref, facts, style, images, key: "\(b.id)")
                let id = b.id
                f.onHeight = { [weak self] h, ended in self?.resizeFile(id, h, ended) }
                fileViews[b.id] = f
            }
            fileOrder.removeAll { $0 == b.id }
            fileOrder.append(b.id)
            if f.superview !== v {
                f.alpha = 1
                v.hold(f)
            }
            if (f.onOption == nil) != readOnly {
                let id = b.id
                f.onOption = readOnly ? nil : { [weak self] key, value in self?.setFile(id, key, value) }
            }
            f.isPicked = v.isSelected
            let to = CGRect(x: style.padX, y: style.padY, width: FileLook.width(ref, in: v.bounds.width - 2 * style.padX), height: v.bounds.height - 2 * style.padY)
            if f.frame != to { f.frame = to }
        }
        // Those that left the screen longest ago are gone, unless they play.
        if fileViews.count > 5 {
            for id in fileOrder where fileViews.count > 5 && fileViews[id]?.superview == nil && fileViews[id]?.isBusy != true { dropFile(id) }
        }
        for id in fileOrder where fileViews[id]?.superview == nil && document.index(of: id) == nil { dropFile(id) }
        if some { wakeFiles() }
    }

    private func dropFile(_ id: NoteBlock.ID) {
        guard let f = fileViews.removeValue(forKey: id) else { return }
        fileOrder.removeAll { $0 == id }
        f.sleep()
        f.body.pause()
        f.removeFromSuperview()
    }

    func dropFiles() { for id in Array(fileViews.keys) { dropFile(id) } }

    /// The readers themselves are made when the note stands still.
    private func wakeFiles() {
        guard !wakes else { return }
        wakes = true
        DispatchQueue.main.async { [weak self] in self?.wakeWhenStill() }
    }

    private func wakeWhenStill() {
        if isDragging || isDecelerating || CACurrentMediaTime() - lastTiled < 0.09 {
            return DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in self?.wakeWhenStill() }
        }
        wakes = false
        for (id, f) in fileViews where f.superview != nil && document.index(of: id).map({ frame($0).intersects(bounds) }) ?? false { f.wake() }
        lookForDownloads()
    }

    /// Files on their way from iCloud are looked at until they are here.
    private func lookForDownloads() {
        guard !waitsForFiles, fileViews.values.contains(where: { !$0.facts.isHere && $0.superview != nil }) else { return }
        waitsForFiles = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self else { return }
            waitsForFiles = false
            lookAgain()
            lookForDownloads()
        }
    }

    /// The file under a touch that keeps it for itself.
    func file(taking touch: UITouch) -> Bool {
        var v = touch.view
        while let now = v, now !== self {
            if let f = now as? FileBlockView { return f.takes(touch.location(in: f)) }
            v = now.superview
        }
        return false
    }

    /// Whether the point is on a file that has its own clicks.
    func isOnFile(_ p: CGPoint) -> Bool {
        guard let i = block(at: p.y, near: false), let f = fileViews[document.blocks[i].id], f.superview != nil else { return false }
        let q = convert(p, to: f)
        return f.bounds.contains(q) && f.takes(q)
    }

    // MARK: Changing its link

    private func setFile(_ id: NoteBlock.ID, _ key: String, _ value: Int?) {
        guard !readOnly, let i = document.index(of: id), let change = document.setFile(i, key, to: value, place: place) else { return }
        show(change, animated: true)
        changed()
    }

    private func resizeFile(_ id: NoteBlock.ID, _ height: CGFloat, _ ended: Bool) {
        guard !readOnly, let i = document.index(of: id) else { return }
        setHeights([(i, height + 2 * style.padY)])
        layoutIfNeeded()
        if ended { setFile(id, "height", Int(height)) }
    }

    // MARK: Menu

    /// What the menu of a block has for its file or picture; `p`: where it
    /// was asked for.
    func fileMenu(_ i: Int, at p: CGPoint? = nil) -> [UIMenuElement] {
        switch document.blocks[i].type {
        case .embed:
            guard let f = fileViews[document.blocks[i].id] else { return [] }
            return f.menu()
        case .image, .gallery:
            // Of several the one under the pointer; without a pointer all.
            let f = frame(i), all = images.places(document.blocks[i].type, width: f.width - 2 * style.padX)
            let picked = p.flatMap { p in all.first { $0.frame.contains(CGPoint(x: p.x - f.minX - style.padX, y: p.y - f.minY - style.padY)) } }
            let urls = (picked.map { [$0] } ?? all).compactMap { images.locate($0.target) }
            guard let url = urls.first else { return [] }
            var list: [UIMenuElement] = []
            if urls.count == 1 { list.append(UIAction(title: tr("Открыть"), image: UIImage(systemName: "photo")) { _ in FileHost.open(url) }) }
            list.append(UIAction(title: tr("Поделиться…"), image: UIImage(systemName: "square.and.arrow.up")) { [weak self] _ in if let self { FileHost.share(urls, from: views[document.blocks[min(i, document.blocks.count - 1)].id] ?? self) } })
            if urls.count == 1 { list.append(FileBlockView.reveal(url)) }
            return [UIMenu(options: .displayInline, children: list)]
        default: return []
        }
    }
}
#endif
