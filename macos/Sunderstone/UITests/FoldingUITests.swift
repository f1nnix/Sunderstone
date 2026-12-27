// Folding with real touches: the arrows, a callout's title, the menus and the
// setting.

import XCTest

@MainActor final class FoldingUITests: FilesCase {
    private var trip: String { (try? String(contentsOf: folder.appending(path: "Поездка.md"), encoding: .utf8)) ?? "" }
    private var callout: XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label BEGINSWITH 'Совет'")).firstMatch }

    private func openTrip() {
        row("Поездка").tap()
        XCTAssert(paragraph("Дорога").waitForExistence(timeout: 5), "the note is open")
    }

    /// The arrow is in the margin, on the left of the text.
    private func tapArrow(_ s: String) { paragraph(s).coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: -6, dy: 16)).tap() }

    private func wait(_ s: String, seen: Bool) { wait("«\(s)» is \(seen ? "seen" : "folded away")", 3) { self.paragraph(s).exists == seen } }

    private func choose(_ titles: String...) {
        for t in titles {
            let b = app.buttons[t].firstMatch
            XCTAssert(b.waitForExistence(timeout: 3), "\(t) is in the menu")
            b.tap()
        }
    }

    func testArrowsFoldHeadingsAndItems() {
        openTrip()
        let y = paragraph("Вещи").frame.minY, below = paragraph("Дорога").frame.minY
        tapArrow("Штаны")
        wait("Тёплые", seen: false)
        XCTAssert(paragraph("Шапка").exists)
        tapArrow("Вещи")
        wait("Проверить до пятницы.", seen: false)
        XCTAssertEqual(paragraph("Вещи").frame.minY, y, accuracy: 0.5, "the heading stays where it is")
        wait("the rest comes up") { self.paragraph("Дорога").frame.minY < below - 100 }
        XCTAssertEqual(paragraph("Вещи").value as? String, "свёрнуто")
        XCTAssertFalse(app.keyboards.firstMatch.exists, "nothing is being written")
        tapArrow("Вещи")
        wait("Проверить до пятницы.", seen: true)
        XCTAssertFalse(paragraph("Тёплые").exists, "the item is still folded")
        XCTAssertEqual(trip, Self.trip)
    }

    func testArrowsWorkWhileWriting() {
        openTrip()
        write(in: paragraph("Дорога"))
        XCTAssert(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText("!")
        // The text view is there now, with the arrow beside it.
        let text = app.textViews.matching(NSPredicate(format: "value BEGINSWITH 'Дорога'")).firstMatch
        text.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: -6, dy: 14)).tap()
        wait("the callout is folded away") { !self.callout.exists }
        app.typeText("!")
        wait("and writing goes on") { self.trip == Self.trip.replacingOccurrences(of: "Дорога", with: "Дорога!!") }
    }

    func testCalloutFoldsByItsTitle() {
        openTrip()
        let height = callout.frame.height
        callout.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 60, dy: 22)).tap()
        wait("only the title is left") { self.callout.label == "Совет" && self.callout.frame.height < height - 15 }
        callout.tap()
        wait("and all of it again") { abs(self.callout.frame.height - height) < 1 }
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        XCTAssertEqual(trip, Self.trip)
    }

    func testMenuFoldsAllAndItIsKept() {
        openTrip()
        choose("Действия с заметкой", "Сворачивание", "Свернуть всё")
        wait("Проверить до пятницы.", seen: false)
        wait("Озеро, потом перевал.", seen: false)
        XCTAssert(paragraph("Вещи").exists && paragraph("Дорога").exists && paragraph("Маршрут").exists)
        // Another start of the app: the note is as it was left.
        XCUIDevice.shared.press(.home)
        wait("the app is left") { self.app.state != .runningForeground }
        app.terminate()
        app.launch()
        if !paragraph("Маршрут").waitForExistence(timeout: 4) { openTrip() }
        wait("Проверить до пятницы.", seen: false)
        choose("Действия с заметкой", "Сворачивание", "Развернуть всё")
        wait("Проверить до пятницы.", seen: true)
        wait("Озеро, потом перевал.", seen: true)
    }

    func testBlockMenuFoldsItsLevel() {
        openTrip()
        paragraph("Маршрут").tap()
        choose("Действия с блоком", "Свернуть этот уровень")
        wait("Озеро, потом перевал.", seen: false)
        wait("Проверить до пятницы.", seen: false)
        wait("the callout too") { !self.callout.exists }
    }

    func testNotesOpenFolded() {
        app.navigationBars.buttons.firstMatch.tap()
        choose("Настройки")
        let page = app.collectionViews.buttons["Заметки"].firstMatch
        XCTAssert(page.waitForExistence(timeout: 4))
        page.tap()
        let toggle = app.switches["Открывать заметки свёрнутыми"].firstMatch
        XCTAssert(toggle.waitForExistence(timeout: 4), "the setting")
        toggle.switches.firstMatch.exists ? toggle.switches.firstMatch.tap() : toggle.tap()
        wait("it is on") { toggle.value as? String == "1" }
        app.terminate()
        app.launch()
        openTrip()
        wait("Проверить до пятницы.", seen: false)
        tapArrow("Вещи")
        wait("Проверить до пятницы.", seen: true)
    }
}
