// The checks of the linked sizes: with the switch on, the whole interface
// follows the size of the text; without it, and on a Mac, only the note does.

import SunderstoneBlockEditor
import SunderstoneBlocks
import UIKit

extension AppScenario {
    /// What is measured: something of every pane.
    private struct Sizes: Equatable {
        var listRow, listFont, folderFont, bar, caption, noteStep: CGFloat
        var all: [CGFloat] { [listRow, listFont, folderFont, bar, caption, noteStep] }
    }

    private func labels(_ v: UIView) -> [UILabel] { (v as? UILabel).map { [$0] } ?? v.subviews.flatMap(labels) }

    private var sizes: Sizes {
        main.view.layoutIfNeeded()
        main.folders.view.layoutIfNeeded()
        main.list.view.layoutIfNeeded()
        func largest(_ v: UIView) -> CGFloat { labels(v).filter { !($0.text ?? "").isEmpty }.map(\.font.pointSize).max() ?? 0 }
        return Sizes(listRow: main.list.table.rowHeight, listFont: main.list.table.visibleCells.first.map(largest) ?? 0, folderFont: largest(main.folders.view), bar: UIFont.bar.pointSize, caption: UIFont.caption.pointSize, noteStep: editor.style.indentStep)
    }

    private func size(_ v: Double, linked: Bool) async {
        var t = store.style.theme
        t.size = v
        store.prefs.linksSizes = linked
        store.themes.save(t)
        store.themeMoved()
        await rest(400)
    }

    func linkedSizes() async {
        let old = store.style.theme, was = (store.prefs.linksSizes, store.prefs.local.source)
        for i in 1...40 { put("проверка/размеры/Размер \(i).md", "Текст заметки \(i), чтобы была вторая строка.\n") }
        store.send(.activated)
        await until { self.store.core.notesIn(folder: "проверка/размеры", nested: false, order: .name).count == 40 }
        store.prefs.local.source = .folder("проверка/размеры")
        store.tell([.list, .vault])
        await size(Theme.standard.size, linked: false)
        let usual = sizes, body = editor.style.bodySize
        check("something of every pane is measured", usual.all.allSatisfy { $0 > 0 }, "\(usual)")
        await size(24, linked: false)
        check("without the switch only the note is larger", sizes == usual && editor.style.bodySize == body + 9, "\(sizes)")

        await size(Theme.standard.size, linked: true)
        check("the usual size is the same with it", sizes == usual, "\(sizes)")
        let table = main.list.table
        table.setContentOffset(CGPoint(x: 0, y: 11 * table.rowHeight - table.adjustedContentInset.top), animated: false)
        table.layoutIfNeeded()
        let top = { table.indexPathForRow(at: CGPoint(x: 20, y: table.contentOffset.y + table.adjustedContentInset.top + 4))?.row }
        let first = top()
        await size(20, linked: true)
        let large = sizes, k = editor.style.scale
        if Kit.canLink {
            check("the scale is that of the text", abs(k - editor.style.bodySize / body) < 0.001 && k > 1.2, "\(k)")
            for (name, a, b) in [("the rows of the list", usual.listRow, large.listRow), ("their text", usual.listFont, large.listFont), ("the folders", usual.folderFont, large.folderFont), ("small text", usual.caption, large.caption), ("the steps of lists in a note", usual.noteStep, large.noteStep)] {
                check("\(name) follow it", abs(b - a * k) <= 0.51, "\(a) → \(b)")
            }
            check("the name in a bar still fits it", large.bar > usual.bar && large.bar <= 22, "\(large.bar)")
            check("the list stays at its row", first == 11 && top() == first, "\(first ?? -1) → \(top() ?? -1)")
            check("no text of a row is cut", table.visibleCells.allSatisfy { c in labels(c).allSatisfy { $0.isHidden || $0.bounds.height >= $0.font.lineHeight.rounded(.down) } })
            await size(11, linked: true)
            let small = sizes
            check("smaller text makes it all smaller", zip(small.all, usual.all).allSatisfy { $0 < $1 }, "\(small)")
            check("and still read", small.caption >= 11 && small.listFont >= 11, "\(small)")
            check("a finger still finds a row", !Kit.phone || small.listRow >= 44, "\(small.listRow)")
            await size(26, linked: true)
            check("the largest one too", sizes.listRow > large.listRow && Kit.scale <= 2, "\(sizes)")
        } else {
            check("on a Mac the interface stays as it is", large == usual && k == 1, "\(large)")
        }
        await size(Theme.standard.size, linked: false)
        check("and back", sizes == usual, "\(sizes)")
        (store.prefs.linksSizes, store.prefs.local.source) = was
        store.themes.save(old)
        store.themeMoved()
        store.tell([.list, .vault])
        await rest(200)
    }
}
