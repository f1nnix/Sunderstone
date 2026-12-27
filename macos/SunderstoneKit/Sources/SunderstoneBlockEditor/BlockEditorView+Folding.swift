// Folding on the screen: the arrows, what goes away and comes back, and
// where the caret is meanwhile. What is under what is in the document
// (Folding.swift there).

#if canImport(UIKit)
public import SunderstoneBlocks
public import UIKit

public enum FoldCommand: Hashable, Sendable {
    /// The block the user is in, or the one it's under.
    case fold, unfold
    case all, none
    /// One level at a time.
    case more, less
    /// What is of this level and deeper; the rest is open.
    case level(Int)
}

extension BlockEditorView {
    /// Whether there's something for it to do.
    public func can(_ c: FoldCommand) -> Bool {
        switch c {
        case .fold: foldable.map { !document.isFolded($0) } ?? false
        case .unfold, .none, .less: document.blocks.indices.contains(where: document.isFolded)
        case .all, .more: document.blocks.indices.contains(where: document.canFold)
        case .level(let n): n <= document.deepestFold
        }
    }

    public func fold(_ c: FoldCommand) {
        switch c {
        case .fold: if let i = foldable { fold(i, true) }
        case .unfold: if let i = here { fold(document.shown(i), false) }
        case .all: refold { $0.fold(toLevel: 1) }
        case .none: refold { $0.unfoldAll() }
        case .more: refold { $0.foldMore() }
        case .less: refold { $0.foldLess() }
        case .level(let n): refold { $0.fold(toLevel: n) }
        }
    }

    /// The block the user is in, else the first on the screen.
    private var here: Int? { place.flatMap { p in selection?.lowerBound ?? document.index(of: p.id) } ?? (rows.isEmpty ? nil : topBlock) }

    /// What `fold` folds: the block itself, or what it's under when there's
    /// nothing more to fold in it.
    private var foldable: Int? {
        guard let i = here else { return nil }
        if document.canFold(i), !document.isFolded(i) { return i }
        return document.over(i).first { document.canFold($0) }
    }

    /// As a click on the arrow; `alike`: with ⌥.
    public func turn(_ id: NoteBlock.ID, alike: Bool = false) { if let i = document.index(of: id) { turnFold(i, alike: alike) } }

    func fold(_ i: Int, _ on: Bool) {
        let id = document.blocks[i].id
        refold(keeping: id) { $0.fold([i], on) }
    }

    /// The arrow was clicked; `alike`: all blocks of the kind.
    func turnFold(_ i: Int, alike: Bool = false) {
        let on = !document.isFolded(i), id = document.blocks[i].id
        refold(keeping: id) { d in d.fold(alike ? d.alike(i) : [i], on) }
    }

    /// Opens what hides the block, if anything does.
    func unfold(toShow i: Int, inside: Bool = true, animated: Bool = true) {
        guard document.isHidden(i) || inside && document.isFolded(i) else { return }
        refold(animated: animated) { $0.unfold(toShow: i, inside: inside) }
    }

    /// How notes are folded that the user never folded: one that is open and
    /// wasn't touched follows.
    public func changeFoldStart() { refold { [foldsNotes] in $0.changeStart(all: foldsNotes) } }

    // MARK: Showing it

    /// Folds something, and shows it. Block `anchor` stays where it is on the
    /// screen; without one, the block the user is in, or the first one.
    @discardableResult
    func refold(keeping anchor: NoteBlock.ID? = nil, animated: Bool = true, _ change: (BlockDocument) -> Bool) -> Bool {
        guard !rows.isEmpty else { return change(document) }
        let oldRows = rows, oldTops = tops, oldRange = visible, y = contentOffset.y
        var first = anchor.flatMap(document.index(of:)) ?? topBlock
        if anchor == nil, let i = here, frame(i).intersects(bounds) { first = i }
        panel.close()
        guard change(document) else { return false }
        let stays = document.shown(first)
        // What it's folded into can be above the screen: then it's at the top.
        let before = stays == first ? oldTops[stays] : max(oldTops[stays], y + adjustedContentInset.top)
        retop(from: 0)
        for _ in 0..<4 {
            scroll(to: min(max(y + tops[stays] - before, scrollRange.lowerBound), max(scrollRange.upperBound, y)), .keeping)
            fitContent(keeping: true)
            guard measureUnder(visible) else { break }
        }
        let moves = animated && window != nil && !Motion.still, by = contentOffset.y - y
        if by != 0 {
            shiftAll(by: by)
            handle.hide()
        }

        var gone: [BlockView] = []
        for i in oldRange where !oldRows[i].hidden && rows[i].hidden {
            if let v = views.removeValue(forKey: document.blocks[i].id) { gone.append(v) }
        }
        placeAfterFolding()
        guard moves else {
            gone.forEach(recycle)
            tile(refresh: true)
            return true
        }
        for v in gone { Motion.fade { v.alpha = 0 } done: { _ in self.recycle(v) } }
        // What is seen now comes from where it was, but not from far away;
        // what goes off the screen is seen leaving.
        let range = visible, far = bounds.height
        var added: [NoteBlock.ID] = []
        UIView.performWithoutAnimation {
            for i in range where !rows[i].hidden && views[document.blocks[i].id] == nil {
                var from = frame(i)
                let id = document.blocks[i].id
                if oldRows[i].hidden { added.append(id) } else { from.origin.y = min(max(oldTops[i] + by, from.minY - far), from.minY + far) }
                let v = makeView(i, from)
                if oldRows[i].hidden { v.alpha = 0 }
            }
        }
        var leaving: [(BlockView, CGRect)] = []
        for i in oldRange where !rows[i].hidden && !range.contains(i) {
            guard let v = views.removeValue(forKey: document.blocks[i].id) else { continue }
            var to = frame(i)
            to.origin.y = min(max(to.minY, v.frame.minY - far), v.frame.minY + far)
            leaving.append((v, to))
        }
        for i in range where rows[i].height != oldRows[i].height { views[document.blocks[i].id]?.fadesNext = true }
        moveAll { for (v, to) in leaving { v.frame = to } } done: { for (v, _) in leaving { self.recycle(v) } }
        Motion.fade { for id in added { self.views[id]?.alpha = 1 } }
        return true
    }

    /// The caret can't stay in what is folded away: it goes to the end of
    /// what it's folded into.
    private func placeAfterFolding() {
        guard let p = place else { return }
        let old = switch p {
        case .text(let id, _), .cell(let id, _, _), .blocks(_, let id): document.index(of: id)
        }
        guard let i = old else { return }
        let to = document.shown(i), b = document.blocks[to]
        switch p {
        case .blocks(let a, _):
            let first = document.index(of: a).map(document.shown) ?? to
            guard to != i || document.blocks[first].id != a else { return }
            go(to: .blocks(anchor: document.blocks[first].id, head: b.id), reveal: false)
        default:
            guard to != i || document.isFolded(i) && !canWrite(i) else { return }
            let n = canWrite(to) ? b.parsed.text.length : 0
            go(to: canWrite(to) ? .text(b.id, n..<n) : .blocks(anchor: b.id, head: b.id), reveal: false)
        }
    }

    /// The caret can go into the block's text: not into a folded callout.
    func canWrite(_ i: Int) -> Bool {
        let b = document.blocks[i]
        if case .callout = b.type { return !document.isFolded(i) }
        return b.type.isEditable
    }

    // MARK: Arrows

    /// What the arrow of a block shows.
    func foldState(_ i: Int) -> FoldMark.State { document.isFolded(i) ? .folded : document.canFold(i) ? .open : .none }

    /// The block whose arrow is at a point. A callout is folded by a click
    /// anywhere in its first line, which has nothing to write in.
    func foldMark(at p: CGPoint) -> Int? {
        guard let i = block(at: p.y, near: false) ?? block(at: p.y).flatMap({ abs(frame($0).minY - p.y) < 8 ? $0 : nil }), document.canFold(i) else { return nil }
        let f = frame(i), line = style.text(document.blocks[i].type).lineHeight
        if case .callout = document.blocks[i].type { return p.x > f.minX + style.padX && p.x < f.maxX - style.padX && p.y > f.minY && (document.isFolded(i) || p.y < textFrame(i).minY) ? i : nil }
        // A finger gets a little of the text's edge, too.
        let phone = UIDevice.current.userInterfaceIdiom == .phone
        guard p.x > f.minX - FoldMark.width - (phone ? 16 : 3), p.x < f.minX + (phone ? 12 : 4), p.y < f.minY + line + (phone ? 10 : 3) else { return nil }
        return i
    }

    /// For the menu of a block.
    func foldMenu(_ i: Int) -> [UIMenuElement] {
        guard document.canFold(i) else { return [] }
        let id = document.blocks[i].id, on = !document.isFolded(i)
        let callout = if case .callout = document.blocks[i].type { true } else { false }
        func action(_ title: String, _ icon: String, alike: Bool) -> UIAction {
            UIAction(title: title, image: UIImage(systemName: icon)) { [weak self] _ in
                guard let self, let i = document.index(of: id) else { return }
                turnFold(i, alike: alike)
            }
        }
        return [UIMenu(options: .displayInline, children: [
            action(on ? tr("Свернуть · блок") : tr("Развернуть · блок"), on ? "chevron.right" : "chevron.down", alike: false),
            action(callout ? on ? tr("Свернуть все выноски") : tr("Развернуть все выноски") : on ? tr("Свернуть этот уровень") : tr("Развернуть этот уровень"), on ? "arrow.down.and.line.horizontal.and.arrow.up" : "arrow.up.and.line.horizontal.and.arrow.down", alike: true),
        ])]
    }
}

/// `⌄` by a block that can be folded, `›` by one that is.
final class FoldMark: UIImageView {
    enum State { case none, open, folded }
    static let width: CGFloat = 12
    private static func arrow(_ scale: CGFloat) -> UIImage? { UIImage(systemName: "chevron.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 9.5 * scale, weight: .bold)) }
    private static let usual = arrow(1)
    private var scale: CGFloat = 1

    init() {
        super.init(image: Self.usual)
        contentMode = .center
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    func show(_ state: State, at center: CGPoint, _ color: UIColor, alpha: CGFloat, scale: CGFloat) {
        let turn: CGAffineTransform = state == .folded ? .identity : CGAffineTransform(rotationAngle: .pi / 2)
        if bounds.size.width != Self.width { bounds = CGRect(x: 0, y: 0, width: Self.width, height: Self.width) }
        if scale != self.scale {
            self.scale = scale
            image = scale == 1 ? Self.usual : Self.arrow(scale)
        }
        if self.center != center { self.center = center }
        if transform != turn { transform = turn }
        tintColor = color
        if self.alpha != alpha { self.alpha = alpha }
    }
}
#endif
