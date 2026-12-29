//! Search Notes: Quick Open (⌘O), Find in Notes… (⇧⌘F) and the iOS list's
//! search, one engine for every shell (spec-app.md §2.7).
//!
//! * Nothing typed: the notes opened last, most recent first (not the one
//!   shown now), then the newest notes.
//! * Titles (the default): every word typed must match the note's name, or
//!   else its path: as written, in any case (`ё` is `е`), else fuzzily (its
//!   letters in order, `mtg` finds “Meeting”). Words match in any order. A
//!   match at the start of a word ranks higher, a shorter name higher, a
//!   recently opened note higher.
//! * Full text: every word (or "quoted phrase") must be in the note, its
//!   text or its name, in any case, as `rg -i -F` would find it. A row per
//!   note: its best line (the most words, then the first), where the caret
//!   goes, with the words marked; notes with more of the words in their
//!   name, on one line, on more lines, first.
//! * A folder limits either to the notes under it.
//!
//! The text is the core's ([`Corpus`]), read by [`crate::corpus`]: every
//! note once the vault is scanned, notes open in windows as they are
//! edited.

use std::collections::HashMap;
use std::sync::Arc;

use crate::index::{NoteEntry, VaultIndex};

/// How many notes are remembered as recently opened.
pub const RECENT_LIMIT: usize = 50;

/// How many words a full-text query uses (the rest are ignored).
const MAX_TERMS: usize = 16;

/// Occurrences of one word looked at in one note (for its best line).
const MAX_OCCURRENCES: usize = 200;

/// A snippet longer than this many characters is cut around the match.
const SNIPPET_CHARS: usize = 160;

/// A note's text, and folded for matching.
#[derive(Debug)]
pub struct Doc {
    pub text: Arc<String>,
    /// `text` folded character by character ([`fold_char`]): as many
    /// characters, the same lines.
    folded: String,
    /// Where each line of `folded` starts (bytes).
    lines: Vec<u32>,
}

impl Doc {
    fn new(text: Arc<String>) -> Doc {
        let folded = fold(&text);
        let mut lines = vec![0u32];
        lines.extend(folded.bytes().enumerate().filter(|(_, b)| *b == b'\n').map(|(i, _)| i as u32 + 1));
        Doc { text, folded, lines }
    }

    /// The line (0-based) of a byte offset in `folded`.
    fn line_of(&self, offset: usize) -> usize {
        self.lines.partition_point(|s| *s as usize <= offset).saturating_sub(1)
    }

    /// Line `k` of `folded`, without its line break.
    fn folded_line(&self, k: usize) -> &str {
        let start = self.lines[k] as usize;
        let end = self.lines.get(k + 1).map_or(self.folded.len(), |e| *e as usize - 1);
        &self.folded[start..end]
    }
}

/// The text of every note read so far.
#[derive(Clone, Debug, Default)]
pub struct Corpus {
    docs: HashMap<String, Arc<Doc>>,
    /// When each note was last changed (nanoseconds since the Unix epoch).
    dates: HashMap<String, i128>,
    /// The private notes, and whether each is open. Their texts here are
    /// their front matter, open or not.
    private: HashMap<String, bool>,
    /// Moves whenever a text comes, changes or goes.
    pub version: u64,
    /// Every note was read once: what no text says, no note says.
    whole: bool,
}

/// By version: comparing the texts would cost what searching does.
impl PartialEq for Corpus {
    fn eq(&self, other: &Corpus) -> bool {
        self.version == other.version
    }
}

impl Corpus {
    /// The note at `path` has `text` now.
    pub fn set(&mut self, path: &str, text: &Arc<String>) {
        if self.docs.get(path).is_some_and(|d| Arc::ptr_eq(&d.text, text) || *d.text == **text) {
            return;
        }
        self.docs.insert(path.to_string(), Arc::new(Doc::new(text.clone())));
        self.version += 1;
    }

    /// The note at `path` was last changed at `ns`.
    pub fn set_date(&mut self, path: &str, ns: i128) {
        if self.dates.get(path) != Some(&ns) {
            self.dates.insert(path.to_string(), ns);
            self.version += 1;
        }
    }

    pub fn date(&self, path: &str) -> Option<i128> {
        self.dates.get(path).copied()
    }

    /// The note at `path` is private (and open), or `None`: is not.
    pub fn set_private(&mut self, path: &str, state: Option<bool>) {
        let before = match state {
            Some(open) => self.private.insert(path.to_string(), open),
            None => self.private.remove(path),
        };
        if before != state {
            self.version += 1;
        }
    }

    pub fn private(&self, path: &str) -> Option<bool> {
        self.private.get(path).copied()
    }

    pub fn remove(&mut self, path: &str) {
        self.dates.remove(path);
        self.private.remove(path);
        if self.docs.remove(path).is_some() {
            self.version += 1;
        }
    }

    /// Keeps the notes `keep` says.
    pub fn retain(&mut self, keep: impl Fn(&str) -> bool) {
        let before = self.docs.len();
        self.docs.retain(|p, _| keep(p));
        self.dates.retain(|p, _| keep(p));
        self.private.retain(|p, _| keep(p));
        if self.docs.len() != before {
            self.version += 1;
        }
    }

    /// Some note it has isn't one `keep` says.
    pub fn stale(&self, keep: impl Fn(&str) -> bool) -> bool {
        self.docs.keys().any(|p| !keep(p))
    }

    pub fn is_whole(&self) -> bool {
        self.whole
    }

    /// Every note was read.
    pub fn finish(&mut self) {
        if !self.whole {
            self.whole = true;
            self.version += 1;
        }
    }

    pub fn clear(&mut self) {
        self.whole = false;
        self.dates.clear();
        self.private.clear();
        if !self.docs.is_empty() {
            self.docs.clear();
            self.version += 1;
        }
    }

    pub fn len(&self) -> usize {
        self.docs.len()
    }

    pub fn is_empty(&self) -> bool {
        self.docs.is_empty()
    }

    /// Every note's path and text, in no order.
    pub fn texts(&self) -> impl Iterator<Item = (&str, &Arc<String>)> {
        self.docs.iter().map(|(p, d)| (p.as_str(), &d.text))
    }

    pub fn text(&self, path: &str) -> Option<&Arc<String>> {
        self.docs.get(path).map(|d| &d.text)
    }

    /// It has the note `path`, or notes under it.
    pub fn has_under(&self, path: &str) -> bool {
        self.docs.keys().any(|p| p == path || p.strip_prefix(path).is_some_and(|r| r.starts_with('/')))
    }

    /// `from` (and what is in it) is now at `to`.
    pub fn moved(&mut self, from: &str, to: &str) {
        let moving: Vec<String> = self.docs.keys().filter(|p| crate::paths::remap(p, from, to).is_some()).cloned().collect();
        for p in moving {
            if let (Some(doc), Some(new)) = (self.docs.remove(&p), crate::paths::remap(&p, from, to)) {
                self.docs.insert(new, doc);
            }
        }
        let dated: Vec<String> = self.dates.keys().filter(|p| crate::paths::remap(p, from, to).is_some()).cloned().collect();
        for p in dated {
            if let (Some(ns), Some(new)) = (self.dates.remove(&p), crate::paths::remap(&p, from, to)) {
                self.dates.insert(new, ns);
            }
        }
        let private: Vec<String> = self.private.keys().filter(|p| crate::paths::remap(p, from, to).is_some()).cloned().collect();
        for p in private {
            if let (Some(open), Some(new)) = (self.private.remove(&p), crate::paths::remap(&p, from, to)) {
                self.private.insert(new, open);
            }
        }
        self.version += 1;
    }
}

/// Folds a character for matching: lowercase, `ё` as `е`; always one
/// character, so offsets in characters agree with the text's.
pub fn fold_char(c: char) -> char {
    match c {
        'ё' | 'Ё' => 'е',
        c if c.is_ascii() => c.to_ascii_lowercase(),
        c => c.to_lowercase().next().unwrap_or(c),
    }
}

pub fn fold(s: &str) -> String {
    s.chars().map(fold_char).collect()
}

/// The words of a query, folded: split at spaces, a "quoted phrase" one
/// word (an unclosed quote runs to the end); each once.
pub fn terms(query: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut rest = query;
    loop {
        rest = rest.trim_start();
        if rest.is_empty() {
            break;
        }
        let (term, next) = if let Some(r) = rest.strip_prefix('"') {
            let end = r.find('"').unwrap_or(r.len());
            (r[..end].trim(), r.get(end + 1..).unwrap_or(""))
        } else {
            let end = rest.find(char::is_whitespace).unwrap_or(rest.len());
            (&rest[..end], &rest[end..])
        };
        let term = fold(term);
        if !term.is_empty() && !out.contains(&term) {
            out.push(term);
        }
        rest = next;
    }
    out
}

/// A note the search found.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Hit {
    /// Vault-relative, with the extension.
    pub path: String,
    /// The note's name (the file name without `.md`).
    pub name: String,
    /// The folder it is in (`""` at the top).
    pub folder: String,
    /// What matched in `name`: (start, length) in UTF-16 units.
    pub name_marks: Vec<(u32, u32)>,
    /// Full text: the line shown (1-based), where the caret goes.
    pub line: Option<u32>,
    /// Full text: that line (trimmed, cut around the match when long).
    pub snippet: Option<String>,
    /// The words in `snippet`: (start, length) in UTF-16 units.
    pub snippet_marks: Vec<(u32, u32)>,
    /// Full text: how many other lines have one of the words.
    pub more: u32,
}

/// What to search, and how.
#[derive(Clone, Copy, Debug)]
pub struct Options<'a> {
    pub full_text: bool,
    /// Only notes under this folder (vault-relative; `""`: every note).
    pub folder: &'a str,
    pub limit: usize,
    /// Recently opened notes, most recent first (vault-relative).
    pub recent: &'a [String],
    /// The note shown now: not offered when nothing is typed.
    pub current: Option<&'a str>,
}

/// `path` is under `folder` (`""`: the vault).
pub fn in_folder(path: &str, folder: &str) -> bool {
    folder.is_empty() || path.strip_prefix(folder).is_some_and(|rest| rest.starts_with('/'))
}

pub fn search(index: &VaultIndex, corpus: &Corpus, query: &str, o: &Options) -> Vec<Hit> {
    let terms = terms(query);
    let folder = o.folder.trim_matches('/');
    if terms.is_empty() {
        return recent(index, o, folder);
    }
    let rank: HashMap<&str, usize> = o.recent.iter().enumerate().map(|(i, p)| (p.as_str(), i)).collect();
    // Up to 40 for the last note opened, nothing past the twentieth.
    let recency = |path: &str| rank.get(path).map_or(0, |r| 40 - 2 * (*r as i64).min(20));
    let notes = index.notes.iter().enumerate().filter(|(_, n)| in_folder(&n.path, folder));
    if o.full_text {
        let terms: Vec<String> = terms.into_iter().take(MAX_TERMS).collect();
        let mut found: Vec<(i64, usize, &NoteEntry, TextMatch)> = notes
            .filter_map(|(order, n)| {
                let doc = corpus.docs.get(&n.path).map(Arc::as_ref);
                text_match(&terms, &fold(&n.stem), doc).map(|m| (m.score + recency(&n.path), order, n, m))
            })
            .collect();
        found.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
        found.truncate(o.limit);
        found
            .into_iter()
            .map(|(_, _, n, m)| {
                let doc = corpus.docs.get(&n.path).map(Arc::as_ref);
                let mut hit = hit(n);
                hit.name_marks = substring_marks(&n.stem, &terms);
                if let (Some(doc), Some(line)) = (doc, m.line) {
                    let (snippet, marks) = snippet(doc, line, &terms);
                    hit.line = Some(line as u32 + 1);
                    hit.snippet = Some(snippet);
                    hit.snippet_marks = marks;
                    hit.more = m.lines.saturating_sub(1) as u32;
                }
                hit
            })
            .collect()
    } else {
        let terms: Vec<Vec<char>> = terms.iter().map(|t| t.chars().collect()).collect();
        let mut found: Vec<(i64, usize, usize, &NoteEntry, Vec<usize>)> = notes
            .filter_map(|(order, n)| {
                let (score, marks) = title_match(&terms, n)?;
                Some((score + recency(&n.path), n.rel.chars().count(), order, n, marks))
            })
            .collect();
        found.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)).then(a.2.cmp(&b.2)));
        found.truncate(o.limit);
        found
            .into_iter()
            .map(|(_, _, _, n, marks)| {
                let mut hit = hit(n);
                hit.name_marks = utf16_ranges(&n.stem, &marks);
                hit
            })
            .collect()
    }
}

fn hit(n: &NoteEntry) -> Hit {
    Hit { path: n.path.clone(), name: n.stem.clone(), folder: n.folder().to_string(), ..Hit::default() }
}

/// Nothing typed: the recent notes, then the newest.
fn recent(index: &VaultIndex, o: &Options, folder: &str) -> Vec<Hit> {
    let mut out: Vec<Hit> = Vec::new();
    let wanted = |p: &str| in_folder(p, folder) && Some(p) != o.current;
    for p in o.recent {
        if out.len() >= o.limit {
            return out;
        }
        if wanted(p)
            && let Some(n) = index.note(p)
            && !out.iter().any(|h| h.path == n.path)
        {
            out.push(hit(n));
        }
    }
    let mut rest: Vec<(usize, &NoteEntry)> =
        index.notes.iter().enumerate().filter(|(_, n)| wanted(&n.path) && !out.iter().any(|h| h.path == n.path)).collect();
    rest.sort_by(|a, b| b.1.birth_ns.cmp(&a.1.birth_ns).then(a.0.cmp(&b.0)));
    out.extend(rest.into_iter().take(o.limit - out.len()).map(|(_, n)| hit(n)));
    out
}

// ----- titles -----------------------------------------------------------------------

/// Every term must match the name, or the path: (score, the name's
/// characters matched).
fn title_match(terms: &[Vec<char>], n: &NoteEntry) -> Option<(i64, Vec<usize>)> {
    let name: Vec<char> = n.stem.chars().map(fold_char).collect();
    let mut path: Option<Vec<char>> = None;
    let mut score = 0i64;
    let mut marks: Vec<usize> = Vec::new();
    for t in terms {
        if let Some((s, at)) = substring(t, &name) {
            score += s;
            marks.extend(at..at + t.len());
        } else if let Some((s, at)) = fuzzy(t, &name) {
            score += s;
            marks.extend(at);
        } else {
            let path = path.get_or_insert_with(|| n.rel.chars().map(fold_char).collect());
            let dir = path.len().saturating_sub(name.len());
            if let Some((s, _)) = substring(t, &path[..dir]) {
                score += s / 2;
            } else if let Some((s, _)) = fuzzy(t, path) {
                score += s / 4;
            } else {
                return None;
            }
        }
    }
    marks.sort_unstable();
    marks.dedup();
    Some((score - name.len() as i64 / 4, marks))
}

/// A word starts at `i` (the first character, or after one that isn't a
/// letter or digit).
fn word_start(c: &[char], i: usize) -> bool {
    i == 0 || !c[i - 1].is_alphanumeric()
}

/// `term` as written in `c`: its best place (the start, a word start, else
/// the first).
fn substring(term: &[char], c: &[char]) -> Option<(i64, usize)> {
    if term.is_empty() || term.len() > c.len() {
        return None;
    }
    let mut best: Option<(i64, usize)> = None;
    for at in 0..=c.len() - term.len() {
        if c[at..at + term.len()] != *term {
            continue;
        }
        let bonus = if at == 0 {
            60
        } else if word_start(c, at) {
            40
        } else {
            0
        };
        let s = 100 + 10 * term.len() as i64 + bonus;
        if best.is_none_or(|(b, _)| s > b) {
            best = Some((s, at));
        }
    }
    best
}

/// `term`'s characters in order in `c`, as tightly as can be found: +10 a
/// character, +15 right after the one before, +20 at a word start, less the
/// gaps; the characters matched.
fn fuzzy(term: &[char], c: &[char]) -> Option<(i64, Vec<usize>)> {
    let first = *term.first()?;
    let mut best: Option<(i64, Vec<usize>)> = None;
    // From each place the first character is (titles are short).
    for start in (0..c.len()).filter(|i| c[*i] == first) {
        let mut at = vec![start];
        let mut ci = start + 1;
        for &ch in &term[1..] {
            while ci < c.len() && c[ci] != ch {
                ci += 1;
            }
            if ci == c.len() {
                break;
            }
            at.push(ci);
            ci += 1;
        }
        if at.len() < term.len() {
            // Later starts can only match less.
            break;
        }
        let mut s = 0i64;
        for (k, &i) in at.iter().enumerate() {
            s += 10;
            if k > 0 && at[k - 1] + 1 == i {
                s += 15;
            }
            if word_start(c, i) {
                s += 20;
            }
            if k > 0 {
                s -= (i - at[k - 1] - 1).min(8) as i64;
            }
        }
        if best.as_ref().is_none_or(|(b, _)| s > *b) {
            best = Some((s, at));
        }
    }
    best
}

// ----- full text --------------------------------------------------------------------

#[derive(Debug)]
struct TextMatch {
    score: i64,
    /// The best line (0-based), if the text has any of the words.
    line: Option<usize>,
    /// How many lines have one of the words.
    lines: usize,
}

/// Every term in the name or the text: the score, and the best line.
fn text_match(terms: &[String], name: &str, doc: Option<&Doc>) -> Option<TextMatch> {
    let mut in_name = 0i64;
    // Line → which terms it has (a bit each).
    let mut lines: HashMap<usize, u32> = HashMap::new();
    for (k, t) in terms.iter().enumerate() {
        let named = name.contains(t.as_str());
        let mut found = false;
        if let Some(doc) = doc {
            for (offset, _) in doc.folded.match_indices(t.as_str()).take(MAX_OCCURRENCES) {
                *lines.entry(doc.line_of(offset)).or_default() |= 1 << k;
                found = true;
            }
        }
        if !named && !found {
            return None;
        }
        in_name += named as i64;
    }
    let best = lines.iter().map(|(l, bits)| (bits.count_ones(), *l)).max_by(|a, b| a.0.cmp(&b.0).then(b.1.cmp(&a.1)));
    let on_one = best.map_or(0, |(n, _)| n as i64);
    let all_on_one = if on_one == terms.len() as i64 { 30 } else { 0 };
    let score = 100 * in_name + 25 * on_one + all_on_one + 3 * lines.len().min(10) as i64;
    Some(TextMatch { score, line: best.map(|(_, l)| l), lines: lines.len() })
}

/// Line `line` of the note as a row shows it: trimmed (and its list
/// marker), cut around the first word when long; the words marked.
fn snippet(doc: &Doc, line: usize, terms: &[String]) -> (String, Vec<(u32, u32)>) {
    let folded = doc.folded_line(line);
    let original = doc.text.split('\n').nth(line).unwrap_or("");
    let chars: Vec<char> = original.chars().collect();
    // The words, by character (folded and original have as many).
    let mut marked = vec![false; chars.len()];
    for t in terms {
        let len = t.chars().count();
        for (b, _) in folded.match_indices(t.as_str()) {
            let at = folded[..b].chars().count();
            for m in marked.iter_mut().skip(at).take(len) {
                *m = true;
            }
        }
    }
    let mut start = chars.iter().take_while(|c| c.is_whitespace()).count();
    let rest: String = chars[start..].iter().take(2).collect();
    if matches!(rest.as_str(), "- " | "* " | "+ ") {
        start += 2;
    }
    let mut end = chars.len();
    while end > start && chars[end - 1].is_whitespace() {
        end -= 1;
    }
    let (mut lead, mut trail) = (false, false);
    if end - start > SNIPPET_CHARS {
        let first = (start..end).find(|i| marked[*i]).unwrap_or(start);
        let from = first.saturating_sub(40).max(start);
        lead = from > start;
        start = from;
        if end - start > SNIPPET_CHARS {
            end = start + SNIPPET_CHARS;
            trail = true;
        }
    }
    let mut text = String::new();
    let mut marks: Vec<(u32, u32)> = Vec::new();
    let mut unit = 0u32;
    if lead {
        text.push('…');
        unit += 1;
    }
    for (&c, &is_marked) in chars[start..end].iter().zip(&marked[start..end]) {
        let len = c.len_utf16() as u32;
        if is_marked {
            match marks.last_mut() {
                Some((s, l)) if *s + *l == unit => *l += len,
                _ => marks.push((unit, len)),
            }
        }
        text.push(c);
        unit += len;
    }
    if trail {
        text.push('…');
    }
    (text, marks)
}

/// Where the terms are in `name` as written (any case): UTF-16 ranges.
fn substring_marks(name: &str, terms: &[String]) -> Vec<(u32, u32)> {
    let folded = fold(name);
    let mut at: Vec<usize> = Vec::new();
    for t in terms {
        let len = t.chars().count();
        for (b, _) in folded.match_indices(t.as_str()) {
            let c = folded[..b].chars().count();
            at.extend(c..c + len);
        }
    }
    at.sort_unstable();
    at.dedup();
    utf16_ranges(name, &at)
}

/// Character positions of `s` (sorted) as UTF-16 (start, length) runs.
fn utf16_ranges(s: &str, at: &[usize]) -> Vec<(u32, u32)> {
    let mut out: Vec<(u32, u32)> = Vec::new();
    let mut unit = 0u32;
    let mut next = at.iter().peekable();
    for (i, c) in s.chars().enumerate() {
        let len = c.len_utf16() as u32;
        if next.peek() == Some(&&i) {
            next.next();
            match out.last_mut() {
                Some((st, l)) if *st + *l == unit => *l += len,
                _ => out.push((unit, len)),
            }
        }
        unit += len;
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::capabilities::{FileId, ScanEntry};

    fn index(paths: &[&str]) -> VaultIndex {
        let entries: Vec<ScanEntry> = paths
            .iter()
            .enumerate()
            .map(|(i, p)| ScanEntry { rel: p.to_string(), folder: false, id: FileId { dev: 1, ino: i as u64 + 1 }, birth_ns: Some(i as i128), modified_ns: None })
            .collect();
        VaultIndex::build(&entries)
    }

    fn corpus(texts: &[(&str, &str)]) -> Corpus {
        let mut c = Corpus::default();
        for (p, t) in texts {
            c.set(p, &Arc::new(t.to_string()));
        }
        c
    }

    fn opts(full_text: bool) -> Options<'static> {
        Options { full_text, folder: "", limit: 20, recent: &[], current: None }
    }

    fn names(hits: &[Hit]) -> Vec<&str> {
        hits.iter().map(|h| h.name.as_str()).collect()
    }

    #[test]
    fn folding_keeps_characters() {
        assert_eq!(fold("Ёлка ÄB İx"), "елка äb ix");
        assert_eq!(fold("Ёлка ÄB İx").chars().count(), "Ёлка ÄB İx".chars().count());
        assert_eq!(terms(r#" Отчёт  "за март" отчет "x"#), ["отчет", "за март", "x"]);
        assert!(terms("  ").is_empty());
    }

    #[test]
    fn titles_any_case_any_order_then_fuzzy() {
        let ix = index(&["Отчёт за март.md", "Meeting notes.md", "area/garden/Грядки и полив.md", "Other.md", "Март.md"]);
        let c = Corpus::default();
        assert_eq!(names(&search(&ix, &c, "МАРТ отчет", &opts(false))), ["Отчёт за март"]);
        assert_eq!(names(&search(&ix, &c, "март", &opts(false)))[0], "Март");
        assert_eq!(names(&search(&ix, &c, "mtg", &opts(false))), ["Meeting notes"]);
        // The folder's name finds what is in it.
        assert_eq!(names(&search(&ix, &c, "garden грядки", &opts(false))), ["Грядки и полив"]);
        let hit = &search(&ix, &c, "полив", &opts(false))[0];
        assert_eq!(hit.name_marks, [(9, 5)]);
        assert_eq!(hit.folder, "area/garden");
        assert!(search(&ix, &c, "zzz", &opts(false)).is_empty());
    }

    #[test]
    fn recent_notes_first_when_nothing_is_typed_and_ranked_up() {
        let ix = index(&["a.md", "b.md", "F/c.md", "F/plan.md", "plan.md"]);
        let c = Corpus::default();
        let recent = ["F/c.md".to_string(), "gone.md".to_string(), "a.md".to_string(), "b.md".to_string()];
        let mut o = Options { recent: &recent, current: Some("b.md"), ..opts(false) };
        // Then the newest of the rest.
        assert_eq!(names(&search(&ix, &c, "", &o)), ["c", "a", "plan", "plan"]);
        o.folder = "F";
        assert_eq!(names(&search(&ix, &c, " ", &o)), ["c", "plan"]);
        o.folder = "";
        let recent2 = ["F/plan.md".to_string()];
        o.recent = &recent2;
        let found = search(&ix, &c, "plan", &o);
        assert_eq!(found[0].path, "F/plan.md");
        o.limit = 1;
        assert_eq!(search(&ix, &c, "", &o).len(), 1);
    }

    #[test]
    fn full_text_finds_words_anywhere_and_the_best_line() {
        let ix = index(&["Shopping.md", "Trip.md", "F/Notes.md"]);
        let c = corpus(&[
            ("Shopping.md", "- [ ] Milk\n- [ ] Bread and BUTTER\n"),
            ("Trip.md", "Packing\n  - butter for the road\nbread later\n- bread, butter\n"),
            ("F/Notes.md", "nothing here\n"),
        ]);
        let found = search(&ix, &c, "butter bread", &opts(true));
        assert_eq!(names(&found), ["Trip", "Shopping"]);
        // Trip has both words on its last line, and two more lines with one.
        assert_eq!(found[0].line, Some(4));
        assert_eq!(found[0].snippet.as_deref(), Some("bread, butter"));
        assert_eq!(found[0].snippet_marks, [(0, 5), (7, 6)]);
        assert_eq!(found[0].more, 2);
        assert_eq!(found[1].snippet.as_deref(), Some("[ ] Bread and BUTTER"));
        // A word only in the name still counts; quoted words are one.
        assert_eq!(names(&search(&ix, &c, "trip packing", &opts(true))), ["Trip"]);
        assert_eq!(names(&search(&ix, &c, "\"bread and\"", &opts(true))), ["Shopping"]);
        assert!(search(&ix, &c, "butter cheese", &opts(true)).is_empty());
        let o = Options { folder: "F", ..opts(true) };
        assert_eq!(names(&search(&ix, &c, "here", &o)), ["Notes"]);
        assert!(search(&ix, &c, "butter", &o).is_empty());
    }

    #[test]
    fn long_lines_are_cut_around_the_match() {
        let ix = index(&["Long.md"]);
        let line = format!("{}needle{}", "a ".repeat(100), " b".repeat(100));
        let c = corpus(&[("Long.md", &line)]);
        let hit = &search(&ix, &c, "NEEDLE", &opts(true))[0];
        let s = hit.snippet.as_deref().unwrap();
        assert!(s.starts_with('…') && s.ends_with('…'));
        assert_eq!(s.chars().count(), SNIPPET_CHARS + 2);
        let (at, len) = hit.snippet_marks[0];
        let units: Vec<u16> = s.encode_utf16().collect();
        assert_eq!(String::from_utf16_lossy(&units[at as usize..(at + len) as usize]), "needle");
    }

    /// A vault as big as a real one (1000 notes, 7 MB): `cargo test -p
    /// sunderstone-app --release search_speed -- --ignored --nocapture`.
    #[test]
    #[ignore]
    fn search_speed() {
        let words = ["оплата", "квартира", "meeting", "plan", "счётчик", "today", "заметка", "idea", "проект", "ГВС"];
        let paths: Vec<String> = (0..1000).map(|i| format!("folder {}/note {i}.md", i % 30)).collect();
        let refs: Vec<&str> = paths.iter().map(String::as_str).collect();
        let ix = index(&refs);
        let mut c = Corpus::default();
        let mut seed = 7u64;
        for p in &paths {
            let mut text = String::new();
            while text.len() < 7000 {
                seed = seed.wrapping_mul(6364136223846793005).wrapping_add(1442695040888963407);
                text.push_str(words[(seed >> 33) as usize % words.len()]);
                text.push(if seed.is_multiple_of(9) { '\n' } else { ' ' });
            }
            c.set(p, &Arc::new(text));
        }
        for (q, full) in [("pln", false), ("note 99", false), ("гвс", true), ("квартира счетчик", true), ("zebra", true)] {
            let t = std::time::Instant::now();
            let n = search(&ix, &c, q, &opts(full)).len();
            println!("{q:>18} full={full}: {n} hits in {:?}", t.elapsed());
        }
    }

    #[test]
    fn the_corpus_follows_moves() {
        let mut c = corpus(&[("F/a.md", "x"), ("b.md", "y")]);
        let v = c.version;
        c.moved("F", "G");
        assert!(c.text("G/a.md").is_some() && c.text("F/a.md").is_none());
        assert!(c.version > v);
        c.retain(|p| p != "b.md");
        assert_eq!(c.len(), 1);
    }
}
