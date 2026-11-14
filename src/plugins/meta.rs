//! Note metadata for plugins (`app.metadata`, `app.vault.resolveLink`):
//! properties, headings, links and tags, read the way Obsidian reads them.
//! Runs on the plugin thread; the vault-wide parts are cached per file.

use std::collections::HashMap;
use std::path::Path;
use std::sync::LazyLock;

use regex::Regex;
use safire_markdown::properties::{Value as Prop, parse_properties};
use serde_json::{Value, json};

use super::host::FileEntry;

static WIKI: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(!?)\[\[([^\]\n]+?)\]\]").unwrap());
static MD_LINK: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(!?)\[([^\]\n]*)\]\(([^)\s]+\.md)(?:#[^)\s]*)?\)").unwrap());
static TAG: LazyLock<Regex> = LazyLock::new(|| Regex::new(r"(?:^|[\s(])#([\p{L}\p{N}_/\-]+)").unwrap());

/// Lines outside the frontmatter and fenced code, with their numbers.
pub(crate) fn prose_lines(text: &str) -> Vec<(usize, &str)> {
    let mut out = Vec::new();
    let mut in_front = text.starts_with("---\n") || text.starts_with("---\r\n");
    let mut fence: Option<&str> = None;
    for (i, line) in text.lines().enumerate() {
        if in_front {
            if i > 0 && matches!(line.trim_end(), "---" | "...") {
                in_front = false;
            }
            continue;
        }
        let trimmed = line.trim_start();
        if let Some(f) = fence {
            if trimmed.starts_with(f) {
                fence = None;
            }
            continue;
        }
        if trimmed.starts_with("```") {
            fence = Some("```");
            continue;
        }
        if trimmed.starts_with("~~~") {
            fence = Some("~~~");
            continue;
        }
        out.push((i, line));
    }
    out
}

pub fn properties_json(text: &str) -> Value {
    let props = parse_properties(text);
    let mut map = serde_json::Map::new();
    for (key, value) in props.entries {
        let v = match value {
            Prop::Empty => Value::Null,
            Prop::Bool(b) => json!(b),
            Prop::Number(n) => json!(n),
            Prop::Date(d) => json!(d.format("%Y-%m-%d").to_string()),
            Prop::Text(t) => json!(t),
            Prop::List(items) => json!(items),
        };
        map.insert(key, v);
    }
    Value::Object(map)
}

pub fn headings(text: &str) -> Value {
    let mut out = Vec::new();
    for (line_no, line) in prose_lines(text) {
        let level = line.bytes().take_while(|b| *b == b'#').count();
        if (1..=6).contains(&level) && line[level..].starts_with([' ', '\t']) {
            let title = line[level..].trim().trim_end_matches('#').trim_end();
            out.push(json!({ "level": level, "text": title, "line": line_no }));
        }
    }
    Value::Array(out)
}

/// `[[target|display]]` and `[display](target.md)` links: (target, display, line, embed).
pub(crate) fn raw_links(text: &str) -> Vec<(String, String, usize, bool)> {
    let mut out = Vec::new();
    for (line_no, line) in prose_lines(text) {
        for c in WIKI.captures_iter(line) {
            let inner = &c[2];
            let (target, display) = match inner.split_once('|') {
                Some((t, d)) => (t.trim().to_string(), d.trim().to_string()),
                None => (inner.trim().to_string(), inner.trim().to_string()),
            };
            out.push((target, display, line_no, &c[1] == "!"));
        }
        for c in MD_LINK.captures_iter(line) {
            let target = c[3].replace("%20", " ");
            if target.contains("://") {
                continue;
            }
            out.push((target, c[2].to_string(), line_no, &c[1] == "!"));
        }
    }
    out
}

pub fn links_json(files: &[FileEntry], text: &str, from: &str) -> Value {
    Value::Array(
        raw_links(text)
            .into_iter()
            .map(|(target, display, line, embed)| {
                json!({ "target": target, "path": resolve_link(files, &target, Some(from)), "display": display, "line": line, "embed": embed })
            })
            .collect(),
    )
}

/// Tags of a note, from its text and its `tags` property, without `#`.
pub fn tags(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut add = |t: &str| {
        let t = t.trim().trim_start_matches('#');
        if !t.is_empty() && !t.chars().all(|c| c.is_ascii_digit()) && !out.iter().any(|o| o.eq_ignore_ascii_case(t)) {
            out.push(t.to_string());
        }
    };
    match parse_properties(text).get("tags") {
        Some(Prop::List(items)) => items.iter().for_each(|t| add(t)),
        Some(Prop::Text(t)) => t.split([',', ' ']).for_each(&mut add),
        _ => {}
    }
    for (_, line) in prose_lines(text) {
        // Not inside inline code.
        let mut outside = String::new();
        for (i, part) in line.split('`').enumerate() {
            if i % 2 == 0 {
                outside.push_str(part);
                outside.push(' ');
            }
        }
        for c in TAG.captures_iter(&outside) {
            add(&c[1]);
        }
    }
    out
}

/// The file a link points to: an exact vault path (with or without `.md`),
/// else a note with that name, preferring one next to `from`, then the
/// shortest path.
pub fn resolve_link(files: &[FileEntry], link: &str, from: Option<&str>) -> Option<String> {
    let link = link.split(['#', '|']).next().unwrap_or("").trim().trim_start_matches('/');
    if link.is_empty() {
        return None;
    }
    let lower = link.to_lowercase();
    let with_md = if lower.ends_with(".md") { lower.clone() } else { format!("{lower}.md") };
    if let Some(f) = files.iter().find(|f| f.path.to_lowercase() == with_md || f.path.to_lowercase() == lower) {
        return Some(f.path.clone());
    }
    let name = lower.rsplit('/').next().unwrap_or(&lower).to_string();
    let candidates: Vec<&FileEntry> = files
        .iter()
        .filter(|f| {
            let full = f.name.to_lowercase();
            (f.ext == "md" && f.stem.to_lowercase() == name) || full == name
        })
        .filter(|f| !link.contains('/') || f.path.to_lowercase().ends_with(&with_md) || f.path.to_lowercase().ends_with(&lower))
        .collect();
    let from_folder = from.map(|f| f.rsplit_once('/').map(|(d, _)| d).unwrap_or(""));
    candidates
        .iter()
        .find(|f| Some(f.folder.as_str()) == from_folder)
        .or_else(|| candidates.iter().min_by_key(|f| (f.path.matches('/').count(), f.path.len())))
        .map(|f| f.path.clone())
}

/// The shortest link text that finds `path`: its name, or its path when
/// another note has the same name.
pub fn link_to(files: &[FileEntry], path: &str) -> String {
    let Some(file) = files.iter().find(|f| f.path == path) else {
        return path.trim_end_matches(".md").to_string();
    };
    let clash = files.iter().filter(|f| f.ext == "md" && f.stem.eq_ignore_ascii_case(&file.stem)).count() > 1;
    match (file.ext.as_str(), clash) {
        ("md", false) => file.stem.clone(),
        ("md", true) => path.trim_end_matches(".md").to_string(),
        _ if !clash => file.name.clone(),
        _ => path.to_string(),
    }
}

/// Every note's links and tags, kept up to date by file stamp.
#[derive(Default)]
pub struct Cache {
    notes: HashMap<String, Parsed>,
}

struct Parsed {
    stamp: (u64, u64),
    links: Vec<String>,
    tags: Vec<String>,
}

impl Cache {
    pub fn refresh(&mut self, root: &Path, files: &[FileEntry]) {
        let mut seen = std::collections::HashSet::new();
        for f in files.iter().filter(|f| f.ext == "md") {
            seen.insert(f.path.clone());
            let stamp = (f.modified, f.size);
            if self.notes.get(&f.path).is_some_and(|p| p.stamp == stamp) {
                continue;
            }
            let Ok(bytes) = std::fs::read(root.join(&f.path)) else { continue };
            let text = crate::disk::decode(&bytes).0;
            let links = raw_links(&text).into_iter().map(|(t, ..)| t).collect();
            self.notes.insert(f.path.clone(), Parsed { stamp, links, tags: tags(&text) });
        }
        self.notes.retain(|p, _| seen.contains(p));
    }

    pub fn backlinks(&self, files: &[FileEntry], path: &str) -> Vec<String> {
        let mut out: Vec<String> = self
            .notes
            .iter()
            .filter(|(from, p)| p.links.iter().any(|l| resolve_link(files, l, Some(from)).as_deref() == Some(path)))
            .map(|(from, _)| from.clone())
            .collect();
        out.sort();
        out
    }

    pub fn all_tags(&self) -> Value {
        let mut counts: HashMap<String, usize> = HashMap::new();
        for p in self.notes.values() {
            for t in &p.tags {
                *counts.entry(t.clone()).or_default() += 1;
            }
        }
        let mut list: Vec<(String, usize)> = counts.into_iter().collect();
        list.sort_by(|a, b| b.1.cmp(&a.1).then(a.0.cmp(&b.0)));
        Value::Array(list.into_iter().map(|(tag, count)| json!({ "tag": tag, "count": count })).collect())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn file(path: &str) -> FileEntry {
        let name = path.rsplit('/').next().unwrap().to_string();
        let (stem, ext) = name.rsplit_once('.').map(|(s, e)| (s.to_string(), e.to_string())).unwrap_or((name.clone(), String::new()));
        FileEntry {
            path: path.into(),
            folder: path.rsplit_once('/').map(|(f, _)| f.to_string()).unwrap_or_default(),
            name,
            stem,
            ext,
            size: 0,
            modified: 0,
            created: 0,
            ino: 0,
        }
    }

    #[test]
    fn reads_headings_links_and_tags() {
        let text = "---\ntags: [home, trip]\ntitle: x\n---\n# Title #\nText #idea and #2026 `#code` [[Other|that]] ![[pic.png]]\n```\n# not a heading [[No]]\n```\n## Sub\n[md](folder/Note%20B.md)\n";
        assert_eq!(headings(text), json!([{ "level": 1, "text": "Title", "line": 4 }, { "level": 2, "text": "Sub", "line": 9 }]));
        assert_eq!(tags(text), vec!["home", "trip", "idea"]);
        let files = vec![file("Other.md"), file("pic.png"), file("folder/Note B.md")];
        let links = links_json(&files, text, "Note.md");
        assert_eq!(links[0]["path"], "Other.md");
        assert_eq!(links[0]["display"], "that");
        assert_eq!(links[1]["embed"], true);
        assert_eq!(links[1]["path"], "pic.png");
        assert_eq!(links[2]["path"], "folder/Note B.md");
        assert_eq!(links.as_array().unwrap().len(), 3);
        assert_eq!(properties_json(text)["tags"], json!(["home", "trip"]));
    }

    #[test]
    fn resolves_like_obsidian() {
        let files = vec![file("a/Note.md"), file("b/c/Note.md"), file("Daily.md"), file("daily/2026-11-13.md")];
        assert_eq!(resolve_link(&files, "Note", Some("b/c/X.md")).as_deref(), Some("b/c/Note.md"));
        assert_eq!(resolve_link(&files, "Note", Some("Top.md")).as_deref(), Some("a/Note.md"));
        assert_eq!(resolve_link(&files, "daily/2026-11-13", None).as_deref(), Some("daily/2026-11-13.md"));
        assert_eq!(resolve_link(&files, "2026-11-13#Plan", None).as_deref(), Some("daily/2026-11-13.md"));
        assert_eq!(resolve_link(&files, "Missing", None), None);
        assert_eq!(link_to(&files, "a/Note.md"), "a/Note");
        assert_eq!(link_to(&files, "Daily.md"), "Daily");
    }
}
