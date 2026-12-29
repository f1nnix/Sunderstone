//! Keeping open notes and their files in sync (Swift `NoteSync`,
//! docs/spec-editor.md §7), with the editor's text living in the shell.
//!
//! Invariants:
//! * `base` is the last text the editor and the file agreed on.
//! * Nothing is written over a version of the file the core has not seen:
//!   every write carries the stamp it expects (`FsOp::Write { expect }`);
//!   if the file changed, the runtime answers `Changed`, the core reads it
//!   and merges it in (compare-and-swap).
//! * When both sides changed the same lines, the editor keeps the user's
//!   text and the other version is saved next to the note before anything
//!   is overwritten. If that copy cannot be written, nothing is overwritten.
//! * External changes reach the editor as minimal edits (`Content`), so
//!   its caret stays put and the change can be undone.
//!
//! The editor protocol. The shell's editor hands its text over with
//! [`EditorInput::TextChanged`] (on autosave, before the note changes, and
//! on quit), saying which [`Content::version`] its text derives from (the
//! last it loaded or applied). When the core replaces the text (a change on
//! disk, a merge), it bumps the version with edits that apply on top of
//! version [`Content::edits_from`]: the text the editor has if it loaded or
//! applied that version and hasn't changed since (or handed its text over
//! since, saying that version). Such an editor applies the edits (and sends
//! `Applied`); any other sends its text instead, with the version it last
//! applied, and the core merges the two (base: the text those edits started
//! from) and answers with a new version whose edits apply to the text just
//! sent (`edits_from` is the version that text derives from).
//!
//! Versions the editor hasn't acknowledged yet (`Applied`, or a hand-over
//! that saw them) compose: a second change before the editor took the
//! first makes one version whose edits go from the same `edits_from` to the
//! newest text, so an editor that missed a version in between still
//! applies, and a caret asked for rides along through the later edits.
//!
//! The core edits a note itself for some commands (the Daily Notes
//! plugin's Extract to Page and New Block): such a version may carry a
//! caret ([`Content::caret`]) for the editor to put once it has applied the
//! edits. The commands that need the editor's selection come as
//! [`EditorInput::Run`], with the editor's text.
//!
//! Private notes. In the file such a note is its front matter and one block
//! with the rest, encrypted ([`sunderstone_lock`]). While it is closed the
//! core and the editor have the front matter alone, and a save puts it back
//! over the block as that was. Opened, `text` and `base` are the whole text,
//! so merging works as for any note, and only what goes to the disk is
//! encrypted: the note itself, and a conflict's copy. What is asked of the
//! lock waits its turn among the note's file work ([`crate::locks::Ask`]).

use std::collections::VecDeque;
use std::sync::Arc;

use crate::attachments::{self, Attached, Attachment};
use crate::capabilities::*;
use sunderstone_lock::{self as lock, Fail, Hidden, Key, Kind, To, With};

use crate::ids::NoteId;
use crate::locks::{self, Ask};
use crate::merge::{self, Reconcile, TextEdit};
use crate::model::{Model, Reply};
use crate::paths::{self, extension, file_name, parent, stem, utf16_len};
use crate::{Out, vault, windows};

/// How many unacknowledged versions a note remembers.
const OUTSTANDING: usize = 32;

/// Something wrong with the note, shown as a banner over it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Issue {
    /// Both sides changed the same lines. The editor kept the user's text;
    /// the other version was saved as `copy` (vault-relative).
    Conflict { copy: String },
    /// The file was deleted on disk while the note had unsaved changes.
    Deleted,
    SaveFailed(String),
    /// Not valid UTF-8: shown, never written back.
    ReadOnly,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum BannerAction {
    /// Conflict: open the other version.
    OpenOther,
    /// Conflict: take the other version's text (and trash the copy).
    UseOther,
    Dismiss,
    /// Deleted: write the note again.
    SaveAgain,
    /// Deleted: drop the unsaved text and close the note.
    Discard,
    /// Save failed: try again.
    Retry,
}

impl BannerAction {
    pub fn label(self) -> &'static str {
        match self {
            BannerAction::OpenOther => "Open Other",
            BannerAction::UseOther => "Use Other",
            BannerAction::Dismiss => "Dismiss",
            BannerAction::SaveAgain => "Save Again",
            BannerAction::Discard => "Discard",
            BannerAction::Retry => "Retry",
        }
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum BannerSymbol {
    /// exclamationmark.triangle.fill, yellow.
    Warning,
    /// trash.fill.
    Trash,
    /// lock.fill.
    Lock,
}

impl Issue {
    /// The banner's text.
    pub fn message(&self) -> String {
        match self {
            Issue::Conflict { copy } => format!(
                "Changed on disk while you were editing. Yours is kept; theirs is in “{}”.",
                stem(file_name(copy))
            ),
            Issue::Deleted => "This note was deleted on disk. Your unsaved text is still here.".into(),
            Issue::SaveFailed(why) => format!("Couldn’t save: {why}"),
            Issue::ReadOnly => "This file isn’t UTF-8 text, so it’s read-only to avoid damaging it.".into(),
        }
    }

    pub fn actions(&self) -> &'static [BannerAction] {
        match self {
            Issue::Conflict { .. } => &[BannerAction::OpenOther, BannerAction::UseOther, BannerAction::Dismiss],
            Issue::Deleted => &[BannerAction::SaveAgain, BannerAction::Discard],
            Issue::SaveFailed(_) => &[BannerAction::Retry],
            Issue::ReadOnly => &[],
        }
    }

    pub fn symbol(&self) -> BannerSymbol {
        match self {
            Issue::Conflict { .. } | Issue::SaveFailed(_) => BannerSymbol::Warning,
            Issue::Deleted => BannerSymbol::Trash,
            Issue::ReadOnly => BannerSymbol::Lock,
        }
    }
}

/// How the text of a version reached the core.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ContentKind {
    /// The note was (re)loaded: the editor takes `text` whole, no undo.
    Load,
    /// The core changed the text: `edits` turn the previous text into it.
    Edit,
}

#[derive(Clone, Debug)]
pub struct Content {
    /// Bumped whenever the core gives the editor new text.
    pub version: u64,
    pub kind: ContentKind,
    /// For `Edit`: the version `edits` apply on top of. An editor applies
    /// them iff the version it last loaded or applied (or handed its text
    /// over with) is this one and it hasn't changed since. For `Load`: the
    /// version itself.
    pub edits_from: u64,
    /// For `Edit`: UTF-16 ranges of the text of version `edits_from` (as
    /// the editor has it), in order.
    pub edits: Arc<Vec<TextEdit>>,
    /// Where the caret goes (UTF-16) once this version is shown (loaded, or
    /// its edits applied), if asked; else the editor's default (after the
    /// front matter on a load; where it was after edits).
    pub caret: Option<u32>,
}

/// A banner action that waits for the note's file work to end.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum Asked {
    SaveAgain,
    UseOther,
}

/// What the note is waiting for from the runtime.
#[derive(Debug)]
enum Io {
    Idle,
    /// Checking: is the stamp still ours?
    Stat,
    /// Reading to merge.
    Read,
    Write { text: Arc<String>, state: Written },
    /// A conflict: asking the time for the copy's name.
    Time { theirs: Theirs },
    /// A conflict: writing the other version next to the note.
    Copy { theirs: Theirs },
    /// Use Other: reading the conflict copy.
    Other { copy: String },
    /// Something is being encrypted or opened.
    Lock(Locking),
}

/// What a write leaves the note.
#[derive(Debug)]
enum Written {
    /// As it was; the block a private one has in the file now.
    AsWas(Option<Arc<String>>),
    /// Private from now on.
    Protected { block: Arc<String>, key: Key, to: To },
    /// Not private any more.
    Bare,
}

/// What is being encrypted or opened, and why.
#[derive(Debug)]
enum Locking {
    /// The note becomes private.
    Protect { text: Arc<String>, to: To },
    /// A save of an open note.
    Save { text: Arc<String>, expect: Option<Stamp> },
    /// The user opens the note.
    Open,
    /// The file of an open note changed.
    Theirs { front: String, block: String, raw: Arc<String> },
    /// The other version, before it's kept beside the note.
    Copy { theirs: Arc<String> },
    /// Use Other: the copy was private too.
    Other { copy: String, front: String },
}

/// The other side of a merge.
#[derive(Clone, Debug)]
struct Theirs {
    text: Arc<String>,
    /// The file as it was on disk, if that is where it's from: a private
    /// note's copy is kept as it was, encrypted.
    raw: Option<Arc<String>>,
}

/// What a private note has beside its text.
#[derive(Debug)]
pub struct Private {
    pub kind: Kind,
    /// The encrypted text as the file has it.
    block: Arc<String>,
    /// Open: the text `block` holds, front matter aside. Unchanged, it
    /// needn't be encrypted again.
    sealed: Arc<String>,
    /// Open: what the next text is encrypted with.
    key: Option<Key>,
}

impl Private {
    fn closed(block: &str) -> Private {
        Private { kind: lock::kind(block), block: Arc::new(block.to_string()), sealed: Arc::default(), key: None }
    }

    pub fn is_open(&self) -> bool {
        self.key.is_some()
    }

    /// The block for `text`, if the file's still holds it.
    fn block_of(&self, text: &str) -> Option<Arc<String>> {
        (!self.is_open() || body(text) == body(&self.sealed)).then(|| self.block.clone())
    }
}

/// A note's text without its front matter.
fn body(text: &str) -> &str {
    &text[lock::front(text).len()..]
}

/// A note's text put together again.
fn join(front: &str, body: &str) -> String {
    let gap = if front.is_empty() || front.ends_with('\n') || body.is_empty() { "" } else { "\n" };
    format!("{front}{gap}{body}")
}

/// One open note.
#[derive(Debug)]
pub struct Note {
    pub id: NoteId,
    /// The vault it belongs to (a note keeps saving there when another opens).
    pub root: String,
    /// Vault-relative, with extension.
    pub path: String,
    /// The last text the editor and the file agreed on (the merge base).
    pub base: Arc<String>,
    /// The editor's text as far as the core knows.
    pub text: Arc<String>,
    /// The file's stamp when `base` was read or written; `None` until known.
    pub stamp: Option<Stamp>,
    pub format: TextFormat,
    pub read_only: bool,
    pub issue: Option<Issue>,
    pub content: Content,
    /// Versions the editor may not have applied: (version, the text of the
    /// version before it, which the editor has if it applied that one).
    outstanding: VecDeque<(u64, Arc<String>)>,
    /// The version `text` derives from as the editor has it: the newest
    /// version, or the one a hand-over said.
    synced: u64,
    /// The text `content.edits` apply to (that of `content.edits_from`).
    edits_base: Arc<String>,
    io: Io,
    op: u64,
    pub want_save: bool,
    pub want_check: bool,
    /// Save Again or Use Other, clicked while a check was under way: done
    /// once it ends (a banner button never goes unheard).
    asked: Option<Asked>,
    /// The file is gone from its path; the next scan decides.
    pub missing: bool,
    /// A rename or trash of it (or its folder) is under way: no writes.
    pub frozen: bool,
    /// Closed without saving (Discard, trashed): dropped when idle.
    pub discarded: bool,
    trash_after_write: Option<String>,
    /// The other version to keep before writing ours (a rebase conflict).
    pending_copy: Option<Arc<String>>,
    resolving: Option<Resolving>,
    /// The latest answers to the editor's attach requests (at most
    /// `attachments::KEPT`), oldest first.
    pub attached: Vec<Attached>,
    /// The editor's selection as it last said (`EditorInput::Select`):
    /// anchor and head, UTF-16 offsets of its text. For agents
    /// (`app.state`); the core decides nothing by it.
    pub selection: Option<(u32, u32)>,
    /// The editor has text it hasn't handed over yet (`EditorInput::Edited`
    /// came after the last hand-over or load).
    pub typing: bool,
    /// The note is private.
    pub private: Option<Private>,
    /// What was asked of its lock, in order.
    locks: VecDeque<Ask>,
    /// Why it last stayed closed, and how many times it did.
    pub refused: Option<Fail>,
    pub refusals: u64,
    /// The file isn't what the note is, though the texts are the same.
    must_write: bool,
}

/// Looking for a missing note by its contents among notes of its name.
#[derive(Debug)]
struct Resolving {
    pending: usize,
    matches: Vec<String>,
}

impl Note {
    pub fn new(id: NoteId, root: &str, path: &str, file: NoteFile, caret: Option<u32>) -> Note {
        let (private, text) = match lock::parts(&file.text) {
            Some(p) => (Some(Private::closed(p.block)), p.front.to_string()),
            None => (None, file.text),
        };
        let text = Arc::new(text);
        Note {
            id,
            root: root.to_string(),
            path: path.to_string(),
            base: text.clone(),
            edits_base: text.clone(),
            text,
            stamp: Some(file.stamp),
            format: file.format,
            read_only: file.lossy,
            issue: file.lossy.then_some(Issue::ReadOnly),
            content: Content { version: 1, kind: ContentKind::Load, edits_from: 1, edits: Arc::new(Vec::new()), caret },
            outstanding: VecDeque::new(),
            synced: 1,
            io: Io::Idle,
            op: 0,
            want_save: false,
            want_check: false,
            asked: None,
            missing: false,
            frozen: false,
            discarded: false,
            trash_after_write: None,
            pending_copy: None,
            typing: false,
            resolving: None,
            attached: Vec::new(),
            selection: None,
            private,
            locks: VecDeque::new(),
            refused: None,
            refusals: 0,
            must_write: false,
        }
    }

    pub fn abs(&self) -> String {
        paths::join(&self.root, &self.path)
    }

    /// The editor has text the file hasn't.
    pub fn dirty(&self) -> bool {
        self.must_write || !Arc::ptr_eq(&self.base, &self.text) && *self.base != *self.text
    }

    /// Private, and its text isn't here.
    pub fn is_closed(&self) -> bool {
        self.private.as_ref().is_some_and(|p| !p.is_open())
    }

    /// The key of an open private note.
    pub fn key(&self) -> Option<&Key> {
        self.private.as_ref()?.key.as_ref()
    }

    /// Something was asked of its lock and isn't done.
    pub fn is_locking(&self) -> bool {
        !self.locks.is_empty() || matches!(self.io, Io::Lock(Locking::Protect { .. } | Locking::Open) | Io::Write { state: Written::Protected { .. } | Written::Bare, .. })
    }

    /// What anyone but its editor may see of the text: of a private note
    /// the front matter, open or not.
    pub fn public(&self) -> Arc<String> {
        match self.private {
            Some(_) => Arc::new(lock::front(&self.text).to_string()),
            None => self.text.clone(),
        }
    }

    /// `raw` is the file the note was last read from or written to.
    fn is_file(&self, raw: &str) -> bool {
        match (&self.private, lock::parts(raw)) {
            (None, None) => *raw == **self.base,
            (Some(p), Some(f)) => *f.block == **p.block && f.front == lock::front(&self.base),
            _ => false,
        }
    }

    /// Nothing under way and nothing asked for.
    pub fn settled(&self) -> bool {
        matches!(self.io, Io::Idle)
            && !self.want_save
            && !self.want_check
            && self.asked.is_none()
            && self.resolving.is_none()
            && self.pending_copy.is_none()
            && self.locks.is_empty()
    }

    /// A write (or the copy before one) is under way.
    pub fn writing(&self) -> bool {
        matches!(self.io, Io::Write { .. } | Io::Time { .. } | Io::Copy { .. } | Io::Lock(Locking::Protect { .. } | Locking::Save { .. } | Locking::Copy { .. }))
    }

    /// The note can be written now (not read-only, not deleted, not discarded).
    fn writable(&self) -> bool {
        !self.read_only && !self.discarded && self.issue != Some(Issue::Deleted)
    }

    /// The newest version is an `Edit` the editor hasn't acknowledged, and
    /// no hand-over came since: the next one composes with it.
    fn composable(&self) -> bool {
        self.content.kind == ContentKind::Edit
            && self.synced == self.content.version
            && self.outstanding.back().is_some_and(|(v, _)| *v == self.content.version)
    }

    /// A new version: remembered until the editor acknowledges it.
    fn bump(&mut self) {
        self.content.version += 1;
        self.outstanding.push_back((self.content.version, self.text.clone()));
        while self.outstanding.len() > OUTSTANDING {
            self.outstanding.pop_front();
        }
        self.content.kind = ContentKind::Edit;
    }

    /// The editor gets new text, as edits on top of the version it has (or
    /// of the unacknowledged version's own base: see the module's docs).
    fn replace(&mut self, new: Arc<String>) {
        if *new == *self.text {
            return;
        }
        let step = merge::edits(&self.text, &new);
        let compose = self.composable();
        self.bump();
        if compose {
            self.content.edits = Arc::new(merge::edits(&self.edits_base, &new));
            self.content.caret = self.content.caret.map(|c| map_offset(c, &step));
        } else {
            self.edits_base = self.text.clone();
            self.content.edits_from = self.synced;
            self.content.edits = Arc::new(step);
            self.content.caret = None;
        }
        self.text = new;
        self.synced = self.content.version;
    }

    /// A version with no new edits (a caret to put).
    fn touch(&mut self) {
        let compose = self.composable();
        self.bump();
        if !compose {
            self.edits_base = self.text.clone();
            self.content.edits_from = self.synced;
            self.content.edits = Arc::new(Vec::new());
        }
        self.content.caret = None;
        self.synced = self.content.version;
    }

    /// The editor loads `text` whole, in place of what it has. What it
    /// typed on top of that and hasn't handed over yet is merged in when it
    /// comes ([`text_changed`]).
    fn load(&mut self, text: Arc<String>) {
        self.content.version += 1;
        self.content.kind = ContentKind::Load;
        self.content.edits_from = self.content.version;
        self.content.edits = Arc::new(Vec::new());
        self.content.caret = None;
        self.outstanding.push_back((self.content.version, self.text.clone()));
        self.edits_base = text.clone();
        self.synced = self.content.version;
        self.selection = None;
        self.text = text;
    }

    /// A new editor shows the note: it loads the text whole.
    pub fn reload(&mut self) {
        self.content.version += 1;
        self.content.kind = ContentKind::Load;
        self.content.edits_from = self.content.version;
        self.content.edits = Arc::new(Vec::new());
        self.outstanding.clear();
        self.edits_base = self.text.clone();
        self.synced = self.content.version;
        self.typing = false;
    }

    fn fs(&mut self, op: FsOp, io: Io, out: &mut Out) {
        self.op += 1;
        self.io = io;
        let (id, n) = (self.id, self.op);
        out.fs(op, move |o| Reply::Note(id, NoteReply { op: n, answer: NoteAnswer::Fs(o) }));
    }

    fn lock(&mut self, op: LockOp, what: Locking, out: &mut Out) {
        self.op += 1;
        self.io = Io::Lock(what);
        let (id, n) = (self.id, self.op);
        out.lock(op, move |o| Reply::Note(id, NoteReply { op: n, answer: NoteAnswer::Lock(o) }));
    }

    fn start_check(&mut self, out: &mut Out) {
        match self.stamp {
            Some(_) => self.fs(FsOp::Stat { path: self.abs() }, Io::Stat, out),
            None => self.start_read(out),
        }
    }

    fn start_read(&mut self, out: &mut Out) {
        self.fs(FsOp::Read { path: self.abs() }, Io::Read, out);
    }

    fn start_write(&mut self, expect: Option<Stamp>, out: &mut Out) {
        let text = self.text.clone();
        let Some(p) = &self.private else {
            return self.write((*text).clone(), text, Written::AsWas(None), expect, out);
        };
        match (p.block_of(&text), p.key.clone()) {
            (Some(block), _) => self.write(lock::compose(lock::front(&text), &block), text, Written::AsWas(Some(block)), expect, out),
            (None, Some(key)) => self.lock(LockOp::Relock { text: Hidden::from(body(&text)), key }, Locking::Save { text, expect }, out),
            // A closed note always has its block.
            (None, None) => {}
        }
    }

    /// Writes `raw`, the file of `text`.
    fn write(&mut self, raw: String, text: Arc<String>, state: Written, expect: Option<Stamp>, out: &mut Out) {
        let op = FsOp::Write { path: self.abs(), text: raw, format: self.format, expect };
        self.fs(op, Io::Write { text, state }, out);
    }

    fn start_conflict(&mut self, theirs: Theirs, out: &mut Out) {
        if let (None, Some(key)) = (&theirs.raw, self.key().cloned()) {
            return self.lock(LockOp::Relock { text: Hidden::from(body(&theirs.text)), key }, Locking::Copy { theirs: theirs.text }, out);
        }
        let theirs = match (&self.private, theirs) {
            (Some(p), Theirs { text, raw: None }) => Theirs { raw: Some(Arc::new(lock::compose(lock::front(&text), &p.block))), text },
            (_, theirs) => theirs,
        };
        self.op += 1;
        self.io = Io::Time { theirs };
        let (id, n) = (self.id, self.op);
        out.time(TimeOp::Now, move |o| Reply::Note(id, NoteReply { op: n, answer: NoteAnswer::Time(o) }));
    }

    /// A banner action: now, or once the file work under way ends.
    fn ask(&mut self, what: Asked, out: &mut Out) {
        self.asked = Some(what);
        self.kick(out);
    }

    /// Deleted: write the note again.
    fn save_again(&mut self, out: &mut Out) {
        if self.issue != Some(Issue::Deleted) {
            return;
        }
        self.issue = None;
        self.missing = false;
        self.stamp = None;
        if !self.read_only {
            self.start_write(None, out);
        }
    }

    /// Conflict: read the other version to take its text.
    fn use_other(&mut self, out: &mut Out) {
        let Some(Issue::Conflict { copy }) = self.issue.clone() else { return };
        let path = paths::join(&self.root, &copy);
        self.fs(FsOp::Read { path }, Io::Other { copy }, out);
    }

    /// Starts what is asked for, if nothing is under way.
    fn kick(&mut self, out: &mut Out) {
        if self.frozen || !matches!(self.io, Io::Idle) {
            return;
        }
        if self.discarded {
            self.want_save = false;
            self.want_check = false;
            self.asked = None;
            return;
        }
        match self.asked.take() {
            Some(Asked::SaveAgain) => return self.save_again(out),
            Some(Asked::UseOther) => return self.use_other(out),
            None => {}
        }
        if let Some(theirs) = self.pending_copy.take() {
            return self.start_conflict(Theirs { text: theirs, raw: None }, out);
        }
        if self.want_check {
            self.want_check = false;
            return self.start_check(out);
        }
        if self.turn_key(out) {
            return;
        }
        if self.want_save {
            self.want_save = false;
            if !self.dirty() || !self.writable() {
                return;
            }
            match self.stamp {
                Some(stamp) => self.start_write(Some(stamp), out),
                None => {
                    // Not sure what is on disk (a blocked merge): read first.
                    self.want_save = true;
                    self.start_read(out);
                }
            }
        }
    }

    /// Asks something of the note's lock.
    pub fn ask_lock(&mut self, ask: Ask) {
        self.locks.push_back(ask);
    }

    /// The next thing asked of the lock; false if there is nothing to wait
    /// for (a save may go first).
    fn turn_key(&mut self, out: &mut Out) -> bool {
        while let Some(ask) = self.locks.pop_front() {
            match (ask, self.private.as_ref().map(Private::is_open)) {
                (Ask::Close, Some(true)) => {
                    if self.dirty() && self.writable() {
                        self.locks.push_front(Ask::Close);
                        self.want_save = true;
                        return false;
                    }
                    // Text that can't be saved stays where the user sees it.
                    if !self.dirty() {
                        self.close();
                    }
                }
                (Ask::Open(with), Some(false)) => {
                    let Some(p) = &self.private else { continue };
                    let block = (*p.block).clone();
                    self.refused = None;
                    self.lock(LockOp::Open { block, with }, Locking::Open, out);
                    return true;
                }
                (ask @ (Ask::Protect(_) | Ask::Unprotect), _) if self.stamp.is_none() => {
                    // Not sure what is on disk: read first.
                    self.locks.push_front(ask);
                    self.start_read(out);
                    return true;
                }
                (Ask::Protect(to), None) if self.writable() => {
                    // Never written as it is first, even with text to save.
                    self.want_save = false;
                    let text = self.text.clone();
                    self.lock(LockOp::Lock { text: Hidden::from(body(&text)), to: to.clone() }, Locking::Protect { text, to }, out);
                    return true;
                }
                (Ask::Relink { old, new }, Some(true)) if self.writable() => {
                    if let Some(text) = crate::index::rewrite_links(&self.text, &old, &new) {
                        self.replace(Arc::new(text));
                        self.want_save = true;
                    }
                }
                (Ask::Unprotect, Some(true)) if self.writable() => {
                    self.want_save = false;
                    let text = self.text.clone();
                    self.write((*text).clone(), text, Written::Bare, self.stamp, out);
                    return true;
                }
                // Done already, or it can't be.
                _ => {}
            }
        }
        false
    }

    /// The text goes: the editor gets the front matter, and nothing here
    /// remembers the rest.
    fn close(&mut self) {
        let front = Arc::new(lock::front(&self.text).to_string());
        self.private = self.private.take().map(|p| Private::closed(&p.block));
        self.turn(front);
        for (_, text) in &mut self.outstanding {
            *text = Arc::new(lock::front(text).to_string());
        }
    }

    /// The text comes: `text` is what was encrypted.
    pub fn opened(&mut self, text: &str, key: Key) {
        let base = Arc::new(join(lock::front(&self.base), text));
        let now = if self.dirty() { Arc::new(join(lock::front(&self.text), text)) } else { base.clone() };
        if let Some(p) = &mut self.private {
            p.key = Some(key);
            p.sealed = base.clone();
        }
        self.refused = None;
        self.base = base;
        self.load(now);
    }

    /// The note is `text` now, on disk and in the editor.
    fn turn(&mut self, text: Arc<String>) {
        self.base = text.clone();
        self.pending_copy = None;
        self.load(text);
    }

    /// The file as read now, brought in (Swift `NoteSync.check`).
    fn took(&mut self, file: NoteFile, out: &mut Out) {
        let halves = lock::parts(&file.text).map(|p| (p.front.to_string(), p.block.to_string()));
        if self.typing && !self.dirty() && self.stamp.is_some() && halves.is_some() != self.private.is_some() {
            // The editor would lose what it hasn't handed over: the next
            // check finds the file changed again.
            return;
        }
        self.stamp = Some(file.stamp);
        self.format = file.format;
        self.missing = false;
        if file.lossy && !self.read_only {
            self.read_only = true;
            self.issue = Some(Issue::ReadOnly);
        }
        if self.issue == Some(Issue::Deleted) {
            // The file came back.
            self.issue = None;
        }
        let raw = Arc::new(file.text);
        match (self.private.as_mut(), halves) {
            (None, None) => self.merge_in(Theirs { text: raw, raw: None }, out),
            (None, Some((front, block))) => {
                // Made private elsewhere.
                if self.dirty() {
                    return self.start_conflict(Theirs { text: Arc::new(front), raw: Some(raw) }, out);
                }
                self.private = Some(Private::closed(&block));
                self.close();
                self.turn(Arc::new(front));
            }
            (Some(p), Some((front, block))) => {
                if *p.block == block {
                    let text = Arc::new(join(&front, body(&p.sealed)));
                    return self.merge_in(Theirs { text, raw: Some(raw) }, out);
                }
                match p.key.clone() {
                    Some(key) => self.lock(LockOp::Open { block: block.clone(), with: With::Key(key) }, Locking::Theirs { front, block, raw }, out),
                    None => {
                        *p = Private::closed(&block);
                        self.merge_in(Theirs { text: Arc::new(front), raw: Some(raw) }, out);
                    }
                }
            }
            (Some(p), None) => {
                // Not private any more, elsewhere.
                let closed = !p.is_open();
                self.private = None;
                if closed {
                    let text = merge::merge(&self.base, &self.text, &raw).map_or_else(|| raw.clone(), Arc::new);
                    self.want_save = *text != *raw;
                    self.load(text);
                    self.base = raw;
                } else {
                    self.merge_in(Theirs { text: raw, raw: None }, out);
                }
            }
        }
    }

    /// The other side's text into the note.
    fn merge_in(&mut self, theirs: Theirs, out: &mut Out) {
        if *theirs.text == *self.base {
            return;
        }
        let other = theirs.text.clone();
        match merge::reconcile(&self.base, &self.text, &other) {
            Reconcile::Nothing => {
                self.base = if *other == *self.text { self.text.clone() } else { other };
            }
            Reconcile::TakeTheirs => {
                self.replace(other);
                self.base = self.text.clone();
            }
            Reconcile::Merged(text) => {
                // Put the combined text on disk right away; theirs is safe in the base.
                self.replace(Arc::new(text));
                self.base = other;
                self.want_save = true;
            }
            Reconcile::Conflict => self.start_conflict(theirs, out),
        }
    }

    /// Something was encrypted or opened.
    fn unlocked(&mut self, what: Locking, answer: LockOutput, out: &mut Out) {
        match (what, answer) {
            (Locking::Protect { text, to }, LockOutput::Locked { block, key }) => {
                let raw = lock::compose(lock::front(&text), &block);
                self.write(raw, text, Written::Protected { block: Arc::new(block), key, to }, self.stamp, out);
            }
            (Locking::Save { text, expect }, LockOutput::Locked { block, .. }) => {
                let raw = lock::compose(lock::front(&text), &block);
                self.write(raw, text, Written::AsWas(Some(Arc::new(block))), expect, out);
            }
            (Locking::Copy { theirs }, LockOutput::Locked { block, .. }) => {
                let raw = Arc::new(lock::compose(lock::front(&theirs), &block));
                self.start_conflict(Theirs { text: theirs, raw: Some(raw) }, out);
            }
            (Locking::Protect { .. } | Locking::Save { .. } | Locking::Copy { .. }, answer) => {
                let why = match answer {
                    LockOutput::Failed(why) => why,
                    _ => "unexpected answer".into(),
                };
                self.locks.clear();
                self.issue = Some(Issue::SaveFailed(why));
            }
            (Locking::Open, LockOutput::Opened { text, key }) => self.opened(text.as_str(), key),
            (Locking::Open, answer) => {
                self.refused = Some(match answer {
                    LockOutput::Closed(why) => why,
                    _ => Fail::Damaged,
                });
                self.refusals += 1;
                self.locks.clear();
            }
            (Locking::Theirs { front, block, raw }, LockOutput::Opened { text, .. }) => {
                let text = Arc::new(join(&front, text.as_str()));
                if let Some(p) = &mut self.private {
                    p.block = Arc::new(block);
                    p.sealed = text.clone();
                }
                self.merge_in(Theirs { text, raw: Some(raw) }, out);
            }
            (Locking::Theirs { front, block, raw }, _) => {
                // Encrypted anew elsewhere, for another password: this key
                // is of no use for it.
                if self.dirty() || self.typing {
                    self.start_conflict(Theirs { text: Arc::new(front), raw: Some(raw) }, out);
                } else {
                    self.private = Some(Private::closed(&block));
                    self.close();
                    self.turn(Arc::new(front));
                }
            }
            (Locking::Other { copy, front }, LockOutput::Opened { text, .. }) => self.take_other(join(&front, text.as_str()), copy),
            (Locking::Other { copy, .. }, _) => self.no_other(&copy),
        }
    }

    /// Use Other: `text` is the copy's.
    fn take_other(&mut self, text: String, copy: String) {
        self.replace(Arc::new(text));
        self.issue = None;
        self.trash_after_write = Some(copy);
        self.want_save = true;
    }

    fn no_other(&mut self, copy: &str) {
        self.issue = Some(Issue::SaveFailed(format!("Couldn’t read {}", paths::join(&self.root, copy))));
    }
}

// ----- input from the editor ------------------------------------------------------

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EditorInput {
    /// The editor's whole text, derived from version `seen` of the core's.
    /// Sent on autosave (the shell debounces typing, 600 ms on the Mac),
    /// before the window shows another note, and on quit.
    TextChanged { text: String, seen: u64 },
    /// The editor's text changed since it last loaded, applied or handed
    /// over: sent at the first such edit, the text follows on autosave. A
    /// file deleted on disk in between keeps the note open with its banner
    /// instead of closing it (the text the core has may look saved).
    Edited,
    /// The editor applied `version`'s edits.
    Applied { version: u64 },
    /// A banner button.
    Banner(BannerAction),
    /// Run a core command on the editor's text and selection: the core
    /// commands whose context is `Editor` (`list.copy-link`, the Daily Notes
    /// plugin's `daily.extract-block`) from menus and keys, and any core
    /// command a `run_request` names (the palette's; New Block's when today's
    /// note is open in this editor). With the editor's whole text
    /// (derived from version `seen`, as `TextChanged`) and its selection
    /// (UTF-16 offsets; `anchor == head` for a caret). The text is taken
    /// first; the command's change comes back as an `Edit` version.
    Run { command: String, text: String, seen: u64, anchor: u32, head: u32 },
    /// Files or image bytes pasted or dropped on the editor (see
    /// [`attachments`]): the links to insert come back in the note's
    /// [`crate::view::NoteView::attached`] with `request` (the editor's own
    /// number for it), where the editor puts them in.
    Attach { request: u64, items: Vec<Attachment> },
    /// The editor's selection moved (UTF-16 offsets of its text; `anchor ==
    /// head` for a caret). The shell sends it when the selection settles
    /// (debounced), so agents can ask what the user selected (`app.state`).
    Select { anchor: u32, head: u32 },
}

pub fn input(model: &mut Model, id: NoteId, input: EditorInput, out: &mut Out) {
    match input {
        EditorInput::TextChanged { text, seen } => text_changed(model, id, text, seen, out),
        EditorInput::Run { command, text, seen, anchor, head } => {
            text_changed(model, id, text.clone(), seen, out);
            if let Some(note) = find_mut(model, id) {
                note.selection = Some((anchor, head));
            }
            // The text the selection is in must be what the core has (not a
            // merge with a version the editor hadn't seen yet).
            let synced = find(model, id).is_some_and(|n| !n.read_only && !n.discarded && *n.text == text);
            if !synced || windows::window_of(model, id).is_none() {
                return out.platform(PlatformOp::Beep);
            }
            if command == "list.copy-link" {
                crate::commands::note_recent(model, &command);
                let (base, path) = match find(model, id) {
                    Some(n) => (n.text.clone(), n.path.clone()),
                    None => return,
                };
                let at = crate::paths::byte_at_utf16(&base, head);
                crate::blocks::copy_link(model, id, &base, &path, at, out);
            } else if !crate::plugins::run_in_editor(model, id, &command, anchor, head, out) {
                crate::commands::run(model, &command, crate::commands::Source::Api, out);
            }
        }
        EditorInput::Applied { version } => {
            if let Some(note) = find_mut(model, id) {
                note.outstanding.retain(|(v, _)| *v > version);
            }
        }
        EditorInput::Banner(action) => banner(model, id, action, out),
        EditorInput::Attach { request, items } => attachments::attach(model, id, request, items),
        EditorInput::Select { anchor, head } => {
            if let Some(note) = find_mut(model, id) {
                note.selection = Some((anchor, head));
            }
        }
        EditorInput::Edited => {
            if let Some(note) = find_mut(model, id) {
                note.typing = true;
            }
        }
    }
}

fn text_changed(model: &mut Model, id: NoteId, text: String, seen: u64, out: &mut Out) {
    let Some(note) = find_mut(model, id) else { return };
    if note.read_only || note.discarded {
        return;
    }
    note.typing = false;
    // Of a closed note the editor has the front matter, and nothing else is
    // the note's text.
    let late = note.is_closed() && !body(&text).is_empty();
    let text = if late { lock::front(&text).to_string() } else { text };
    note.outstanding.retain(|(v, _)| *v > seen);
    // The core's text is the editor's now, derived from `seen`: the next
    // version's edits apply on top of that.
    let seen = seen.min(note.content.version);
    if let Some((_, from)) = note.outstanding.front().cloned() {
        // The editor's text started from `from`, which the core has since
        // changed into `note.text`: merge the two.
        note.outstanding.clear();
        let theirs = note.text.clone();
        // The editor hadn't seen the note opened: it changed the front
        // matter only.
        let opened = note.key().is_some() && body(&from).is_empty() && !body(&theirs).is_empty();
        let with = |front: &str| join(lock::front(front), body(&theirs));
        let (from, ours) = if opened { (Arc::new(with(&from)), Arc::new(with(&text))) } else { (from, Arc::new(text.clone())) };
        note.text = Arc::new(text);
        note.synced = seen;
        match merge::merge(&from, &ours, &theirs) {
            Some(merged) => note.replace(Arc::new(merged)),
            // The user's text stays; the core's is kept beside the note.
            None => {
                note.replace(ours);
                note.pending_copy = Some(theirs);
            }
        }
    } else {
        if *note.text != text {
            note.text = Arc::new(text);
        }
        note.synced = seen;
    }
    if late {
        // The rest goes from the editor.
        note.load(note.text.clone());
    }
    if note.dirty() {
        note.want_save = true;
    }
    note.kick(out);
}

fn banner(model: &mut Model, id: NoteId, action: BannerAction, out: &mut Out) {
    let Some(note) = find_mut(model, id) else { return };
    match action {
        BannerAction::OpenOther => {
            let Some(Issue::Conflict { copy }) = note.issue.clone() else { return };
            if let Some(w) = windows::window_of(model, id) {
                windows::open(model, w, &copy, windows::OpenHow::default(), out);
            }
        }
        BannerAction::UseOther => note.ask(Asked::UseOther, out),
        BannerAction::Dismiss => {
            if matches!(note.issue, Some(Issue::Conflict { .. })) {
                note.issue = None;
            }
        }
        BannerAction::SaveAgain => note.ask(Asked::SaveAgain, out),
        BannerAction::Discard => {
            if note.issue != Some(Issue::Deleted) {
                return;
            }
            note.issue = None;
            note.text = note.base.clone();
            note.discarded = true;
            windows::note_gone(model, id, out);
        }
        BannerAction::Retry => {
            if !matches!(note.issue, Some(Issue::SaveFailed(_))) {
                return;
            }
            note.issue = None;
            note.want_save = true;
            note.kick(out);
        }
    }
}

// ----- answers ------------------------------------------------------------------

#[derive(Debug)]
pub struct NoteReply {
    op: u64,
    answer: NoteAnswer,
}

#[derive(Debug)]
pub enum NoteAnswer {
    Fs(FsOutput),
    Lock(LockOutput),
    Time(TimeOutput),
}

/// What an answer leaves to do outside the note.
enum After {
    Nothing,
    Missing { saving: bool },
    Created { path: String, id: FileId },
    /// Someone else changed the file (an agent run, perhaps), at
    /// `changed_ns` (its status-change time).
    External { path: String, changed_ns: i128 },
}

pub fn reply(model: &mut Model, id: NoteId, reply: NoteReply, out: &mut Out) {
    let now = model.now;
    let vault = model.vault.as_ref().map(|v| (v.root.clone(), v.index.clone()));
    let Some(note) = find_mut(model, id) else { return };
    if note.op != reply.op {
        return;
    }
    let io = std::mem::replace(&mut note.io, Io::Idle);
    let mut after = After::Nothing;
    match (io, reply.answer) {
        (Io::Stat, NoteAnswer::Fs(FsOutput::Stat(stamp))) => {
            if note.stamp != Some(stamp) {
                note.start_read(out);
            } else if note.missing {
                note.missing = false;
            }
        }
        (Io::Stat | Io::Read, NoteAnswer::Fs(FsOutput::NotFound)) => after = After::Missing { saving: note.want_save },
        // A failed stat or read: as if unchanged.
        (Io::Stat, _) => {}
        (Io::Read, NoteAnswer::Fs(FsOutput::Read(file))) => {
            if !note.is_file(&file.text) && vault.as_ref().is_some_and(|(root, _)| *root == note.root) {
                after = After::External { path: note.path.clone(), changed_ns: file.stamp.ctime_ns };
            }
            note.took(file, out);
        }
        (Io::Read, _) => {}
        (Io::Write { text, state }, NoteAnswer::Fs(FsOutput::Written(stamp))) => {
            note.stamp = Some(stamp);
            note.base = text.clone();
            note.missing = false;
            note.must_write = false;
            match state {
                Written::AsWas(block) => {
                    if let (Some(p), Some(block)) = (&mut note.private, block) {
                        p.block = block;
                        if p.is_open() {
                            p.sealed = text;
                        }
                    }
                }
                Written::Protected { block, key, .. } => {
                    let kind = lock::kind(&block);
                    note.private = Some(Private { kind, block, sealed: text, key: Some(key) });
                    note.locks.push_front(Ask::Close);
                }
                Written::Bare => {
                    note.private = None;
                    note.want_save |= note.dirty();
                }
            }
            if matches!(note.issue, Some(Issue::SaveFailed(_))) {
                note.issue = None;
            }
            if let Some(copy) = note.trash_after_write.take()
                && !note.dirty()
            {
                out.fs(FsOp::Trash { path: paths::join(&note.root, &copy) }, |_| Reply::Nothing);
            }
        }
        (Io::Write { state, .. }, NoteAnswer::Fs(FsOutput::Changed(Some(_)))) => {
            // Someone else wrote first: read, merge, then write ours.
            match state {
                Written::AsWas(_) => note.want_save = true,
                Written::Protected { to, .. } => note.locks.push_front(Ask::Protect(to)),
                Written::Bare => note.locks.push_front(Ask::Unprotect),
            }
            note.start_read(out);
        }
        (Io::Write { .. }, NoteAnswer::Fs(FsOutput::Changed(None) | FsOutput::NotFound)) => {
            note.locks.clear();
            after = After::Missing { saving: true };
        }
        (Io::Write { .. }, NoteAnswer::Fs(FsOutput::Failed(why))) => {
            note.locks.clear();
            note.issue = Some(Issue::SaveFailed(why));
        }
        (Io::Lock(what), NoteAnswer::Lock(answer)) => note.unlocked(what, answer, out),
        (Io::Write { .. }, _) => note.issue = Some(Issue::SaveFailed("unexpected answer".into())),
        (Io::Time { theirs }, NoteAnswer::Time(time)) => {
            let now = match time {
                TimeOutput::Now(t) => Some(t),
                TimeOutput::Slept => now,
            };
            let stamp = now.map(|t| local_timestamp(&t)).unwrap_or_else(|| "0000-00-00 00.00.00".into());
            let name = file_name(&note.path);
            let ext = if extension(name).is_empty() { paths::NOTE_EXT } else { extension(name) };
            // `Note (conflict 2026-11-12 15.30.12).md`, then ` 2`, ` 3`… inside
            // the parentheses, as Swift named them; Create keeps it atomic.
            let dir = parent(&note.path);
            let taken = |base: &str| {
                vault.as_ref().is_some_and(|(root, index)| {
                    let file = format!("{base}.{ext}");
                    *root == note.root && index.has_file(&if dir.is_empty() { file.clone() } else { format!("{dir}/{file}") })
                })
            };
            let mut base = format!("{} (conflict {stamp})", stem(name));
            let mut n = 2;
            while taken(&base) && n < 100 {
                base = format!("{} (conflict {stamp} {n})", stem(name));
                n += 1;
            }
            let op = FsOp::Create {
                dir: paths::join(&note.root, dir),
                base,
                ext: ext.to_string(),
                text: encode(theirs.raw.as_ref().unwrap_or(&theirs.text), note.format),
            };
            note.fs(op, Io::Copy { theirs }, out);
        }
        (Io::Copy { theirs }, NoteAnswer::Fs(FsOutput::Created { path, stamp })) => {
            note.base = theirs.text;
            let copy = paths::to_rel(&note.root, &path).unwrap_or_else(|| file_name(&path).to_string());
            note.issue = Some(Issue::Conflict { copy: copy.clone() });
            note.want_save = true;
            after = After::Created { path: copy, id: stamp.id };
        }
        (Io::Copy { .. }, NoteAnswer::Fs(answer)) => {
            // Can't preserve their version: keep both untouched.
            let why = match answer {
                FsOutput::Failed(why) => why,
                _ => "unexpected answer".into(),
            };
            note.stamp = None;
            note.issue = Some(Issue::SaveFailed(format!(
                "The note changed on disk and the other version couldn’t be kept ({why}). Not saving."
            )));
        }
        (Io::Other { copy }, NoteAnswer::Fs(FsOutput::Read(file))) => match (lock::parts(&file.text), note.key().cloned()) {
            (None, _) => note.take_other(file.text, copy),
            (Some(p), Some(key)) => {
                let (front, block) = (p.front.to_string(), p.block.to_string());
                note.lock(LockOp::Open { block, with: With::Key(key) }, Locking::Other { copy, front }, out);
            }
            (Some(p), None) => {
                // Closed: the copy's block takes the place of this one.
                note.private = Some(Private::closed(p.block));
                note.turn(Arc::new(p.front.to_string()));
                note.issue = None;
                note.trash_after_write = Some(copy);
                note.must_write = true;
                note.want_save = true;
            }
        },
        (Io::Other { copy }, _) => note.no_other(&copy),
        (io, _) => note.io = io,
    }
    note.kick(out);
    locks::keep(model, id);
    match after {
        After::Nothing => {}
        After::Missing { saving } => missing(model, id, saving, out),
        After::Created { path, id: file } => {
            if let Some(v) = model.vault.as_mut() {
                v.insert(&path, false, file);
            }
        }
        After::External { path, changed_ns } => crate::agents::changed_on_disk(model, &path, Some(changed_ns)),
    }
}

/// Where UTF-16 offset `at` of a text is after `edits` (in order, on that
/// text): moved by the edits before it; inside a replaced range, to the end
/// of the replacement. Text inserted right at `at` ends up before it.
pub fn map_offset(at: u32, edits: &[TextEdit]) -> u32 {
    let mut shift: i64 = 0;
    for e in edits {
        if e.start > at || (e.start == at && e.end > at) {
            break;
        }
        let new_len = utf16_len(&e.text) as i64;
        if e.end > at {
            return u32::try_from(i64::from(e.start) + shift + new_len).unwrap_or(0);
        }
        shift += new_len - i64::from(e.end.saturating_sub(e.start));
    }
    u32::try_from(i64::from(at) + shift).unwrap_or(0)
}

/// The text as `FsOp::Create` writes it: the note's BOM and line endings.
fn encode(text: &str, format: TextFormat) -> String {
    let body = if format.crlf { text.replace('\n', "\r\n") } else { text.to_string() };
    if format.bom { format!("\u{feff}{body}") } else { body }
}

/// Local date and time as `2026-11-12 15.30.12` (safe in file names).
pub fn local_timestamp(t: &LocalTime) -> String {
    format!("{:04}-{:02}-{:02} {:02}.{:02}.{:02}", t.year, t.month, t.day, t.hour, t.minute, t.second)
}

// ----- missing notes -------------------------------------------------------------

/// The file is gone from the note's path. A save of unsaved text says so at
/// once (the banner); the next scan finds where it went.
fn missing(model: &mut Model, id: NoteId, saving: bool, out: &mut Out) {
    let Some(note) = find_mut(model, id) else { return };
    if saving && note.stamp.is_some() && note.dirty() {
        note.issue = Some(Issue::Deleted);
    }
    if !note.missing {
        note.missing = true;
        vault::rescan(model, out);
    }
}

/// After a scan: follow missing notes that moved (by file identity, else by
/// identical text under the same name); the others were deleted.
pub fn resolve_missing(model: &mut Model, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let root = vault.root.clone();
    let index = vault.index.clone();
    let ids: Vec<NoteId> = model
        .notes
        .iter()
        .filter(|n| n.missing && n.root == root && n.resolving.is_none() && n.issue != Some(Issue::Deleted))
        .map(|n| n.id)
        .collect();
    for id in ids {
        let Some(note) = find_mut(model, id) else { continue };
        if index.has_file(&note.path) {
            note.missing = false;
            note.want_check = true;
            note.kick(out);
            continue;
        }
        let moved = note.stamp.and_then(|s| index.by_id.get(&s.id)).filter(|p| index.note(p).is_some()).cloned();
        if let Some(to) = moved {
            let from = note.path.clone();
            note.missing = false;
            note.want_check = true;
            windows::follow(model, &from, &to, out);
            if let Some(note) = find_mut(model, id) {
                note.kick(out);
            }
            continue;
        }
        let name = file_name(&note.path).to_string();
        let candidates: Vec<String> = index.notes.iter().filter(|n| file_name(&n.path) == name).map(|n| n.path.clone()).collect();
        if candidates.is_empty() {
            deleted(model, id, out);
            continue;
        }
        note.resolving = Some(Resolving { pending: candidates.len(), matches: Vec::new() });
        for path in candidates {
            let abs = paths::join(&root, &path);
            out.fs(FsOp::Read { path: abs }, move |o| Reply::Candidate { note: id, path, out: o });
        }
    }
}

/// A candidate for a missing note was read.
pub fn candidate(model: &mut Model, id: NoteId, path: String, answer: FsOutput, out: &mut Out) {
    let Some(note) = find_mut(model, id) else { return };
    let same = matches!(&answer, FsOutput::Read(file) if note.is_file(&file.text));
    let Some(r) = note.resolving.as_mut() else { return };
    if same {
        r.matches.push(path);
    }
    r.pending = r.pending.saturating_sub(1);
    if r.pending > 0 {
        return;
    }
    let matches = note.resolving.take().map(|r| r.matches).unwrap_or_default();
    match matches.as_slice() {
        [to] => {
            let (from, to) = (note.path.clone(), to.clone());
            note.missing = false;
            note.want_check = true;
            windows::follow(model, &from, &to, out);
            if let Some(note) = find_mut(model, id) {
                note.kick(out);
            }
        }
        _ => deleted(model, id, out),
    }
}

/// Gone for good: with unsaved text the banner asks; without, it closes.
/// Text the editor hasn't handed over yet (`typing`) counts: it comes with
/// Save Again (the shell hands it over before a banner button).
fn deleted(model: &mut Model, id: NoteId, out: &mut Out) {
    let Some(note) = find_mut(model, id) else { return };
    if (note.dirty() || note.typing) && !note.discarded && !note.read_only {
        note.issue = Some(Issue::Deleted);
        note.missing = true;
        return;
    }
    note.discarded = true;
    windows::note_gone(model, id, out);
}

/// The vault's folder is gone: every note in it is missing.
pub fn root_missing(model: &mut Model, out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    for note in model.notes.iter_mut().filter(|n| n.root == root) {
        note.missing = true;
    }
    resolve_missing(model, out);
}

// ----- checks ---------------------------------------------------------------------

/// Check the notes shown in windows (the poll, activation).
pub fn check_windows(model: &mut Model, out: &mut Out) {
    let shown: Vec<NoteId> = model.windows.iter().filter_map(|w| w.note).collect();
    for id in shown {
        check(model, id, out);
    }
}

/// Check every open note.
pub fn check_all(model: &mut Model, out: &mut Out) {
    let ids: Vec<NoteId> = model.notes.iter().map(|n| n.id).collect();
    for id in ids {
        check(model, id, out);
    }
}

/// The watcher saw `changed` (vault-relative): those notes, and the active
/// window's, are checked.
pub fn check_paths(model: &mut Model, changed: &[String], out: &mut Out) {
    let root = model.vault.as_ref().map(|v| v.root.clone()).unwrap_or_default();
    let active = windows::active_note(model);
    let ids: Vec<NoteId> = model
        .notes
        .iter()
        .filter(|n| Some(n.id) == active || (n.root == root && changed.contains(&n.path)))
        .map(|n| n.id)
        .collect();
    for id in ids {
        check(model, id, out);
    }
}

pub fn check(model: &mut Model, id: NoteId, out: &mut Out) {
    if let Some(note) = find_mut(model, id)
        && !note.discarded
    {
        note.want_check = true;
        note.kick(out);
    }
}

/// Save every note with unsaved text (quitting).
pub fn save_all(model: &mut Model, out: &mut Out) {
    for note in model.notes.iter_mut() {
        if note.dirty() {
            note.want_save = true;
        }
        note.kick(out);
    }
}

/// Start what notes were asked to do (after a freeze lifts).
pub fn kick(model: &mut Model, id: NoteId, out: &mut Out) {
    if let Some(note) = find_mut(model, id) {
        note.kick(out);
    }
}

/// The core changes the note's text to `text` (a command): the editor gets
/// the edits from the text it has, and the caret goes to `caret` (UTF-16)
/// once they are applied. The change is saved at once. The same text only
/// moves the caret. False if the note can't be changed (read-only, gone).
pub fn edit(model: &mut Model, id: NoteId, text: String, caret: Option<u32>, out: &mut Out) -> bool {
    let Some(note) = find_mut(model, id) else { return false };
    if note.read_only || note.discarded || (note.is_closed() && !body(&text).trim().is_empty()) {
        return false;
    }
    if *note.text == text {
        if caret.is_none() {
            return true;
        }
        note.touch();
    } else {
        note.replace(Arc::new(text));
    }
    if caret.is_some() {
        note.content.caret = caret;
    }
    if note.dirty() {
        note.want_save = true;
    }
    note.kick(out);
    true
}

/// [`edit`] for a change worked out on the text `base`: as is if the note
/// still has that text, else merged into what it has now (the caret then
/// stays where the editor has it). False on a conflict: nothing changes.
pub fn edit_from(model: &mut Model, id: NoteId, base: &str, text: String, caret: Option<u32>, out: &mut Out) -> bool {
    let Some(note) = find(model, id) else { return false };
    if *note.text == *base {
        return edit(model, id, text, caret, out);
    }
    match merge::merge(base, &note.text, &text) {
        Some(merged) => edit(model, id, merged, None, out),
        None => false,
    }
}

/// Drops notes no window shows once their work is done.
pub fn cleanup(model: &mut Model) {
    let shown: Vec<NoteId> = model.windows.iter().filter_map(|w| w.note).collect();
    model.notes.retain(|n| shown.contains(&n.id) || !(n.settled() && (n.discarded || !n.dirty() || !n.writable() || n.missing)));
}

pub fn find(model: &Model, id: NoteId) -> Option<&Note> {
    model.notes.iter().find(|n| n.id == id)
}

pub fn find_mut(model: &mut Model, id: NoteId) -> Option<&mut Note> {
    model.notes.iter_mut().find(|n| n.id == id)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn issues_read_like_swift() {
        let c = Issue::Conflict { copy: "F/Note (conflict 2026-11-12 15.30.12).md".into() };
        assert_eq!(
            c.message(),
            "Changed on disk while you were editing. Yours is kept; theirs is in “Note (conflict 2026-11-12 15.30.12)”."
        );
        assert_eq!(c.actions(), [BannerAction::OpenOther, BannerAction::UseOther, BannerAction::Dismiss]);
        assert_eq!(Issue::Deleted.actions(), [BannerAction::SaveAgain, BannerAction::Discard]);
        assert_eq!(Issue::SaveFailed("disk full".into()).message(), "Couldn’t save: disk full");
        assert_eq!(Issue::ReadOnly.symbol(), BannerSymbol::Lock);
    }

    #[test]
    fn conflict_copies_keep_the_notes_bytes() {
        assert_eq!(encode("a\nb\n", TextFormat { bom: true, crlf: true }), "\u{feff}a\r\nb\r\n");
        assert_eq!(encode("a\n", TextFormat::default()), "a\n");
        let t = LocalTime { unix_ms: 0, year: 2026, month: 11, day: 2, hour: 5, minute: 3, second: 9, utc_offset_min: 0 };
        assert_eq!(local_timestamp(&t), "2026-11-02 05.03.09");
        assert_eq!(local_timestamp(&t).len(), 19);
    }
}
