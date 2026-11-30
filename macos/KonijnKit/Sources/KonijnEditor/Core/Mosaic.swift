// A gallery's images as a mosaic that fills the column (issue #7):
// justified rows, each image keeping its aspect ratio, nothing cropped. A row
// takes images until sharing one height would bring it down to the target
// height; the last row isn't stretched past that height. Both editors lay a
// gallery line out with it (Styler), and tests check it as a pure function.

public import Foundation

public enum Mosaic {
    /// The images' frames, from the top left of the mosaic, for images of
    /// these aspect ratios (width / height) in a column `width` wide.
    public static func layout(aspects: [CGFloat], width: CGFloat, gap: CGFloat = 4, target: CGFloat? = nil) -> [CGRect] {
        guard width > 0, !aspects.isEmpty else { return [] }
        let target = target ?? targetHeight(width)
        var frames: [CGRect] = []
        var y: CGFloat = 0
        var row: [CGFloat] = []
        func place(_ row: [CGFloat], height h: CGFloat) {
            var x: CGFloat = 0
            for a in row {
                let w = a * h
                frames.append(CGRect(x: x, y: y, width: w, height: h))
                x += w + gap
            }
            y += h + gap
        }
        for a in aspects.map({ $0 > 0 && $0.isFinite ? $0 : 4.0 / 3.0 }) {
            row.append(a)
            let h = (width - gap * CGFloat(row.count - 1)) / row.reduce(0, +)
            if h <= target {
                place(row, height: h)
                row = []
            }
        }
        if !row.isEmpty {
            // The last row: at the target height, or narrower than the column.
            let h = min(target, (width - gap * CGFloat(row.count - 1)) / row.reduce(0, +))
            place(row, height: h)
        }
        return frames
    }

    /// The row height a mosaic aims at: a third of the column, within limits.
    public static func targetHeight(_ width: CGFloat) -> CGFloat {
        min(max(width / 3, 120), 320)
    }

    /// How tall the mosaic is.
    public static func height(_ frames: [CGRect]) -> CGFloat {
        frames.map(\.maxY).max() ?? 0
    }
}
