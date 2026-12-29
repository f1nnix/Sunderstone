//! Creating, renaming, moving and deleting notes and folders, opening
//! links, and rewriting `[[links]]` after a rename (Swift
//! `MainWindowController` "Files", `Vault.rename/trash/updateLinks`;
//! spec-app.md §2.5, §2.6).
//!
//! File operations run one at a time, in order. A rename, move or trash
//! first lets the notes it affects finish saving, then freezes them (no
//! writes to the old path) until it is done; then the windows, history,
//! sidebar and open notes follow, and the tree changes at once (the next
//! scan confirms it). Link rewriting runs in the background, a few notes at
//! a time, each written only if unchanged since it was read.

use std::collections::VecDeque;

use crate::capabilities::*;
use crate::ids::{JobId, WindowId};
use crate::index::rewrite_links;
use crate::model::{Model, Reply};
use crate::paths::{self, extension, file_name, is_under, parent, sanitize, stem};
use crate::windows::OpenHow;
use crate::{Out, notes, notices, panes, sidebar, vault, windows};

/// Notes read at once by a link rewrite.
const LINK_READS: usize = 8;
/// Names tried in the vault's own `.trash`.
const TRASH_NAMES: u32 = 50;

/// File input from any shell (menus, the sidebar's context menu, agents).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FileInput {
    /// A new note: in `folder`, else where Settings ▸ New notes says.
    NewNote { folder: Option<String> },
    /// A new folder: in `folder`, else the vault's root.
    NewFolder { folder: Option<String> },
    /// Rename a note or folder; `name` is the display name (no extension).
    Rename { path: String, name: String },
    /// Move a note or folder to another path; links follow when asked.
    Move { from: String, to: String, update_links: bool },
    Trash { path: String },
    /// Reveal in Finder.
    Reveal { path: String },
    /// Add to Panes: the note beside every note, in the active window's
    /// inspector ([`panes::add_note`]).
    AddToPanes { path: String },
}

#[derive(Debug, Default)]
pub struct Files {
    queue: VecDeque<Job>,
    running: Option<Job>,
    links: Vec<LinkJob>,
    /// How the jobs the bridge waits for ended ([`watch`]): `Err` with why.
    outcomes: Vec<(JobId, Result<(), String>)>,
    watched: Vec<JobId>,
}

impl Files {
    /// Nothing under way or waiting.
    pub fn idle(&self) -> bool {
        self.queue.is_empty() && self.running.is_none() && self.links.is_empty()
    }

    /// No link rewriting under way.
    pub fn links_done(&self) -> bool {
        self.links.is_empty()
    }

    /// How job `id` ended, once it did ([`watch`] it first); taken.
    pub fn take_outcome(&mut self, id: JobId) -> Option<Result<(), String>> {
        let at = self.outcomes.iter().position(|(j, _)| *j == id)?;
        self.watched.retain(|j| *j != id);
        Some(self.outcomes.remove(at).1)
    }

    /// Job `id` went with the vault (another one opened).
    pub fn knows(&self, id: JobId) -> bool {
        self.running.as_ref().is_some_and(|j| j.id == id) || self.queue.iter().any(|j| j.id == id) || self.outcomes.iter().any(|(j, _)| *j == id)
    }
}

/// Keep how job `id` ends ([`Files::take_outcome`]).
pub fn watch(model: &mut Model, id: JobId) {
    model.files.watched.push(id);
}

fn ended(model: &mut Model, id: JobId, outcome: Result<(), String>) {
    if model.files.watched.contains(&id) {
        model.files.outcomes.push((id, outcome));
    }
}

#[derive(Debug)]
struct Job {
    id: JobId,
    kind: Kind,
    /// Folders to make first (vault-relative, outermost first).
    folders: VecDeque<String>,
    phase: Phase,
    /// Where it goes once the folders are made.
    after: Phase,
    /// The notes it affects were asked to save.
    primed: bool,
}

#[derive(Debug, Clone)]
enum Kind {
    /// Rename or move; `links`: rewrite `[[old]]` if a note's name changed.
    Rename { from: String, to: String, folder: bool, links: bool },
    Trash { path: String },
    /// A link to a note that doesn't exist yet: made, then opened.
    OpenLink { window: WindowId, path: String, new_window: bool },
    NewNote { dir: String },
    NewFolder { dir: String },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Phase {
    /// OpenLink: is it there after all?
    Probe,
    /// Making `folders[0]`: `false` while asking if it exists.
    Folder { creating: bool },
    Main,
    /// The system Trash failed: renaming into the vault's `.trash`.
    VaultTrash { n: u32 },
}

impl Kind {
    /// What it changes, so the notes there finish saving first.
    fn affects(&self) -> Option<&str> {
        match self {
            Kind::Rename { from, .. } => Some(from),
            Kind::Trash { path } => Some(path),
            _ => None,
        }
    }
}

#[derive(Debug)]
pub struct FilesReply {
    job: JobId,
    out: FsOutput,
}

// ----- input ----------------------------------------------------------------------

pub fn input(model: &mut Model, input: FileInput, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let rel = |p: &str| vault.rel(p);
    match input {
        FileInput::NewNote { folder } => new_note(model, folder.as_deref().and_then(rel)),
        FileInput::NewFolder { folder } => new_folder(model, folder.as_deref().and_then(rel)),
        FileInput::Rename { path, name } => {
            if let Some(path) = rel(&path) {
                rename(model, &path, &name, out);
            }
        }
        FileInput::Move { from, to, update_links } => {
            if let (Some(from), Some(to)) = (rel(&from), rel(&to)) {
                move_item(model, &from, &to, update_links, out);
            }
        }
        FileInput::Trash { path } => {
            if let Some(path) = rel(&path) {
                trash(model, &path);
            }
        }
        FileInput::Reveal { path } => {
            if let Some(path) = rel(&path) {
                let abs = vault.abs(&path);
                out.platform(PlatformOp::Reveal(abs));
            }
        }
        FileInput::AddToPanes { path } => {
            if let Some(path) = rel(&path) {
                let w = windows::ensure_window(model);
                panes::add_note(model, w, &path, out);
            }
        }
    }
}

fn push(model: &mut Model, kind: Kind, folders: VecDeque<String>, phase: Phase) -> JobId {
    let id = model.ids.job();
    model.files.queue.push_back(Job { id, kind, folders, phase, after: Phase::Main, primed: false });
    id
}

/// New Note: `Untitled.md` (or `Untitled 1.md`…), empty, opened with its
/// name up for editing.
pub fn new_note(model: &mut Model, folder: Option<String>) {
    if model.vault.is_none() {
        return;
    }
    let dir = folder.unwrap_or_else(|| {
        if model.settings.new_note_location == "current"
            && let Some(p) = windows::active_path(model)
        {
            parent(&p).to_string()
        } else {
            String::new()
        }
    });
    push(model, Kind::NewNote { dir }, VecDeque::new(), Phase::Main);
}

/// New Folder: `Untitled folder` (or `Untitled folder 1`…), its name up
/// for editing in the sidebar.
pub fn new_folder(model: &mut Model, folder: Option<String>) {
    if model.vault.is_none() {
        return;
    }
    push(model, Kind::NewFolder { dir: folder.unwrap_or_default() }, VecDeque::new(), Phase::Main);
}

/// Rename a note or folder to `name` (sanitized; a note keeps its extension).
pub fn rename(model: &mut Model, path: &str, name: &str, out: &mut Out) {
    if let Err(Some(why)) = rename_job(model, path, name) {
        notices::show(model, why, out);
    }
}

/// A file job's queue slot and target: renaming `path` to `name` (its
/// display name), links following. `Err(None)`: nothing to do (the same
/// name, no name); `Err(Some(why))`: it can't be.
pub fn rename_job(model: &mut Model, path: &str, name: &str) -> Result<(JobId, String), Option<&'static str>> {
    let Some(vault) = model.vault.as_ref() else { return Err(None) };
    let name = sanitize(name);
    if name.is_empty() || path.is_empty() {
        return Err(None);
    }
    let folder = vault.is_folder(path);
    let file = file_name(path);
    let target_name = if folder {
        name
    } else {
        let ext = if extension(file).is_empty() { paths::NOTE_EXT } else { extension(file) };
        format!("{name}.{ext}")
    };
    let target = match parent(path) {
        "" => target_name,
        dir => format!("{dir}/{target_name}"),
    };
    if target == path {
        return Err(None);
    }
    // Another item of that name (not a case-only rename of this one).
    if (vault.exists(&target) || vault.is_folder(&target)) && target.to_lowercase() != path.to_lowercase() {
        return Err(Some("A file with that name already exists"));
    }
    let id = push(model, Kind::Rename { from: path.into(), to: target.clone(), folder, links: true }, VecDeque::new(), Phase::Main);
    Ok((id, target))
}

/// Move a note or folder to `to` (its folders are made); links follow a
/// renamed note when asked.
pub fn move_item(model: &mut Model, from: &str, to: &str, update_links: bool, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let folder = vault.is_folder(from);
    if from.is_empty() || to.is_empty() || from == to {
        return;
    }
    if !folder && !vault.exists(from) {
        return notices::show(model, "Couldn’t move: no such file", out);
    }
    if (vault.exists(to) || vault.is_folder(to)) && from.to_lowercase() != to.to_lowercase() {
        return notices::show(model, "A file with that name already exists", out);
    }
    if folder && is_under(to, from) {
        return notices::show(model, "Couldn’t move a folder into itself", out);
    }
    let folders = missing_folders(model, parent(to));
    push(model, Kind::Rename { from: from.into(), to: to.into(), folder, links: update_links }, folders, Phase::Main);
}

/// Move a note or folder to the Trash (the vault's `.trash` where there is none).
pub fn trash(model: &mut Model, path: &str) -> Option<JobId> {
    if model.vault.is_none() || path.is_empty() {
        return None;
    }
    Some(push(model, Kind::Trash { path: path.into() }, VecDeque::new(), Phase::Main))
}

/// Open a wiki link or a Markdown link target: a note, an attachment in its
/// default app, or a new note (folders made as needed).
pub fn open_link(model: &mut Model, window: WindowId, target: &str, new_window: bool, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let t = target.split('#').next().unwrap_or("").trim();
    if t.is_empty() {
        return;
    }
    if let Some(note) = vault.index.resolve_note(t) {
        let path = note.path.clone();
        let focus = target.split_once('#').map(|(_, f)| f.trim()).filter(|f| !f.is_empty()).map(|f| match f.strip_prefix('^') {
            Some(id) => windows::FocusTarget::Block(id.to_string()),
            None => windows::FocusTarget::Heading(f.to_string()),
        });
        return windows::open(model, window, &path, OpenHow { focus, ..OpenHow::new_window(new_window) }, out);
    }
    if !t.to_lowercase().ends_with(".md")
        && let Some(file) = vault.index.resolve_file(t)
    {
        let url = paths::file_url(&vault.abs(file));
        return out.platform(PlatformOp::OpenUrl(url));
    }
    let name = if t.to_lowercase().ends_with(".md") { &t[..t.len() - 3] } else { t };
    let Some(path) = paths::to_rel("", &format!("{}.md", name.trim_start_matches('/'))) else { return };
    if path.is_empty() || paths::has_hidden_component(&path) {
        return;
    }
    push(model, Kind::OpenLink { window, path, new_window }, VecDeque::new(), Phase::Probe);
}

/// The folders of `dir` the vault doesn't have yet, outermost first.
fn missing_folders(model: &Model, dir: &str) -> VecDeque<String> {
    let Some(vault) = model.vault.as_ref() else { return VecDeque::new() };
    let mut out = VecDeque::new();
    let mut d = dir;
    while !d.is_empty() && !vault.is_folder(d) {
        out.push_front(d.to_string());
        d = parent(d);
    }
    out
}

/// Another vault opens: operations on this one's paths are dropped (their
/// notes may write again); link rewrites finish (they know their root).
pub fn reset(model: &mut Model) {
    model.files.queue.clear();
    model.files.running = None;
    for note in model.notes.iter_mut() {
        note.frozen = false;
    }
}

// ----- running ---------------------------------------------------------------------

/// Starts the next file operation when its notes are ready (called after
/// every update).
pub fn pump(model: &mut Model, out: &mut Out) {
    if model.files.running.is_some() {
        return;
    }
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else {
        model.files.queue.clear();
        return;
    };
    let Some(job) = model.files.queue.front_mut() else { return };
    if let Some(path) = job.kind.affects().map(str::to_string) {
        let primed = std::mem::replace(&mut job.primed, true);
        let affected: Vec<_> = model.notes.iter().filter(|n| n.root == root && is_under(&n.path, &path)).map(|n| n.id).collect();
        if !primed {
            for id in &affected {
                if let Some(note) = notes::find_mut(model, *id)
                    && note.dirty()
                {
                    note.want_save = true;
                }
                notes::kick(model, *id, out);
            }
        }
        if affected.iter().any(|id| notes::find(model, *id).is_some_and(|n| !n.settled())) {
            return;
        }
        for id in affected {
            if let Some(note) = notes::find_mut(model, id) {
                note.frozen = true;
            }
        }
    }
    let Some(job) = model.files.queue.pop_front() else { return };
    model.files.running = Some(job);
    step(model, out);
}

/// Sends the running job's next operation.
fn step(model: &mut Model, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let Some(job) = model.files.running.as_mut() else { return };
    let id = job.id;
    // Folders first.
    if !job.folders.is_empty() && !matches!(job.phase, Phase::Folder { .. } | Phase::Probe) {
        job.after = job.phase;
        job.phase = Phase::Folder { creating: false };
    }
    let op = match job.phase {
        Phase::Probe => {
            let Kind::OpenLink { path, .. } = &job.kind else { return };
            FsOp::Stat { path: vault.abs(path) }
        }
        Phase::Folder { creating } => {
            let Some(dir) = job.folders.front() else {
                job.phase = job.after;
                return step(model, out);
            };
            if creating {
                FsOp::CreateFolder { dir: vault.abs(parent(dir)), base: file_name(dir).to_string() }
            } else {
                FsOp::Stat { path: vault.abs(dir) }
            }
        }
        Phase::Main => match &job.kind {
            Kind::Rename { from, to, .. } => FsOp::Rename { from: vault.abs(from), to: vault.abs(to) },
            Kind::Trash { path } => FsOp::Trash { path: vault.abs(path) },
            Kind::OpenLink { path, .. } => FsOp::Create {
                dir: vault.abs(parent(path)),
                base: stem(file_name(path)).to_string(),
                ext: paths::NOTE_EXT.into(),
                text: String::new(),
            },
            Kind::NewNote { dir } => {
                FsOp::Create { dir: vault.abs(dir), base: model.shell.new_note.clone(), ext: paths::NOTE_EXT.into(), text: String::new() }
            }
            Kind::NewFolder { dir } => FsOp::CreateFolder { dir: vault.abs(dir), base: model.shell.new_folder.clone() },
        },
        Phase::VaultTrash { n } => {
            let Kind::Trash { path } = &job.kind else { return };
            let name = file_name(path);
            let ext = extension(name);
            let base = if ext.is_empty() { name } else { stem(name) };
            let numbered = match (n, ext) {
                (0, _) => name.to_string(),
                (n, "") => format!("{base} {n}"),
                (n, ext) => format!("{base} {n}.{ext}"),
            };
            FsOp::Rename { from: vault.abs(path), to: vault.abs(&format!(".trash/{numbered}")) }
        }
    };
    out.fs(op, move |o| Reply::Files(FilesReply { job: id, out: o }));
}

pub fn reply(model: &mut Model, reply: FilesReply, out: &mut Out) {
    let Some(job) = model.files.running.as_mut().filter(|j| j.id == reply.job) else { return };
    match (job.phase, reply.out) {
        (Phase::Probe, FsOutput::Stat(_)) => {
            // There after all: open it.
            let Some(job) = model.files.running.take() else { return };
            if let Kind::OpenLink { window, path, new_window } = job.kind {
                if let Some(v) = model.vault.as_mut() {
                    v.insert(&path, false, FileId { dev: u64::MAX, ino: 0 });
                }
                windows::open(model, window, &path, OpenHow::new_window(new_window), out);
                vault::rescan(model, out);
            }
        }
        (Phase::Probe, FsOutput::NotFound) => {
            if let Kind::OpenLink { path, .. } = &job.kind {
                let dir = parent(path).to_string();
                let folders = missing_folders(model, &dir);
                if let Some(job) = model.files.running.as_mut() {
                    job.folders = folders;
                    job.phase = Phase::Main;
                }
            }
            step(model, out);
        }
        (Phase::Folder { creating: false }, FsOutput::Stat(_)) => {
            job.folders.pop_front();
            job.phase = Phase::Folder { creating: false };
            step(model, out);
        }
        (Phase::Folder { creating: false }, FsOutput::NotFound) => {
            job.phase = Phase::Folder { creating: true };
            step(model, out);
        }
        (Phase::Folder { creating: true }, FsOutput::Created { path, stamp }) => {
            let made = model.vault.as_ref().and_then(|v| v.rel(&path));
            if let (Some(v), Some(made)) = (model.vault.as_mut(), made.filter(|m| !paths::has_hidden_component(m))) {
                v.insert(&made, true, stamp.id);
            }
            if let Some(job) = model.files.running.as_mut() {
                job.folders.pop_front();
                job.phase = Phase::Folder { creating: false };
            }
            step(model, out);
        }
        (Phase::Folder { .. }, answer) => fail(model, answer, out),
        (Phase::Main, FsOutput::Renamed) | (Phase::VaultTrash { .. }, FsOutput::Renamed) => {
            let Some(job) = model.files.running.take() else { return };
            ended(model, job.id, Ok(()));
            match job.kind {
                Kind::Rename { from, to, folder, links } => renamed(model, &from, &to, folder, links, out),
                Kind::Trash { path } => trashed(model, &path, out),
                _ => {}
            }
        }
        (Phase::Main, FsOutput::Trashed) => {
            let Some(job) = model.files.running.take() else { return };
            ended(model, job.id, Ok(()));
            if let Kind::Trash { path } = job.kind {
                trashed(model, &path, out);
            }
        }
        (Phase::Main, FsOutput::Created { path, stamp }) => {
            let Some(job) = model.files.running.take() else { return };
            let Some(rel) = model.vault.as_ref().and_then(|v| v.rel(&path)) else { return };
            match job.kind {
                Kind::NewNote { .. } => {
                    if let Some(v) = model.vault.as_mut() {
                        v.insert(&rel, false, stamp.id);
                    }
                    let w = windows::ensure_window(model);
                    windows::open(model, w, &rel, OpenHow { rename: true, ..OpenHow::default() }, out);
                }
                Kind::OpenLink { window, new_window, .. } => {
                    if let Some(v) = model.vault.as_mut() {
                        v.insert(&rel, false, stamp.id);
                    }
                    windows::open(model, window, &rel, OpenHow::new_window(new_window), out);
                }
                Kind::NewFolder { .. } => {
                    if let Some(v) = model.vault.as_mut() {
                        v.insert(&rel, true, stamp.id);
                    }
                    sidebar::begin_rename(model, &rel);
                }
                _ => {}
            }
            vault::rescan(model, out);
        }
        (Phase::Main, answer @ (FsOutput::Failed(_) | FsOutput::NotFound)) if matches!(job.kind, Kind::Trash { .. }) => {
            if matches!(answer, FsOutput::NotFound) {
                return fail(model, answer, out);
            }
            // No Trash here (some volumes, iOS): the vault's own `.trash`.
            job.folders = VecDeque::from([".trash".to_string()]);
            job.phase = Phase::VaultTrash { n: 0 };
            step(model, out);
        }
        (Phase::VaultTrash { n }, FsOutput::Exists) if n + 1 < TRASH_NAMES => {
            job.phase = Phase::VaultTrash { n: n + 1 };
            step(model, out);
        }
        (_, answer) => fail(model, answer, out),
    }
}

/// The running job failed: a notice says why, its notes thaw.
fn fail(model: &mut Model, answer: FsOutput, out: &mut Out) {
    let Some(job) = model.files.running.take() else { return };
    let why = match answer {
        FsOutput::Exists => "a file with that name already exists".to_string(),
        FsOutput::NotFound => "no such file".to_string(),
        FsOutput::Failed(why) => why,
        other => format!("{other:?}"),
    };
    let message = match &job.kind {
        Kind::Rename { .. } if why.starts_with("a file with that name") => "A file with that name already exists".to_string(),
        Kind::Rename { .. } => format!("Couldn’t rename: {why}"),
        Kind::Trash { .. } => format!("Couldn’t move to the Trash: {why}"),
        // Swift made notes and folders silently.
        _ => String::new(),
    };
    if let Some(path) = job.kind.affects() {
        thaw(model, path, out);
    }
    if let Kind::Trash { path } = &job.kind {
        panes::trash_failed(model, path);
    }
    ended(model, job.id, Err(if message.is_empty() { why } else { message.clone() }));
    if !message.is_empty() {
        notices::show(model, &message, out);
    }
}

/// The notes at `path` (or under it) may write again.
fn thaw(model: &mut Model, path: &str, out: &mut Out) {
    let root = model.vault.as_ref().map(|v| v.root.clone()).unwrap_or_default();
    let ids: Vec<_> = model.notes.iter().filter(|n| n.root == root && is_under(&n.path, path)).map(|n| n.id).collect();
    for id in ids {
        if let Some(note) = notes::find_mut(model, id) {
            note.frozen = false;
        }
        notes::kick(model, id, out);
    }
}

fn renamed(model: &mut Model, from: &str, to: &str, folder: bool, links: bool, out: &mut Out) {
    if let Some(v) = model.vault.as_mut() {
        v.moved(from, to);
    }
    for job in &mut model.files.links {
        job.follow(from, to);
    }
    windows::follow(model, from, to, out);
    thaw(model, to, out);
    let (old, new) = (stem(file_name(from)).to_string(), stem(file_name(to)).to_string());
    if links && !folder && old != new {
        start_links(model, &old, &new, out);
    } else {
        // The open notes may have changed with the move (a case-only rename).
        notes::check_windows(model, out);
    }
    vault::rescan(model, out);
}

fn trashed(model: &mut Model, path: &str, out: &mut Out) {
    if let Some(v) = model.vault.as_mut() {
        v.removed(path);
    }
    panes::removed(model, path);
    windows::trashed(model, path, out);
    vault::rescan(model, out);
}

// ----- rewriting links ---------------------------------------------------------------

#[derive(Debug)]
struct LinkJob {
    id: JobId,
    root: String,
    /// The names it had; more than one when it was renamed again before the
    /// links of the time before were done.
    olds: Vec<String>,
    new: String,
    /// Notes to read, and whether this is a second try.
    queue: VecDeque<(String, bool)>,
    /// How many at the front of the queue are known to have the name.
    first: usize,
    in_flight: usize,
    /// What it wrote: these have the new name now.
    written: Vec<String>,
    /// What moved since it began (from, to): an answer may be about a path
    /// that is another one by now.
    moves: Vec<(String, String)>,
}

impl LinkJob {
    /// Something was renamed or moved: its paths go with it.
    fn follow(&mut self, from: &str, to: &str) {
        for path in self.queue.iter_mut().map(|(p, _)| p).chain(&mut self.written) {
            if let Some(moved) = paths::remap(path, from, to) {
                *path = moved;
            }
        }
        self.moves.push((from.into(), to.into()));
    }

    /// Where the note that was at `path` is now, if it moved.
    fn moved(&self, path: &str) -> Option<String> {
        self.moves.iter().fold(None, |now, (from, to)| paths::remap(now.as_deref().unwrap_or(path), from, to).or(now))
    }

    /// `path` is read before those that may not have the name.
    fn hurry(&mut self, path: &str) {
        let Some(at) = self.queue.iter().position(|(p, _)| p == path) else { return };
        if at >= self.first {
            let item = self.queue.remove(at);
            self.queue.extend(item);
            self.queue.rotate_right(1);
            self.first += 1;
        }
    }
}

#[derive(Debug)]
pub enum LinkStep {
    Read,
    Write { text: String },
}

#[derive(Debug)]
pub struct LinkReply {
    job: JobId,
    path: String,
    retry: bool,
    step: LinkStep,
    out: FsOutput,
}

/// Rewrites `[[old]]` to `[[new]]` in every note and every pane file
/// (non-UTF-8 files skipped). Renames in a row wait for each other: links to
/// a name that is itself still being written would be missed. The same note's
/// share the reading: what the last one hasn't read is left to the new one.
fn start_links(model: &mut Model, old: &str, new: &str, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let notes = vault.index.notes.iter().map(|n| n.path.clone());
    let panes = model.panes.pane_files().map(str::to_string);
    let mut olds = Vec::new();
    if let Some(last) = model.files.links.last_mut().filter(|j| j.root == vault.root && j.new == old) {
        olds.clone_from(&last.olds);
        olds.retain(|o| o != new);
        last.queue.clear();
        last.first = 0;
    }
    olds.push(old.into());
    // The notes known to have the name first: on a phone every read is
    // coordinated, and a large vault takes many seconds.
    let names: Vec<String> = olds.iter().map(|o| crate::index::lower(o).into_owned()).collect();
    let corpus = &model.corpus;
    let known = |p: &String| corpus.text(p).is_some_and(|t| { let t = t.to_lowercase(); names.iter().any(|n| t.contains(n)) });
    let (known, others): (Vec<String>, Vec<String>) = notes.chain(panes).partition(known);
    let first = known.len();
    let queue = known.into_iter().chain(others).map(|p| (p, false)).collect();
    let job = LinkJob { id: model.ids.job(), root: vault.root.clone(), olds, new: new.into(), queue, first, in_flight: 0, written: Vec::new(), moves: Vec::new() };
    model.files.links.push(job);
    pump_links(model, out);
    crate::locks::relink(model, old, new, out);
}

fn pump_links(model: &mut Model, out: &mut Out) {
    let mut done = false;
    while let Some(job) = model.files.links.first_mut() {
        // The rest leave room for saving and whatever else is asked for.
        while job.in_flight < if job.first > 0 { LINK_READS } else { 2 } {
            let Some((path, retry)) = job.queue.pop_front() else { break };
            job.first = job.first.saturating_sub(1);
            job.in_flight += 1;
            let id = job.id;
            let abs = paths::join(&job.root, &path);
            out.fs(FsOp::Read { path: abs }, move |o| {
                Reply::Links(LinkReply { job: id, path, retry, step: LinkStep::Read, out: o })
            });
        }
        if !job.queue.is_empty() || job.in_flight > 0 {
            break;
        }
        done = true;
        let over = model.files.links.remove(0);
        // The next one likely looks for the name this one wrote.
        if let Some(next) = model.files.links.first_mut().filter(|n| n.root == over.root) {
            for path in &over.written {
                next.hurry(path);
            }
        }
    }
    if done {
        // The open notes merge what was rewritten in them.
        notes::check_all(model, out);
    }
}

pub fn link_reply(model: &mut Model, reply: LinkReply, out: &mut Out) {
    let Some(job) = model.files.links.iter_mut().find(|j| j.id == reply.job) else { return };
    job.in_flight = job.in_flight.saturating_sub(1);
    match (reply.step, reply.out) {
        (LinkStep::Read, FsOutput::Read(file)) if !file.lossy => {
            let text = job.olds.iter().fold(None, |now: Option<String>, old| rewrite_links(now.as_deref().unwrap_or(&file.text), old, &job.new).or(now));
            if let Some(text) = text {
                job.in_flight += 1;
                let (id, path, retry) = (job.id, reply.path, reply.retry);
                let op = FsOp::Write { path: paths::join(&job.root, &path), text: text.clone(), format: file.format, expect: Some(file.stamp) };
                out.fs(op, move |o| Reply::Links(LinkReply { job: id, path, retry, step: LinkStep::Write { text }, out: o }));
            }
        }
        // An open note shows its new links without waiting for the rest.
        (LinkStep::Write { .. }, FsOutput::Written { .. }) => {
            let path = job.moved(&reply.path).unwrap_or(reply.path);
            job.written.push(path.clone());
            notes::check_paths(model, &[path], out);
        }
        // Renamed itself meanwhile: once more, where it is now.
        (_, FsOutput::NotFound | FsOutput::Changed(None)) if !reply.retry => {
            if let Some(path) = job.moved(&reply.path) {
                job.queue.push_front((path, true));
                job.first += 1;
            }
        }
        // Changed between the read and the write: once more.
        (LinkStep::Write { .. }, FsOutput::Changed(Some(_))) if !reply.retry => job.queue.push_back((reply.path, true)),
        _ => {}
    }
    pump_links(model, out);
}
