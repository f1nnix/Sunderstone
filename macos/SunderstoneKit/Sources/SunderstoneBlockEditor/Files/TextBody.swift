// Plain text and programs, in the colours of the note's own code.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

final class TextBody: UIView, FileBody {
    nonisolated static let pad: CGFloat = 12
    /// Past this the start is shown, and that it's not all.
    private nonisolated static let most = 2 << 20
    private let facts: FileFacts
    private let language: String
    private var style: EditorStyle
    private let view = UITextView(usingTextLayoutManager: true)
    private var text: String?
    private var isLoading = false

    nonisolated static func font(_ s: EditorStyle) -> UIFont { s.font(size: s.codeSize, weight: .regular, mono: true) }

    nonisolated static func attributes(_ font: UIFont, _ s: EditorStyle) -> [NSAttributedString.Key: Any] {
        let p = NSMutableParagraphStyle()
        p.minimumLineHeight = s.codeLineHeight
        p.maximumLineHeight = s.codeLineHeight
        return [.font: font, .paragraphStyle: p, .foregroundColor: s.text, .baselineOffset: ((s.codeLineHeight - font.lineHeight) / 2).rounded()]
    }

    init(_ facts: FileFacts, _ language: String, _ style: EditorStyle) {
        self.facts = facts
        self.language = language
        self.style = style
        super.init(frame: .zero)
        view.isEditable = false
        view.backgroundColor = .clear
        view.textContainerInset = UIEdgeInsets(top: Self.pad, left: Self.pad, bottom: Self.pad, right: Self.pad)
        view.textContainer.lineFragmentPadding = 0
        view.contentInsetAdjustmentBehavior = .never
        view.isFindInteractionEnabled = true
        view.focusEffect = nil
        // What the block's height was counted from is there at once.
        view.attributedText = NSAttributedString(string: facts.start, attributes: Self.attributes(Self.font(style), style))
        addSubview(view)
        colors(style)
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() { view.frame = bounds }

    func colors(_ s: EditorStyle) {
        let new = s.serial != style.serial
        style = s
        backgroundColor = .clear
        view.tintColor = s.accent
        if new, let text { paint(text) }
    }

    func wake() {
        guard text == nil, !isLoading else { return }
        isLoading = true
        let url = facts.url, isAll = facts.bytes <= Self.most
        Task { [weak self] in
            var t = await Task.detached(priority: .userInitiated) { FileFacts.text(url, most: Self.most) }.value ?? ""
            if !isAll { t += "\n\n" + tr("Показано начало файла.") }
            guard let self else { return }
            text = t
            paint(t)
        }
    }

    private func paint(_ t: String) {
        let style = style, language = language
        struct Box: @unchecked Sendable { let text: NSAttributedString }
        Task { [weak self] in
            let box = await Task.detached(priority: .userInitiated) {
                let out = NSMutableAttributedString(string: t, attributes: Self.attributes(Self.font(style), style))
                BlockText.highlight(out, language, style, most: 400_000)
                return Box(text: out)
            }.value
            guard let self, text == t else { return }
            let at = view.contentOffset
            view.attributedText = box.text
            view.contentOffset = at
        }
    }

    func menu() -> [UIMenuElement] {
        [UIMenu(options: .displayInline, children: [
            UIAction(title: tr("Найти в файле"), image: UIImage(systemName: "magnifyingglass")) { [weak self] _ in _ = self?.find() },
            UIAction(title: tr("Скопировать всё"), image: UIImage(systemName: "doc.on.doc")) { [facts] _ in UIPasteboard.general.string = FileFacts.text(facts.url, most: 64 << 20) },
        ])]
    }

    func focus() -> Bool { view.becomeFirstResponder() }
    func find() -> Bool {
        view.findInteraction?.presentFindNavigator(showingReplace: false)
        return true
    }
    var shown: String { view.text }
}
#endif
