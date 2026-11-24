#if os(iOS)
// A hardware keyboard on iOS: the editor's commands (EditorCommands, the
// Mac's own ids and default shortcuts, the user's keymap.json on top) as
// key commands, which iPadOS also lists when ⌘ is held; Shift-Tab outdents;
// ↑ ↓ ↩ ⇥ ⎋ work the link list while it shows.

import UIKit
import KonijnCore

extension MobileEditorController {
    /// Commands iOS adds to the shared ones.
    static let extraKeys: [CommandKeys] = [
        CommandKeys(id: "text.outdent", defaults: ["shift-tab"], context: "Editor"),
    ]

    /// The active shortcuts, resolved once per controller.
    static func resolveKeys() -> [KeyBinding] {
        let shared = EditorCommands.all.map { CommandKeys(id: $0.id, defaults: $0.defaults, context: "Editor") }
        let view = EditorCommands.view.map { CommandKeys(id: $0.id, defaults: $0.defaults, context: "Editor") }
        return Keymap.resolve(shared + view + extraKeys, user: Keymap.loadUser()).filter(\.active)
    }

    func makeKeyCommands() -> [UIKeyCommand] {
        var out: [UIKeyCommand] = []
        for b in bindings {
            let title = EditorCommands.command(b.command)?.name ?? EditorCommands.viewCommand(b.command)?.name ?? (b.command == "text.outdent" ? "Outdent" : b.command)
            if let c = Self.keyCommand(b.keys, title: title, action: #selector(keyCommandFired(_:)), id: b.command) { out.append(c) }
        }
        for (key, id) in [(UIKeyCommand.inputUpArrow, "up"), (UIKeyCommand.inputDownArrow, "down"), ("\r", "enter"),
                          ("\t", "tab"), (UIKeyCommand.inputEscape, "escape")] {
            let c = UIKeyCommand(title: "", action: #selector(completionKey(_:)), input: key, modifierFlags: [], propertyList: id)
            c.wantsPriorityOverSystemBehavior = true
            c.attributes = .hidden
            out.append(c)
        }
        return out
    }

    /// `cmd-shift-x` as a key command (nil for chords and unknown keys).
    static func keyCommand(_ keys: String, title: String, action: Selector, id: String) -> UIKeyCommand? {
        guard !keys.contains(" "), let k = KeyStroke(parsing: keys) else { return nil }
        let input: String
        switch k.key {
        case "enter": input = "\r"
        case "tab": input = "\t"
        case "space": input = " "
        case "escape": input = UIKeyCommand.inputEscape
        case "backspace": input = "\u{8}"
        case "delete": input = UIKeyCommand.inputDelete
        case "up": input = UIKeyCommand.inputUpArrow
        case "down": input = UIKeyCommand.inputDownArrow
        case "left": input = UIKeyCommand.inputLeftArrow
        case "right": input = UIKeyCommand.inputRightArrow
        case "home": input = UIKeyCommand.inputHome
        case "end": input = UIKeyCommand.inputEnd
        case "pageup": input = UIKeyCommand.inputPageUp
        case "pagedown": input = UIKeyCommand.inputPageDown
        default:
            let f: [String] = [UIKeyCommand.f1, UIKeyCommand.f2, UIKeyCommand.f3, UIKeyCommand.f4, UIKeyCommand.f5, UIKeyCommand.f6, UIKeyCommand.f7, UIKeyCommand.f8, UIKeyCommand.f9, UIKeyCommand.f10, UIKeyCommand.f11, UIKeyCommand.f12]
            if k.isFunctionKey, let n = Int(k.key.dropFirst()), (1...12).contains(n) {
                input = f[n - 1]
            } else if k.key.count == 1 {
                input = k.key
            } else {
                return nil
            }
        }
        var flags: UIKeyModifierFlags = []
        if k.command { flags.insert(.command) }
        if k.option { flags.insert(.alternate) }
        if k.control { flags.insert(.control) }
        if k.shift { flags.insert(.shift) }
        let c = UIKeyCommand(title: title, action: action, input: input, modifierFlags: flags, propertyList: id)
        c.wantsPriorityOverSystemBehavior = true
        return c
    }

    @objc func keyCommandFired(_ sender: UIKeyCommand) {
        guard let id = sender.propertyList as? String else { return }
        onKeyCommand?(id)
        run(id)
    }

    @objc func completionKey(_ sender: UIKeyCommand) {
        guard let key = sender.propertyList as? String else { return }
        _ = completion.handle(key)
    }

    /// Run an editor command by id; false if it can't run here.
    @discardableResult
    public func run(_ id: String) -> Bool {
        if let v = EditorCommands.viewCommand(id) {
            runViewCommand(v.kind)
            return true
        }
        guard textView.isEditable else { return false }
        if id == "outline.move-up" || id == "outline.move-down" {
            moveBlock(id == "outline.move-up" ? -1 : 1)
            return true
        }
        if id == "text.outdent" { return perform(model.shiftTab(options: options)) }
        if id == "text.indent" { return perform(model.tab(options: options)) }
        guard let c = EditorCommands.command(id) else { return false }
        let m = model
        if c.inTable, !m.inTable { return false }
        return perform(c.make(m, options))
    }

    /// A key that isn't text (arrows, Escape), as scenarios press it: the
    /// note list's when it shows, else the caret moves. False if unknown.
    @discardableResult
    public func press(_ key: String) -> Bool {
        if completion.handle(key) { return true }
        let r = textView.selectedRange
        let ns = textView.text as NSString
        switch key {
        case "left":
            let at = r.length > 0 ? r.location : (r.location > 0 ? ns.rangeOfComposedCharacterSequence(at: r.location - 1).location : 0)
            textView.selectedRange = NSRange(location: at, length: 0)
        case "right":
            let at = r.length > 0 ? NSMaxRange(r) : (r.location < ns.length ? NSMaxRange(ns.rangeOfComposedCharacterSequence(at: r.location)) : ns.length)
            textView.selectedRange = NSRange(location: at, length: 0)
        case "up", "down":
            guard let end = textView.selectedTextRange?.end,
                  let p = textView.position(from: end, in: key == "up" ? .up : .down, offset: 1) else { return false }
            textView.selectedTextRange = textView.textRange(from: p, to: p)
        default:
            return false
        }
        return true
    }

    /// The command's first shortcut, as menus show it (`⇧⌘X`).
    public func shortcut(_ id: String) -> String? {
        bindings.first { $0.command == id }.flatMap { KeyStroke(parsing: $0.keys)?.display }
    }
}
#endif
