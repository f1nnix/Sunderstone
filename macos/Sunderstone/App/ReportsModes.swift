// The checks of the two modes: a note is come to navigating, a click picks a
// block, and it takes the next step to write in it.

import SunderstoneBlockEditor
import SunderstoneBlocks
import UIKit

extension AppScenario {
    private static let modesText = """
        Первый абзац, в нём несколько слов.

        Второй абзац.

        - Пункт

        | Раз | Два |
        | --- | --- |
        | три | четыре |

        - [ ] Задача

        Последний абзац.

        """

    private func id(_ i: Int) -> NoteBlock.ID { editor.document.blocks[i].id }
    /// Block `i` alone is picked, and looks so.
    private func isPicked(_ i: Int) -> Bool { editor.place == .blocks(anchor: id(i), head: id(i)) && editor.picked == i...i }
    private func isWritten(_ i: Int) -> Bool { if case .text(id(i), _) = editor.place { editor.picked == nil } else { false } }
    private var state: String { "\(String(describing: editor.place)) \(String(describing: editor.picked)) \(editor.isActive)" }

    /// As the system sends a key.
    private func key(_ input: String) {
        let f = main.view.window?.firstKeyInput
        if let k = f?.keyCommands?.last(where: { $0.input == input && $0.modifierFlags.isEmpty }) { _ = f?.perform(k.action, with: k) }
    }

    func modes() async {
        let path = "проверка/режимы/Режимы.md", other = "проверка/режимы/Другая.md"
        put(path, Self.modesText)
        put(other, "Другая заметка.\n")
        store.send(.activated)
        await until { self.store.core.notesIn(folder: "проверка/режимы", nested: false, order: .name).count == 2 }
        editor.rest()
        if !Kit.phone { main.list.focus() }
        guard await open(path) else { return check("a note for the two modes", false) }
        await rest(Kit.phone ? 900 : 50)
        let first = editor.document.bodyStart, second = first + 1, table = first + 3, task = first + 4, last = first + 5
        guard editor.document.blocks.count == last + 1, editor.document.blocks[table].type == .table else { return check("its blocks", false, "\(editor.document.blocks.count)") }
        var moved: [CGFloat] = []
        func press(_ i: Int, _ x: CGFloat = 40, extend: Bool = false) {
            let r = editor.rectOfBlock(i), y = editor.contentOffset.y
            editor.click(CGPoint(x: r.minX + x, y: r.minY + 14), extend: extend)
            editor.layoutIfNeeded()
            if editor.contentOffset.y != y { moved.append(editor.contentOffset.y - y) }
        }

        check("a note opens with nothing picked", editor.picked == nil && !editor.isActive, state)
        press(second)
        check("a click picks the block", isPicked(second) && editor.isActive, state)
        key(UIKeyCommand.inputDownArrow)
        check("the arrows go on from it", isPicked(second + 1), state)
        key(UIKeyCommand.inputUpArrow)
        check("and back", isPicked(second), state)
        press(second)
        check("a click on the picked block puts the caret where it was", isWritten(second) && { if case .text(_, let r) = editor.place { (1...9).contains(r.lowerBound) && r.isEmpty } else { false } }(), state)
        press(first)
        check("who writes goes on writing in another block", isWritten(first), state)
        key(UIKeyCommand.inputEscape)
        check("Esc picks the block", isPicked(first), state)
        press(second)
        check("and a click picks again", isPicked(second), state)
        key("\r")
        check("Return writes at its end", isWritten(second) && editor.place == .text(id(second), 13..<13), state)
        key(UIKeyCommand.inputEscape)
        type("!")
        check("so does a letter", isWritten(second) && editor.document.blocks[second].text == "Второй абзац.!", state)
        key(UIKeyCommand.inputEscape)
        press(first)
        press(second, extend: true)
        check("a click with Shift picks all up to it", editor.picked == first...second, state)
        press(table)
        check("a table is picked first", isPicked(table), state)
        press(table)
        check("then its cell is written", { if case .cell(id(table), _, _) = editor.place { true } else { false } }(), state)
        key(UIKeyCommand.inputEscape)
        press(task, 10)
        check("a task is ticked at once", editor.document.text.contains("- [x] Задача") && isPicked(table), state)
        if UIDevice.current.userInterfaceIdiom != .mac {
            // A finger has 44 points, more than the row.
            let r = editor.rectOfBlock(task), middle = r.minY + 14
            var ticked = true
            for (x, y) in [(-10, 0), (10, -20), (10, 20), (-10, 20)] as [(CGFloat, CGFloat)] {
                editor.click(CGPoint(x: r.minX + x, y: middle + y))
                ticked.toggle()
                check("so it is at \(Int(x)), \(Int(y)) from its box", editor.document.text.contains(ticked ? "- [x] Задача" : "- [ ] Задача") && isPicked(table), state)
            }
        }
        press(last)
        key("\r")
        type("\n")
        key(UIKeyCommand.inputEscape)
        press(first)
        check("an empty block", isPicked(first) && editor.document.blocks.count == last + 2 && editor.document.blocks[last + 1].text.isEmpty, state)
        press(last + 1)
        check("is written in at once", isWritten(last + 1), state)
        check("no click moves the text", moved.isEmpty, "\(moved)")
        while editor.can(.undo) { editor.run(.undo) }
        check("undo brings all back", editor.document.text == Self.modesText, editor.document.text)

        // Another note, and back: whatever was done there, it's navigated now.
        caret(1, 3)
        _ = await open(other)
        check("another note opens without a caret", editor.isActive != Kit.phone && editor.place.map { if case .blocks = $0 { true } else { false } } ?? true, state)
        _ = await open(path)
        check("the block that was written is known", editor.place == .blocks(anchor: id(second), head: id(second)), state)
        if Kit.phone {
            check("and isn't picked till it's touched", editor.picked == nil && !editor.isActive, state)
            press(second)
            check("a touch picks it first", isPicked(second), state)
            press(second)
            check("the next one writes", isWritten(second), state)
            main.showList()
            await rest(700)
            main.showNote()
            await rest(900)
            check("back from the list nothing is written", editor.picked == nil && !editor.isActive, state)
            press(second)
            check("and a touch picks again", isPicked(second), state)
        } else {
            check("and picked, since the keyboard was in the note", isPicked(second) && editor.isActive, state)
            main.list.focus()
            _ = await open(other)
            _ = await open(path)
            check("from the list it isn't picked yet", editor.picked == nil && main.list.isFocused, state)
            main.note.takeFocus()
            check("till the keyboard comes to it", isPicked(second) && editor.isActive, state)
        }
        editor.rest()
    }
}
