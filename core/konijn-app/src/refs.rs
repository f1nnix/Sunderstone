//! Linked references (the inspector's References pane, agents' `refs`):
//! which notes link to which, line by line, and which tasks carry which
//! dates. Built in the background once the vault is scanned (every note
//! read, a few at a time), kept current by the watcher and by the notes
//! open in windows (their text as the core has it).
//!
//! A note's references are the lines of other notes with a wiki link
//! (`[[note]]`, `[[note#…]]`, `![[note]]`) that finds it; a daily note's
//! also the tasks whose done (✅), scheduled (⏳) or due (📅) date is its
//! day, so a day's page shows what was done that day anywhere.

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::Arc;

use konijn_markdown::{self as md, InlineKind, LocalDate};

use crate::capabilities::*;
use crate::model::{Model, Reply};
use crate::paths::{self, is_note};
use crate::{Out, daily};

/// Reads at once.
const PARALLEL: usize = 16;

/// What one note points at.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct NoteRefs {
    /// Wiki link targets (lowercase, without a fragment), with their line (0-based).
    pub links: Vec<(String, u32)>,
    /// Task dates (`YYYY-MM-DD`), with their line.
    pub dates: Vec<(String, u32)>,
}

#[derive(Debug, Default)]
pub struct Refs {
    generation: u64,
    notes: HashMap<String, NoteRefs>,
    /// The text each open note was last read from (its address).
    from_open: HashMap<String, usize>,
    queue: VecDeque<String>,
    queued: HashSet<String>,
    in_flight: usize,
    /// Moves whenever what is known changes.
    pub version: u64,
}

#[derive(Debug)]
pub struct RefsReply {
    generation: u64,
    path: String,
    out: FsOutput,
}

impl Refs {
    /// Every note was read once (and nothing waits).
    pub fn complete(&self) -> bool {
        self.queue.is_empty() && self.in_flight == 0
    }

    fn set(&mut self, path: &str, refs: NoteRefs) {
        if self.notes.get(path) != Some(&refs) {
            self.notes.insert(path.to_string(), refs);
            self.version += 1;
        }
    }

    fn enqueue(&mut self, path: &str) {
        if self.queued.insert(path.to_string()) {
            self.queue.push_back(path.to_string());
        }
    }
}

/// What `text` points at.
pub fn scan(text: &str) -> NoteRefs {
    let doc = md::parse(text);
    let units: Vec<u16> = text.encode_utf16().collect();
    let mut out = NoteRefs::default();
    for (li, l) in doc.lines.iter().enumerate() {
        for i in &l.inlines {
            if let InlineKind::WikiLink { target, .. } = &i.kind {
                let t = target.split('#').next().unwrap_or("").trim().to_lowercase();
                if !t.is_empty() {
                    out.links.push((t, li as u32));
                }
            }
        }
        if l.list.as_ref().is_some_and(|m| m.task.is_some())
            && let Some(task) = md::tasks::parse_task_utf16(&units[l.range.clone()])
        {
            let mut days: Vec<LocalDate> = [task.done, task.scheduled, task.due].into_iter().flatten().collect();
            days.dedup();
            out.dates.extend(days.into_iter().map(|d| (d.to_string(), li as u32)));
        }
        if let md::LineKind::Embed { target, wiki: true, .. } = &l.kind {
            let t = target.split('#').next().unwrap_or("").trim().to_lowercase();
            if !t.is_empty() && !out.links.iter().any(|(x, line)| *x == t && *line == li as u32) {
                out.links.push((t, li as u32));
            }
        }
    }
    out
}

// ----- keeping it current ---------------------------------------------------------

/// The vault was (re)scanned: every note not known yet is read; notes gone
/// are dropped.
pub fn rescan(model: &mut Model, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let generation = vault.generation;
    let notes: Vec<String> = vault.index.notes.iter().map(|n| n.path.clone()).collect();
    let refs = &mut model.refs;
    if refs.generation != generation {
        *refs = Refs { generation, version: refs.version + 1, ..Refs::default() };
        Arc::make_mut(&mut model.corpus).clear();
    }
    let present: HashSet<&str> = notes.iter().map(String::as_str).collect();
    let before = refs.notes.len();
    refs.notes.retain(|p, _| present.contains(p.as_str()));
    if refs.notes.len() != before {
        refs.version += 1;
    }
    if model.corpus.stale(|p| present.contains(p)) {
        Arc::make_mut(&mut model.corpus).retain(|p| present.contains(p));
    }
    for p in &notes {
        if !refs.notes.contains_key(p) {
            refs.enqueue(p);
        }
    }
    pump(model, out);
}

/// The watcher saw `changed`: those notes are read again.
pub fn watched(model: &mut Model, changed: &[String], out: &mut Out) {
    for p in changed {
        // A note open in a window says what it points at itself.
        let open = model.notes.iter().any(|n| n.path == *p && !n.discarded);
        if !open && is_note(paths::file_name(p)) && !paths::has_hidden_component(p) {
            model.refs.enqueue(p);
        }
    }
    pump(model, out);
}

/// Notes open in windows: what their text points at now.
pub fn refresh(model: &mut Model, out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    let changed: Vec<(String, Arc<String>)> = model
        .notes
        .iter()
        .filter(|n| n.root == root && !n.discarded && !n.read_only)
        .filter(|n| model.refs.from_open.get(&n.path) != Some(&(Arc::as_ptr(&n.text) as usize)))
        .map(|n| (n.path.clone(), n.text.clone()))
        .collect();
    for (path, text) in changed {
        model.refs.from_open.insert(path.clone(), Arc::as_ptr(&text) as usize);
        let refs = scan(&text);
        model.refs.set(&path, refs);
        Arc::make_mut(&mut model.corpus).set(&path, &text);
    }
    pump(model, out);
}

/// Reads what waits, a few at a time.
pub fn pump(model: &mut Model, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let (root, generation) = (vault.root.clone(), vault.generation);
    while model.refs.in_flight < PARALLEL {
        let Some(path) = model.refs.queue.pop_front() else { break };
        model.refs.queued.remove(&path);
        model.refs.in_flight += 1;
        let abs = paths::join(&root, &path);
        out.fs(FsOp::Read { path: abs }, move |o| Reply::Refs(RefsReply { generation, path, out: o }));
    }
}

pub fn reply(model: &mut Model, reply: RefsReply, out: &mut Out) {
    if reply.generation != model.refs.generation {
        return;
    }
    model.refs.in_flight = model.refs.in_flight.saturating_sub(1);
    match reply.out {
        FsOutput::Read(file) if !file.lossy => {
            // A note open in a window says what it points at itself.
            let open = model.notes.iter().any(|n| n.path == reply.path && !n.discarded);
            if !open {
                model.refs.set(&reply.path, scan(&file.text));
                Arc::make_mut(&mut model.corpus).set(&reply.path, &Arc::new(file.text));
            }
        }
        FsOutput::NotFound => {
            if model.refs.notes.remove(&reply.path).is_some() {
                model.refs.version += 1;
            }
            Arc::make_mut(&mut model.corpus).remove(&reply.path);
        }
        _ => {}
    }
    pump(model, out);
}

// ----- asking ---------------------------------------------------------------------

/// A note's references: the other notes that link to it, each with the
/// lines (0-based) that do, newest daily note first, then by path; for a
/// daily note also the tasks dated its day.
pub fn references(model: &Model, path: &str) -> Vec<(String, Vec<u32>)> {
    let Some(vault) = model.vault.as_ref() else { return Vec::new() };
    let index = &vault.index;
    let cfg = daily::Config::new(&model.settings);
    let year = model.now.map_or(2026, |n| n.year);
    let day = cfg.day_of(path, year).map(|d| d.to_string());
    let mut resolved: HashMap<&str, bool> = HashMap::new();
    let mut found: Vec<(String, Vec<u32>)> = Vec::new();
    for (src, r) in &model.refs.notes {
        if src == path {
            continue;
        }
        let mut lines: Vec<u32> = Vec::new();
        for (t, line) in &r.links {
            let hit = *resolved.entry(t.as_str()).or_insert_with(|| index.resolve_note(t).is_some_and(|n| n.path == path));
            if hit {
                lines.push(*line);
            }
        }
        if let Some(day) = &day {
            lines.extend(r.dates.iter().filter(|(d, _)| d == day).map(|(_, l)| *l));
        }
        if !lines.is_empty() {
            lines.sort_unstable();
            lines.dedup();
            found.push((src.clone(), lines));
        }
    }
    let day_of = |p: &str| cfg.day_of(p, year);
    found.sort_by(|a, b| match (day_of(&a.0), day_of(&b.0)) {
        (Some(x), Some(y)) => y.cmp(&x).then_with(|| a.0.cmp(&b.0)),
        (Some(_), None) => std::cmp::Ordering::Less,
        (None, Some(_)) => std::cmp::Ordering::Greater,
        (None, None) => a.0.to_lowercase().cmp(&b.0.to_lowercase()),
    });
    found
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn links_and_task_dates_by_line() {
        let r = scan("see [[Plan#Goals|the plan]] and ![[pic.png]]\n- [x] call ✅ 2026-11-24\n- [ ] later ⏳ 2026-11-25 📅 2026-11-30\n![[Plan]]\n");
        assert_eq!(r.links, vec![("plan".to_string(), 0), ("pic.png".to_string(), 0), ("plan".to_string(), 3)]);
        assert_eq!(r.dates, vec![("2026-11-24".to_string(), 1), ("2026-11-25".to_string(), 2), ("2026-11-30".to_string(), 2)]);
    }
}
