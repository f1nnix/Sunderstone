//! Changing task lines in note files.
//!
//! Every change is read → locate → edit → compare-and-swap write: the file
//! is only replaced if nobody wrote it since it was read (otherwise the whole
//! thing is redone on the fresh contents), so edits never clobber changes
//! made by the editor or other programs. The open note picks the change up
//! like any external edit (merged with unsaved typing, undoable).

use std::io;
use std::path::Path;

use chrono::NaiveDate;
use safire_markdown::tasks::{Priority, TaskLine};

use super::index::parse_tasks;
use crate::disk::{self, Stamp};

/// How to find the task line again.
#[derive(Clone, Debug, PartialEq)]
pub enum Locator {
    /// The task with this `^id`.
    BlockId(String),
    /// The line that read `raw` at `line` when it was indexed (found again
    /// by its text if lines moved).
    Line { line: usize, raw: String },
}

#[derive(Clone, Debug, PartialEq)]
pub enum TaskEdit {
    /// Plan for a day (`None`: unplan).
    SetDay(Option<NaiveDate>),
    /// Check off; a recurring task gets its next occurrence above.
    Complete(NaiveDate),
    Reopen,
    Cancel(NaiveDate),
    /// A plain-text title from Reminders (see [`TaskLine::set_title`]).
    SetTitle(String),
    SetPriority(Priority),
    SetBlockId(String),
}

#[derive(Clone, Debug, PartialEq)]
pub struct Request {
    pub locator: Locator,
    pub edits: Vec<TaskEdit>,
}

fn locate(path: &Path, text: &str, locator: &Locator) -> Option<usize> {
    let tasks = parse_tasks(path, text);
    match locator {
        Locator::BlockId(id) => tasks.iter().find(|t| t.block_id() == Some(id.as_str())).map(|t| t.line),
        Locator::Line { line, raw } => {
            if let Some(t) = tasks.iter().find(|t| t.line == *line && t.raw == *raw) {
                return Some(t.line);
            }
            let mut same = tasks.iter().filter(|t| t.raw == *raw);
            let first = same.next()?;
            same.next().is_none().then_some(first.line)
        }
    }
}

/// Apply `requests` to the note at `path` in one write. Returns, per
/// request, whether its task was found (and so changed).
pub fn edit_file(path: &Path, requests: &[Request]) -> io::Result<Vec<bool>> {
    for _attempt in 0..4 {
        let file = disk::read_note(path)?;
        if file.lossy {
            return Err(io::Error::other("the note isn't valid UTF-8"));
        }
        let mut text = file.text.clone();
        let mut found = vec![false; requests.len()];
        for (i, request) in requests.iter().enumerate() {
            let Some(ix) = locate(path, &text, &request.locator) else { continue };
            let mut lines: Vec<String> = text.split('\n').map(str::to_string).collect();
            let Some(mut task) = TaskLine::parse(&lines[ix]) else { continue };
            let mut above = Vec::new();
            let mut keep = true;
            for edit in &request.edits {
                match edit {
                    TaskEdit::SetDay(day) => task.set_day(*day),
                    TaskEdit::Complete(on) => {
                        if !task.task().is_open() {
                            continue;
                        }
                        let done = task.clone().complete(*on);
                        above.extend(done.next);
                        match done.line.and_then(|l| TaskLine::parse(&l)) {
                            Some(line) => task = line,
                            None => keep = false,
                        }
                    }
                    TaskEdit::Reopen => task.reopen(),
                    TaskEdit::Cancel(on) => task.cancel(*on),
                    TaskEdit::SetTitle(title) => task.set_title(title),
                    TaskEdit::SetPriority(p) => task.set_priority(*p),
                    TaskEdit::SetBlockId(id) => task.set_block_id(Some(id)),
                }
                if !keep {
                    break;
                }
            }
            let mut replacement = above;
            if keep {
                replacement.push(task.into_text());
            }
            lines.splice(ix..ix + 1, replacement);
            text = lines.join("\n");
            found[i] = true;
        }
        if text == file.text {
            return Ok(found);
        }
        // Compare and swap: only write over the version we read.
        if Stamp::of(path)? != file.stamp {
            continue;
        }
        disk::write_note(path, &text, file.format)?;
        return Ok(found);
    }
    Err(io::Error::other("the note keeps changing"))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::path::PathBuf;

    fn temp(name: &str, text: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("safire-task-edit-{name}-{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let path = dir.join("Note.md");
        fs::write(&path, text).unwrap();
        path
    }

    fn d(s: &str) -> NaiveDate {
        NaiveDate::parse_from_str(s, "%Y-%m-%d").unwrap()
    }

    #[test]
    fn edits_by_id_and_by_line() {
        let path = temp("basic", "# T\r\n- [ ] One ^a1\r\n- [ ] Two\r\n");
        let reqs = vec![
            Request { locator: Locator::BlockId("a1".into()), edits: vec![TaskEdit::SetDay(Some(d("2026-11-14")))] },
            Request { locator: Locator::Line { line: 5, raw: "- [ ] Two".into() }, edits: vec![TaskEdit::Complete(d("2026-11-13"))] },
            Request { locator: Locator::BlockId("missing".into()), edits: vec![TaskEdit::Reopen] },
        ];
        assert_eq!(edit_file(&path, &reqs).unwrap(), vec![true, true, false]);
        // Line endings survive.
        assert_eq!(fs::read_to_string(&path).unwrap(), "# T\r\n- [ ] One ⏳ 2026-11-14 ^a1\r\n- [x] Two\r\n");
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn recurring_completion_inserts_next_above() {
        let path = temp("recur", "- [ ] Water 🔁 every day ⏳ 2026-11-13 ^w1\n");
        let reqs = vec![Request { locator: Locator::BlockId("w1".into()), edits: vec![TaskEdit::Complete(d("2026-11-13"))] }];
        edit_file(&path, &reqs).unwrap();
        assert_eq!(
            fs::read_to_string(&path).unwrap(),
            "- [ ] Water 🔁 every day ⏳ 2026-11-14\n- [x] Water 🔁 every day ⏳ 2026-11-13 ✅ 2026-11-13 ^w1\n"
        );
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }

    #[test]
    fn ignores_lookalikes_in_code() {
        let path = temp("code", "```\n- [ ] X ^c1\n```\n- [ ] X ^c1\n");
        let reqs = vec![Request { locator: Locator::BlockId("c1".into()), edits: vec![TaskEdit::Cancel(d("2026-11-13"))] }];
        edit_file(&path, &reqs).unwrap();
        assert_eq!(fs::read_to_string(&path).unwrap(), "```\n- [ ] X ^c1\n```\n- [-] X ^c1\n");
        let _ = fs::remove_dir_all(path.parent().unwrap());
    }
}
