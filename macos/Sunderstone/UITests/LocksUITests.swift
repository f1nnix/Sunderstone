// Private notes, with real touches: the window that asks how, the field and
// the finger in place of the text, the menus of the note and of its row. The
// finger of a test run is always the right one.

import XCTest

@MainActor class LocksCase: FilesCase {
    var trip: URL { folder.appending(path: "Поездка.md") }
    var onDisk: String { (try? String(contentsOf: trip, encoding: .utf8)) ?? "" }
    var isAge: Bool { onDisk.contains("-----BEGIN AGE ENCRYPTED FILE-----") }
    var text: XCUIElement { paragraph("Едем вчетвером.") }
    var finger: XCUIElement { app.buttons["Отпереть"].firstMatch }

    func openTrip() {
        row("Поездка").tap()
        XCTAssert(text.waitForExistence(timeout: 5), "the note is open")
    }

    /// From the note's own menu.
    func choose(_ item: String) {
        app.navigationBars.buttons.element(boundBy: app.navigationBars.buttons.count - 1).tap()
        let b = app.buttons[item].firstMatch
        XCTAssert(b.waitForExistence(timeout: 5), item)
        b.tap()
    }

    func type(_ s: String, in field: String) {
        let f = app.secureTextFields[field].firstMatch
        XCTAssert(f.waitForExistence(timeout: 5), field)
        f.tap()
        f.typeText(s)
    }

    func back() { app.navigationBars.buttons.firstMatch.tap() }

    /// With the finger, the code of the folder shown first.
    func protect() {
        XCTAssert(app.staticTexts["Защитить «Поездка»"].waitForExistence(timeout: 5), "the window asks how")
        app.buttons["Защитить"].firstMatch.tap()
        XCTAssert(app.staticTexts["Код восстановления"].waitForExistence(timeout: 5), "the code is shown first")
        XCTAssertFalse(isAge)
        app.buttons["Код сохранён, защитить"].tap()
        wait("the file is encrypted", 8) { self.isAge && !self.onDisk.contains("вчетвером") }
        wait("the window goes") { !self.app.staticTexts["Код восстановления"].exists }
    }
}

@MainActor final class LocksUITests: LocksCase {
    func testPassword() {
        openTrip()
        choose("Защитить…")
        app.buttons["Свой пароль"].tap()
        type("слон и кит", in: "Пароль")
        type("слон и кит", in: "Ещё раз")
        app.buttons["Защитить"].firstMatch.tap()
        wait("the file is encrypted", 12) { self.isAge && !self.onDisk.contains("вчетвером") }
        XCTAssert(app.secureTextFields["Пароль"].waitForExistence(timeout: 5), "a field is in place of the text")
        XCTAssertFalse(text.exists)
        type("не тот\n", in: "Пароль")
        XCTAssert(app.staticTexts["Пароль не подошёл"].waitForExistence(timeout: 12), "a wrong one")
        XCTAssertFalse(text.exists)
        type("слон и кит\n", in: "Пароль")
        XCTAssert(text.waitForExistence(timeout: 12), "the text is there")

        // Written in, and locked again.
        write(in: text, at: 0.9)
        app.typeText(" Нет, впятером.")
        choose("Запереть")
        XCTAssert(app.secureTextFields["Пароль"].waitForExistence(timeout: 12), "it's locked again")
        XCTAssert(isAge && !onDisk.contains("впятером"))
        type("слон и кит\n", in: "Пароль")
        let now = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'впятером'")).firstMatch
        XCTAssert(now.waitForExistence(timeout: 12), "what was written is there")
        choose("Снять защиту")
        wait("an ordinary file again", 8) { self.onDisk.contains("впятером") && !self.isAge }
    }

    func testFinger() {
        openTrip()
        choose("Защитить…")
        protect()
        XCTAssert(finger.waitForExistence(timeout: 5), "the finger is in place of the text")
        XCTAssertFalse(text.exists)
        finger.tap()
        XCTAssert(text.waitForExistence(timeout: 5), "the text is there")

        // Away for a moment and back: it stays open.
        XCUIDevice.shared.press(.home)
        app.activate()
        XCTAssert(text.waitForExistence(timeout: 5))
        back()
        XCTAssert(row("Поездка").label.contains("Отперта"))
        row("Поездка").tap()
        choose("Запереть")
        XCTAssert(finger.waitForExistence(timeout: 5))
        back()
        wait("the row says so") { self.row("Поездка").label.contains("Заперта") }
    }
}

/// The system animates a row's menu all the time it's open, and a test waits
/// a minute for that at each step: one menu, by itself.
@MainActor final class LocksMenuUITests: LocksCase {
    func testRowMenu() {
        row("Поездка").press(forDuration: 0.8)
        let item = app.buttons["Защитить…"].firstMatch
        XCTAssert(item.waitForExistence(timeout: 5), "the menu has it")
        item.tap()
        protect()
        wait("the row says so") { self.row("Поездка").label.contains("Заперта") }
    }
}
