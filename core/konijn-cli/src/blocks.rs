//! Blocks, on the vault's files: a note's outline as JSON (`blocks_get`),
//! a block added to a day's page when the app can't (`blocks_add`), and the
//! blocks that link to a note (`refs`). Konijn's notes are outlines: a block
//! is a list item with its continuation lines and what is nested under it
//! (`konijn_markdown::outline`).

use std::path::{Path, PathBuf};

use konijn_app::refs;
use konijn_markdown::outline::{self, Outline};
use konijn_markdown::{self as md, LineKind};
use serde_json::{Value, json};

use crate::tools::ToolError;

/// Today, `YYYY-MM-DD`, in local time.
pub fn today() -> String {
    let t = konijn_runtime::local_now();
    format!("{:04}-{:02}-{:02}", t.year, t.month, t.day)
}

/// A day's page where Konijn keeps it by default (`daily/D/D.md`).
pub fn default_day_path(day: &str) -> String {
    format!("daily/{day}/{day}.md")
}

/// `path` (vault-relative or absolute, `.md` optional) as a file of `vault`.
fn file(vault: &Path, path: &str) -> PathBuf {
    let p = Path::new(path);
    let p = if p.is_absolute() { p.to_path_buf() } else { vault.join(path) };
    if p.extension().is_none() { p.with_extension("md") } else { p }
}

fn rel(vault: &Path, abs: &Path) -> String {
    abs.strip_prefix(vault).unwrap_or(abs).to_string_lossy().into_owned()
}

/// The blocks of `text`: list items (with what is under them) and the
/// other lines of text at the top, in order.
pub fn tree(text: &str) -> Vec<Value> {
    let doc = md::parse(text);
    let units: Vec<u16> = text.encode_utf16().collect();
    let o = Outline::new(&doc, &units);
    let line_text = |l: usize| String::from_utf16_lossy(&units[doc.lines[l].range.clone()]);
    let content = |l: usize| String::from_utf16_lossy(&units[doc.lines[l].content.clone()]);
    fn item(o: &Outline, doc: &md::Document, i: usize, line_text: &dyn Fn(usize) -> String, content: &dyn Fn(usize) -> String) -> Value {
        let it = &o.items[i];
        let l = &doc.lines[it.line];
        let task = l.list.as_ref().and_then(|m| m.task.as_ref()).map(|t| t.state.to_string());
        let first = content(it.line);
        let more: Vec<String> = (it.line + 1..it.content_end).map(|k| line_text(k).trim().to_string()).collect();
        let last = more.last().cloned().unwrap_or_else(|| first.clone());
        let id = last.trim_end().rsplit_once(" ^").map(|(_, id)| id.to_string()).filter(|id| !id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-'));
        let children: Vec<Value> = o.children(i).into_iter().map(|c| item(o, doc, c, line_text, content)).collect();
        let mut v = json!({ "line": it.line + 1, "text": first.trim() });
        if !more.is_empty() {
            v["more"] = json!(more);
        }
        if let Some(t) = task {
            v["task"] = json!(t);
        }
        if let Some(id) = id {
            v["id"] = json!(id);
        }
        if !children.is_empty() {
            v["children"] = json!(children);
        }
        v
    }
    let mut out = Vec::new();
    let mut li = 0;
    while li < doc.lines.len() {
        if let Some(i) = o.item_at(li).filter(|&i| o.items[i].level == 0 || o.items[i].parent.is_none()) {
            out.push(item(&o, &doc, i, &line_text, &content));
            li = o.items[i].end.max(li + 1);
            continue;
        }
        let l = &doc.lines[li];
        let skip = matches!(l.kind, LineKind::Blank | LineKind::FrontmatterFence | LineKind::Frontmatter { .. }) || o.owner(li).is_some();
        if !skip {
            out.push(json!({ "line": li + 1, "text": line_text(li).trim(), "kind": "text" }));
        }
        li += 1;
    }
    out
}

/// `blocks_get` on the file.
pub fn get(vault: &Path, path: &str) -> Result<Value, ToolError> {
    let f = file(vault, path);
    let text = std::fs::read_to_string(&f).map_err(|e| ToolError::failed(format!("{}: {e}", f.display())))?;
    Ok(json!({ "path": rel(vault, &f), "blocks": tree(&text) }))
}

/// `blocks_add` on the file (made if missing): a new block at the end, or
/// the text under the last top-level block.
pub fn add(vault: &Path, path: &str, text: &str, title: Option<&str>, under_last: bool) -> Result<Value, ToolError> {
    let f = file(vault, path);
    let old = match std::fs::read_to_string(&f) {
        Ok(t) => t,
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(e) => return Err(ToolError::failed(format!("{}: {e}", f.display()))),
    };
    let block = outline::block(title, text);
    if block.is_empty() {
        return Err(ToolError::invalid("nothing to add: give text (or a title)"));
    }
    let under = outline::as_items(text, 1);
    let (new, _) = if under_last && title.is_none() { outline::append_under_last(&old, &under).unwrap_or_else(|| outline::append(&old, &block)) } else { outline::append(&old, &block) };
    if let Some(dir) = f.parent() {
        std::fs::create_dir_all(dir).map_err(|e| ToolError::failed(format!("{}: {e}", dir.display())))?;
    }
    std::fs::write(&f, new).map_err(|e| ToolError::failed(format!("{}: {e}", f.display())))?;
    Ok(json!({ "path": rel(vault, &f) }))
}

/// The note at `path` rewritten as an outline (`outline::convert`), unless
/// it is one already.
pub fn convert(vault: &Path, path: &str) -> Result<Value, ToolError> {
    let f = file(vault, path);
    let old = std::fs::read_to_string(&f).map_err(|e| ToolError::failed(format!("{}: {e}", f.display())))?;
    let new = outline::convert(&old);
    let changed = new != old;
    if changed {
        std::fs::write(&f, new).map_err(|e| ToolError::failed(format!("{}: {e}", f.display())))?;
    }
    Ok(json!({ "path": rel(vault, &f), "changed": changed }))
}

/// Every note of the vault (hidden folders skipped), vault-relative.
fn notes(vault: &Path) -> Vec<String> {
    let mut out = Vec::new();
    let mut stack = vec![vault.to_path_buf()];
    while let Some(dir) = stack.pop() {
        let Ok(entries) = std::fs::read_dir(&dir) else { continue };
        for e in entries.flatten() {
            let name = e.file_name().to_string_lossy().into_owned();
            if name.starts_with('.') || name == "node_modules" {
                continue;
            }
            let p = e.path();
            if p.is_dir() {
                stack.push(p);
            } else if name.to_lowercase().ends_with(".md") {
                out.push(rel(vault, &p));
            }
        }
    }
    out.sort();
    out
}

/// The note a wiki link's target finds among `all` (by path, else by name;
/// the shortest path wins).
fn resolve<'a>(all: &'a [String], target: &str) -> Option<&'a String> {
    let t = target.trim().trim_end_matches(".md").to_lowercase();
    if let Some(p) = all.iter().find(|p| p.to_lowercase().trim_end_matches(".md") == t) {
        return Some(p);
    }
    all.iter()
        .filter(|p| {
            let stem = Path::new(p.as_str()).file_stem().map(|s| s.to_string_lossy().to_lowercase()).unwrap_or_default();
            stem == t || p.to_lowercase().trim_end_matches(".md").ends_with(&format!("/{t}"))
        })
        .min_by_key(|p| (p.matches('/').count(), p.len()))
}

/// `refs`: the blocks of other notes that link to `path`; for a day's page
/// (`day`), also the tasks dated that day.
pub fn references(vault: &Path, path: &str, day: Option<&str>) -> Result<Value, ToolError> {
    let target = rel(vault, &file(vault, path));
    let all = notes(vault);
    let mut found = Vec::new();
    for src in &all {
        if *src == target {
            continue;
        }
        let Ok(text) = std::fs::read_to_string(vault.join(src)) else { continue };
        let r = refs::scan(&text);
        let mut lines: Vec<u32> = r.links.iter().filter(|(t, _)| resolve(&all, t) == Some(&target)).map(|(_, l)| *l).collect();
        if let Some(day) = day {
            lines.extend(r.dates.iter().filter(|(d, _)| d == day).map(|(_, l)| *l));
        }
        if lines.is_empty() {
            continue;
        }
        lines.sort_unstable();
        lines.dedup();
        let doc = md::parse(&text);
        let units: Vec<u16> = text.encode_utf16().collect();
        let o = Outline::new(&doc, &units);
        for l in lines {
            let l = l as usize;
            let (start, end) = match o.owner(l) {
                Some(i) => (o.items[i].line, o.items[i].end),
                None => (l, l + 1),
            };
            let block: Vec<String> = (start..end).map(|k| String::from_utf16_lossy(&units[doc.lines[k].range.clone()])).collect();
            found.push(json!({ "path": src, "line": l + 1, "block": block.join("\n") }));
        }
    }
    Ok(json!({ "path": target, "references": found }))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_tree_of_blocks() {
        let t = tree("---\na: 1\n---\n# Day\n- one\n  more ^x1\n\t- [x] sub\n- two\n");
        assert_eq!(
            Value::Array(t),
            json!([
                { "line": 4, "text": "# Day", "kind": "text" },
                { "line": 5, "text": "one", "more": ["more ^x1"], "id": "x1", "children": [{ "line": 7, "text": "sub", "task": "x" }] },
                { "line": 8, "text": "two" },
            ])
        );
    }

    #[test]
    fn adding_and_references_on_files() {
        let dir = tempfile::tempdir().unwrap();
        let v = dir.path();
        add(v, "daily/2026-11-24/2026-11-24", "first\n\nsecond", None, false).unwrap();
        add(v, "daily/2026-11-24/2026-11-24.md", "under", None, true).unwrap();
        assert_eq!(std::fs::read_to_string(v.join("daily/2026-11-24/2026-11-24.md")).unwrap(), "- first\n\t- second\n\t- under\n");
        std::fs::write(v.join("Topic.md"), "x\n").unwrap();
        std::fs::write(v.join("A.md"), "- about [[topic]]\n\t- detail\n- [x] done ✅ 2026-11-24\n").unwrap();
        let r = references(v, "Topic", None).unwrap();
        assert_eq!(r["references"], json!([{ "path": "A.md", "line": 1, "block": "- about [[topic]]\n\t- detail" }]));
        let r = references(v, "daily/2026-11-24/2026-11-24.md", Some("2026-11-24")).unwrap();
        assert_eq!(r["references"][0]["block"], "- [x] done ✅ 2026-11-24");
    }
}
