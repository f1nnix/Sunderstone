//! The Reminders sync: a background thread that runs sync passes.
//!
//! A pass is idempotent: it looks at the notes, the reminders and the store,
//! and changes only what differs, so it can run any number of times. Passes
//! are triggered by changes in the vault, by EventKit's change notification,
//! by the app (planner edits, settings) and every 30 s as a safety net.
//!
//! One pass:
//! 1. scan the vault and refresh the task index;
//! 2. give every open task that has a day a block id (`^k3x9qa`), so it can
//!    be found again wherever it moves; duplicated ids (a copied line) are
//!    renumbered, the linked copy keeps its id;
//! 3. make sure the Reminders list exists;
//! 4. look up every linked reminder and merge each pair three-way
//!    ([`super::reconcile`]); note edits and reminder updates are applied,
//!    and the new base is stored only if all of a pair's changes succeeded;
//! 5. mirror new open tasks with a day into reminders (adopting a reminder
//!    that already points at the task, e.g. after the store was lost);
//! 6. save the store.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::path::{Path, PathBuf};
use std::sync::mpsc::{self, Receiver, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use chrono::NaiveDate;

use super::edit::{Locator, Request, TaskEdit, edit_file};
use super::eventkit::{Access, EventKit, ReminderData, ReminderKey, ReminderList, ReminderPatch};
use super::index::{FileState, TaskIndex, TaskItem};
use super::reconcile::{MdLookup, MdSide, Plan, RemLookup, md_priority_class, new_link, reconcile};
use super::store::{Link, Store};
use super::{new_block_id, task_url};

/// The name of the list Safire makes in Reminders the first time it syncs
/// a vault (until another list is chosen in Settings).
pub const LIST_TITLE: &str = "Safire";

/// What a sync pass needs from Reminders (EventKit, or a fake in tests).
pub trait Reminders {
    fn lists(&self) -> Result<Vec<ReminderList>, String>;
    fn ensure_list(&self, id: Option<String>, title: String) -> Result<ReminderList, String>;
    fn list_exists(&self, id: String) -> Result<bool, String>;
    fn get(&self, keys: Vec<ReminderKey>) -> Result<Vec<Option<ReminderData>>, String>;
    fn create(&self, list_id: String, patch: ReminderPatch) -> Result<ReminderData, String>;
    fn update(&self, identifier: String, patch: ReminderPatch) -> Result<ReminderData, String>;
    fn delete(&self, identifier: String) -> Result<(), String>;
}

impl Reminders for EventKit {
    fn lists(&self) -> Result<Vec<ReminderList>, String> {
        EventKit::lists(self)
    }
    fn ensure_list(&self, id: Option<String>, title: String) -> Result<ReminderList, String> {
        EventKit::ensure_list(self, id, title)
    }
    fn list_exists(&self, id: String) -> Result<bool, String> {
        EventKit::list_exists(self, id)
    }
    fn get(&self, keys: Vec<ReminderKey>) -> Result<Vec<Option<ReminderData>>, String> {
        EventKit::get(self, keys)
    }
    fn create(&self, list_id: String, patch: ReminderPatch) -> Result<ReminderData, String> {
        EventKit::create(self, list_id, patch)
    }
    fn update(&self, identifier: String, patch: ReminderPatch) -> Result<ReminderData, String> {
        EventKit::update(self, identifier, patch)
    }
    fn delete(&self, identifier: String) -> Result<(), String> {
        EventKit::delete(self, identifier)
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct PassReport {
    pub linked: usize,
    pub created: usize,
    pub updated: usize,
    pub deleted: usize,
    pub note_edits: usize,
    pub errors: Vec<String>,
    /// Seconds until a pending deletion's grace period runs out.
    pub wake_in: Option<i64>,
    pub list_title: String,
    /// Every reminder list, and the one new reminders go to.
    pub lists: Vec<ReminderList>,
    pub default_list: String,
}

fn rel(root: &Path, path: &Path) -> PathBuf {
    path.strip_prefix(root).unwrap_or(path).to_path_buf()
}

fn md_side(root: &Path, index: &TaskIndex, t: &TaskItem) -> MdSide {
    let modified = match index.state(&t.path) {
        Some(FileState::Parsed { stamp, .. }) => Some(stamp.mtime.0 as f64 + stamp.mtime.1 as f64 / 1e9),
        _ => None,
    };
    MdSide {
        path: rel(root, &t.path),
        title: t.title.clone(),
        day: t.day(),
        done: !t.is_open(),
        priority: md_priority_class(t.task.priority),
        modified,
    }
}

/// The linked task isn't in the index. Is it really gone?
fn md_missing(root: &Path, index: &TaskIndex, link: &Link) -> MdLookup {
    let path = root.join(&link.path);
    match index.state(&path) {
        // Its note was read and the id is in no note.
        Some(FileState::Parsed { .. }) => return MdLookup::Gone,
        Some(FileState::Unreadable) => return MdLookup::Unknown,
        None => {}
    }
    if path.exists() {
        // There but not indexed (a hidden or unreadable folder): can't tell.
        return MdLookup::Unknown;
    }
    if let (Some(dir), Some(name)) = (path.parent(), path.file_name())
        && dir.join(format!(".{}.icloud", name.to_string_lossy())).exists()
    {
        // Evicted by iCloud Drive: still there, just not downloaded.
        return MdLookup::Unknown;
    }
    // The note is gone; trust that only if its nearest folder can be read.
    let mut dir = path.parent();
    while let Some(d) = dir {
        if d.exists() {
            return if std::fs::read_dir(d).is_ok() && d.starts_with(root) { MdLookup::Gone } else { MdLookup::Unknown };
        }
        dir = d.parent();
    }
    MdLookup::Unknown
}

/// One sync pass. `Err` means nothing was done (vault or Reminders not
/// available); partial failures are listed in the report.
pub fn run_pass(
    api: &dyn Reminders,
    root: &Path,
    store: &mut Store,
    index: &mut TaskIndex,
    now: i64,
    today: NaiveDate,
) -> Result<PassReport, String> {
    let mut report = PassReport::default();
    let before = store.clone();
    let (_, vault_index) = crate::vault::scan(root).map_err(|e| format!("Can't read the vault: {e}"))?;
    let notes: Vec<PathBuf> = vault_index.notes.iter().map(|n| n.path.clone()).collect();
    index.refresh(&notes);

    // -- Block ids for tasks that will be mirrored, and for copies.
    let mut requests: BTreeMap<PathBuf, Vec<Request>> = BTreeMap::new();
    {
        let by_id = index.by_block_id();
        let mut taken: HashSet<String> = by_id.keys().map(|s| s.to_string()).collect();
        let mut renumber = |t: &TaskItem, taken: &mut HashSet<String>| {
            let id = new_block_id(|c| taken.contains(c));
            taken.insert(id.clone());
            requests.entry(t.path.clone()).or_default().push(Request {
                locator: Locator::Line { line: t.line, raw: t.raw.clone() },
                edits: vec![TaskEdit::SetBlockId(id)],
            });
        };
        for (id, items) in &by_id {
            if items.len() < 2 {
                continue;
            }
            let keep = store
                .links
                .get(*id)
                .and_then(|l| items.iter().position(|t| rel(root, &t.path) == l.path))
                .unwrap_or(0);
            for (i, t) in items.iter().enumerate() {
                if i != keep {
                    renumber(t, &mut taken);
                }
            }
        }
        for t in index.tasks() {
            if t.block_id().is_none() && t.is_open() && t.day().is_some() {
                renumber(t, &mut taken);
            }
        }
    }
    for (path, reqs) in &requests {
        match edit_file(path, reqs) {
            Ok(found) => report.note_edits += found.iter().filter(|f| **f).count(),
            Err(err) => report.errors.push(format!("{}: {err}", rel(root, path).display())),
        }
        index.refresh_file(path);
    }

    // -- The list.
    let list = api.ensure_list(store.list.clone(), LIST_TITLE.to_string())?;
    store.list = Some(list.id.clone());
    report.list_title = list.title.clone();
    report.default_list = list.id.clone();
    report.lists = api.lists().unwrap_or_default();
    let writable = |id: &str| report.lists.iter().any(|l| l.id == id && l.writable);
    // Forget choices for tasks that are gone or lists that no longer exist.
    {
        let by_id = index.by_block_id();
        let lists_known = !report.lists.is_empty();
        store.list_choices.retain(|id, list| by_id.contains_key(id.as_str()) && (!lists_known || writable(list)));
    }

    // -- Existing pairs.
    let ids: Vec<String> = store.links.keys().cloned().collect();
    let keys: Vec<ReminderKey> = ids
        .iter()
        .map(|id| {
            let l = &store.links[id];
            ReminderKey { identifier: l.reminder.clone(), external_id: l.external.clone(), url: Some(task_url(id)) }
        })
        .collect();
    let fetched = if keys.is_empty() { Ok(Vec::new()) } else { api.get(keys) };
    if let Err(err) = &fetched {
        report.errors.push(format!("Reminders: {err}"));
    }
    let mut list_exists: HashMap<String, Option<bool>> = HashMap::new();
    let mut plans: Vec<(String, Plan, Option<PathBuf>)> = Vec::new();
    {
        let by_id = index.by_block_id();
        for (i, id) in ids.iter().enumerate() {
            let link = &store.links[id];
            let (md, file) = match by_id.get(id.as_str()) {
                Some(items) => (MdLookup::Found(md_side(root, index, items[0])), Some(items[0].path.clone())),
                None => (md_missing(root, index, link), None),
            };
            let rem = match &fetched {
                Err(_) => RemLookup::Unknown,
                Ok(found) => match found.get(i).cloned().flatten() {
                    Some(r) => RemLookup::Found(r),
                    None => {
                        let exists = *list_exists.entry(link.list.clone()).or_insert_with(|| api.list_exists(link.list.clone()).ok());
                        match exists {
                            Some(true) => RemLookup::Gone,
                            Some(false) => RemLookup::ListGone,
                            None => RemLookup::Unknown,
                        }
                    }
                },
            };
            plans.push((id.clone(), reconcile(link, md, rem, now, today), file));
        }
    }

    // Note edits, one write per note.
    let mut md_ok: HashMap<String, bool> = HashMap::new();
    let mut by_file: BTreeMap<PathBuf, Vec<(String, Request)>> = BTreeMap::new();
    for (id, plan, file) in &plans {
        if plan.md.is_empty() {
            continue;
        }
        match file {
            Some(f) => by_file
                .entry(f.clone())
                .or_default()
                .push((id.clone(), Request { locator: Locator::BlockId(id.clone()), edits: plan.md.clone() })),
            None => {
                md_ok.insert(id.clone(), false);
            }
        }
    }
    for (path, reqs) in &by_file {
        let requests: Vec<Request> = reqs.iter().map(|(_, r)| r.clone()).collect();
        match edit_file(path, &requests) {
            Ok(found) => {
                for ((id, _), ok) in reqs.iter().zip(found) {
                    md_ok.insert(id.clone(), ok);
                    report.note_edits += ok as usize;
                }
            }
            Err(err) => {
                report.errors.push(format!("{}: {err}", rel(root, path).display()));
                for (id, _) in reqs {
                    md_ok.insert(id.clone(), false);
                }
            }
        }
        index.refresh_file(path);
    }

    // Reminder changes, then the new base for every pair that fully succeeded.
    for (id, plan, _) in plans {
        if !md_ok.get(&id).copied().unwrap_or(true) {
            continue;
        }
        let old = &store.links[&id];
        let mut ok = true;
        if plan.delete_reminder {
            match api.delete(old.reminder.clone()) {
                Ok(()) => report.deleted += 1,
                Err(err) => {
                    report.errors.push(format!("Reminders: {err}"));
                    ok = false;
                }
            }
        }
        // A list chosen in the planner moves the reminder there.
        let mut patch = plan.rem.clone();
        let mut moving = None;
        if let (Some(link), Some(choice)) = (&plan.link, store.list_choices.get(&id))
            && *choice != link.list
        {
            patch.get_or_insert_with(ReminderPatch::default).list = Some(choice.clone());
            moving = Some(choice.clone());
        }
        let mut moved: Option<ReminderData> = None;
        if let Some(patch) = patch {
            let target = plan.link.as_ref().map(|l| l.reminder.clone()).unwrap_or_else(|| old.reminder.clone());
            match api.update(target, patch) {
                Ok(data) => {
                    report.updated += 1;
                    moved = Some(data);
                }
                Err(err) => {
                    report.errors.push(format!("Reminders: {err}"));
                    ok = false;
                }
            }
        }
        if ok {
            let mut plan = plan;
            if let (Some(link), Some(data)) = (plan.link.as_mut(), &moved) {
                // Moving between accounts can give the reminder a new identity.
                link.reminder = data.identifier.clone();
                if data.external_id.is_some() {
                    link.external = data.external_id.clone();
                }
                link.list = data.list_id.clone();
            }
            if moving.is_some() || plan.link.is_none() {
                store.list_choices.remove(&id);
            }
            match plan.link {
                Some(link) => {
                    if let Some(since) = link.md_missing_since {
                        let left = super::reconcile::MD_GRACE - (now - since);
                        report.wake_in = Some(report.wake_in.map_or(left, |w| w.min(left)).max(1));
                    }
                    if let Some(since) = link.rem_missing_since {
                        let left = super::reconcile::REM_GRACE - (now - since);
                        report.wake_in = Some(report.wake_in.map_or(left, |w| w.min(left)).max(1));
                    }
                    store.links.insert(id, link);
                }
                None => {
                    store.links.remove(&id);
                }
            }
        }
    }

    // -- New tasks with a day.
    let by_id = index.by_block_id();
    let candidates: Vec<&TaskItem> = index
        .tasks()
        .filter(|t| t.is_open() && t.day().is_some())
        .filter(|t| t.block_id().is_some_and(|id| !store.links.contains_key(id) && by_id.get(id).is_some_and(|v| v.len() == 1)))
        .collect();
    if !candidates.is_empty() {
        // A reminder may already point at the task (the store was lost):
        // adopt it rather than creating a duplicate.
        let keys = candidates
            .iter()
            .map(|t| ReminderKey { identifier: String::new(), external_id: None, url: Some(task_url(t.block_id().unwrap_or(""))) })
            .collect();
        match api.get(keys) {
            Ok(existing) => {
                for (t, found) in candidates.into_iter().zip(existing) {
                    let id = t.block_id().unwrap_or_default().to_string();
                    let rem = match found {
                        Some(rem) => Ok(rem),
                        None => {
                            let patch = ReminderPatch {
                                title: Some(t.title.clone()),
                                day: Some(t.day()),
                                completed: None,
                                priority: Some(md_priority_class(t.task.priority)).filter(|p| *p != 0),
                                url: Some(Some(task_url(&id))),
                                list: None,
                            };
                            let target = store.list_choices.get(&id).filter(|l| writable(l)).cloned().unwrap_or_else(|| list.id.clone());
                            api.create(target, patch).inspect(|_| report.created += 1)
                        }
                    };
                    match rem {
                        Ok(rem) => {
                            if store.list_choices.get(&id) == Some(&rem.list_id) {
                                store.list_choices.remove(&id);
                            }
                            store.links.insert(id, new_link(rel(root, &t.path), &rem));
                        }
                        Err(err) => report.errors.push(format!("Reminders: {err}")),
                    }
                }
            }
            Err(err) => report.errors.push(format!("Reminders: {err}")),
        }
    }

    report.linked = store.links.len();
    if *store != before {
        store.save().map_err(|e| format!("Can't save the sync state: {e}"))?;
    }
    Ok(report)
}

// -- The thread ---------------------------------------------------------------

/// Sync status, shown in Settings.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct SyncState {
    pub enabled: bool,
    pub access: Option<Access>,
    pub syncing: bool,
    pub linked: usize,
    pub list: Option<String>,
    pub last_sync: Option<chrono::DateTime<chrono::Local>>,
    pub error: Option<String>,
    /// Reminder lists (writable first) and the one new reminders go to.
    pub lists: Arc<Vec<ReminderList>>,
    pub default_list: Option<String>,
    /// Block id → the list its reminder is in (or was planned into).
    pub task_lists: Arc<HashMap<String, String>>,
}

enum Msg {
    Configure { vault: Option<PathBuf>, enabled: bool },
    Poke,
    RequestAccess,
    SetList { block_id: String, list: String },
    SetDefaultList { list: String },
}

/// Handle to the sync thread.
#[derive(Clone)]
pub struct Engine {
    tx: Sender<Msg>,
    state: Arc<Mutex<SyncState>>,
}

impl Engine {
    /// Start the EventKit thread and the sync thread. `on_update` is called
    /// (from the sync thread) whenever [`Engine::state`] changes.
    pub fn start(on_update: impl Fn() + Send + 'static) -> (Engine, EventKit) {
        let (tx, rx) = mpsc::channel();
        let poke = Mutex::new(tx.clone());
        let ek = EventKit::start(move || {
            if let Ok(tx) = poke.lock() {
                let _ = tx.send(Msg::Poke);
            }
        });
        let state = Arc::new(Mutex::new(SyncState::default()));
        let (api, shared) = (ek.clone(), state.clone());
        let spawned = std::thread::Builder::new()
            .name("safire-reminders".into())
            .spawn(move || sync_thread(api, rx, shared, on_update));
        if let Err(err) = spawned {
            eprintln!("safire: can't start the Reminders sync: {err}");
        }
        (Engine { tx, state }, ek)
    }

    pub fn configure(&self, vault: Option<PathBuf>, enabled: bool) {
        let _ = self.tx.send(Msg::Configure { vault, enabled });
    }

    /// Something may have changed: run a pass soon.
    pub fn poke(&self) {
        let _ = self.tx.send(Msg::Poke);
    }

    /// Put the task's reminder in `list` (creating it there, or moving it).
    pub fn set_list(&self, block_id: String, list: String) {
        if let Ok(mut s) = self.state.lock() {
            // Show the choice right away; the next pass makes it so.
            let mut lists = (*s.task_lists).clone();
            lists.insert(block_id.clone(), list.clone());
            s.task_lists = Arc::new(lists);
        }
        let _ = self.tx.send(Msg::SetList { block_id, list });
    }

    /// New reminders go to `list` from now on, and the ones in the old
    /// default list move there (from Settings).
    pub fn set_default_list(&self, list: String) {
        if let Ok(mut s) = self.state.lock() {
            // Show the choice right away; the next pass makes it so.
            if let Some(title) = s.lists.iter().find(|l| l.id == list).map(|l| l.title.clone()) {
                s.list = Some(title);
            }
            s.default_list = Some(list.clone());
        }
        let _ = self.tx.send(Msg::SetDefaultList { list });
    }

    /// Ask for Reminders access again (from Settings).
    pub fn request_access(&self) {
        let _ = self.tx.send(Msg::RequestAccess);
    }

    pub fn state(&self) -> SyncState {
        self.state.lock().map(|s| s.clone()).unwrap_or_default()
    }
}

fn sync_thread(api: EventKit, rx: Receiver<Msg>, shared: Arc<Mutex<SyncState>>, on_update: impl Fn()) {
    let mut vault: Option<PathBuf> = None;
    let mut enabled = false;
    let mut store: Option<Store> = None;
    let mut index = TaskIndex::default();
    let mut asked = false;
    let mut wake = Duration::from_secs(30);
    let mut choices: Vec<(String, String)> = Vec::new();
    let mut default_list: Option<String> = None;
    let set = |f: &dyn Fn(&mut SyncState)| {
        if let Ok(mut s) = shared.lock() {
            let before = s.clone();
            f(&mut s);
            if *s != before {
                drop(s);
                on_update();
            }
        }
    };
    loop {
        let mut ask = false;
        let mut handle = |msg: Msg, vault: &mut Option<PathBuf>, enabled: &mut bool, ask: &mut bool| match msg {
            Msg::Configure { vault: v, enabled: e } => {
                *vault = v;
                *enabled = e;
            }
            Msg::Poke => {}
            Msg::RequestAccess => *ask = true,
            Msg::SetList { block_id, list } => choices.push((block_id, list)),
            Msg::SetDefaultList { list } => default_list = Some(list),
        };
        match rx.recv_timeout(wake) {
            Ok(msg) => handle(msg, &mut vault, &mut enabled, &mut ask),
            Err(RecvTimeoutError::Timeout) => {}
            Err(RecvTimeoutError::Disconnected) => return,
        }
        // Let a burst (a save, our own writes echoing back) settle.
        while let Ok(msg) = rx.recv_timeout(Duration::from_millis(300)) {
            handle(msg, &mut vault, &mut enabled, &mut ask);
        }
        wake = Duration::from_secs(30);
        set(&|s| s.enabled = enabled);
        let Some(root) = vault.clone().filter(|_| enabled) else { continue };

        let mut access = EventKit::reminders_access();
        if access == Access::NotDetermined && (!asked || ask) {
            asked = true;
            access = api.request_reminders_access();
        }
        set(&|s| s.access = Some(access));
        if access != Access::Full {
            continue;
        }
        if store.as_ref().is_none_or(|s| s.vault != root) {
            store = Some(Store::load(&root));
            index = TaskIndex::default();
        }
        let Some(store) = store.as_mut() else { continue };
        if let Some(list) = default_list.take() {
            store.set_default_list(list);
        }
        for (id, list) in choices.drain(..) {
            store.list_choices.insert(id, list);
        }
        set(&|s| s.syncing = true);
        let now = chrono::Local::now();
        let result = run_pass(&api, &root, store, &mut index, now.timestamp(), now.date_naive());
        match result {
            Ok(report) => {
                if let Some(secs) = report.wake_in {
                    wake = Duration::from_secs(secs.clamp(1, 30) as u64);
                }
                for err in &report.errors {
                    eprintln!("safire: reminders sync: {err}");
                }
                let error = report.errors.first().cloned();
                let mut task_lists: HashMap<String, String> =
                    store.links.iter().map(|(id, l)| (id.clone(), l.list.clone())).collect();
                task_lists.extend(store.list_choices.iter().map(|(id, l)| (id.clone(), l.clone())));
                let task_lists = Arc::new(task_lists);
                let lists = Arc::new(report.lists.clone());
                set(&|s| {
                    s.syncing = false;
                    s.linked = report.linked;
                    s.list = Some(report.list_title.clone());
                    s.last_sync = Some(now);
                    s.error = error.clone();
                    if *s.lists != *lists {
                        s.lists = lists.clone();
                    }
                    s.default_list = Some(report.default_list.clone());
                    if *s.task_lists != *task_lists {
                        s.task_lists = task_lists.clone();
                    }
                });
            }
            Err(err) => {
                eprintln!("safire: reminders sync: {err}");
                set(&|s| {
                    s.syncing = false;
                    s.error = Some(err.clone());
                });
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::cell::RefCell;
    use std::fs;

    /// Reminders in memory.
    #[derive(Default)]
    struct Fake {
        lists: RefCell<Vec<String>>,
        items: RefCell<Vec<ReminderData>>,
        next: RefCell<u32>,
        clock: RefCell<f64>,
    }

    impl Fake {
        fn tick(&self) -> f64 {
            *self.clock.borrow_mut() += 1.;
            // Reminder edits are always "newer" than the notes in these tests
            // unless a test says otherwise.
            1e12 + *self.clock.borrow()
        }

        fn find(&self, title: &str) -> ReminderData {
            self.items.borrow().iter().find(|r| r.title == title).cloned().unwrap_or_else(|| panic!("no reminder {title}"))
        }

        fn edit(&self, title: &str, f: impl FnOnce(&mut ReminderData)) {
            let m = self.tick();
            let mut items = self.items.borrow_mut();
            let r = items.iter_mut().find(|r| r.title == title).unwrap();
            f(r);
            r.modified = Some(m);
        }
    }

    impl Reminders for Fake {
        fn lists(&self) -> Result<Vec<ReminderList>, String> {
            Ok(self
                .lists
                .borrow()
                .iter()
                .map(|id| ReminderList { id: id.clone(), title: id.clone(), source: "iCloud".into(), writable: true, color: None })
                .collect())
        }
        fn ensure_list(&self, id: Option<String>, title: String) -> Result<ReminderList, String> {
            let mut lists = self.lists.borrow_mut();
            let id = match id {
                Some(i) if lists.contains(&i) => i,
                // A deleted list's place goes to "Reminders' default list".
                Some(_) if !lists.is_empty() => lists[0].clone(),
                _ => {
                    *self.next.borrow_mut() += 1;
                    let i = format!("L{}", self.next.borrow());
                    lists.push(i.clone());
                    i
                }
            };
            Ok(ReminderList { id, title, source: "iCloud".into(), writable: true, color: None })
        }
        fn list_exists(&self, id: String) -> Result<bool, String> {
            Ok(self.lists.borrow().contains(&id))
        }
        fn get(&self, keys: Vec<ReminderKey>) -> Result<Vec<Option<ReminderData>>, String> {
            let items = self.items.borrow();
            Ok(keys
                .iter()
                .map(|k| {
                    items
                        .iter()
                        .find(|r| r.identifier == k.identifier)
                        .or_else(|| items.iter().find(|r| k.url.is_some() && r.url == k.url))
                        .cloned()
                })
                .collect())
        }
        fn create(&self, list_id: String, patch: ReminderPatch) -> Result<ReminderData, String> {
            *self.next.borrow_mut() += 1;
            let r = ReminderData {
                identifier: format!("R{}", self.next.borrow()),
                external_id: None,
                list_id,
                title: patch.title.unwrap_or_default(),
                day: patch.day.flatten(),
                time: None,
                completed: patch.completed.unwrap_or(false),
                completion_day: None,
                priority: patch.priority.unwrap_or(0),
                url: patch.url.flatten(),
                modified: Some(0.),
            };
            self.items.borrow_mut().push(r.clone());
            Ok(r)
        }
        fn update(&self, identifier: String, patch: ReminderPatch) -> Result<ReminderData, String> {
            let mut items = self.items.borrow_mut();
            let r = items.iter_mut().find(|r| r.identifier == identifier).ok_or("gone")?;
            if let Some(t) = patch.title {
                r.title = t;
            }
            if let Some(d) = patch.day {
                r.day = d;
            }
            if let Some(c) = patch.completed {
                r.completed = c;
            }
            if let Some(p) = patch.priority {
                r.priority = p;
            }
            if let Some(l) = patch.list {
                r.list_id = l;
            }
            r.modified = Some(0.);
            Ok(r.clone())
        }
        fn delete(&self, identifier: String) -> Result<(), String> {
            self.items.borrow_mut().retain(|r| r.identifier != identifier);
            Ok(())
        }
    }

    struct Env {
        root: PathBuf,
        fake: Fake,
        store: Store,
        index: TaskIndex,
        now: i64,
    }

    fn d(s: &str) -> NaiveDate {
        NaiveDate::parse_from_str(s, "%Y-%m-%d").unwrap()
    }

    impl Env {
        fn new(name: &str) -> Env {
            let root = std::env::temp_dir().join(format!("safire-engine-{name}-{}", std::process::id()));
            let _ = fs::remove_dir_all(&root);
            fs::create_dir_all(&root).unwrap();
            let root = root.canonicalize().unwrap();
            let mut store = Store::default();
            store.vault = root.clone();
            Env { store, root, fake: Fake::default(), index: TaskIndex::default(), now: 1_000 }
        }

        fn write(&self, name: &str, text: &str) {
            let p = self.root.join(name);
            fs::create_dir_all(p.parent().unwrap()).unwrap();
            fs::write(p, text).unwrap();
        }

        fn read(&self, name: &str) -> String {
            fs::read_to_string(self.root.join(name)).unwrap()
        }

        fn pass(&mut self) -> PassReport {
            let r = run_pass(&self.fake, &self.root, &mut self.store, &mut self.index, self.now, d("2026-11-13")).unwrap();
            assert!(r.errors.is_empty(), "{:?}", r.errors);
            r
        }

        fn later(&mut self, secs: i64) {
            self.now += secs;
        }
    }

    impl Drop for Env {
        fn drop(&mut self) {
            let _ = fs::remove_dir_all(&self.root);
        }
    }

    fn id_of(line: &str) -> String {
        line.rsplit_once('^').unwrap().1.trim().to_string()
    }

    #[test]
    fn only_tasks_with_a_day_are_mirrored() {
        let mut env = Env::new("mirror");
        env.write("Note.md", "- [ ] Someday\n- [ ] Call Bob ⏳ 2026-11-14\n- [x] Old 📅 2025-01-01\n");
        let r = env.pass();
        assert_eq!(r.created, 1);
        let text = env.read("Note.md");
        let line = text.lines().nth(1).unwrap();
        assert!(line.starts_with("- [ ] Call Bob ⏳ 2026-11-14 ^"), "{text}");
        assert_eq!(text.lines().next(), Some("- [ ] Someday"));
        let rem = env.fake.find("Call Bob");
        assert_eq!(rem.day, Some(d("2026-11-14")));
        assert_eq!(rem.url, Some(task_url(&id_of(line))));
        // Idempotent.
        let again = env.pass();
        assert_eq!((again.created, again.updated, again.note_edits), (0, 0, 0));
    }

    #[test]
    fn changes_flow_both_ways() {
        let mut env = Env::new("both");
        env.write("Note.md", "- [ ] Call Bob ⏳ 2026-11-14\n");
        env.pass();
        // Reminders → notes.
        env.fake.edit("Call Bob", |r| {
            r.day = Some(d("2026-11-16"));
            r.completed = true;
            r.completion_day = Some(d("2026-11-13"));
        });
        let r = env.pass();
        assert_eq!(r.note_edits, 1);
        let text = env.read("Note.md");
        assert!(text.starts_with("- [x] Call Bob ⏳ 2026-11-16 ✅ 2026-11-13 ^"), "{text}");
        assert_eq!(env.pass().note_edits, 0);
        // Notes → Reminders.
        let id = id_of(text.lines().next().unwrap());
        env.write("Note.md", &format!("- [ ] Call Bob about the car ⏫ ⏳ 2026-11-17 ^{id}\n"));
        let r = env.pass();
        assert_eq!(r.updated, 1);
        let rem = env.fake.find("Call Bob about the car");
        assert_eq!((rem.day, rem.completed, rem.priority), (Some(d("2026-11-17")), false, 1));
        let quiet = env.pass();
        assert_eq!((quiet.created, quiet.updated, quiet.deleted, quiet.note_edits, quiet.linked), (0, 0, 0, 0, 1));
    }

    #[test]
    fn moving_a_task_keeps_its_reminder() {
        let mut env = Env::new("move");
        env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n");
        env.pass();
        let line = env.read("A.md");
        env.write("A.md", "");
        env.write("Sub/B.md", &format!("# B\n{line}"));
        let r = env.pass();
        assert_eq!((r.created, r.deleted), (0, 0));
        assert_eq!(env.store.links.values().next().unwrap().path, PathBuf::from("Sub/B.md"));
        assert_eq!(env.fake.items.borrow().len(), 1);
    }

    #[test]
    fn deleting_a_task_deletes_its_reminder_after_grace() {
        let mut env = Env::new("delete-md");
        env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n- [ ] Keep 📅 2026-11-30\n");
        env.pass();
        let text = env.read("A.md");
        env.write("A.md", text.lines().nth(1).unwrap());
        assert_eq!(env.pass().deleted, 0);
        assert_eq!(env.fake.items.borrow().len(), 2);
        env.later(super::super::reconcile::MD_GRACE);
        assert_eq!(env.pass().deleted, 1);
        assert_eq!(env.fake.items.borrow().len(), 1);
        assert_eq!(env.fake.find("Keep").title, "Keep");
    }

    #[test]
    fn deleting_a_reminder_cancels_the_task() {
        let mut env = Env::new("delete-rem");
        env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n");
        env.pass();
        let ident = env.fake.find("Pay rent").identifier;
        env.fake.delete(ident).unwrap();
        env.pass();
        assert!(env.read("A.md").starts_with("- [ ] Pay rent"));
        env.later(super::super::reconcile::REM_GRACE);
        env.pass();
        let text = env.read("A.md");
        assert!(text.starts_with("- [-] Pay rent 📅 2026-11-30 ❌ 2026-11-13 ^"), "{text}");
        assert!(env.store.links.is_empty());
        // Cancelled tasks aren't mirrored again.
        assert_eq!(env.pass().created, 0);
    }

    #[test]
    fn a_deleted_list_is_recreated() {
        let mut env = Env::new("list");
        env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n");
        env.pass();
        env.fake.lists.borrow_mut().clear();
        env.fake.items.borrow_mut().clear();
        let r = env.pass();
        assert_eq!(r.created, 1);
        assert_ne!(env.fake.find("Pay rent").list_id, "L1");
        assert!(env.read("A.md").starts_with("- [ ] Pay rent"));
    }

    #[test]
    fn a_chosen_default_list_takes_the_reminders_along() {
        let mut env = Env::new("default");
        env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n- [ ] Report ⏳ 2026-11-14 ^rep001\n");
        env.fake.lists.borrow_mut().push("Work".into());
        env.store.list_choices.insert("rep001".into(), "Work".into());
        env.pass();
        let first = env.store.list.clone().unwrap();
        assert_eq!(env.fake.find("Pay rent").list_id, first);
        env.fake.lists.borrow_mut().push("Main".into());
        env.store.set_default_list("Main".into());
        let r = env.pass();
        assert_eq!(r.updated, 1);
        assert_eq!(env.fake.find("Pay rent").list_id, "Main");
        assert_eq!(env.fake.find("Report").list_id, "Work");
        assert_eq!(r.default_list, "Main");
        // New ones go there too.
        env.write("B.md", "- [ ] Call Bob ⏳ 2026-11-14\n");
        assert_eq!(env.pass().created, 1);
        assert_eq!(env.fake.find("Call Bob").list_id, "Main");
        // Deleting the old list makes nothing again.
        env.fake.lists.borrow_mut().retain(|l| *l != first);
        env.pass();
        assert!(!env.fake.lists.borrow().contains(&first));
        assert_eq!(env.fake.lists.borrow().len(), 2);
    }

    #[test]
    fn a_deleted_default_list_gives_way_to_another() {
        let mut env = Env::new("gone");
        env.fake.lists.borrow_mut().push("Main".into());
        env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n");
        env.pass();
        let first = env.store.list.clone().unwrap();
        env.fake.lists.borrow_mut().retain(|l| *l != first);
        env.fake.items.borrow_mut().clear();
        let r = env.pass();
        assert_eq!(r.created, 1);
        assert_eq!(env.fake.find("Pay rent").list_id, "Main");
        assert_eq!(env.fake.lists.borrow().as_slice(), ["Main".to_string()]);
    }

    #[test]
    fn copied_lines_get_their_own_id() {
        let mut env = Env::new("dupe");
        env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n");
        env.pass();
        let line = env.read("A.md");
        env.write("A.md", &format!("{line}{line}"));
        let r = env.pass();
        assert_eq!(r.created, 1);
        let text = env.read("A.md");
        let ids: HashSet<String> = text.lines().map(id_of).collect();
        assert_eq!(ids.len(), 2);
        assert_eq!(env.fake.items.borrow().len(), 2);
    }

    #[test]
    fn a_lost_store_adopts_existing_reminders() {
        let mut env = Env::new("adopt");
        env.write("A.md", "- [ ] Pay rent 📅 2026-11-30\n");
        env.pass();
        env.store.links.clear();
        let r = env.pass();
        assert_eq!(r.created, 0);
        assert_eq!(env.fake.items.borrow().len(), 1);
        assert_eq!(env.store.links.len(), 1);
    }

    #[test]
    fn recurring_task_completed_in_reminders() {
        let mut env = Env::new("recur");
        env.write("A.md", "- [ ] Water plants 🔁 every week 📅 2026-11-13\n");
        env.pass();
        env.fake.edit("Water plants", |r| {
            r.completed = true;
            r.completion_day = Some(d("2026-11-13"));
        });
        env.pass();
        let text = env.read("A.md");
        let lines: Vec<&str> = text.lines().collect();
        assert_eq!(lines[0], "- [ ] Water plants 🔁 every week 📅 2026-11-20", "{text}");
        assert!(lines[1].starts_with("- [x] Water plants 🔁 every week 📅 2026-11-13 ✅ 2026-11-13 ^"));
        // The next occurrence becomes a reminder of its own on the next pass.
        let r = env.pass();
        assert_eq!(r.created, 1);
        assert_eq!(env.fake.items.borrow().len(), 2);
    }

    #[test]
    fn planned_into_a_chosen_list_and_moved() {
        let mut env = Env::new("lists");
        env.fake.lists.borrow_mut().push("Work".into());
        env.write("A.md", "- [ ] Report ⏳ 2026-11-14 ^rep001\n- [ ] Other ⏳ 2026-11-14\n");
        env.store.list_choices.insert("rep001".into(), "Work".into());
        let r = env.pass();
        assert_eq!(r.created, 2);
        assert_eq!(env.fake.find("Report").list_id, "Work");
        assert_ne!(env.fake.find("Other").list_id, "Work");
        assert!(env.store.list_choices.is_empty());
        // Moving a planned task to another list moves its reminder.
        let other = id_of(env.read("A.md").lines().nth(1).unwrap());
        env.store.list_choices.insert(other.clone(), "Work".into());
        let r = env.pass();
        assert_eq!(r.updated, 1);
        assert_eq!(env.fake.find("Other").list_id, "Work");
        assert_eq!(env.store.links[&other].list, "Work");
        assert!(env.store.list_choices.is_empty());
        assert_eq!(env.pass().updated, 0);
    }

    #[test]
    fn unschedule_and_reschedule_keeps_the_pair() {
        let mut env = Env::new("unplan");
        env.write("A.md", "- [ ] Pay rent ⏳ 2026-11-30\n");
        env.pass();
        let id = id_of(&env.read("A.md"));
        env.write("A.md", &format!("- [ ] Pay rent ^{id}\n"));
        env.pass();
        assert_eq!(env.fake.find("Pay rent").day, None);
        env.fake.edit("Pay rent", |r| r.day = Some(d("2026-12-01")));
        env.pass();
        assert_eq!(env.read("A.md"), format!("- [ ] Pay rent ⏳ 2026-12-01 ^{id}\n"));
        assert_eq!(env.fake.items.borrow().len(), 1);
    }
}
