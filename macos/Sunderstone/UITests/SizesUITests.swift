// Linked sizes with real touches: the switch in the settings, and a list that
// follows the size of the text.

import XCTest

@MainActor final class SizesUITests: FilesCase {
    private var size: XCUIElement { app.steppers.matching(NSPredicate(format: "label BEGINSWITH %@", "Размер")).firstMatch }

    /// From the list to the settings of the look, down to the sizes.
    private func openLook() {
        if !app.buttons["Настройки"].firstMatch.exists { app.navigationBars.buttons.firstMatch.tap() }
        let gear = app.buttons["Настройки"].firstMatch
        XCTAssert(gear.waitForExistence(timeout: 5))
        gear.tap()
        let look = app.staticTexts["Вид"].firstMatch
        XCTAssert(look.waitForExistence(timeout: 5))
        look.tap()
        XCTAssert(app.navigationBars["Вид"].waitForExistence(timeout: 5) || app.staticTexts["Язык"].exists)
        for _ in 0..<8 where !size.exists || !size.isHittable || size.frame.maxY > app.frame.maxY - 120 { app.swipeUp(velocity: .slow) }
        XCTAssert(size.exists, "the size of the text")
    }

    private func leave() {
        app.navigationBars["Вид"].buttons.firstMatch.tap()
        let done = app.buttons["Готово"].firstMatch
        XCTAssert(done.waitForExistence(timeout: 5))
        done.tap()
        let all = app.cells.containing(NSPredicate(format: "label BEGINSWITH %@", "Все заметки")).firstMatch
        if all.waitForExistence(timeout: 3) { all.tap() }
    }

    func testTheListFollowsTheTextWhenLinked() {
        let usual = row("Поездка").frame.height
        openLook()
        let more = size.buttons.element(boundBy: 1), link = app.switches["Связать размеры"].firstMatch
        for _ in 0..<6 { more.tap() }
        leave()
        XCTAssertEqual(row("Поездка").frame.height, usual, accuracy: 0.5, "alone, the text leaves the list as it is")
        openLook()
        XCTAssert(link.exists, "the switch is by the size")
        XCTAssertEqual(link.value as? String, "0")
        let place = link.frame.midY
        link.switches.firstMatch.exists ? link.switches.firstMatch.tap() : link.tap()
        wait("it's on") { link.exists && link.value as? String == "1" }
        XCTAssertEqual(link.frame.midY, place, accuracy: 3, "and still under the finger")
        let button = more.frame
        for _ in 0..<4 { more.tap() }
        XCTAssertEqual(more.frame.midY, button.midY, accuracy: 3, "so is the button of the size")
        let picture = XCTAttachment(screenshot: app.screenshot())
        picture.lifetime = .keepAlways
        add(picture)
        leave()
        let linked = row("Поездка").frame.height
        XCTAssertEqual(linked, usual * 21 / 16, accuracy: 1, "the list is as much larger as the text")
        row("Поездка").tap()
        XCTAssert(paragraph("Дорога").waitForExistence(timeout: 5), "and a note opens from it")
    }
}
