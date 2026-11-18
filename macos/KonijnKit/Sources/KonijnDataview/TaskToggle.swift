// Checking off a task found in a Dataview result: the Rust workspace's
// `ToggleTaskIn` path (src/workspace.rs) over `tasks::edit::edit_file` with a
// line locator (src/tasks/edit.rs): read → locate → edit → compare-and-swap
// write, so a change never clobbers one made meanwhile by another program.

public import Foundation
public import KonijnMarkdown
import KonijnCore

extension Dataview {
    /// What toggling does to a task.
    enum TaskEdit: Sendable, Equatable {
        /// Check off (with ✅ for a task with Tasks fields); a recurring task
        /// gets its next occurrence above. An already closed task stays.
        case complete(LocalDate)
        /// Back to open, without a done or cancelled date.
        case reopen
    }

    /// Why a task couldn't be toggled.
    public struct TaskEditError: Error, Equatable, CustomStringConvertible {
        public var description: String
    }

    /// Toggle the task that read `raw` at `line` (0-based) in the note at
    /// `url`: complete it (on `today`) if it is open, reopen it if not.
    /// The line is found again by its text if lines moved (when exactly one
    /// task line reads `raw`). Returns whether the task was found; the note
    /// is written only if it changed. Throws for unreadable or non-UTF-8
    /// notes and when the note keeps changing under the edit.
    @discardableResult
    public static func toggleTask(in url: URL, line: Int, raw: String, today: LocalDate = .today()) throws -> Bool {
        guard let task = Tasks.parseTask(raw) else { return false }
        return try editTask(in: url, line: line, raw: raw, task.isOpen ? .complete(today) : .reopen)
    }

    /// Rust `edit_file` with one `Locator::Line` request.
    static func editTask(in url: URL, line: Int, raw: String, _ edit: TaskEdit) throws -> Bool {
        for _ in 0..<4 {
            let file = try Disk.readNote(url)
            if file.lossy { throw TaskEditError(description: "the note isn’t valid UTF-8") }
            guard let ix = locateTask(file.text, line: line, raw: raw) else { return false }
            var lines = file.text.rustSplit("\n")
            guard var task = Tasks.TaskLine(lines[ix]) else { return false }
            var above: [String] = []
            var keep = true
            switch edit {
            case .complete(let on):
                if task.task.isOpen {
                    let done = task.complete(on: on)
                    if let next = done.next { above.append(next) }
                    if let l = done.line, let parsed = Tasks.TaskLine(l) {
                        task = parsed
                    } else {
                        keep = false
                    }
                }
            case .reopen:
                task.reopen()
            }
            var replacement = above
            if keep { replacement.append(task.text) }
            lines.replaceSubrange(ix...ix, with: replacement)
            let text = lines.joined(separator: "\n")
            if text.utf8.elementsEqual(file.text.utf8) { return true }
            // Compare and swap: only write over the version that was read.
            if try Stamp.of(url) != file.stamp { continue }
            try Disk.writeNote(url, text: text, format: file.format)
            return true
        }
        throw TaskEditError(description: "the note keeps changing")
    }

    /// The task line that read `raw` at `line`, else the only task line
    /// that reads `raw` (Rust `locate`, `parse_tasks`: list items with a
    /// box, outside code, comments and frontmatter).
    static func locateTask(_ text: String, line: Int, raw: String) -> Int? {
        let u = Array(text.utf16)
        let doc = Markdown.parse(utf16: u)
        var same: [Int] = []
        for (ix, l) in doc.lines.enumerated() {
            guard let list = l.list, list.task != nil else { continue }
            let r = string(u, l.range)
            guard Tasks.parseTask(utf16: Array(u[l.range])) != nil else { continue }
            if r.utf8.elementsEqual(raw.utf8) {
                if ix == line { return ix }
                same.append(ix)
            }
        }
        return same.count == 1 ? same[0] : nil
    }
}
