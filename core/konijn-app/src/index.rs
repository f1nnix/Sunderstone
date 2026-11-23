//! What links resolve against: the notes and files of the vault, fuzzy
//! search for Quick Open and `[[` completion, and the link rewrite after a
//! rename (Swift `VaultIndex`, `fuzzyScore`, `Vault.updateLinks`).

use std::collections::{HashMap, HashSet};

use crate::capabilities::{FileId, ScanEntry};
use crate::paths::{file_name, has_hidden_component, is_note, parent, stem};

/// A note of the vault.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct NoteEntry {
    /// The file name without `.md`.
    pub stem: String,
    pub stem_lower: String,
    /// Vault-relative, without the extension (`Folder/Note`).
    pub rel: String,
    pub rel_lower: String,
    /// Vault-relative, with the extension: the note's identity.
    pub path: String,
}

impl NoteEntry {
    /// The folder it is in (`""` at the top).
    pub fn folder(&self) -> &str {
        parent(&self.path)
    }
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct VaultIndex {
    /// Sorted by lowercase relative path.
    pub notes: Vec<NoteEntry>,
    /// Lowercase file name → path, for every file (notes and attachments);
    /// the shallowest, then the first in path order, wins.
    files: HashMap<String, String>,
    /// Every file's path.
    paths: HashSet<String>,
    folders: HashSet<String>,
    /// File identity → current path, for notes and folders. Lets an open
    /// note follow external renames and moves (including of its folder).
    pub by_id: HashMap<FileId, String>,
}

/// Trims spaces and tabs (Swift's `.whitespaces`), not line breaks.
fn trim_ws(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() && !matches!(c, '\n' | '\r' | '\u{0b}' | '\u{0c}' | '\u{85}' | '\u{2028}' | '\u{2029}'))
}

impl VaultIndex {
    pub fn build(entries: &[ScanEntry]) -> VaultIndex {
        let mut order: Vec<&ScanEntry> = entries.iter().filter(|e| !e.rel.is_empty() && !has_hidden_component(&e.rel)).collect();
        let depth = |e: &ScanEntry| e.rel.matches('/').count();
        order.sort_by(|a, b| {
            depth(a).cmp(&depth(b)).then_with(|| a.rel.to_lowercase().cmp(&b.rel.to_lowercase())).then_with(|| a.rel.cmp(&b.rel))
        });
        let mut index = VaultIndex::default();
        for e in order {
            // A symlinked file can appear twice with one identity: the
            // first in path order keeps it.
            if e.folder {
                index.folders.insert(e.rel.clone());
                index.by_id.entry(e.id).or_insert_with(|| e.rel.clone());
                continue;
            }
            let name = file_name(&e.rel);
            index.files.entry(name.to_lowercase()).or_insert_with(|| e.rel.clone());
            index.paths.insert(e.rel.clone());
            if is_note(name) {
                let st = stem(name).to_string();
                let rel = match parent(&e.rel) {
                    "" => st.clone(),
                    dir => format!("{dir}/{st}"),
                };
                index.by_id.entry(e.id).or_insert_with(|| e.rel.clone());
                index.notes.push(NoteEntry {
                    stem_lower: st.to_lowercase(),
                    stem: st,
                    rel_lower: rel.to_lowercase(),
                    rel,
                    path: e.rel.clone(),
                });
            }
        }
        index.notes.sort_by(|a, b| a.rel_lower.cmp(&b.rel_lower).then_with(|| a.rel.cmp(&b.rel)).then_with(|| a.path.cmp(&b.path)));
        index
    }

    /// The note at `path` (vault-relative, with extension).
    pub fn note(&self, path: &str) -> Option<&NoteEntry> {
        self.notes.iter().find(|n| n.path == path)
    }

    /// A file (note or attachment) at `path`.
    pub fn has_file(&self, path: &str) -> bool {
        self.paths.contains(path)
    }

    pub fn has_folder(&self, path: &str) -> bool {
        self.folders.contains(path)
    }

    pub fn note_exists(&self, target: &str) -> bool {
        self.resolve_note(target).is_some()
    }

    /// A wiki link's note: a trailing `.md` is dropped; a target with `/`
    /// must match the vault-relative path (case-insensitively), otherwise
    /// the name matches and the shortest relative path wins.
    pub fn resolve_note(&self, target: &str) -> Option<&NoteEntry> {
        let mut t = trim_ws(target);
        while let Some(s) = t.strip_suffix(".md") {
            t = s;
        }
        if t.is_empty() {
            return None;
        }
        let lower = t.to_lowercase();
        if lower.contains('/') {
            return self.notes.iter().find(|n| n.rel_lower == lower);
        }
        self.notes.iter().filter(|n| n.stem_lower == lower).min_by_key(|n| n.rel.chars().count())
    }

    /// A link to any file: the exact vault-relative path, else the file of
    /// that name anywhere (`%20` is a space).
    pub fn resolve_file(&self, target: &str) -> Option<&str> {
        let t = trim_ws(target).replace("%20", " ");
        let t = t.trim_end_matches('/');
        if t.is_empty() {
            return None;
        }
        if let Some(p) = self.paths.get(t) {
            return Some(p);
        }
        self.files.get(&file_name(t).to_lowercase()).map(String::as_str)
    }

    /// Notes matching `query`, best first: the better of the name's score and
    /// the path's (less 5); ties go to the shorter path, then index order.
    pub fn search(&self, query: &str, limit: usize) -> Vec<&NoteEntry> {
        let mut scored: Vec<(i64, usize, usize, &NoteEntry)> = Vec::new();
        for (order, n) in self.notes.iter().enumerate() {
            let by_stem = fuzzy_score(query, &n.stem);
            let by_rel = fuzzy_score(query, &n.rel).map(|s| s - 5);
            if let Some(s) = by_stem.into_iter().chain(by_rel).max() {
                scored.push((s, n.rel.chars().count(), order, n));
            }
        }
        scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)).then(a.2.cmp(&b.2)));
        scored.into_iter().take(limit).map(|s| s.3).collect()
    }

    /// Fuzzy-matched note names for `[[` completion.
    pub fn complete(&self, query: &str, limit: usize) -> Vec<String> {
        self.search(query, limit).into_iter().map(|n| self.link_name(n)).collect()
    }

    /// Shortest unambiguous link text for a note.
    pub fn link_name(&self, note: &NoteEntry) -> String {
        if self.notes.iter().filter(|n| n.stem_lower == note.stem_lower).count() > 1 { note.rel.clone() } else { note.stem.clone() }
    }
}

/// Subsequence match, case-insensitive. Higher is better; `None` if `query`
/// is not a subsequence of `candidate`. +10 a matched character, +15 next
/// to the previous match, +20 at a word start, +50 for a prefix, less a
/// quarter of the candidate's length.
pub fn fuzzy_score(query: &str, candidate: &str) -> Option<i64> {
    if query.is_empty() {
        return Some(0);
    }
    let q: Vec<char> = query.to_lowercase().chars().filter(|c| !c.is_whitespace()).collect();
    let lower = candidate.to_lowercase();
    let c: Vec<char> = lower.chars().collect();
    let mut score = 0i64;
    let mut qi = 0;
    let mut last: Option<usize> = None;
    for (ci, &ch) in c.iter().enumerate() {
        if qi >= q.len() {
            break;
        }
        if ch != q[qi] {
            continue;
        }
        score += 10;
        if last.is_some_and(|l| l + 1 == ci) {
            score += 15;
        }
        if ci == 0 || matches!(c[ci - 1], ' ' | '-' | '_' | '/' | '.') {
            score += 20;
        }
        last = Some(ci);
        qi += 1;
    }
    if qi < q.len() {
        return None;
    }
    if lower.starts_with(&query.to_lowercase()) {
        score += 50;
    }
    Some(score - (c.len() / 4) as i64)
}

/// The text with `[[old]]`-style links (and `![[old]]` embeds, keeping
/// `#heading` and `|alias`) pointing at `new`; `None` if nothing changed.
/// The Swift regex `(!?\[\[)OLD(\s*(?:[#|][^\]]*)?\]\])`, case-insensitive.
pub fn rewrite_links(text: &str, old: &str, new: &str) -> Option<String> {
    if old == new || old.is_empty() {
        return None;
    }
    let mut out = String::with_capacity(text.len());
    let mut copied = 0;
    let mut from = 0;
    let mut changed = false;
    while let Some(off) = text.get(from..).and_then(|rest| rest.find("[[")) {
        let name_start = from + off + 2;
        match match_ci(text, name_start, old).and_then(|name_end| link_tail(text, name_end).map(|end| (name_end, end))) {
            Some((name_end, end)) => {
                out.push_str(&text[copied..name_start]);
                out.push_str(new);
                copied = name_end;
                from = end;
                changed = true;
            }
            None => from += off + 1,
        }
    }
    if !changed {
        return None;
    }
    out.push_str(&text[copied..]);
    (out != text).then_some(out)
}

/// The end of `pat` matched at `at`, ignoring case.
fn match_ci(text: &str, at: usize, pat: &str) -> Option<usize> {
    let rest = text.get(at..)?;
    let mut chars = rest.char_indices();
    for p in pat.chars() {
        let (_, t) = chars.next()?;
        if t != p && !t.to_lowercase().eq(p.to_lowercase()) {
            return None;
        }
    }
    Some(at + chars.next().map(|(i, _)| i).unwrap_or(rest.len()))
}

/// After a link's name: spaces, an optional `#…` or `|…` part, then `]]`.
fn link_tail(text: &str, at: usize) -> Option<usize> {
    let rest = text.get(at..)?;
    let mut i = rest.len() - rest.trim_start().len();
    if rest[i..].starts_with('#') || rest[i..].starts_with('|') {
        i += rest[i..].find(']')?;
    }
    rest[i..].starts_with("]]").then_some(at + i + 2)
}

/// The folder (vault-relative) new attachments of the note at `note` go to:
/// `location` is "note" (its folder), "folder" (`folder` in the vault) or
/// "subfolder" (`folder` inside the note's folder).
pub fn attachments_dir(note: Option<&str>, location: &str, folder: &str) -> String {
    let folder = trim_ws(folder).trim_matches('/');
    let note_dir = note.map(parent).unwrap_or("");
    let inside = |dir: &str| if dir.is_empty() { folder.to_string() } else { format!("{dir}/{folder}") };
    match location {
        "folder" => folder.to_string(),
        "subfolder" if folder.is_empty() => note_dir.to_string(),
        "subfolder" => inside(note_dir),
        _ => note_dir.to_string(),
    }
}

/// `Pasted image 20261117183045.png`, as Obsidian names them.
pub fn pasted_image_name(now: &crate::capabilities::LocalTime, ext: &str) -> String {
    format!(
        "Pasted image {:04}{:02}{:02}{:02}{:02}{:02}.{ext}",
        now.year, now.month, now.day, now.hour, now.minute, now.second
    )
}

#[cfg(test)]
pub(crate) mod tests {
    use super::*;

    pub(crate) fn entries(paths: &[&str]) -> Vec<ScanEntry> {
        let mut out: Vec<ScanEntry> = Vec::new();
        let mut folders: Vec<String> = Vec::new();
        for (i, p) in paths.iter().enumerate() {
            let mut dir = parent(p);
            while !dir.is_empty() {
                if !folders.iter().any(|f| f == dir) {
                    folders.push(dir.to_string());
                }
                dir = parent(dir);
            }
            out.push(ScanEntry { rel: p.to_string(), folder: false, id: FileId { dev: 1, ino: 100 + i as u64 } });
        }
        for (i, f) in folders.into_iter().enumerate() {
            out.push(ScanEntry { rel: f, folder: true, id: FileId { dev: 1, ino: 900 + i as u64 } });
        }
        out
    }

    #[test]
    fn fuzzy() {
        assert!(fuzzy_score("wel", "Welcome").unwrap() > fuzzy_score("wel", "Jewel").unwrap_or(-100));
        assert_eq!(fuzzy_score("xyz", "Welcome"), None);
        assert!(fuzzy_score("kr", "Konijn Roadmap").is_some());
        assert_eq!(fuzzy_score("", "x"), Some(0));
    }

    #[test]
    fn scan_builds_the_index() {
        let index = VaultIndex::build(&entries(&["b.md", "A.md", "Folder/c.md", "Folder/img.png", ".hidden/x.md", "node_modules/y.md", "notes.txt"]));
        let rels: Vec<&str> = index.notes.iter().map(|n| n.rel.as_str()).collect();
        assert_eq!(rels, ["A", "b", "Folder/c"]);
        assert_eq!(index.resolve_file("img.png"), Some("Folder/img.png"));
        assert_eq!(index.resolve_file("Folder/img.png"), Some("Folder/img.png"));
        assert_eq!(index.resolve_note("C").map(|n| n.path.as_str()), Some("Folder/c.md"));
        assert_eq!(index.resolve_note("folder/c.md").map(|n| n.path.as_str()), Some("Folder/c.md"));
        assert!(index.resolve_note("missing").is_none());
        assert!(index.resolve_note("  ").is_none());
    }

    #[test]
    fn duplicate_names_link_by_path() {
        let index = VaultIndex::build(&entries(&["Note.md", "Sub/Note.md"]));
        assert_eq!(index.resolve_note("Note").map(|n| n.path.as_str()), Some("Note.md"));
        let names: HashSet<String> = index.notes.iter().map(|n| index.link_name(n)).collect();
        assert_eq!(names, ["Note".to_string(), "Sub/Note".to_string()].into_iter().collect());
    }

    #[test]
    fn search_ranks_names_then_paths() {
        let index = VaultIndex::build(&entries(&["Welcome.md", "Jewel.md", "Projects/Weekly log.md", "Other.md"]));
        let found: Vec<&str> = index.search("wel", 12).iter().map(|n| n.stem.as_str()).collect();
        assert_eq!(found[0], "Welcome");
        assert!(found.contains(&"Jewel"));
        assert!(!found.contains(&"Other"));
        assert_eq!(index.search("", 2).len(), 2);
        assert_eq!(index.complete("wel", 1), ["Welcome"]);
    }

    #[test]
    fn links_are_rewritten_like_the_swift_regex() {
        let text = "See [[Old]] and [[old#Head|alias]] and ![[Old]] but not [[Older]].\n";
        assert_eq!(
            rewrite_links(text, "Old", "New- name").as_deref(),
            Some("See [[New- name]] and [[New- name#Head|alias]] and ![[New- name]] but not [[Older]].\n")
        );
        assert_eq!(rewrite_links("[[Old |x]] [[Old x]] [[[Old]]", "Old", "N").as_deref(), Some("[[N |x]] [[Old x]] [[[N]]"));
        assert_eq!(rewrite_links("[[Old#a]b]]", "Old", "N"), None);
        assert_eq!(rewrite_links("no links", "Old", "N"), None);
        assert_eq!(rewrite_links("[[Ünï]]", "üNÏ", "x").as_deref(), Some("[[x]]"));
        assert_eq!(rewrite_links("[[a.b]] [[aXb]]", "a.b", "c").as_deref(), Some("[[c]] [[aXb]]"));
    }

    #[test]
    fn attachments_go_next_to_the_note_by_default() {
        assert_eq!(attachments_dir(Some("Projects/a.md"), "note", "Attachments"), "Projects");
        assert_eq!(attachments_dir(Some("Projects/a.md"), "folder", "Files/"), "Files");
        assert_eq!(attachments_dir(Some("Projects/a.md"), "subfolder", "attachments"), "Projects/attachments");
        assert_eq!(attachments_dir(None, "note", "x"), "");
        assert_eq!(attachments_dir(Some("a.md"), "subfolder", ""), "");
        let now = crate::capabilities::LocalTime {
            unix_ms: 0,
            year: 2026,
            month: 11,
            day: 17,
            hour: 18,
            minute: 30,
            second: 45,
            utc_offset_min: 60,
        };
        assert_eq!(pasted_image_name(&now, "png"), "Pasted image 20261117183045.png");
    }
}
