//! Synchronous link queries for the editors: whether a wiki link's note
//! exists (the styler asks for every link on every restyle), where a link
//! goes, `[[` completion and link names. They read the vault index of the
//! view the last snapshot was built from (`Snapshot.vault`), shared, so a
//! query is a hash lookup: no copy of the index, no allocation beyond the
//! answer. Without a vault every answer is empty.

use sunderstone_app::paths;

use crate::Core;

/// A note `[[` completion offers.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct LinkCompletion {
    /// What goes between the brackets: the note's name, or its path
    /// (without `.md`) when another note has the same name.
    pub name: String,
    /// Vault-relative, with extension.
    pub path: String,
    /// The folder it is in; `None` at the top.
    pub detail: Option<String>,
}

/// A note the list's search found (`Core::search_notes`).
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct NoteHit {
    /// Vault-relative, with extension.
    pub path: String,
    /// The note's name.
    pub name: String,
    /// The folder it is in; `None` at the top.
    pub folder: Option<String>,
    /// What matched in `name`: bold.
    pub name_marks: Vec<crate::snapshot::TextMark>,
    /// Full text: the line shown (1-based), where the caret goes.
    pub line: Option<u32>,
    /// Full text: that line, trimmed, cut around the match when long.
    pub snippet: Option<String>,
    pub snippet_marks: Vec<crate::snapshot::TextMark>,
    /// Full text: how many other lines have one of the words.
    pub more: u32,
}

#[uniffi::export]
impl Core {
    /// Search Notes as the switcher does it (sunderstone_app::search), for the
    /// shells' own search fields: by name (fuzzy, any case, words in any
    /// order) or in the text (every word, any case), under `folder`
    /// (vault-relative; `None`: every note), best first, at most `limit`.
    /// Nothing typed: the notes opened lately, then the newest.
    pub fn search_notes(&self, query: String, folder: Option<String>, full_text: bool, limit: u32) -> Vec<NoteHit> {
        let view = self.view();
        let options = sunderstone_app::search::Options {
            full_text,
            folder: folder.as_deref().unwrap_or(""),
            limit: limit as usize,
            recent: &view.recent_notes,
            current: None,
        };
        sunderstone_app::search::search(&view.index, &view.corpus, &query, &options)
            .into_iter()
            .map(|h| NoteHit {
                folder: Some(h.folder).filter(|f| !f.is_empty()),
                name_marks: crate::snapshot::marks(&h.name_marks),
                snippet_marks: crate::snapshot::marks(&h.snippet_marks),
                path: h.path,
                name: h.name,
                line: h.line,
                snippet: h.snippet,
                more: h.more,
            })
            .collect()
    }

    /// A wiki link's target (`[[target]]`, without `#heading` or `|alias`)
    /// names a note: a trailing `.md` is dropped; with a `/` it is the
    /// note's vault-relative path, else its name (any case).
    pub fn note_exists(&self, target: String) -> bool {
        self.view().index.note_exists(&target)
    }

    /// The note a wiki link's target names (as `note_exists`): its absolute
    /// path. Of two notes with the name, the shorter relative path.
    pub fn resolve_note(&self, target: String) -> Option<String> {
        let view = self.view();
        let root = &view.vault.as_ref()?.root;
        view.index.resolve_note(&target).map(|n| paths::join(root, &n.path))
    }

    /// The file (attachment or note) a link's target names (`![[x.png]]`,
    /// `![](x.png)`): the vault-relative path (any case), else the file of
    /// that name anywhere, the shallowest; `%20` is a space. Its absolute
    /// path.
    pub fn resolve_file(&self, target: String) -> Option<String> {
        let view = self.view();
        let root = &view.vault.as_ref()?.root;
        view.index.resolve_file(&target).map(|p| paths::join(root, p))
    }

    /// Notes for `[[query`, best first, at most `limit` (Swift
    /// `VaultIndex.complete`): fuzzy on the name and the path.
    pub fn complete_links(&self, query: String, limit: u32) -> Vec<LinkCompletion> {
        let view = self.view();
        let index = &view.index;
        index
            .search(&query, limit as usize)
            .into_iter()
            .map(|n| LinkCompletion {
                name: index.link_name(n),
                path: n.path.clone(),
                detail: Some(n.folder().to_string()).filter(|f| !f.is_empty()),
            })
            .collect()
    }

    /// What a link to the file at `path` (vault-relative or absolute) says:
    /// for a note, its shortest unambiguous name (`Note`, or `Folder/Note`
    /// when another note has the name); for another file, its name with
    /// extension when that finds it, else its vault-relative path. `None`
    /// when the vault has no such file.
    pub fn link_name(&self, path: String) -> Option<String> {
        let view = self.view();
        let rel = paths::to_rel(&view.vault.as_ref()?.root, &path)?;
        if let Some(note) = view.index.note(&rel) {
            return Some(view.index.link_name(note));
        }
        view.index.has_file(&rel).then(|| view.index.file_link_name(&rel))
    }
}
