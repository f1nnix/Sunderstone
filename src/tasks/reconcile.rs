//! What to do with one task ↔ reminder pair. Pure: no I/O, so every rule
//! is unit-tested.
//!
//! Each synced field (title, day, done, priority) is merged three-way
//! against the state both sides last agreed on: a side that changed wins; if
//! both changed it differently, the newer change wins (the reminder's
//! modification time against the note file's).
//!
//! Disappearances are only acted on after a grace period, so a task that is
//! being cut and pasted into another note, a note mid-`git checkout`, or a
//! reminder that EventKit briefly can't find are not mistaken for deletions:
//! * task deleted from the notes → the reminder is deleted;
//! * reminder deleted in Reminders → the task is marked cancelled (`[-]`),
//!   never removed from the note;
//! * the whole Reminders list is gone → the link is dropped and the task is
//!   mirrored again into a new list.

use std::path::PathBuf;

use chrono::NaiveDate;
use safire_markdown::tasks::Priority;

use super::edit::TaskEdit;
use super::eventkit::{ReminderData, ReminderPatch};
use super::store::Link;

/// Seconds a task must stay missing from the notes before its reminder goes.
pub const MD_GRACE: i64 = 45;
/// Seconds a reminder must stay missing before its task is cancelled.
pub const REM_GRACE: i64 = 15;

/// The task as the notes have it.
#[derive(Clone, Debug, PartialEq)]
pub struct MdSide {
    /// Relative to the vault.
    pub path: PathBuf,
    pub title: String,
    pub day: Option<NaiveDate>,
    /// Done or cancelled.
    pub done: bool,
    /// EventKit priority class (see [`priority_class`]).
    pub priority: u8,
    /// The note's modification time (unix seconds).
    pub modified: Option<f64>,
}

#[derive(Clone, Debug, PartialEq)]
pub enum MdLookup {
    Found(MdSide),
    /// Not in its note any more, and the note was read fine (or is gone).
    Gone,
    /// Can't tell (note unreadable, evicted to iCloud, vault scan failed).
    Unknown,
}

#[derive(Clone, Debug, PartialEq)]
pub enum RemLookup {
    Found(ReminderData),
    /// Deleted (its list still exists).
    Gone,
    /// The list it was in no longer exists.
    ListGone,
    /// EventKit couldn't be asked.
    Unknown,
}

/// The outcome for one pair. Apply `md` and `rem`/`delete_reminder`; only if
/// all of it succeeded, store `link` (`None`: forget the pair).
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Plan {
    pub md: Vec<TaskEdit>,
    pub rem: Option<ReminderPatch>,
    pub delete_reminder: bool,
    pub link: Option<Link>,
}

/// EventKit priorities collapse to the classes Reminders shows.
pub fn priority_class(p: u8) -> u8 {
    match p {
        0 => 0,
        1..=4 => 1,
        5 => 5,
        _ => 9,
    }
}

pub fn md_priority_class(p: Priority) -> u8 {
    match p {
        Priority::Highest | Priority::High => 1,
        Priority::Medium => 5,
        Priority::Low | Priority::Lowest => 9,
        Priority::None => 0,
    }
}

fn md_priority(class: u8) -> Priority {
    match class {
        1 => Priority::High,
        5 => Priority::Medium,
        9 => Priority::Low,
        _ => Priority::None,
    }
}

/// Titles compare with whitespace collapsed.
pub fn norm_title(s: &str) -> String {
    s.split_whitespace().collect::<Vec<_>>().join(" ")
}

#[derive(Debug, PartialEq)]
enum Winner {
    Neither,
    Md,
    Rem,
}

fn pick<T: PartialEq>(md: &T, rem: &T, base: &T, md_newer: bool) -> Winner {
    if md == rem {
        Winner::Neither
    } else if md == base {
        Winner::Rem
    } else if rem == base || md_newer {
        Winner::Md
    } else {
        Winner::Rem
    }
}

fn keep(link: Link) -> Plan {
    Plan { link: Some(link), ..Default::default() }
}

pub fn reconcile(link: &Link, md: MdLookup, rem: RemLookup, now: i64, today: NaiveDate) -> Plan {
    let mut link = link.clone();
    let md = match md {
        MdLookup::Unknown => return keep(link),
        MdLookup::Gone => {
            if matches!(rem, RemLookup::Gone | RemLookup::ListGone) {
                return Plan::default();
            }
            let since = *link.md_missing_since.get_or_insert(now);
            if now - since >= MD_GRACE && matches!(rem, RemLookup::Found(_)) {
                return Plan { delete_reminder: true, ..Default::default() };
            }
            return keep(link);
        }
        MdLookup::Found(md) => {
            link.md_missing_since = None;
            md
        }
    };
    let rem = match rem {
        RemLookup::Unknown => return keep(link),
        RemLookup::ListGone => return Plan::default(),
        RemLookup::Gone => {
            let since = *link.rem_missing_since.get_or_insert(now);
            if now - since >= REM_GRACE {
                let md = if md.done { Vec::new() } else { vec![TaskEdit::Cancel(today)] };
                return Plan { md, ..Default::default() };
            }
            return keep(link);
        }
        RemLookup::Found(rem) => {
            link.rem_missing_since = None;
            rem
        }
    };

    let md_newer = match (md.modified, rem.modified) {
        (Some(m), Some(r)) => m >= r,
        _ => true,
    };
    let mut plan = Plan::default();
    let mut patch = ReminderPatch::default();

    let (mt, rt, bt) = (norm_title(&md.title), norm_title(&rem.title), norm_title(&link.title));
    match pick(&mt, &rt, &bt, md_newer) {
        Winner::Neither => {}
        Winner::Md => patch.title = Some(mt.clone()),
        Winner::Rem => plan.md.push(TaskEdit::SetTitle(rt.clone())),
    }
    link.title = if pick(&mt, &rt, &bt, md_newer) == Winner::Rem { rt } else { mt };

    match pick(&md.day, &rem.day, &link.day, md_newer) {
        Winner::Neither => link.day = md.day,
        Winner::Md => {
            patch.day = Some(md.day);
            link.day = md.day;
        }
        Winner::Rem => {
            plan.md.push(TaskEdit::SetDay(rem.day));
            link.day = rem.day;
        }
    }

    match pick(&md.done, &rem.completed, &link.done, md_newer) {
        Winner::Neither => link.done = md.done,
        Winner::Md => {
            patch.completed = Some(md.done);
            link.done = md.done;
        }
        Winner::Rem => {
            plan.md.push(if rem.completed { TaskEdit::Complete(rem.completion_day.unwrap_or(today)) } else { TaskEdit::Reopen });
            link.done = rem.completed;
        }
    }

    let rp = priority_class(rem.priority);
    match pick(&md.priority, &rp, &link.priority, md_newer) {
        Winner::Neither => link.priority = md.priority,
        Winner::Md => {
            patch.priority = Some(md.priority);
            link.priority = md.priority;
        }
        Winner::Rem => {
            plan.md.push(TaskEdit::SetPriority(md_priority(rp)));
            link.priority = rp;
        }
    }

    link.path = md.path;
    if rem.identifier != link.reminder {
        // Found again under a new identifier (after a full resync).
        link.reminder = rem.identifier.clone();
    }
    if rem.external_id.is_some() {
        link.external = rem.external_id.clone();
    }
    link.list = rem.list_id.clone();
    if patch != ReminderPatch::default() {
        plan.rem = Some(patch);
    }
    plan.link = Some(link);
    plan
}

/// A new link for a task that was just mirrored into `rem`. The base is the
/// reminder's state, so on the next pass anything the notes say differently
/// is pushed to the reminder (the notes win when a pair is re-established).
pub fn new_link(path: PathBuf, rem: &ReminderData) -> Link {
    Link {
        reminder: rem.identifier.clone(),
        external: rem.external_id.clone(),
        list: rem.list_id.clone(),
        path,
        title: norm_title(&rem.title),
        day: rem.day,
        done: rem.completed,
        priority: priority_class(rem.priority),
        md_missing_since: None,
        rem_missing_since: None,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn d(s: &str) -> NaiveDate {
        NaiveDate::parse_from_str(s, "%Y-%m-%d").unwrap()
    }

    fn base() -> Link {
        Link {
            reminder: "R1".into(),
            external: Some("E1".into()),
            list: "L".into(),
            path: "Note.md".into(),
            title: "Buy milk".into(),
            day: Some(d("2026-11-14")),
            done: false,
            priority: 0,
            md_missing_since: None,
            rem_missing_since: None,
        }
    }

    fn md() -> MdSide {
        MdSide { path: "Note.md".into(), title: "Buy milk".into(), day: Some(d("2026-11-14")), done: false, priority: 0, modified: Some(100.) }
    }

    fn rem() -> ReminderData {
        ReminderData {
            identifier: "R1".into(),
            external_id: Some("E1".into()),
            list_id: "L".into(),
            title: "Buy milk".into(),
            day: Some(d("2026-11-14")),
            time: None,
            completed: false,
            completion_day: None,
            priority: 0,
            url: None,
            modified: Some(50.),
        }
    }

    const NOW: i64 = 1_000_000;

    fn today() -> NaiveDate {
        d("2026-11-13")
    }

    fn run(md: MdLookup, rem: RemLookup) -> Plan {
        reconcile(&base(), md, rem, NOW, today())
    }

    #[test]
    fn nothing_changed() {
        let plan = run(MdLookup::Found(md()), RemLookup::Found(rem()));
        assert_eq!(plan, Plan { link: Some(base()), ..Default::default() });
    }

    #[test]
    fn notes_changes_go_to_reminders() {
        let m = MdSide { title: "Buy oat milk".into(), day: Some(d("2026-11-15")), done: true, priority: 1, ..md() };
        let plan = run(MdLookup::Found(m), RemLookup::Found(rem()));
        assert!(plan.md.is_empty());
        assert_eq!(
            plan.rem,
            Some(ReminderPatch {
                title: Some("Buy oat milk".into()),
                day: Some(Some(d("2026-11-15"))),
                completed: Some(true),
                priority: Some(1),
                url: None,
                list: None
            })
        );
        let link = plan.link.unwrap();
        assert_eq!((link.title.as_str(), link.day, link.done, link.priority), ("Buy oat milk", Some(d("2026-11-15")), true, 1));
    }

    #[test]
    fn reminder_changes_go_to_notes() {
        let r = ReminderData { title: "Buy kefir".into(), day: None, completed: true, completion_day: Some(d("2026-11-12")), priority: 5, ..rem() };
        let plan = run(MdLookup::Found(md()), RemLookup::Found(r));
        assert_eq!(plan.rem, None);
        assert_eq!(
            plan.md,
            vec![
                TaskEdit::SetTitle("Buy kefir".into()),
                TaskEdit::SetDay(None),
                TaskEdit::Complete(d("2026-11-12")),
                TaskEdit::SetPriority(Priority::Medium)
            ]
        );
        let link = plan.link.unwrap();
        assert_eq!((link.day, link.done, link.priority), (None, true, 5));
    }

    #[test]
    fn both_sides_different_fields_merge() {
        let m = MdSide { day: Some(d("2026-11-20")), ..md() };
        let r = ReminderData { title: "Buy milk and eggs".into(), ..rem() };
        let plan = run(MdLookup::Found(m), RemLookup::Found(r));
        assert_eq!(plan.md, vec![TaskEdit::SetTitle("Buy milk and eggs".into())]);
        assert_eq!(plan.rem.unwrap().day, Some(Some(d("2026-11-20"))));
    }

    #[test]
    fn conflict_newer_wins() {
        let m = MdSide { day: Some(d("2026-11-20")), modified: Some(100.), ..md() };
        let r = ReminderData { day: Some(d("2026-11-21")), modified: Some(200.), ..rem() };
        let plan = run(MdLookup::Found(m.clone()), RemLookup::Found(r.clone()));
        assert_eq!(plan.md, vec![TaskEdit::SetDay(Some(d("2026-11-21")))]);
        let r = ReminderData { modified: Some(50.), ..r };
        let plan = run(MdLookup::Found(m), RemLookup::Found(r));
        assert_eq!(plan.rem.unwrap().day, Some(Some(d("2026-11-20"))));
    }

    #[test]
    fn same_change_on_both_sides_is_quiet() {
        let m = MdSide { done: true, ..md() };
        let r = ReminderData { completed: true, ..rem() };
        let plan = run(MdLookup::Found(m), RemLookup::Found(r));
        assert!(plan.md.is_empty() && plan.rem.is_none());
        assert!(plan.link.unwrap().done);
    }

    #[test]
    fn reopening_in_reminders_reopens_the_task() {
        let link = Link { done: true, ..base() };
        let plan = reconcile(&link, MdLookup::Found(MdSide { done: true, ..md() }), RemLookup::Found(rem()), NOW, today());
        assert_eq!(plan.md, vec![TaskEdit::Reopen]);
    }

    #[test]
    fn priorities_compare_by_class() {
        // 🔺 and ⏫ are both "high" in Reminders: no ping-pong.
        let m = MdSide { priority: md_priority_class(Priority::Highest), ..md() };
        let link = Link { priority: 1, ..base() };
        let plan = reconcile(&link, MdLookup::Found(m), RemLookup::Found(ReminderData { priority: 3, ..rem() }), NOW, today());
        assert!(plan.md.is_empty() && plan.rem.is_none());
    }

    #[test]
    fn deleted_task_deletes_reminder_after_grace() {
        let first = run(MdLookup::Gone, RemLookup::Found(rem()));
        assert!(!first.delete_reminder);
        let waiting = first.link.unwrap();
        assert_eq!(waiting.md_missing_since, Some(NOW));
        let later = reconcile(&waiting, MdLookup::Gone, RemLookup::Found(rem()), NOW + MD_GRACE, today());
        assert!(later.delete_reminder);
        assert_eq!(later.link, None);
        // Back before the grace ran out (cut and paste): nothing happens.
        let back = reconcile(&waiting, MdLookup::Found(md()), RemLookup::Found(rem()), NOW + 10, today());
        assert_eq!(back.link.unwrap().md_missing_since, None);
    }

    #[test]
    fn deleted_reminder_cancels_task_after_grace() {
        let first = run(MdLookup::Found(md()), RemLookup::Gone);
        assert!(first.md.is_empty());
        let waiting = first.link.unwrap();
        let later = reconcile(&waiting, MdLookup::Found(md()), RemLookup::Gone, NOW + REM_GRACE, today());
        assert_eq!(later.md, vec![TaskEdit::Cancel(today())]);
        assert_eq!(later.link, None);
        // A finished task just loses its link.
        let done = reconcile(&waiting, MdLookup::Found(MdSide { done: true, ..md() }), RemLookup::Gone, NOW + REM_GRACE, today());
        assert!(done.md.is_empty() && done.link.is_none());
    }

    #[test]
    fn unknown_states_wait() {
        assert_eq!(run(MdLookup::Unknown, RemLookup::Gone).link, Some(base()));
        assert_eq!(run(MdLookup::Found(md()), RemLookup::Unknown).link, Some(base()));
        assert_eq!(run(MdLookup::Found(md()), RemLookup::Unknown).md, vec![]);
    }

    #[test]
    fn lost_list_drops_the_link_only() {
        let plan = run(MdLookup::Found(md()), RemLookup::ListGone);
        assert_eq!(plan, Plan::default());
    }

    #[test]
    fn follows_moves_and_new_identifiers() {
        let m = MdSide { path: "Other.md".into(), ..md() };
        let r = ReminderData { identifier: "R2".into(), ..rem() };
        let link = run(MdLookup::Found(m), RemLookup::Found(r)).link.unwrap();
        assert_eq!(link.path, PathBuf::from("Other.md"));
        assert_eq!(link.reminder, "R2");
    }
}
