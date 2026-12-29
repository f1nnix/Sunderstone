//! What a shell's list of notes shows (sunderstone_app::lists): the notes of a
//! folder or a tag in order, the start of a note's text, the notes that
//! link to one, the vault's tags. Read from the view the last snapshot was
//! built from; call them again when `Snapshot.index_version` or
//! `Snapshot.search_version` moves. `backlinks`, `tags` and `tagged_notes`
//! read every note's text: call them off the main thread.

use sunderstone_app::index::NoteEntry;
use sunderstone_app::lists;
use sunderstone_app::search::Corpus;

use crate::Core;
use crate::snapshot::{TextMark, marks};

/// A note of a list.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct NoteRow {
    /// Vault-relative, with extension.
    pub path: String,
    pub name: String,
    /// The folder it is in (`""` at the top).
    pub folder: String,
    /// Milliseconds since the Unix epoch.
    pub modified_ms: Option<i64>,
    pub created_ms: Option<i64>,
    /// The note is private; is it open?
    pub private: Option<bool>,
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum NoteOrder {
    Modified,
    Created,
    Name,
}

impl From<NoteOrder> for lists::Order {
    fn from(o: NoteOrder) -> Self {
        match o {
            NoteOrder::Modified => lists::Order::Modified,
            NoteOrder::Created => lists::Order::Created,
            NoteOrder::Name => lists::Order::Name,
        }
    }
}

/// A line of another note that links to the asked one.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct Backlink {
    pub path: String,
    pub name: String,
    pub folder: String,
    /// 1-based.
    pub line: u32,
    /// The line without markup; the link in it.
    pub text: String,
    pub marks: Vec<TextMark>,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct TagCount {
    /// Without `#`; a nested one has `/`.
    pub name: String,
    pub count: u32,
}

/// What a database of notes asks about each.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct NoteHead {
    pub note: NoteRow,
    /// The front matter with its `---` lines, or nothing.
    pub properties: String,
    pub tags: Vec<String>,
    /// Bytes of the text.
    pub size: u64,
}

fn head(text: &str) -> &str {
    if !text.starts_with("---\n") && !text.starts_with("---\r\n") {
        return "";
    }
    let mut at = 0;
    for (n, line) in text.split_inclusive('\n').enumerate() {
        at += line.len();
        if n > 0 && line.trim_end() == "---" {
            return &text[..at];
        }
    }
    ""
}

fn row(n: &NoteEntry, corpus: &Corpus) -> NoteRow {
    let ms = |ns: i128| i64::try_from(ns / 1_000_000).ok();
    NoteRow {
        path: n.path.clone(),
        name: n.stem.clone(),
        folder: n.folder().to_string(),
        modified_ms: corpus.date(&n.path).and_then(ms),
        created_ms: n.birth_ns.and_then(ms),
        private: corpus.private(&n.path),
    }
}

#[uniffi::export]
impl Core {
    /// The notes in `folder` (`""`: the top; with `nested`, those in the
    /// folders under it too), the newest first or by name.
    pub fn notes_in(&self, folder: String, nested: bool, order: NoteOrder) -> Vec<NoteRow> {
        let view = self.view();
        lists::notes_in(&view.index, &view.corpus, &folder, nested, order.into()).into_iter().map(|n| row(n, &view.corpus)).collect()
    }

    /// The note at `path` is private (and open or not); `None`: it isn't.
    pub fn note_private(&self, path: String) -> Option<bool> {
        let view = self.view();
        view.corpus.private(view.index.spelled(&path))
    }

    /// The start of the text of the note at `path`, without markup, about
    /// `limit` characters; `None` until the core has read it.
    pub fn note_start(&self, path: String, limit: u32) -> Option<String> {
        let view = self.view();
        let note = view.index.note(view.index.spelled(&path))?;
        let title = note.stem.clone();
        view.corpus.text(&note.path).map(|t| lists::start(t, &title, limit as usize))
    }

    /// The files with `extension` (no dot, lowercase), by path.
    pub fn files_with(&self, extension: String) -> Vec<String> {
        let view = self.view();
        let end = format!(".{extension}");
        let mut out: Vec<String> = view.index.all_files().filter(|p| p.to_lowercase().ends_with(&end)).map(str::to_string).collect();
        out.sort();
        out
    }

    /// The files that aren't notes and that no note links to or shows, by
    /// path; `None` until every note was read. Reads every text: off the
    /// main thread.
    pub fn loose_files(&self) -> Option<Vec<String>> {
        let view = self.view();
        Some(lists::loose_files(&view.index, &view.corpus)?.into_iter().map(str::to_string).collect())
    }

    /// Every note with its properties and tags. Reads every text: off the
    /// main thread.
    pub fn note_heads(&self) -> Vec<NoteHead> {
        let view = self.view();
        view.index
            .notes
            .iter()
            .map(|n| {
                let text = view.corpus.text(&n.path).map_or("", |t| t.as_str());
                NoteHead { note: row(n, &view.corpus), properties: head(text).to_string(), tags: lists::tags(text), size: text.len() as u64 }
            })
            .collect()
    }

    /// The text of the note at `path` as the core has it (an embedded note).
    pub fn text_of(&self, path: String) -> Option<String> {
        self.view().corpus.text(&path).map(|t| t.to_string())
    }

    /// The lines of other notes that link to the note at `path`.
    pub fn backlinks(&self, path: String) -> Vec<Backlink> {
        let view = self.view();
        lists::backlinks(&view.index, &view.corpus, &path)
            .into_iter()
            .filter_map(|m| {
                let note = view.index.note(&m.path)?;
                Some(Backlink { name: note.stem.clone(), folder: note.folder().to_string(), line: m.line, text: m.text, marks: marks(&m.marks), path: m.path })
            })
            .collect()
    }

    /// The vault's tags by name, with how many notes have each.
    pub fn tags(&self) -> Vec<TagCount> {
        let view = self.view();
        lists::all_tags(&view.index, &view.corpus).into_iter().map(|(name, count)| TagCount { name, count }).collect()
    }

    /// The notes with `tag` (or one under it).
    pub fn tagged_notes(&self, tag: String, order: NoteOrder) -> Vec<NoteRow> {
        let view = self.view();
        lists::tagged(&view.index, &view.corpus, &tag, order.into()).into_iter().map(|n| row(n, &view.corpus)).collect()
    }
}
