// Several pictures as one block: rows that fill the column, every picture
// whole and in its own proportions. A row takes pictures until they are no
// higher than the height it aims at; the last one isn't stretched past it.

public import Foundation

public enum Mosaic {
    /// Where the pictures are, from the top left. `ratios`: width to height.
    public static func frames(_ ratios: [CGFloat], width: CGFloat, gap: CGFloat = 4) -> [CGRect] {
        guard width > 0 else { return [] }
        let aim = min(max(width / 3, 120), 320)
        var frames: [CGRect] = [], row: [CGFloat] = [], y: CGFloat = 0
        /// The height at which the row is as wide as the column.
        func full() -> CGFloat { (width - gap * CGFloat(row.count - 1)) / row.reduce(0, +) }
        func place(_ height: CGFloat) {
            let h = max(1, height.rounded())
            var x: CGFloat = 0
            for r in row {
                let end = x + r * height
                frames.append(CGRect(x: x.rounded(), y: y, width: max(1, end.rounded() - x.rounded()), height: h))
                x = end + gap
            }
            y += h + gap
            row = []
        }
        for r in ratios {
            row.append(r > 0 && r.isFinite ? r : 4 / 3)
            let h = full()
            if h <= aim { place(h) }
        }
        if !row.isEmpty { place(min(aim, full())) }
        return frames
    }
}
