// `Safire --reminders-selftest LOG`: run the sync against the real
// Reminders, with a throwaway vault and a throwaway list ("Safire
// Self-Test"), then delete both. Results go to LOG. Only test data is
// created, read or printed; the user's store is never touched (the test
// keeps its links in memory). Rust `tasks/selftest.rs`.

public import Foundation
import SafireMarkdown
import Darwin

public enum RemindersSelfTest {
    /// The throwaway list.
    public static let listTitle = "Safire Self-Test"

    /// Run the self-test and write the log. Blocks for a minute or more
    /// (grace periods, an access prompt): call it off the main thread while
    /// the main thread runs the app (macOS needs it for the prompt).
    public static func run(log: URL) {
        let ek = EventKitBridge()
        var access = ek.remindersAccess()
        if access == .notDetermined {
            access = ek.requestRemindersAccess()
        }
        guard access == .full else {
            write("Reminders access: \(access). Nothing tested.\n", to: log)
            return
        }
        var root = FileManager.default.temporaryDirectory.appending(path: "safire-selftest-\(getpid())")
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        root = URL(filePath: SyncStore.canonicalPath(root))
        let list: ReminderList
        do {
            list = try ek.ensureList(id: nil, title: listTitle)
        } catch {
            write("Couldn't create the test list: \(describe(error))\n", to: log)
            return
        }
        var store = SyncStore(vault: pathKey(root))
        store.list = list.id
        let today = SafireTasks.today()
        let run = Run(ek: ek, root: root, store: store, now: Int64(Date().timeIntervalSince1970), today: today)
        run.scenarios(list: list)
        write(run.log, to: log)
    }

    /// `run(log:)` on a thread of its own.
    public static func runInBackground(log: URL) async {
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            let thread = Thread {
                run(log: log)
                c.resume()
            }
            thread.name = "safire-reminders-selftest"
            thread.start()
        }
    }

    private static func write(_ text: String, to url: URL) {
        try? Data(text.utf8).write(to: url)
    }

    private final class Run {
        let ek: EventKitBridge
        let root: URL
        var store: SyncStore
        var index = TaskIndex()
        var now: Int64
        let today: LocalDate
        var log = ""
        var failures = 0

        init(ek: EventKitBridge, root: URL, store: SyncStore, now: Int64, today: LocalDate) {
            self.ek = ek
            self.root = root
            self.store = store
            self.now = now
            self.today = today
        }

        var noteURL: URL { root.appending(path: "Test.md") }

        func note() -> String {
            (try? String(contentsOf: noteURL, encoding: .utf8)) ?? ""
        }

        func write(_ text: String) {
            try? Data(text.utf8).write(to: noteURL)
        }

        func d(_ n: Int) -> String {
            today.adding(days: n)?.description ?? ""
        }

        func day(_ n: Int) -> LocalDate? {
            today.adding(days: n)
        }

        @discardableResult
        func pass(_ label: String) -> PassReport {
            let report: PassReport
            do {
                report = try SyncPass.run(api: ek, root: root, store: &store, index: &index, now: now, today: today)
            } catch {
                check(label, false, "pass failed: \(describe(error))")
                return PassReport()
            }
            log += "  pass \(label): created \(report.created) updated \(report.updated) deleted \(report.deleted) "
                + "note edits \(report.noteEdits) errors \(report.errors)\n"
            return report
        }

        func check(_ what: String, _ ok: Bool, _ detail: @autoclosure () -> String) {
            if !ok { failures += 1 }
            log += "\(ok ? "PASS" : "FAIL") \(what)\(ok ? "" : " — \(detail())")\n"
        }

        func reminder(_ block: String) -> ReminderData? {
            guard let link = store.links[block] else { return nil }
            let key = ReminderKey(identifier: link.reminder, externalID: link.external, url: nil)
            return (try? ek.get([key]))?.last ?? nil
        }

        func blockOf(_ needle: String) -> String? {
            guard let line = TaskFile.splitLines(note()).first(where: { $0.contains(needle) }),
                let caret = line.lastIndex(of: "^")
            else { return nil }
            return line[line.index(after: caret)...].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        func scenarios(list: ReminderList) {
            log += "Safire Reminders self-test, list “\(list.title)” (\(list.source))\n"

            // 1. Only tasks with a day are mirrored.
            write(
                "# Test\n- [ ] Selftest one ⏳ \(d(1))\n- [ ] Selftest undated\n- [ ] Selftest daily 🔁 every day 📅 \(d(0))\n- [ ] Selftest keep ⏫ 📅 \(d(3))\n"
            )
            var r = pass("1")
            check("three dated tasks become reminders", r.created == 3, "created \(r.created)")
            let one = blockOf("Selftest one") ?? ""
            var rem = reminder(one)
            check(
                "reminder has the title, the day and the link back",
                rem.map { $0.title == "Selftest one" && $0.day == day(1) && $0.url == SafireTasks.url(forBlockID: one) }
                    ?? false,
                "\(String(describing: rem))")
            let keep = blockOf("Selftest keep") ?? ""
            check("priority ⏫ is high", reminder(keep).map { (1...4).contains($0.priority) } ?? false, "")
            r = pass("1b")
            check("a second pass changes nothing", r.created + r.updated + r.noteEdits == 0, "\(r)")

            // 2. Notes → Reminders.
            write(note().replacing("Selftest one ⏳ \(d(1))", with: "Selftest one changed ⏳ \(d(2))"))
            pass("2")
            rem = reminder(one)
            check(
                "title and day changed in the note reach the reminder",
                rem.map { $0.title == "Selftest one changed" && $0.day == day(2) } ?? false,
                "\(String(describing: rem))")

            // 3. Reminders → notes.
            let ident = store.links[one]?.reminder ?? ""
            let updated = Result { try ek.update(ident, ReminderPatch(day: .some(day(4)))) }
            check("reminder updated directly", (try? updated.get()) != nil, "\(updated)")
            now += 5
            pass("3")
            check(
                "day changed in Reminders reaches the note", note().contains("Selftest one changed ⏳ \(d(4))"), note())
            _ = try? ek.update(ident, ReminderPatch(completed: true))
            pass("3b")
            check(
                "completed in Reminders → checked off with a done date",
                TaskFile.splitLines(note()).contains {
                    $0.hasPrefix("- [x] Selftest one changed") && $0.contains("✅ \(d(0))")
                },
                note())

            // 4. A recurring task completed in Reminders gets its next occurrence.
            let daily = blockOf("Selftest daily") ?? ""
            let dailyIdent = store.links[daily]?.reminder ?? ""
            _ = try? ek.update(dailyIdent, ReminderPatch(completed: true))
            pass("4")
            check(
                "next occurrence inserted above",
                note().contains("- [ ] Selftest daily 🔁 every day 📅 \(d(1))\n- [x] Selftest daily"), note())
            r = pass("4b")
            check("the next occurrence becomes a reminder", r.created == 1, "created \(r.created)")

            // 4c. Planning into another list, and moving there.
            let second = Result { try ek.ensureList(id: nil, title: "\(RemindersSelfTest.listTitle) 2") }
            switch second {
            case .success(let second):
                let keepNow = blockOf("Selftest keep") ?? ""
                store.listChoices[keepNow] = second.id
                let r = pass("4c")
                let rem = reminder(keepNow)
                check(
                    "a planned task moves to the chosen list",
                    r.updated >= 1 && rem?.listID == second.id && store.listChoices.isEmpty,
                    "\(r) \(String(describing: rem))")
                check("the move is remembered", store.links[keepNow]?.list == second.id, "")
            case .failure(let err):
                check("second test list created", false, describe(err))
            }

            // 5. A lost store adopts the existing reminders instead of duplicating.
            let open = store.links.values.filter { !$0.done }.count
            store.links.removeAll()
            r = pass("5")
            check(
                "lost store: reminders adopted, none created", r.created == 0 && store.links.count == open, "\(r)")

            // 6. Deleting the task deletes the reminder (after the grace period).
            let keepIdent = store.links[keep]?.reminder ?? ""
            var lines = TaskFile.splitLines(note())
            if lines.last == "" { lines.removeLast() }
            write(lines.filter { !$0.contains("Selftest keep") }.map { $0 + "\n" }.joined())
            pass("6")
            now += Reconcile.mdGrace + 1
            r = pass("6b")
            let gone = ((try? ek.get([ReminderKey(identifier: keepIdent)]))?.last ?? nil) == nil
            check("task deleted from the note → reminder deleted", r.deleted == 1 && gone, "\(r)")

            // 7. Deleting the reminder cancels the task.
            let next = TaskFile.splitLines(note()).first { $0.hasPrefix("- [ ] Selftest daily") }
                .flatMap { line in line.lastIndex(of: "^").map { line[line.index(after: $0)...] } }
                .map { $0.trimmingCharacters(in: .whitespaces) }
            if let next {
                let ident = store.links[next]?.reminder ?? ""
                try? ek.delete(ident)
                pass("7")
                now += Reconcile.remGrace + 1
                pass("7b")
                check(
                    "reminder deleted → task cancelled",
                    TaskFile.splitLines(note()).contains { $0.hasPrefix("- [-] Selftest daily") }, note())
            } else {
                check("reminder deleted → task cancelled", false, "no open occurrence to test with")
            }

            // Clean up: the lists (and every reminder in them) and the vault.
            if case .success(let second) = second {
                let cleaned = Result { try ek.deleteList(second.id) }
                check("second test list deleted", (try? cleaned.get()) != nil, "\(cleaned)")
            }
            let cleaned = Result { try ek.deleteList(list.id) }
            check("test list deleted", (try? cleaned.get()) != nil, "\(cleaned)")
            try? FileManager.default.removeItem(at: root)
            log += failures == 0 ? "ALL PASSED\n" : "\(failures) FAILED\n"
        }
    }
}
