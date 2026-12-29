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
}
