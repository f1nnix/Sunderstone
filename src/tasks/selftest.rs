//! `Safire --reminders-selftest LOG`: run the sync against the real
//! Reminders, with a throwaway vault and a throwaway list
//! ("Safire Self-Test"), then delete both. Results go to LOG. Only test
//! data is created, read or printed.

use std::fmt::Write as _;
use std::fs;
use std::path::{Path, PathBuf};

use chrono::{Duration, NaiveDate};

use super::engine::{PassReport, run_pass};
use super::eventkit::{Access, EventKit, ReminderData, ReminderKey, ReminderPatch};
use super::index::TaskIndex;
use super::reconcile::{MD_GRACE, REM_GRACE};
use super::store::Store;

const LIST: &str = "Safire Self-Test";

struct Run {
    ek: EventKit,
    root: PathBuf,
    store: Store,
    index: TaskIndex,
    now: i64,
    today: NaiveDate,
    log: String,
    failures: usize,
}

impl Run {
    fn note(&self) -> String {
        fs::read_to_string(self.root.join("Test.md")).unwrap_or_default()
    }

    fn write(&self, text: &str) {
        let _ = fs::write(self.root.join("Test.md"), text);
    }

    fn pass(&mut self, label: &str) -> PassReport {
        let report = match run_pass(&self.ek, &self.root, &mut self.store, &mut self.index, self.now, self.today) {
            Ok(r) => r,
            Err(err) => {
                self.check(label, false, &format!("pass failed: {err}"));
                return PassReport::default();
            }
        };
        let _ = writeln!(
            self.log,
            "  pass {label}: created {} updated {} deleted {} note edits {} errors {:?}",
            report.created, report.updated, report.deleted, report.note_edits, report.errors
        );
        report
    }

    fn check(&mut self, what: &str, ok: bool, detail: &str) {
        if !ok {
            self.failures += 1;
        }
        let _ = writeln!(self.log, "{} {what}{}", if ok { "PASS" } else { "FAIL" }, if ok { String::new() } else { format!(" — {detail}") });
    }

    fn reminder(&self, block: &str) -> Option<ReminderData> {
        let link = self.store.links.get(block)?;
        let key = ReminderKey { identifier: link.reminder.clone(), external_id: link.external.clone(), url: None };
        self.ek.get(vec![key]).ok()?.pop().flatten()
    }

    fn block_of(&self, needle: &str) -> Option<String> {
        let note = self.note();
        let line = note.lines().find(|l| l.contains(needle))?;
        Some(line.rsplit_once('^')?.1.trim().to_string())
    }
}

/// Run the self-test (blocking) and write the log.
pub fn run(log_path: &Path) {
    let ek = EventKit::start(|| {});
    let mut access = EventKit::reminders_access();
    if access == Access::NotDetermined {
        access = ek.request_reminders_access();
    }
    if access != Access::Full {
        let _ = fs::write(log_path, format!("Reminders access: {access:?}. Nothing tested.\n"));
        return;
    }
    let root = std::env::temp_dir().join(format!("safire-selftest-{}", std::process::id()));
    let _ = fs::remove_dir_all(&root);
    let _ = fs::create_dir_all(&root);
    let root = root.canonicalize().unwrap_or(root);
    let list = match ek.ensure_list(None, LIST.into()) {
        Ok(l) => l,
        Err(err) => {
            let _ = fs::write(log_path, format!("Couldn't create the test list: {err}\n"));
            return;
        }
    };
    let mut store = Store::default();
    store.vault = root.clone();
    store.list = Some(list.id.clone());
    let today = chrono::Local::now().date_naive();
    let mut run = Run { ek, root, store, index: TaskIndex::default(), now: chrono::Local::now().timestamp(), today, log: String::new(), failures: 0 };
    let d = |n: i64| (today + Duration::days(n)).format("%Y-%m-%d").to_string();
    let _ = writeln!(run.log, "Safire Reminders self-test, list “{}” ({})", list.title, list.source);

    // 1. Only tasks with a day are mirrored.
    run.write(&format!(
        "# Test\n- [ ] Selftest one ⏳ {}\n- [ ] Selftest undated\n- [ ] Selftest daily 🔁 every day 📅 {}\n- [ ] Selftest keep ⏫ 📅 {}\n",
        d(1),
        d(0),
        d(3)
    ));
    let r = run.pass("1");
    run.check("three dated tasks become reminders", r.created == 3, &format!("created {}", r.created));
    let one = run.block_of("Selftest one").unwrap_or_default();
    let rem = run.reminder(&one);
    run.check(
        "reminder has the title, the day and the link back",
        rem.as_ref().is_some_and(|r| {
            r.title == "Selftest one" && r.day == Some(today + Duration::days(1)) && r.url.as_deref() == Some(super::task_url(&one).as_str())
        }),
        &format!("{rem:?}"),
    );
    let keep = run.block_of("Selftest keep").unwrap_or_default();
    run.check("priority ⏫ is high", run.reminder(&keep).is_some_and(|r| (1..=4).contains(&r.priority)), "");
    let r = run.pass("1b");
    run.check("a second pass changes nothing", r.created + r.updated + r.note_edits == 0, &format!("{r:?}"));

    // 2. Notes → Reminders.
    let text = run.note().replace(&format!("Selftest one ⏳ {}", d(1)), &format!("Selftest one changed ⏳ {}", d(2)));
    run.write(&text);
    run.pass("2");
    let rem = run.reminder(&one);
    run.check(
        "title and day changed in the note reach the reminder",
        rem.as_ref().is_some_and(|r| r.title == "Selftest one changed" && r.day == Some(today + Duration::days(2))),
        &format!("{rem:?}"),
    );

    // 3. Reminders → notes.
    let ident = run.store.links.get(&one).map(|l| l.reminder.clone()).unwrap_or_default();
    let updated = run.ek.update(ident.clone(), ReminderPatch { day: Some(Some(today + Duration::days(4))), ..Default::default() });
    run.check("reminder updated directly", updated.is_ok(), &format!("{updated:?}"));
    run.now += 5;
    run.pass("3");
    run.check("day changed in Reminders reaches the note", run.note().contains(&format!("Selftest one changed ⏳ {}", d(4))), &run.note());
    let _ = run.ek.update(ident.clone(), ReminderPatch { completed: Some(true), ..Default::default() });
    run.pass("3b");
    run.check(
        "completed in Reminders → checked off with a done date",
        run.note().lines().any(|l| l.starts_with("- [x] Selftest one changed") && l.contains(&format!("✅ {}", d(0)))),
        &run.note(),
    );

    // 4. A recurring task completed in Reminders gets its next occurrence.
    let daily = run.block_of("Selftest daily").unwrap_or_default();
    let daily_ident = run.store.links.get(&daily).map(|l| l.reminder.clone()).unwrap_or_default();
    let _ = run.ek.update(daily_ident, ReminderPatch { completed: Some(true), ..Default::default() });
    run.pass("4");
    run.check(
        "next occurrence inserted above",
        run.note().contains(&format!("- [ ] Selftest daily 🔁 every day 📅 {}\n- [x] Selftest daily", d(1))),
        &run.note(),
    );
    let r = run.pass("4b");
    run.check("the next occurrence becomes a reminder", r.created == 1, &format!("created {}", r.created));

    // 4c. Planning into another list, and moving there.
    let second = run.ek.ensure_list(None, format!("{LIST} 2"));
    match &second {
        Ok(second) => {
            let keep_now = run.block_of("Selftest keep").unwrap_or_default();
            run.store.list_choices.insert(keep_now.clone(), second.id.clone());
            let r = run.pass("4c");
            let rem = run.reminder(&keep_now);
            run.check(
                "a planned task moves to the chosen list",
                r.updated >= 1 && rem.as_ref().is_some_and(|r| r.list_id == second.id) && run.store.list_choices.is_empty(),
                &format!("{r:?} {rem:?}"),
            );
            run.check("the move is remembered", run.store.links.get(&keep_now).is_some_and(|l| l.list == second.id), "");
        }
        Err(err) => run.check("second test list created", false, err),
    }

    // 5. A lost store adopts the existing reminders instead of duplicating.
    let open = run.store.links.values().filter(|l| !l.done).count();
    run.store.links.clear();
    let r = run.pass("5");
    run.check("lost store: reminders adopted, none created", r.created == 0 && run.store.links.len() == open, &format!("{r:?}"));

    // 6. Deleting the task deletes the reminder (after the grace period).
    let keep_ident = run.store.links.get(&keep).map(|l| l.reminder.clone()).unwrap_or_default();
    let text: String = run.note().lines().filter(|l| !l.contains("Selftest keep")).map(|l| format!("{l}\n")).collect();
    run.write(&text);
    run.pass("6");
    run.now += MD_GRACE + 1;
    let r = run.pass("6b");
    let gone = run.ek.get(vec![ReminderKey { identifier: keep_ident, external_id: None, url: None }]).ok().and_then(|mut v| v.pop()).flatten().is_none();
    run.check("task deleted from the note → reminder deleted", r.deleted == 1 && gone, &format!("{r:?}"));

    // 7. Deleting the reminder cancels the task.
    let next = run.note().lines().find(|l| l.starts_with("- [ ] Selftest daily")).and_then(|l| l.rsplit_once('^')).map(|(_, id)| id.trim().to_string());
    if let Some(next) = next {
        let ident = run.store.links.get(&next).map(|l| l.reminder.clone()).unwrap_or_default();
        let _ = run.ek.delete(ident);
        run.pass("7");
        run.now += REM_GRACE + 1;
        run.pass("7b");
        run.check("reminder deleted → task cancelled", run.note().lines().any(|l| l.starts_with("- [-] Selftest daily")), &run.note());
    } else {
        run.check("reminder deleted → task cancelled", false, "no open occurrence to test with");
    }

    // Clean up: the list (and every reminder in it) and the vault.
    if let Ok(second) = &second {
        let cleaned = run.ek.delete_list(second.id.clone());
        run.check("second test list deleted", cleaned.is_ok(), &format!("{cleaned:?}"));
    }
    let cleaned = run.ek.delete_list(list.id.clone());
    run.check("test list deleted", cleaned.is_ok(), &format!("{cleaned:?}"));
    let _ = fs::remove_dir_all(&run.root);
    let _ = writeln!(run.log, "{}", if run.failures == 0 { "ALL PASSED".to_string() } else { format!("{} FAILED", run.failures) });
    let _ = fs::write(log_path, run.log);
}
