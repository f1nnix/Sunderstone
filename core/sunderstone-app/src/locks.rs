//! Private notes, from the user's side: which note is made private, opened,
//! closed, made an ordinary one again; and which are open now.
//!
//! The work is the note's own ([`crate::notes`]). A note no window shows is
//! read for it, does it, and goes. A note stays open when another takes its
//! window: its key waits here until the user closes it, another folder is
//! opened, or the app ends. The keys are only in memory.

use std::collections::HashMap;
use std::sync::Arc;

use sunderstone_lock::{Key, To, With};

use crate::Out;
use crate::capabilities::*;
use crate::ids::NoteId;
use crate::model::{Model, Reply};
use crate::notes::{self, Note};
use crate::paths;

/// What the user asked; paths are vault-relative.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum LockInput {
    /// Encrypt the note's text. It is closed at once.
    Protect { path: String, to: To },
    /// Show the text of a closed note.
    Open { path: String, with: With },
    /// Close an open note again.
    Close { path: String },
    /// Close every open note (the screen was locked).
    CloseAll,
    /// Make a private note an ordinary one. It has to be open, or be
    /// opened by what was sent just before.
    Unprotect { path: String },
}

/// The same, waiting for its turn at a note.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Ask {
    Protect(To),
    Open(With),
    Close,
    Unprotect,
    /// A note was renamed: the links to it in an open note's text. Those in
    /// a closed one can't be reached.
    Relink { old: String, new: String },
}

/// The open notes' keys, by path.
#[derive(Debug, Default)]
pub struct OpenKeys(HashMap<String, Key>);

impl OpenKeys {
    pub fn get(&self, path: &str) -> Option<&Key> {
        self.0.get(path)
    }

    fn paths(&self) -> Vec<String> {
        self.0.keys().cloned().collect()
    }

    pub fn clear(&mut self) {
        self.0.clear();
    }

    /// `from` (and what is in it) is now at `to`.
    pub fn moved(&mut self, from: &str, to: &str) {
        let moving: Vec<(String, String)> = self.0.keys().filter_map(|p| Some((p.clone(), paths::remap(p, from, to)?))).collect();
        for (old, new) in moving {
            if let Some(key) = self.0.remove(&old) {
                self.0.insert(new, key);
            }
        }
    }

    /// `path` (and what is in it) is gone.
    pub fn removed(&mut self, path: &str) {
        self.0.retain(|p, _| !paths::is_under(p, path));
    }
}

pub fn input(model: &mut Model, mut input: LockInput, out: &mut Out) {
    if let LockInput::Protect { path, .. } | LockInput::Open { path, .. } | LockInput::Close { path } | LockInput::Unprotect { path } = &mut input
        && let Some(v) = &model.vault
    {
        *path = v.index.spelled(path).to_string();
    }
    match input {
        LockInput::Protect { path, to } => ask(model, path, Ask::Protect(to), out),
        LockInput::Open { path, with } => ask(model, path, Ask::Open(with), out),
        LockInput::Close { path } => ask(model, path, Ask::Close, out),
        LockInput::Unprotect { path } => ask(model, path, Ask::Unprotect, out),
        LockInput::CloseAll => {
            for path in model.open_keys.paths() {
                ask(model, path, Ask::Close, out);
            }
        }
    }
}

/// Links to `old` say `new` now, in the open notes' texts too.
pub fn relink(model: &mut Model, old: &str, new: &str, out: &mut Out) {
    for path in model.open_keys.paths() {
        ask(model, path, Ask::Relink { old: old.into(), new: new.into() }, out);
    }
}

fn ask(model: &mut Model, path: String, ask: Ask, out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    if let Some(note) = model.notes.iter_mut().find(|n| n.root == root && n.path == path && !n.discarded) {
        let id = note.id;
        note.ask_lock(ask);
        notes::kick(model, id, out);
        return keep(model, id);
    }
    if ask == Ask::Close {
        // Nobody has its text: only the key goes.
        return forget(model, &path);
    }
    let abs = paths::join(&root, &path);
    out.fs(FsOp::Read { path: abs }, move |o| Reply::ToLock { path, root, ask, out: o });
}

/// The note no window shows was read: it does what was asked, and goes
/// once it's done (`notes::cleanup`).
pub fn read(model: &mut Model, path: String, root: String, asked: Ask, answer: FsOutput, out: &mut Out) {
    if model.vault.as_ref().is_none_or(|v| v.root != root) {
        return;
    }
    if model.notes.iter().any(|n| n.root == root && n.path == path && !n.discarded) {
        return ask(model, path, asked, out);
    }
    let FsOutput::Read(file) = answer else { return };
    let mut note = Note::new(model.ids.note(), &root, &path, file, None);
    if let (true, Some(key)) = (note.is_closed(), model.open_keys.get(&path)) {
        note.ask_lock(Ask::Open(With::Key(key.clone())));
    }
    note.ask_lock(asked);
    let id = note.id;
    model.notes.push(note);
    notes::kick(model, id, out);
}

/// Note `id` was opened or closed: its key is kept, or forgotten.
pub fn keep(model: &mut Model, id: NoteId) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.as_str()) else { return };
    let Some(note) = notes::find(model, id).filter(|n| n.root == root && !n.discarded) else { return };
    match note.key().cloned() {
        Some(key) => {
            let path = note.path.clone();
            model.open_keys.0.insert(path, key);
        }
        // Being opened with the key it had: it isn't closed.
        None if note.is_locking() => {}
        None => {
            let path = note.path.clone();
            forget(model, &path);
        }
    }
}

fn forget(model: &mut Model, path: &str) {
    if model.open_keys.0.remove(path).is_some() && model.corpus.private(path).is_some() {
        Arc::make_mut(&mut model.corpus).set_private(path, Some(false));
    }
}
