//! What a notes list shows about the notes of a folder: their order, dates
//! and the start of their text; which notes link to a note; the vault's
//! tags. Read from the vault's index and the notes' text
//! ([`crate::search::Corpus`]): nothing here touches a file.

use std::cmp::Ordering;
use std::collections::{HashMap, HashSet};

use crate::index::{NoteEntry, VaultIndex, lower};
use crate::paths;
use crate::search::{Corpus, fold, fold_char, in_folder};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Order {
    #[default]
    Modified,
    Created,
    Name,
}

/// The notes in `folder` (`""`: the top), with those in folders under it
/// when `nested`, as `order` says: the newest first, or by name.
pub fn notes_in<'a>(index: &'a VaultIndex, corpus: &Corpus, folder: &str, nested: bool, order: Order) -> Vec<&'a NoteEntry> {
    let list = index.notes.iter().filter(|n| if nested { in_folder(&n.path, folder) } else { n.folder() == folder }).collect();
    sorted(list, corpus, order)
}

pub fn sorted<'a>(mut list: Vec<&'a NoteEntry>, corpus: &Corpus, order: Order) -> Vec<&'a NoteEntry> {
    let by_name = |a: &&NoteEntry, b: &&NoteEntry| natural(&a.stem, &b.stem).then_with(|| a.rel_lower.cmp(&b.rel_lower));
    match order {
        Order::Name => list.sort_by(by_name),
        // A note without a date was made a moment ago.
        Order::Modified => {
            let date = |n: &&NoteEntry| corpus.date(&n.path).unwrap_or(i128::MAX);
            list.sort_by(|a, b| date(b).cmp(&date(a)).then_with(|| by_name(a, b)));
        }
        Order::Created => {
            let date = |n: &&NoteEntry| n.birth_ns.unwrap_or(i128::MAX);
            list.sort_by(|a, b| date(b).cmp(&date(a)).then_with(|| by_name(a, b)));
        }
    }
    list
}

/// Names as people order them: in any case, `ё` as `е`, numbers by value.
pub fn natural(a: &str, b: &str) -> Ordering {
    let (mut x, mut y) = (a.chars().peekable(), b.chars().peekable());
    loop {
        match (x.peek().copied(), y.peek().copied()) {
            (None, None) => return a.cmp(b),
            (None, _) => return Ordering::Less,
            (_, None) => return Ordering::Greater,
            (Some(p), Some(q)) if p.is_ascii_digit() && q.is_ascii_digit() => {
                let number = |it: &mut std::iter::Peekable<std::str::Chars<'_>>| {
                    let mut s = String::new();
                    while let Some(c) = it.next_if(char::is_ascii_digit) {
                        s.push(c);
                    }
                    let s = s.trim_start_matches('0').to_string();
                    (s.len(), s)
                };
                match number(&mut x).cmp(&number(&mut y)) {
                    Ordering::Equal => {}
                    other => return other,
                }
            }
            (Some(p), Some(q)) => {
                match fold_char(p).cmp(&fold_char(q)) {
                    Ordering::Equal => {}
                    other => return other,
                }
                x.next();
                y.next();
            }
        }
    }
}

/// The lines of a note's body with their numbers (0-based): without its
/// front matter, code blocks and comments.
fn body(text: &str) -> impl Iterator<Item = (usize, &str)> {
    let mut lines = text.lines().enumerate().peekable();
    if lines.peek().is_some_and(|(_, l)| l.trim_end() == "---") && text.lines().skip(1).any(|l| matches!(l.trim_end(), "---" | "...")) {
        lines.next();
        for (_, l) in lines.by_ref() {
            if matches!(l.trim_end(), "---" | "...") {
                break;
            }
        }
    }
    let mut fence: Option<(char, usize)> = None;
    lines.filter(move |(_, l)| {
        let t = l.trim_start_matches([' ', '\t', '>']);
        let mark = t.chars().next().filter(|c| matches!(c, '`' | '~'));
        let run = mark.map_or(0, |m| t.chars().take_while(|c| *c == m).count());
        match (fence, mark) {
            (None, Some(m)) if run >= 3 => {
                fence = Some((m, run));
                false
            }
            (None, _) => true,
            (Some((m, n)), Some(c)) if c == m && run >= n && t[run..].trim().is_empty() => {
                fence = None;
                false
            }
            (Some(_), _) => false,
        }
    })
}

/// The start of the note's text for a list, at most about `limit`
/// characters on one line: no markup, no front matter, no title again.
pub fn start(text: &str, title: &str, limit: usize) -> String {
    let mut out = String::new();
    let mut count = 0;
    for (_, line) in body(text) {
        let plain = plain(line);
        if plain.is_empty() || (out.is_empty() && fold(&plain) == fold(title)) {
            continue;
        }
        if !out.is_empty() {
            out.push(' ');
        }
        for c in plain.chars() {
            if count == limit {
                return out;
            }
            out.push(c);
            count += 1;
        }
    }
    out
}

/// A line of Markdown as one reads it: no list, quote or heading marks, no
/// emphasis, links by their text, pictures gone.
pub fn plain(line: &str) -> String {
    let mut s = line.trim();
    // A rule, a table's dashes.
    if !s.is_empty() && s.chars().all(|c| matches!(c, '-' | '=' | '*' | '_' | '|' | ':' | ' ' | '\t')) {
        return String::new();
    }
    loop {
        let before = s;
        s = s.strip_prefix('>').unwrap_or(s).trim_start();
        let hashes = s.bytes().take_while(|b| *b == b'#').count();
        if (1..=6).contains(&hashes) && s[hashes..].starts_with([' ', '\t']) {
            s = s[hashes..].trim_start();
        }
        for mark in ["- ", "* ", "+ "] {
            s = s.strip_prefix(mark).unwrap_or(s).trim_start();
        }
        let digits = s.bytes().take_while(u8::is_ascii_digit).count();
        if (1..=9).contains(&digits) && (s[digits..].starts_with(". ") || s[digits..].starts_with(") ")) {
            s = s[digits + 2..].trim_start();
        }
        // A task's box; a callout's kind.
        if s.starts_with('[') {
            let mut it = s.char_indices();
            it.next();
            if let (Some((_, _)), Some((end, ']'))) = (it.next(), it.next())
                && s[end + 1..].starts_with(' ')
            {
                s = s[end + 1..].trim_start();
            }
            if s.starts_with("[!")
                && let Some(end) = s.find(']')
            {
                s = s[end + 1..].trim_start_matches(['+', '-']).trim_start();
            }
        }
        if s == before {
            break;
        }
    }
    let table = s.starts_with('|');
    let mut out = String::with_capacity(s.len());
    let mut rest = s;
    while let Some(c) = rest.chars().next() {
        let len = c.len_utf8();
        if let Some(r) = rest.strip_prefix("![[") {
            rest = r.split_once("]]").map_or("", |x| x.1);
            continue;
        }
        if let Some((inner, r)) = rest.strip_prefix("[[").and_then(|r| r.split_once("]]")) {
            out.push_str(link_text(inner));
            rest = r;
            continue;
        }
        if c == '!' || c == '[' {
            let bang = usize::from(c == '!');
            if let Some((label, _, r)) = markdown_link(&rest[bang..]) {
                if c == '[' {
                    out.push_str(&plain(label));
                }
                rest = r;
                continue;
            }
        }
        if c == '<'
            && let Some(end) = rest.find('>')
            && rest[1..].starts_with(|c: char| c == '/' || c.is_ascii_alphabetic())
        {
            let inner = &rest[1..end];
            if inner.contains("://") {
                out.push_str(inner);
            } else if inner.starts_with("br") {
                out.push(' ');
            }
            rest = &rest[end + 1..];
            continue;
        }
        if c == '\\' && rest[1..].starts_with(|c: char| c.is_ascii_punctuation()) {
            out.push(rest.as_bytes()[1] as char);
            rest = &rest[2..];
            continue;
        }
        if matches!(c, '*' | '`') || (table && c == '|') {
            if table && c == '|' {
                out.push(' ');
            }
            rest = &rest[1..];
            continue;
        }
        if let Some(r) = ["==", "~~", "__", "%%"].iter().find_map(|m| rest.strip_prefix(m)) {
            rest = r;
            continue;
        }
        // `_emphasis_`, not `snake_case`.
        if c == '_' && (!out.ends_with(char::is_alphanumeric) || !rest[1..].starts_with(char::is_alphanumeric)) {
            rest = &rest[1..];
            continue;
        }
        out.push(c);
        rest = &rest[len..];
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// What `[[inner]]` shows.
fn link_text(inner: &str) -> &str {
    inner.split_once('|').map_or(inner, |x| x.1).trim()
}

/// `[label](target)` at the start of `s`: label, target, what follows.
fn markdown_link(s: &str) -> Option<(&str, &str, &str)> {
    let r = s.strip_prefix('[')?;
    let mut depth = 0;
    let end = r.char_indices().find_map(|(i, c)| match c {
        '[' => {
            depth += 1;
            None
        }
        ']' if depth == 0 => Some(i),
        ']' => {
            depth -= 1;
            None
        }
        _ => None,
    })?;
    let after = r[end + 1..].strip_prefix('(')?;
    let (target, rest) = if let Some(a) = after.strip_prefix('<') {
        let (t, rest) = a.split_once('>')?;
        (t, rest.split_once(')')?.1)
    } else {
        let mut depth = 0;
        let close = after.char_indices().find_map(|(i, c)| match c {
            '(' => {
                depth += 1;
                None
            }
            ')' if depth == 0 => Some(i),
            ')' => {
                depth -= 1;
                None
            }
            _ => None,
        })?;
        (after[..close].split(" \"").next().unwrap_or("").trim(), &after[close + 1..])
    };
    Some((&r[..end], target, rest))
}

/// A note's line that links to another note.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Mention {
    /// Vault-relative, with the extension.
    pub path: String,
    /// 1-based.
    pub line: u32,
    /// The line as one reads it, and the link in it: (start, length) in
    /// UTF-16 units.
    pub text: String,
    pub marks: Vec<(u32, u32)>,
}

/// The lines of other notes that link to the note at `path`, by note name.
pub fn backlinks(index: &VaultIndex, corpus: &Corpus, path: &str) -> Vec<Mention> {
    let mut found: Vec<Mention> = Vec::new();
    for (from, text) in corpus.texts() {
        if from == path || !(text.contains("[[") || text.contains("](")) || index.note(from).is_none() {
            continue;
        }
        for (k, line) in body(text) {
            let shown = links(line).filter(|(target, wiki, _)| goes_to(index, from, target, *wiki) == Some(path)).map(|(_, _, t)| t);
            let shown: Vec<String> = shown.map(plain).filter(|t| !t.is_empty()).collect();
            if shown.is_empty() && !links(line).any(|(target, wiki, _)| goes_to(index, from, target, wiki) == Some(path)) {
                continue;
            }
            let text = plain(line);
            let (text, cut) = around(&text, shown.first().and_then(|s| text.find(s.as_str())), 160);
            let marks = shown
                .iter()
                .filter_map(|s| text.find(s.as_str()).filter(|_| cut || !s.is_empty()).map(|i| (utf16(&text[..i]), utf16(s))))
                .collect::<HashSet<_>>();
            let mut marks: Vec<(u32, u32)> = marks.into_iter().collect();
            marks.sort_unstable();
            found.push(Mention { path: from.to_string(), line: k as u32 + 1, text, marks });
        }
    }
    found.sort_by(|a, b| natural(paths::file_name(&a.path), paths::file_name(&b.path)).then_with(|| a.path.cmp(&b.path)).then(a.line.cmp(&b.line)));
    found
}

fn utf16(s: &str) -> u32 {
    s.encode_utf16().count() as u32
}

/// `text` cut to about `limit` characters around byte `at`.
fn around(text: &str, at: Option<usize>, limit: usize) -> (String, bool) {
    if text.chars().count() <= limit {
        return (text.to_string(), false);
    }
    let before = text[..at.unwrap_or(0)].chars().count();
    let skip = before.saturating_sub(limit / 3);
    let mut out: String = text.chars().skip(skip).take(limit).collect();
    if skip > 0 {
        out.insert(0, '…');
    }
    (out, true)
}

/// Every link in a line: its target, whether it is a `[[wiki]]` one, and
/// the text it shows.
fn links(line: &str) -> impl Iterator<Item = (&str, bool, &str)> {
    let mut rest = line;
    std::iter::from_fn(move || {
        loop {
            let at = rest.find('[')?;
            let s = &rest[at..];
            if let Some((inner, r)) = s.strip_prefix("[[").and_then(|r| r.split_once("]]")) {
                rest = r;
                let target = inner.split(['|', '#']).next().unwrap_or("").trim_end_matches('\\').trim();
                return Some((target, true, link_text(inner)));
            }
            if let Some((label, target, r)) = markdown_link(s) {
                rest = r;
                return Some((target, false, label));
            }
            rest = &s[1..];
        }
    })
}

/// The note a link in the note at `from` goes to.
fn goes_to<'a>(index: &'a VaultIndex, from: &str, target: &str, wiki: bool) -> Option<&'a str> {
    if target.is_empty() || target.contains("://") {
        return None;
    }
    if wiki {
        return index.resolve_note(target).map(|n| n.path.as_str());
    }
    let target = unescape(target.split('#').next().unwrap_or(""));
    let target = if paths::is_note(&target) { target } else { format!("{target}.md") };
    let near = paths::join(paths::parent(from), target.strip_prefix("./").unwrap_or(&target));
    index.note(near.trim_start_matches('/')).or_else(|| index.resolve_note(&target)).map(|n| n.path.as_str())
}

/// The files that aren't notes and that no note links to or shows, by path:
/// a picture in a note is seen there. `None` until every note was read.
pub fn loose_files<'a>(index: &'a VaultIndex, corpus: &Corpus) -> Option<Vec<&'a str>> {
    if !corpus.is_whole() {
        return None;
    }
    let mut files: Vec<&str> = index.all_files().filter(|p| !paths::is_note(paths::file_name(p))).collect();
    if files.is_empty() {
        return Some(files);
    }
    // By name, as links mostly say it: a file whose namesake is in a note
    // is left out too.
    let mut named: HashSet<String> = HashSet::new();
    let mut name = |target: &str| {
        let file = paths::file_name(target.trim());
        if !paths::extension(file).is_empty() && !paths::is_note(file) {
            named.insert(lower(&unescape(file)).into_owned());
        }
    };
    for (_, text) in corpus.texts() {
        if !(text.contains("[[") || text.contains("](")) {
            continue;
        }
        for (target, wiki, _) in text.lines().flat_map(links) {
            name(target);
            // A gallery: `![](a.png, b.png)`.
            if !wiki && target.contains(',') {
                target.split(',').for_each(&mut name);
            }
        }
    }
    files.retain(|p| !named.contains(&*lower(paths::file_name(p))));
    files.sort_unstable();
    Some(files)
}

/// `%20` and its like as the bytes they stand for.
fn unescape(s: &str) -> String {
    let b = s.as_bytes();
    let mut out = Vec::with_capacity(b.len());
    let mut i = 0;
    while i < b.len() {
        let hex = (b[i] == b'%').then(|| b.get(i + 1..i + 3)).flatten().and_then(|h| std::str::from_utf8(h).ok()).and_then(|h| u8::from_str_radix(h, 16).ok());
        if let Some(v) = hex {
            out.push(v);
            i += 3;
        } else {
            out.push(b[i]);
            i += 1;
        }
    }
    String::from_utf8(out).unwrap_or_else(|_| s.to_string())
}

/// A note's tags without `#`, as Obsidian reads them: in its text and in
/// `tags:` of its front matter, each once, as first written.
pub fn tags(text: &str) -> Vec<String> {
    let mut out: Vec<String> = Vec::new();
    let mut seen: HashSet<String> = HashSet::new();
    let mut add = |tag: &str| {
        let tag = tag.trim().trim_start_matches('#').trim_end_matches('/');
        if tag.is_empty() || !tag.chars().all(is_tag_char) || tag.chars().all(|c| c.is_ascii_digit()) {
            return;
        }
        if seen.insert(fold(tag)) {
            out.push(tag.to_string());
        }
    };
    if text.starts_with("---") {
        let properties = sunderstone_markdown::properties::parse_properties(text);
        for key in ["tags", "tag"] {
            use sunderstone_markdown::properties::Value;
            match properties.get(key) {
                Some(Value::List(list)) => list.iter().for_each(|t| add(t)),
                Some(Value::Text(t)) => t.split([',', ' ']).for_each(&mut add),
                _ => {}
            }
        }
    }
    if text.contains('#') {
        for (_, line) in body(text) {
            if !line.contains('#') {
                continue;
            }
            let mut code = false;
            let mut before = ' ';
            for (i, c) in line.char_indices() {
                if c == '`' {
                    code = !code && line[i + 1..].contains('`');
                }
                if c == '#' && !code && before.is_whitespace() {
                    let end = line[i + 1..].find(|c| !is_tag_char(c)).map_or(line.len(), |n| i + 1 + n);
                    add(&line[i + 1..end]);
                }
                before = c;
            }
        }
    }
    out
}

fn is_tag_char(c: char) -> bool {
    c.is_alphanumeric() || matches!(c, '_' | '-' | '/') || (!c.is_ascii() && !c.is_whitespace() && !c.is_ascii_punctuation() && !matches!(c, '«' | '»' | '“' | '”' | '…' | '—' | '–' | '’'))
}

/// The vault's tags with how many notes have each, by name. A nested tag
/// (`a/b`) counts for `a` too.
pub fn all_tags(index: &VaultIndex, corpus: &Corpus) -> Vec<(String, u32)> {
    let mut counts: HashMap<String, (String, u32)> = HashMap::new();
    for (path, text) in corpus.texts() {
        if index.note(path).is_none() || !(text.contains('#') || text.starts_with("---")) {
            continue;
        }
        let mut here: HashSet<String> = HashSet::new();
        for tag in tags(text) {
            let ends = tag.match_indices('/').map(|(i, _)| i).chain([tag.len()]);
            for end in ends {
                let part = &tag[..end];
                let key = fold(part);
                if !part.is_empty() && here.insert(key.clone()) {
                    counts.entry(key).or_insert_with(|| (part.to_string(), 0)).1 += 1;
                }
            }
        }
    }
    let mut out: Vec<(String, u32)> = counts.into_values().collect();
    out.sort_by(|a, b| natural(&a.0, &b.0));
    out
}

/// The notes with `tag` or a tag under it, as `order` says.
pub fn tagged<'a>(index: &'a VaultIndex, corpus: &Corpus, tag: &str, order: Order) -> Vec<&'a NoteEntry> {
    let want = fold(tag.trim_start_matches('#'));
    let list = corpus
        .texts()
        .filter(|(_, text)| text.contains('#') || text.starts_with("---"))
        .filter(|(_, text)| tags(text).iter().any(|t| fold(t).strip_prefix(&want).is_some_and(|r| r.is_empty() || r.starts_with('/'))))
        .filter_map(|(path, _)| index.note(path))
        .collect();
    sorted(list, corpus, order)
}

#[cfg(test)]
mod tests {
    use std::sync::Arc;

    use super::*;
    use crate::index::tests::entries;

    fn vault(notes: &[(&str, &str)]) -> (VaultIndex, Corpus) {
        let names: Vec<&str> = notes.iter().map(|n| n.0).collect();
        let mut corpus = Corpus::default();
        for (i, (path, text)) in notes.iter().enumerate() {
            corpus.set(path, &Arc::new(text.to_string()));
            corpus.set_date(path, i as i128);
        }
        (VaultIndex::build(&entries(&names)), corpus)
    }

    #[test]
    fn lines_are_read_without_markup() {
        assert_eq!(plain("## **Bold** and _it_ with snake_case"), "Bold and it with snake_case");
        assert_eq!(plain("- [x] done [[Note|shown]] ![[x.png]] [web](https://a.b/c_(d))"), "done shown web");
        assert_eq!(plain("> [!note]- Title ==mark== `code`"), "Title mark code");
        assert_eq!(plain("| a | **b** |"), "a b");
        assert_eq!(plain("|---|:--:|"), "");
        assert_eq!(plain("12. пункт \\* звезда"), "пункт * звезда");
    }

    #[test]
    fn a_note_starts_with_its_text() {
        let text = "---\ntags: [a]\n---\n# Поход\n\n![[карта.png]]\nВыходим **рано**.\n```\ncode\n```\n- вода\n";
        assert_eq!(start(text, "Поход", 100), "Выходим рано. вода");
        assert_eq!(start(text, "Другое", 9), "Поход Выхо");
        assert_eq!(start("---\nне шапка", "x", 50), "не шапка");
    }

    #[test]
    fn notes_come_in_the_asked_order() {
        let (index, corpus) = vault(&[("Глава 10.md", ""), ("Глава 2.md", ""), ("F/ёж.md", ""), ("F/G/еда.md", "")]);
        let names = |folder: &str, nested, order| notes_in(&index, &corpus, folder, nested, order).iter().map(|n| n.stem.clone()).collect::<Vec<_>>();
        assert_eq!(names("", false, Order::Name), ["Глава 2", "Глава 10"]);
        assert_eq!(names("", true, Order::Modified), ["еда", "ёж", "Глава 2", "Глава 10"]);
        assert_eq!(names("F", true, Order::Name), ["еда", "ёж"]);
        assert_eq!(names("F", false, Order::Name), ["ёж"]);
    }

    #[test]
    fn links_to_a_note_are_found() {
        let (index, corpus) = vault(&[
            ("F/Дом.md", "сам на себя [[Дом]]"),
            ("a.md", "текст\nсмотри [[дом#План|план дома]] и ещё\n```\n[[Дом]]\n```\n"),
            ("F/b.md", "[рядом](./Дом.md) и [[Другое]]"),
            ("c.md", "[x](F/%D0%94%D0%BE%D0%BC.md)"),
            ("Другое.md", ""),
        ]);
        let found = backlinks(&index, &corpus, "F/Дом.md");
        let lines: Vec<(&str, u32, &str)> = found.iter().map(|m| (m.path.as_str(), m.line, m.text.as_str())).collect();
        assert_eq!(lines, [("a.md", 2, "смотри план дома и ещё"), ("F/b.md", 1, "рядом и Другое"), ("c.md", 1, "x")]);
        assert_eq!(found[0].marks, [(7, 9)]);
    }

    #[test]
    fn files_no_note_shows_are_loose() {
        let (index, mut corpus) = vault(&[
            ("a.md", "![[Карта.PNG|300]] и [счёт](F/%D1%81%D1%87%D1%91%D1%82%201.pdf)\n![](раз.jpg, два.jpg)\n[[Дом]] [сайт](https://a.b/c.zip)"),
            ("F/Дом.md", "без ссылок, просто план.pdf"),
            ("карта.png", ""),
            ("F/счёт 1.pdf", ""),
            ("F/раз.jpg", ""),
            ("два.jpg", ""),
            ("F/план.pdf", ""),
            ("список.txt", ""),
            ("Задачи.base", ""),
        ]);
        assert_eq!(loose_files(&index, &corpus), None, "not every note was read");
        corpus.finish();
        assert_eq!(loose_files(&index, &corpus), Some(vec!["F/план.pdf", "Задачи.base", "список.txt"]));
        corpus.clear();
        assert_eq!(loose_files(&index, &corpus), None);
    }

    #[test]
    fn tags_are_read_as_obsidian_does() {
        assert_eq!(tags("---\ntags:\n  - Работа\n  - b/c\n---\nтекст #дом, `#код` a#b #123 #работа\n```\n#нет\n```\n## Заголовок\n"), ["Работа", "b/c", "дом"]);
        let (index, corpus) = vault(&[("a.md", "#x/y"), ("b.md", "#X #z"), ("c.md", "нет")]);
        let all = all_tags(&index, &corpus);
        assert_eq!(all.iter().map(|t| (t.0.to_lowercase(), t.1)).collect::<Vec<_>>(), [("x".into(), 2), ("x/y".into(), 1), ("z".into(), 1)]);
        assert_eq!(tagged(&index, &corpus, "x", Order::Name).len(), 2);
    }
}
