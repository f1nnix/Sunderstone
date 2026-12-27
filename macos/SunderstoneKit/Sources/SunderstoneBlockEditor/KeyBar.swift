// On a phone there's no Esc, Tab or ⌘: a row of buttons at the bottom does
// what those keys do, in both modes.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

final class KeyBar: UIInputView {
    weak var editor: BlockEditorView?
    private let keys: [(String, String, Command?)] = [
        (tr("Выделить блок"), "square.dashed", .escape), (tr("Вынести"), "decrease.indent", .backtab), (tr("Вложить"), "increase.indent", .tab),
        (tr("Выше"), "arrow.up", .moveUp), (tr("Ниже"), "arrow.down", .moveDown), (tr("Жирный"), "bold", .bold), (tr("Отменить"), "arrow.uturn.backward", .undo), (tr("Убрать"), "keyboard.chevron.compact.down", nil),
    ]

    private var row = UIStackView()
    /// The first button goes from one mode to the other.
    private var mode: UIButton? { row.arrangedSubviews.first as? UIButton }
    private var isEditing = true

    func show(editing: Bool) {
        guard editing != isEditing, let mode else { return }
        isEditing = editing
        UIView.transition(with: mode, duration: Motion.enabled ? Motion.fade : 0, options: [.transitionCrossDissolve, .allowUserInteraction]) {
            mode.setImage(Self.icon(editing ? "square.dashed" : "pencil"), for: .normal)
        }
        mode.accessibilityLabel = editing ? tr("Выделить блок") : tr("Править")
    }

    private static func icon(_ name: String) -> UIImage? { UIImage(systemName: name, withConfiguration: UIImage.SymbolConfiguration(pointSize: 16)) }

    func colors(_ s: EditorStyle) { for b in row.arrangedSubviews { b.tintColor = s.text } }

    init(_ editor: BlockEditorView) {
        self.editor = editor
        super.init(frame: CGRect(x: 0, y: 0, width: 320, height: 46), inputViewStyle: .default)
        // As high as the buttons, and above the line at the bottom of the
        // screen when there's no keyboard under them.
        allowsSelfSizing = true
        autoresizingMask = [.flexibleWidth, .flexibleHeight]
        row = UIStackView(arrangedSubviews: keys.map { name, icon, command in
            let b = UIButton(type: .system, primaryAction: UIAction { [weak editor] _ in
                guard let editor else { return }
                if let command { editor.perform(command == .escape && editor.editedID == nil ? .enter : command) } else { editor.leave() }
            })
            b.setImage(Self.icon(icon), for: .normal)
            b.tintColor = editor.style.text
            b.accessibilityLabel = name
            return b
        })
        // What the `…` beside a block has with a mouse.
        let more = UIButton(type: .system)
        more.setImage(Self.icon("ellipsis"), for: .normal)
        more.tintColor = editor.style.text
        more.accessibilityLabel = tr("Действия с блоком")
        more.showsMenuAsPrimaryAction = true
        more.menu = UIMenu(children: [UIDeferredMenuElement.uncached { [weak editor] done in
            guard let editor else { return done([]) }
            editor.hovered = editor.editedID ?? editor.selection.map { editor.document.blocks[$0.lowerBound].id }
            done(editor.blockMenu().children)
        }])
        row.insertArrangedSubview(more, at: keys.count - 2)
        row.distribution = .fillEqually
        let glass = UIVisualEffectView(effect: UIGlassEffect())
        glass.translatesAutoresizingMaskIntoConstraints = false
        glass.cornerConfiguration = .capsule()
        row.translatesAutoresizingMaskIntoConstraints = false
        glass.contentView.addSubview(row)
        addSubview(glass)
        NSLayoutConstraint.activate([
            glass.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 8), glass.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -8),
            glass.topAnchor.constraint(equalTo: topAnchor, constant: 3), glass.heightAnchor.constraint(equalToConstant: 40), glass.bottomAnchor.constraint(equalTo: safeAreaLayoutGuide.bottomAnchor, constant: -3),
            row.leadingAnchor.constraint(equalTo: glass.contentView.leadingAnchor, constant: 6), row.trailingAnchor.constraint(equalTo: glass.contentView.trailingAnchor, constant: -6),
            row.topAnchor.constraint(equalTo: glass.contentView.topAnchor), row.bottomAnchor.constraint(equalTo: glass.contentView.bottomAnchor),
        ])
    }

    override var intrinsicContentSize: CGSize { .zero }

    required init?(coder: NSCoder) { fatalError() }
}

extension BlockEditorView {
    /// Neither mode: just reading.
    func leave() {
        stopEditing()
        place = nil
        paintSelection()
        giveKeyboardUp()
    }

    public func giveKeyboardUp() {
        _ = textView.resignFirstResponder()
        _ = resignFirstResponder()
    }
}
#endif
