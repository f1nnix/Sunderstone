//! What links resolve against: the notes and files of the vault, fuzzy
//! search for Quick Open and `[[` completion, and the link rewrite after a
//! rename (Swift `VaultIndex`, `fuzzyScore`, `Vault.updateLinks`).

use std::borrow::Cow;
use std::collections::{HashMap, HashSet};

use crate::capabilities::{FileId, ScanEntry};
use crate::names::{compose, composed};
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
    /// When the file was made (nanoseconds since the Unix epoch), if the
    /// scan said; `None` also for a note the core made since the last scan.
    pub birth_ns: Option<i128>,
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
    /// Lowercase path → path, for every file (the first in path order wins).
    paths_lower: HashMap<String, String>,
    folders: HashSet<String>,
    /// File identity → current path, for notes and folders. Lets an open
    /// note follow external renames and moves (including of its folder).
    pub by_id: HashMap<FileId, String>,
    /// File identity → path, for every file (attachments too): a file
    /// dropped on the editor from inside the vault, by whatever path.
    file_ids: HashMap<FileId, String>,
    /// A note's path → its place in `notes`.
    by_path: HashMap<String, usize>,
    /// `rel_lower` → the first note with it, in `notes` order.
    by_rel: HashMap<String, usize>,
    /// `stem_lower` → the note a bare name links to (the shortest relative
    /// path, the first in `notes` order on a tie) and how many notes have
    /// that name.
    by_stem: HashMap<String, StemEntry>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
struct StemEntry {
    best: usize,
    best_len: usize,
    count: usize,
}

/// Trims spaces and tabs (Swift's `.whitespaces`), not line breaks.
fn trim_ws(s: &str) -> &str {
    s.trim_matches(|c: char| c.is_whitespace() && !matches!(c, '\n' | '\r' | '\u{0b}' | '\u{0c}' | '\u{85}' | '\u{2028}' | '\u{2029}'))
}

/// `s` lowercased and in one spelling ([`compose`]), borrowed when it is
/// lowercase ASCII already (the lookups run per link on every restyle: no
/// allocation then).
pub(crate) fn lower(s: &str) -> Cow<'_, str> {
    if s.is_ascii() {
        if s.bytes().any(|b| b.is_ascii_uppercase()) { Cow::Owned(s.to_ascii_lowercase()) } else { Cow::Borrowed(s) }
    } else {
        Cow::Owned(compose(s).to_lowercase())
    }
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
            index.files.entry(lower(name).into_owned()).or_insert_with(|| e.rel.clone());
            index.paths.insert(e.rel.clone());
            index.file_ids.entry(e.id).or_insert_with(|| e.rel.clone());
            if is_note(name) {
                let st = compose(stem(name)).into_owned();
                let rel = match parent(&e.rel) {
                    "" => st.clone(),
                    dir => format!("{}/{st}", compose(dir)),
                };
                index.by_id.entry(e.id).or_insert_with(|| e.rel.clone());
                index.notes.push(NoteEntry {
                    stem_lower: lower(&st).into_owned(),
                    stem: st,
                    rel_lower: lower(&rel).into_owned(),
                    rel,
                    path: e.rel.clone(),
                    birth_ns: e.birth_ns,
                });
            }
        }
        index.notes.sort_by(|a, b| a.rel_lower.cmp(&b.rel_lower).then_with(|| a.rel.cmp(&b.rel)).then_with(|| a.path.cmp(&b.path)));
        let mut sorted: Vec<&String> = index.paths.iter().collect();
        sorted.sort();
        for p in sorted {
            index.paths_lower.entry(lower(p).into_owned()).or_insert_with(|| p.clone());
        }
        for (i, n) in index.notes.iter().enumerate() {
            index.by_path.insert(n.path.clone(), i);
            index.by_rel.entry(n.rel_lower.clone()).or_insert(i);
            let len = n.rel.chars().count();
            index
                .by_stem
                .entry(n.stem_lower.clone())
                .and_modify(|s| {
                    s.count += 1;
                    if len < s.best_len {
                        (s.best, s.best_len) = (i, len);
                    }
                })
                .or_insert(StemEntry { best: i, best_len: len, count: 1 });
        }
        index
    }

    /// The note at `path` (vault-relative, with extension).
    pub fn note(&self, path: &str) -> Option<&NoteEntry> {
        self.by_path.get(path).and_then(|i| self.notes.get(*i))
    }

    /// A file (note or attachment) at `path`.
    /// Every file's path, in no order.
    pub fn all_files(&self) -> impl Iterator<Item = &str> {
        self.paths.iter().map(String::as_str)
    }

    pub fn has_file(&self, path: &str) -> bool {
        self.paths.contains(path)
    }

    pub fn has_folder(&self, path: &str) -> bool {
        self.folders.contains(path)
    }

    /// The file at `path` in any case (`agents.md` for `AGENTS.md`), as
    /// the vault spells it.
    pub fn file_any_case(&self, path: &str) -> Option<&str> {
        if let Some(p) = self.paths.get(path) {
            return Some(p);
        }
        self.paths_lower.get(&*lower(path)).map(String::as_str)
    }

    /// The file at `path` as the vault spells it: `й` there may be another
    /// `й` ([`crate::names`]), and both open the same file.
    pub fn spelled<'a>(&'a self, path: &'a str) -> &'a str {
        self.file_any_case(path).filter(|p| compose(p) == compose(path)).unwrap_or(path)
    }

    /// The file (note or attachment) with this identity.
    pub fn file_with_id(&self, id: FileId) -> Option<&str> {
        self.file_ids.get(&id).map(String::as_str)
    }

    /// A file of this name (any case) somewhere in the vault.
    pub fn has_file_named(&self, name: &str) -> bool {
        self.files.contains_key(&*lower(name))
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
        let lower = lower(t);
        let i = if lower.contains('/') { self.by_rel.get(&*lower).copied() } else { self.by_stem.get(&*lower).map(|s| s.best) };
        self.notes.get(i?)
    }

    /// A link to any file: the exact vault-relative path (any case), else
    /// the file of that name anywhere (`%20` is a space).
    pub fn resolve_file(&self, target: &str) -> Option<&str> {
        let t = trim_ws(target);
        let t: Cow<'_, str> = if t.contains("%20") { Cow::Owned(t.replace("%20", " ")) } else { Cow::Borrowed(t) };
        let t = t.trim_matches('/');
        if t.is_empty() {
            return None;
        }
        if let Some(p) = self.paths.get(t) {
            return Some(p);
        }
        if let Some(p) = self.paths_lower.get(&*lower(t)) {
            return Some(p);
        }
        self.files.get(&*lower(file_name(t))).map(String::as_str)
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
        if self.by_stem.get(&note.stem_lower).is_some_and(|s| s.count > 1) { note.rel.clone() } else { note.stem.clone() }
    }

    /// What `![[…]]` says for the file at `path`: its name when that finds
    /// this file, else its vault-relative path.
    pub fn file_link_name(&self, path: &str) -> String {
        let name = file_name(path);
        if self.resolve_file(name) == Some(path) || !self.has_file(path) { name.to_string() } else { path.to_string() }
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

/// The end of `pat` matched at `at`, ignoring case and how `й` is written.
fn match_ci(text: &str, at: usize, pat: &str) -> Option<usize> {
    let rest = text.get(at..)?;
    let mut chars = rest.char_indices().peekable();
    for p in compose(pat).chars() {
        let (_, mut t) = chars.next()?;
        while let Some(one) = chars.peek().and_then(|(_, m)| composed(t, *m)) {
            t = one;
            chars.next();
        }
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

/// `Pasted image 20261117183045.png`: by when it was pasted.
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
            out.push(ScanEntry { rel: p.to_string(), folder: false, id: FileId { dev: 1, ino: 100 + i as u64 }, birth_ns: None, modified_ns: None });
        }
        for (i, f) in folders.into_iter().enumerate() {
            out.push(ScanEntry { rel: f, folder: true, id: FileId { dev: 1, ino: 900 + i as u64 }, birth_ns: None, modified_ns: None });
        }
        out
    }

    #[test]
    fn fuzzy() {
        assert!(fuzzy_score("wel", "Welcome").unwrap() > fuzzy_score("wel", "Jewel").unwrap_or(-100));
        assert_eq!(fuzzy_score("xyz", "Welcome"), None);
        assert!(fuzzy_score("sr", "Sunderstone Roadmap").is_some());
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

    /// Names other programs wrote with a letter and its mark apart.
    #[test]
    fn a_letter_written_as_two() {
        let (slides, pie) = ("Файлы/Сла\u{438}\u{306}ды.pdf", "Е\u{308}лка/Черныи\u{306} чаи\u{306}.md");
        let index = VaultIndex::build(&entries(&[slides, pie]));
        for target in ["Слайды.pdf", "слайды.PDF", "Файлы/Слайды.pdf", "Сла\u{438}\u{306}ды.pdf"] {
            assert_eq!(index.resolve_file(target), Some(slides), "{target}");
        }
        for target in ["Черный чай", "ёлка/черный чай", "Черныи\u{306} чаи\u{306}"] {
            assert_eq!(index.resolve_note(target).map(|n| n.path.as_str()), Some(pie), "{target}");
        }
        let note = index.note(pie).unwrap();
        assert_eq!((note.stem.as_str(), note.rel.as_str()), ("Черный чай", "Ёлка/Черный чай"));
        assert!(!index.search("чёрный", 5).is_empty() || !index.search("черный", 5).is_empty());
        assert_eq!(rewrite_links("[[Черный чай]], [[черныи\u{306} чаи\u{306}|чай]]", "Черныи\u{306} чаи\u{306}", "Чай").as_deref(), Some("[[Чай]], [[Чай|чай]]"));
        assert_eq!(rewrite_links("[[чаи\u{306}]]", "чаи", "Чай"), None);
    }

    #[test]
    fn duplicate_names_link_by_path() {
        let index = VaultIndex::build(&entries(&["Note.md", "Sub/Note.md"]));
        assert_eq!(index.resolve_note("Note").map(|n| n.path.as_str()), Some("Note.md"));
        let names: HashSet<String> = index.notes.iter().map(|n| index.link_name(n)).collect();
        assert_eq!(names, ["Note".to_string(), "Sub/Note".to_string()].into_iter().collect());
    }

    #[test]
    fn lookups_match_the_swift_scans() {
        let index = VaultIndex::build(&entries(&[
            "Deep/Er/Note.md",
            "Sub/Note.md",
            "B/note.md",
            "Ünï.md",
            "Pics/Photo.PNG",
            "Other/photo.png",
            "Readme.md",
        ]));
        // The shortest relative path wins, the first in order on a tie
        // (`B/note` before `Sub/Note`).
        assert_eq!(index.resolve_note("NOTE").map(|n| n.path.as_str()), Some("B/note.md"));
        assert_eq!(index.resolve_note("sub/note.md.md").map(|n| n.path.as_str()), Some("Sub/Note.md"));
        assert_eq!(index.resolve_note("deep/er/NOTE").map(|n| n.path.as_str()), Some("Deep/Er/Note.md"));
        assert!(index.resolve_note("Er/Note").is_none(), "a path is the whole relative path");
        assert!(index.note_exists("üNÏ") && index.note_exists(" Readme\t"));
        let names: Vec<String> = index.notes.iter().map(|n| index.link_name(n)).collect();
        assert_eq!(names, ["B/note", "Deep/Er/Note", "Readme", "Sub/Note", "Ünï"]);
        // Files: the exact path, any case, else the name (the shallowest).
        assert_eq!(index.resolve_file("Other/photo.png"), Some("Other/photo.png"));
        assert_eq!(index.resolve_file("pics/photo.png"), Some("Pics/Photo.PNG"));
        assert_eq!(index.resolve_file("/Pics/Photo.PNG"), Some("Pics/Photo.PNG"));
        assert_eq!(index.resolve_file("x/PHOTO.png"), Some("Other/photo.png"));
        assert!(index.resolve_file("none.png").is_none() && index.resolve_file(" / ").is_none());
        assert!(index.has_file_named("photo.PNG") && !index.has_file_named("Photo"));
        // `![[name]]` when the name finds the file, else its path.
        assert_eq!(index.file_link_name("Other/photo.png"), "photo.png");
        assert_eq!(index.file_link_name("Pics/Photo.PNG"), "Pics/Photo.PNG");
        assert_eq!(index.file_link_name("New/fresh.png"), "fresh.png");
        // Every file by identity, attachments too.
        let id = entries(&["Deep/Er/Note.md", "Sub/Note.md", "B/note.md", "Ünï.md", "Pics/Photo.PNG"])[4].id;
        assert_eq!(index.file_with_id(id), Some("Pics/Photo.PNG"));
        assert_eq!(index.note("Sub/Note.md").map(|n| n.rel.as_str()), Some("Sub/Note"));
        assert!(index.note("Pics/Photo.PNG").is_none());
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
