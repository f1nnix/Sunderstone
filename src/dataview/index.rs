//! What Dataview knows about every note: a record per Markdown file with its
//! frontmatter, inline fields (`key:: value`), tags, links, headings and
//! list items (tasks included), kept up to date by file stamp. The engine
//! hands records to the JavaScript runtime, which turns them into Dataview
//! pages; it asks only for what changed since it last asked.

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::{Arc, LazyLock};

use regex::Regex;
use serde_json::{Value, json};

use crate::plugins::host::{FileEntry, list_vault};
use crate::plugins::meta;

/// `[key:: value]` and `(key:: value)`.
static BRACKETED: LazyLock<Regex> =
    LazyLock::new(|| Regex::new(r"\[([^\[\]():]+?)::[ \t]*([^\]]*)\]|\(([^\[\]():]+?)::[ \t]*([^)]*)\)").unwrap());
/// `key:: value` taking the whole line (after a quote, list marker or task box).
static FULL_LINE: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"^(?:[ \t]*>)*[ \t]*(?:(?:[-*+]|\d+[.)])[ \t]+(?:\[.\][ \t]+)?)?([^\[\]():`]+?)::[ \t]*(.*)$").unwrap()
});
static BLOCK_ID: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?:^|\s)\^([A-Za-z0-9-]+)\s*$").unwrap());
static TAG: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?:^|[\s(])#([\p{L}\p{N}_/\-]+)").unwrap());

/// Inline fields of one line: `(key, raw value)`.
pub fn inline_fields(line: &str) -> Vec<(String, String)> {
    let mut out = Vec::new();
    let code_free = strip_code(line);
    for c in BRACKETED.captures_iter(&code_free) {
        let (k, v) = match (c.get(1), c.get(2), c.get(3), c.get(4)) {
            (Some(k), Some(v), _, _) | (_, _, Some(k), Some(v)) => (k.as_str(), v.as_str()),
            _ => continue,
        };
        if let Some(key) = clean_key(k) {
            out.push((key, v.trim().to_string()));
        }
    }
    if out.is_empty()
        && let Some(c) = FULL_LINE.captures(&code_free)
        && let Some(key) = clean_key(&c[1])
    {
        out.push((key, c[2].trim().to_string()));
    }
    out
}

/// A field name as written, without the markup around it (`**Due**`).
fn clean_key(raw: &str) -> Option<String> {
    let key = raw.trim().trim_matches(|c| c == '*' || c == '_' || c == '~' || c == '=').trim();
    let plausible = !key.is_empty() && key.chars().count() <= 64 && !key.contains("://") && !key.starts_with('#');
    plausible.then(|| key.to_string())
}

/// The line with inline code blanked out (fields and tags in it don't count).
fn strip_code(line: &str) -> String {
    let mut out = String::with_capacity(line.len());
    for (i, part) in line.split('`').enumerate() {
        if i > 0 {
            out.push(' ');
        }
        if i % 2 == 0 {
            out.push_str(part);
        } else {
            out.extend(std::iter::repeat_n(' ', part.len()));
        }
    }
    out
}

fn line_tags(text: &str) -> Vec<String> {
    TAG.captures_iter(&strip_code(text))
        .map(|c| c[1].to_string())
        .filter(|t| !t.chars().all(|c| c.is_ascii_digit()))
        .map(|t| format!("#{t}"))
        .collect()
}

fn day(d: Option<chrono::NaiveDate>) -> Value {
    d.map(|d| json!(d.format("%Y-%m-%d").to_string())).unwrap_or(Value::Null)
}

/// The list items of a note: tasks and plain items, with their nesting.
fn lists(text: &str, files: &[FileEntry], path: &str) -> Vec<Value> {
    let doc = safire_markdown::parse(text);
    let mut out = Vec::new();
    // (level, line) of the items above, to find each item's parent.
    let mut stack: Vec<(u8, usize)> = Vec::new();
    let mut section: Option<String> = None;
    let mut previous_was_item = false;
    for (ix, line) in doc.lines.iter().enumerate() {
        if let safire_markdown::LineKind::Heading { .. } = line.kind {
            section = Some(text[line.content.clone()].trim().to_string());
        }
        let in_code = line.block.is_some_and(|b| matches!(doc.blocks[b].kind, safire_markdown::BlockKind::Code { .. } | safire_markdown::BlockKind::Comment | safire_markdown::BlockKind::Frontmatter));
        let Some(list) = line.list.as_ref().filter(|_| !in_code) else {
            // A blank line or a paragraph ends a list (indented text continues it).
            if line.indent_level == 0 && !matches!(line.kind, safire_markdown::LineKind::Blank) {
                stack.clear();
            }
            if !matches!(line.kind, safire_markdown::LineKind::Blank) && line.indent_level > 0 && previous_was_item
                && let Some(last) = out.last_mut().and_then(Value::as_object_mut)
            {
                let count = last.get("lineCount").and_then(Value::as_u64).unwrap_or(1);
                last.insert("lineCount".into(), json!(count + 1));
                continue;
            }
            previous_was_item = false;
            continue;
        };
        previous_was_item = true;
        while stack.last().is_some_and(|(level, _)| *level >= list.level) {
            stack.pop();
        }
        let parent = stack.last().map(|(_, l)| *l);
        stack.push((list.level, ix));
        let raw = &text[line.range.clone()];
        let mut content = text[line.content.clone()].to_string();
        let block = BLOCK_ID.captures(&content).map(|c| c[1].to_string());
        if let Some(m) = BLOCK_ID.find(&content) {
            content.truncate(m.start());
        }
        let links: Vec<Value> = meta::raw_links(&content)
            .into_iter()
            .map(|(target, display, _, embed)| json!({ "target": target, "path": meta::resolve_link(files, &target, Some(path)), "display": display, "embed": embed }))
            .collect();
        let fields: Vec<Value> = inline_fields(&content).into_iter().map(|(k, v)| json!([k, v])).collect();
        let mut item = json!({
            "line": ix,
            "level": list.level,
            "parent": parent,
            "symbol": text[list.marker.clone()].to_string(),
            "text": content.trim_end(),
            "raw": raw,
            "section": section,
            "tags": line_tags(&content),
            "links": links,
            "fields": fields,
            "block": block,
            "lineCount": 1,
            "status": Value::Null,
        });
        if let Some(task) = list.task.as_ref() {
            item["status"] = json!(task.state.to_string());
            if let Some(t) = safire_markdown::tasks::parse_task(raw) {
                item["dates"] = json!({
                    "due": day(t.due), "scheduled": day(t.scheduled), "start": day(t.start),
                    "created": day(t.created), "completion": day(t.done), "cancelled": day(t.cancelled),
                });
                item["priority"] = json!(format!("{:?}", t.priority).to_lowercase());
                item["recurrence"] = json!(t.recurrence);
            }
        }
        out.push(item);
    }
    out
}

/// A note's record for the runtime (see `runtime.js`, `pageOf`).
pub fn record(entry: &FileEntry, text: &str, files: &[FileEntry]) -> Value {
    let has_front = text.starts_with("---\n") || text.starts_with("---\r\n");
    let frontmatter = if has_front { meta::properties_json(text) } else { Value::Null };
    let mut fields = Vec::new();
    for (line_no, line) in meta::prose_lines(text) {
        for (k, v) in inline_fields(line) {
            fields.push(json!([k, v, line_no]));
        }
    }
    json!({
        "path": entry.path,
        "ctime": entry.created,
        "mtime": entry.modified,
        "size": entry.size,
        "frontmatter": frontmatter,
        "fields": fields,
        "tags": meta::tags(text).into_iter().map(|t| format!("#{t}")).collect::<Vec<_>>(),
        "links": meta::links_json(files, text, &entry.path),
        "headings": meta::headings(text),
        "lists": lists(text, files, &entry.path),
    })
}

struct Rec {
    stamp: (u64, u64),
    /// The index generation at which this record last changed.
    generation: u64,
    value: Arc<Value>,
}

/// Every note's record, and what changed when.
pub struct Index {
    root: PathBuf,
    pub files: Arc<Vec<FileEntry>>,
    pub folders: Arc<Vec<String>>,
    records: HashMap<String, Rec>,
    /// Notes gone, with the generation they went at.
    removed: Vec<(u64, String)>,
    /// Removals at or before this generation may be missing from `removed`.
    log_start: u64,
    pub generation: u64,
    /// Files may have changed since the last refresh.
    pub dirty: bool,
}

impl Index {
    pub fn new(root: PathBuf) -> Self {
        Self { root, files: Arc::default(), folders: Arc::default(), records: HashMap::new(), removed: Vec::new(), log_start: 0, generation: 0, dirty: true }
    }

    /// List the vault again and re-read the notes whose stamp changed.
    pub fn refresh(&mut self) {
        if !self.dirty {
            return;
        }
        self.dirty = false;
        let listing = list_vault(&self.root);
        let next_generation = self.generation + 1;
        let mut changed = false;
        let mut seen = std::collections::HashSet::new();
        // Records are built with the new listing (links resolve against it).
        let files = listing.files.clone();
        for f in files.iter().filter(|f| f.ext == "md") {
            seen.insert(f.path.as_str());
            let stamp = (f.modified, f.size);
            if self.records.get(&f.path).is_some_and(|r| r.stamp == stamp) {
                continue;
            }
            let Ok(bytes) = std::fs::read(self.root.join(&f.path)) else { continue };
            let text = crate::disk::decode(&bytes).0;
            let value = Arc::new(record(f, &text, &files));
            self.records.insert(f.path.clone(), Rec { stamp, generation: next_generation, value });
            changed = true;
        }
        let gone: Vec<String> = self.records.keys().filter(|p| !seen.contains(p.as_str())).cloned().collect();
        for p in gone {
            self.records.remove(&p);
            self.removed.push((next_generation, p));
            changed = true;
        }
        let structure = self.files.len() != listing.files.len() || *self.folders != *listing.folders;
        self.files = listing.files;
        self.folders = listing.folders;
        if changed || structure {
            self.generation = next_generation;
        }
        // Keep the removal log short: a runtime that is far behind gets everything.
        if self.removed.len() > 4096 {
            self.log_start = self.removed[2047].0;
            self.removed.drain(..2048);
        }
    }

    /// Records changed after generation `since` (all of them for 0 or when
    /// the log doesn't reach back that far), as JSON text.
    pub fn since(&self, since: u64) -> String {
        let full = since == 0 || since > self.generation || since < self.log_start;
        let pages: Vec<&Value> =
            self.records.values().filter(|r| full || r.generation > since).map(|r| r.value.as_ref()).collect();
        let removed: Vec<&str> = if full { Vec::new() } else { self.removed.iter().filter(|(g, _)| *g > since).map(|(_, p)| p.as_str()).collect() };
        let others: Vec<Value> = self
            .files
            .iter()
            .filter(|f| f.ext != "md")
            .map(|f| json!({ "path": f.path, "ctime": f.created, "mtime": f.modified, "size": f.size }))
            .collect();
        json!({ "gen": self.generation, "full": full, "pages": pages, "removed": removed, "folders": self.folders.as_ref(), "files": others }).to_string()
    }

    /// The text of a file in the vault (`None` outside it or if unreadable).
    pub fn read(&self, rel: &str) -> Option<String> {
        let path = crate::plugins::host::vault_path(&self.root, rel).ok()?;
        let bytes = std::fs::read(path).ok()?;
        Some(crate::disk::decode(&bytes).0)
    }

    /// Re-read one note now if it changed (the note a block runs in).
    pub fn touch(&mut self, rel: &str) {
        let Some(rec) = self.records.get(rel) else {
            self.dirty = true;
            return;
        };
        let Ok(md) = std::fs::metadata(self.root.join(rel)) else {
            self.dirty = true;
            return;
        };
        let modified = md.modified().ok().and_then(|t| t.duration_since(std::time::UNIX_EPOCH).ok()).map(|d| d.as_millis() as u64).unwrap_or(0);
        if (modified, md.len()) != rec.stamp {
            self.dirty = true;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_inline_fields() {
        assert_eq!(inline_fields("Rating:: 9"), vec![("Rating".to_string(), "9".to_string())]);
        assert_eq!(inline_fields("- [ ] Task [due:: 2026-11-20] and (mood:: good)"), vec![
            ("due".to_string(), "2026-11-20".to_string()),
            ("mood".to_string(), "good".to_string())
        ]);
        assert_eq!(inline_fields("**Due Date**:: tomorrow"), vec![("Due Date".to_string(), "tomorrow".to_string())]);
        assert!(inline_fields("see https://example.com:: no").is_empty());
        assert!(inline_fields("`code:: no`").is_empty());
        assert!(inline_fields("Just text").is_empty());
    }

    #[test]
    fn records_lists_and_tasks() {
        let entry = FileEntry {
            path: "daily/2026-11-14/Block.md".into(),
            name: "Block.md".into(),
            stem: "Block".into(),
            folder: "daily/2026-11-14".into(),
            ext: "md".into(),
            size: 1,
            modified: 2,
            created: 3,
            ino: 0,
        };
        let text = "---\ntags: [job/contoso]\nactive: true\n---\n# Plan\n- [ ] Call [[Bank]] ⏳ 2026-11-14 #money ^k3x9qa\n  - [x] Sub ✅ 2026-11-13\n- Plain\n\nmood:: fine\n";
        let r = record(&entry, text, &[]);
        assert_eq!(r["frontmatter"]["active"], true);
        assert_eq!(r["tags"], json!(["#job/contoso", "#money"]));
        assert_eq!(r["fields"], json!([["mood", "fine", 9]]));
        let lists = r["lists"].as_array().unwrap();
        assert_eq!(lists.len(), 3);
        assert_eq!(lists[0]["text"], "Call [[Bank]] ⏳ 2026-11-14 #money");
        assert_eq!(lists[0]["block"], "k3x9qa");
        assert_eq!(lists[0]["status"], " ");
        assert_eq!(lists[0]["dates"]["scheduled"], "2026-11-14");
        assert_eq!(lists[0]["section"], "Plan");
        assert_eq!(lists[0]["links"][0]["target"], "Bank");
        assert_eq!(lists[1]["parent"], 5);
        assert_eq!(lists[1]["dates"]["completion"], "2026-11-13");
        assert_eq!(lists[2]["status"], Value::Null);
        assert_eq!(lists[2]["parent"], Value::Null);
    }
}
