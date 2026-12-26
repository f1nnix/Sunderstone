//! Watching the vault folder for changes made by other programs (Swift
//! `VaultWatcher`): `notify` (FSEvents on macOS, inotify on Linux) feeds a
//! `sunderstone-watch` thread that gathers what arrives in a quarter of a second
//! into one [`WatchEvent`] and hands it to the runtime thread.
//!
//! A shell can watch instead ([`Watcher`], `Config::watcher`): iOS has no
//! FSEvents, and its file presenter hears iCloud Drive's and File
//! Providers' coordinated writes, which a kernel watcher may not. It tells
//! a [`WatchSink`] what changed; the sink applies the rules below (hidden
//! paths dropped, too many paths a resync) and hands the event to the
//! runtime thread, tagged so a watch that was replaced is not heard.
//!
//! The watcher only says *that* something changed and roughly what; the
//! core then looks at the disk itself (rescans, compares stamps), so
//! coalesced, reordered or dropped events cannot leave it out of date.
//!
//! "Roughly": FSEvents keeps the flags of a path's recent events on its
//! later ones, so for several seconds after a file was made (5 to 12 s on
//! macOS 26) every event for it says ItemCreated too, and an edit of a
//! file just made (by any program, or before the watch started) comes as
//! a structural change. That is the safe side (a rescan too many); telling
//! a stale flag from a real creation would need the file's history (a
//! Finder copy keeps the original's creation date), so it isn't tried.

use std::collections::BTreeSet;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc;
use std::time::{Duration, Instant};

use sunderstone_app::WatchEvent;
use notify::event::ModifyKind;
use notify::{EventKind, RecursiveMode, Watcher as _};

use crate::CoreApp;
use crate::disk::is_hidden;
use crate::exec::Inbox;

/// Events arriving within this long of the first one are reported together.
pub const DEBOUNCE: Duration = Duration::from_millis(250);
/// A batch naming more paths than this is reported as `Resync` (a checkout,
/// an unpacked archive): checking everything is cheaper than the list.
pub const MAX_PATHS: usize = 1000;

/// Watches vault folders for the runtime, in place of `notify`
/// (`Config::watcher`; iOS: a file presenter in the shell).
pub trait Watcher: Send + Sync + 'static {
    /// Start watching `root` (absolute, as the core named it), telling
    /// `sink` what changes under it until the returned value is dropped
    /// (the core stopped the watch, or started another). An error ends the
    /// core's stream: it then rescans on its poll instead. Called on the
    /// runtime thread: return at once.
    fn watch(&self, root: &str, sink: WatchSink) -> Result<Box<dyn Send>, String>;
}

/// Where a shell's watcher reports changes ([`Watcher`]). Cheap to clone;
/// any thread. What it hears after its watch ended is dropped.
#[derive(Clone)]
pub struct WatchSink {
    paths: Arc<Paths>,
    deliver: Arc<dyn Fn(WatchEvent) + Send + Sync>,
}

impl WatchSink {
    pub(crate) fn new(root: &str, deliver: impl Fn(WatchEvent) + Send + Sync + 'static) -> WatchSink {
        let given = PathBuf::from(root);
        let real = std::fs::canonicalize(&given).unwrap_or_else(|_| given.clone());
        WatchSink { paths: Arc::new(Paths { given, real }), deliver: Arc::new(deliver) }
    }

    /// Files or folders changed: absolute paths under the root (the
    /// root's own, or its real path's). `structure`: something may have
    /// been created, removed, renamed or moved. Hidden paths are dropped
    /// (but panes, scripts and skills), as the `notify` watcher drops them; a batch
    /// of only those is no news.
    pub fn changed(&self, structure: bool, paths: &[String]) {
        let kind = if structure { Kind::Structure } else { Kind::Content };
        let mut batch = Batch::default();
        if paths.is_empty() {
            batch.mark(kind);
        }
        for path in paths {
            batch.add_path(&self.paths, Path::new(path), kind);
        }
        if let Some(event) = batch.finish() {
            (self.deliver)(event);
        }
    }

    /// The watcher lost track (its folder moved, it was suspended): the
    /// core checks everything.
    pub fn resync(&self) {
        (self.deliver)(WatchEvent::Resync);
    }
}

/// A running watch. Dropping it stops it; a batch being gathered is thrown
/// away.
pub(crate) struct Watching {
    stop: Arc<AtomicBool>,
    _watcher: notify::RecommendedWatcher,
}

impl Drop for Watching {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
    }
}

/// Starts watching `root` (recursively). Batches go to
/// `Rt::watch_event(serial, …)`.
pub(crate) fn start<A: CoreApp>(root: &str, serial: u64, inbox: Inbox<A>) -> Result<Watching, String> {
    let given = PathBuf::from(root);
    let real = std::fs::canonicalize(&given).map_err(|err| format!("{root}: {err}"))?;
    let (tx, rx) = mpsc::channel::<notify::Result<notify::Event>>();
    let mut watcher = notify::recommended_watcher(tx).map_err(|err| format!("{root}: {err}"))?;
    watcher
        .watch(&real, RecursiveMode::Recursive)
        .map_err(|err| format!("{root}: {err}"))?;
    let stop = Arc::new(AtomicBool::new(false));
    let flag = stop.clone();
    std::thread::Builder::new()
        .name("sunderstone-watch".into())
        .spawn(move || gather(&rx, Paths { given, real }, &flag, serial, &inbox))
        .map_err(|err| format!("cannot start the watcher thread: {err}"))?;
    Ok(Watching {
        stop,
        _watcher: watcher,
    })
}

fn gather<A: CoreApp>(
    rx: &mpsc::Receiver<notify::Result<notify::Event>>,
    paths: Paths,
    stop: &AtomicBool,
    serial: u64,
    inbox: &Inbox<A>,
) {
    let activity = inbox.activity().clone();
    loop {
        let mut batch = Batch::default();
        // Wait for something that matters.
        loop {
            if stop.load(Ordering::SeqCst) {
                return;
            }
            match rx.recv_timeout(Duration::from_secs(1)) {
                Ok(event) => {
                    if batch.add(&paths, event) {
                        break;
                    }
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
                Err(mpsc::RecvTimeoutError::Disconnected) => return,
            }
        }
        // Gather the rest of the burst.
        activity.inc();
        let deadline = Instant::now() + DEBOUNCE;
        let mut gone = false;
        loop {
            match rx.recv_timeout(deadline.saturating_duration_since(Instant::now())) {
                Ok(event) => {
                    batch.add(&paths, event);
                }
                Err(mpsc::RecvTimeoutError::Timeout) => break,
                Err(mpsc::RecvTimeoutError::Disconnected) => {
                    gone = true;
                    break;
                }
            }
        }
        if !stop.load(Ordering::SeqCst)
            && let Some(event) = batch.finish()
        {
            inbox.task(move |rt| rt.watch_event(serial, event));
        }
        activity.dec();
        if gone {
            return;
        }
    }
}

/// The vault folder as the core named it and as the system reports it
/// (`/var/…` is `/private/var/…` on macOS).
pub(crate) struct Paths {
    pub given: PathBuf,
    pub real: PathBuf,
}

impl Paths {
    /// `path` under the root the core knows, and whether it is the root.
    fn relative<'a>(&self, path: &'a Path) -> Option<&'a Path> {
        path.strip_prefix(&self.real)
            .ok()
            .or_else(|| path.strip_prefix(&self.given).ok())
    }
}

/// What one event says.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub(crate) enum Kind {
    Ignore,
    Content,
    Structure,
    Resync,
}

/// What a `notify` event means for the vault (Swift `VaultWatcher.classify`).
pub(crate) fn classify(event: &notify::Event) -> Kind {
    if event.need_rescan() {
        return Kind::Resync;
    }
    match event.kind {
        EventKind::Access(_) => Kind::Ignore,
        EventKind::Create(_) | EventKind::Remove(_) | EventKind::Modify(ModifyKind::Name(_)) => Kind::Structure,
        EventKind::Modify(ModifyKind::Data(_) | ModifyKind::Metadata(_)) => Kind::Content,
        // Unknown kinds: assume the worst.
        EventKind::Modify(ModifyKind::Any | ModifyKind::Other) | EventKind::Any | EventKind::Other => {
            Kind::Structure
        }
    }
}

/// Inside a hidden folder or a hidden file (`.git`, `.obsidian`, `.trash`,
/// the runtime's own temporary files, `node_modules`): not shown, and noisy.
/// Except panes and scripts: a `.sunderstone` folder of a visible folder, its
/// `panes` and `scripts` folders and the visible files in those (agents
/// write panes there; the folder's scripts are listed in its menu); and
/// skills: a `.claude` folder of a visible folder, its `skills` folder, the
/// visible folders in that and their `SKILL.md`.
pub(crate) fn is_hidden_rel(rel: &Path) -> bool {
    let names: Vec<Option<&str>> = rel
        .components()
        .filter_map(|c| match c {
            Component::Normal(name) => Some(name.to_str()),
            _ => None,
        })
        .collect();
    let Some(first) = names.iter().position(|n| n.is_none_or(is_hidden)) else { return false };
    let rest = &names[first..];
    let pane = rest.first() == Some(&Some(".sunderstone"))
        && match rest.len() {
            1 => true,
            2 => matches!(rest[1], Some("panes" | "scripts")),
            3 => matches!(rest[1], Some("panes" | "scripts")) && rest[2].is_some_and(|n| !is_hidden(n)),
            _ => false,
        };
    let skill = rest.first() == Some(&Some(".claude"))
        && match rest.len() {
            1 => true,
            2 => rest[1] == Some("skills"),
            3 => rest[1] == Some("skills") && rest[2].is_some_and(|n| !is_hidden(n)),
            4 => rest[1] == Some("skills") && rest[2].is_some_and(|n| !is_hidden(n)) && rest[3] == Some("SKILL.md"),
            _ => false,
        };
    !(pane || skill)
}

#[derive(Default)]
pub(crate) struct Batch {
    resync: bool,
    structure: bool,
    any: bool,
    paths: BTreeSet<String>,
}

impl Batch {
    /// Takes in one event; `true` if it matters.
    pub(crate) fn add(&mut self, paths: &Paths, event: notify::Result<notify::Event>) -> bool {
        let event = match event {
            Ok(event) => event,
            Err(err) => {
                log::warn!("the vault watcher reported an error: {err}");
                self.resync = true;
                return true;
            }
        };
        let kind = classify(&event);
        match kind {
            Kind::Ignore => return false,
            Kind::Resync => {
                self.resync = true;
                return true;
            }
            Kind::Content | Kind::Structure => {}
        }
        if event.paths.is_empty() {
            self.mark(kind);
            return true;
        }
        let mut any = false;
        for path in &event.paths {
            any |= self.add_path(paths, path, kind);
        }
        any
    }

    /// Something changed, no path said.
    fn mark(&mut self, kind: Kind) {
        self.any = true;
        self.structure |= kind == Kind::Structure;
    }

    /// One changed path; `true` if it matters (not hidden, or the vault
    /// folder itself gone).
    fn add_path(&mut self, paths: &Paths, path: &Path, kind: Kind) -> bool {
        let shown = match paths.relative(path) {
            None => path.to_path_buf(),
            Some(rel) if rel.as_os_str().is_empty() => {
                // The vault folder itself was removed or renamed.
                if kind == Kind::Structure && !paths.given.is_dir() {
                    self.resync = true;
                    return true;
                }
                return false;
            }
            Some(rel) if is_hidden_rel(rel) => return false,
            Some(rel) => paths.given.join(rel),
        };
        self.mark(kind);
        if let Ok(p) = shown.into_os_string().into_string() {
            self.paths.insert(p);
        }
        true
    }

    pub(crate) fn finish(self) -> Option<WatchEvent> {
        if self.resync || self.paths.len() > MAX_PATHS {
            Some(WatchEvent::Resync)
        } else if self.any {
            Some(WatchEvent::Changed {
                structure: self.structure,
                paths: self.paths.into_iter().collect(),
            })
        } else {
            None
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use notify::event::{CreateKind, DataChange, Flag, RemoveKind, RenameMode};

    fn paths() -> Paths {
        Paths {
            given: PathBuf::from("/var/v"),
            real: PathBuf::from("/private/var/v"),
        }
    }

    fn event(kind: EventKind, path: &str) -> notify::Result<notify::Event> {
        Ok(notify::Event::new(kind).add_path(PathBuf::from(path)))
    }

    #[test]
    fn kinds() {
        let create = notify::Event::new(EventKind::Create(CreateKind::File));
        let rename = notify::Event::new(EventKind::Modify(ModifyKind::Name(RenameMode::Any)));
        let data = notify::Event::new(EventKind::Modify(ModifyKind::Data(DataChange::Content)));
        let access = notify::Event::new(EventKind::Access(notify::event::AccessKind::Any));
        let rescan = notify::Event::new(EventKind::Other).set_flag(Flag::Rescan);
        assert_eq!(classify(&create), Kind::Structure);
        assert_eq!(classify(&rename), Kind::Structure);
        assert_eq!(classify(&data), Kind::Content);
        assert_eq!(classify(&access), Kind::Ignore);
        assert_eq!(classify(&rescan), Kind::Resync);
        assert_eq!(classify(&notify::Event::new(EventKind::Any)), Kind::Structure);
    }

    #[test]
    fn paths_come_back_under_the_root_the_core_gave() {
        let mut batch = Batch::default();
        let data = EventKind::Modify(ModifyKind::Data(DataChange::Content));
        assert!(batch.add(&paths(), event(data, "/private/var/v/a.md")));
        assert!(batch.add(&paths(), event(data, "/var/v/b/c.md")));
        assert_eq!(
            batch.finish(),
            Some(WatchEvent::Changed {
                structure: false,
                paths: vec!["/var/v/a.md".into(), "/var/v/b/c.md".into()]
            })
        );
    }

    #[test]
    fn hidden_paths_are_ignored() {
        let mut batch = Batch::default();
        let create = EventKind::Create(CreateKind::File);
        assert!(!batch.add(&paths(), event(create, "/private/var/v/.git/index")));
        assert!(!batch.add(&paths(), event(create, "/private/var/v/.a.md.sunderstone-1-2.tmp")));
        assert!(!batch.add(&paths(), event(create, "/private/var/v/node_modules/x/y.js")));
        assert_eq!(batch.finish(), None);
    }

    #[test]
    fn panes_are_reported_and_nothing_else_hidden() {
        let mut batch = Batch::default();
        let create = EventKind::Create(CreateKind::File);
        assert!(batch.add(&paths(), event(create, "/private/var/v/.sunderstone/panes/Today.md")));
        assert!(batch.add(&paths(), event(create, "/var/v/job/.sunderstone/panes/run.md")));
        assert!(batch.add(&paths(), event(create, "/var/v/job/.sunderstone")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.sunderstone/panes/.Today.md.sunderstone-1-2.tmp")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.sunderstone/plugins/daily-notes/settings.json")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.git/.sunderstone/panes/x.md")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.sunderstone/panes/sub/x.md")));
        assert_eq!(
            batch.finish(),
            Some(WatchEvent::Changed {
                structure: true,
                paths: vec!["/var/v/.sunderstone/panes/Today.md".into(), "/var/v/job/.sunderstone".into(), "/var/v/job/.sunderstone/panes/run.md".into()]
            })
        );
    }

    #[test]
    fn folder_scripts_are_reported() {
        let mut batch = Batch::default();
        let create = EventKind::Create(CreateKind::File);
        assert!(batch.add(&paths(), event(create, "/var/v/.sunderstone/scripts/hello.sh")));
        assert!(batch.add(&paths(), event(create, "/var/v/job/.sunderstone/scripts")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.sunderstone/scripts/.hello.sh.swp")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.sunderstone/scripts/lib/util.sh")));
        assert_eq!(
            batch.finish(),
            Some(WatchEvent::Changed {
                structure: true,
                paths: vec!["/var/v/.sunderstone/scripts/hello.sh".into(), "/var/v/job/.sunderstone/scripts".into()]
            })
        );
    }

    #[test]
    fn skills_are_reported_and_the_rest_of_claude_isnt() {
        let mut batch = Batch::default();
        let create = EventKind::Create(CreateKind::File);
        assert!(batch.add(&paths(), event(create, "/var/v/.claude/skills/day/SKILL.md")));
        assert!(batch.add(&paths(), event(create, "/var/v/job/.claude/skills/review")));
        assert!(batch.add(&paths(), event(create, "/var/v/job/.claude")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.claude/settings.local.json")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.claude/skills/day/notes.md")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.claude/skills/.tmp/SKILL.md")));
        assert!(!batch.add(&paths(), event(create, "/var/v/.git/.claude/skills/x/SKILL.md")));
        assert_eq!(
            batch.finish(),
            Some(WatchEvent::Changed {
                structure: true,
                paths: vec![
                    "/var/v/.claude/skills/day/SKILL.md".into(),
                    "/var/v/job/.claude".into(),
                    "/var/v/job/.claude/skills/review".into()
                ]
            })
        );
    }

    #[test]
    fn one_structural_event_makes_the_batch_structural() {
        let mut batch = Batch::default();
        batch.add(&paths(), event(EventKind::Modify(ModifyKind::Data(DataChange::Any)), "/var/v/a.md"));
        batch.add(&paths(), event(EventKind::Remove(RemoveKind::File), "/var/v/a.md"));
        assert_eq!(
            batch.finish(),
            Some(WatchEvent::Changed {
                structure: true,
                paths: vec!["/var/v/a.md".into()]
            })
        );
    }

    #[test]
    fn dropped_events_and_errors_resync() {
        let mut batch = Batch::default();
        batch.add(&paths(), event(EventKind::Create(CreateKind::File), "/var/v/a.md"));
        batch.add(&paths(), Err(notify::Error::generic("overflow")));
        assert_eq!(batch.finish(), Some(WatchEvent::Resync));
    }

    #[test]
    fn too_many_paths_resync() {
        let mut batch = Batch::default();
        for i in 0..=MAX_PATHS {
            batch.add(&paths(), event(EventKind::Create(CreateKind::File), &format!("/var/v/{i}.md")));
        }
        assert_eq!(batch.finish(), Some(WatchEvent::Resync));
    }
}
