// CSV as a sheet: the first line stays on top, only what is on the screen
// is drawn, so a hundred thousand lines scroll like ten.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

final class SheetBody: UIView, FileBody {
    private let facts: FileFacts
    private let sheet: SheetView
    private var isLoading = false

    init(_ facts: FileFacts, _ style: EditorStyle) {
        self.facts = facts
        sheet = SheetView(style)
        super.init(frame: .zero)
        sheet.set(DelimitedText(FileFacts.text(facts.url, most: 12000) ?? "", limit: 40))
        addSubview(sheet)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() { sheet.frame = bounds }
    func colors(_ s: EditorStyle) { sheet.colors(s) }

    func wake() {
        guard !isLoading, facts.bytes > 0 else { return }
        isLoading = true
        let url = facts.url
        Task { [weak self] in
            let all = await Task.detached(priority: .userInitiated) { DelimitedText(FileFacts.text(url, most: 64 << 20) ?? "", limit: 200_000) }.value
            self?.sheet.set(all)
        }
    }

    func menu() -> [UIMenuElement] {
        [UIMenu(options: .displayInline, children: [
            UIAction(title: tr("Скопировать всё"), image: UIImage(systemName: "doc.on.doc")) { [facts] _ in UIPasteboard.general.string = FileFacts.text(facts.url, most: 64 << 20) },
        ])]
    }

    var rows: Int { sheet.text.rows.count }
}

final class SheetView: UIScrollView, UIScrollViewDelegate {
    private(set) var text = DelimitedText("")
    private var style: EditorStyle
    private var xs: [CGFloat] = [0]
    private var right: [Bool] = []
    private let page = Page()
    override var accessibilityValue: String? {
        get { text.rows.prefix(60).map { $0.joined(separator: ", ") }.joined(separator: "\n") }
        set {}
    }

    nonisolated static func rowHeight(_ s: EditorStyle) -> CGFloat { (s.codeSize * 2.1).rounded() }
    private var row: CGFloat { Self.rowHeight(style) }

    init(_ style: EditorStyle) {
        self.style = style
        super.init(frame: .zero)
        contentInsetAdjustmentBehavior = .never
        isDirectionalLockEnabled = true
        delegate = self
        // Drawn, so the screen reader gets it as text.
        isAccessibilityElement = true
        page.isOpaque = false
        page.backgroundColor = .clear
        page.isUserInteractionEnabled = false
        page.contentMode = .redraw
        page.paint = { [weak self] in self?.paint($0) }
        addSubview(page)
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (v: SheetView, _) in v.page.setNeedsDisplay() }
    }

    required init?(coder: NSCoder) { fatalError() }

    func colors(_ s: EditorStyle) {
        style = s
        measure()
    }

    func set(_ t: DelimitedText) {
        guard t != text else { return }
        text = t
        measure()
    }

    /// Columns are as wide as their first lines need, within reason.
    private func measure() {
        let font = style.font(size: style.codeSize, weight: .regular), head = style.font(size: style.codeSize, weight: .semibold), columns = text.columns
        var widths = Array(repeating: CGFloat(44), count: columns)
        var numbers = Array(repeating: 0, count: columns), filled = numbers
        for (n, r) in text.rows.prefix(120).enumerated() {
            for (c, v) in r.enumerated() where !v.isEmpty {
                widths[c] = max(widths[c], min(320, (String(v.prefix(80)) as NSString).size(withAttributes: [.font: n == 0 ? head : font]).width.rounded(.up) + 26))
                guard n > 0 else { continue }
                filled[c] += 1
                if v.allSatisfy({ $0.isNumber || " .,-+%\u{A0}\u{202F}€$₽£".contains($0) }) { numbers[c] += 1 }
            }
        }
        right = (0..<columns).map { filled[$0] > 0 && numbers[$0] == filled[$0] }
        xs = widths.reduce(into: [0]) { $0.append($0.last! + $1) }
        setNeedsLayout()
        page.setNeedsDisplay()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = CGSize(width: max(bounds.width, xs.last!), height: CGFloat(text.rows.count) * row + 1)
        if contentSize != size { contentSize = size }
        if page.frame != bounds { page.frame = bounds }
    }

    func scrollViewDidScroll(_ s: UIScrollView) {
        page.frame = bounds
        page.setNeedsDisplay()
    }

    private func paint(_ rect: CGRect) {
        guard let c = UIGraphicsGetCurrentContext(), !text.rows.isEmpty else { return }
        let o = bounds.origin, wide = max(bounds.width, xs.last!)
        let font = style.font(size: style.codeSize, weight: .regular), bold = style.font(size: style.codeSize, weight: .semibold)
        let columns = (0..<text.columns).filter { xs[$0 + 1] > o.x && xs[$0] < o.x + bounds.width }
        func line(_ r: Int, _ y: CGFloat) {
            for i in columns where i < text.rows[r].count && !text.rows[r][i].isEmpty {
                let p = NSMutableParagraphStyle()
                p.lineBreakMode = .byTruncatingTail
                p.alignment = right[i] ? .right : .natural
                let f = r == 0 ? bold : font
                let last = i == text.columns - 1 && !right[i] ? max(xs[i + 1], o.x + bounds.width) : xs[i + 1]
                NSAttributedString(string: String(text.rows[r][i].prefix(400)).replacingOccurrences(of: "\n", with: " "), attributes: [.font: f, .foregroundColor: r == 0 ? style.text : style.text, .paragraphStyle: p])
                    .draw(with: CGRect(x: xs[i] - o.x + 12, y: y + (row - f.lineHeight) / 2, width: last - xs[i] - 24, height: f.lineHeight + 1), options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine], context: nil)
            }
        }
        let first = max(1, Int((o.y / row).rounded(.down))), last = min(text.rows.count, Int(((o.y + bounds.height) / row).rounded(.up)) + 1)
        // Under the head nothing is seen through.
        c.saveGState()
        c.clip(to: CGRect(x: 0, y: row, width: bounds.width, height: max(0, bounds.height - row)))
        if first < last {
            for r in first..<last {
                let y = CGFloat(r) * row - o.y
                line(r, y)
                style.line.setFill()
                UIRectFill(CGRect(x: 0, y: y + row - 0.5, width: wide - o.x, height: 0.5))
            }
        }
        c.restoreGState()
        let head = -min(0, o.y)
        style.fill.setFill()
        UIRectFill(CGRect(x: 0, y: head, width: bounds.width, height: row))
        line(0, head)
        style.line.setFill()
        UIRectFill(CGRect(x: 0, y: head + row - 0.5, width: bounds.width, height: 0.5))
        let end = min(bounds.height, CGFloat(text.rows.count) * row - o.y)
        for x in xs.dropFirst().dropLast() where x > o.x && x < o.x + bounds.width { UIRectFill(CGRect(x: x - o.x - 0.5, y: head, width: 0.5, height: end - head)) }
    }
}

/// The part of something large that is on the screen, drawn when it moves.
final class Page: UIView {
    var paint: (CGRect) -> Void = { _ in }
    override func draw(_ rect: CGRect) { paint(rect) }
}
#endif
