//! Journeys through the core, with a small in-memory shell answering the
//! effects: files in a map, a fake clock, a watcher the test fires, and
//! answers held back to arrive out of order. No threads, no disk.

use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::Arc;

use crux_core::{Core, Request};

use crate::notes::ContentKind;
use crate::view::{NoteView, WindowView};
use crate::*;

const ROOT: &str = "/v";

#[derive(Clone, Debug)]
struct File {
    /// The bytes as text: BOM and CRLF included.
    raw: String,
    /// Not UTF-8 (the text is what a lossy read gives).
    lossy: bool,
    ino: u64,
    mtime: i128,
    /// The change time: every write moves it, even one that puts `mtime` back.
    ctime: i128,
    /// When the file was made (kept by writes and moves).
    birth: i128,
}

struct Shell {
    core: Core<Sunderstone>,
    files: BTreeMap<String, File>,
    folders: BTreeSet<String>,
    /// Folder identities, kept through moves.
    folder_inos: BTreeMap<String, u64>,
    store: BTreeMap<String, String>,
    saves: Vec<(StoreFile, String)>,
    next_ino: u64,
    tick: i128,
    clock: u64,
    /// The day the clock says (`TimeOp::Now`).
    date: (i32, u8, u8),
    sleepers: Vec<(u64, Request<TimeOp>)>,
    watchers: Vec<(u64, Request<WatchOp>)>,
    stopped: Vec<u64>,
    platform: Vec<PlatformOp>,
    trashed: Vec<String>,
    /// The system Trash fails (iOS, some volumes).
    no_trash: bool,
    /// Folders where new files can't be made.
    read_only_dirs: Vec<String>,
    /// Hold back answers to these operations.
    hold: fn(&FsOp) -> bool,
    held: Vec<Request<FsOp>>,
    ops: Vec<FsOp>,
    /// Agent runs started (their streams) and cancelled.
    agent_runs: Vec<(u64, Request<AgentOp>)>,
    agent_cancels: Vec<u64>,
    /// The bridge's answers: (connection, request, result).
    bridge: Vec<(u64, u64, Result<String, BridgeError>)>,
    /// What the runtime was told of remote access (`BridgeOp::Remote`, `NewToken`).
    remote_ops: Vec<BridgeOp>,
    /// Hold back writes of `mcp.json` (agent runs wait for them).
    hold_mcp: bool,
    held_store: Vec<Request<StoreOp>>,
    hold_locks: bool,
    held_locks: Vec<Request<LockOp>>,
    /// A shell that does what the core asks of it ([`api::FakeShell`]).
    fake: Option<api::FakeShell>,
}

fn store_key(f: StoreFile) -> &'static str {
    match f {
        StoreFile::Settings => "settings.json",
        StoreFile::State => "state.json",
        StoreFile::Keymap => "keymap.json",
        StoreFile::Mcp => "mcp.json",
    }
}

fn never(_: &FsOp) -> bool {
    false
}

fn time(ms: u64) -> LocalTime {
    LocalTime { unix_ms: ms as i64, year: 2026, month: 11, day: 23, hour: 10, minute: 0, second: (ms / 1000 % 60) as u8, utc_offset_min: 60 }
}

impl Shell {
    fn new(files: &[(&str, &str)]) -> Shell {
        Shell::with(files, &[("settings.json", r#"{"vault": "/v"}"#)])
    }

    fn with(files: &[(&str, &str)], store: &[(&str, &str)]) -> Shell {
        let mut shell = Shell::bare(files, store);
        shell.send(Event::Start { seed: 7, now: time(0) });
        shell
    }

    fn bare(files: &[(&str, &str)], store: &[(&str, &str)]) -> Shell {
        let mut shell = Shell {
            core: Core::new(),
            files: BTreeMap::new(),
            folders: BTreeSet::from([ROOT.to_string()]),
            folder_inos: BTreeMap::new(),
            store: store.iter().map(|(k, v)| (k.to_string(), v.to_string())).collect(),
            saves: Vec::new(),
            next_ino: 10,
            tick: 1,
            clock: 0,
            date: (2026, 11, 23),
            sleepers: Vec::new(),
            watchers: Vec::new(),
            stopped: Vec::new(),
            platform: Vec::new(),
            trashed: Vec::new(),
            no_trash: false,
            read_only_dirs: Vec::new(),
            hold: never,
            held: Vec::new(),
            ops: Vec::new(),
            agent_runs: Vec::new(),
            agent_cancels: Vec::new(),
            bridge: Vec::new(),
            remote_ops: Vec::new(),
            hold_mcp: false,
            held_store: Vec::new(),
            hold_locks: false,
            held_locks: Vec::new(),
            fake: None,
        };
        for (path, text) in files {
            shell.put(&format!("{ROOT}/{path}"), text);
        }
        shell
    }

    // ----- the disk -----

    fn ensure_parents(&mut self, path: &str) {
        let mut dir = path.rsplit_once('/').map(|(d, _)| d.to_string()).unwrap_or_default();
        while dir.len() > ROOT.len() {
            self.folders.insert(dir.clone());
            dir = dir.rsplit_once('/').map(|(d, _)| d.to_string()).unwrap_or_default();
        }
    }

    /// Another program writes a file (a new stamp, same identity).
    fn put(&mut self, path: &str, raw: &str) {
        self.ensure_parents(path);
        self.tick += 1;
        let (ino, birth) = self.files.get(path).map(|f| (f.ino, f.birth)).unwrap_or_else(|| {
            self.next_ino += 1;
            (self.next_ino, self.tick)
        });
        // At the clock's time, as a real file system has it (agent runs
        // compare it with when they started); the tick keeps stamps apart.
        let at = i128::from(self.clock) * 1_000_000 + self.tick;
        self.files.insert(path.to_string(), File { raw: raw.to_string(), lossy: false, ino, mtime: at, ctime: at, birth });
    }

    /// Another program writes a file and puts its old modification time
    /// back (rsync -t): only the change time moves.
    fn put_keeping_mtime(&mut self, path: &str, raw: &str) {
        let mtime = self.files[path].mtime;
        self.put(path, raw);
        if let Some(f) = self.files.get_mut(path) {
            f.mtime = mtime;
        }
    }

    fn disk(&self, rel: &str) -> String {
        self.files.get(&format!("{ROOT}/{rel}")).map(|f| f.raw.clone()).unwrap_or_else(|| panic!("no file {rel}"))
    }

    fn exists(&self, rel: &str) -> bool {
        self.files.contains_key(&format!("{ROOT}/{rel}"))
    }

    fn stamp(&self, path: &str) -> Option<Stamp> {
        if let Some(f) = self.files.get(path) {
            return Some(Stamp { id: FileId { dev: 1, ino: f.ino }, len: f.raw.len() as u64, mtime_ns: f.mtime, ctime_ns: f.ctime });
        }
        self.folders.contains(path).then(|| Stamp { id: FileId { dev: 1, ino: self.folder_ino(path) }, len: 0, mtime_ns: 0, ctime_ns: 0 })
    }

    fn taken(&self, path: &str) -> bool {
        self.files.contains_key(path) || self.folders.contains(path)
    }

    fn fs(&mut self, op: &FsOp) -> FsOutput {
        match op.clone() {
            FsOp::Scan { root } => {
                if !self.folders.contains(&root) {
                    return FsOutput::NotFound;
                }
                let prefix = format!("{root}/");
                let mut entries = Vec::new();
                for d in self.folders.iter().filter(|d| d.starts_with(&prefix)) {
                    entries.push(ScanEntry { rel: d[prefix.len()..].into(), folder: true, id: FileId { dev: 1, ino: self.folder_ino(d) }, birth_ns: None, modified_ns: None });
                }
                for (p, f) in self.files.iter().filter(|(p, _)| p.starts_with(&prefix)) {
                    entries.push(ScanEntry { rel: p[prefix.len()..].into(), folder: false, id: FileId { dev: 1, ino: f.ino }, birth_ns: Some(f.birth), modified_ns: None });
                }
                entries.retain(|e| !e.rel.split('/').any(|c| c.starts_with('.')));
                FsOutput::Scanned(entries)
            }
            FsOp::ScanPanes { root } => {
                if !self.folders.contains(&root) {
                    return FsOutput::NotFound;
                }
                let prefix = format!("{root}/");
                let entries = self
                    .files
                    .keys()
                    .filter_map(|p| p.strip_prefix(&prefix))
                    .filter(|rel| {
                        crate::panes::scope_of(rel).is_some() || crate::agents::skill_of(rel).is_some() || crate::scripts::script_of(rel).is_some()
                    })
                    .map(|rel| PaneEntry { rel: rel.to_string(), stamp: self.stamp(&format!("{prefix}{rel}")).unwrap() })
                    .collect();
                FsOutput::Panes(entries)
            }
            FsOp::Read { path } => match self.files.get(&path) {
                Some(f) => {
                    let bom = f.raw.starts_with('\u{feff}');
                    let body = f.raw.trim_start_matches('\u{feff}');
                    let crlf = body.contains("\r\n");
                    let text = body.replace("\r\n", "\n");
                    let stamp = self.stamp(&path).unwrap();
                    FsOutput::Read(NoteFile { text, format: TextFormat { bom, crlf }, lossy: f.lossy, stamp })
                }
                None => FsOutput::NotFound,
            },
            FsOp::Write { path, text, format, expect } => {
                if let Some(expect) = expect {
                    let now = self.stamp(&path);
                    if now != Some(expect) {
                        return FsOutput::Changed(now);
                    }
                }
                let parent = path.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
                if !self.folders.contains(parent) {
                    return FsOutput::Failed("no such folder".into());
                }
                let body = if format.crlf { text.replace('\n', "\r\n") } else { text };
                let raw = if format.bom { format!("\u{feff}{body}") } else { body };
                self.put(&path, &raw);
                FsOutput::Written(self.stamp(&path).unwrap())
            }
            FsOp::Create { dir, base, ext, text } => {
                if !self.folders.contains(&dir) {
                    return FsOutput::Failed("no such folder".into());
                }
                let name = |n: u32| {
                    let stem = if n == 0 { base.clone() } else { format!("{base} {n}") };
                    if ext.is_empty() { format!("{dir}/{stem}") } else { format!("{dir}/{stem}.{ext}") }
                };
                let path = (0..).map(name).find(|p| !self.taken(p)).unwrap();
                self.put(&path, &text);
                FsOutput::Created { stamp: self.stamp(&path).unwrap(), path }
            }
            FsOp::CreateFolder { dir, base } => {
                if !self.folders.contains(&dir) {
                    return FsOutput::Failed("no such folder".into());
                }
                let path = (0..)
                    .map(|n: u32| if n == 0 { format!("{dir}/{base}") } else { format!("{dir}/{base} {n}") })
                    .find(|p| !self.taken(p))
                    .unwrap();
                self.folders.insert(path.clone());
                FsOutput::Created { stamp: self.stamp(&path).unwrap(), path }
            }
            FsOp::Rename { from, to } => {
                if !self.taken(&from) {
                    return FsOutput::NotFound;
                }
                if self.taken(&to) && from.to_lowercase() != to.to_lowercase() {
                    return FsOutput::Exists;
                }
                let parent = to.rsplit_once('/').map(|(d, _)| d).unwrap_or("");
                if !self.folders.contains(parent) {
                    return FsOutput::Failed("no such folder".into());
                }
                self.move_tree(&from, &to);
                FsOutput::Renamed
            }
            FsOp::Trash { path } => {
                if !self.taken(&path) {
                    return FsOutput::NotFound;
                }
                if self.no_trash {
                    return FsOutput::Failed("no Trash on this volume".into());
                }
                self.remove_tree(&path);
                self.trashed.push(path);
                FsOutput::Trashed
            }
            FsOp::Stat { path } => self.stamp(&path).map(FsOutput::Stat).unwrap_or(FsOutput::NotFound),
            FsOp::CopyIn { src, dir, name } => {
                if self.folders.contains(&src) {
                    return FsOutput::Failed(format!("{src}: not a file"));
                }
                let Some(raw) = self.files.get(&src).map(|f| f.raw.clone()) else { return FsOutput::NotFound };
                self.make_attachment(&dir, &name, &raw)
            }
            FsOp::WriteBytes { dir, base, ext, bytes } => {
                let name = if ext.is_empty() { base } else { format!("{base}.{ext}") };
                self.make_attachment(&dir, &name, &String::from_utf8_lossy(&bytes))
            }
            FsOp::Put { path, text } => {
                if self.read_only_dirs.iter().any(|d| path.starts_with(d.as_str())) {
                    return FsOutput::Failed(format!("{path}: Permission denied"));
                }
                self.put(&path, &text);
                FsOutput::Written(self.stamp(&path).unwrap())
            }
        }
    }

    /// A new file in `dir` (made as needed) as `name`, or `stem-dup.ext`
    /// if the folder has one (the runtime's random suffix).
    fn make_attachment(&mut self, dir: &str, name: &str, raw: &str) -> FsOutput {
        if self.read_only_dirs.iter().any(|d| dir.starts_with(d.as_str())) {
            return FsOutput::Failed(format!("{dir}: Permission denied"));
        }
        let mut path = format!("{dir}/{name}");
        if self.taken(&path) {
            path = match name.rsplit_once('.') {
                Some((stem, ext)) => format!("{dir}/{stem}-dup.{ext}"),
                None => format!("{dir}/{name}-dup"),
            };
        }
        self.folders.insert(dir.to_string());
        self.put(&path, raw);
        FsOutput::Created { stamp: self.stamp(&path).unwrap(), path }
    }

    fn move_tree(&mut self, from: &str, to: &str) {
        let under = |p: &str| p == from || p.starts_with(&format!("{from}/"));
        let files: Vec<String> = self.files.keys().filter(|p| under(p)).cloned().collect();
        for p in files {
            let f = self.files.remove(&p).unwrap();
            self.files.insert(format!("{to}{}", &p[from.len()..]), f);
        }
        let folders: Vec<String> = self.folders.iter().filter(|p| under(p)).cloned().collect();
        for p in folders {
            let ino = self.folder_ino(&p);
            self.folders.remove(&p);
            self.folder_inos.remove(&p);
            let moved = format!("{to}{}", &p[from.len()..]);
            self.folder_inos.insert(moved.clone(), ino);
            self.folders.insert(moved);
        }
    }

    fn remove_tree(&mut self, path: &str) {
        let under = |p: &str| p == path || p.starts_with(&format!("{path}/"));
        self.files.retain(|p, _| !under(p));
        self.folders.retain(|p| !under(p));
    }

    // ----- the core -----

    fn send(&mut self, event: Event) {
        let effects = self.core.process_event(event);
        self.run(effects);
    }

    fn cmd(&mut self, id: &str) {
        self.send(Event::Command(id.into()));
    }

    fn run(&mut self, effects: Vec<Effect>) {
        let mut queue: VecDeque<Effect> = effects.into();
        while let Some(effect) = queue.pop_front() {
            let more = match effect {
                Effect::Render(_) => vec![],
                Effect::Fs(mut req) => {
                    let op = req.operation.clone();
                    self.ops.push(op.clone());
                    if (self.hold)(&op) {
                        self.held.push(req);
                        vec![]
                    } else {
                        let out = self.fs(&op);
                        self.core.resolve(&mut req, out).unwrap()
                    }
                }
                Effect::Store(mut req) => match req.operation.clone() {
                    StoreOp::Load(f) => {
                        let text = self.store.get(store_key(f)).cloned();
                        self.core.resolve(&mut req, StoreOutput::Loaded(text)).unwrap()
                    }
                    StoreOp::Save(StoreFile::Mcp, _) if self.hold_mcp => {
                        self.held_store.push(req);
                        vec![]
                    }
                    StoreOp::Save(f, text) => {
                        self.store.insert(store_key(f).into(), text.clone());
                        self.saves.push((f, text));
                        self.core.resolve(&mut req, StoreOutput::Saved).unwrap()
                    }
                },
                Effect::Lock(mut req) => {
                    let op = req.operation.clone();
                    if self.hold_locks {
                        self.held_locks.push(req);
                        vec![]
                    } else {
                        self.core.resolve(&mut req, op.run()).unwrap()
                    }
                }
                Effect::Time(mut req) => match req.operation.clone() {
                    TimeOp::Now => {
                        let mut now = time(self.clock);
                        (now.year, now.month, now.day) = self.date;
                        self.core.resolve(&mut req, TimeOutput::Now(now)).unwrap()
                    }
                    TimeOp::Sleep { ms } => {
                        self.sleepers.push((self.clock + ms, req));
                        vec![]
                    }
                },
                Effect::Watch(req) => {
                    match req.operation.clone() {
                        WatchOp::Start { generation, .. } => self.watchers.push((generation, req)),
                        WatchOp::Stop { generation } => {
                            self.stopped.push(generation);
                            self.watchers.retain(|(g, _)| *g != generation);
                        }
                    }
                    vec![]
                }
                Effect::Platform(req) => {
                    self.platform.push(req.operation.clone());
                    vec![]
                }
                Effect::Agent(req) => {
                    match req.operation.clone() {
                        AgentOp::Start { run, .. } => self.agent_runs.push((run, req)),
                        AgentOp::Cancel { run } => self.agent_cancels.push(run),
                    }
                    vec![]
                }
                Effect::Bridge(req) => {
                    match req.operation.clone() {
                        BridgeOp::Reply { conn, id, result } => self.bridge.push((conn, id, result)),
                        op => self.remote_ops.push(op),
                    }
                    vec![]
                }
            };
            queue.extend(more);
        }
        self.answer_requests();
    }

    /// Time passes: sleeps that are due answer, in order.
    fn advance(&mut self, ms: u64) {
        let end = self.clock + ms;
        loop {
            self.sleepers.sort_by_key(|(t, _)| *t);
            let Some(at) = self.sleepers.first().map(|(t, _)| *t).filter(|t| *t <= end) else { break };
            self.clock = at;
            let (_, mut req) = self.sleepers.remove(0);
            let effects = self.core.resolve(&mut req, TimeOutput::Slept).unwrap();
            self.run(effects);
        }
        self.clock = end;
    }

    /// The watcher reports `paths` (vault-relative).
    fn watch(&mut self, structure: bool, paths: &[&str]) {
        let event = WatchEvent::Changed { structure, paths: paths.iter().map(|p| format!("{ROOT}/{p}")).collect() };
        let mut effects = Vec::new();
        for (_, req) in &mut self.watchers {
            effects.extend(self.core.resolve(req, event.clone()).unwrap());
        }
        self.run(effects);
    }

    fn release(&mut self) {
        self.hold = never;
        for mut req in std::mem::take(&mut self.held) {
            let out = self.fs(&req.operation.clone());
            let effects = self.core.resolve(&mut req, out).unwrap();
            self.run(effects);
        }
    }

    /// Answers one held request (the `i`-th), now.
    fn release_one(&mut self, i: usize) {
        let mut req = self.held.remove(i);
        let out = self.fs(&req.operation.clone());
        let effects = self.core.resolve(&mut req, out).unwrap();
        self.run(effects);
    }

    // ----- what shows -----

    fn view(&self) -> ViewModel {
        self.core.view()
    }

    fn window(&self) -> WindowView {
        let v = self.view();
        v.windows.iter().find(|w| Some(w.id) == v.active_window).cloned().expect("an active window")
    }

    fn note(&self) -> NoteView {
        self.window().note.expect("a note in the active window")
    }

    fn note_path(&self) -> Option<String> {
        self.window().note.map(|n| n.path)
    }

    fn titles(&self) -> Vec<String> {
        self.view().windows.iter().map(|w| w.title.clone()).collect()
    }

    fn rows(&self) -> Vec<String> {
        self.view().sidebar.rows.iter().map(|r| format!("{}{}", "  ".repeat(r.depth as usize), r.name)).collect()
    }

    /// The editor types: its whole text goes to the core (autosave).
    fn type_text(&mut self, text: &str) {
        let n = self.note();
        self.send(Event::Editor(n.id, EditorInput::TextChanged { text: text.into(), seen: n.version }));
    }

    fn command_view(&self, id: &str) -> view::CommandView {
        self.view().commands.iter().find(|c| c.id == id).cloned().unwrap()
    }

    fn notices(&self) -> Vec<String> {
        self.view().notices.iter().map(|n| n.text.clone()).collect()
    }
}

impl Shell {
    /// A folder's identity: given the first time it is seen, kept through moves.
    fn folder_ino(&self, path: &str) -> u64 {
        self.folder_inos.get(path).copied().unwrap_or_else(|| path.bytes().fold(5381u64, |h, b| h.wrapping_mul(33) ^ b as u64) | 1 << 40)
    }
}

fn vault() -> Vec<(&'static str, &'static str)> {
    vec![
        ("Welcome.md", "Hello\n"),
        ("Projects/Old.md", "one\ntwo\nthree\nfour\n"),
        ("Projects/img.png", "PNG"),
        ("Other.md", "See [[Old]] and [[old#Head|alias]] and ![[Old]] but not [[Older]].\n"),
        (".editor/app.json", "{}"),
    ]
}

// ----- opening ---------------------------------------------------------------------

#[test]
fn startup_opens_the_vault_and_its_first_note() {
    let shell = Shell::new(&vault());
    let v = shell.view();
    assert!(v.ready);
    assert_eq!(v.vault.as_ref().unwrap().name, "v");
    assert_eq!(shell.rows(), ["Projects", "Other", "Welcome"], "folders first, hidden ones skipped");
    // No last note: the first note, depth-first (a level's notes first).
    let note = shell.note();
    assert_eq!(note.path, "Other.md");
    assert_eq!(note.title, "Other");
    assert_eq!(note.kind, ContentKind::Load);
    assert_eq!(*note.text, vault()[3].1);
    assert_eq!(shell.titles(), ["Other"]);
    assert!(shell.watchers.len() == 1, "watching");
    assert!(v.sidebar.rows.iter().any(|r| r.name == "Other" && r.selected && r.active));
}

#[test]
fn the_last_note_and_the_windows_of_the_last_launch_come_back() {
    let state = r#"{"last_notes": {"/v": "/v/Welcome.md"}, "open_tabs": {"/v": ["/v/Other.md", "/v/Welcome.md", "/v/Gone.md"]}, "sidebar_width": 300}"#;
    let shell = Shell::with(&vault(), &[("settings.json", r#"{"vault": "/v"}"#), ("state.json", state)]);
    assert_eq!(shell.titles(), ["Other", "Welcome"], "missing notes are left out");
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"));
    assert_eq!(shell.view().sidebar.width, 300.0);
}

#[test]
fn a_vault_from_the_command_line_wins_over_the_settings() {
    let mut shell = Shell::bare(&vault(), &[("settings.json", r#"{"vault": "/elsewhere"}"#)]);
    shell.send(Event::OpenVault { path: "/v".into(), note: Some("Projects/Old.md".into()) });
    shell.send(Event::Start { seed: 1, now: time(0) });
    assert_eq!(shell.note_path().as_deref(), Some("Projects/Old.md"));
    // The vault is remembered.
    shell.advance(1000);
    assert!(shell.store["settings.json"].contains(r#""vault": "/v""#));
}

#[test]
fn a_folder_that_doesnt_scan_leaves_things_as_they_are() {
    let mut shell = Shell::new(&vault());
    shell.send(Event::OpenVault { path: "/nowhere".into(), note: None });
    assert_eq!(shell.view().vault.unwrap().root, "/v");
    assert_eq!(shell.note_path().as_deref(), Some("Other.md"));
}

// ----- typing and the disk -------------------------------------------------------------

#[test]
fn typing_saves_with_the_stamp_it_saw() {
    let mut shell = Shell::new(&vault());
    shell.type_text("See [[Old]].\nmore\n");
    assert_eq!(shell.disk("Other.md"), "See [[Old]].\nmore\n");
    assert!(!shell.note().unsaved);
    let write = shell.ops.iter().rev().find(|o| matches!(o, FsOp::Write { .. })).unwrap();
    assert!(matches!(write, FsOp::Write { expect: Some(_), .. }));
}

#[test]
fn an_external_change_to_other_lines_merges_into_the_editor() {
    let mut shell = Shell::new(&vault());
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "Projects/Old.md".into(), new_window: false }));
    // Our save is slow: the disk changes under it.
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    shell.type_text("ONE\ntwo\nthree\nfour\n");
    shell.put("/v/Projects/Old.md", "one\ntwo\nthree\nFOUR\nfive\n");
    shell.watch(false, &["Projects/Old.md"]);
    shell.release();
    let note = shell.note();
    assert_eq!(*note.text, "ONE\ntwo\nthree\nFOUR\nfive\n");
    assert_eq!(note.kind, ContentKind::Edit);
    // The editor gets edits from the text it had, not a new text.
    assert_eq!(merge::apply_edits("ONE\ntwo\nthree\nfour\n", &note.edits), *note.text);
    // The merge is written back at once.
    assert_eq!(shell.disk("Projects/Old.md"), "ONE\ntwo\nthree\nFOUR\nfive\n");
    assert!(!note.unsaved);
}

#[test]
fn an_external_change_without_local_edits_is_taken() {
    let mut shell = Shell::new(&vault());
    let before = shell.note().version;
    shell.put("/v/Other.md", "Rewritten by an agent\n");
    shell.advance(1000); // the poll
    let note = shell.note();
    assert_eq!(*note.text, "Rewritten by an agent\n");
    assert_eq!(note.version, before + 1);
    // Our own save echoes through the watcher; nothing changes, no rescan.
    let ops = shell.ops.len();
    shell.watch(true, &["Other.md"]);
    assert_eq!(shell.note().version, before + 1);
    assert!(shell.ops[ops..].iter().all(|o| matches!(o, FsOp::Stat { .. })), "{:?}", &shell.ops[ops..]);
}

#[test]
fn a_writer_that_puts_the_mtime_back_is_noticed() {
    let mut shell = Shell::new(&[("N.md", "Hello\n")]);
    shell.put_keeping_mtime("/v/N.md", "Jello\n");
    shell.advance(1000); // the poll
    assert_eq!(*shell.note().text, "Jello\n");
}

#[test]
fn save_merges_first() {
    let mut shell = Shell::new(&[("N.md", "1\n2\n3\n4\n")]);
    shell.put("/v/N.md", "1\n2\n3\n4\n5\n");
    shell.type_text("one\n2\n3\n4\n");
    // Their appended line survives our save.
    assert_eq!(shell.disk("N.md"), "one\n2\n3\n4\n5\n");
    assert_eq!(*shell.note().text, "one\n2\n3\n4\n5\n");
}

#[test]
fn a_same_line_conflict_keeps_ours_and_copies_theirs() {
    let mut shell = Shell::new(&[("Note.md", "x\n")]);
    shell.put("/v/Note.md", "theirs\n");
    shell.type_text("mine\n");
    assert_eq!(shell.disk("Note.md"), "mine\n");
    assert_eq!(*shell.note().text, "mine\n");
    let copy = "Note (conflict 2026-11-23 10.00.00).md";
    assert_eq!(shell.disk(copy), "theirs\n");
    let banner = shell.note().banner.unwrap();
    assert_eq!(banner.message, "Changed on disk while you were editing. Yours is kept; theirs is in “Note (conflict 2026-11-23 10.00.00)”.");
    assert_eq!(banner.actions.iter().map(|a| a.1).collect::<Vec<_>>(), ["Open Other", "Use Other", "Dismiss"]);
    // Another conflict in the same second is numbered as Swift did.
    shell.put("/v/Note.md", "again\n");
    shell.type_text("mine again\n");
    assert_eq!(shell.disk("Note (conflict 2026-11-23 10.00.00 2).md"), "again\n");
    // Use Other: their text comes in, is saved, the copy goes to the Trash.
    let id = shell.note().id;
    shell.send(Event::Editor(id, EditorInput::Banner(BannerAction::UseOther)));
    assert_eq!(*shell.note().text, "again\n");
    assert_eq!(shell.disk("Note.md"), "again\n");
    assert!(shell.note().banner.is_none());
    assert_eq!(shell.trashed, ["/v/Note (conflict 2026-11-23 10.00.00 2).md"]);
}

#[test]
fn a_copy_that_cant_be_written_blocks_the_save() {
    let mut shell = Shell::new(&[("Note.md", "x\n")]);
    shell.put("/v/Note.md", "theirs\n");
    // The folder can't take the copy.
    shell.hold = |op| matches!(op, FsOp::Create { .. });
    shell.type_text("mine\n");
    let mut req = shell.held.remove(0);
    let effects = shell.core.resolve(&mut req, FsOutput::Failed("read-only volume".into())).unwrap();
    shell.run(effects);
    shell.hold = never;
    assert_eq!(shell.disk("Note.md"), "theirs\n", "nothing overwritten");
    let banner = shell.note().banner.unwrap();
    assert!(banner.message.contains("couldn’t be kept (read-only volume). Not saving."), "{}", banner.message);
}

#[test]
fn an_editor_that_typed_meanwhile_gets_the_change_merged() {
    let mut shell = Shell::new(&[("N.md", "a\nb\nc\nd\n")]);
    let seen = shell.note().version;
    // The disk changes the last line; the core takes it (the editor had no edits).
    shell.put("/v/N.md", "a\nb\nc\nD\n");
    shell.advance(1000);
    assert_eq!(*shell.note().text, "a\nb\nc\nD\n");
    // The editor had typed before it saw that version: it sends its text
    // with the version it had, and gets the merge back as edits.
    let id = shell.note().id;
    shell.send(Event::Editor(id, EditorInput::TextChanged { text: "A\nb\nc\nd\n".into(), seen }));
    let note = shell.note();
    assert_eq!(*note.text, "A\nb\nc\nD\n");
    assert_eq!(merge::apply_edits("A\nb\nc\nd\n", &note.edits), "A\nb\nc\nD\n");
    assert_eq!(shell.disk("N.md"), "A\nb\nc\nD\n");
}

#[test]
fn a_deleted_note_with_unsaved_text_is_not_recreated_silently() {
    let mut shell = Shell::new(&[("a.md", "a\n")]);
    shell.files.remove("/v/a.md");
    shell.type_text("a\nmore\n");
    assert!(!shell.exists("a.md"));
    let note = shell.note();
    assert_eq!(note.banner.unwrap().message, "This note was deleted on disk. Your unsaved text is still here.");
    // Saving again is a choice (the banner's Save Again).
    shell.type_text("a\nmore\nand more\n");
    assert!(!shell.exists("a.md"));
    shell.send(Event::Editor(note.id, EditorInput::Banner(BannerAction::SaveAgain)));
    assert_eq!(shell.disk("a.md"), "a\nmore\nand more\n");
    assert!(shell.note().banner.is_none());
}

#[test]
fn save_again_clicked_during_a_check_is_done_when_it_ends() {
    let mut shell = Shell::new(&[("a.md", "a\n")]);
    shell.files.remove("/v/a.md");
    shell.type_text("a\nmore\n");
    let id = shell.note().id;
    assert!(shell.note().banner.is_some());
    // The second's check of the note is under way as the button is pressed.
    shell.hold = |op| matches!(op, FsOp::Stat { .. });
    shell.advance(1000);
    assert!(!shell.held.is_empty(), "a check under way");
    shell.send(Event::Editor(id, EditorInput::Banner(BannerAction::SaveAgain)));
    assert!(!shell.exists("a.md"));
    shell.release();
    assert_eq!(shell.disk("a.md"), "a\nmore\n");
    assert!(shell.note().banner.is_none());
}

#[test]
fn a_deleted_note_without_unsaved_text_closes() {
    let mut shell = Shell::new(&vault());
    let first = shell.window().id;
    shell.send(Event::Window(first, WindowInput::Open { path: "Welcome.md".into(), new_window: true }));
    assert_eq!(shell.titles(), ["Other", "Welcome"]);
    shell.files.remove("/v/Welcome.md");
    shell.watch(true, &["Welcome.md"]);
    assert_eq!(shell.titles(), ["Other"], "its window closed");
    // The last window stays, empty.
    shell.files.remove("/v/Other.md");
    shell.watch(true, &["Other.md"]);
    assert_eq!(shell.view().windows.len(), 1);
    assert!(shell.window().note.is_none());
    assert_eq!(shell.window().title, "v");
}

#[test]
fn a_deleted_note_whose_editor_typed_since_the_last_hand_over_stays_open() {
    let mut shell = Shell::new(&vault());
    let id = shell.note().id;
    let text = format!("x{}", shell.disk("Other.md"));
    // Typed, not handed over yet (autosave comes 600 ms later).
    shell.send(Event::Editor(id, EditorInput::Edited));
    shell.files.remove("/v/Other.md");
    shell.watch(true, &["Other.md"]);
    let note = shell.note();
    assert_eq!(note.id, id, "still open");
    assert_eq!(note.banner.unwrap().message, "This note was deleted on disk. Your unsaved text is still here.");
    // The shell hands the text over before the button.
    shell.send(Event::Editor(id, EditorInput::TextChanged { text: text.clone(), seen: note.version }));
    shell.send(Event::Editor(id, EditorInput::Banner(BannerAction::SaveAgain)));
    assert_eq!(shell.disk("Other.md"), text);
    assert!(shell.note().banner.is_none());
}

#[test]
fn a_hand_over_clears_what_the_editor_said_it_typed() {
    let mut shell = Shell::new(&vault());
    let id = shell.note().id;
    let version = shell.note().version;
    shell.send(Event::Editor(id, EditorInput::Edited));
    let text = shell.disk("Other.md");
    // Typed and undone: the text handed over is the file's.
    shell.send(Event::Editor(id, EditorInput::TextChanged { text, seen: version }));
    shell.files.remove("/v/Other.md");
    shell.watch(true, &["Other.md"]);
    assert!(shell.window().note.is_none(), "closed: nothing unsaved");
}

#[test]
fn a_note_moved_on_disk_is_followed_by_identity() {
    let mut shell = Shell::new(&vault());
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "Projects/Old.md".into(), new_window: false }));
    shell.move_tree("/v/Projects", "/v/Archive");
    shell.watch(true, &["Projects/Old.md", "Archive/Old.md"]);
    assert_eq!(shell.note_path().as_deref(), Some("Archive/Old.md"));
    // Back and Forward follow too.
    shell.send(Event::Window(shell.window().id, WindowInput::Back));
    assert_eq!(shell.note_path().as_deref(), Some("Other.md"));
    shell.send(Event::Window(shell.window().id, WindowInput::Forward));
    assert_eq!(shell.note_path().as_deref(), Some("Archive/Old.md"));
}

#[test]
fn a_note_copied_away_and_deleted_is_found_by_its_text() {
    let mut shell = Shell::new(&vault());
    // Another app saved it elsewhere under a new identity.
    let text = shell.disk("Other.md");
    shell.files.remove("/v/Other.md");
    shell.put("/v/Projects/Other.md", &text);
    shell.watch(true, &["Other.md", "Projects/Other.md"]);
    assert_eq!(shell.note_path().as_deref(), Some("Projects/Other.md"));
}

#[test]
fn files_not_in_utf8_are_read_only() {
    let mut shell = Shell::bare(&[("L.md", "caf?\n")], &[("settings.json", r#"{"vault": "/v"}"#)]);
    shell.files.get_mut("/v/L.md").unwrap().lossy = true;
    shell.send(Event::Start { seed: 1, now: time(0) });
    let note = shell.note();
    assert!(note.read_only);
    assert_eq!(note.banner.unwrap().message, "This file isn’t UTF-8 text, so it’s read-only to avoid damaging it.");
    shell.type_text("changed\n");
    assert_eq!(shell.disk("L.md"), "caf?\n");
}

#[test]
fn the_notes_bytes_keep_their_format() {
    let mut shell = Shell::new(&[("N.md", "\u{feff}a\r\nb\r\n")]);
    assert_eq!(*shell.note().text, "a\nb\n");
    shell.type_text("a\nB\n");
    assert_eq!(shell.disk("N.md"), "\u{feff}a\r\nB\r\n");
}

// ----- windows ----------------------------------------------------------------------

#[test]
fn a_note_is_open_in_one_window_at_most() {
    let mut shell = Shell::new(&vault());
    let first = shell.window().id;
    shell.send(Event::Window(first, WindowInput::Open { path: "Welcome.md".into(), new_window: true }));
    let second = shell.window().id;
    assert_ne!(first, second);
    assert_eq!(shell.titles(), ["Other", "Welcome"]);
    // Opening Other again brings its window forward.
    shell.send(Event::Window(second, WindowInput::Open { path: "Other.md".into(), new_window: false }));
    assert_eq!(shell.window().id, first);
    assert_eq!(shell.titles(), ["Other", "Welcome"]);
    // New Tab: an empty window right after the active one.
    shell.cmd("file.new-tab");
    assert_eq!(shell.titles(), ["Other", "v", "Welcome"]);
    // Closing brings the one to its right forward.
    shell.cmd("file.close-tab");
    assert_eq!(shell.window().id, second);
    shell.cmd("window.previous-tab");
    assert_eq!(shell.window().id, first);
    shell.cmd("window.tab-9");
    assert_eq!(shell.window().id, second);
    // The tabs are kept for the next launch.
    shell.advance(1000);
    assert!(shell.store["state.json"].contains(r#""/v/Other.md",
      "/v/Welcome.md""#) || shell.store["state.json"].contains("\"/v/Welcome.md\""));
}

#[test]
fn windows_follow_the_tabs_as_the_user_arranges_them() {
    let mut shell = Shell::new(&vault());
    let a = shell.window().id;
    let open = |shell: &mut Shell, path: &str| {
        shell.send(Event::Window(shell.window().id, WindowInput::Open { path: path.into(), new_window: true }));
        shell.window().id
    };
    let b = open(&mut shell, "Welcome.md");
    let c = open(&mut shell, "Projects/Old.md");
    assert_eq!(shell.titles(), ["Other", "Welcome", "Old"]);
    let ids = |shell: &Shell| shell.view().windows.iter().map(|w| w.id).collect::<Vec<_>>();
    let tabs = |shell: &mut Shell| {
        shell.advance(1000);
        let state = settings::AppState::from_json(&shell.store["state.json"]).unwrap();
        state.tabs("/v").to_vec()
    };

    // A tab dragged to the front: the order and the saved tabs follow.
    shell.send(Event::WindowsArranged(vec![vec![c, a, b]]));
    assert_eq!(ids(&shell), [c, a, b]);
    assert_eq!(tabs(&mut shell), ["/v/Projects/Old.md", "/v/Other.md", "/v/Welcome.md"]);

    // Move Tab to New Window: Welcome on its own. Tabs cycle within a window.
    shell.send(Event::WindowsArranged(vec![vec![c, a], vec![b], vec![WindowId(999)]]));
    assert_eq!(ids(&shell), [c, a, b]);
    shell.send(Event::Window(a, WindowInput::Focused));
    shell.cmd("window.next-tab");
    assert_eq!(shell.window().id, c, "around within its window");
    shell.cmd("window.tab-9");
    assert_eq!(shell.window().id, a, "the last of its window");
    shell.send(Event::Window(b, WindowInput::Focused));
    assert!(!shell.command_view("window.next-tab").enabled, "a window of one tab");
    assert!(!shell.command_view("window.tab-1").enabled);
    // A new tab joins the window it is made from…
    shell.cmd("file.new-tab");
    let d = shell.window().id;
    assert_eq!(ids(&shell), [c, a, b, d]);
    assert!(shell.command_view("window.next-tab").enabled);
    // …and keeps its place when a report doesn't know it yet.
    shell.send(Event::WindowsArranged(vec![vec![b], vec![a, c]]));
    assert_eq!(ids(&shell), [b, d, a, c]);
    shell.cmd("window.next-tab");
    assert_eq!(shell.window().id, b);
    // Closing a tab brings its neighbour in the same window forward.
    shell.send(Event::Window(a, WindowInput::Focused));
    shell.send(Event::Window(a, WindowInput::Closed));
    assert_eq!(shell.window().id, c);

    // Merge All Windows: one window again, in the order reported.
    shell.send(Event::WindowsArranged(vec![vec![c, b, d]]));
    assert_eq!(ids(&shell), [c, b, d]);
    assert_eq!(tabs(&mut shell), ["/v/Projects/Old.md", "/v/Welcome.md"]);
    shell.cmd("window.tab-2");
    assert_eq!(shell.window().id, b);
    // Nothing known: nothing changes.
    shell.send(Event::WindowsArranged(vec![vec![], vec![WindowId(999)]]));
    assert_eq!(ids(&shell), [c, b, d]);
}

#[test]
fn close_window_closes_every_tab_of_the_active_window() {
    let mut shell = Shell::new(&vault());
    let a = shell.window().id;
    let open = |shell: &mut Shell, path: &str| {
        shell.send(Event::Window(shell.window().id, WindowInput::Open { path: path.into(), new_window: true }));
        shell.window().id
    };
    let ids = |shell: &Shell| shell.view().windows.iter().map(|w| w.id).collect::<Vec<_>>();
    let quits = |shell: &Shell| shell.platform.iter().filter(|p| **p == PlatformOp::Quit).count();
    let b = open(&mut shell, "Welcome.md");
    open(&mut shell, "Projects/Old.md");

    // The shell hasn't said how its windows are grouped: the active one.
    shell.cmd("file.close-window");
    assert_eq!(ids(&shell), [a, b]);
    assert_eq!(shell.window().id, b, "the tab to its left");
    assert_eq!(quits(&shell), 0);

    // Three native windows: [a], [b, c], [d]. Close Window in the middle
    // one closes both its tabs; the window after it comes forward.
    let c = open(&mut shell, "Projects/Old.md");
    shell.cmd("file.new-tab");
    let d = shell.window().id;
    assert_ne!(c, d);
    shell.send(Event::WindowsArranged(vec![vec![a], vec![b, c], vec![d]]));
    shell.send(Event::Window(b, WindowInput::Focused));
    shell.type_text("Hello again\n");
    shell.cmd("file.close-window");
    assert_eq!(ids(&shell), [a, d]);
    assert_eq!(shell.window().id, d);
    assert_eq!(quits(&shell), 0);
    assert_eq!(shell.disk("Welcome.md"), "Hello again\n", "its notes are saved");
    // The last window of the group list: the one before it comes forward.
    shell.cmd("file.close-window");
    assert_eq!(ids(&shell), [a]);
    assert_eq!(shell.window().id, a);
    assert_eq!(quits(&shell), 0);

    // The last window: quits once its note is saved.
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    shell.type_text("unsaved\n");
    shell.cmd("file.close-window");
    assert!(shell.view().windows.is_empty());
    assert_eq!(quits(&shell), 0, "not before the note is saved");
    shell.release();
    assert_eq!(shell.disk("Other.md"), "unsaved\n");
    assert_eq!(quits(&shell), 1);
}

#[test]
fn close_window_of_the_only_native_window_quits() {
    let mut shell = Shell::new(&vault());
    let a = shell.window().id;
    shell.send(Event::Window(a, WindowInput::Open { path: "Welcome.md".into(), new_window: true }));
    let b = shell.window().id;
    shell.send(Event::WindowsArranged(vec![vec![a, b]]));
    shell.cmd("file.close-window");
    assert!(shell.view().windows.is_empty());
    assert_eq!(shell.platform.iter().filter(|p| **p == PlatformOp::Quit).count(), 1);
}

#[test]
fn closing_the_last_window_quits_after_saving() {
    let mut shell = Shell::new(&vault());
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    shell.type_text("unsaved\n");
    shell.cmd("file.close-tab");
    assert!(shell.view().windows.is_empty());
    assert!(!shell.platform.contains(&PlatformOp::Quit), "not before the note is saved");
    shell.release();
    assert_eq!(shell.disk("Other.md"), "unsaved\n");
    assert_eq!(shell.platform.iter().filter(|p| **p == PlatformOp::Quit).count(), 1);
    // The runtime quitting again changes nothing.
    shell.send(Event::Quitting);
    assert_eq!(shell.platform.iter().filter(|p| **p == PlatformOp::Quit).count(), 1);
}

#[test]
fn a_slow_read_doesnt_open_over_a_later_one() {
    let mut shell = Shell::new(&vault());
    let w = shell.window().id;
    shell.hold = |op| matches!(op, FsOp::Read { .. });
    shell.send(Event::Window(w, WindowInput::Open { path: "Welcome.md".into(), new_window: false }));
    shell.send(Event::Window(w, WindowInput::Open { path: "Projects/Old.md".into(), new_window: false }));
    assert!(shell.window().loading);
    // The later read answers first; the earlier one then changes nothing.
    shell.release_one(1);
    shell.release_one(0);
    shell.hold = never;
    assert_eq!(shell.note_path().as_deref(), Some("Projects/Old.md"));
}

#[test]
fn back_and_forward_skip_notes_that_are_gone() {
    let mut shell = Shell::new(&vault());
    let w = shell.window().id;
    for p in ["Welcome.md", "Projects/Old.md"] {
        shell.send(Event::Window(w, WindowInput::Open { path: p.into(), new_window: false }));
    }
    assert!(shell.window().can_go_back);
    assert!(!shell.window().can_go_forward);
    shell.files.remove("/v/Welcome.md");
    shell.watch(true, &["Welcome.md"]);
    shell.cmd("go.back");
    assert_eq!(shell.note_path().as_deref(), Some("Other.md"));
    assert!(shell.window().can_go_forward);
}

// ----- renaming, moving, trashing --------------------------------------------------------

#[test]
fn rename_follows_the_window_and_updates_links() {
    let mut shell = Shell::new(&vault());
    let w = shell.window().id;
    shell.send(Event::Window(w, WindowInput::Open { path: "Projects/Old.md".into(), new_window: false }));
    shell.type_text("one\ntwo\nthree\nfour\nfive\n");
    shell.send(Event::Window(w, WindowInput::RenameNote("New: name".into())));
    assert!(shell.exists("Projects/New- name.md"));
    assert!(!shell.exists("Projects/Old.md"));
    assert_eq!(shell.disk("Projects/New- name.md"), "one\ntwo\nthree\nfour\nfive\n", "saved before the rename");
    assert_eq!(shell.note_path().as_deref(), Some("Projects/New- name.md"));
    assert_eq!(shell.window().title, "New- name");
    assert_eq!(
        shell.disk("Other.md"),
        "See [[New- name]] and [[New- name#Head|alias]] and ![[New- name]] but not [[Older]].\n"
    );
    assert!(shell.rows().contains(&"Projects".to_string()));
    // Back goes to Other, Forward to the renamed note.
    shell.cmd("go.back");
    assert_eq!(shell.note_path().as_deref(), Some("Other.md"));
    // Other was rewritten on disk while open: it shows the new links.
    assert!(shell.note().text.contains("[[New- name]]"));
    shell.cmd("go.forward");
    assert_eq!(shell.note_path().as_deref(), Some("Projects/New- name.md"));
}

/// The second rename comes before the links of the first one are written:
/// they must end at the last name, not at the one between.
#[test]
fn links_follow_renames_in_a_row() {
    for held in [(|op| matches!(op, FsOp::Read { .. })) as fn(&FsOp) -> bool, |op| matches!(op, FsOp::Write { .. })] {
        let mut shell = Shell::new(&vault());
        let w = shell.window().id;
        shell.send(Event::Window(w, WindowInput::Open { path: "Projects/Old.md".into(), new_window: false }));
        shell.type_text("Me: [[Old]]\n");
        shell.send(Event::Files(FileInput::Rename { path: "Projects/Old.md".into(), name: "Two".into() }));
        assert_eq!(shell.disk("Projects/Two.md"), "Me: [[Two]]\n");
        shell.hold = held;
        shell.send(Event::Files(FileInput::Rename { path: "Projects/Two.md".into(), name: "Three".into() }));
        shell.send(Event::Files(FileInput::Rename { path: "Projects/Three.md".into(), name: "Four".into() }));
        shell.release();
        assert_eq!(shell.disk("Projects/Four.md"), "Me: [[Four]]\n");
        assert_eq!(shell.disk("Other.md"), "See [[Four]] and [[Four#Head|alias]] and ![[Four]] but not [[Older]].\n");
        // And back at once, as undo does.
        shell.hold = held;
        shell.send(Event::Files(FileInput::Rename { path: "Projects/Four.md".into(), name: "Five".into() }));
        shell.send(Event::Files(FileInput::Rename { path: "Projects/Five.md".into(), name: "Four".into() }));
        shell.release();
        assert_eq!(shell.disk("Projects/Four.md"), "Me: [[Four]]\n");
        assert_eq!(shell.disk("Other.md"), "See [[Four]] and [[Four#Head|alias]] and ![[Four]] but not [[Older]].\n");
    }
}

#[test]
fn rename_refuses_a_taken_name() {
    let mut shell = Shell::new(&vault());
    let w = shell.window().id;
    shell.send(Event::Window(w, WindowInput::RenameNote("Welcome".into())));
    assert_eq!(shell.notices(), ["A file with that name already exists"]);
    assert_eq!(shell.note_path().as_deref(), Some("Other.md"));
    // An empty name keeps the old one.
    shell.send(Event::Window(w, WindowInput::RenameNote("  ".into())));
    assert!(shell.exists("Other.md"));
}

#[test]
fn a_folder_rename_carries_its_notes_and_stays_expanded() {
    let mut shell = Shell::new(&vault());
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "Projects/Old.md".into(), new_window: false }));
    shell.send(Event::Sidebar(SidebarInput::SetExpanded { path: "Projects".into(), expanded: true }));
    shell.send(Event::Sidebar(SidebarInput::BeginRename("Projects".into())));
    assert!(shell.view().sidebar.rows.iter().any(|r| r.renaming && r.path == "Projects"));
    shell.send(Event::Sidebar(SidebarInput::CommitRename { path: "Projects".into(), name: "Work".into() }));
    assert_eq!(shell.note_path().as_deref(), Some("Work/Old.md"));
    assert_eq!(shell.rows(), ["Work", "  Old", "Other", "Welcome"]);
    // Folder renames update no links.
    assert!(shell.disk("Other.md").contains("[[Old]]"));
}

#[test]
fn expanded_folders_follow_a_move_on_disk() {
    let mut shell = Shell::new(&[("A/x.md", ""), ("b.md", "")]);
    shell.send(Event::Sidebar(SidebarInput::SetExpanded { path: "A".into(), expanded: true }));
    shell.send(Event::Sidebar(SidebarInput::Select(Some("A/x.md".into()))));
    assert_eq!(shell.rows(), ["A", "  x", "b"]);
    // Finder renames the folder: same identity, new name.
    let ino = shell.folder_ino("/v/A");
    shell.folder_inos.insert("/v/A".into(), ino);
    shell.move_tree("/v/A", "/v/Z");
    shell.watch(true, &["A", "Z"]);
    assert_eq!(shell.rows(), ["Z", "  x", "b"], "still expanded");
    let v = shell.view();
    assert!(v.sidebar.rows.iter().any(|r| r.path == "Z/x.md" && r.selected), "the selection follows by identity");
}

#[test]
fn trashing_closes_its_windows_and_goes_back() {
    let mut shell = Shell::new(&vault());
    let w = shell.window().id;
    shell.send(Event::Window(w, WindowInput::Open { path: "Welcome.md".into(), new_window: false }));
    shell.send(Event::Window(w, WindowInput::Open { path: "Projects/Old.md".into(), new_window: true }));
    assert_eq!(shell.titles(), ["Welcome", "Old"]);
    shell.cmd("file.move-to-trash");
    assert_eq!(shell.trashed, ["/v/Projects/Old.md"]);
    assert_eq!(shell.titles(), ["Welcome"]);
    // With one window left, it goes back in its history.
    shell.cmd("file.move-to-trash");
    assert_eq!(shell.titles(), ["Other"]);
    assert!(!shell.rows().contains(&"Welcome".to_string()));
}

#[test]
fn without_a_trash_notes_go_to_the_vaults_own() {
    let mut shell = Shell::new(&vault());
    shell.no_trash = true;
    shell.put("/v/.trash/Other.md", "an older one");
    shell.cmd("file.move-to-trash");
    assert!(!shell.exists("Other.md"));
    assert_eq!(shell.disk(".trash/Other 1.md"), vault()[3].1);
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"), "the first note");
}

#[test]
fn a_move_makes_its_folders() {
    let mut shell = Shell::new(&vault());
    shell.send(Event::Files(FileInput::Move { from: "Other.md".into(), to: "Archive/2026/Other.md".into(), update_links: false }));
    assert_eq!(shell.disk("Archive/2026/Other.md"), vault()[3].1);
    assert_eq!(shell.note_path().as_deref(), Some("Archive/2026/Other.md"));
    shell.send(Event::Files(FileInput::Move { from: "Welcome.md".into(), to: "Archive/2026/Other.md".into(), update_links: false }));
    assert_eq!(shell.notices(), ["A file with that name already exists"]);
}

// ----- new notes and Quick Open -------------------------------------------------------------

#[test]
fn a_new_note_goes_next_to_the_open_one_with_its_name_up() {
    let mut shell = Shell::new(&vault());
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "Projects/Old.md".into(), new_window: false }));
    let renames = shell.window().rename_requests;
    shell.cmd("file.new-note");
    assert_eq!(shell.note_path().as_deref(), Some("Projects/Untitled.md"));
    assert_eq!(shell.window().rename_requests, renames + 1);
    shell.cmd("file.new-note");
    assert_eq!(shell.note_path().as_deref(), Some("Projects/Untitled 1.md"));
    assert!(shell.rows().is_empty() || shell.view().sidebar.tree.iter().any(|n| n.name == "Projects"));
}

#[test]
fn a_new_folder_has_its_name_edited_in_the_sidebar() {
    let mut shell = Shell::new(&vault());
    shell.cmd("file.new-folder");
    let rows = shell.view().sidebar.rows.clone();
    let row = rows.iter().find(|r| r.path == "Untitled folder").unwrap();
    assert!(row.renaming && row.selected);
    shell.send(Event::Sidebar(SidebarInput::CommitRename { path: "Untitled folder".into(), name: "Ideas".into() }));
    assert!(shell.folders.contains("/v/Ideas"));
    assert!(shell.view().sidebar.rows.iter().all(|r| !r.renaming));
}

#[test]
fn quick_open_finds_and_creates_notes() {
    let mut shell = Shell::new(&vault());
    shell.cmd("file.open-note");
    let v = shell.view();
    let s = v.switcher.as_ref().unwrap();
    assert_eq!(s.placeholder, "Search Notes");
    // Nothing typed: every note but the one shown, the newest first (none
    // opened before).
    assert_eq!(s.rows.iter().map(|r| r.title.as_str()).collect::<Vec<_>>(), ["Old", "Welcome"]);
    assert!(!s.full_text && s.scope.is_none());
    shell.send(Event::Switcher(SwitcherInput::Query("wel".into())));
    let v = shell.view();
    let rows = &v.switcher.as_ref().unwrap().rows;
    assert_eq!(rows[0].title, "Welcome");
    // ⌘↩: in a new window.
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: true }));
    assert!(shell.view().switcher.is_none());
    assert_eq!(shell.titles(), ["Other", "Welcome"]);
    // No match: Return opens or creates it, folders and all.
    shell.cmd("file.open-note");
    shell.send(Event::Switcher(SwitcherInput::Query("Ideas/New idea".into())));
    assert!(shell.view().switcher.unwrap().rows.is_empty());
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(shell.disk("Ideas/New idea.md"), "");
    assert_eq!(shell.note_path().as_deref(), Some("Ideas/New idea.md"));
    // Opening the kind that is open closes it.
    shell.cmd("file.open-note");
    shell.cmd("file.open-note");
    assert!(shell.view().switcher.is_none());
}

#[test]
fn search_notes_lists_recent_notes_and_finds_text_in_a_folder() {
    let mut shell = Shell::new(&[
        ("Welcome.md", "Hello\n"),
        ("Projects/Old.md", "one\ntwo\nthree four\n"),
        ("Projects/Plan.md", "- [ ] Four things\n"),
        ("Other.md", "Two of them\n"),
    ]);
    let w = shell.window().id;
    for p in ["Projects/Plan.md", "Welcome.md", "Projects/Old.md"] {
        shell.send(Event::Window(w, WindowInput::OpenLink { target: p.into(), new_window: false }));
    }
    let titles = |shell: &Shell| shell.view().switcher.as_ref().unwrap().rows.iter().map(|r| r.title.clone()).collect::<Vec<_>>();
    // Most recent first (not the note shown), then the rest.
    shell.cmd("file.open-note");
    assert_eq!(titles(&shell), ["Welcome", "Plan", "Other"]);
    let v = shell.view();
    let s = v.switcher.as_ref().unwrap();
    assert_eq!(s.scope.as_deref(), Some("Projects"));
    // Full text: the line, marked, where the caret goes.
    shell.send(Event::Switcher(SwitcherInput::FullText(true)));
    shell.send(Event::Switcher(SwitcherInput::Query("FOUR".into())));
    assert_eq!(titles(&shell), ["Old", "Plan"]);
    let v = shell.view();
    let row = &v.switcher.as_ref().unwrap().rows[1];
    assert_eq!(row.subtitle.as_deref(), Some("[ ] Four things"));
    assert_eq!(row.subtitle_marks, [(4, 4)]);
    assert_eq!(row.line, Some(1));
    shell.send(Event::Switcher(SwitcherInput::Query("two".into())));
    assert_eq!(titles(&shell), ["Old", "Other"]);
    shell.send(Event::Switcher(SwitcherInput::InFolder(true)));
    assert_eq!(titles(&shell), ["Old"]);
    // Nothing found in the text: Return makes no note.
    shell.send(Event::Switcher(SwitcherInput::Query("zebra".into())));
    assert_eq!(shell.view().switcher.as_ref().unwrap().empty, Some("No Matches"));
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert!(shell.view().switcher.is_some());
    shell.send(Event::Switcher(SwitcherInput::Query("three".into())));
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(shell.note_path().as_deref(), Some("Projects/Old.md"));
    // ⌘O by name, ⇧⌘F in the text; the other one changes it, the same closes it.
    shell.cmd("file.find-in-notes");
    assert!(shell.view().switcher.as_ref().unwrap().full_text);
    shell.cmd("file.open-note");
    assert!(!shell.view().switcher.as_ref().unwrap().full_text);
    shell.cmd("file.open-note");
    assert!(shell.view().switcher.is_none());
    // A folder's search: only its notes, by name.
    shell.send(Event::Switcher(SwitcherInput::OpenSearch { folder: Some("Projects".into()), full_text: false }));
    let v = shell.view();
    let s = v.switcher.as_ref().unwrap();
    assert!(s.in_folder && !s.full_text);
    assert_eq!(titles(&shell), ["Plan"]);
    shell.send(Event::Switcher(SwitcherInput::Close));
    shell.send(Event::Switcher(SwitcherInput::OpenSearch { folder: Some("Nowhere".into()), full_text: false }));
    assert!(shell.view().switcher.is_none());
    // The recent notes are kept for the next launch.
    shell.advance(1000);
    let state = settings::AppState::from_json(&shell.store["state.json"]).unwrap();
    assert_eq!(state.recent_notes("/v"), ["/v/Projects/Old.md", "/v/Welcome.md", "/v/Projects/Plan.md", "/v/Other.md"]);
}

#[test]
fn links_open_notes_attachments_or_new_notes() {
    let mut shell = Shell::new(&vault());
    let w = shell.window().id;
    shell.send(Event::Window(w, WindowInput::OpenLink { target: "old#Heading".into(), new_window: false }));
    assert_eq!(shell.note_path().as_deref(), Some("Projects/Old.md"));
    shell.send(Event::Window(w, WindowInput::OpenLink { target: "img.png".into(), new_window: false }));
    assert_eq!(shell.platform.last(), Some(&PlatformOp::OpenUrl("file:///v/Projects/img.png".into())));
    shell.send(Event::Window(w, WindowInput::OpenLink { target: "Fresh.md".into(), new_window: false }));
    assert_eq!(shell.note_path().as_deref(), Some("Fresh.md"));
    shell.send(Event::Window(w, WindowInput::OpenLink { target: "../../etc/passwd".into(), new_window: false }));
    assert_eq!(shell.note_path().as_deref(), Some("Fresh.md"), "nothing outside the vault");
}

#[test]
fn the_palette_runs_commands_where_it_was_opened() {
    let mut shell = Shell::new(&vault());
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "Welcome.md".into(), new_window: false }));
    shell.send(Event::Focus(Focus { area: FocusArea::Editor, in_table: false }));
    shell.cmd("go.back");
    shell.cmd("view.reading");
    shell.cmd("file.command-palette");
    let v = shell.view();
    let rows = &v.switcher.as_ref().unwrap().rows;
    assert_eq!(rows[0].id, "view.reading", "recent first");
    assert!(rows.iter().all(|r| r.id != "go.back"), "it can't run now: not offered");
    assert!(rows.iter().any(|r| r.id == "go.forward"));
    assert!(rows.iter().any(|r| r.id == "format.bold"), "editor commands, from the editor");
    assert!(rows.iter().all(|r| r.id != "file.command-palette" && !r.id.starts_with("text.")));
    shell.send(Event::Switcher(SwitcherInput::Query("bold".into())));
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    // The shell's own command: it is asked to run it.
    assert_eq!(shell.view().run_request.map(|r| r.0).as_deref(), Some("format.bold"));
    // A core command runs in the core.
    shell.cmd("file.command-palette");
    shell.send(Event::Switcher(SwitcherInput::Query("new tab".into())));
    shell.send(Event::Switcher(SwitcherInput::Confirm { new_window: false }));
    assert_eq!(shell.view().windows.len(), 2);
}

// ----- keys, settings, notices ----------------------------------------------------------------

#[test]
fn a_keymap_override_moves_the_menu_shortcut_and_is_saved() {
    let mut shell = Shell::with(&vault(), &[("settings.json", r#"{"vault": "/v"}"#), ("keymap.json", r#"{"file.rename": []}"#)]);
    assert!(shell.command_view("file.rename").keys.is_empty(), "the user's empty list: no shortcut");
    assert_eq!(shell.command_view("go.back").shortcut.as_deref(), Some("⌘["));
    shell.send(Event::Keys(KeysEdit::Set { command: "go.back".into(), keys: Some(vec!["cmd-alt-left".into()]) }));
    let back = shell.command_view("go.back");
    assert_eq!(back.keys, ["alt-cmd-left"]);
    assert_eq!(back.shortcut.as_deref(), Some("⌥⌘←"));
    assert!(back.customized);
    // Only the user's map is written, half a second later.
    assert!(!shell.store.contains_key("keymap.json") || !shell.store["keymap.json"].contains("go.back"));
    shell.advance(500);
    let saved = keys::parse_keymap(&shell.store["keymap.json"]);
    assert_eq!(saved["go.back"], ["alt-cmd-left"]);
    assert!(saved["file.rename"].is_empty());
    // The key table dispatches the new key.
    let table = shell.view().keys;
    assert_eq!(table.command_for(&["alt-cmd-left".into()], &["Workspace"]), None, "a menu item's own key: the menu's");
    assert!(table.hotkeys("go.back").contains(&"alt-cmd-left"));
    shell.send(Event::Keys(KeysEdit::ResetAll));
    assert_eq!(shell.command_view("go.back").keys, ["cmd-["]);
}

#[test]
fn settings_round_trip_and_keep_removed_features_keys() {
    let settings = r#"{"vault": "/v", "theme": "light", "reminders_sync": false, "vault_colors": {"/v": "blue"}}"#;
    let mut shell = Shell::with(&vault(), &[("settings.json", settings)]);
    assert_eq!(shell.view().settings.theme, "light");
    shell.send(Event::Settings(SettingsEdit::Theme("dark".into())));
    shell.cmd("view.zoom-in");
    shell.cmd("view.zoom-in");
    assert_eq!(shell.view().settings.text_scale, 1.2);
    assert_eq!(shell.saves.iter().filter(|(f, _)| *f == StoreFile::Settings).count(), 0, "debounced");
    shell.advance(500);
    let saves: Vec<_> = shell.saves.iter().filter(|(f, _)| *f == StoreFile::Settings).collect();
    assert_eq!(saves.len(), 1, "one write for the three edits");
    let back = settings::Settings::from_json(&shell.store["settings.json"]).unwrap();
    assert_eq!(back.theme, "dark");
    assert_eq!(back.text_scale, 1.2);
    assert_eq!(back.extra.get("reminders_sync"), Some(&serde_json::Value::Bool(false)));
    assert!(shell.store["settings.json"].contains("vault_colors"));
    shell.cmd("view.actual-size");
    assert_eq!(shell.view().settings.text_scale, 1.0);
}

#[test]
fn the_sidebar_toggles_and_remembers() {
    let mut shell = Shell::new(&vault());
    assert_eq!(shell.command_view("view.sidebar").title, "Hide Sidebar");
    shell.cmd("view.sidebar");
    assert!(!shell.view().sidebar.visible);
    assert_eq!(shell.command_view("view.sidebar").title, "Show Sidebar");
    shell.send(Event::Sidebar(SidebarInput::Resized(9999.0)));
    shell.advance(500);
    let state = settings::AppState::from_json(&shell.store["state.json"]).unwrap();
    assert!(!state.sidebar_visible);
    assert_eq!(state.sidebar_width, 460.0);
    // Reveal in Sidebar shows it, opens the folders and selects the note.
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "Projects/Old.md".into(), new_window: false }));
    assert!(!shell.view().sidebar.rows.iter().any(|r| r.selected), "not visible: not selected");
    shell.cmd("file.reveal-in-sidebar");
    let v = shell.view();
    assert!(v.sidebar.visible);
    assert!(v.sidebar.rows.iter().any(|r| r.path == "Projects/Old.md" && r.selected && r.active));
    assert_eq!(v.sidebar.reveal.as_ref().map(|r| r.0.as_str()), Some("Projects/Old.md"));
}

#[test]
fn notices_stack_three_and_expire() {
    let mut shell = Shell::new(&vault());
    let w = shell.window().id;
    for name in ["Welcome", "Welcome"] {
        shell.send(Event::Window(w, WindowInput::RenameNote(name.into())));
    }
    assert_eq!(shell.notices().len(), 1, "the same text once");
    shell.advance(3000);
    shell.send(Event::Window(w, WindowInput::RenameNote("Welcome".into())));
    shell.advance(1500);
    assert_eq!(shell.notices().len(), 1, "the repeat got a fresh timeout");
    shell.advance(3000);
    assert!(shell.notices().is_empty());
}

#[test]
fn commands_are_enabled_by_what_is_open() {
    let mut shell = Shell::with(&[], &[]);
    assert!(shell.view().vault.is_none());
    assert!(!shell.command_view("file.new-note").enabled);
    assert!(!shell.command_view("go.back").enabled);
    assert!(shell.command_view("app.settings").enabled);
    shell.send(Event::OpenVault { path: "/v".into(), note: None });
    assert!(shell.command_view("file.new-note").enabled);
    assert!(!shell.command_view("file.rename").enabled, "no note");
    assert!(!shell.command_view("format.bold").enabled, "no editor");
    shell.cmd("file.new-note");
    shell.send(Event::Focus(Focus { area: FocusArea::Editor, in_table: false }));
    assert!(shell.command_view("format.bold").enabled);
    assert!(!shell.command_view("table.add-row").enabled);
    shell.cmd("view.reading");
    assert!(shell.command_view("view.reading").checked);
}

// ----- keeping up with the disk -------------------------------------------------------------

/// A closed note another program changed is read again by a rescan alone,
/// when the watcher said nothing (its own writes, a phone's folder).
#[test]
fn a_rescan_reads_changed_notes_again() {
    let mut shell = Shell::new(&[("Welcome.md", "Hello\n"), ("Other.md", "before\n")]);
    assert_eq!(shell.view().corpus.text("Other.md").map(|t| t.as_str()), Some("before\n"));
    shell.put("/v/Other.md", "after\n");
    shell.send(Event::Activated);
    assert_eq!(shell.view().corpus.text("Other.md").map(|t| t.as_str()), Some("after\n"));
}

#[test]
fn rescans_are_coalesced() {
    let mut shell = Shell::new(&vault());
    shell.hold = |op| matches!(op, FsOp::Scan { .. });
    for _ in 0..5 {
        shell.watch(true, &["x.md"]);
    }
    assert_eq!(shell.held.len(), 1, "one running");
    shell.put("/v/New.md", "");
    shell.release_one(0);
    assert_eq!(shell.held.len(), 1, "plus one queued");
    shell.release();
    assert!(shell.rows().contains(&"New".to_string()));
    // Every tenth poll rescans too.
    let scans = shell.ops.iter().filter(|o| matches!(o, FsOp::Scan { .. })).count();
    shell.advance(10_000);
    assert_eq!(shell.ops.iter().filter(|o| matches!(o, FsOp::Scan { .. })).count(), scans + 1);
}

#[test]
fn a_vault_folder_that_goes_missing_empties_the_tree() {
    let mut shell = Shell::new(&vault());
    let watching = shell.watchers[0].0;
    shell.files.clear();
    shell.folders.clear();
    shell.advance(10_000);
    assert!(shell.view().sidebar.rows.is_empty());
    assert!(shell.stopped.contains(&watching));
    assert!(shell.window().note.is_none());
    // It comes back: the watcher starts again.
    shell.folders.insert(ROOT.into());
    shell.put("/v/Back.md", "");
    shell.advance(10_000);
    assert_eq!(shell.rows(), ["Back"]);
    assert_eq!(shell.watchers.len(), 1);
}

#[test]
fn a_watcher_resync_restarts_it() {
    let mut shell = Shell::new(&vault());
    let first = shell.watchers[0].0;
    let mut effects = Vec::new();
    for (_, req) in &mut shell.watchers {
        effects.extend(shell.core.resolve(req, WatchEvent::Resync).unwrap());
    }
    shell.run(effects);
    assert!(shell.stopped.contains(&first));
    assert_eq!(shell.watchers.len(), 1);
    assert_ne!(shell.watchers[0].0, first);
    // Events of the old watcher are dropped.
    let view = shell.view();
    assert!(Arc::ptr_eq(&view.windows, &shell.view().windows), "an unchanged view keeps its parts");
}

// ----- more journeys ----------------------------------------------------------------------

#[test]
fn a_note_left_while_saving_finishes_in_the_background() {
    let mut shell = Shell::new(&vault());
    let w = shell.window().id;
    shell.send(Event::Window(w, WindowInput::Open { path: "Projects/Old.md".into(), new_window: false }));
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    shell.type_text("ONE\ntwo\nthree\nfour\n");
    shell.send(Event::Window(w, WindowInput::Open { path: "Welcome.md".into(), new_window: false }));
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"));
    // Its write is answered by a change on disk: it merges and writes again.
    shell.put("/v/Projects/Old.md", "one\ntwo\nthree\nfour\nan agent's line\n");
    shell.release();
    assert_eq!(shell.disk("Projects/Old.md"), "ONE\ntwo\nthree\nfour\nan agent's line\n");
    // Once saved it is let go; opening it again reads the disk.
    shell.send(Event::Window(w, WindowInput::Back));
    assert_eq!(shell.note_path().as_deref(), Some("Projects/Old.md"));
    assert_eq!(*shell.note().text, "ONE\ntwo\nthree\nfour\nan agent's line\n");
    assert_eq!(shell.core.view().windows.len(), 1);
}

#[test]
fn typing_that_conflicts_with_a_change_it_hadnt_seen_keeps_both() {
    let mut shell = Shell::new(&[("N.md", "a\n")]);
    let seen = shell.note().version;
    shell.put("/v/N.md", "disk\n");
    shell.advance(1000);
    assert_eq!(*shell.note().text, "disk\n");
    let id = shell.note().id;
    shell.send(Event::Editor(id, EditorInput::TextChanged { text: "mine\n".into(), seen }));
    assert_eq!(*shell.note().text, "mine\n", "the user's text stays");
    assert_eq!(shell.disk("N.md"), "mine\n");
    assert_eq!(shell.disk("N (conflict 2026-11-23 10.00.01).md"), "disk\n");
    assert!(shell.note().banner.unwrap().message.contains("N (conflict 2026-11-23 10.00.01)"));
}

#[test]
fn a_rename_waits_for_the_notes_save() {
    let mut shell = Shell::new(&vault());
    let w = shell.window().id;
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    shell.type_text("last words\n");
    shell.send(Event::Window(w, WindowInput::RenameNote("Renamed".into())));
    assert!(shell.ops.iter().all(|o| !matches!(o, FsOp::Rename { .. })), "not while the save is under way");
    shell.release();
    let write = shell.ops.iter().position(|o| matches!(o, FsOp::Write { path, .. } if path == "/v/Other.md")).unwrap();
    let rename = shell.ops.iter().position(|o| matches!(o, FsOp::Rename { .. })).unwrap();
    assert!(write < rename);
    assert_eq!(shell.disk("Renamed.md"), "last words\n");
    assert_eq!(shell.note_path().as_deref(), Some("Renamed.md"));
    // The note writes to its new path from now on.
    shell.type_text("after\n");
    assert_eq!(shell.disk("Renamed.md"), "after\n");
    assert!(!shell.exists("Other.md"));
}

#[test]
fn quitting_writes_pending_settings_and_notes_first() {
    let mut shell = Shell::new(&vault());
    shell.send(Event::Settings(SettingsEdit::Theme("dark".into())));
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    shell.type_text("bye\n");
    shell.send(Event::Quitting);
    assert!(shell.store["settings.json"].contains(r#""theme": "dark""#), "written at once, not after the delay");
    assert!(!shell.platform.contains(&PlatformOp::Quit));
    assert!(shell.view().quitting);
    shell.release();
    assert_eq!(shell.disk("Other.md"), "bye\n");
    assert!(shell.platform.contains(&PlatformOp::Quit));
}

#[test]
fn the_first_run_with_settings_carries_over_the_old_state() {
    let shell = Shell::with(&vault(), &[("state.json", r#"{"last_vault": "/v", "text_scale": 1.35}"#)]);
    let v = shell.view();
    assert_eq!(v.vault.unwrap().root, "/v");
    assert_eq!(v.settings.text_scale, 1.35);
}

#[test]
fn reading_view_is_per_window_and_starts_from_the_settings() {
    let mut shell = Shell::with(&vault(), &[("settings.json", r#"{"vault": "/v", "default_view": "reading"}"#)]);
    assert!(shell.window().reading);
    shell.cmd("view.reading");
    assert!(!shell.window().reading);
    shell.cmd("file.new-tab");
    assert!(shell.window().reading, "a new window opens as the settings say");
}

#[test]
fn a_new_or_empty_note_opens_in_editing_whatever_the_settings_say() {
    let mut files = vault();
    files.push(("Empty.md", " \n\n"));
    let mut shell = Shell::with(&files, &[("settings.json", r#"{"vault": "/v", "default_view": "reading"}"#)]);
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "Welcome.md".into(), new_window: false }));
    assert!(shell.window().reading, "a note with text: as the settings say");
    shell.cmd("file.new-note");
    assert_eq!(shell.note_path().as_deref(), Some("Untitled.md"));
    assert!(!shell.window().reading, "a new note has no text to click into");
    assert!(!shell.command_view("view.reading").checked);
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "Welcome.md".into(), new_window: false }));
    assert!(shell.window().reading, "the next note: as the window was");
    shell.send(Event::Window(shell.window().id, WindowInput::Open { path: "Empty.md".into(), new_window: false }));
    assert!(!shell.window().reading, "a note with only blank lines: editing");
    shell.cmd("view.reading");
    assert!(shell.window().reading, "Reading View still shows it as it is");
    shell.cmd("view.reading");
    assert!(!shell.window().reading);
}

mod agents;
mod api;
mod attachments;
mod bridge;
mod capture;
mod daily;
mod editing;
mod locks;
mod outline;
mod panes;
mod remote;
mod scripts;
mod shell;
