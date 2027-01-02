// The two modes with real touches: the first one picks a block, the next one
// writes in it.

import XCTest

@MainActor final class ModesUITests: FilesCase {
    private var trip: String { (try? String(contentsOf: folder.appending(path: "Поездка.md"), encoding: .utf8)) ?? "" }
    private var keyboard: XCUIElement { app.keyboards.firstMatch }

    private func openTrip() {
        row("Поездка").tap()
        XCTAssert(paragraph("Дорога").waitForExistence(timeout: 5), "the note is open")
    }

    func testATouchPicksAndTheNextOneWrites() {
        openTrip()
        let first = paragraph("Едем вчетвером."), other = paragraph("Проверить до пятницы.")
        let y = other.frame.minY
        XCTAssertFalse(first.isSelected)
        first.tap()
        wait("the block is picked") { first.isSelected }
        XCTAssertFalse(keyboard.exists, "nothing is being written")
        other.tap()
        wait("another one is") { other.isSelected && !first.isSelected }
        XCTAssertFalse(keyboard.exists)
        XCTAssertEqual(other.frame.minY, y, accuracy: 0.5, "the text stays where it is")
        other.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)).tap()
        XCTAssert(keyboard.waitForExistence(timeout: 5))
        app.typeText(" Точно.")
        wait("it's in the file, and nothing else changed", 8) { self.trip == Self.trip.replacingOccurrences(of: "пятницы.", with: "пятницы. Точно.") }
        app.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 7))
        wait("and deleted from its end again", 8) { self.trip == Self.trip }
    }

    func testTheButtonGoesFromModeToMode() {
        openTrip()
        paragraph("Едем вчетвером.").tap()
        let write = app.buttons["Править"].firstMatch, pick = app.buttons["Выделить блок"].firstMatch
        XCTAssert(write.waitForExistence(timeout: 4), "the way to writing")
        write.tap()
        XCTAssert(keyboard.waitForExistence(timeout: 5))
        XCTAssert(pick.waitForExistence(timeout: 4), "and the way back")
        pick.tap()
        wait("the keyboard goes") { !self.keyboard.exists }
        wait("the block is picked") { self.paragraph("Едем вчетвером.").isSelected }
        XCTAssertEqual(trip, Self.trip)
    }

    func testANoteIsComeToNavigating() {
        openTrip()
        write(in: paragraph("Едем вчетвером."))
        XCTAssert(keyboard.waitForExistence(timeout: 5))
        app.navigationBars.buttons.firstMatch.tap()
        openTrip()
        XCTAssertFalse(keyboard.exists)
        let p = paragraph("Едем вчетвером.")
        XCTAssertFalse(p.isSelected, "nothing looks picked")
        p.tap()
        wait("the first touch picks it") { p.isSelected }
        XCTAssertFalse(keyboard.exists)
    }

    /// The box is small; a finger beside it means it all the same.
    func testATaskIsTickedBesideItsBox() throws {
        let file = folder.appending(path: "Дела.md")
        let text = "Купить:\n\n- [ ] Хлеб\n- [ ] Молоко\n\nИ ещё:\n\n- [ ] Позвонить\n\nВсё.\n"
        try text.write(to: file, atomically: true, encoding: .utf8)
        app.terminate()
        app.launch()
        row("Дела").tap()
        let bread = paragraph("Хлеб"), milk = paragraph("Молоко"), call = paragraph("Позвонить")
        XCTAssert(call.waitForExistence(timeout: 5), "the note is open")
        func tap(_ e: XCUIElement, _ x: CGFloat, _ y: CGFloat) { e.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: x, dy: e.frame.height / 2 + y)).tap() }
        func wait(_ what: String, _ done: [String]) {
            let want = done.reduce(text) { $0.replacingOccurrences(of: "- [ ] \($1)", with: "- [x] \($1)") }
            self.wait(what, 8) { (try? String(contentsOf: file, encoding: .utf8)) == want }
        }
        tap(call, -9, 0)
        wait("to the left of it", ["Позвонить"])
        tap(call, 10, 19)
        wait("under it", [])
        tap(call, 10, -19)
        wait("over it", ["Позвонить"])
        // Of two the nearer one.
        tap(bread, 10, 9)
        wait("the upper one", ["Позвонить", "Хлеб"])
        tap(milk, 10, -9)
        wait("the lower one", ["Позвонить", "Хлеб", "Молоко"])
        XCTAssertFalse(keyboard.exists, "nothing is being written")
    }
}
