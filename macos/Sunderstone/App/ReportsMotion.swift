// The checks of motion: what comes and goes is seen doing it, quickly, and
// the program doesn't wait for it.

import SunderstoneBlockEditor
import SunderstoneBlocks
import UIKit

extension AppScenario {
    /// What the eye sees of a view now, whatever it is told to become.
    private func seen(_ v: UIView) -> CALayer { v.layer.presentation() ?? v.layer }

    /// A value of the screen before `body`, and in the frames after it.
    private func frames(_ value: () -> CGFloat, _ body: () -> Void) async -> [CGFloat] {
        var all = [value()]
        body()
        let end = CACurrentMediaTime() + 0.45
        while CACurrentMediaTime() < end {
            await rest(6)
            all.append(value())
        }
        return all
    }

    /// It came there, and not in one jump.
    private func glides(_ v: [CGFloat], to end: CGFloat) -> Bool {
        let from = v[0], way = end - from
        return way != 0 && abs(v.last! - end) < 0.5 && v.contains { ((($0 - from) / way) > 0.02) && ((($0 - from) / way) < 0.98) }
    }

    private func told(_ v: [CGFloat]) -> String { v.reduce(into: [CGFloat]()) { if $0.last != $1 { $0.append($1) } }.map { String(format: "%.2f", $0) }.joined(separator: " ") }

    /// All the light of a view, for what has no layers of ours.
    private func light(_ v: UIView) -> CGFloat { pixels(v)?.reduce(into: 0) { $0 += CGFloat($1) } ?? 0 }

    private func pixels(_ v: UIView) -> Data? {
        let f = UIGraphicsImageRendererFormat()
        f.scale = 1
        f.preferredRange = .standard
        return UIGraphicsImageRenderer(bounds: v.bounds, format: f).image { _ in v.drawHierarchy(in: v.bounds, afterScreenUpdates: false) }.cgImage?.dataProvider?.data as Data?
    }

    func motion() async {
        let mode = Motion.mode
        Motion.mode = .always
        put("проверка/движение/Одна.md", "Слово и ещё слово.\n\n## Первое\n\nТекст.\n\n## Второе\n\nТекст.\n")
        put("проверка/движение/Другая.md", "Другой текст.\n")
        try? Data([0xCF, 0xF0, 0xE8, 0xE2, 0xE5, 0xF2, 0x0A]).write(to: url("проверка/движение/Чужая.md"))
        store.send(.activated)
        await until { self.store.core.notesIn(folder: "проверка/движение", nested: false, order: .name).count == 3 }
        guard await open("проверка/движение/Одна.md") else { return check("a note for motion", false) }
        await rest(Kit.phone ? 700 : 400)
        await strips()
        await floating()
        await shades()
        if !Kit.phone { await panes() }

        Motion.mode = .never
        let page = main.note.page, y = page.frame.minY
        await until { page.layer.animationKeys() == nil }
        main.note.showFind(replace: false)
        check("with motion off the find bar is there at once", page.frame.minY > y && main.note.find.alpha == 1 && page.layer.animationKeys() == nil, "\(page.layer.animationKeys() ?? [])")
        main.note.find.close()
        let gone = main.note.find.alpha == 0 && page.frame.minY == y && page.layer.animationKeys() == nil
        check("and gone at once", await until { self.main.note.find.isHidden } && gone, "\(main.note.find.alpha) \(page.frame.minY) \(y)")
        Motion.mode = mode
    }

    /// The find bar, a message about the note, the tabs.
    private func strips() async {
        let note = main.note, page = note.page, find = note.find
        /// Where the text is on the screen.
        func text() -> CGFloat { seen(page).frame.minY - seen(editor).bounds.minY }
        let y = text(), low = page.frame.minY
        check("no find bar", find.isHidden && !find.isShown)
        var fly: [CGFloat] = [], clear: [CGFloat] = []
        let down = await frames({
            fly.append(seen(find).frame.minY)
            clear.append(CGFloat(seen(find).opacity))
            return text()
        }) { note.showFind(replace: false) }
        check("the text makes room for the find bar", glides(down, to: y + 38), told(down))
        check("which comes with a fade", clear.last == 1 && clear.contains { $0 > 0.02 && $0 < 0.98 }, told(clear))
        check("in its place", Set(zip(fly, clear).filter { $0.1 > 0.02 }.map(\.0)).count == 1, told(fly))
        let more = await frames(text) { note.showFind(replace: true) }
        check("and for a second line in it", glides(more, to: y + 72), told(more))
        #if targetEnvironment(macCatalyst)
            let field = find.first(Field.self)!
            if let d = pixels(field), let f = pixels(find) {
                // Its left edge and its middle, both without a letter.
                let row = d.count / Int(field.bounds.height), at = Int(field.bounds.height / 2) * row
                let edge = Array(d[(at + 4)..<(at + 7)]), middle = Array(d[(at + Int(field.bounds.width * 0.6) * 4)..<(at + Int(field.bounds.width * 0.6) * 4 + 3)])
                check("a field has one shade", zip(edge, middle).allSatisfy { abs(Int($0) - Int($1)) < 2 } && edge != Array(f[0..<3]), "\(edge) \(middle) on \(Array(f[0..<3]))")
            }
        #endif
        let up = await frames(text) {
            find.close()
            check("closed, it's gone for the user at once", !find.isShown && !find.isHidden)
        }
        check("the text goes back", glides(up, to: y) && page.frame.minY == low, told(up))
        check("and the bar is out of the way", find.isHidden)
        note.showFind(replace: false)
        find.close()
        note.showFind(replace: false)
        await rest(400)
        check("a bar called back while it goes stays", find.isShown && !find.isHidden && find.alpha == 1 && abs(text() - y - 38) < 0.5, "\(text()) \(y)")
        find.close()
        await rest(400)

        // The core has something to say about a file that isn't text.
        let banner = note.banner
        let come = await frames({ CGFloat(seen(banner).opacity) * (banner.isHidden ? 0 : 1) }) { store.open("проверка/движение/Чужая.md") }
        check("a banner comes with a fade", banner.isShown && come.last == 1 && come.contains { $0 > 0.02 && $0 < 0.98 }, told(come))
        let go = await frames({ CGFloat(seen(banner).opacity) * (banner.isHidden ? 0 : 1) }) { store.open("проверка/движение/Одна.md") }
        check("and goes with one", !banner.isShown && banner.isHidden && go.last == 0 && go.contains { $0 > 0.02 && $0 < 0.98 }, told(go))

        guard !Kit.phone else { return }
        while store.tabs.count > 1 {
            Commands.run("file.close-tab")
            await rest(100)
        }
        await until { self.store.tabs.count == 1 && note.tabs.isHidden }
        await rest(300)
        let first = page.frame.minY
        let open = await frames({ seen(page).frame.minY }) { store.open("проверка/движение/Другая.md", newTab: true) }
        check("the text makes room for the tabs", glides(open, to: first + 32), told(open))
        let views = note.tabs.subviews.compactMap { $0 as? TabView }, other = views.first { !$0.isActive }!
        func shade(_ v: UIView) -> CGFloat { seen(v).backgroundColor?.alpha ?? 0 }
        let lit = await frames({ shade(other) }) { store.step(tab: 1) }
        check("a tab gets its shade with a fade", other.isActive && lit[0] == 0 && lit.last! > 0.05 && lit.contains { $0 > 0.002 && $0 < lit.last! - 0.002 }, told(lit.map { $0 * 100 }))
        let shut = await frames({ seen(page).frame.minY }) { Commands.run("file.close-tab") }
        check("and closes over them", glides(shut, to: first) && note.tabs.isHidden, told(shut))
        _ = await self.open("проверка/движение/Одна.md")
        await rest(300)
    }

    /// The menu at the caret and the format bar.
    private func floating() async {
        editor.focus()
        caret(0, 18)
        let come = await frames({ self.editor.menu.seen }) {
            type(" /")
            check("the menu opens", editor.menu.isOpen)
        }
        check("with a fade", come.last == 1 && come.contains { $0 > 0.02 && $0 < 0.98 }, told(come))
        let away = await frames({ self.editor.menu.seen }) {
            type(" ")
            check("the next key doesn't wait for it to go", !editor.menu.isOpen && editor.document.text.hasPrefix("Слово и ещё слово. / "), String(editor.document.text.prefix(30)))
        }
        check("the menu goes with a fade", away.last == 0 && away.contains { $0 > 0.02 && $0 < 0.98 }, told(away))
        for _ in 0..<3 { main.view.window?.firstKeyInput?.deleteBackward() }
        type(" /")
        check("the menu opens again", editor.menu.isOpen)
        await rest(200)
        store.open("проверка/движение/Другая.md")
        await until { self.main.note.shown?.path == "проверка/движение/Другая.md" }
        check("it doesn't stay over another note", !editor.menu.isOpen && editor.menu.seen == 0, "\(editor.menu.seen)")
        _ = await open("проверка/движение/Одна.md")
        while editor.can(.undo) { editor.run(.undo) }
        guard !Kit.phone else { return }
        editor.focus()
        let id = editor.document.blocks[editor.document.bodyStart].id
        editor.go(to: .text(id, 0..<5))
        await rest(250)
        guard editor.formatBar.isOpen else { return check("the format bar opens", false) }
        let bar = await frames({ self.editor.formatBar.seen }) { editor.go(to: .text(id, 5..<5)) }
        check("the format bar goes with a fade", bar[0] == 1 && !editor.formatBar.isOpen && bar.last == 0 && bar.contains { $0 > 0.02 && $0 < 0.98 }, told(bar))
    }

    private func shades() async {
        let b = IconButton("star", "")
        b.colors(store.style)
        b.frame.origin = CGPoint(x: 60, y: 60)
        main.view.addSubview(b)
        await rest(50)
        let on = await frames({ self.seen(b).backgroundColor?.alpha ?? 0 }) { b.isOn = true }
        check("a button gets its shade with a fade", on.last! > 0.05 && on.contains { $0 > 0.002 && $0 < on.last! - 0.002 }, told(on.map { $0 * 100 }))
        b.removeFromSuperview()
    }

    /// The pages of the panel on the right, and the narrowest list.
    private func panes() async {
        let had = store.prefs.showsInspector, tab = store.prefs.inspectorTab, width = store.prefs.listWidth
        Commands.show(inspector: .outline)
        await rest(500)
        if let panel = main.children.first(where: { !($0 is StoreObserver) })?.view {
            let turn = await frames({ self.light(panel) }) { Commands.show(inspector: .properties) }
            let a = turn[0], z = turn.last!
            check("a page of the panel comes with a fade", a != z && turn.contains { abs($0 - a) > abs(z - a) * 0.05 && abs($0 - z) > abs(z - a) * 0.05 }, told(turn))
        }
        let size = main.view.frame.size
        store.prefs.listWidth = 252
        main.view.frame.size.width = 801
        main.view.layoutIfNeeded()
        check("the list gives way down to 180", main.list.view.frame.width == 180 && main.list.view.frame.minX == 0, "\(main.list.view.frame)")
        main.view.frame.size = size
        store.prefs.listWidth = width
        Commands.show(inspector: Commands.Inspector(rawValue: tab) ?? .outline)
        if !had { main.toggleInspector() }
        main.view.setNeedsLayout()
        await rest(300)
    }
}
