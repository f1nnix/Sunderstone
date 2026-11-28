//! The text of every note, for full-text search ([`crate::search`]): read
//! in the background once the vault is scanned (a few notes at a time),
//! kept current by the watcher and by the notes open in windows (their
//! text as the core has it). It fills `Model::corpus`.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Arc;

use crate::Out;
use crate::capabilities::*;
use crate::model::{Model, Reply};
use crate::paths::{self, is_note};

/// Reads at once.
const PARALLEL: usize = 16;

/// What waits to be read.
#[derive(Debug, Default)]
pub struct Reader {
    generation: u64,
    /// The text each open note was last read from (its address).
    from_open: HashMap<String, usize>,
    queue: VecDeque<String>,
    queued: HashSet<String>,
    in_flight: usize,
}

#[derive(Debug)]
pub struct ReadReply {
    generation: u64,
    path: String,
    out: FsOutput,
}

impl Reader {
    /// Every note was read once (and nothing waits).
    pub fn complete(&self) -> bool {
        self.queue.is_empty() && self.in_flight == 0
    }

    fn enqueue(&mut self, path: &str) {
        if self.queued.insert(path.to_string()) {
            self.queue.push_back(path.to_string());
        }
    }
}

/// The vault was (re)scanned: every note not read yet is read; notes gone
/// are dropped.
pub fn rescan(model: &mut Model, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let generation = vault.generation;
    let notes: Vec<String> = vault.index.notes.iter().map(|n| n.path.clone()).collect();
    if model.reader.generation != generation {
        model.reader = Reader { generation, ..Reader::default() };
        Arc::make_mut(&mut model.corpus).clear();
    }
    let present: HashSet<&str> = notes.iter().map(String::as_str).collect();
    if model.corpus.stale(|p| present.contains(p)) {
        Arc::make_mut(&mut model.corpus).retain(|p| present.contains(p));
    }
    for p in &notes {
        if model.corpus.text(p).is_none() {
            model.reader.enqueue(p);
        }
    }
    pump(model, out);
}

/// The watcher saw `changed`: those notes are read again.
pub fn watched(model: &mut Model, changed: &[String], out: &mut Out) {
    for p in changed {
        // A note open in a window gives its text itself.
        let open = model.notes.iter().any(|n| n.path == *p && !n.discarded);
        if !open && is_note(paths::file_name(p)) && !paths::has_hidden_component(p) {
            model.reader.enqueue(p);
        }
    }
    pump(model, out);
}

/// Notes open in windows: their text now.
pub fn refresh(model: &mut Model, out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    let changed: Vec<(String, Arc<String>)> = model
        .notes
        .iter()
        .filter(|n| n.root == root && !n.discarded && !n.read_only)
        .filter(|n| model.reader.from_open.get(&n.path) != Some(&(Arc::as_ptr(&n.text) as usize)))
        .map(|n| (n.path.clone(), n.text.clone()))
        .collect();
    for (path, text) in changed {
        model.reader.from_open.insert(path.clone(), Arc::as_ptr(&text) as usize);
        Arc::make_mut(&mut model.corpus).set(&path, &text);
    }
    pump(model, out);
}

/// Reads what waits, a few at a time.
pub fn pump(model: &mut Model, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let (root, generation) = (vault.root.clone(), vault.generation);
    while model.reader.in_flight < PARALLEL {
        let Some(path) = model.reader.queue.pop_front() else { break };
        model.reader.queued.remove(&path);
        model.reader.in_flight += 1;
        let abs = paths::join(&root, &path);
        out.fs(FsOp::Read { path: abs }, move |o| Reply::Corpus(ReadReply { generation, path, out: o }));
    }
}

pub fn reply(model: &mut Model, reply: ReadReply, out: &mut Out) {
    if reply.generation != model.reader.generation {
        return;
    }
    model.reader.in_flight = model.reader.in_flight.saturating_sub(1);
    match reply.out {
        FsOutput::Read(file) if !file.lossy => {
            // A note open in a window gives its text itself.
            let open = model.notes.iter().any(|n| n.path == reply.path && !n.discarded);
            if !open {
                Arc::make_mut(&mut model.corpus).set(&reply.path, &Arc::new(file.text));
            }
        }
        FsOutput::NotFound => Arc::make_mut(&mut model.corpus).remove(&reply.path),
        _ => {}
    }
    pump(model, out);
}
