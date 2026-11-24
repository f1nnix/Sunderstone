#if os(iOS)
// The editor's UITextView: the system's own Bold and Italic (⌘B, ⌘I, the
// edit menu's B I U) make Markdown, and Paste makes a link of a URL pasted
// over a selection.

import UIKit

final class MobileTextView: UITextView {
    weak var editor: MobileEditorController?

    override func toggleBoldface(_ sender: Any?) { editor?.run("format.bold") }
    override func toggleItalics(_ sender: Any?) { editor?.run("format.italic") }
    /// Markdown has no underline.
    override func toggleUnderline(_ sender: Any?) {}

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        switch action {
        case #selector(toggleBoldface(_:)), #selector(toggleItalics(_:)):
            return isEditable
        case #selector(toggleUnderline(_:)):
            return false
        default:
            return super.canPerformAction(action, withSender: sender)
        }
    }

    override func paste(_ sender: Any?) {
        let board = UIPasteboard.general
        guard let editor, board.hasStrings, !board.hasImages, let text = board.string else { return super.paste(sender) }
        editor.perform(editor.model.paste(text, options: editor.options))
    }
}
#endif
