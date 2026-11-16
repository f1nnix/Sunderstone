// Every task in the vault, kept up to date cheaply: a file is only read
// again when its stamp changed (Rust `tasks/index.rs`).

public import Foundation
public import SafireCore
public import SafireMarkdown

/// One task line of a note.
public struct TaskItem: Sendable, Hashable {
    /// The note.
    public var url: URL
    /// Zero-based line number in the file.
    public var line: Int
    /// The whole line as it is in the file (without its newline).
    public var raw: String
    /// The parsed task; its ranges are UTF-16 offsets into `raw`.
    public var task: Tasks.Task
    /// The description as plain text.
    public var title: String

    public init(url: URL, line: Int, raw: String, task: Tasks.Task, title: String) {
        self.url = url
        self.line = line
        self.raw = raw
        self.task = task
        self.title = title
    }

    /// The day it is planned for: ⏳ scheduled, else 📅 due.
    public var day: LocalDate? { task.day }

    /// Not done and not cancelled.
    public var isOpen: Bool { task.isOpen }

    /// The `^id` without the caret.
    public var blockID: String? { task.blockId }
}

/// What the index knows about one file.
public enum TaskFileState: Sendable, Equatable {
    case parsed(stamp: Stamp, tasks: [TaskItem], properties: Properties)
    /// Exists but couldn't be read (permissions, not UTF-8).
    case unreadable
}

/// The tasks of every note in the vault. A value type: refresh a copy on a
/// background thread and hand it back to the UI.
public struct TaskIndex: Sendable {
    /// The property that marks a checklist note (`checklist: true`).
    public static let checklistProperty = "checklist"

    /// Path key → state.
    private var files: [String: TaskFileState] = [:]
    /// The keys in path order, so `tasks` comes out sorted by note and line.
    private var order: [String] = []

    public init() {}

    /// Task lines of a note: list items with a box, outside code blocks,
    /// `%%` comments and frontmatter; quoted items count.
    public static func parseTasks(url: URL, text: String) -> [TaskItem] {
        let u = Array(text.utf16)
        guard mayHaveTasks(u) else { return [] }
        let doc = Markdown.parse(utf16: u)
        var out: [TaskItem] = []
        for (ix, line) in doc.lines.enumerated() {
            guard let list = line.list, list.task != nil else { continue }
            let raw = Array(u[line.range])
            guard let task = Tasks.parseTask(utf16: raw) else { continue }
            let title = Tasks.plainText(String(decoding: raw[task.description], as: UTF16.self))
            out.append(TaskItem(url: url, line: ix, raw: String(decoding: raw, as: UTF16.self), task: task, title: title))
        }
        return out
    }

    /// The prefilter `(?m)^[ \t>]*(?:[-*+]|[0-9]+[.)])[ \t]+\[[^\]]\]`: notes
    /// without a match have no tasks and aren't parsed.
    static func mayHaveTasks(_ u: [UInt16]) -> Bool {
        let n = u.count
        func blank(_ c: UInt16) -> Bool { c == 0x20 || c == 0x09 }
        func digit(_ c: UInt16) -> Bool { c >= 0x30 && c <= 0x39 }
        var start = 0
        while start <= n {
            var k = start
            while k < n && (blank(u[k]) || u[k] == 0x3E) { k += 1 }
            var ok = false
            if k < n && (u[k] == 0x2D || u[k] == 0x2A || u[k] == 0x2B) {
                k += 1
                ok = true
            } else if k < n && digit(u[k]) {
                while k < n && digit(u[k]) { k += 1 }
                if k < n && (u[k] == 0x2E || u[k] == 0x29) {
                    k += 1
                    ok = true
                }
            }
            if ok && k < n && blank(u[k]) {
                while k < n && blank(u[k]) { k += 1 }
                // `\[`, one character that isn't `]`, `\]`.
                if k + 1 < n && u[k] == 0x5B && u[k + 1] != 0x5D {
                    let pair = UTF16.isLeadSurrogate(u[k + 1]) && k + 2 < n && UTF16.isTrailSurrogate(u[k + 2])
                    let close = k + (pair ? 3 : 2)
                    if close < n && u[close] == 0x5D { return true }
                }
            }
            // Next line.
            var e = start
            while e < n && u[e] != 0x0A { e += 1 }
            start = e + 1
        }
        return false
    }

    /// Bring the index in line with `notes` (every note in the vault): files
    /// no longer listed are dropped, changed ones re-read. Returns whether
    /// anything changed (tasks or properties).
    @discardableResult
    public mutating func refresh(_ notes: [URL]) -> Bool {
        let wanted = Set(notes.map(pathKey))
        let before = files.count
        files = files.filter { wanted.contains($0.key) }
        var changed = files.count != before
        for url in notes {
            changed = refreshOne(url, pathKey(url)) || changed
        }
        order = files.keys.sorted(by: pathPrecedes)
        return changed
    }

    /// Re-read one file if its stamp changed (or drop it if it is gone).
    /// Returns whether its tasks or properties changed.
    @discardableResult
    public mutating func refreshFile(_ url: URL) -> Bool {
        let key = pathKey(url)
        let had = files[key] != nil
        let changed = refreshOne(url, key)
        if had != (files[key] != nil) {
            order = files.keys.sorted(by: pathPrecedes)
        }
        return changed
    }

    private mutating func refreshOne(_ url: URL, _ key: String) -> Bool {
        guard let stamp = try? Stamp.of(url) else {
            return files.removeValue(forKey: key) != nil
        }
        if case .parsed(let old, _, _)? = files[key], old == stamp {
            return false
        }
        let state: TaskFileState
        do {
            let file = try Disk.readNote(url)
            state = file.lossy
                ? .unreadable
                : .parsed(stamp: file.stamp, tasks: TaskIndex.parseTasks(url: url, text: file.text), properties: parseProperties(file.text))
        } catch {
            if !FileManager.default.fileExists(atPath: key) {
                return files.removeValue(forKey: key) != nil
            }
            state = .unreadable
        }
        let changed: Bool
        switch (files[key], state) {
        case (.parsed(_, let a, let pa)?, .parsed(_, let b, let pb)): changed = a != b || pa != pb
        case (.unreadable?, .unreadable): changed = false
        default: changed = true
        }
        files[key] = state
        return changed
    }

    /// Every task, by note path and line.
    public var tasks: [TaskItem] {
        order.flatMap { fileTasks(key: $0) }
    }

    /// The note's properties (frontmatter), if it was read.
    public func properties(_ url: URL) -> Properties? {
        if case .parsed(_, _, let props)? = files[pathKey(url)] { return props }
        return nil
    }

    /// The note is marked `checklist: true`: its boxes are a list to tick
    /// off, not tasks to plan.
    public func isChecklist(_ url: URL) -> Bool {
        properties(url)?.isTrue(TaskIndex.checklistProperty) ?? false
    }

    public func state(_ url: URL) -> TaskFileState? {
        files[pathKey(url)]
    }

    func state(path: String) -> TaskFileState? {
        files[path]
    }

    /// The tasks of one note, by line.
    public func fileTasks(_ url: URL) -> [TaskItem] {
        fileTasks(key: pathKey(url))
    }

    private func fileTasks(key: String) -> [TaskItem] {
        if case .parsed(_, let tasks, _)? = files[key] { return tasks }
        return []
    }

    /// Tasks by block id, each list in (path, line) order; more than one
    /// entry means the id is duplicated.
    public func byBlockID() -> [String: [TaskItem]] {
        var map: [String: [TaskItem]] = [:]
        for t in tasks {
            if let id = t.blockID { map[id, default: []].append(t) }
        }
        return map
    }

    /// The first task (by path and line) with this block id.
    public func task(withBlockID id: String) -> TaskItem? {
        for key in order {
            if let t = fileTasks(key: key).first(where: { $0.blockID == id }) { return t }
        }
        return nil
    }
}
