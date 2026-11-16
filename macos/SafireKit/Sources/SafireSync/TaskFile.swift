// Changing task lines in note files (Rust `tasks/edit.rs`).
//
// Every change is read → locate → edit → compare-and-swap write: the file
// is only replaced if nobody wrote it since it was read (otherwise the whole
// thing is redone on the fresh contents), so edits never clobber changes
// made by the editor or other programs. The open note picks the change up
// like any external edit (merged with unsaved typing, undoable).

public import Foundation
import SafireCore
public import SafireMarkdown

/// How to find a task line again.
public enum TaskLocator: Sendable, Hashable {
    /// The task with this `^id`.
    case blockID(String)
    /// The line that read `raw` at `line` (zero-based) when it was indexed;
    /// found again by its text if lines moved, as long as that text is
    /// unique in the note.
    case line(Int, raw: String)
}

/// One change to a task line.
public enum TaskEdit: Sendable, Hashable {
    /// Plan for a day (`nil`: unplan). See `Tasks.TaskLine.setDay`.
    case setDay(LocalDate?)
    /// Check off on that day; a recurring task gets its next occurrence on
    /// the line above. Skipped if the task is already done or cancelled.
    case complete(LocalDate)
    /// Back to open.
    case reopen
    /// `[-]`, with a ❌ date for tasks with Tasks fields.
    case cancel(LocalDate)
    /// A plain-text title from Reminders (see `Tasks.TaskLine.setTitle`).
    case setTitle(String)
    case setPriority(Tasks.Priority)
    case setBlockID(String)
}

/// Edits for one task.
public struct TaskEditRequest: Sendable, Hashable {
    public var locator: TaskLocator
    public var edits: [TaskEdit]

    public init(locator: TaskLocator, edits: [TaskEdit]) {
        self.locator = locator
        self.edits = edits
    }

    /// Edits for an indexed task, found again by its line and text (what
    /// the planner and the editor's checkboxes use).
    public init(_ item: TaskItem, _ edits: [TaskEdit]) {
        self.init(locator: .line(item.line, raw: item.raw), edits: edits)
    }

    /// Check an open task off (a recurring one gets its next occurrence),
    /// or reopen a done or cancelled one (Rust planner `toggle_done`).
    public static func toggleDone(_ item: TaskItem, today: LocalDate = SafireTasks.today()) -> TaskEditRequest {
        TaskEditRequest(item, [item.isOpen ? .complete(today) : .reopen])
    }

    /// Plan a task for `day` (`nil`: unplan) and, if `list` is given, into
    /// that Reminders list, which needs a block id: a fresh one (not in
    /// `index`) is added in the same edit if the task has none (Rust planner
    /// `plan`). Apply `request` (if any) with `TaskFile.edit`, then, with a
    /// list, call `SyncEngine.setTaskList(blockID:list:)` with `blockID`.
    public static func plan(_ item: TaskItem, day: LocalDate?, list: String?, index: TaskIndex) -> (
        request: TaskEditRequest?, blockID: String?
    ) {
        var edits: [TaskEdit] = []
        var block = item.blockID
        if list != nil && block == nil {
            let taken = Set(index.byBlockID().keys)
            let id = SafireTasks.newBlockID { taken.contains($0) }
            edits.append(.setBlockID(id))
            block = id
        }
        if item.day != day {
            edits.append(.setDay(day))
        }
        return (edits.isEmpty ? nil : TaskEditRequest(item, edits), block)
    }
}

public enum TaskEditError: Error, Hashable, CustomStringConvertible {
    /// The file isn't valid UTF-8: it is never written back.
    case notUTF8
    /// Four compare-and-swap attempts lost to other writers.
    case keepsChanging

    public var description: String {
        switch self {
        case .notUTF8: "the note isn’t valid UTF-8"
        case .keepsChanging: "the note keeps changing"
        }
    }
}

public enum TaskFile {
    /// Apply `requests` to the note at `url` in one write (line endings and
    /// BOM are kept). Returns, per request, whether its task was found (and
    /// so changed). Blocking file I/O.
    @discardableResult
    public static func edit(_ url: URL, _ requests: [TaskEditRequest]) throws -> [Bool] {
        for _ in 0..<4 {
            let file = try Disk.readNote(url)
            if file.lossy { throw TaskEditError.notUTF8 }
            var text = file.text
            var found = [Bool](repeating: false, count: requests.count)
            for (i, request) in requests.enumerated() {
                guard let ix = locate(url, text, request.locator) else { continue }
                var lines = splitLines(text)
                guard ix < lines.count, var task = Tasks.TaskLine(lines[ix]) else { continue }
                var above: [String] = []
                var keep = true
                for edit in request.edits {
                    switch edit {
                    case .setDay(let day): task.setDay(day)
                    case .complete(let on):
                        if !task.task.isOpen { continue }
                        let done = task.complete(on: on)
                        if let next = done.next { above.append(next) }
                        if let l = done.line, let line = Tasks.TaskLine(l) {
                            task = line
                        } else {
                            keep = false
                        }
                    case .reopen: task.reopen()
                    case .cancel(let on): task.cancel(on: on)
                    case .setTitle(let title): task.setTitle(title)
                    case .setPriority(let p): task.setPriority(p)
                    case .setBlockID(let id): task.setBlockId(id)
                    }
                    if !keep { break }
                }
                var replacement = above
                if keep { replacement.append(task.text) }
                lines.replaceSubrange(ix...ix, with: replacement)
                text = lines.joined(separator: "\n")
                found[i] = true
            }
            if text.utf8.elementsEqual(file.text.utf8) {
                return found
            }
            // Compare and swap: only write over the version we read.
            guard try Stamp.of(url) == file.stamp else { continue }
            try Disk.writeNote(url, text: text, format: file.format)
            return found
        }
        throw TaskEditError.keepsChanging
    }

    static func locate(_ url: URL, _ text: String, _ locator: TaskLocator) -> Int? {
        let tasks = TaskIndex.parseTasks(url: url, text: text)
        switch locator {
        case .blockID(let id):
            return tasks.first { $0.blockID == id }?.line
        case .line(let line, let raw):
            if let t = tasks.first(where: { $0.line == line && $0.raw == raw }) {
                return t.line
            }
            let same = tasks.filter { $0.raw == raw }
            return same.count == 1 ? same[0].line : nil
        }
    }

    /// Lines split at "\n" only (a Swift `Character` split would keep
    /// "\r\n" together).
    static func splitLines(_ text: String) -> [String] {
        text.utf16.split(separator: 0x0A, omittingEmptySubsequences: false).map {
            String(decoding: $0, as: UTF16.self)
        }
    }
}
