// The one text view of the editor. It stands over the block being edited;
// going to another block moves it, so the keyboard of a phone stays up.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

final class EditTextView: UITextView {
    let stack = TextStack()
    weak var editor: BlockEditorView?

    init() {
        super.init(frame: .zero, textContainer: stack.container)
        backgroundColor = .clear
        isScrollEnabled = false
        textContainerInset = .zero
        contentInset = .zero
        clipsToBounds = false
        // What is typed is what the file gets.
        smartQuotesType = .no
        smartDashesType = .no
        smartInsertDeleteType = .no
        textDragInteraction?.isEnabled = false
        writingToolsBehavior = .none
        if #available(iOS 17, *) { inlinePredictionType = .no }
        focusEffect = nil
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError() }

    /// The editor has a caret of its own: `CaretView`.
    private func hideSystemCaret() {
        for case let i as UITextSelectionDisplayInteraction in interactions where !(i.cursorView is NoCursor) { i.cursorView = NoCursor() }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        hideSystemCaret()
    }

    override var canBecomeFirstResponder: Bool { editor?.isResting != true && super.canBecomeFirstResponder }

    override func becomeFirstResponder() -> Bool {
        let took = super.becomeFirstResponder()
        hideSystemCaret()
        editor?.placeCaret(.glide)
        editor?.updateBar()
        return took
    }

    override func resignFirstResponder() -> Bool {
        let left = super.resignFirstResponder()
        editor?.placeCaret(.glide)
        editor?.updateBar()
        editor?.nameMayBeLeft()
        return left
    }

    /// Undo belongs to the note, not to one block's text.
    override var undoManager: UndoManager? { nil }

    // MARK: Lines

    private func line(of position: UITextPosition) -> Int { max(0, Int(super.caretRect(for: position).midY / stack.manager.lineHeight)) }
    private var lineCount: Int { max(1, Int((stack.height / stack.manager.lineHeight).rounded())) }

    var isOnFirstLine: Bool { selectedTextRange.map { line(of: $0.start) == 0 } ?? true }
    var isOnLastLine: Bool { selectedTextRange.map { line(of: $0.end) >= lineCount - 1 } ?? true }

    override func caretRect(for position: UITextPosition) -> CGRect {
        var r = super.caretRect(for: position)
        let height = (stack.manager.font.lineHeight + 3).rounded()
        r.origin.y = CGFloat(line(of: position)) * stack.manager.lineHeight + (stack.manager.lineHeight - height) / 2
        r.size.height = height
        return r
    }

    // MARK: Keys

    override var inputAccessoryView: UIView? {
        get { editor?.keyBar }
        set {}
    }

    override var keyCommands: [UIKeyCommand]? { editor?.keys(editing: self) }

    /// The target of `keyCommands`: UIKit sends them to the first responder.
    @objc func runKey(_ sender: UIKeyCommand) { editor?.runKey(sender) }

    override func insertText(_ text: String) {
        guard text == "\n" || text == "\t" && editor?.isInCode != true, markedTextRange == nil, let editor, !editor.isSettingText else { return key { super.insertText(text) } }
        let caret = selectedRange
        key {
            #if !targetEnvironment(macCatalyst)
            // The keyboard has to see its key arrive in the text.
            editor.isSettingText = true
            super.insertText(text)
            editor.isSettingText = false
            #endif
            editor.typed(text, at: caret)
        }
    }

    override func deleteBackward() {
        key {
            if markedTextRange == nil, selectedRange == NSRange(location: 0, length: 0), editor?.deleteAtStart() == true { return }
            super.deleteBackward()
        }
    }

    /// ⌦ at the end of a block brings the next one up. There is no key
    /// command for it: `UIKeyCommand.inputDelete` is ⌫.
    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        let forward = presses.contains { $0.key?.keyCode == .keyboardDeleteForward && $0.key?.modifierFlags.isDisjoint(with: [.command, .alternate, .control, .shift]) == true }
        guard forward, markedTextRange == nil, selectedRange == NSRange(location: stack.storage.length, length: 0), let editor else { return super.pressesBegan(presses, with: event) }
        editor.perform(.deleteForward)
    }

    // MARK: The keyboard's idea of the text

    private var inKey = false
    private var untold = 0

    /// The editor's own change of the text: another block, a shortcut.
    func replaceText(_ body: () -> Void) {
        inputDelegate?.textWillChange(self)
        body()
        inputDelegate?.textDidChange(self)
        if inKey { untold = 3 }
    }

    /// The keyboard of a phone doesn't listen to `inputDelegate` while it
    /// handles a key. After Return it would take the next block for more of
    /// the same word, and its corrections would eat words of both. So it's
    /// told again when it's done, and once more in case it was busy with the
    /// next key by then.
    private func key(_ body: () -> Void) {
        let outer = inKey
        inKey = true
        body()
        inKey = outer
        #if !targetEnvironment(macCatalyst)
        if untold == 3, !outer { tell() }
        #endif
    }

    private func tell() {
        guard untold > 0 else { return }
        untold -= 1
        let round = untold
        DispatchQueue.main.asyncAfter(deadline: .now() + [0.12, 0.03, 0][round]) { [weak self] in
            // Another Return has started its own round meanwhile.
            guard let self, untold == round else { return }
            if isFirstResponder, markedTextRange == nil, let to = inputDelegate {
                to.selectionWillChange(self)
                to.textWillChange(self)
                to.textDidChange(self)
                to.selectionDidChange(self)
            }
            tell()
        }
    }

    override func copy(_ sender: Any?) { editor?.copyText(cut: false) }
    override func cut(_ sender: Any?) { editor?.copyText(cut: true) }
    override func paste(_ sender: Any?) { editor?.pasteText() }
    override func selectAll(_ sender: Any?) { editor?.perform(.selectAll) }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return editor?.canPaste == true }
        if action == #selector(runKey(_:)) { return true }
        return super.canPerformAction(action, withSender: sender)
    }
}
#endif
