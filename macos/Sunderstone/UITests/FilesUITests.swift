// Files inside notes, with real touches: scrolling, buttons, menus, the
// share sheet. Run in the simulator; the notes and files are made up here.
// Four classes, so that simulators can share the work.

import XCTest

/// A folder with a note, and the steps of a person with a phone.
@MainActor class FilesCase: XCTestCase {
    var app: XCUIApplication!
    var folder: URL!
    var note: URL { folder.appending(path: "Блины.md") }

    static let text = """
        Книга, по которой пекла бабушка.

        ![[Книга.pdf]]

        Абзац под книгой.

        ![[Расходы.csv]]

        ![[печь.py]]

        ![[Плёнка.mp4]]

        ![[Голос.m4a]]

        ![[План.canvas]]

        ![[Архив.zip]]

        Последний абзац.

        """

    /// For FoldingUITests.swift.
    static let trip = """
        Едем вчетвером.

        ## Вещи

        Проверить до пятницы.

        - Куртка
        - Штаны
        \t- Тёплые
        - Шапка

        ## Дорога

        > [!tip] Совет
        > Билеты дешевле заранее.

        ## Маршрут

        Озеро, потом перевал.

        """

    override func setUp() async throws {
        continueAfterFailure = false
        folder = FileManager.default.temporaryDirectory.appending(path: "ui-\(UUID().uuidString)/Заметки")
        let support = folder.deletingLastPathComponent().appending(path: "support")
        for d in [folder!, support] { try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true) }
        SampleFiles.pdf(folder.appending(path: "Книга.pdf"), pages: 6, "Книга")
        SampleFiles.sound(folder.appending(path: "Голос.m4a"), seconds: 20)
        await SampleFiles.film(folder.appending(path: "Плёнка.mp4"))
        for (name, text) in [
            ("Расходы.csv", "Дата;Сколько;Кто;Где;Зачем именно столько;Ещё один столбец\n" + (1...200).map { "\($0 % 28 + 1).11.2026;\($0),50;Аня;Рынок;Для блинов;Да\n" }.joined()),
            ("печь.py", (1...80).map { "x\($0) = \($0)  # строка\n" }.joined()), ("План.canvas", SampleFiles.canvas), ("Блин.svg", SampleFiles.svg), ("Архив.zip", "PK"), ("Блины.md", Self.text), ("Поездка.md", Self.trip),
        ] { try text.write(to: folder.appending(path: name), atomically: true, encoding: .utf8) }
        // In no note, so the list has them.
        for (name, copy) in [("Книга.pdf", "Отчёт.pdf"), ("Расходы.csv", "Цены.csv"), ("Плёнка.mp4", "Отпуск.mp4"), ("План.canvas", "Схема.canvas"), ("печь.py", "сумма.py")] { try FileManager.default.copyItem(at: folder.appending(path: name), to: folder.appending(path: copy)) }
        app = XCUIApplication()
        app.launchEnvironment = ["SUNDERSTONE_VAULT": folder.path(percentEncoded: false), "SUNDERSTONE_SUPPORT": support.path(percentEncoded: false), "SUNDERSTONE_LANGUAGE": "ru"]
        app.launch()
    }

    override func tearDown() async throws {
        app.terminate()
        try? FileManager.default.removeItem(at: folder.deletingLastPathComponent())
    }

    // MARK: Steps

    func openNote() {
        row("Блины").tap()
        XCTAssert(file("Книга.pdf").waitForExistence(timeout: 5), "the note is open and its PDF is in it")
    }

    func row(_ name: String) -> XCUIElement {
        let r = app.cells.containing(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssert(r.waitForExistence(timeout: 8), "\(name) is in the list")
        return r
    }

    func file(_ name: String) -> XCUIElement { app.otherElements[name].firstMatch }
    func button(_ title: String, of name: String) -> XCUIElement { file(name).buttons[title].firstMatch }
    func paragraph(_ s: String) -> XCUIElement { app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", s)).firstMatch }
    var page: String { button("Перейти к странице…", of: "Книга.pdf").value as? String ?? "" }

    /// The first touch picks a block, the second one writes in it.
    func write(in e: XCUIElement, at x: CGFloat = 0.5) {
        let there = e.coordinate(withNormalizedOffset: CGVector(dx: x, dy: 0.5))
        there.tap()
        wait("the block is picked") { e.isSelected }
        there.tap()
    }

    func wait(_ what: String, _ seconds: TimeInterval = 5, _ test: @escaping () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if test() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.05))
        }
        XCTAssert(test(), what)
    }

    /// Slowly, without a throw: the finger lets go when it stands still.
    func drag(_ e: XCUIElement, from: CGFloat, to: CGFloat) {
        let a = e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: from)), b = e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: to))
        a.press(forDuration: 0.02, thenDragTo: b, withVelocity: .default, thenHoldForDuration: 0.15)
    }

    /// Scrolls the note by its margin, where nothing else takes the finger.
    func reveal(_ e: XCUIElement) {
        for _ in 0..<14 {
            if e.exists, e.frame.minY > 130, e.frame.maxY < app.frame.maxY - 40 || e.frame.height > 400 && e.frame.minY < 300 { return }
            let up = !e.exists || e.frame.minY > 130
            let from = app.coordinate(withNormalizedOffset: CGVector(dx: 0.012, dy: up ? 0.75 : 0.4))
            from.press(forDuration: 0.02, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.012, dy: up ? 0.45 : 0.7)), withVelocity: .default, thenHoldForDuration: 0.1)
        }
        XCTAssert(e.exists, "\(e) comes on the screen")
    }

    var saved: String { (try? String(contentsOf: note, encoding: .utf8)) ?? "" }
}

@MainActor final class PdfUITests: FilesCase {
    func testPdfScrollsInsideTheNote() {
        openNote()
        let pdf = file("Книга.pdf"), before = pdf.frame
        wait("the first page") { self.page == "1 / 6" }
        drag(pdf, from: 0.85, to: 0.15)
        drag(pdf, from: 0.85, to: 0.15)
        drag(pdf, from: 0.85, to: 0.15)
        wait("another page is read") { self.page != "1 / 6" }
        XCTAssertEqual(pdf.frame, before, "the note stays where it is")
        // And the note goes by its own text.
        drag(paragraph("Книга, по которой пекла бабушка."), from: 0.5, to: -4)
        XCTAssertLessThan(pdf.frame.minY, before.minY, "the note scrolls")
    }

    func testButtonsTurnPages() {
        openNote()
        let pdf = file("Книга.pdf"), before = pdf.frame
        for n in 2...4 {
            button("Следующая страница", of: "Книга.pdf").tap()
            wait("page \(n)") { self.page == "\(n) / 6" }
        }
        button("Предыдущая страница", of: "Книга.pdf").tap()
        wait("page 3") { self.page == "3 / 6" }
        XCTAssertEqual(pdf.frame, before, "the note stays where it is")
    }

    func testGoToPage() {
        openNote()
        button("Перейти к странице…", of: "Книга.pdf").tap()
        let field = app.alerts.textFields.firstMatch
        XCTAssert(field.waitForExistence(timeout: 3))
        field.typeText("5")
        app.alerts.buttons["Перейти"].tap()
        wait("page 5") { self.page == "5 / 6" }
    }

    func testPageIsWrittenIntoTheLink() {
        openNote()
        button("Следующая страница", of: "Книга.pdf").tap()
        wait("page 2") { self.page == "2 / 6" }
        button("Ещё", of: "Книга.pdf").tap()
        app.buttons["Начинать с этой страницы"].firstMatch.tap()
        wait("the link has the page, and the rest is as it was") { self.saved == Self.text.replacingOccurrences(of: "Книга.pdf", with: "Книга.pdf#page=2") }
    }

    func testShare() {
        openNote()
        button("Поделиться…", of: "Книга.pdf").tap()
        let sheet = app.otherElements["ActivityListView"].firstMatch
        XCTAssert(sheet.waitForExistence(timeout: 8), "the share sheet")
        XCTAssert(app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Книга'")).firstMatch.exists)
    }

    func testFindInPdf() {
        openNote()
        button("Ещё", of: "Книга.pdf").tap()
        app.buttons["Найти в файле"].firstMatch.tap()
        let field = app.searchFields.firstMatch
        XCTAssert(field.waitForExistence(timeout: 4), "the system's search bar")
        field.typeText("Книга 4")
        wait("it goes to what was found") { self.page == "4 / 6" }
    }
}

@MainActor final class PdfLookUITests: FilesCase {
    func testViewOptions() {
        openNote()
        for title in ["По одной странице", "По две страницы", "Страница целиком", "В цветах темы", "Страницы лентой", "По ширине"] {
            button("Ещё", of: "Книга.pdf").tap()
            let view = app.buttons["Вид"].firstMatch
            XCTAssert(view.waitForExistence(timeout: 3), "the menu opens")
            view.tap()
            let item = app.buttons[title].firstMatch
            XCTAssert(item.waitForExistence(timeout: 3), title)
            item.tap()
            wait("the menu closes") { !item.exists }
            XCTAssert(file("Книга.pdf").exists)
        }
        button("Следующая страница", of: "Книга.pdf").tap()
        wait("pages turn after all that") { self.page == "2 / 6" }
    }

    func testHeightIsDragged() {
        openNote()
        let pdf = file("Книга.pdf"), before = pdf.frame.height
        let edge = pdf.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1)).withOffset(CGVector(dx: 0, dy: -6))
        edge.press(forDuration: 0.05, thenDragTo: edge.withOffset(CGVector(dx: 0, dy: -120)), withVelocity: .slow, thenHoldForDuration: 0.1)
        wait("it is lower") { pdf.frame.height < before - 80 }
        wait("the height is in the link") { self.saved.contains("![[Книга.pdf#height=") }
        button("Ещё", of: "Книга.pdf").tap()
        app.buttons["Обычная высота"].firstMatch.tap()
        wait("and it goes back") { abs(pdf.frame.height - before) < 1 && self.saved == Self.text }
    }

    func testFullScreenAndBack() {
        openNote()
        button("Следующая страница", of: "Книга.pdf").tap()
        button("Открыть", of: "Книга.pdf").tap()
        XCTAssert(app.navigationBars["Книга.pdf"].waitForExistence(timeout: 4), "the file has a screen of its own")
        app.navigationBars.buttons.firstMatch.tap()
        XCTAssert(paragraph("Книга, по которой пекла бабушка.").waitForExistence(timeout: 4), "back in the note")
        wait("the page is where it was") { self.page == "2 / 6" }
    }

    func testWritingBesideAFile() {
        openNote()
        let p = paragraph("Абзац под книгой.")
        reveal(p)
        write(in: p, at: 0.95)
        app.typeText(" Дописано.")
        wait("it's in the file, and nothing else changed", 8) { self.saved == Self.text.replacingOccurrences(of: "под книгой.", with: "под книгой. Дописано.") }
    }
}

@MainActor final class OtherFilesUITests: FilesCase {
    func testTableAndProgramScroll() {
        openNote()
        for name in ["Расходы.csv", "печь.py"] {
            let f = file(name)
            reveal(f)
            let before = f.frame, picture = f.screenshot().pngRepresentation
            drag(f, from: 0.85, to: 0.2)
            wait("\(name) scrolls inside") { f.screenshot().pngRepresentation != picture }
            XCTAssertEqual(f.frame, before, "the note stays where it is")
        }
        XCTAssert((file("Расходы.csv").scrollViews.firstMatch.value as? String ?? "").contains("Рынок"), "the table's words are there for the screen reader")
    }

    func testSoundPlays() {
        openNote()
        let play = button("Слушать", of: "Голос.m4a")
        reveal(play)
        play.tap()
        let slider = file("Голос.m4a").sliders.firstMatch
        wait("the time goes on", 8) { slider.normalizedSliderPosition > 0.03 }
        button("Пауза", of: "Голос.m4a").tap()
        slider.adjust(toNormalizedSliderPosition: 0.7)
        wait("another place in it") { abs(slider.normalizedSliderPosition - 0.7) < 0.12 }
    }

    func testFilmPlays() {
        openNote()
        let play = button("Смотреть", of: "Плёнка.mp4")
        reveal(play)
        play.tap()
        wait("the player is there") { !play.exists }
        XCTAssert(file("Плёнка.mp4").exists)
    }

    func testCardOfAnArchive() {
        openNote()
        let card = file("Архив.zip")
        reveal(card)
        XCTAssert(button("Показать в «Файлах»", of: "Архив.zip").exists)
        card.staticTexts["Архив.zip"].firstMatch.tap()
        // Quick Look: the system says what it is.
        XCTAssert(app.navigationBars.matching(NSPredicate(format: "identifier CONTAINS 'Архив' OR label CONTAINS 'Архив'")).firstMatch.waitForExistence(timeout: 6) || app.buttons["Готово"].waitForExistence(timeout: 2), "the system shows it")
    }
}

@MainActor final class WholeNoteUITests: FilesCase {
    func testFilesOpenFromTheList() {
        for name in ["Отчёт", "Цены", "Отпуск", "Схема", "сумма"] {
            row(name).tap()
            let bar = app.navigationBars.matching(NSPredicate(format: "identifier BEGINSWITH %@", name + ".")).firstMatch
            XCTAssert(bar.waitForExistence(timeout: 4), "\(name) opens")
            bar.buttons.firstMatch.tap()
            wait("back in the list") { self.app.cells.count > 3 }
        }
    }

    /// The whole note up and down with throws, as a finger does.
    func testScrollingThroughAllFiles() {
        openNote()
        let edge = { (y: CGFloat) in self.app.coordinate(withNormalizedOffset: CGVector(dx: 0.012, dy: y)) }
        for _ in 0..<6 { edge(0.85).press(forDuration: 0.01, thenDragTo: edge(0.15), withVelocity: .fast, thenHoldForDuration: 0) }
        XCTAssert(paragraph("Последний абзац.").waitForExistence(timeout: 4))
        for _ in 0..<6 { edge(0.2).press(forDuration: 0.01, thenDragTo: edge(0.9), withVelocity: .fast, thenHoldForDuration: 0) }
        XCTAssert(file("Книга.pdf").waitForExistence(timeout: 4))
        wait("the PDF is alive again") { self.page == "1 / 6" }
        XCTAssertEqual(saved, Self.text, "looking changes nothing")
    }

    func testCanvasZooms() {
        openNote()
        let f = file("План.canvas")
        reveal(f)
        let picture = f.screenshot().pngRepresentation
        button("Крупнее", of: "План.canvas").tap()
        wait("it's larger") { f.screenshot().pngRepresentation != picture }
        f.pinch(withScale: 0.5, velocity: -1)
        XCTAssert(f.exists)
    }
}
