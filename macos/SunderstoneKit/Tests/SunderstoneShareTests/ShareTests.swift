import Foundation
import Testing
@testable import SunderstoneShare

@Suite struct ShareTests {
    private let dir: URL
    private var notes: URL { dir.appending(path: "notes") }
    private var delivery: ShareDelivery { ShareDelivery(folder: notes, untitled: "Без названия") }

    init() throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "share-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir.appending(path: "notes"), withIntermediateDirectories: true)
    }

    private func file(_ name: String, _ text: String) throws -> URL {
        let u = dir.appending(path: UUID().uuidString + "/" + name)
        try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: u)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000_000)], ofItemAtPath: u.path(percentEncoded: false))
        return u
    }
    private var names: [String] { ((try? FileManager.default.contentsOfDirectory(atPath: notes.path(percentEncoded: false))) ?? []).sorted() }
    private func text(_ name: String) -> String? { try? String(contentsOf: notes.appending(path: name), encoding: .utf8) }

    @Test func aParcelWaitsUntilItIsTaken() throws {
        let box = ShareBox(folder: dir.appending(path: "box"))
        #expect(box.waiting().isEmpty)
        var p = try box.pack()
        try p.add(file: file("Смета.pdf", "1"))
        try p.add(file: file("Смета.pdf", "2"))
        try p.add(data: Data("3".utf8), named: "a/b.png")
        p.add(.text("слова"))
        p.add(.link(URL(string: "https://example.com/a")!, title: "Пример"))
        #expect(box.waiting().isEmpty, "not sent yet")
        try box.send(p)
        let got = try #require(box.waiting().first)
        #expect(got.parts == p.parts && box.waiting().count == 1)
        let r = delivery.deliver(got.parts, from: got.folder)
        #expect(r.failed.isEmpty && r.made.map(\.lastPathComponent) == ["Смета.pdf", "Смета 1.pdf", "a-b.png", "Пример.md"])
        #expect(text("Смета.pdf") == "1" && text("Смета 1.pdf") == "2")
        #expect(text("Пример.md") == "слова\n\n[Пример](https://example.com/a)\n")
        var dropped = try box.pack()
        dropped.add(.text("x"))
        box.drop(dropped)
        #expect(box.waiting().count == 1)
    }

    @Test func filesKeepTheirKindAndNothingIsReplaced() throws {
        #expect(delivery.deliver(try file("Мысли.markdown", "# Раз\n")).made.map(\.lastPathComponent) == ["Мысли.md"])
        #expect(delivery.deliver(try file("Список.txt", "a\nb")).made.map(\.lastPathComponent) == ["Список.txt"])
        // Again: it is there already. Another one of the name: beside it.
        let again = delivery.deliver(try file("Мысли.md", "# Раз\n"))
        #expect(again.made.map(\.lastPathComponent) == ["Мысли.md"] && !again.isNew)
        let other = delivery.deliver(try file("Мысли.md", "# Два\n"))
        #expect(other.made.map(\.lastPathComponent) == ["Мысли 1.md"] && other.isNew)
        #expect(names == ["Мысли 1.md", "Мысли.md", "Список.txt"] && text("Мысли.md") == "# Раз\n")
        let when = try FileManager.default.attributesOfItem(atPath: notes.appending(path: "Список.txt").path(percentEncoded: false))[.modificationDate] as? Date
        #expect(try #require(when).timeIntervalSinceNow > -60, "it came now")
        #expect(delivery.deliver(dir.appending(path: "нет.pdf")).failed == ["нет.pdf"])
    }

    @Test func textsAndLinksAreANote() throws {
        func note(_ p: SharedPart...) -> [String?] { ShareNames.note(of: p).map { [$0.name, $0.text] } ?? [] }
        let u = URL(string: "https://example.com/wiki/A_(b)?q=1")!
        #expect(note(.text("## **Купить** [молоко]\nи хлеб")) == ["Купить молоко", "## **Купить** [молоко]\nи хлеб\n"])
        #expect(note(.text("- [ ] дело\n")) == ["дело", "- [ ] дело\n"])
        #expect(note(.link(u, title: "Кот | Сайт [1]")) == ["Кот - Сайт 1", "[Кот | Сайт \\[1\\]](https://example.com/wiki/A_%28b%29?q=1)\n"])
        #expect(note(.link(u, title: nil), .text(u.absoluteString)) == ["example.com", "<\(u.absoluteString)>\n"])
        #expect(note(.text(" \n ")) == [] && note(.file("a")) == [])
        #expect(note(.text("---")) == [nil, "---\n"])
        let long = String(repeating: "слово ", count: 40)
        #expect(ShareNames.short(long)?.count == 59)
        #expect(delivery.deliver([.text("—")], from: dir).made.map(\.lastPathComponent) == ["Без названия.md"])
    }

    @Test func namesAreOnesAFolderCanHave() {
        #expect(ShareNames.file(".скрытый.txt") == "скрытый.txt")
        #expect(ShareNames.file("a/b:c.pdf") == "a-b-c.pdf")
        #expect(ShareNames.file(" .. ") == nil)
        #expect((ShareNames.file(String(repeating: "ж", count: 300) + ".md") ?? "").utf8.count <= 240)
    }
}
