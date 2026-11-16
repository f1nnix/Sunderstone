// Task lines in the format of the Obsidian Tasks plugin (emoji format).
//
//     - [ ] Call the bank #finance ⏫ 🔁 every month ⏳ 2026-11-14 📅 2026-11-20 ^k3x9qa
//           └─ description ─────┘ └─ trailing fields (any order) ──────────────┘ └ block id
//
// As in the plugin, fields are only recognised at the **end** of the line:
// the parser strips them from the right one by one, together with tags that
// sit between them, and stops at the first token that is neither. A block id
// (`^id`) must be the very last token. Tags in front of the first field stay
// part of the description.
//
// `Tasks.TaskLine` edits a single line in place: changing a date replaces
// just that value, new fields are inserted in the plugin's canonical order,
// and everything else on the line (indent, quote markers, unknown text) is
// kept as is.
//
// All ranges in this API are UTF-16 offsets into the **line** string that was
// parsed (add the line's start to get document offsets).

/// Task lines in the Obsidian Tasks format (Rust `safire_markdown::tasks`).
///
/// The types live in this namespace because a top-level `Task` would shadow
/// Swift Concurrency's `Task` in every file that imports SafireMarkdown.
public enum Tasks {
    /// A trailing field. The order is the plugin's canonical order, used when
    /// a new field is inserted.
    public enum Field: Int, Sendable, Hashable, Comparable, CaseIterable {
        /// `🆔 id`
        case id
        /// `⛔ id1, id2`
        case dependsOn
        /// `🔺 ⏫ 🔼 🔽 ⏬`
        case priority
        /// `🔁 every week`
        case recurrence
        /// `🏁 delete` / `🏁 keep`
        case onCompletion
        /// `➕ YYYY-MM-DD`
        case created
        /// `🛫 YYYY-MM-DD`
        case start
        /// `⏳ YYYY-MM-DD` (also `⌛`)
        case scheduled
        /// `📅 YYYY-MM-DD` (also `📆`, `🗓`)
        case due
        /// `❌ YYYY-MM-DD`
        case cancelled
        /// `✅ YYYY-MM-DD`
        case done

        /// Canonical order.
        public static func < (a: Field, b: Field) -> Bool { a.rawValue < b.rawValue }
    }

    /// Date-valued fields.
    public enum DateField: Sendable, Hashable, CaseIterable {
        case created, start, scheduled, due, cancelled, done

        /// The corresponding `Field`.
        public var field: Field {
            switch self {
            case .created: .created
            case .start: .start
            case .scheduled: .scheduled
            case .due: .due
            case .cancelled: .cancelled
            case .done: .done
            }
        }

        /// The emoji written for a new field.
        public var emoji: String {
            switch self {
            case .created: "➕"
            case .start: "🛫"
            case .scheduled: "⏳"
            case .due: "📅"
            case .cancelled: "❌"
            case .done: "✅"
            }
        }
    }

    /// Task priority, lowest to highest (`.none` is the default, between low
    /// and medium).
    public enum Priority: Int, Sendable, Hashable, Comparable, CaseIterable {
        /// `⏬`
        case lowest
        /// `🔽`
        case low
        /// No priority emoji.
        case none
        /// `🔼`
        case medium
        /// `⏫`
        case high
        /// `🔺`
        case highest

        /// Lowest < low < none < medium < high < highest.
        public static func < (a: Priority, b: Priority) -> Bool { a.rawValue < b.rawValue }

        /// The emoji written for this priority (`nil` for `.none`).
        public var emoji: String? {
            switch self {
            case .lowest: "⏬"
            case .low: "🔽"
            case .none: nil
            case .medium: "🔼"
            case .high: "⏫"
            case .highest: "🔺"
            }
        }

        static func fromEmoji(_ c: UInt32) -> Priority {
            switch c {
            case 0x23EC: .lowest  // ⏬
            case 0x1F53D: .low  // 🔽
            case 0x1F53C: .medium  // 🔼
            case 0x23EB: .high  // ⏫
            case 0x1F53A: .highest  // 🔺
            default: .none
            }
        }
    }

    /// What the character in the box means (the plugin's default statuses).
    public enum Status: Sendable, Hashable {
        /// `[ ]`
        case todo
        /// `[/]`
        case inProgress
        /// `[x]` or `[X]`
        case done
        /// `[-]`
        case cancelled
        /// Any other character: treated as open.
        case other(Character)

        /// The meaning of the character in the box (Rust `Status::from_char`).
        public init(_ c: Character) {
            switch c {
            case " ": self = .todo
            case "/": self = .inProgress
            case "x", "X": self = .done
            case "-": self = .cancelled
            default: self = .other(c)
            }
        }

        /// Still to do (not done and not cancelled).
        public var isOpen: Bool {
            switch self {
            case .done, .cancelled: false
            default: true
            }
        }
    }

    /// A field found at the end of the line.
    public struct FieldSpan: Sendable, Hashable {
        /// Which field.
        public var field: Field
        /// The emoji and its value, without surrounding spaces (UTF-16 range
        /// in the line).
        public var range: Range<Int>
        /// Just the value (empty for priorities).
        public var value: Range<Int>
    }

    /// A parsed task line. All ranges are UTF-16 ranges into the line.
    public struct Task: Sendable, Hashable {
        /// The character in the box (a single Unicode scalar).
        public var status: Character
        /// Where `status` is in the line (one or two UTF-16 units).
        public var statusRange: Range<Int>
        /// Text after the box, up to the trailing fields (trimmed).
        public var description: Range<Int>
        /// Trailing fields in line order.
        public var fields: [FieldSpan] = []
        /// `^id` including the caret.
        public var blockRange: Range<Int>? = nil
        /// The block id without the caret.
        public var blockId: String? = nil
        /// `➕` date (`nil` when absent or not a valid date).
        public var created: LocalDate? = nil
        /// `🛫` date.
        public var start: LocalDate? = nil
        /// `⏳` date.
        public var scheduled: LocalDate? = nil
        /// `📅` date.
        public var due: LocalDate? = nil
        /// `❌` date.
        public var cancelled: LocalDate? = nil
        /// `✅` date.
        public var done: LocalDate? = nil
        /// The priority emoji, `.none` without one.
        public var priority: Priority = .none
        /// The `🔁` rule as written (`every month`).
        public var recurrence: String? = nil
        /// The `🏁` action, lowercased (`delete`, `keep`).
        public var onCompletion: String? = nil
        /// The `🆔` id.
        public var id: String? = nil
        /// The `⛔` ids.
        public var dependsOn: [String] = []

        /// What `status` means (Rust `Task::status()`).
        public var statusKind: Status { Status(status) }

        /// Not done and not cancelled.
        public var isOpen: Bool { statusKind.isOpen }

        /// The day the task is planned for: its scheduled date, otherwise its
        /// due date.
        public var day: LocalDate? { scheduled ?? due }

        /// The value of a date field.
        public func date(_ field: DateField) -> LocalDate? {
            switch field {
            case .created: created
            case .start: start
            case .scheduled: scheduled
            case .due: due
            case .cancelled: cancelled
            case .done: done
            }
        }

        /// The first field of this kind.
        public func span(_ field: Field) -> FieldSpan? {
            fields.first { $0.field == field }
        }

        /// Has any date or a recurrence: a task in the plugin's sense, which
        /// gets a done date when it is checked off.
        public var hasTasksFields: Bool {
            fields.contains { ![.id, .dependsOn, .onCompletion].contains($0.field) }
        }
    }

    /// Result of `TaskLine.complete(on:)`.
    public struct Completion: Sendable, Hashable {
        /// The completed line, or `nil` if it should be removed (`🏁 delete`).
        public var line: String?
        /// The next occurrence, to insert above.
        public var next: String?
    }

    // ----- parsing ----------------------------------------------------------

    /// Parse a task line (`- [ ] …`, `1. [x] …`, also inside `>` quotes).
    /// Ranges in the result are UTF-16 offsets into `line`.
    public static func parseTask(_ line: some StringProtocol) -> Task? {
        parseTask(utf16: Array(line.utf16))
    }

    /// `parseTask` on UTF-16 code units.
    public static func parseTask(utf16 u: [UInt16]) -> Task? {
        guard case let (statusRange, status, body)? = linePrefix(u) else { return nil }
        var task = Task(status: status, statusRange: statusRange, description: body..<body)
        let n = u.count
        // Items stripped from the right: (start, is tag).
        var items: [(Int, Bool)] = []
        var end = n
        var first = true
        loop: while true {
            end = u.trimEnd(body, end)
            if end == body { break }
            if first {
                first = false
                if case let (whole, idStart)? = blockIdMatch(u, body, end) {
                    task.blockRange = whole
                    task.blockId = u.string(idStart, whole.upperBound)
                    end = whole.lowerBound
                    continue
                }
            }
            for field in fieldOrder {
                guard case let (whole, value)? = fieldMatch(field, u, body, end) else { continue }
                let text = u.string(value.lowerBound, value.upperBound)
                switch field {
                case .due: task.due = LocalDate(text)
                case .scheduled: task.scheduled = LocalDate(text)
                case .start: task.start = LocalDate(text)
                case .created: task.created = LocalDate(text)
                case .done: task.done = LocalDate(text)
                case .cancelled: task.cancelled = LocalDate(text)
                case .recurrence:
                    let r = u.trim(value.lowerBound, value.upperBound)
                    task.recurrence = u.string(r.lowerBound, r.upperBound)
                case .onCompletion: task.onCompletion = text.lowercased()
                case .dependsOn:
                    task.dependsOn = splitTrimmed(u, value, by: U.comma)
                case .id: task.id = text
                case .priority: task.priority = Priority.fromEmoji(u.scalar(at: whole.lowerBound, end: n).0)
                }
                task.fields.append(FieldSpan(field: field, range: whole, value: value))
                items.append((whole.lowerBound, false))
                end = whole.lowerBound
                continue loop
            }
            if let tag = trailingTag(u, body, end) {
                items.append((tag, true))
                end = tag
                continue
            }
            break
        }
        // Tags in front of the first field stay in the description.
        items.sort { $0.0 < $1.0 }
        let descEnd = items.first(where: { !$0.1 })?.0 ?? task.blockRange?.lowerBound ?? n
        let trimmed = u.trimEnd(body, max(descEnd, body))
        task.description = body..<max(trimmed, body)
        task.fields.sort { $0.range.lowerBound < $1.range.lowerBound }
        return task
    }

    /// The order in which field patterns are tried at the end of the line.
    private static let fieldOrder: [Field] = [
        .due, .scheduled, .start, .created, .done, .cancelled, .recurrence, .onCompletion, .dependsOn, .id, .priority,
    ]

    /// `^[ \t>]*(?:[-*+]|[0-9]+[.)])[ \t]+\[([^\]])\](?:[ \t]+|$)` →
    /// (status range, status, end of the match).
    private static func linePrefix(_ u: [UInt16]) -> (Range<Int>, Character, Int)? {
        let n = u.count
        var i = 0
        while i < n && (isWs(u[i]) || u[i] == U.gt) { i += 1 }
        guard i < n else { return nil }
        if u[i] == U.dash || u[i] == U.star || u[i] == U.plus {
            i += 1
        } else if isAsciiDigit(u[i]) {
            while i < n && isAsciiDigit(u[i]) { i += 1 }
            guard i < n, u[i] == U.dot || u[i] == U.rparen else { return nil }
            i += 1
        } else {
            return nil
        }
        let ws = i
        while i < n && isWs(u[i]) { i += 1 }
        guard i > ws, i < n, u[i] == U.lbracket else { return nil }
        i += 1
        guard i < n else { return nil }
        let (c, len) = u.scalar(at: i, end: n)
        guard c != UInt32(U.rbracket) else { return nil }
        let statusRange = i..<i + len
        i += len
        guard i < n, u[i] == U.rbracket else { return nil }
        i += 1
        if i < n {
            guard isWs(u[i]) else { return nil }
            while i < n && isWs(u[i]) { i += 1 }
        }
        return (statusRange, Character(Unicode.Scalar(c) ?? "\u{FFFD}"), i)
    }

    /// `(?:^|\s)(\^([A-Za-z0-9-]+))$` in `u[s..<e]` → (`^id` range, id start).
    private static func blockIdMatch(_ u: [UInt16], _ s: Int, _ e: Int) -> (Range<Int>, Int)? {
        var k = e
        while k > s && (isAsciiAlnum(u[k - 1]) || u[k - 1] == U.dash) { k -= 1 }
        guard k < e, k > s, u[k - 1] == U.caret else { return nil }
        let caret = k - 1
        guard caret == s || isWhitespace(u.scalar(before: caret, start: s).0) else { return nil }
        return (caret..<e, k)
    }

    /// `(?:^|\s)(#[^\s!@#$%^&*(),.?":{}|<>]+)$` in `u[s..<e]` → start of the tag.
    private static func trailingTag(_ u: [UInt16], _ s: Int, _ e: Int) -> Int? {
        var k = e
        while k > s {
            let (c, l) = u.scalar(before: k, start: s)
            if !isTagChar(c) { break }
            k -= l
        }
        guard k < e, k > s, u[k - 1] == U.hash else { return nil }
        let hash = k - 1
        guard hash == s || isWhitespace(u.scalar(before: hash, start: s).0) else { return nil }
        return hash
    }

    /// `[^\s!@#$%^&*(),.?":{}|<>]`
    private static func isTagChar(_ c: UInt32) -> Bool {
        if isWhitespace(c) { return false }
        switch c {
        case 0x21, 0x40, 0x23, 0x24, 0x25, 0x5E, 0x26, 0x2A, 0x28, 0x29, 0x2C, 0x2E, 0x3F, 0x22, 0x3A, 0x7B, 0x7D, 0x7C,
            0x3C, 0x3E:
            return false
        default:
            return true
        }
    }

    /// Matches the pattern of `field` at the end of `u[s..<e]` →
    /// (whole match, value). The patterns, all anchored at the end:
    ///
    ///     dates        [emoji]\x{FE0F}? *(\d{4}-\d{2}-\d{2})$
    ///     recurrence   🔁\x{FE0F}? *([a-zA-Z0-9, !]*[a-zA-Z0-9!])$
    ///     on completion 🏁\x{FE0F}? *([a-zA-Z]+)$
    ///     depends on   ⛔\x{FE0F}? *([a-zA-Z0-9_-]+(?: *, *[a-zA-Z0-9_-]+)*)$
    ///     id           🆔\x{FE0F}? *([a-zA-Z0-9_-]+)$
    ///     priority     [🔺⏫🔼🔽⏬]\x{FE0F}?()$
    ///
    /// `\d` is any Unicode decimal digit, as in the `regex` crate.
    private static func fieldMatch(_ field: Field, _ u: [UInt16], _ s: Int, _ e: Int) -> (Range<Int>, Range<Int>)? {
        switch field {
        case .due: return dateField(u, s, e, [0x1F4C5, 0x1F4C6, 0x1F5D3])  // 📅 📆 🗓
        case .scheduled: return dateField(u, s, e, [0x23F3, 0x231B])  // ⏳ ⌛
        case .start: return dateField(u, s, e, [0x1F6EB])  // 🛫
        case .created: return dateField(u, s, e, [0x2795])  // ➕
        case .done: return dateField(u, s, e, [0x2705])  // ✅
        case .cancelled: return dateField(u, s, e, [0x274C])  // ❌
        case .recurrence:
            // The run of class characters reaching the end holds both ` *`
            // and the value.
            var r = e
            while r > s && isRecurrenceChar(u[r - 1]) { r -= 1 }
            let last = u[e - 1]
            guard r < e, isAsciiAlnum(last) || last == U.bang else { return nil }
            guard let start = emojiBefore(u, s, r, [0x1F501]) else { return nil }  // 🔁
            var vs = r
            while vs < e && u[vs] == U.space { vs += 1 }
            return (start..<e, vs..<e)
        case .onCompletion:
            var vs = e
            while vs > s && isAsciiAlpha(u[vs - 1]) { vs -= 1 }
            guard vs < e else { return nil }
            var k = vs
            while k > s && u[k - 1] == U.space { k -= 1 }
            guard let start = emojiBefore(u, s, k, [0x1F3C1]) else { return nil }  // 🏁
            return (start..<e, vs..<e)
        case .dependsOn:
            var r = e
            while r > s && (isIdChar(u[r - 1]) || u[r - 1] == U.space || u[r - 1] == U.comma) { r -= 1 }
            guard r < e, let start = emojiBefore(u, s, r, [0x26D4]) else { return nil }  // ⛔
            var vs = r
            while vs < e && u[vs] == U.space { vs += 1 }
            // id( *, *id)*
            var k = vs
            func id() -> Bool {
                let a = k
                while k < e && isIdChar(u[k]) { k += 1 }
                return k > a
            }
            guard id() else { return nil }
            while k < e {
                while k < e && u[k] == U.space { k += 1 }
                guard k < e, u[k] == U.comma else { return nil }
                k += 1
                while k < e && u[k] == U.space { k += 1 }
                guard id() else { return nil }
            }
            return (start..<e, vs..<e)
        case .id:
            var vs = e
            while vs > s && isIdChar(u[vs - 1]) { vs -= 1 }
            guard vs < e else { return nil }
            var k = vs
            while k > s && u[k - 1] == U.space { k -= 1 }
            guard let start = emojiBefore(u, s, k, [0x1F194]) else { return nil }  // 🆔
            return (start..<e, vs..<e)
        case .priority:
            var k = e
            if u[k - 1] == U.vs16 { k -= 1 }
            guard k > s else { return nil }
            let (c, l) = u.scalar(before: k, start: s)
            guard [0x1F53A, 0x23EB, 0x1F53C, 0x1F53D, 0x23EC].contains(c) else { return nil }
            return (k - l..<e, e..<e)
        }
    }

    /// `[emoji]\x{FE0F}? *(\d{4}-\d{2}-\d{2})$`
    private static func dateField(_ u: [UInt16], _ s: Int, _ e: Int, _ emojis: [UInt32]) -> (Range<Int>, Range<Int>)? {
        // The date, scanned backwards: dd-dd-dddd.
        var k = e
        for digit in [true, true, false, true, true, false, true, true, true, true] {
            guard k > s else { return nil }
            let (c, l) = u.scalar(before: k, start: s)
            if digit ? !isDecimalDigit(c) : c != UInt32(U.dash) { return nil }
            k -= l
        }
        let vs = k
        while k > s && u[k - 1] == U.space { k -= 1 }
        guard let start = emojiBefore(u, s, k, emojis) else { return nil }
        return (start..<e, vs..<e)
    }

    /// The start of `emoji\x{FE0F}?` ending at `k`, if one of `emojis` is there.
    private static func emojiBefore(_ u: [UInt16], _ s: Int, _ k: Int, _ emojis: [UInt32]) -> Int? {
        var k = k
        if k > s && u[k - 1] == U.vs16 { k -= 1 }
        guard k > s else { return nil }
        let (c, l) = u.scalar(before: k, start: s)
        return emojis.contains(c) ? k - l : nil
    }

    /// `[a-zA-Z0-9, !]`
    private static func isRecurrenceChar(_ c: UInt16) -> Bool {
        isAsciiAlnum(c) || c == U.comma || c == U.space || c == U.bang
    }

    /// `[a-zA-Z0-9_-]`
    private static func isIdChar(_ c: UInt16) -> Bool {
        isAsciiAlnum(c) || c == U.underscore || c == U.dash
    }

    /// `text.split(sep).map(str::trim)`
    private static func splitTrimmed(_ u: [UInt16], _ r: Range<Int>, by sep: UInt16) -> [String] {
        var out: [String] = []
        var a = r.lowerBound
        for k in r.lowerBound...r.upperBound where k == r.upperBound || u[k] == sep {
            let t = u.trim(a, k)
            out.append(u.string(t.lowerBound, t.upperBound))
            a = k + 1
        }
        return out
    }

    // ----- plain text and tags ----------------------------------------------

    /// A description as plain text, the way Live Preview shows it: Markdown
    /// marks dropped (`**`, `[[…|`, `](url)`…), links by their text, comments
    /// and block ids removed, whitespace collapsed.
    public static func plainText(_ description: String) -> String {
        var text = Array("- [ ] ".utf16)
        for c in description.utf16 { text.append(c == U.lf || c == U.cr ? U.space : c) }
        let doc = Markdown.parse(utf16: text)
        let line = doc.lines[0]
        var hidden: [Range<Int>] = []
        for inline in line.inlines {
            switch inline.kind {
            case .comment, .blockId: hidden.append(inline.range)
            default: hidden.append(contentsOf: inline.marks)
            }
        }
        var out: [UInt16] = []
        for i in line.content where !hidden.contains(where: { $0.contains(i) }) {
            out.append(text[i])
        }
        return String(decoding: collapseWhitespace(out), as: UTF16.self)
    }

    /// `#tags` in a text, in order (`(?:^|\s)(#[^\s!@#$%^&*(),.?":{}|<>]+)`).
    public static func tags(_ text: String) -> [String] {
        let u = Array(text.utf16)
        let n = u.count
        var out: [String] = []
        var i = 0
        while i < n {
            // A match starts at `i`: `^#…` or `\s#…`.
            var hash = -1
            let (c, l) = u.scalar(at: i, end: n)
            if i == 0 && u[i] == U.hash {
                hash = i
            } else if isWhitespace(c) && i + l < n && u[i + l] == U.hash {
                hash = i + l
            }
            if hash >= 0 {
                var k = hash + 1
                while k < n {
                    let (t, tl) = u.scalar(at: k, end: n)
                    if !isTagChar(t) { break }
                    k += tl
                }
                if k > hash + 1 {
                    out.append(u.string(hash, k))
                    i = k
                    continue
                }
            }
            i += l
        }
        return out
    }

    // ----- editing ----------------------------------------------------------

    /// A task line that can be edited field by field.
    public struct TaskLine: Sendable, Hashable {
        /// The current line text.
        public private(set) var text: String
        /// The parsed task, kept in step with `text`.
        public private(set) var task: Task
        private var units: [UInt16]

        /// `nil` if `line` is not a task line.
        public init?(_ line: String) {
            let u = Array(line.utf16)
            guard let t = Tasks.parseTask(utf16: u) else { return nil }
            text = line
            task = t
            units = u
        }

        /// Rust `TaskLine::parse`.
        public static func parse(_ line: String) -> TaskLine? { TaskLine(line) }

        /// The text of the description.
        public var description: String {
            units.string(task.description.lowerBound, task.description.upperBound)
        }

        /// Replace a UTF-16 range of the line. An edit that would stop the
        /// line from being a task line is ignored (the Rust code panics).
        private mutating func replace(_ range: Range<Int>, with s: String) {
            var u = units
            u.replaceSubrange(range, with: s.utf16)
            guard let t = Tasks.parseTask(utf16: u) else { return }
            units = u
            text = String(decoding: u, as: UTF16.self)
            task = t
        }

        /// Put `status` in the box (only its first Unicode scalar).
        public mutating func setStatus(_ status: Character) {
            guard let first = status.unicodeScalars.first else { return }
            replace(task.statusRange, with: String(first))
        }

        /// Take a new plain-text title (from Reminders, which shows titles
        /// without Markdown) without losing more of the description than
        /// needed: text added before or after the old title keeps the old
        /// Markdown (links, emphasis), and the note's `#tags` are always kept.
        public mutating func setTitle(_ title: String) {
            let raw = description
            let old = Array(Tasks.plainText(raw).utf16)
            let new = collapseWhitespace(Array(title.utf16))
            if new == old { return }
            var next: [UInt16]
            if !old.isEmpty && new.starts(with: old) {
                next = Array(raw.utf16) + new[old.count...]
            } else if !old.isEmpty && new.count >= old.count && Array(new[(new.count - old.count)...]) == old {
                next = Array(new[..<(new.count - old.count)]) + Array(raw.utf16)
            } else {
                next = new
            }
            let have = Tasks.tags(String(decoding: next, as: UTF16.self))
            for tag in Tasks.tags(raw) where !have.contains(where: { sameBytes($0, tag) }) {
                next.append(U.space)
                next.append(contentsOf: tag.utf16)
            }
            setDescription(String(decoding: next, as: UTF16.self))
        }

        /// Replace the description, keeping every field. The new text is put
        /// on one line, and a trailing part that would read as a field stays
        /// text.
        public mutating func setDescription(_ text: String) {
            // One line, and nothing that would read as a trailing field.
            let u = Array(text.utf16)
            var clean: [UInt16] = []
            var a = 0
            for k in 0...u.count where k == u.count || u[k] == U.lf || u[k] == U.cr {
                let t = u.trim(a, k)
                if !t.isEmpty {
                    if !clean.isEmpty { clean.append(U.space) }
                    clean.append(contentsOf: u[t])
                }
                a = k + 1
            }
            let probe = Array("- [ ] ".utf16) + clean
            if let t = Tasks.parseTask(utf16: probe) {
                clean = Array(probe[t.description])
            }
            let r = task.description
            // Keep one space between the description and what follows.
            let afterEmpty = r.upperBound >= units.count
            let pad =
                !afterEmpty && !isWhitespace(units.scalar(at: r.upperBound, end: units.count).0) ? [U.space] : []
            // `- [ ]` at the very end of the line has no space after the box
            // yet; the Rust code panics here (the edited line is no longer a
            // task), Swift adds the space.
            let lead =
                !clean.isEmpty && r.lowerBound > 0 && !isWhitespace(units.scalar(before: r.lowerBound, start: 0).0)
                ? [U.space] : []
            replace(r, with: String(decoding: lead + clean + pad, as: UTF16.self))
        }

        /// Set or remove a date field.
        public mutating func setDate(_ field: DateField, _ date: LocalDate?) {
            switch (task.span(field.field), date) {
            case (let span?, let d?): replace(span.value, with: d.description)
            case (let span?, nil): remove(span.range)
            case (nil, let d?): insertField(field.field, "\(field.emoji) \(d.description)")
            case (nil, nil): break
            }
        }

        /// Set, change or remove (`.none`) the priority emoji.
        public mutating func setPriority(_ priority: Priority) {
            switch (task.span(.priority), priority.emoji) {
            case (let span?, let e?): replace(span.range, with: e)
            case (let span?, nil): remove(span.range)
            case (nil, let e?): insertField(.priority, e)
            case (nil, nil): break
            }
        }

        /// Set or remove the block id (`^id`, always the last token).
        public mutating func setBlockId(_ id: String?) {
            switch (task.blockRange, id) {
            case (let r?, let id?): replace(r, with: "^\(id)")
            case (let r?, nil): remove(r)
            case (nil, let id?):
                let end = units.trimEnd(0, units.count)
                let endsWithSpace = end > 0 && isWhitespace(units.scalar(before: end, start: 0).0)
                let sep = endsWithSpace || end == 0 ? "" : " "
                replace(end..<units.count, with: "\(sep)^\(id)")
            case (nil, nil): break
            }
        }

        /// The planned day: the scheduled date, otherwise the due date.
        public var day: LocalDate? { task.day }

        /// Plan the task for `day`, changing whichever date makes its day (the
        /// scheduled date if present, otherwise the due date; a task with
        /// neither gets a scheduled date). `nil` removes both.
        public mutating func setDay(_ day: LocalDate?) {
            guard let d = day else {
                setDate(.scheduled, nil)
                setDate(.due, nil)
                return
            }
            if task.scheduled != nil || task.span(.scheduled) != nil {
                setDate(.scheduled, d)
            } else if task.span(.due) != nil {
                setDate(.due, d)
            } else {
                setDate(.scheduled, d)
            }
        }

        /// Check the task off or reopen it. A task with Tasks fields gets (or
        /// loses) a done date, as the plugin does.
        public mutating func setDone(_ done: Bool, on: LocalDate) {
            let fields = task.hasTasksFields
            if done {
                setStatus("x")
                if fields {
                    setDate(.cancelled, nil)
                    setDate(.done, on)
                }
            } else {
                reopen()
            }
        }

        /// Back to open, without a done or cancelled date.
        public mutating func reopen() {
            setStatus(" ")
            setDate(.done, nil)
            setDate(.cancelled, nil)
        }

        /// Mark the task cancelled (`[-]`); a task with Tasks fields gets a
        /// cancelled date.
        public mutating func cancel(on: LocalDate) {
            setStatus("-")
            setDate(.done, nil)
            if task.hasTasksFields {
                setDate(.cancelled, on)
            }
        }

        /// The next occurrence of a recurring task, as a new open line (dates
        /// moved by the rule, no done date, no block id), like the plugin
        /// writes it above the completed one. `nil` if the task doesn't recur
        /// or the rule isn't understood.
        public func nextOccurrence(today: LocalDate) -> String? {
            guard let text = task.recurrence, let rule = Recurrence(text) else { return nil }
            let t = task
            let reference = t.due ?? t.scheduled ?? t.start
            var next = self
            next.setBlockId(nil)
            next.setStatus(" ")
            next.setDate(.done, nil)
            next.setDate(.cancelled, nil)
            if t.created != nil {
                next.setDate(.created, today)
            }
            if let reference {
                let base = rule.whenDone ? today : reference
                guard let newRef = rule.next(after: base) else { return nil }
                let shift = newRef.days(since: reference)
                for field in [DateField.start, .scheduled, .due] {
                    if let d = t.date(field) {
                        guard let moved = d.adding(days: shift) else { return nil }
                        next.setDate(field, moved)
                    }
                }
            }
            return next.text
        }

        /// Complete the task the way the plugin does: check it off with a
        /// done date and, if it recurs, return the next occurrence to insert
        /// above it. With `🏁 delete` the completed line itself goes (`line`
        /// is `nil`).
        public func complete(on: LocalDate) -> Completion {
            var line = self
            let next = line.nextOccurrence(today: on)
            line.setDone(true, on: on)
            let delete = line.task.onCompletion == "delete" && line.task.recurrence != nil
            return Completion(line: delete ? nil : line.text, next: next)
        }

        private mutating func remove(_ range: Range<Int>) {
            // Take the whitespace in front of it along, but nothing of the description.
            let start = min(max(units.trimEnd(0, range.lowerBound), task.description.upperBound), range.lowerBound)
            replace(start..<range.upperBound, with: "")
        }

        /// Insert `token` (emoji + value) where the plugin's order puts it.
        private mutating func insertField(_ field: Field, _ token: String) {
            let t = task
            if let after = t.fields.first(where: { $0.field > field }) {
                // Before the first field that comes later in the canonical order.
                let at = after.range.lowerBound
                replace(at..<at, with: "\(token) ")
                return
            }
            let at = t.fields.max(by: { $0.range.upperBound < $1.range.upperBound })?.range.upperBound ?? t.description.upperBound
            let before = at == 0 || isWhitespace(units.scalar(before: at, start: 0).0)
            let sep = before ? "" : " "
            let after = at >= units.count || isWhitespace(units.scalar(at: at, end: units.count).0)
            replace(at..<at, with: "\(sep)\(token)\(after ? "" : " ")")
        }
    }

    // ----- recurrence -------------------------------------------------------

    /// A recurrence rule such as `every 2 weeks`, `every weekday`,
    /// `every monday, thursday`, `every month on the 15th`, optionally
    /// followed by `when done`.
    public struct Recurrence: Sendable, Hashable {
        /// The interval.
        public var kind: RecurrenceKind
        /// `when done`: the next occurrence counts from the completion day.
        public var whenDone: Bool

        /// A rule from its parts.
        public init(kind: RecurrenceKind, whenDone: Bool) {
            self.kind = kind
            self.whenDone = whenDone
        }

        /// Parse a rule; `nil` if it isn't understood (Rust `Recurrence::parse`).
        public init?(_ rule: String) {
            let lower = rule.trimmingWhitespace().lowercased()
            var rest: String
            let whenDone: Bool
            if lower.hasSuffixBytes("when done") {
                rest = String(lower.utf8.dropLast(9))!.trimmingWhitespace()
                whenDone = true
            } else {
                rest = lower
                whenDone = false
            }
            guard rest.hasPrefixBytes("every") else { return nil }
            rest = String(rest.utf8.dropFirst(5))!.trimmingWhitespace()
            var n: UInt32 = 1
            if let space = rest.utf8.firstIndex(of: 0x20) {
                let num = String(rest[..<space])
                let tail = String(rest[rest.utf8.index(after: space)...])
                if let v = parseU32(num) {
                    n = v
                    rest = tail.trimmingWhitespace()
                } else if num == "other" {
                    n = 2
                    rest = tail.trimmingWhitespace()
                }
            }
            if n == 0 { return nil }
            let unit: String, on: String?
            if let r = rest.range(ofBytes: " on ") {
                unit = String(rest[..<r.lowerBound]).trimmingWhitespace()
                on = String(rest[r.upperBound...]).trimmingWhitespace()
            } else {
                unit = rest
                on = nil
            }
            let count = Int(n)
            let kind: RecurrenceKind
            switch (unit, on) {
            case ("day", nil), ("days", nil): kind = .days(count)
            case ("week", nil), ("weeks", nil): kind = .weeks(count)
            case ("week", let days?), ("weeks", let days?):
                guard let list = weekdayList(days) else { return nil }
                kind = .weekdays(list)
            case ("month", nil), ("months", nil): kind = .months(count)
            case ("month", let day?), ("months", let day?):
                var d = day
                while d.hasPrefixBytes("the") { d = String(d.utf8.dropFirst(3))! }
                d = d.trimmingWhitespace()
                let digits = String(decoding: d.utf8.prefix(while: { $0 >= 0x30 && $0 <= 0x39 }), as: UTF8.self)
                guard let v = parseU32(digits), v >= 1, v <= 31 else { return nil }
                kind = .monthDay(count, Int(v))
            case ("year", nil), ("years", nil): kind = .years(count)
            case ("weekday", nil) where n == 1:
                kind = .weekdays([.monday, .tuesday, .wednesday, .thursday, .friday])
            case (let days, nil) where n == 1:
                guard let list = weekdayList(days) else { return nil }
                kind = .weekdays(list)
            default:
                return nil
            }
            self.init(kind: kind, whenDone: whenDone)
        }

        /// The first occurrence after `from`.
        public func next(after from: LocalDate) -> LocalDate? {
            switch kind {
            case .days(let n): return from.adding(days: n)
            case .weeks(let n): return from.adding(days: n * 7)
            case .months(let n): return from.adding(months: n)
            case .monthDay(let n, let day):
                let month = from.withDayClamped(1)
                var candidate = month.withDayClamped(day)
                if candidate <= from {
                    guard let later = month.adding(months: n) else { return nil }
                    candidate = later.withDayClamped(day)
                }
                return candidate
            case .years(let n): return from.adding(months: n * 12)
            case .weekdays(let days):
                for i in 1...7 {
                    guard let d = from.adding(days: i) else { return nil }
                    if days.contains(d.weekday) { return d }
                }
                return nil
            }
        }
    }

    /// The interval of a `Recurrence`.
    public enum RecurrenceKind: Sendable, Hashable {
        /// Every N days.
        case days(Int)
        /// Every N weeks.
        case weeks(Int)
        /// Every N months (clamped to the month's end).
        case months(Int)
        /// Every N months on a fixed day of the month (clamped to the month's end).
        case monthDay(Int, Int)
        /// Every N years.
        case years(Int)
        /// The next of these weekdays.
        case weekdays([Weekday])
    }

    private static func weekday(_ word: String) -> Weekday? {
        var w = word.trimmingWhitespace()
        while w.utf8.last == 0x73 { w = String(w.utf8.dropLast())! }  // trim_end_matches('s')
        switch w {
        case "monday", "mon": return .monday
        case "tuesday", "tue", "tues": return .tuesday
        case "wednesday", "wed": return .wednesday
        case "thursday", "thu", "thurs": return .thursday
        case "friday", "fri": return .friday
        case "saturday", "sat": return .saturday
        case "sunday", "sun": return .sunday
        default: return nil
        }
    }

    private static func weekdayList(_ s: String) -> [Weekday]? {
        var days: [Weekday] = []
        let words = s.unicodeScalars.split(omittingEmptySubsequences: false, whereSeparator: { $0 == "," || $0 == " " })
        for scalars in words {
            let word = String(String.UnicodeScalarView(scalars))
            let w = word.trimmingWhitespace()
            if w.isEmpty || w == "and" { continue }
            guard let d = weekday(word) else { return nil }
            days.append(d)
        }
        return days.isEmpty ? nil : days
    }
}

/// Rust `str::parse::<u32>()`: optional `+`, ASCII digits, no overflow.
private func parseU32(_ s: String) -> UInt32? {
    var u = Substring(s).utf8[...]
    if u.first == 0x2B { u = u.dropFirst() }
    guard !u.isEmpty else { return nil }
    var v: UInt32 = 0
    for c in u {
        guard c >= 0x30 && c <= 0x39 else { return nil }
        let (m, o1) = v.multipliedReportingOverflow(by: 10)
        let (a, o2) = m.addingReportingOverflow(UInt32(c - 0x30))
        if o1 || o2 { return nil }
        v = a
    }
    return v
}

extension String {
    /// Rust `str::trim` (Unicode `White_Space`, scalar by scalar).
    func trimmingWhitespace() -> String {
        let u = Array(utf16)
        let r = u.trim(0, u.count)
        return u.string(r.lowerBound, r.upperBound)
    }

    /// Byte-wise prefix test (Rust `starts_with`).
    func hasPrefixBytes(_ p: String) -> Bool { utf8.starts(with: p.utf8) }

    /// Byte-wise suffix test (Rust `ends_with`).
    func hasSuffixBytes(_ p: String) -> Bool { utf8.reversed().starts(with: p.utf8.reversed()) }

    /// Byte-wise search for `p` (Rust `find` / `split_once`).
    func range(ofBytes p: String) -> Range<String.Index>? {
        let hay = Array(utf8), needle = Array(p.utf8)
        guard !needle.isEmpty, hay.count >= needle.count else { return nil }
        for i in 0...(hay.count - needle.count) where hay[i..<i + needle.count].elementsEqual(needle) {
            let a = utf8.index(startIndex, offsetBy: i)
            let b = utf8.index(a, offsetBy: needle.count)
            return a..<b
        }
        return nil
    }
}
