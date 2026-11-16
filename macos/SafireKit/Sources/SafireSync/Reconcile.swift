// What to do with one task ↔ reminder pair (Rust `tasks/reconcile.rs`).
// Pure: no I/O, so every rule is unit-tested.
//
// Each synced field (title, day, done, priority) is merged three-way
// against the state both sides last agreed on: a side that changed wins; if
// both changed it differently, the newer change wins (the reminder's
// modification time against the note file's).
//
// Disappearances are only acted on after a grace period, so a task that is
// being cut and pasted into another note, a note mid-`git checkout`, or a
// reminder that EventKit briefly can't find are not mistaken for deletions:
// * task deleted from the notes → the reminder is deleted;
// * reminder deleted in Reminders → the task is marked cancelled (`[-]`),
//   never removed from the note;
// * the whole Reminders list is gone → the link is dropped and the task is
//   mirrored again into the default list.

public import SafireMarkdown

/// The task as the notes have it.
public struct MdSide: Sendable, Hashable {
    /// Relative to the vault.
    public var path: String
    public var title: String
    public var day: LocalDate?
    /// Done or cancelled.
    public var done: Bool
    /// EventKit priority class (see `Reconcile.priorityClass`).
    public var priority: Int
    /// The note's modification time (unix seconds).
    public var modified: Double?

    public init(path: String, title: String, day: LocalDate?, done: Bool, priority: Int, modified: Double?) {
        self.path = path
        self.title = title
        self.day = day
        self.done = done
        self.priority = priority
        self.modified = modified
    }
}

public enum MdLookup: Sendable, Hashable {
    case found(MdSide)
    /// Not in its note any more, and the note was read fine (or is gone).
    case gone
    /// Can't tell (note unreadable, evicted to iCloud, vault scan failed).
    case unknown
}

public enum RemLookup: Sendable, Hashable {
    case found(ReminderData)
    /// Deleted (its list still exists).
    case gone
    /// The list it was in no longer exists.
    case listGone
    /// EventKit couldn't be asked.
    case unknown
}

/// The outcome for one pair. Apply `md` and `rem`/`deleteReminder`; only if
/// all of it succeeded, store `link` (`nil`: forget the pair).
public struct SyncPlan: Sendable, Hashable {
    public var md: [TaskEdit] = []
    public var rem: ReminderPatch?
    public var deleteReminder = false
    public var link: SyncLink?

    public init(md: [TaskEdit] = [], rem: ReminderPatch? = nil, deleteReminder: Bool = false, link: SyncLink? = nil) {
        self.md = md
        self.rem = rem
        self.deleteReminder = deleteReminder
        self.link = link
    }
}

public enum Reconcile {
    /// Seconds a task must stay missing from the notes before its reminder goes.
    public static let mdGrace: Int64 = 45
    /// Seconds a reminder must stay missing before its task is cancelled.
    public static let remGrace: Int64 = 15

    /// EventKit priorities collapse to the classes Reminders shows: 1–4 high
    /// (1), 5 medium, 6–9 low (9), 0 none.
    public static func priorityClass(_ p: Int) -> Int {
        switch p {
        case ...0: 0
        case 1...4: 1
        case 5: 5
        default: 9
        }
    }

    /// A task's priority as an EventKit class: 🔺/⏫ 1, 🔼 5, 🔽/⏬ 9.
    public static func priorityClass(_ p: Tasks.Priority) -> Int {
        switch p {
        case .highest, .high: 1
        case .medium: 5
        case .low, .lowest: 9
        case .none: 0
        }
    }

    static func mdPriority(_ priorityClass: Int) -> Tasks.Priority {
        switch priorityClass {
        case 1: .high
        case 5: .medium
        case 9: .low
        default: .none
        }
    }

    /// Titles compare with whitespace collapsed (Rust `split_whitespace`).
    public static func normTitle(_ s: String) -> String {
        var out = String.UnicodeScalarView()
        var space = false
        for c in s.unicodeScalars {
            if c.properties.isWhitespace {
                space = !out.isEmpty
            } else {
                if space { out.append(" ") }
                space = false
                out.append(c)
            }
        }
        return String(out)
    }

    enum Winner { case neither, md, rem }

    static func pick<T: Equatable>(_ md: T, _ rem: T, _ base: T, mdNewer: Bool) -> Winner {
        if md == rem { return .neither }
        if md == base { return .rem }
        if rem == base || mdNewer { return .md }
        return .rem
    }

    /// Merge one pair. `now` is unix seconds; `today` is used for
    /// completion and cancellation dates the reminder doesn't give.
    public static func reconcile(_ link: SyncLink, md: MdLookup, rem: RemLookup, now: Int64, today: LocalDate) -> SyncPlan {
        var link = link
        let mdSide: MdSide
        switch md {
        case .unknown:
            return SyncPlan(link: link)
        case .gone:
            if rem == .gone || rem == .listGone { return SyncPlan() }
            let since = link.mdMissingSince ?? now
            link.mdMissingSince = since
            if now - since >= mdGrace, case .found = rem {
                return SyncPlan(deleteReminder: true)
            }
            return SyncPlan(link: link)
        case .found(let m):
            link.mdMissingSince = nil
            mdSide = m
        }
        let remData: ReminderData
        switch rem {
        case .unknown:
            return SyncPlan(link: link)
        case .listGone:
            return SyncPlan()
        case .gone:
            let since = link.remMissingSince ?? now
            link.remMissingSince = since
            if now - since >= remGrace {
                return SyncPlan(md: mdSide.done ? [] : [.cancel(today)])
            }
            return SyncPlan(link: link)
        case .found(let r):
            link.remMissingSince = nil
            remData = r
        }

        let mdNewer: Bool
        if let m = mdSide.modified, let r = remData.modified {
            mdNewer = m >= r
        } else {
            mdNewer = true
        }
        var plan = SyncPlan()
        var patch = ReminderPatch()

        let (mt, rt, bt) = (normTitle(mdSide.title), normTitle(remData.title), normTitle(link.title))
        let titleWinner = pick(mt, rt, bt, mdNewer: mdNewer)
        switch titleWinner {
        case .neither: break
        case .md: patch.title = mt
        case .rem: plan.md.append(.setTitle(rt))
        }
        link.title = titleWinner == .rem ? rt : mt

        switch pick(mdSide.day, remData.day, link.day, mdNewer: mdNewer) {
        case .neither:
            link.day = mdSide.day
        case .md:
            patch.day = .some(mdSide.day)
            link.day = mdSide.day
        case .rem:
            plan.md.append(.setDay(remData.day))
            link.day = remData.day
        }

        switch pick(mdSide.done, remData.completed, link.done, mdNewer: mdNewer) {
        case .neither:
            link.done = mdSide.done
        case .md:
            patch.completed = mdSide.done
            link.done = mdSide.done
        case .rem:
            plan.md.append(remData.completed ? .complete(remData.completionDay ?? today) : .reopen)
            link.done = remData.completed
        }

        let rp = priorityClass(remData.priority)
        switch pick(mdSide.priority, rp, link.priority, mdNewer: mdNewer) {
        case .neither:
            link.priority = mdSide.priority
        case .md:
            patch.priority = mdSide.priority
            link.priority = mdSide.priority
        case .rem:
            plan.md.append(.setPriority(mdPriority(rp)))
            link.priority = rp
        }

        link.path = mdSide.path
        // Found again under a new identifier (after a full resync).
        link.reminder = remData.identifier
        if remData.externalID != nil {
            link.external = remData.externalID
        }
        link.list = remData.listID
        if !patch.isEmpty {
            plan.rem = patch
        }
        plan.link = link
        return plan
    }

    /// A new link for a task that was just mirrored into `reminder`. The
    /// base is the reminder's state, so on the next pass anything the notes
    /// say differently is pushed to the reminder (the notes win when a pair
    /// is re-established).
    public static func newLink(path: String, reminder rem: ReminderData) -> SyncLink {
        SyncLink(
            reminder: rem.identifier, external: rem.externalID, list: rem.listID, path: path,
            title: normTitle(rem.title), day: rem.day, done: rem.completed, priority: priorityClass(rem.priority))
    }
}
