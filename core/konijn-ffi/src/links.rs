//! Synchronous link queries for the editors: whether a wiki link's note
//! exists (the styler asks for every link on every restyle), where a link
//! goes, `[[` completion and link names. They read the vault index of the
//! view the last snapshot was built from (`Snapshot.vault`), shared, so a
//! query is a hash lookup: no copy of the index, no allocation beyond the
//! answer. Without a vault every answer is empty.

use konijn_app::paths;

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

#[uniffi::export]
impl Core {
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
