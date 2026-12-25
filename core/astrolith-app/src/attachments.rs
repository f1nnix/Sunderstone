//! Files pasted or dropped on a note's editor become attachments (Swift
//! `VaultIndex.importFile`, `saveAttachment`, `newAttachmentURL`, and the
//! editor's paste and drop).
//!
//! The editor sends what it got ([`EditorInput::Attach`](crate::EditorInput::Attach)):
//! files (from Finder, or promised by another app and written to a
//! temporary folder) and image bytes (a pasted picture, dropped image
//! data). For each, in order:
//! * a file already in the vault is linked where it is (by its path, or,
//!   through a symlinked folder, by its identity);
//! * a file from elsewhere is copied into the note's attachments folder
//!   (Settings ▸ attachments: next to the note, a vault folder, or a
//!   subfolder next to the note, made as needed);
//! * image bytes are saved there as `Pasted image 20261117183045.png`.
//!
//! A new file keeps its name unless another file of the vault has it; then
//! it gets a random suffix (`photo-k3x9qa.jpg`), so `![[photo-k3x9qa.jpg]]`
//! finds this file and no other. The answer is the text to insert, one
//! link per line: `[[Note]]` for a note, `![[name.png]]` for anything else
//! (the vault-relative path where the name alone would find another file);
//! two or more images and nothing else, one gallery line instead:
//! `![](a.png, b.png)`.
//! It reaches the editor in [`crate::view::NoteView::attached`], tagged with the
//! editor's request number; the editor inserts it where the paste or drop
//! happened. What can't be attached is left out (a notice says why, unless
//! the file just isn't there).
//!
//! Requests run one at a time, an item at a time, so names chosen for one
//! are taken for the next.

use std::collections::VecDeque;

use crate::capabilities::*;
use crate::ids::NoteId;
use crate::index::{VaultIndex, attachments_dir, pasted_image_name};
use crate::model::{Model, Reply};
use crate::paths::{self, file_name, has_hidden_component, is_note, stem};
use crate::{Out, notes, notices, vault};

/// How many answers a note keeps for its editor.
pub const KEPT: usize = 8;
/// How many suffixed names are tried for a new attachment.
const TRIES: usize = 50;

/// Something pasted or dropped on the editor.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Attachment {
    /// A file, by its absolute path.
    File(String),
    /// Image bytes, saved as `Pasted image <now>.<ext>`.
    Image { bytes: Vec<u8>, ext: String },
}

/// The answer to an editor's request: the text to insert (links, one per
/// line; empty when nothing could be attached).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Attached {
    pub request: u64,
    pub text: String,
}

#[derive(Debug, Default)]
pub struct Attachments {
    queue: VecDeque<Batch>,
    /// What the head of the queue waits for.
    waiting: Option<Wait>,
    op: u64,
    /// A file was made: rescan once the queue is empty.
    made: bool,
}

impl Attachments {
    pub fn idle(&self) -> bool {
        self.queue.is_empty() && self.waiting.is_none()
    }
}

#[derive(Debug)]
struct Batch {
    note: NoteId,
    request: u64,
    items: VecDeque<Attachment>,
    links: Vec<String>,
}

#[derive(Debug)]
enum Wait {
    /// Is the file there, and is it one of the vault's?
    Stat { src: String },
    /// The clock, for a pasted image's name.
    Clock { bytes: Vec<u8>, ext: String },
    /// Copying or writing the new file.
    Make { name: String },
}

#[derive(Debug)]
pub struct AttachReply {
    op: u64,
    answer: Answer,
}

#[derive(Debug)]
enum Answer {
    Fs(FsOutput),
    Time(TimeOutput),
}

/// The editor of note `note` got `items` (request number `request`).
pub fn attach(model: &mut Model, note: NoteId, request: u64, items: Vec<Attachment>) {
    model.attachments.queue.push_back(Batch { note, request, items: items.into(), links: Vec::new() });
}

/// Starts the next item when nothing is under way (after every update).
pub fn pump(model: &mut Model, out: &mut Out) {
    while model.attachments.waiting.is_none() {
        let Some(batch) = model.attachments.queue.front_mut() else {
            if std::mem::take(&mut model.attachments.made) {
                vault::rescan(model, out);
            }
            return;
        };
        let note = batch.note;
        // Only into a note of the open vault that can be written.
        let ok = model.vault.as_ref().is_some_and(|v| notes::find(model, note).is_some_and(|n| n.root == v.root && !n.read_only && !n.discarded));
        let item = if ok { model.attachments.queue.front_mut().and_then(|b| b.items.pop_front()) } else { None };
        let Some(item) = item else {
            finish(model);
            continue;
        };
        match item {
            // Only absolute paths: a relative one would be read as the vault's.
            Attachment::File(src) if !src.starts_with('/') => {}
            Attachment::File(src) => {
                let op = FsOp::Stat { path: src.clone() };
                ask_fs(model, op, Wait::Stat { src }, out);
            }
            Attachment::Image { bytes, ext } => {
                model.attachments.op += 1;
                let n = model.attachments.op;
                model.attachments.waiting = Some(Wait::Clock { bytes, ext });
                out.time(TimeOp::Now, move |o| Reply::Attach(AttachReply { op: n, answer: Answer::Time(o) }));
            }
        }
    }
}

fn ask_fs(model: &mut Model, op: FsOp, wait: Wait, out: &mut Out) {
    model.attachments.op += 1;
    let n = model.attachments.op;
    model.attachments.waiting = Some(wait);
    out.fs(op, move |o| Reply::Attach(AttachReply { op: n, answer: Answer::Fs(o) }));
}

/// The head request is done: its links go to the note's editor.
fn finish(model: &mut Model) {
    let Some(batch) = model.attachments.queue.pop_front() else { return };
    if let Some(note) = notes::find_mut(model, batch.note) {
        let text = gallery_text(&batch.links).unwrap_or_else(|| batch.links.join("\n"));
        note.attached.push(Attached { request: batch.request, text });
        if note.attached.len() > KEPT {
            note.attached.remove(0);
        }
    }
}

pub fn reply(model: &mut Model, reply: AttachReply, out: &mut Out) {
    if reply.op != model.attachments.op {
        return;
    }
    let Some(wait) = model.attachments.waiting.take() else { return };
    match (wait, reply.answer) {
        (Wait::Stat { src }, Answer::Fs(FsOutput::Stat(stamp))) => found(model, src, stamp, out),
        // Not there (a promise that didn't arrive): left out quietly.
        (Wait::Stat { .. }, Answer::Fs(FsOutput::NotFound)) => {}
        (Wait::Stat { src }, Answer::Fs(answer)) => failed(model, &src, answer, out),
        (Wait::Clock { bytes, ext }, Answer::Time(time)) => {
            let now = match time {
                TimeOutput::Now(t) => Some(t),
                TimeOutput::Slept => model.now,
            };
            let Some(now) = now else { return };
            model.now = Some(now);
            let ext = match ext.trim_start_matches('.') {
                "" => "png".to_string(),
                ext => ext.to_string(),
            };
            let Some(dir) = target_dir(model) else { return };
            let name = free_name(model, &pasted_image_name(&now, &ext));
            let op = FsOp::WriteBytes { dir, base: stem(&name).to_string(), ext, bytes };
            ask_fs(model, op, Wait::Make { name }, out);
        }
        (Wait::Make { .. }, Answer::Fs(FsOutput::Created { path, stamp })) => {
            match model.vault.as_ref().and_then(|v| v.rel(&path)) {
                Some(rel) => {
                    if let Some(v) = model.vault.as_mut()
                        && !has_hidden_component(&rel)
                    {
                        v.insert(&rel, false, stamp.id);
                        model.attachments.made = true;
                    }
                    link(model, &rel);
                }
                // Outside the vault (an attachments folder with `..`): by name.
                None => link(model, file_name(&path)),
            }
        }
        (Wait::Make { name }, Answer::Fs(answer)) => failed(model, &name, answer, out),
        (_, _) => {}
    }
}

/// The file at `src` is there: linked where it is if it is the vault's,
/// else copied in.
fn found(model: &mut Model, src: String, stamp: Stamp, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let inside = vault.rel(&src).filter(|r| !r.is_empty()).or_else(|| vault.index.file_with_id(stamp.id).map(str::to_string));
    if let Some(rel) = inside {
        // A folder isn't attached (Swift: only files).
        if !vault.is_folder(&rel) {
            link(model, &rel);
        }
        return;
    }
    let Some(dir) = target_dir(model) else { return };
    let name = free_name(model, file_name(&src));
    let op = FsOp::CopyIn { src, dir, name: name.clone() };
    ask_fs(model, op, Wait::Make { name }, out);
}

/// Something couldn't be attached: a notice says why.
fn failed(model: &mut Model, name: &str, answer: FsOutput, out: &mut Out) {
    let why = match answer {
        FsOutput::Failed(why) => why,
        FsOutput::NotFound => "no such file".into(),
        other => format!("{other:?}"),
    };
    notices::show(model, &format!("Couldn’t attach “{}”: {why}", file_name(name)), out);
}

/// The link for the vault's file at `rel`, added to the head request's.
fn link(model: &mut Model, rel: &str) {
    let Some(vault) = model.vault.as_ref() else { return };
    let text = link_text(&vault.index, rel);
    if let Some(batch) = model.attachments.queue.front_mut() {
        batch.links.push(text);
    }
}

/// Two or more images at once (and nothing else): one gallery line,
/// `![](a.png, b.png)`, a name with a comma in angle brackets.
fn gallery_text(links: &[String]) -> Option<String> {
    if links.len() < 2 {
        return None;
    }
    const IMAGES: [&str; 9] = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "svg", "tiff", "heic"];
    let mut names = Vec::with_capacity(links.len());
    for l in links {
        let name = l.strip_prefix("![[")?.strip_suffix("]]")?;
        let ext = name.rsplit_once('.').map(|(_, e)| e.to_ascii_lowercase())?;
        if !IMAGES.contains(&ext.as_str()) {
            return None;
        }
        names.push(if name.contains(',') { format!("<{name}>") } else { name.to_string() });
    }
    Some(format!("![]({})", names.join(", ")))
}

/// How a note links the vault's file at `rel`: `[[Note]]` for a note (the
/// shortest name that finds it), `![[name.png]]` for anything else (the
/// vault-relative path where the name alone would find another file).
pub fn link_text(index: &VaultIndex, rel: &str) -> String {
    match index.note(rel) {
        Some(note) => format!("[[{}]]", index.link_name(note)),
        None if is_note(file_name(rel)) => format!("[[{}]]", stem(file_name(rel))),
        None => format!("![[{}]]", index.file_link_name(rel)),
    }
}

/// Where the head request's note keeps new attachments (absolute).
fn target_dir(model: &Model) -> Option<String> {
    let vault = model.vault.as_ref()?;
    let note = notes::find(model, model.attachments.queue.front()?.note)?;
    let s = &model.settings;
    Some(vault.abs(&attachments_dir(Some(&note.path), &s.attachment_location, &s.attachments_folder)))
}

/// `name`, or `stem-k3x9qa.ext` when another file of the vault has it
/// (Swift `newAttachmentURL`); the runtime adds a suffix too if the folder
/// has a file of that name the index doesn't know.
pub fn free_name(model: &mut Model, name: &str) -> String {
    let Some(index) = model.vault.as_ref().map(|v| v.index.clone()) else { return name.to_string() };
    let (st, ext) = (stem(name), paths::extension(name));
    let mut candidate = name.to_string();
    for _ in 0..TRIES {
        if !index.has_file_named(&candidate) {
            break;
        }
        let suffix = model.ids.suffix();
        candidate = if ext.is_empty() { format!("{name}-{suffix}") } else { format!("{st}-{suffix}.{ext}") };
    }
    candidate
}
