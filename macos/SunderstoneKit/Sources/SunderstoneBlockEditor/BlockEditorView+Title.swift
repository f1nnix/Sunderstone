// The note's name, the first block of the text. It is written as any other
// block; the file gets it when the user is done with it.

#if canImport(UIKit)
import SunderstoneBlocks
import UIKit

extension BlockEditorView {
    private var titleID: NoteBlock.ID? { document.hasTitle ? document.blocks[0].id : nil }

    /// The caret is in the name.
    public var isNaming: Bool { editedID != nil && editedID == titleID && textView.isFirstResponder }

    /// The name as it's written now; it may not be the file's yet.
    public var title: String { document.title }

    /// The name is on screen, or a part of it.
    public var showsTitle: Bool { document.hasTitle && !tops.isEmpty && frame(0).maxY - style.padY - 4 > contentOffset.y + adjustedContentInset.top }

    /// The whole name is selected, to be written anew.
    public func editTitle() {
        guard let id = titleID, !isFixed(0) else { return }
        go(to: .text(id, 0..<document.title.utf16.count))
        bar.hide()
    }

    /// The file's name, when it's another one than the user wrote.
    public func setTitle(_ name: String) {
        knownTitle = name
        guard let change = document.setTitle(name) else { return }
        show(change, animated: true)
        if editedID == titleID, let p = place { go(to: p, reveal: false) }
    }

    /// Whether the user wrote a name nobody knows of yet.
    public var hasNewTitle: Bool { document.hasTitle && document.title != knownTitle }

    /// Tells the new name, wherever the caret is.
    public func finishTitle() {
        guard hasNewTitle else { return }
        knownTitle = document.title
        document.endTyping()
        onTitle(document.title)
    }

    /// The user went somewhere: the name, if it's another one now, is done.
    /// A turn later, when the editor is where it was going.
    func nameMayBeLeft() {
        guard hasNewTitle else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, !isNaming || window?.isKeyWindow != true else { return }
            finishTitle()
        }
    }

    /// Something in the document is another way now: who needs to know?
    func changed() {
        nameMayBeLeft()
        guard document.textVersion != knownText else { return }
        knownText = document.textVersion
        onChange()
    }
}
#endif
