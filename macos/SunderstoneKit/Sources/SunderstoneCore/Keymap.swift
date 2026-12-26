// Shortcuts: parsing them the way keymap.json stores them, and resolving
// the two layers (Sunderstone's defaults < the user's keymap.json) into active
// bindings, for the iOS editor's hardware keys (the Mac asks the core's key
// table, `sunderstone-app` `keys.rs`, which works the same way).
//
// A shortcut taken by the stronger layer is removed from the weaker one
// wherever both would apply, so a key always does one thing.

/// One key press with modifiers. Written like the Rust app (GPUI syntax):
/// modifiers in the order `fn-ctrl-alt-cmd-shift-`, then the key name
/// (`enter`, `left`, `f2`, `[`, `-` …).
public struct KeyStroke: Hashable, Sendable, CustomStringConvertible {
    public var function = false
    public var control = false
    public var option = false
    public var command = false
    public var shift = false
    /// Lowercase key name: a character (`a`, `[`, `-`) or a named key.
    public var key: String

    public init(key: String, function: Bool = false, control: Bool = false, option: Bool = false, command: Bool = false, shift: Bool = false) {
        self.key = key
        self.function = function
        self.control = control
        self.option = option
        self.command = command
        self.shift = shift
    }

    /// Parse `cmd-shift-d`, `shift-cmd-d`, `cmd--`, `ctrl-[`, `D` (= shift-d).
    public init?(parsing source: String) {
        guard !source.isEmpty else { return nil }
        var parts = source.split(separator: "-", omittingEmptySubsequences: false).map(String.init)
        // A trailing "-" key splits into two empty parts: `cmd--` → ["cmd", "", ""].
        var key: String?
        if parts.count >= 2, parts[parts.count - 1].isEmpty, parts[parts.count - 2].isEmpty {
            parts.removeLast(2)
            key = "-"
        }
        var stroke = KeyStroke(key: "")
        for (i, part) in parts.enumerated() {
            switch part.lowercased() {
            case "ctrl": stroke.control = true
            case "alt": stroke.option = true
            case "shift": stroke.shift = true
            case "fn": stroke.function = true
            case "cmd", "super", "win", "secondary": stroke.command = true
            default:
                guard key == nil, i == parts.count - 1, !part.isEmpty else { return nil }
                if part.count == 1, let c = part.first, c.isASCII, c.isUppercase {
                    stroke.shift = true
                    key = part.lowercased()
                } else {
                    key = part.lowercased()
                }
            }
        }
        guard let key, !key.isEmpty else { return nil }
        stroke.key = key
        self = stroke
    }

    /// The canonical form, as keymap.json stores it.
    public var description: String {
        var s = ""
        if function { s += "fn-" }
        if control { s += "ctrl-" }
        if option { s += "alt-" }
        if command { s += "cmd-" }
        if shift { s += "shift-" }
        return s + key
    }

    /// How menus show it: `⇧⌘D`, modifiers in the macOS order.
    public var display: String {
        var s = ""
        if function { s += "fn " }
        if control { s += "⌃" }
        if option { s += "⌥" }
        if shift { s += "⇧" }
        if command { s += "⌘" }
        return s + KeyStroke.displayName(key)
    }

    static func displayName(_ key: String) -> String {
        switch key {
        case "enter": "↩"
        case "escape": "⎋"
        case "backspace": "⌫"
        case "delete": "⌦"
        case "tab": "⇥"
        case "space": "Space"
        case "home": "↖"
        case "end": "↘"
        case "pageup": "⇞"
        case "pagedown": "⇟"
        case "left": "←"
        case "right": "→"
        case "up": "↑"
        case "down": "↓"
        default: key.uppercased()
        }
    }

    public var isFunctionKey: Bool {
        key.count >= 2 && key.hasPrefix("f") && Int(key.dropFirst()) != nil
    }
}

/// A shortcut: one or more key strokes separated by spaces.
public enum Shortcut {
    /// `cmd-shift-d` and `shift-cmd-d` are the same shortcut: write each one
    /// canonically. nil if it isn't a shortcut.
    public static func normalize(_ keys: String) -> String? {
        let strokes = keys.split(whitespaces: true).map { KeyStroke(parsing: String($0)) }
        guard !strokes.isEmpty, strokes.allSatisfy({ $0 != nil }) else { return nil }
        return strokes.map { $0!.description }.joined(separator: " ")
    }

    /// `⇧⌘D`, for menus and the Keyboard page.
    public static func display(_ keys: String) -> String {
        keys.split(whitespaces: true).compactMap { KeyStroke(parsing: String($0))?.display }.joined(separator: " ")
    }
}

extension String {
    func split(whitespaces: Bool) -> [Substring] {
        split(whereSeparator: { $0.isWhitespace })
    }
}

/// The layer a shortcut comes from, weakest first.
public enum KeyLayer: Int, Comparable, Sendable {
    /// Sunderstone's defaults.
    case builtin
    /// keymap.json.
    case user
    public static func < (a: KeyLayer, b: KeyLayer) -> Bool { a.rawValue < b.rawValue }
}

/// What the resolver needs to know about a command.
public struct CommandKeys: Sendable {
    public var id: String
    public var defaults: [String]
    /// Where its shortcuts apply (nil: everywhere). Context names: Workspace,
    /// Editor, FindBar; `Editor || FindBar`.
    public var context: String?

    public init(id: String, defaults: [String], context: String?) {
        self.id = id
        self.defaults = defaults
        self.context = context
    }
}

/// One shortcut of one command, after resolving the layers.
public struct KeyBinding: Equatable, Sendable {
    public var command: String
    /// Canonical, e.g. `cmd-shift-left`.
    public var keys: String
    public var layer: KeyLayer
    /// The command whose shortcut this displaced (when active) or that
    /// displaced it (when not).
    public var conflict: String?
    public var active: Bool
}

public enum Keymap {
    /// Contexts whose shortcuts can meet: everything sits inside the main
    /// window's `Workspace`; otherwise they must share a context name.
    public static func overlap(_ a: String?, _ b: String?) -> Bool {
        guard let a, let b else { return true }
        if a == "Workspace" || b == "Workspace" { return true }
        func names(_ s: String) -> Set<Substring> {
            Set(s.split(whereSeparator: { !$0.isLetter && !$0.isNumber }))
        }
        return !names(a).isDisjoint(with: names(b))
    }

    /// Resolve the layers into bindings, in layer order.
    public static func resolve(_ commands: [CommandKeys], user: [String: [String]]) -> [KeyBinding] {
        struct Candidate {
            var command: Int
            var keys: String
            var layer: KeyLayer
        }
        var candidates: [Candidate] = []
        for (ix, c) in commands.enumerated() {
            let (keys, layer): ([String], KeyLayer) = user[c.id].map { ($0, .user) } ?? (c.defaults, .builtin)
            for k in keys {
                if let keys = Shortcut.normalize(k) { candidates.append(Candidate(command: ix, keys: keys, layer: layer)) }
            }
        }
        var bindings: [KeyBinding] = []
        for cand in candidates {
            let c = commands[cand.command]
            var b = KeyBinding(command: c.id, keys: cand.keys, layer: cand.layer, conflict: nil, active: true)
            let stronger = candidates.first { o in
                o.keys == cand.keys && o.command != cand.command && o.layer > cand.layer
                    && overlap(commands[o.command].context, c.context)
            }
            let weaker = candidates.first { o in
                o.keys == cand.keys && o.command != cand.command && o.layer < cand.layer
                    && overlap(commands[o.command].context, c.context)
            }
            if let o = stronger {
                b.active = false
                b.conflict = commands[o.command].id
            } else if let o = weaker {
                b.conflict = commands[o.command].id
            }
            bindings.append(b)
        }
        // Stable: within a layer, registration order.
        return bindings.enumerated().sorted { a, b in
            a.element.layer != b.element.layer ? a.element.layer < b.element.layer : a.offset < b.offset
        }.map(\.element)
    }

    // MARK: - keymap.json

    public static let fileName = "keymap.json"

    /// The user's shortcuts: command id → keys (empty: none). An id that
    /// was renamed binds its new one (as the core reads it: sunderstone-app
    /// keys.rs `RENAMED`), unless the file names the new one too.
    public static func loadUser() -> [String: [String]] {
        let file = SupportFolder.load([String: [String]].self, from: fileName) ?? [:]
        var out = file.filter { renamed[$0.key] == nil }
        for (old, keys) in file {
            if let new = renamed[old], out[new] == nil { out[new] = keys }
        }
        return out
    }

    /// Renamed commands: old id → new.
    public static let renamed: [String: String] = [
        "outline.move-up": "list.move-up", "outline.move-down": "list.move-down",
        "outline.fold": "list.fold", "outline.unfold": "list.unfold",
        "outline.fold-all": "list.fold-all", "outline.unfold-all": "list.unfold-all",
        "outline.focus": "list.focus", "outline.unfocus": "list.unfocus",
        "outline.previous-block": "list.previous-item", "outline.next-block": "list.next-item",
        "outline.copy-link": "list.copy-link",
    ]
}
