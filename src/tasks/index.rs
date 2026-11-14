//! Every task in the vault, kept up to date cheaply: a file is only read
//! again when its stamp changed.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::sync::{Arc, OnceLock};

use chrono::NaiveDate;
use regex::Regex;
use safire_markdown::properties::{Properties, parse_properties};
use safire_markdown::tasks::{Task, plain_text};

use crate::disk::{self, Stamp};

/// The property that marks a checklist note.
pub const CHECKLIST: &str = "checklist";

/// One task line.
#[derive(Clone, Debug, PartialEq)]
pub struct TaskItem {
    pub path: PathBuf,
    /// Zero-based line number in the file.
    pub line: usize,
    /// The whole line as it is in the file.
    pub raw: String,
    pub task: Task,
    /// The description as plain text.
    pub title: String,
}

impl TaskItem {
    pub fn day(&self) -> Option<NaiveDate> {
        self.task.day()
    }

    pub fn is_open(&self) -> bool {
        self.task.is_open()
    }

    pub fn block_id(&self) -> Option<&str> {
        self.task.block_id.as_deref()
    }
}

/// What the index knows about one file.
#[derive(Clone, Debug)]
pub enum FileState {
    Parsed { stamp: Stamp, tasks: Arc<Vec<TaskItem>>, props: Arc<Properties> },
    /// Exists but couldn't be read (permissions, not UTF-8).
    Unreadable,
}

#[derive(Clone, Debug, Default)]
pub struct TaskIndex {
    files: HashMap<PathBuf, FileState>,
}

fn has_task_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?m)^[ \t>]*(?:[-*+]|[0-9]+[.)])[ \t]+\[[^\]]\]").unwrap())
}

/// Task lines of a note: list items with a box, outside code blocks,
/// comments and frontmatter.
pub fn parse_tasks(path: &Path, text: &str) -> Vec<TaskItem> {
    if !has_task_re().is_match(text) {
        return Vec::new();
    }
    let doc = safire_markdown::parse(text);
    let mut out = Vec::new();
    for (ix, line) in doc.lines.iter().enumerate() {
        let Some(list) = &line.list else { continue };
        if list.task.is_none() {
            continue;
        }
        let raw = &text[line.range.clone()];
        let Some(task) = safire_markdown::tasks::parse_task(raw) else { continue };
        let title = plain_text(&raw[task.description.clone()]);
        out.push(TaskItem { path: path.to_path_buf(), line: ix, raw: raw.to_string(), task, title });
    }
    out
}

impl TaskIndex {
    /// Bring the index in line with `notes` (every note path in the vault).
    /// Returns whether anything changed.
    pub fn refresh(&mut self, notes: &[PathBuf]) -> bool {
        let mut changed = false;
        let wanted: std::collections::HashSet<&PathBuf> = notes.iter().collect();
        let before = self.files.len();
        self.files.retain(|p, _| wanted.contains(p));
        changed |= self.files.len() != before;
        for path in notes {
            changed |= self.refresh_file(path);
        }
        changed
    }

    /// Re-read one file if it changed. Returns whether its tasks changed.
    pub fn refresh_file(&mut self, path: &Path) -> bool {
        let stamp = match Stamp::of(path) {
            Ok(s) => s,
            Err(_) => return self.files.remove(path).is_some(),
        };
        if let Some(FileState::Parsed { stamp: old, .. }) = self.files.get(path)
            && *old == stamp
        {
            return false;
        }
        let state = match disk::read_note(path) {
            Ok(file) if !file.lossy => FileState::Parsed {
                stamp: file.stamp,
                tasks: Arc::new(parse_tasks(path, &file.text)),
                props: Arc::new(parse_properties(&file.text)),
            },
            Ok(_) => FileState::Unreadable,
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => return self.files.remove(path).is_some(),
            Err(_) => FileState::Unreadable,
        };
        let changed = match (self.files.get(path), &state) {
            (Some(FileState::Parsed { tasks: a, props: pa, .. }), FileState::Parsed { tasks: b, props: pb, .. }) => a != b || pa != pb,
            (Some(FileState::Unreadable), FileState::Unreadable) => false,
            _ => true,
        };
        self.files.insert(path.to_path_buf(), state);
        changed
    }

    pub fn tasks(&self) -> impl Iterator<Item = &TaskItem> {
        self.files.values().flat_map(|f| match f {
            FileState::Parsed { tasks, .. } => tasks.as_slice(),
            FileState::Unreadable => &[],
        })
    }

    /// The note's properties (frontmatter).
    pub fn properties(&self, path: &Path) -> Option<&Properties> {
        match self.files.get(path) {
            Some(FileState::Parsed { props, .. }) => Some(props),
            _ => None,
        }
    }

    /// The note is marked `checklist: true`: its boxes are a list to tick
    /// off, not tasks to plan.
    pub fn is_checklist(&self, path: &Path) -> bool {
        self.properties(path).is_some_and(|p| p.is_true(CHECKLIST))
    }

    pub fn state(&self, path: &Path) -> Option<&FileState> {
        self.files.get(path)
    }

    pub fn file_tasks(&self, path: &Path) -> &[TaskItem] {
        match self.files.get(path) {
            Some(FileState::Parsed { tasks, .. }) => tasks.as_slice(),
            _ => &[],
        }
    }

    /// Tasks by block id; more than one entry means the id is duplicated.
    pub fn by_block_id(&self) -> HashMap<&str, Vec<&TaskItem>> {
        let mut map: HashMap<&str, Vec<&TaskItem>> = HashMap::new();
        for t in self.tasks() {
            if let Some(id) = t.block_id() {
                map.entry(id).or_default().push(t);
            }
        }
        for v in map.values_mut() {
            v.sort_by(|a, b| a.path.cmp(&b.path).then(a.line.cmp(&b.line)));
        }
        map
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn finds_tasks_outside_code() {
        let text = "# Note\n- [ ] One ⏳ 2026-11-14 ^a1\n```\n- [ ] not a task\n```\n> - [x] Quoted\n%%\n- [ ] hidden\n%%\n1. [ ] Numbered\n";
        let tasks = parse_tasks(Path::new("/v/n.md"), text);
        let titles: Vec<_> = tasks.iter().map(|t| (t.line, t.title.as_str())).collect();
        assert_eq!(titles, vec![(1, "One"), (5, "Quoted"), (9, "Numbered")]);
        assert_eq!(tasks[0].block_id(), Some("a1"));
        assert!(parse_tasks(Path::new("/v/n.md"), "no tasks [[here]]").is_empty());
    }

    #[test]
    fn knows_checklist_notes() {
        let dir = std::env::temp_dir().join(format!("safire-index-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).unwrap();
        let (list, plain) = (dir.join("Packing.md"), dir.join("Work.md"));
        std::fs::write(&list, "---\nchecklist: true\n---\n- [ ] Passport\n").unwrap();
        std::fs::write(&plain, "- [ ] Report\n").unwrap();
        let mut index = TaskIndex::default();
        assert!(index.refresh(&[list.clone(), plain.clone()]));
        assert!(index.is_checklist(&list));
        assert!(!index.is_checklist(&plain));
        // Unmarking is a change even though the tasks stay the same.
        std::thread::sleep(std::time::Duration::from_millis(5));
        std::fs::write(&list, "---\nchecklist: false\n---\n- [ ] Passport\n").unwrap();
        assert!(index.refresh_file(&list));
        assert!(!index.is_checklist(&list));
        let _ = std::fs::remove_dir_all(&dir);
    }
}
