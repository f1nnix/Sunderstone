// Wide tables scroll sideways, as in Obsidian.
//
// A table's columns keep their natural widths, and each row is laid out on
// one line as wide as the table. The text container shifts a wide table's
// rows left by the table's scroll offset, so the caret, selection, clicks
// and drawing all follow, being TextKit's own; drawing clips the table to
// the text column. A trackpad's sideways swipe (or Shift with a wheel)
// scrolls the table under the pointer, and moving the caret into a cell
// out of view scrolls its table to show it.

public import KonijnPlatform

/// The editor's text container: table rows as wide as their table, shifted
/// by its scroll.
public final class EditorTextContainer: NSTextContainer {
    public override var isSimpleRectangularTextContainer: Bool { false }

    public override func lineFragmentRect(forProposedRect proposed: NSRect, at characterIndex: Int,
                                          writingDirection: NSWritingDirection,
                                          remaining: UnsafeMutablePointer<NSRect>?) -> NSRect {
        var rect = super.lineFragmentRect(forProposedRect: proposed, at: characterIndex, writingDirection: writingDirection, remaining: remaining)
        guard let lm = layoutManager as? EditorLayoutManager, let table = lm.table(at: characterIndex),
              table.width > rect.width else { return rect }
        rect.size.width = table.width
        rect.origin.x -= lm.offset(of: table)
        return rect
    }
}

#if os(iOS)
extension EditorLayoutManager {
    /// UITextView draws the text shifted right by a negative used rect's x,
    /// which a scrolled table's rows (shifted left) would give: the used
    /// rect stays within the column.
    public override func usedRect(for container: NSTextContainer) -> CGRect {
        var r = super.usedRect(for: container)
        let maxX = min(r.maxX, container.size.width)
        r.origin.x = max(r.origin.x, 0)
        r.size.width = max(maxX - r.origin.x, 0)
        return r
    }
}
#endif

extension EditorLayoutManager {
    /// A table: where it is in the text and how wide its columns are.
    struct TableExtent {
        var range: NSRange
        var width: CGFloat
    }

    /// The table that the character at `ci` is in.
    /// (The end of the text counts as its last character: a caret there is
    /// at the end of a table's last row.)
    func table(at ci: Int) -> TableExtent? {
        guard let s = textStorage, ci >= 0, ci <= s.length, s.length > 0,
              let decor = s.attribute(.konijnBlock, at: min(ci, s.length - 1), effectiveRange: nil) as? BlockDecor,
              case let .table(columns, _) = decor.kind, !columns.isEmpty, decor.range.length > 0 else { return nil }
        return TableExtent(range: decor.range, width: columns.reduce(0, +))
    }

    /// The width tables are shown in: the text column.
    var columnWidth: CGFloat { textContainers.first?.size.width ?? 0 }

    /// How far `table` is scrolled (kept within what it can scroll).
    func offset(of table: TableExtent) -> CGFloat {
        min(max(tableOffsets[table.range.location] ?? 0, 0), max(table.width - columnWidth, 0))
    }

    /// Scroll `table` to `offset`; false if it didn't move.
    @discardableResult
    func setOffset(_ offset: CGFloat, of table: TableExtent) -> Bool {
        let old = self.offset(of: table)
        let new = min(max(offset, 0), max(table.width - columnWidth, 0)).rounded()
        guard new != old else { return false }
        tableOffsets[table.range.location] = new
        invalidateLayout(forCharacterRange: table.range, actualCharacterRange: nil)
        invalidateDisplay(forCharacterRange: table.range)
        return true
    }

    /// The table on the line at `point` (text container coordinates).
    func table(atPoint point: NSPoint) -> TableExtent? {
        guard let tc = textContainers.first, (textStorage?.length ?? 0) > 0 else { return nil }
        let gi = glyphIndex(for: point, in: tc, fractionOfDistanceThroughGlyph: nil)
        let frag = lineFragmentRect(forGlyphAt: gi, effectiveRange: nil)
        guard point.y >= frag.minY, point.y < frag.maxY else { return nil }
        return table(at: characterIndexForGlyph(at: gi))
    }

    /// If the character at `ci` is in a wide table and out of view, scroll
    /// the table to show it, with a little room around.
    func reveal(_ ci: Int) {
        guard let table = table(at: ci), table.width > columnWidth, let s = textStorage else { return }
        let gi = glyphIndexForCharacter(at: min(ci, s.length))
        let frag = lineFragmentRect(forGlyphAt: min(gi, max(numberOfGlyphs - 1, 0)), effectiveRange: nil)
        let x = gi < numberOfGlyphs ? frag.minX + location(forGlyphAt: gi).x : frag.maxX
        let room: CGFloat = 24
        let offset = self.offset(of: table)
        if x < room {
            setOffset(offset - (room - x), of: table)
        } else if x > columnWidth - room {
            setOffset(offset + (x - (columnWidth - room)), of: table)
        }
    }

    /// Draw `gr` piece by piece, clipping the pieces in wide tables to the
    /// text column (`origin` is the container's origin in the view).
    func drawClippingTables(_ gr: NSRange, _ origin: NSPoint, _ draw: (NSRange) -> Void) {
        guard let s = textStorage, gr.length > 0 else { return draw(gr) }
        let chars = characterRange(forGlyphRange: gr, actualGlyphRange: nil)
        var wide: [NSRange] = []
        s.enumerateAttribute(.konijnBlock, in: chars) { value, _, _ in
            guard let decor = value as? BlockDecor, case let .table(columns, _) = decor.kind,
                  columns.reduce(0, +) > columnWidth, wide.last != decor.range else { return }
            wide.append(decor.range)
        }
        guard !wide.isEmpty else { return draw(gr) }
        let clip = NSRect(x: origin.x, y: -1e7, width: columnWidth, height: 2e7)
        var at = gr.location
        for table in wide {
            let tg = NSIntersectionRange(glyphRange(forCharacterRange: table, actualCharacterRange: nil), gr)
            guard tg.length > 0 else { continue }
            if tg.location > at { draw(NSRange(location: at, length: tg.location - at)) }
            NSGraphicsContext.saveGraphicsState()
            clip.clip()
            draw(tg)
            NSGraphicsContext.restoreGraphicsState()
            at = NSMaxRange(tg)
        }
        if at < NSMaxRange(gr) { draw(NSRange(location: at, length: NSMaxRange(gr) - at)) }
    }
}
