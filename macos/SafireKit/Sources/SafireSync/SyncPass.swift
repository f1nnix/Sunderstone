// One sync pass (Rust `tasks/engine.rs` `run_pass`).
//
// A pass is idempotent: it looks at the notes, the reminders and the store,
// and changes only what differs, so it can run any number of times:
// 1. scan the vault and refresh the task index;
// 2. give every open task that has a day a block id (`^k3x9qa`), so it can
//    be found again wherever it moves; duplicated ids (a copied line) are
//    renumbered, the linked copy keeps its id;
// 3. make sure the Reminders list exists;
// 4. look up every linked reminder and merge each pair three-way
//    (`Reconcile`); note edits and reminder updates are applied, and the
//    new base is stored only if all of a pair's changes succeeded;
// 5. mirror new open tasks with a day into reminders (adopting a reminder
//    that already points at the task, e.g. after the store was lost);
// 6. save the store.

public import Foundation
import SafireCore
public import SafireMarkdown

/// What a pass did.
public struct PassReport: Sendable, Equatable {
    public var linked = 0
    public var created = 0
    public var updated = 0
    public var deleted = 0
    public var noteEdits = 0
    /// Partial failures; the first one is shown in the UI.
    public var errors: [String] = []
    /// Seconds until a pending disappearance's grace period runs out.
    public var wakeIn: Int64?
    /// The title of the list new reminders go to.
    public var listTitle = ""
    /// Every reminder list (writable first), and the one new reminders go to.
    public var lists: [ReminderList] = []
    public var defaultList = ""

    public init() {}
}

public enum SyncPass {
    /// The list Safire makes in Reminders the first time it syncs a vault
    /// (until another list is chosen in Settings).
    public static let listTitle = "Safire"

    /// One pass for the vault at `root`. Throws when nothing could be done
    /// (the vault can't be read, no reminder list, the store can't be
    /// saved); partial failures are listed in the report. Blocking.
    public static func run(
        api: any RemindersService, root: URL, store: inout SyncStore, index: inout TaskIndex, now: Int64,
        today: LocalDate
    ) throws -> PassReport {
        var report = PassReport()
        let before = store
        let rootPath = pathKey(root)
        let vaultIndex: VaultIndex
        do {
            vaultIndex = try Vault.scan(root).1
        } catch {
            throw SyncError("Can’t read the vault: \(describe(error))")
        }
        index.refresh(vaultIndex.notes.map(\.url))

        // -- Block ids for tasks that will be mirrored, and for copies.
        var requests: [String: (url: URL, requests: [TaskEditRequest])] = [:]
        do {
            let byID = index.byBlockID()
            var taken = Set(byID.keys)
            func renumber(_ t: TaskItem) {
                let id = SafireTasks.newBlockID { taken.contains($0) }
                taken.insert(id)
                requests[pathKey(t.url), default: (t.url, [])].requests.append(
                    TaskEditRequest(locator: .line(t.line, raw: t.raw), edits: [.setBlockID(id)]))
            }
            for id in byID.keys.sorted() {
                let items = byID[id]!
                if items.count < 2 { continue }
                let keep = store.links[id].flatMap { link in
                    items.firstIndex { relativePath(rootPath, pathKey($0.url)) == link.path }
                } ?? 0
                for (i, t) in items.enumerated() where i != keep {
                    renumber(t)
                }
            }
            for t in index.tasks where t.blockID == nil && t.isOpen && t.day != nil {
                renumber(t)
            }
        }
        for key in requests.keys.sorted(by: pathPrecedes) {
            let (url, reqs) = requests[key]!
            do {
                report.noteEdits += try TaskFile.edit(url, reqs).filter { $0 }.count
            } catch {
                report.errors.append("\(relativePath(rootPath, key)): \(describe(error))")
            }
            index.refreshFile(url)
        }

        // -- The list.
        let list: ReminderList
        do {
            list = try api.ensureList(id: store.list, title: listTitle)
        } catch {
            throw SyncError(describe(error))
        }
        store.list = list.id
        report.listTitle = list.title
        report.defaultList = list.id
        report.lists = (try? api.lists()) ?? []
        let lists = report.lists
        func writable(_ id: String) -> Bool { lists.contains { $0.id == id && $0.writable } }
        // Forget choices for tasks that are gone or lists that no longer exist.
        do {
            let byID = index.byBlockID()
            let listsKnown = !lists.isEmpty
            store.listChoices = store.listChoices.filter { byID[$0.key] != nil && (!listsKnown || writable($0.value)) }
        }

        // -- Existing pairs.
        let ids = store.links.keys.sorted()
        let keys = ids.map { id in
            let l = store.links[id]!
            return ReminderKey(identifier: l.reminder, externalID: l.external, url: SafireTasks.url(forBlockID: id))
        }
        var fetched: [ReminderData?]? = []
        if !keys.isEmpty {
            do {
                fetched = try api.get(keys)
            } catch {
                fetched = nil
                report.errors.append("Reminders: \(describe(error))")
            }
        }
        var listExists: [String: Bool?] = [:]
        var plans: [(id: String, plan: SyncPlan, file: URL?)] = []
        do {
            let byID = index.byBlockID()
            for (i, id) in ids.enumerated() {
                let link = store.links[id]!
                let md: MdLookup
                let file: URL?
                if let items = byID[id] {
                    md = .found(mdSide(rootPath, index, items[0]))
                    file = items[0].url
                } else {
                    md = mdMissing(rootPath, index, link)
                    file = nil
                }
                let rem: RemLookup
                if let found = fetched {
                    if i < found.count, let r = found[i] {
                        rem = .found(r)
                    } else {
                        let exists: Bool?
                        if let cached = listExists[link.list] {
                            exists = cached
                        } else {
                            exists = try? api.listExists(link.list)
                            listExists[link.list] = .some(exists)
                        }
                        switch exists {
                        case true?: rem = .gone
                        case false?: rem = .listGone
                        case nil: rem = .unknown
                        }
                    }
                } else {
                    rem = .unknown
                }
                plans.append((id, Reconcile.reconcile(link, md: md, rem: rem, now: now, today: today), file))
            }
        }

        // Note edits, one write per note.
        var mdOK: [String: Bool] = [:]
        var byFile: [String: (url: URL, requests: [(id: String, request: TaskEditRequest)])] = [:]
        for p in plans where !p.plan.md.isEmpty {
            if let f = p.file {
                byFile[pathKey(f), default: (f, [])].requests.append(
                    (p.id, TaskEditRequest(locator: .blockID(p.id), edits: p.plan.md)))
            } else {
                mdOK[p.id] = false
            }
        }
        for key in byFile.keys.sorted(by: pathPrecedes) {
            let (url, reqs) = byFile[key]!
            do {
                let found = try TaskFile.edit(url, reqs.map(\.request))
                for (r, ok) in zip(reqs, found) {
                    mdOK[r.id] = ok
                    if ok { report.noteEdits += 1 }
                }
            } catch {
                report.errors.append("\(relativePath(rootPath, key)): \(describe(error))")
                for r in reqs { mdOK[r.id] = false }
            }
            index.refreshFile(url)
        }

        // Reminder changes, then the new base for every pair that fully succeeded.
        for p in plans {
            if mdOK[p.id] == false { continue }
            let old = store.links[p.id]!
            var ok = true
            if p.plan.deleteReminder {
                do {
                    try api.delete(old.reminder)
                    report.deleted += 1
                } catch {
                    report.errors.append("Reminders: \(describe(error))")
                    ok = false
                }
            }
            // A list chosen in the planner moves the reminder there.
            var patch = p.plan.rem
            var moving: String?
            if let link = p.plan.link, let choice = store.listChoices[p.id], choice != link.list {
                var withList = patch ?? ReminderPatch()
                withList.list = choice
                patch = withList
                moving = choice
            }
            var moved: ReminderData?
            if let patch {
                let target = p.plan.link?.reminder ?? old.reminder
                do {
                    moved = try api.update(target, patch)
                    report.updated += 1
                } catch {
                    report.errors.append("Reminders: \(describe(error))")
                    ok = false
                }
            }
            guard ok else { continue }
            var link = p.plan.link
            if var l = link, let data = moved {
                // Moving between accounts can give the reminder a new identity.
                l.reminder = data.identifier
                if data.externalID != nil { l.external = data.externalID }
                l.list = data.listID
                link = l
            }
            if moving != nil || link == nil {
                store.listChoices[p.id] = nil
            }
            if let link {
                if let since = link.mdMissingSince {
                    let left = Reconcile.mdGrace - (now - since)
                    report.wakeIn = max(min(report.wakeIn ?? left, left), 1)
                }
                if let since = link.remMissingSince {
                    let left = Reconcile.remGrace - (now - since)
                    report.wakeIn = max(min(report.wakeIn ?? left, left), 1)
                }
                store.links[p.id] = link
            } else {
                store.links[p.id] = nil
            }
        }

        // -- New tasks with a day.
        let byID = index.byBlockID()
        let candidates = index.tasks.filter { t in
            guard t.isOpen, t.day != nil, let id = t.blockID else { return false }
            return store.links[id] == nil && byID[id]?.count == 1
        }
        if !candidates.isEmpty {
            // A reminder may already point at the task (the store was lost):
            // adopt it rather than creating a duplicate.
            let keys = candidates.map {
                ReminderKey(identifier: "", externalID: nil, url: SafireTasks.url(forBlockID: $0.blockID ?? ""))
            }
            do {
                let existing = try api.get(keys)
                for (t, found) in zip(candidates, existing) {
                    let id = t.blockID ?? ""
                    do {
                        let rem: ReminderData
                        if let found {
                            rem = found
                        } else {
                            let priority = Reconcile.priorityClass(t.task.priority)
                            let patch = ReminderPatch(
                                title: t.title, day: .some(t.day), priority: priority != 0 ? priority : nil,
                                url: .some(SafireTasks.url(forBlockID: id)))
                            let target = store.listChoices[id].flatMap { writable($0) ? $0 : nil } ?? list.id
                            rem = try api.create(in: target, patch)
                            report.created += 1
                        }
                        if store.listChoices[id] == rem.listID {
                            store.listChoices[id] = nil
                        }
                        store.links[id] = Reconcile.newLink(path: relativePath(rootPath, pathKey(t.url)), reminder: rem)
                    } catch {
                        report.errors.append("Reminders: \(describe(error))")
                    }
                }
            } catch {
                report.errors.append("Reminders: \(describe(error))")
            }
        }

        report.linked = store.links.count
        if store != before {
            do {
                try store.save()
            } catch {
                throw SyncError("Can’t save the sync state: \(describe(error))")
            }
        }
        return report
    }

    static func mdSide(_ rootPath: String, _ index: TaskIndex, _ t: TaskItem) -> MdSide {
        var modified: Double?
        if case .parsed(let stamp, _, _)? = index.state(t.url) {
            modified = stamp.modified
        }
        return MdSide(
            path: relativePath(rootPath, pathKey(t.url)), title: t.title, day: t.day, done: !t.isOpen,
            priority: Reconcile.priorityClass(t.task.priority), modified: modified)
    }

    /// The linked task isn't in the index. Is it really gone?
    static func mdMissing(_ rootPath: String, _ index: TaskIndex, _ link: SyncLink) -> MdLookup {
        let path = joinPath(rootPath, link.path)
        switch index.state(path: path) {
        // Its note was read and the id is in no note.
        case .parsed?: return .gone
        case .unreadable?: return .unknown
        case nil: break
        }
        let fm = FileManager.default
        if fm.fileExists(atPath: path) {
            // There but not indexed (a hidden or unreadable folder): can't tell.
            return .unknown
        }
        if let dir = parentPath(path) {
            let name = (path as NSString).lastPathComponent
            if !name.isEmpty && name != "/" && fm.fileExists(atPath: joinPath(dir, ".\(name).icloud")) {
                // Evicted by iCloud Drive: still there, just not downloaded.
                return .unknown
            }
        }
        // The note is gone; trust that only if its nearest folder can be read.
        var dir = parentPath(path)
        while let d = dir {
            if fm.fileExists(atPath: d) {
                let readable = (try? fm.contentsOfDirectory(atPath: d)) != nil
                let inside = rootPath == "/" || d == rootPath || d.hasPrefix(rootPath + "/")
                return readable && inside ? .gone : .unknown
            }
            dir = parentPath(d)
        }
        return .unknown
    }
}
