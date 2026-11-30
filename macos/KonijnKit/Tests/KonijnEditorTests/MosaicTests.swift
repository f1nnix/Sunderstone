import Foundation
import Testing
@testable import KonijnEditor
import KonijnMarkdown

// Galleries: the parse (`![](a, b)`) and the mosaic (justified rows).

@Test func aGalleryLineParsesWithItsPaths() {
    let d = Markdown.parse("![](a.png, <b, c.png>)\n![](one.png)")
    #expect(d.lines[0].kind == .gallery(targets: ["a.png", "b, c.png"]))
    if case .embed = d.lines[1].kind {} else { Issue.record("one path is an image: \(d.lines[1].kind)") }
}

@Test func mosaicRowsFillTheWidthAndKeepAspects() {
    let width: CGFloat = 600
    let aspects: [CGFloat] = [1.5, 1, 0.75, 1.5, 1.5, 1]
    let frames = Mosaic.layout(aspects: aspects, width: width, gap: 4, target: 200)
    #expect(frames.count == aspects.count)
    for (f, a) in zip(frames, aspects) {
        #expect(abs(f.width / f.height - a) < 0.001, "aspect kept")
    }
    // Every row but the last ends at the column's edge.
    let rows = Dictionary(grouping: frames, by: { $0.minY })
    let lastY = rows.keys.max()!
    for (y, row) in rows where y != lastY {
        #expect(abs(row.map(\.maxX).max()! - width) < 0.5, "row at \(y) fills the width")
        #expect(row.allSatisfy { $0.height <= 200 + 0.001 })
    }
    #expect(rows[lastY]!.allSatisfy { $0.height <= 200 + 0.001 }, "the last row isn't stretched")
}

@Test func oneImageTakesTheWidthUpToTheTarget() {
    let wide = Mosaic.layout(aspects: [3], width: 600, target: 200)
    #expect(abs(wide[0].width - 600) < 0.5 && abs(wide[0].height - 200) < 0.5)
    let tall = Mosaic.layout(aspects: [0.5], width: 600, target: 200)
    #expect(abs(tall[0].height - 200) < 0.5 && abs(tall[0].width - 100) < 0.5, "a tall one stays at the target height")
    #expect(Mosaic.layout(aspects: [], width: 600).isEmpty)
}
