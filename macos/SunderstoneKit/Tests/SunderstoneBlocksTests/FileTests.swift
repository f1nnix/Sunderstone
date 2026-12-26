import CoreGraphics
import Foundation
import Testing

@testable import SunderstoneBlocks

@Suite struct FileTests {
    private func embed(_ line: String) -> FileReference? {
        guard case .embed(let r)? = BlockReader.read(line).blocks.first?.type else { return nil }
        return r
    }

    @Test func kinds() {
        for (path, kind) in [
            ("a/b.PDF", .pdf), ("b.mp4", .video), ("b.MOV", .video), ("b.ogg", .audio), ("b.m4a", .audio), ("b.csv", .table), ("b.canvas", .canvas), ("b.base", .base), ("b.svg", .image),
            ("b.txt", .text(language: "")), ("b.py", .text(language: "py")), ("b.yml", .text(language: "yaml")), ("Makefile", .text(language: "make")),
            ("b.zip", .other), ("b.docx", .other), ("b.webm", .other), ("b.mkv", .other), ("b.7z", .other),
            ("Заметка", .note), ("папка/Заметка.md", .note), ("Mr. Smith", .note), ("v1.5 план", .note), ("Глава 2.1", .note), ("https://a.b/c.pdf", .web),
        ] as [(String, FileKind)] {
            #expect(FileKind(path) == kind, "\(path)")
        }
        #expect(FileKind("a.pdf").isShown && !FileKind("a.zip").isShown && !FileKind("a").isShown)
    }

    @Test func linksOfFiles() {
        let r = embed("![[Папка/Отчёт 1.pdf#page=3&height=400]]")
        #expect(r?.path == "Папка/Отчёт 1.pdf" && r?.name == "Отчёт 1.pdf" && r?.kind == .pdf)
        #expect(r?.page == 3 && r?.shownHeight == 400 && r?.width == nil)
        #expect(embed("![[a.pdf|500x300]]").map { [$0.width, $0.shownHeight] } == [500, 300])
        #expect(embed("![[a.pdf#height=200|500x300]]")?.shownHeight == 200)
        #expect(embed("![[a.pdf#page=0]]")?.page == nil && embed("![[a.pdf#page=x]]")?.page == nil && embed("![[a.pdf]]")?.page == nil)
        #expect(embed("![[a.mp3#t=90]]")?.start == 90 && embed("![[a.mp3#t=1:30,2:00]]")?.start == 90 && embed("![[a.mp3#t=1:00:01]]")?.start == 3601)
        #expect(embed("![[Рецепты.base#Мои рецепты]]")?.view == "Мои рецепты")
        #expect(embed("![](a%20b.pdf#page=2)")?.page == 2)
    }

    @Test func anotherPageInTheLink() {
        for (line, key, value, new) in [
            ("![[a.pdf]]", "page", "3", "![[a.pdf#page=3]]"),
            ("![[a.pdf#page=3]]", "page", "4", "![[a.pdf#page=4]]"),
            ("![[a.pdf#page=3&height=9|50]]  ", "page", nil, "![[a.pdf#height=9|50]]  "),
            ("![[a.pdf#page=3]]", "page", nil, "![[a.pdf]]"),
            ("![[a.pdf#page=3|300]]", "height", "500", "![[a.pdf#page=3&height=500|300]]"),
            ("![x](a%20b.pdf)", "height", "500", "![x](a%20b.pdf#height=500)"),
            ("![x](<a b.pdf#page=2>)", "page", "5", "![x](<a b.pdf#page=5>)"),
            ("  ![x](a.pdf \"имя\")", "page", "5", "  ![x](a.pdf#page=5 \"имя\")"),
        ] as [(String, String, String?, String)] {
            #expect(FileReference.changing(line, key, to: value) == new, "\(line)")
        }
        #expect(FileReference.changing("просто текст", "page", to: "1") == nil)
    }

    /// One line changes, and undo brings the very same bytes back.
    @Test func aPageInTheNote() throws {
        let text = "Начало  \n\n\n![[a.pdf]]\t\n* пункт\n"
        let d = BlockDocument(text: text)
        let i = try #require(d.blocks.firstIndex { if case .embed = $0.type { true } else { false } })
        let id = d.blocks[i].id
        #expect(d.setFile(i, "page", to: 7, place: nil) != nil)
        #expect(d.text == "Начало  \n\n\n![[a.pdf#page=7]]\t\n* пункт\n", "\(d.text)")
        #expect(d.blocks[i].id == id)
        guard case .embed(let r) = d.blocks[i].type else { return #expect(Bool(false)) }
        #expect(r.page == 7)
        #expect(d.setFile(i, "page", to: 7, place: nil) == nil)
        _ = d.undo()
        #expect(d.text == text)
    }

    @Test func csv() {
        #expect(DelimitedText("a,b\n1,\"x, \"\"y\"\"\nz\"\n").rows == [["a", "b"], ["1", "x, \"y\"\nz"]])
        #expect(DelimitedText("\u{FEFF}a;b;c\r\n1,5;2;\r\n\r\n3;;4").rows == [["a", "b", "c"], ["1,5", "2", ""], ["3", "", "4"]])
        #expect(DelimitedText("a\tb\n1\t2").rows == [["a", "b"], ["1", "2"]])
        #expect(DelimitedText("один\nдва\n").rows == [["один"], ["два"]])
        #expect(DelimitedText("").rows.isEmpty)
        let cut = DelimitedText("a\nb\nc\n", limit: 2), whole = DelimitedText("a\nb\n", limit: 2)
        #expect(cut.rows.count == 2 && cut.isCut && !whole.isCut)
        #expect(DelimitedText("\"не закрыта\n1,2").rows.count == 1)
    }

    @Test func canvas() throws {
        let c = try #require(CanvasFile(Data(##"{"nodes":[{"id":"a","type":"text","x":0,"y":0,"width":100,"height":50,"text":"Т","color":"2"},{"id":"g","type":"group","x":-20,"y":-20,"width":400,"height":200,"label":"Г","color":"#ff8800"},{"id":"f","type":"file","x":200,"y":10,"width":100,"height":50,"file":"a.png"},{"id":"bad","type":"text","x":0},{"id":"new","type":"нечто","x":0,"y":0,"width":1,"height":1}],"edges":[{"id":"1","fromNode":"a","fromSide":"right","toNode":"f","toSide":"left","label":"к"},{"id":"2","fromNode":"a","toNode":"нет"}]}"##.utf8)))
        #expect(c.nodes.map(\.id) == ["g", "a", "f"])
        #expect(c.nodes[0].color == .rgb(0xFF8800) && c.nodes[1].color == .preset(2))
        #expect(c.edges.count == 1 && c.edges[0].from == 1 && c.edges[0].to == 2 && c.edges[0].endsWithArrow && !c.edges[0].startsWithArrow)
        #expect(c.bounds == CGRect(x: -20, y: -20, width: 400, height: 200))
        #expect(CanvasFile(Data())?.nodes.isEmpty == true)
        #expect(CanvasFile(Data("не JSON".utf8)) == nil)
    }

    @Test func headerOfAFilm() {
        func box(_ kind: String, _ body: [UInt8]) -> [UInt8] { be(UInt32(body.count + 8)) + Array(kind.utf8) + body }
        func be(_ n: UInt32) -> [UInt8] { [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: n >> $0) } }
        let one = be(0x10000), zero = be(0)
        func track(_ kind: String, _ w: UInt32, _ h: UInt32, turned: Bool) -> [UInt8] {
            let matrix = turned ? zero + one + zero + be(0xFFFF_0000) + zero + zero + zero + zero + be(0x4000_0000) : one + zero + zero + zero + one + zero + zero + zero + be(0x4000_0000)
            return box("trak", box("tkhd", [UInt8](repeating: 0, count: 40) + matrix + be(w << 16) + be(h << 16)) + box("mdia", box("hdlr", [UInt8](repeating: 0, count: 8) + Array(kind.utf8) + [UInt8](repeating: 0, count: 12))))
        }
        let mvhd = box("mvhd", [UInt8](repeating: 0, count: 12) + be(600) + be(1500) + [UInt8](repeating: 0, count: 80))
        let film = MovieHeader(moov: mvhd + track("soun", 0, 0, turned: false) + track("vide", 1920, 1080, turned: false))
        #expect(film.width == 1920 && film.height == 1080 && film.seconds == 2.5)
        #expect(MovieHeader(moov: mvhd + track("soun", 0, 0, turned: false)).width == nil)
        let phone = MovieHeader(moov: mvhd + track("vide", 1920, 1080, turned: true))
        #expect(phone.width == 1080 && phone.height == 1920)
        // Half a header isn't a crash.
        let all = mvhd + track("vide", 1920, 1080, turned: false)
        for n in stride(from: 0, to: all.count, by: 7) { _ = MovieHeader(moov: Array(all.prefix(n))) }
    }
}
