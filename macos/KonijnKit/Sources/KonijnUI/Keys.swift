#if os(macOS)
// Keys: the spelling of a key press the core matches shortcuts in
// (`cmd-shift-d`, KonijnCore.KeyStroke), menu key equivalents, and the key
// monitor for the shortcuts no menu item carries (second shortcuts, chords,
// commands without a menu item, text commands the user moved), which asks
// the core what a press runs where the keyboard is.

import AppKit
import KonijnCore
import KonijnRust
import KonijnEditor

@MainActor
final class KeyMonitor {
    private var monitor: Any?
    /// The first stroke of a multi-stroke shortcut, waiting for the second.
    private var pendingChord: (first: String, at: Date)?

    func install() {
        monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            let handled = MainActor.assumeIsolated { self.handle(event) }
            return handled ? nil : event
        }
    }

    func handle(_ event: NSEvent) -> Bool {
        guard let store = AppStore.shared, let window = event.window else { return false }
        // Settings' shortcut recorder and sheets keep their keys.
        guard window.windowController is NoteWindowController || window is SwitcherPanel else { return false }
        let responder = window.firstResponder
        if let tv = responder as? NSTextView, tv.hasMarkedText() { return false }
        // Text fields keep their editing keys: only commands with modifiers.
        if let tv = responder as? NSTextView, tv.isFieldEditor, event.modifierFlags.intersection([.command, .control, .option]).isEmpty {
            return false
        }
        store.updateFocus()
        let keys = KeyStroke.candidates(event)
        let focus = store.focus
        // The second stroke of a multi-stroke shortcut (`cmd-k cmd-d`): its
        // command, or nothing (the stroke is used up either way).
        if let chord = pendingChord {
            pendingChord = nil
            if Date().timeIntervalSince(chord.at) < 2 {
                if let id = store.core.commandForKeys(keys: keys.map { "\(chord.first) \($0)" }, focus: focus) {
                    return store.run(id)
                }
                NSSound.beep()
                return true
            }
        }
        if let id = store.core.commandForKeys(keys: keys, focus: focus) {
            if ProcessInfo.processInfo.environment["KONIJN_KEY_DEBUG"] != nil { print("KEY \(keys) \(focus) -> \(id)") }
            return store.run(id)
        }
        // The first stroke of one, when no shortcut of its own takes it.
        if let first = store.core.chordStart(keys: keys, focus: focus) {
            pendingChord = (first, Date())
            return true
        }
        return false
    }
}

extension KeyStroke {
    /// The menu key equivalent: characters and modifier mask.
    var menuEquivalent: (String, NSEvent.ModifierFlags)? {
        var mods: NSEvent.ModifierFlags = []
        if command { mods.insert(.command) }
        if option { mods.insert(.option) }
        if control { mods.insert(.control) }
        if shift { mods.insert(.shift) }
        if function { mods.insert(.function) }
        let ch: String
        switch key {
        case "enter": ch = "\r"
        case "escape": ch = "\u{1b}"
        case "backspace": ch = "\u{8}"
        case "delete": ch = String(UnicodeScalar(NSDeleteFunctionKey)!)
        case "tab": ch = "\t"
        case "space": ch = " "
        case "left": ch = String(UnicodeScalar(NSLeftArrowFunctionKey)!)
        case "right": ch = String(UnicodeScalar(NSRightArrowFunctionKey)!)
        case "up": ch = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        case "down": ch = String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case "home": ch = String(UnicodeScalar(NSHomeFunctionKey)!)
        case "end": ch = String(UnicodeScalar(NSEndFunctionKey)!)
        case "pageup": ch = String(UnicodeScalar(NSPageUpFunctionKey)!)
        case "pagedown": ch = String(UnicodeScalar(NSPageDownFunctionKey)!)
        default:
            if isFunctionKey, let n = Int(key.dropFirst()), (1...35).contains(n) {
                ch = String(UnicodeScalar(NSF1FunctionKey + n - 1)!)
                mods.remove(.function)
            } else if key.count == 1 {
                ch = key
            } else {
                return nil
            }
        }
        return (ch, mods)
    }

    /// The ways a key press can be written: with the unshifted key and shift
    /// (`cmd-shift-=`) and with the shifted character (`cmd-+`).
    static func candidates(_ event: NSEvent) -> [String] {
        let f = event.modifierFlags
        var base = KeyStroke(key: "")
        base.command = f.contains(.command)
        base.option = f.contains(.option)
        base.control = f.contains(.control)
        base.shift = f.contains(.shift)
        let named: [UInt16: String] = [
            36: "enter", 76: "enter", 48: "tab", 49: "space", 51: "backspace", 53: "escape", 117: "delete",
            115: "home", 119: "end", 116: "pageup", 121: "pagedown",
            123: "left", 124: "right", 125: "down", 126: "up",
            122: "f1", 120: "f2", 99: "f3", 118: "f4", 96: "f5", 97: "f6", 98: "f7", 100: "f8", 101: "f9", 109: "f10", 103: "f11", 111: "f12",
            105: "f13", 107: "f14", 113: "f15", 106: "f16", 64: "f17", 79: "f18", 80: "f19", 90: "f20",
        ]
        if let n = named[event.keyCode] {
            // These keys carry the function flag of their own: fn isn't
            // told apart on them.
            var k = base
            k.key = n
            return [k.description]
        }
        // fn (or 🌐) held with a character key.
        base.function = f.contains(.function)
        var out: [String] = []
        if let plain = event.characters(byApplyingModifiers: [])?.lowercased(), plain.count == 1 {
            var k = base
            k.key = plain
            out.append(k.description)
        }
        if base.shift, let shifted = event.charactersIgnoringModifiers, shifted.count == 1, shifted.lowercased() != shifted || !shifted.first!.isLetter {
            var k = base
            k.shift = false
            k.key = shifted.lowercased()
            if !out.contains(k.description) { out.append(k.description) }
        }
        return out
    }
}
#endif
