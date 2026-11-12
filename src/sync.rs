//! Watching the vault folder for changes made by other programs.
//!
//! The watcher only says *that* something changed. The workspace then looks
//! at the disk itself (rescans the tree, compares the open note's stamp), so
//! coalesced, reordered or dropped events cannot leave the app out of date.

use std::path::Path;

use futures::channel::mpsc::{UnboundedReceiver, unbounded};
use notify::event::ModifyKind;
use notify::{EventKind, RecursiveMode, Watcher as _};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Signal {
    /// Something changed. `structure` is set when files or folders may have
    /// been created, removed or renamed, so the tree must be rescanned.
    Changed { structure: bool },
    /// The watcher lost track of events (overflow, error): resync everything.
    Resync,
}

/// Keeps the OS watcher alive; dropping it stops watching.
pub struct VaultWatcher {
    _inner: notify::RecommendedWatcher,
}

pub fn watch(root: &Path) -> notify::Result<(VaultWatcher, UnboundedReceiver<Signal>)> {
    let (tx, rx) = unbounded();
    let root_owned = root.to_path_buf();
    let mut watcher = notify::recommended_watcher(move |res: notify::Result<notify::Event>| {
        let signal = match res {
            Ok(event) if event.need_rescan() => Some(Signal::Resync),
            Ok(event) => classify(&event, &root_owned),
            Err(_) => Some(Signal::Resync),
        };
        if let Some(signal) = signal {
            let _ = tx.unbounded_send(signal);
        }
    })?;
    watcher.watch(root, RecursiveMode::Recursive)?;
    Ok((VaultWatcher { _inner: watcher }, rx))
}

fn classify(event: &notify::Event, root: &Path) -> Option<Signal> {
    if matches!(event.kind, EventKind::Access(_)) {
        return None;
    }
    // Hidden folders (.git, .obsidian, .trash, our own temp files) are not
    // shown and can be very noisy.
    if !event.paths.is_empty() && event.paths.iter().all(|p| is_hidden(p, root)) {
        return None;
    }
    let content_only = matches!(event.kind, EventKind::Modify(ModifyKind::Data(_) | ModifyKind::Metadata(_)));
    Some(Signal::Changed { structure: !content_only })
}

fn is_hidden(path: &Path, root: &Path) -> bool {
    path.strip_prefix(root)
        .map(|rel| rel.components().any(|c| c.as_os_str().to_string_lossy().starts_with('.')))
        .unwrap_or(false)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::path::PathBuf;
    use notify::event::{CreateKind, DataChange};

    fn event(kind: EventKind, path: &str) -> notify::Event {
        notify::Event::new(kind).add_path(PathBuf::from(path))
    }

    #[test]
    fn classifies_events() {
        let root = Path::new("/vault");
        assert_eq!(
            classify(&event(EventKind::Modify(ModifyKind::Data(DataChange::Content)), "/vault/a.md"), root),
            Some(Signal::Changed { structure: false })
        );
        assert_eq!(
            classify(&event(EventKind::Create(CreateKind::File), "/vault/b.md"), root),
            Some(Signal::Changed { structure: true })
        );
        assert_eq!(classify(&event(EventKind::Create(CreateKind::File), "/vault/.git/index"), root), None);
        assert_eq!(classify(&event(EventKind::Access(notify::event::AccessKind::Any), "/vault/a.md"), root), None);
    }
}
