//! Agent panes: Markdown files agents write into `.konijn/panes` folders,
//! shown in the window's right sidebar (the inspector) with live embeds
//! that edit the notes they show.
//!
//! Where they are: `<vault>/.konijn/panes/*.md` are the vault's panes,
//! shown in every window; `<folder>/.konijn/panes/*.md` are the folder's,
//! shown while the window's note is in that folder or below it. The vault
//! scan skips hidden names, so the panes have their own
//! (`FsOp::ScanPanes`), run with every scan and whenever the watcher
//! reports something under a `.konijn/panes` folder.
//!
//! A pane's frontmatter: `title` (default: the file's name), `pinned`,
//! `order` (a number), `icon` (an SF Symbol name). Pinned panes come first,
//! by `order` (none: last), then title, then path; then the others, the
//! most recently modified first, then by path.
//!
//! Live embeds. A line that is only `![[note#^id]]` (the block the id
//! ends: the list item with what is nested in it, or the paragraph, as in
//! Obsidian; an id alone on its line names the block before it),
//! `![[note#Heading]]` (the section, heading included, up to the next
//! heading of the same or a higher level) or `![[note]]` (the note without
//! its frontmatter) shows that part of the note as it is now: the pane's
//! document ([`Doc`]) is the pane's text after its frontmatter with every
//! such line replaced by what it embeds, and a map of which ranges came
//! from which note. A note open in a window lends its editor's text as the
//! core has it; the others are read and kept current by the watcher and the
//! scans. A missing note (or part) shows the embed as written, marked
//! missing. Embeds of other files (`![[photo.png]]`) are left to the shell.
//! Whenever a pane, a note it shows or the link index changes, the
//! document is made again; its version moves when its text or map does.
//!
//! Edits come back against the version they were made on (the last few are
//! kept): every edit lands in one file, the pane's own text or one embedded
//! note (an edit across an embed's edge, or one that would make an embed
//! line something else, is turned down with a beep). Text typed at the end
//! of an embed's last line is the note's; new lines after it, the pane's.
//! Each
//! file gets its edits on top of the text that version showed: a note open
//! in a window through the note's sync ([`notes::edit_from`], so its editor
//! gets them as an `Edit` version), any other file by a compare-and-swap
//! write, merged with what is on disk now if it changed meanwhile. When
//! both changed the same lines, nothing is written and a notice says so.
//! An edit turned down still moves the version, so the shell, which showed
//! the edit already, takes the document again.
//!
//! Actions: pin, unpin and reorder rewrite `pinned` and `order` in the
//! frontmatter (other properties untouched); closing an unpinned pane moves
//! its file to the Trash; a pane opens as a note; collapsing is the app's
//! state (state.json).
//!
//! Add to Panes puts a note there by hand ([`add_note`]): a pane of the
//! vault's that is the whole note as a live embed, `.konijn/panes/<its
//! name>.md` holding `![[its name]]`, shown chosen in the window's
//! inspector (`Window::pane_request`); Close Pane takes it away (the pane's
//! file, not the note). Renaming a note rewrites the links in pane files
//! as in notes.
//!
//! Agent runs are panes too, transient ones without a file
//! ([`crate::agents`]): they come first, in every window; input for them
//! goes to [`agents::pane_input`].
//!
//! References. A window whose note other notes link to (or, for a daily
//! note, whose day tasks carry: [`crate::refs`]) has a pane of its own
//! without a file, last: References, the linking notes' blocks as live
//! embeds (`![[path#L12]]`: the block at line 12, its item with what is
//! under it, else its paragraph), under each note's link. Its embeds edit
//! those notes; its own lines can't be edited, pinned or closed.

use std::collections::{HashMap, HashSet, VecDeque};
use std::ops::Range;
use std::sync::Arc;

use konijn_markdown::properties::{Value, parse_properties, set_property};
use serde_json::Value as Json;
use konijn_markdown::{self as md, BlockKind, Document, InlineKind, LineKind};

use crate::capabilities::*;
use crate::ids::{NoteId, PaneId, WindowId};
use crate::index::VaultIndex;
use crate::merge::{self, TextEdit};
use crate::model::{Model, Reply};
use crate::notes::{self, Note};
use crate::paths::{self, extension, file_name, has_hidden_component, is_hidden, is_note, is_under, parent, stem};
use crate::windows::{self, OpenHow};
use crate::{Out, agents, files, notices, settings};

/// The folder of panes, in the vault or in any folder of it.
pub const DIR: &str = ".konijn/panes";
/// The References pane's path (no file has it).
pub const REFERENCES: &str = "konijn://references";
/// Blocks a References pane shows at most.
const REFERENCES_MAX: usize = 60;
/// Documents kept per pane for edits made on an older one.
const HISTORY: usize = 16;

// ----- where panes are ----------------------------------------------------------

/// The folder a pane file belongs to (`""`: the whole vault), if `rel` is
/// one: a visible `.md` name in a `.konijn/panes` folder of the vault or of
/// a visible folder.
pub fn scope_of(rel: &str) -> Option<&str> {
    let name = file_name(rel);
    if name.is_empty() || is_hidden(name) || !is_note(name) {
        return None;
    }
    let dir = parent(rel);
    let scope = if dir == DIR { "" } else { dir.strip_suffix(DIR)?.strip_suffix('/')? };
    (scope.is_empty() || !has_hidden_component(scope)).then_some(scope)
}

/// A changed path the panes care about: a pane file, or a `.konijn` or
/// `.konijn/panes` folder (made, removed, renamed).
pub fn is_pane_path(rel: &str) -> bool {
    if scope_of(rel).is_some() {
        return true;
    }
    let base = rel.strip_suffix("/panes").unwrap_or(rel);
    let dir = if base == ".konijn" {
        ""
    } else {
        match base.strip_suffix("/.konijn") {
            Some(dir) => dir,
            None => return false,
        }
    };
    dir.is_empty() || !has_hidden_component(dir)
}

// ----- what a pane says ---------------------------------------------------------

/// A pane's frontmatter.
#[derive(Clone, Debug, PartialEq)]
pub struct Meta {
    pub title: String,
    pub pinned: bool,
    pub order: Option<f64>,
    /// An SF Symbol name.
    pub icon: Option<String>,
}

pub fn meta(path: &str, text: &str) -> Meta {
    let props = parse_properties(text);
    let words = |v: &Value| -> Option<String> {
        let s = match v {
            Value::Text(s) => s.clone(),
            Value::Number(n) => number(*n),
            Value::Bool(b) => b.to_string(),
            Value::Date(d) => d.to_string(),
            Value::List(items) => items.join(", "),
            Value::Empty => return None,
        };
        let s = s.trim();
        (!s.is_empty()).then(|| s.to_string())
    };
    Meta {
        title: props.get("title").and_then(words).unwrap_or_else(|| stem(file_name(path)).to_string()),
        pinned: props.is_true("pinned"),
        order: match props.get("order") {
            Some(Value::Number(n)) if n.is_finite() => Some(*n),
            _ => None,
        },
        icon: props.get("icon").and_then(words),
    }
}

/// A number as frontmatter has it: `3`, `1.5`.
pub(crate) fn number(n: f64) -> String {
    if n.fract() == 0.0 && n.abs() < 1e15 { format!("{}", n as i64) } else { format!("{n}") }
}

/// Pinned first, by order (none last), title, path; then the others, the
/// newest first, then by path.
fn compare(a: &Pane, b: &Pane) -> std::cmp::Ordering {
    b.meta.pinned.cmp(&a.meta.pinned).then_with(|| {
        if a.meta.pinned {
            let order = |p: &Pane| p.meta.order.unwrap_or(f64::INFINITY);
            order(a)
                .total_cmp(&order(b))
                .then_with(|| a.meta.title.to_lowercase().cmp(&b.meta.title.to_lowercase()))
                .then_with(|| a.meta.title.cmp(&b.meta.title))
                .then_with(|| a.path.cmp(&b.path))
        } else {
            b.stamp.mtime_ns.cmp(&a.stamp.mtime_ns).then_with(|| a.path.cmp(&b.path))
        }
    })
}

// ----- embeds in a note -------------------------------------------------------------

fn is_blank(line: &md::Line) -> bool {
    matches!(line.kind, LineKind::Blank)
}

fn slice(units: &[u16], r: &Range<usize>) -> String {
    String::from_utf16_lossy(&units[r.start.min(units.len())..r.end.min(units.len())])
}

/// The first line after the frontmatter and the blank lines after it.
fn first_body_line(doc: &Document) -> usize {
    let mut i = doc.blocks.iter().find(|b| matches!(b.kind, BlockKind::Frontmatter)).map_or(0, |b| b.lines.end);
    while i + 1 < doc.lines.len() && is_blank(&doc.lines[i]) {
        i += 1;
    }
    i
}

/// Where an embed's content is in its note (UTF-16, the last line without
/// its newline): the block `^id` ends, the section of a heading, or the
/// body. `None` if the note has no such part.
pub fn embed_range(text: &str, fragment: Option<&str>) -> Option<Range<usize>> {
    let doc = md::parse(text);
    let units: Vec<u16> = text.encode_utf16().collect();
    range_in(&doc, &units, fragment)
}

/// [`embed_range`] in a note parsed already.
fn range_in(doc: &Document, units: &[u16], fragment: Option<&str>) -> Option<Range<usize>> {
    match fragment.map(str::trim).filter(|f| !f.is_empty()) {
        None => Some(body(doc)),
        Some(f) if f.len() > 1 && f.starts_with('L') && f[1..].bytes().all(|b| b.is_ascii_digit()) => {
            let line = f[1..].parse::<usize>().ok()?.checked_sub(1)?;
            block_at(doc, units, line)
        }
        Some(f) => match f.strip_prefix('^') {
            Some(id) => block(doc, units, id),
            // `#Outer#Inner`: the last heading names the section.
            None => section(doc, units, f.rsplit('#').next().unwrap_or(f)),
        },
    }
}

fn body(doc: &Document) -> Range<usize> {
    let first = first_body_line(doc);
    let mut last = doc.lines.len();
    while last > first && is_blank(&doc.lines[last - 1]) {
        last -= 1;
    }
    if last <= first {
        let at = doc.lines.last().map_or(0, |l| l.range.end);
        return at..at;
    }
    doc.lines[first].range.start..doc.lines[last - 1].range.end
}

fn section(doc: &Document, units: &[u16], name: &str) -> Option<Range<usize>> {
    let want = name.trim().to_lowercase();
    let (i, level) = doc.lines.iter().enumerate().find_map(|(i, l)| match l.kind {
        LineKind::Heading { level, .. } if slice(units, &l.content).trim().to_lowercase() == want => Some((i, level)),
        _ => None,
    })?;
    let mut end = i + 1;
    while end < doc.lines.len() && !matches!(doc.lines[end].kind, LineKind::Heading { level: l, .. } if l <= level) {
        end += 1;
    }
    while end > i + 1 && is_blank(&doc.lines[end - 1]) {
        end -= 1;
    }
    Some(doc.lines[i].range.start..doc.lines[end - 1].range.end)
}

/// The block at `line` (0-based): its item with what is under it, else
/// its paragraph, else the line.
fn block_at(doc: &Document, units: &[u16], line: usize) -> Option<Range<usize>> {
    if line >= doc.lines.len() || is_blank(&doc.lines[line]) {
        return None;
    }
    let o = md::outline::Outline::new(doc, units);
    if let Some(i) = o.owner(line) {
        let it = &o.items[i];
        return Some(doc.lines[it.line].range.start..doc.lines[it.end - 1].range.end);
    }
    let lines = crate::blocks::own_lines(doc, &o, line)?;
    Some(doc.lines[lines.start].range.start..doc.lines[lines.end - 1].range.end)
}

fn block(doc: &Document, units: &[u16], id: &str) -> Option<Range<usize>> {
    let want = format!("^{}", id.trim()).to_lowercase();
    let i = doc.lines.iter().position(|l| {
        l.inlines.iter().any(|x| matches!(x.kind, InlineKind::BlockId) && slice(units, &x.range).to_lowercase() == want)
    })?;
    let lines = &doc.lines;
    let line = &lines[i];
    let span = |a: usize, b: usize| lines[a].range.start..lines[b].range.end;
    let flowing = |l: &md::Line| l.block.is_none() && matches!(l.kind, LineKind::Paragraph | LineKind::ListItem);

    // The id alone on its line names the block before it.
    if slice(units, &line.content).trim().to_lowercase() == want {
        let mut j = i;
        while j > 0 && is_blank(&lines[j - 1]) {
            j -= 1;
        }
        if j == 0 {
            return Some(line.range.clone());
        }
        let prev = j - 1;
        if let Some(b) = lines[prev].block.and_then(|b| doc.blocks.get(b)) {
            return Some(span(b.lines.start, b.lines.end.saturating_sub(1).max(b.lines.start)));
        }
        let mut first = prev;
        while first > 0 && flowing(&lines[first - 1]) && flowing(&lines[first]) {
            first -= 1;
        }
        return Some(span(first, prev));
    }

    if line.block.is_some() {
        return Some(line.range.clone());
    }
    // The list item it ends: from the item's line, with what is nested in it.
    let item = match line.kind {
        LineKind::ListItem => Some(i),
        LineKind::Paragraph if line.indent_level > 0 => {
            let mut k = i;
            while k > 0 && matches!(lines[k].kind, LineKind::Paragraph) && lines[k].indent_level > 0 {
                k -= 1;
            }
            matches!(lines[k].kind, LineKind::ListItem).then_some(k)
        }
        _ => None,
    };
    if let Some(k) = item {
        let level = lines[k].list.as_ref().map_or(0, |m| m.level);
        let mut end = i;
        while end + 1 < lines.len() {
            let next = &lines[end + 1];
            let deeper = match next.kind {
                LineKind::ListItem => next.list.as_ref().is_some_and(|m| m.level > level),
                LineKind::Paragraph => next.indent_level > level,
                _ => false,
            };
            if !deeper || next.block.is_some() {
                break;
            }
            end += 1;
        }
        return Some(span(k, end));
    }
    // The paragraph it ends.
    if matches!(line.kind, LineKind::Paragraph) {
        let mut first = i;
        while first > 0
            && matches!(lines[first - 1].kind, LineKind::Paragraph)
            && lines[first - 1].block.is_none()
            && lines[first - 1].indent_level == 0
        {
            first -= 1;
        }
        return Some(span(first, i));
    }
    Some(line.range.clone())
}

// ----- a pane's text ------------------------------------------------------------------

/// A pane's text, read for what the document needs.
#[derive(Debug)]
struct Parsed {
    text: Arc<String>,
    meta: Meta,
    /// UTF-16: where the body starts.
    body: usize,
    embeds: Vec<EmbedSpec>,
}

/// An embed line of a pane.
#[derive(Clone, Debug, PartialEq)]
struct EmbedSpec {
    /// The embed on its line (UTF-16 of the pane's text).
    range: Range<usize>,
    /// What is between `![[` and `]]`.
    link: String,
    target: String,
    fragment: Option<String>,
}

fn parse_pane(path: &str, text: Arc<String>) -> Parsed {
    let doc = md::parse(&text);
    let units: Vec<u16> = text.encode_utf16().collect();
    let first = first_body_line(&doc);
    let body = doc.lines.get(first).map_or(units.len(), |l| l.range.start);
    let embeds = doc.lines[first.min(doc.lines.len())..]
        .iter()
        .filter(|l| l.quote.is_none())
        .filter_map(|l| {
            let LineKind::Embed { wiki: true, .. } = l.kind else { return None };
            let link = l.inlines.first()?;
            let InlineKind::WikiLink { target, heading, embed: true } = &link.kind else { return None };
            if link.range != l.content || link.range.end < link.range.start + 5 {
                return None;
            }
            Some(EmbedSpec {
                range: link.range.clone(),
                link: slice(&units, &(link.range.start + 3..link.range.end - 2)),
                target: target.clone(),
                fragment: heading.clone(),
            })
        })
        .collect();
    Parsed { meta: meta(path, &text), text, body, embeds }
}

/// What an embed line shows.
#[derive(Clone, Debug)]
enum Resolved {
    /// Not a note (`![[photo.png]]`): the shell's.
    NotOurs,
    Missing,
    Note { path: String, text: Arc<String>, read_only: bool },
}

fn same(a: &[Resolved], b: &[Resolved]) -> bool {
    a.len() == b.len()
        && a.iter().zip(b).all(|pair| match pair {
            (Resolved::NotOurs, Resolved::NotOurs) | (Resolved::Missing, Resolved::Missing) => true,
            (Resolved::Note { path: p, text: t, read_only: r }, Resolved::Note { path: q, text: u, read_only: s }) => {
                p == q && Arc::ptr_eq(t, u) && r == s
            }
            _ => false,
        })
}

enum Target {
    NotOurs,
    Missing,
    Note(String),
}

fn target(index: &VaultIndex, spec: &EmbedSpec) -> Target {
    if let Some(n) = index.resolve_note(&spec.target) {
        return Target::Note(n.path.clone());
    }
    let name = file_name(spec.target.trim());
    if !extension(name).is_empty() && !is_note(name) && index.resolve_file(&spec.target).is_some() {
        return Target::NotOurs;
    }
    Target::Missing
}

// ----- the document -----------------------------------------------------------------------

/// An embed of a pane's document, as the shell draws it.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Embed {
    /// Its range in the document (UTF-16).
    pub start: u32,
    pub end: u32,
    /// What is between `![[` and `]]`.
    pub link: String,
    /// The note it shows (vault-relative), if there is one.
    pub source: Option<String>,
    /// Where in that note what it shows starts: its line (1-based).
    pub source_line: Option<u32>,
    /// The note's name, else the link's target.
    pub title: String,
    /// No such note, or no such part of it: the range holds the embed as written.
    pub missing: bool,
    /// The note isn't UTF-8 text: shown, not editable.
    pub read_only: bool,
}

/// Which file a range of the document is from.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum From {
    Pane,
    Embed(usize),
}

#[derive(Clone, Debug)]
struct Segment {
    /// UTF-16 of the document.
    at: Range<u32>,
    from: From,
    /// Where `at.start` is in that file's text.
    offset: u32,
}

/// The note an embed shows: its path, the text it was taken from, and where.
#[derive(Clone, Debug)]
struct Source {
    path: String,
    text: Arc<String>,
    read_only: bool,
}

/// A pane's document: its text with the embeds' content in it.
#[derive(Clone, Debug)]
pub struct Doc {
    pub version: u64,
    pub text: Arc<String>,
    pub embeds: Arc<Vec<Embed>>,
    /// The pane file's text it was made from.
    pane_text: Arc<String>,
    /// In order, covering the text.
    segments: Vec<Segment>,
    /// Per embed: the note it shows (`None`: missing).
    sources: Vec<Option<Source>>,
}

struct Composed {
    text: String,
    embeds: Vec<Embed>,
    segments: Vec<Segment>,
    sources: Vec<Option<Source>>,
}

fn u32_of(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

fn compose(parsed: &Parsed, resolved: &[Resolved]) -> Composed {
    let pane: Vec<u16> = parsed.text.encode_utf16().collect();
    let mut out: Vec<u16> = Vec::with_capacity(pane.len());
    let mut segments: Vec<Segment> = Vec::new();
    let mut embeds = Vec::new();
    let mut sources = Vec::new();
    let mut cursor = parsed.body.min(pane.len());
    // Each note parsed once, however many of its parts are shown.
    let mut notes: HashMap<*const String, (Document, Vec<u16>)> = HashMap::new();
    let push_pane = |out: &mut Vec<u16>, segments: &mut Vec<Segment>, from: usize, to: usize| {
        if to <= from {
            return;
        }
        let at = out.len();
        out.extend_from_slice(&pane[from..to]);
        // Next to the previous pane range: one range.
        if let Some(last) = segments.last_mut()
            && last.from == From::Pane
            && last.at.end as usize == at
            && (last.offset + (last.at.end - last.at.start)) as usize == from
        {
            last.at.end = u32_of(out.len());
            return;
        }
        segments.push(Segment { at: u32_of(at)..u32_of(out.len()), from: From::Pane, offset: u32_of(from) });
    };
    for (spec, r) in parsed.embeds.iter().zip(resolved) {
        let content = match r {
            Resolved::NotOurs => continue,
            Resolved::Missing => None,
            Resolved::Note { text, .. } => {
                let (doc, units) = notes.entry(Arc::as_ptr(text)).or_insert_with(|| (md::parse(text), text.encode_utf16().collect()));
                range_in(doc, units, spec.fragment.as_deref()).map(|range| {
                    let range = range.start.min(units.len())..range.end.min(units.len()).max(range.start.min(units.len()));
                    let line = units[..range.start].iter().filter(|&&u| u == u16::from(b'\n')).count() + 1;
                    (units[range.clone()].to_vec(), range.start, line)
                })
            }
        };
        push_pane(&mut out, &mut segments, cursor, spec.range.start);
        let start = out.len();
        let (path, title, read_only) = match r {
            Resolved::Note { path, read_only, .. } => (Some(path.clone()), paths::display_name(path, false).to_string(), *read_only),
            _ => (None, spec.target.trim().to_string(), false),
        };
        match (content, r) {
            (Some((units, from, line)), Resolved::Note { path, text, read_only }) => {
                out.extend_from_slice(&units);
                segments.push(Segment { at: u32_of(start)..u32_of(out.len()), from: From::Embed(embeds.len()), offset: u32_of(from) });
                sources.push(Some(Source { path: path.clone(), text: text.clone(), read_only: *read_only }));
                embeds.push(Embed {
                    start: u32_of(start),
                    end: u32_of(out.len()),
                    link: spec.link.clone(),
                    source: Some(path.clone()),
                    source_line: Some(u32_of(line)),
                    title,
                    missing: false,
                    read_only: *read_only,
                });
            }
            _ => {
                // Shown as written.
                push_pane(&mut out, &mut segments, spec.range.start, spec.range.end);
                sources.push(None);
                embeds.push(Embed {
                    start: u32_of(start),
                    end: u32_of(out.len()),
                    link: spec.link.clone(),
                    source: path,
                    source_line: None,
                    title,
                    missing: true,
                    read_only,
                });
            }
        }
        cursor = spec.range.end;
    }
    let end = pane.len();
    if cursor < end {
        push_pane(&mut out, &mut segments, cursor, end);
    }
    // Typing at the very end lands in the pane.
    if segments.last().is_none_or(|s| s.from != From::Pane || s.at.end as usize != out.len()) {
        segments.push(Segment { at: u32_of(out.len())..u32_of(out.len()), from: From::Pane, offset: u32_of(end) });
    }
    Composed { text: String::from_utf16_lossy(&out), embeds, segments, sources }
}

impl Doc {
    /// The file an edit of this document lands in and the edit there, if it
    /// stays in one file. An insertion on an embed's edge goes into the
    /// embed, unless `pane`.
    fn locate(&self, e: &TextEdit, pane: bool) -> Option<(From, TextEdit)> {
        let inside = |s: &&Segment| s.at.start <= e.start && e.end <= s.at.end && e.start <= e.end;
        let seg = self.segments.iter().filter(inside).min_by_key(|s| match (s.from, pane) {
            (From::Embed(_), false) | (From::Pane, true) => 0,
            _ => 1,
        })?;
        let at = |x: u32| seg.offset + (x - seg.at.start);
        Some((seg.from, TextEdit { start: at(e.start), end: at(e.end), text: e.text.clone() }))
    }

    /// Insertions on an embed's edge, split where they cross a line: on
    /// its last line, up to the first newline, the embed's, the rest (new
    /// lines after it) the pane's; before its first line, through the last
    /// newline, the pane's, the rest the embed's. With whether each goes to
    /// the pane on an edge.
    fn split(&self, edits: Vec<TextEdit>) -> Vec<(TextEdit, bool)> {
        let mut out = Vec::with_capacity(edits.len());
        for e in edits {
            let shown = |at: u32, end: bool| self.embeds.iter().any(|x| !x.missing && if end { x.end == at } else { x.start == at });
            if e.start != e.end || !e.text.contains('\n') {
                out.push((e, false));
            } else if shown(e.start, true) {
                let nl = e.text.find('\n').unwrap_or(0);
                if nl > 0 {
                    out.push((TextEdit { text: e.text[..nl].to_string(), ..e.clone() }, false));
                }
                out.push((TextEdit { text: e.text[nl..].to_string(), ..e }, true));
            } else if shown(e.start, false) {
                let nl = e.text.rfind('\n').map_or(0, |i| i + 1);
                out.push((TextEdit { text: e.text[..nl].to_string(), ..e.clone() }, true));
                if nl < e.text.len() {
                    out.push((TextEdit { text: e.text[nl..].to_string(), ..e }, false));
                }
            } else {
                out.push((e, false));
            }
        }
        out
    }
}

/// Edits of the line diff narrowed to what changed (so a ticked box is one
/// character, not its line), never splitting a surrogate pair.
fn narrow(old: &str, edits: Vec<TextEdit>) -> Vec<TextEdit> {
    let units: Vec<u16> = old.encode_utf16().collect();
    edits
        .into_iter()
        .map(|e| {
            let (s, t) = (e.start as usize, (e.end as usize).min(units.len()));
            if s > t {
                return e;
            }
            let o = &units[s..t];
            let n: Vec<u16> = e.text.encode_utf16().collect();
            let mut p = 0;
            while p < o.len() && p < n.len() && o[p] == n[p] {
                p += 1;
            }
            if p > 0 && (0xD800..0xDC00).contains(&n[p - 1]) {
                p -= 1;
            }
            let mut q = 0;
            while q < o.len() - p && q < n.len() - p && o[o.len() - 1 - q] == n[n.len() - 1 - q] {
                q += 1;
            }
            if q > 0 && (0xDC00..0xE000).contains(&o[o.len() - q]) {
                q -= 1;
            }
            TextEdit { start: u32_of(s + p), end: u32_of(t - q), text: String::from_utf16_lossy(&n[p..n.len() - q]) }
        })
        .collect()
}

// ----- the panes ------------------------------------------------------------------------------

#[derive(Debug)]
pub struct Pane {
    pub id: PaneId,
    /// Vault-relative path of its file.
    pub path: String,
    /// The folder it belongs to (`""`: the vault).
    pub scope: String,
    /// Its file's stamp as last seen (the modification time orders unpinned panes).
    pub stamp: Stamp,
    pub meta: Meta,
    /// Its file was read.
    pub loaded: bool,
    /// Its file is going to the Trash: not shown.
    pub closing: bool,
    /// Its file isn't UTF-8 text.
    pub read_only: bool,
    /// Bumped when the document changes, or an edit of it was turned down.
    pub version: u64,
    pub doc: Option<Arc<Doc>>,
    parsed: Option<Parsed>,
    resolved: Vec<Resolved>,
    /// The latest documents, the current one last.
    history: VecDeque<Arc<Doc>>,
    /// A References pane: its window, and its text (it has no file).
    pub window: Option<WindowId>,
    references: Option<Arc<String>>,
}

impl Pane {
    /// It is the whole note at `path`: one embed of the note without a
    /// part, alone in its body.
    fn shows_whole(&self, path: &str) -> bool {
        let (Some(parsed), Some(doc)) = (&self.parsed, &self.doc) else { return false };
        let ([spec], [embed]) = (parsed.embeds.as_slice(), doc.embeds.as_slice()) else { return false };
        if embed.source.as_deref() != Some(path) || spec.link.contains('#') {
            return false;
        }
        let units: Vec<u16> = parsed.text.encode_utf16().collect();
        let blank = |r: Range<usize>| units.get(r).is_some_and(|u| String::from_utf16_lossy(u).trim().is_empty());
        blank(parsed.body.min(spec.range.start)..spec.range.start) && blank(spec.range.end.min(units.len())..units.len())
    }

    fn new(id: PaneId, path: String, scope: String, stamp: Stamp) -> Pane {
        let meta = Meta { title: stem(file_name(&path)).to_string(), pinned: false, order: None, icon: None };
        Pane {
            id,
            path,
            scope,
            stamp,
            meta,
            loaded: false,
            closing: false,
            read_only: false,
            version: 0,
            doc: None,
            parsed: None,
            resolved: Vec::new(),
            history: VecDeque::new(),
            window: None,
            references: None,
        }
    }

    fn doc_for(&self, version: u64) -> Option<Arc<Doc>> {
        self.history.iter().rev().find(|d| d.version == version).cloned()
    }

    fn install(&mut self, doc: Doc) {
        let doc = Arc::new(doc);
        if self.history.back().is_some_and(|d| d.version == doc.version) {
            self.history.pop_back();
        }
        self.history.push_back(doc.clone());
        while self.history.len() > HISTORY {
            self.history.pop_front();
        }
        self.doc = Some(doc);
    }

    /// Makes the document again from `resolved`; the version moves if its
    /// text or map changed.
    fn recompose(&mut self, resolved: Vec<Resolved>) {
        let Some(parsed) = self.parsed.as_ref() else { return };
        let c = compose(parsed, &resolved);
        let kept = self.doc.as_ref().filter(|d| *d.text == c.text && *d.embeds == c.embeds).map(|d| (d.text.clone(), d.embeds.clone(), d.version));
        let (text, embeds, version) = match kept {
            Some(kept) => kept,
            None => {
                self.version += 1;
                (Arc::new(c.text), Arc::new(c.embeds), self.version)
            }
        };
        let doc = Doc { version, text, embeds, pane_text: parsed.text.clone(), segments: c.segments, sources: c.sources };
        self.install(doc);
        self.resolved = resolved;
    }

    /// The same document as a new version (an edit was turned down).
    fn bump(&mut self) {
        let Some(doc) = self.doc.as_deref().cloned() else { return };
        self.version += 1;
        self.install(Doc { version: self.version, ..doc });
    }
}

/// A file a pane reads: its own, or a note it embeds that no window has.
#[derive(Debug, Default)]
struct File {
    /// What panes show: the text on disk, or ours being written over it.
    text: Option<Arc<String>>,
    /// The text on disk at `stamp`.
    disk: Option<Arc<String>>,
    stamp: Option<Stamp>,
    format: TextFormat,
    lossy: bool,
    /// The last look found nothing.
    gone: bool,
    io: FileIo,
    op: u64,
    want_read: bool,
    want_check: bool,
}

#[derive(Debug, Default)]
enum FileIo {
    #[default]
    Idle,
    Stat,
    Read,
    Write {
        text: Arc<String>,
    },
}

/// What an answer about a file says beyond the file.
enum Outcome {
    Fine,
    /// Our change and theirs touched the same lines: theirs stays.
    Conflict,
    Gone,
    Failed(String),
}

impl File {
    /// Text of ours not on disk yet.
    fn pending(&self) -> bool {
        match (&self.text, &self.disk) {
            (Some(t), Some(d)) => !Arc::ptr_eq(t, d) && **t != **d,
            _ => false,
        }
    }

    fn idle(&self) -> bool {
        matches!(self.io, FileIo::Idle) && !self.pending()
    }

    fn start(&mut self, op: FsOp, io: FileIo, path: &str, generation: u64, out: &mut Out) {
        self.op += 1;
        self.io = io;
        let (n, path) = (self.op, path.to_string());
        out.fs(op, move |o| Reply::Panes(PanesReply::File { generation, path, op: n, out: o }));
    }

    fn kick(&mut self, path: &str, root: &str, generation: u64, out: &mut Out) {
        if !matches!(self.io, FileIo::Idle) {
            return;
        }
        let abs = paths::join(root, path);
        if self.want_read || (self.text.is_none() && !self.gone) {
            self.want_read = false;
            self.want_check = false;
            return self.start(FsOp::Read { path: abs }, FileIo::Read, path, generation, out);
        }
        if self.pending()
            && !self.lossy
            && let (Some(text), Some(stamp)) = (self.text.clone(), self.stamp)
        {
            let op = FsOp::Write { path: abs, text: (*text).clone(), format: self.format, expect: Some(stamp) };
            return self.start(op, FileIo::Write { text }, path, generation, out);
        }
        if self.want_check {
            self.want_check = false;
            let op = if self.stamp.is_some() { FsOp::Stat { path: abs } } else { FsOp::Read { path: abs } };
            let io = if self.stamp.is_some() { FileIo::Stat } else { FileIo::Read };
            self.start(op, io, path, generation, out);
        }
    }

    fn gone(&mut self) {
        self.text = None;
        self.disk = None;
        self.stamp = None;
        self.gone = true;
    }

    fn took(&mut self, io: FileIo, answer: FsOutput) -> Outcome {
        match (io, answer) {
            (FileIo::Stat, FsOutput::Stat(stamp)) => {
                if self.stamp != Some(stamp) {
                    self.want_read = true;
                }
                Outcome::Fine
            }
            (FileIo::Stat | FileIo::Read, FsOutput::NotFound) => {
                self.gone();
                Outcome::Fine
            }
            (FileIo::Read, FsOutput::Read(file)) => self.read(file),
            (FileIo::Read, _) => {
                if self.text.is_none() {
                    self.gone = true;
                }
                Outcome::Fine
            }
            (FileIo::Write { text }, FsOutput::Written(stamp)) => {
                self.disk = Some(text);
                self.stamp = Some(stamp);
                Outcome::Fine
            }
            (FileIo::Write { .. }, FsOutput::Changed(Some(_))) => {
                // Someone wrote first: read, merge, write again.
                self.want_read = true;
                Outcome::Fine
            }
            (FileIo::Write { .. }, FsOutput::Changed(None) | FsOutput::NotFound) => {
                self.gone();
                Outcome::Gone
            }
            (FileIo::Write { .. }, answer) => {
                self.text = self.disk.clone();
                Outcome::Failed(match answer {
                    FsOutput::Failed(why) => why,
                    other => format!("{other:?}"),
                })
            }
            (FileIo::Stat | FileIo::Idle, _) => Outcome::Fine,
        }
    }

    /// The file as read now, with our change (if any) merged in.
    fn read(&mut self, file: NoteFile) -> Outcome {
        let theirs = match &self.disk {
            Some(d) if **d == file.text => d.clone(),
            _ => Arc::new(file.text),
        };
        let mut outcome = Outcome::Fine;
        let next = match (&self.text, self.pending()) {
            (Some(ours), true) if **ours == *theirs => theirs.clone(),
            (Some(ours), true) => match self.disk.as_ref().and_then(|base| merge::merge(base, ours, &theirs)) {
                Some(merged) if merged == *theirs => theirs.clone(),
                Some(merged) => Arc::new(merged),
                None => {
                    outcome = Outcome::Conflict;
                    theirs.clone()
                }
            },
            (Some(text), false) if **text == *theirs => text.clone(),
            _ => theirs.clone(),
        };
        self.text = Some(next);
        self.disk = Some(theirs);
        self.stamp = Some(file.stamp);
        self.format = file.format;
        self.lossy = file.lossy;
        self.gone = false;
        outcome
    }
}

/// The panes of the open vault.
#[derive(Debug, Default)]
pub struct Panes {
    /// The vault's generation: answers for another are dropped.
    generation: u64,
    /// In sidebar order.
    pub list: Vec<Pane>,
    files: HashMap<String, File>,
    scanning: bool,
    scan_queued: bool,
    /// Per window: the note and the references' version its References
    /// pane was made for, and whether it has one.
    made_for: HashMap<WindowId, (String, u64, bool)>,
    /// Added to Panes, written, to show in the window once a scan finds it.
    to_show: Vec<(WindowId, String)>,
}

impl Panes {
    /// No write of ours under way or waiting.
    pub fn idle(&self) -> bool {
        self.files.values().all(File::idle)
    }

    /// A file the panes know: a pane, or a note one shows.
    pub fn knows(&self, path: &str) -> bool {
        self.files.contains_key(path) || self.list.iter().any(|p| p.path == path)
    }

    pub fn get(&self, id: PaneId) -> Option<&Pane> {
        self.list.iter().find(|p| p.id == id)
    }

    /// The pane files (vault-relative), as the last scan found them.
    pub fn pane_files(&self) -> impl Iterator<Item = &str> {
        self.list.iter().filter(|p| p.window.is_none()).map(|p| p.path.as_str())
    }

    fn get_mut(&mut self, id: PaneId) -> Option<&mut Pane> {
        self.list.iter_mut().find(|p| p.id == id)
    }
}

/// The panes window `window` shows: the agent runs', the vault's, those of
/// the folders its note is in (`folder`: the note's folder, `None` without
/// a note), and its References.
pub fn visible(model: &Model, window: Option<WindowId>, folder: Option<&str>) -> Vec<PaneId> {
    let runs = model.agents.runs.iter().map(|r| r.pane);
    let files = model
        .panes
        .list
        .iter()
        .filter(|p| p.window.is_none())
        .filter(|p| p.loaded && !p.closing && (p.scope.is_empty() || folder.is_some_and(|f| is_under(f, &p.scope))))
        .map(|p| p.id);
    // Once its document is made (the shells take a pane with its text).
    let references = model.panes.list.iter().filter(|p| p.window.is_some() && p.window == window && p.loaded && p.doc.is_some()).map(|p| p.id);
    runs.chain(files).chain(references).collect()
}

/// The References panes: one per window whose note has references, made
/// again when its note or the references change.
fn sync_references(model: &mut Model) {
    let Some(vault) = model.vault.as_ref() else { return };
    let index = vault.index.clone();
    let version = model.refs.version;
    let shown: Vec<(WindowId, String)> =
        model.windows.iter().filter_map(|w| w.note.and_then(|n| notes::find(model, n)).map(|n| (w.id, n.path.clone()))).collect();
    let mut keep: HashSet<WindowId> = HashSet::new();
    for (w, path) in shown {
        let fresh = model.panes.made_for.get(&w).is_some_and(|(p, v, _)| *p == path && *v == version);
        let had = model.panes.made_for.get(&w).is_some_and(|(_, _, had)| *had);
        let exists = model.panes.list.iter().any(|p| p.window == Some(w));
        if fresh && (exists || !had) {
            if exists {
                keep.insert(w);
            }
            continue;
        }
        let found = crate::refs::references(model, &path);
        model.panes.made_for.insert(w, (path.clone(), version, !found.is_empty()));
        if found.is_empty() {
            continue;
        }
        keep.insert(w);
        let mut text = String::new();
        let mut blocks = 0;
        for (src, lines) in &found {
            if blocks >= REFERENCES_MAX {
                break;
            }
            let title = crate::attachments::link_text(&index, src);
            text.push_str(&format!("**{title}**\n"));
            let target = src.strip_suffix(".md").unwrap_or(src);
            for l in lines.iter().take(REFERENCES_MAX - blocks) {
                text.push_str(&format!("![[{target}#L{}]]\n", l + 1));
                blocks += 1;
            }
            text.push('\n');
        }
        let text = Arc::new(text);
        match model.panes.list.iter_mut().find(|p| p.window == Some(w)) {
            Some(p) => p.references = Some(text),
            None => {
                let id = model.ids.pane();
                let mut p = Pane::new(id, REFERENCES.to_string(), String::new(), Stamp { id: FileId { dev: 0, ino: 0 }, len: 0, mtime_ns: 0, ctime_ns: 0 });
                p.window = Some(w);
                p.references = Some(text);
                model.panes.list.push(p);
            }
        }
    }
    let windows: HashSet<WindowId> = model.windows.iter().map(|w| w.id).collect();
    model.panes.made_for.retain(|w, _| windows.contains(w));
    model.panes.list.retain(|p| p.window.is_none_or(|w| keep.contains(&w)));
}

// ----- input -------------------------------------------------------------------------------

/// What the inspector does with a pane.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum PaneInput {
    /// Edits of the document of version `seen` (UTF-16 ranges of its
    /// text, in order, not overlapping): a box ticked, a word typed.
    Edit { seen: u64, edits: Vec<TextEdit> },
    /// The inspector's whole text of the pane, derived from version `seen`
    /// (as `EditorInput::TextChanged`): what changed goes to the files.
    TextChanged { text: String, seen: u64 },
    /// Pin (last among the pinned, unless it has an order) or unpin.
    Pin(bool),
    /// Put it before (or `after`) pane `target`: among the pinned (it is
    /// pinned, and the pinned are numbered again), or, next to an unpinned
    /// one, unpinned.
    Move { target: PaneId, after: bool },
    /// An unpinned pane's file goes to the Trash; a run's pane cancels the
    /// run while it runs, and goes once it ended.
    Close,
    /// A run's pane: stop the run (other panes: nothing).
    Cancel,
    /// Open its file as a note.
    Open { new_window: bool },
    SetCollapsed(bool),
}

pub fn input(model: &mut Model, id: PaneId, input: PaneInput, out: &mut Out) {
    if agents::pane_input(model, id, &input, out) {
        return;
    }
    if model.vault.is_none() || model.panes.get(id).is_none() {
        return;
    }
    // References have no file: only their embeds edit, and they fold.
    if model.panes.get(id).is_some_and(|p| p.window.is_some())
        && matches!(input, PaneInput::Pin(_) | PaneInput::Move { .. } | PaneInput::Close | PaneInput::Open { .. })
    {
        return out.platform(PlatformOp::Beep);
    }
    match input {
        PaneInput::Edit { seen, edits } => edit(model, id, seen, edits, out),
        PaneInput::TextChanged { text, seen } => {
            let Some(doc) = model.panes.get(id).and_then(|p| p.doc_for(seen)) else { return turn_down(model, id, None, out) };
            let edits = narrow(&doc.text, merge::edits(&doc.text, &text));
            if !edits.is_empty() {
                edit(model, id, seen, edits, out);
            }
        }
        PaneInput::Pin(pin) => pin_pane(model, id, pin, out),
        PaneInput::Move { target, after } => move_pane(model, id, target, after, out),
        PaneInput::Close => {
            let Some(pane) = model.panes.get_mut(id) else { return };
            if pane.meta.pinned {
                return out.platform(PlatformOp::Beep);
            }
            pane.closing = true;
            let path = pane.path.clone();
            files::trash(model, &path);
        }
        PaneInput::Cancel => {}
        PaneInput::Open { new_window } => {
            let Some(path) = model.panes.get(id).map(|p| p.path.clone()) else { return };
            let w = windows::ensure_window(model);
            windows::open(model, w, &path, OpenHow::new_window(new_window), out);
        }
        PaneInput::SetCollapsed(collapsed) => {
            let (Some(root), Some(path)) = (model.vault.as_ref().map(|v| v.root.clone()), model.panes.get(id).map(|p| p.path.clone())) else {
                return;
            };
            if model.state.set_pane_collapsed(&root, &path, collapsed) {
                settings::state_changed(model, out);
            }
        }
    }
}

/// Why an edit wasn't made.
enum Refusal {
    Conflict(String),
    ReadOnly(String),
    Gone(String),
}

fn edit(model: &mut Model, id: PaneId, seen: u64, edits: Vec<TextEdit>, out: &mut Out) {
    let Some(pane) = model.panes.get(id) else { return };
    let Some(doc) = pane.doc_for(seen) else { return turn_down(model, id, None, out) };
    let pane_path = pane.path.clone();
    // Per file: its text in that document, and the edits there.
    let mut groups: Vec<(String, Arc<String>, bool, Vec<TextEdit>)> = Vec::new();
    for (e, pane) in doc.split(edits) {
        let Some((from, mapped)) = doc.locate(&e, pane) else {
            out.platform(PlatformOp::Beep);
            return turn_down(model, id, None, out);
        };
        let (path, base, read_only) = match from {
            From::Pane if pane_path == REFERENCES => {
                out.platform(PlatformOp::Beep);
                return turn_down(model, id, None, out);
            }
            From::Pane => (pane_path.clone(), doc.pane_text.clone(), false),
            From::Embed(i) => match doc.sources.get(i).and_then(Option::as_ref) {
                Some(s) => (s.path.clone(), s.text.clone(), s.read_only),
                None => (pane_path.clone(), doc.pane_text.clone(), false),
            },
        };
        match groups.iter_mut().find(|g| g.0 == path) {
            Some(g) => g.3.push(mapped),
            None => groups.push((path, base, read_only, vec![mapped])),
        }
    }
    let mut refusals = Vec::new();
    for (path, base, read_only, mut edits) in groups {
        if read_only {
            refusals.push(Refusal::ReadOnly(path));
            continue;
        }
        edits.sort_by_key(|e| (e.start, e.end));
        if edits.windows(2).any(|w| w[1].start < w[0].end) {
            out.platform(PlatformOp::Beep);
            return turn_down(model, id, None, out);
        }
        let ours = merge::apply_edits(&base, &edits);
        // The pane's own text: its embeds stay embeds (a line joined to
        // one would show its link instead).
        if path == pane_path {
            let now = parse_pane(&path, Arc::new(ours.clone())).embeds;
            let mut links = now.iter().map(|s| s.link.as_str());
            if !doc.embeds.iter().filter(|e| !e.missing).all(|e| links.any(|l| l == e.link)) {
                out.platform(PlatformOp::Beep);
                return turn_down(model, id, None, out);
            }
        }
        if let Err(why) = write_through(model, &path, &base, ours, out) {
            refusals.push(why);
        }
    }
    if let Some(why) = refusals.into_iter().next() {
        turn_down(model, id, Some(why), out);
    }
}

/// The shell showed an edit that wasn't made: a new version for it to take.
fn turn_down(model: &mut Model, id: PaneId, why: Option<Refusal>, out: &mut Out) {
    let title = |p: &str| paths::display_name(p, false).to_string();
    let text = match why {
        Some(Refusal::Conflict(p)) => Some(format!("“{}” changed meanwhile, so that change wasn’t made", title(&p))),
        Some(Refusal::ReadOnly(p)) => Some(format!("“{}” isn’t UTF-8 text, so it can’t be changed", title(&p))),
        Some(Refusal::Gone(p)) => Some(format!("“{}” is gone", title(&p))),
        None => None,
    };
    if let Some(text) = text {
        notices::show(model, &text, out);
    }
    if let Some(pane) = model.panes.get_mut(id) {
        pane.bump();
    }
}

/// The note open in a window at `path`, if any.
fn open_note(notes: &[Note], root: &str, path: &str) -> Option<NoteId> {
    notes.iter().find(|n| n.root == root && n.path == path && !n.discarded).map(|n| n.id)
}

/// A file's text as panes show it: the editor's (as the core has it) if a
/// window has it, else as read; and whether it is read-only.
fn current(notes: &[Note], files: &HashMap<String, File>, root: &str, path: &str) -> Option<(Arc<String>, bool)> {
    if let Some(n) = notes.iter().find(|n| n.root == root && n.path == path && !n.discarded) {
        return Some((n.text.clone(), n.read_only));
    }
    files.get(path).and_then(|f| f.text.clone().map(|t| (t, f.lossy)))
}

/// `ours` (worked out on `base`) into the file at `path`: through its
/// note if a window has it, else written (merged with what the file has
/// now, if that isn't `base`).
fn write_through(model: &mut Model, path: &str, base: &Arc<String>, ours: String, out: &mut Out) -> Result<(), Refusal> {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return Err(Refusal::Gone(path.into())) };
    if let Some(id) = open_note(&model.notes, &root, path) {
        if notes::find(model, id).is_some_and(|n| n.read_only) {
            return Err(Refusal::ReadOnly(path.into()));
        }
        return if notes::edit_from(model, id, base, ours, None, out) { Ok(()) } else { Err(Refusal::Conflict(path.into())) };
    }
    let Some(file) = model.panes.files.get_mut(path) else { return Err(Refusal::Gone(path.into())) };
    let Some(now) = file.text.clone() else { return Err(Refusal::Gone(path.into())) };
    if file.lossy {
        return Err(Refusal::ReadOnly(path.into()));
    }
    let next = if *now == **base {
        ours
    } else if *now == ours {
        return Ok(());
    } else {
        merge::merge(base, &now, &ours).ok_or_else(|| Refusal::Conflict(path.into()))?
    };
    if next != *now {
        file.text = Some(Arc::new(next));
    }
    Ok(())
}

/// Sets frontmatter properties of pane `id` (other lines untouched).
fn set_props(model: &mut Model, id: PaneId, props: &[(&str, String)], out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    let Some(path) = model.panes.get(id).map(|p| p.path.clone()) else { return };
    let Some((text, read_only)) = current(&model.notes, &model.panes.files, &root, &path) else { return };
    if read_only {
        return out.platform(PlatformOp::Beep);
    }
    let ours = props.iter().fold((*text).clone(), |t, (k, v)| set_property(&t, k, v));
    if let Err(why) = write_through(model, &path, &text, ours, out) {
        turn_down(model, id, Some(why), out);
    }
}

fn pin_pane(model: &mut Model, id: PaneId, pin: bool, out: &mut Out) {
    let Some(pane) = model.panes.get(id) else { return };
    if pane.meta.pinned == pin {
        return;
    }
    if !pin {
        return set_props(model, id, &[("pinned", "false".into())], out);
    }
    let mut props = vec![("pinned", "true".to_string())];
    if pane.meta.order.is_none() {
        let last = model.panes.list.iter().filter(|p| p.meta.pinned).filter_map(|p| p.meta.order).fold(0.0, f64::max);
        props.push(("order", number(last.floor() + 1.0)));
    }
    set_props(model, id, &props, out);
}

fn move_pane(model: &mut Model, id: PaneId, target: PaneId, after: bool, out: &mut Out) {
    let Some(goal) = model.panes.get(target) else { return };
    if target == id {
        return;
    }
    if !goal.meta.pinned {
        if model.panes.get(id).is_some_and(|p| p.meta.pinned) {
            set_props(model, id, &[("pinned", "false".into())], out);
        }
        return;
    }
    let mut order: Vec<PaneId> = model.panes.list.iter().filter(|p| p.meta.pinned && p.id != id).map(|p| p.id).collect();
    let Some(at) = order.iter().position(|p| *p == target) else { return };
    order.insert(at + usize::from(after), id);
    for (k, pid) in order.into_iter().enumerate() {
        let n = (k + 1) as f64;
        let Some(p) = model.panes.get(pid) else { continue };
        let mut props = Vec::new();
        if !p.meta.pinned {
            props.push(("pinned", "true".to_string()));
        }
        if p.meta.order != Some(n) {
            props.push(("order", number(n)));
        }
        if !props.is_empty() {
            set_props(model, pid, &props, out);
        }
    }
}

// ----- finding them -------------------------------------------------------------------------

#[derive(Debug)]
pub enum PanesReply {
    Scanned { generation: u64, out: FsOutput },
    File { generation: u64, path: String, op: u64, out: FsOutput },
    /// Add to Panes wrote `path`, for `window`.
    Added { generation: u64, window: WindowId, path: String, out: FsOutput },
}

/// Another vault opened: its panes are looked for.
pub fn reset(model: &mut Model, out: &mut Out) {
    let generation = model.vault.as_ref().map_or(0, |v| v.generation);
    model.panes = Panes { generation, ..Panes::default() };
    rescan(model, out);
}

/// Looks for the vault's panes (coalesced: one running plus one queued).
pub fn rescan(model: &mut Model, out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    let panes = &mut model.panes;
    if panes.scanning {
        panes.scan_queued = true;
        return;
    }
    panes.scanning = true;
    let generation = panes.generation;
    out.fs(FsOp::ScanPanes { root }, move |o| Reply::Panes(PanesReply::Scanned { generation, out: o }));
}

/// The watcher saw `changed` (vault-relative): panes come and go, and the
/// files panes read are checked.
pub fn watched(model: &mut Model, changed: &[String], out: &mut Out) {
    if changed.iter().any(|p| is_pane_path(p)) {
        rescan(model, out);
    }
    for p in changed {
        if let Some(f) = model.panes.files.get_mut(p) {
            f.want_check = true;
        }
    }
}

/// The watcher lost track: everything is checked.
pub fn resync(model: &mut Model, out: &mut Out) {
    for f in model.panes.files.values_mut() {
        f.want_check = true;
    }
    rescan(model, out);
}

/// `path` (a pane, or a folder of them) went to the Trash.
pub fn removed(model: &mut Model, path: &str) {
    model.panes.list.retain(|p| !is_under(&p.path, path));
}

/// Its file couldn't go to the Trash: the pane shows again.
pub fn trash_failed(model: &mut Model, path: &str) {
    for p in model.panes.list.iter_mut().filter(|p| is_under(&p.path, path)) {
        p.closing = false;
    }
}

pub fn reply(model: &mut Model, reply: PanesReply, out: &mut Out) {
    match reply {
        PanesReply::Scanned { generation, out: answer } => scanned(model, generation, answer, out),
        PanesReply::Added { generation, window, path, out: answer } => {
            if generation != model.panes.generation {
                return;
            }
            match answer {
                FsOutput::Written(_) => {
                    model.panes.to_show.push((window, path));
                    rescan(model, out);
                }
                FsOutput::Failed(why) => notices::show(model, &format!("Couldn’t add it to the panes: {why}"), out),
                _ => {}
            }
        }
        PanesReply::File { generation, path, op, out: answer } => {
            if generation != model.panes.generation {
                return;
            }
            let Some(f) = model.panes.files.get_mut(&path).filter(|f| f.op == op) else { return };
            let io = std::mem::take(&mut f.io);
            let had = f.text.is_some();
            let outcome = f.took(io, answer);
            // A note the panes showed went: the tree learns it now (the
            // watcher's news of it was left to this check).
            if had && f.gone {
                crate::vault::rescan(model, out);
            }
            let name = paths::display_name(&path, false).to_string();
            match outcome {
                Outcome::Fine => {}
                Outcome::Conflict => notices::show(model, &format!("“{name}” changed meanwhile, so that change wasn’t made"), out),
                Outcome::Gone => notices::show(model, &format!("Couldn’t save: “{name}” is gone"), out),
                Outcome::Failed(why) => notices::show(model, &format!("Couldn’t save “{name}”: {why}"), out),
            }
        }
    }
}

fn scanned(model: &mut Model, generation: u64, answer: FsOutput, out: &mut Out) {
    if generation != model.panes.generation || model.vault.is_none() {
        return;
    }
    let queued = std::mem::take(&mut model.panes.scan_queued);
    model.panes.scanning = false;
    if let FsOutput::Panes(entries) = answer {
        // Skills are found by the same scan.
        agents::scanned(model, generation, &entries, out);
        let mut found: Vec<(String, String, Stamp)> =
            entries.into_iter().filter_map(|e| scope_of(&e.rel).map(|s| (e.rel.clone(), s.to_string(), e.stamp))).collect();
        found.sort_by(|a, b| a.0.cmp(&b.0));
        found.dedup_by(|a, b| a.0 == b.0);
        // References have no file: the scan doesn't find them.
        model.panes.list.retain(|p| p.window.is_some() || found.iter().any(|f| f.0 == p.path));
        for (path, scope, stamp) in found {
            match model.panes.list.iter_mut().find(|p| p.path == path) {
                Some(p) => p.stamp = stamp,
                None => {
                    let id = model.ids.pane();
                    model.panes.list.push(Pane::new(id, path.clone(), scope, stamp));
                }
            }
            let file = model.panes.files.entry(path).or_default();
            if file.text.is_some() && file.stamp != Some(stamp) {
                file.want_read = true;
            } else if file.gone {
                file.want_check = true;
            }
        }
        // The notes panes show: changed since?
        let panes: HashSet<String> = model.panes.list.iter().map(|p| p.path.clone()).collect();
        for (path, f) in model.panes.files.iter_mut() {
            if !panes.contains(path) {
                f.want_check = true;
            }
        }
    }
    if queued {
        rescan(model, out);
    }
}

// ----- Add to Panes --------------------------------------------------------------------------

/// Add to Panes: the note at `path` (vault-relative) beside every note, as
/// a pane of the vault's that is the whole note as a live embed:
/// `.konijn/panes/<its name>.md` (numbered when taken, titled with the
/// name then) holding `![[its name]]`, or its path when another note has
/// the name. Shown chosen in `window`'s inspector once the scan finds it.
/// A pane that is that note already is shown instead.
pub fn add_note(model: &mut Model, window: WindowId, path: &str, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    if vault.index.note(path).is_none() {
        return out.platform(PlatformOp::Beep);
    }
    let has = model.panes.list.iter().find(|p| p.scope.is_empty() && p.window.is_none() && !p.closing && p.shows_whole(path));
    if let Some(id) = has.map(|p| p.id) {
        return show(model, window, id);
    }
    let name = stem(file_name(path));
    let link = match vault.index.resolve_note(name) {
        Some(n) if n.path == path => name.to_string(),
        _ => path.strip_suffix(&format!(".{}", extension(path))).unwrap_or(path).to_string(),
    };
    let taken: HashSet<String> = model.panes.list.iter().map(|p| p.path.to_lowercase()).collect();
    let file = (0..1000)
        .map(|n| if n == 0 { name.to_string() } else { format!("{name} {n}") })
        .find(|f| !taken.contains(&format!("{DIR}/{f}.md").to_lowercase()))
        .unwrap_or_else(|| name.to_string());
    let mut text = format!("![[{link}]]\n");
    if file != name {
        text = set_property(&text, "title", &Json::String(name.to_string()).to_string());
    }
    let rel = format!("{DIR}/{file}.md");
    let (abs, generation) = (vault.abs(&rel), model.panes.generation);
    out.fs(FsOp::Put { path: abs, text }, move |o| Reply::Panes(PanesReply::Added { generation, window, path: rel, out: o }));
}

/// Added to Panes and written: shown once a scan found it and its file was
/// read (windows show only read panes); dropped when no scan to come may
/// find it.
fn show_added(model: &mut Model) {
    for (window, path) in std::mem::take(&mut model.panes.to_show) {
        match model.panes.list.iter().find(|p| p.path == path && !p.closing) {
            Some(p) if p.loaded => {
                let id = p.id;
                show(model, window, id);
            }
            Some(_) => model.panes.to_show.push((window, path)),
            None if model.panes.scanning || model.panes.scan_queued => model.panes.to_show.push((window, path)),
            None => {}
        }
    }
}

/// The shell is asked to show pane `id` in `window`'s inspector, chosen.
fn show(model: &mut Model, window: WindowId, id: PaneId) {
    if let Some(w) = windows::get_mut(model, window) {
        w.pane_request = Some(id);
        w.pane_requests += 1;
    }
}

// ----- keeping documents current -----------------------------------------------------------

/// After every update: the panes' frontmatter and documents follow their
/// files, the notes they show and the link index; what is missing is read.
pub fn refresh(model: &mut Model, out: &mut Out) {
    let Some((root, index)) = model.vault.as_ref().map(|v| (v.root.clone(), v.index.clone())) else { return };
    let generation = model.panes.generation;
    // A file a window has keeps its cached text current as it is saved.
    {
        let files = &mut model.panes.files;
        for n in model.notes.iter().filter(|n| n.root == root && !n.discarded && n.settled() && n.stamp.is_some()) {
            if let Some(f) = files.get_mut(&n.path)
                && matches!(f.io, FileIo::Idle)
                && !f.pending()
                && f.stamp != n.stamp
            {
                f.text = Some(n.base.clone());
                f.disk = Some(n.base.clone());
                f.stamp = n.stamp;
                f.format = n.format;
                f.lossy = n.read_only;
                f.gone = false;
            }
        }
    }
    sync_references(model);
    // The folders of the windows' notes: their panes are shown.
    let folders: Vec<String> =
        model.windows.iter().filter_map(|w| w.note.and_then(|n| notes::find(model, n))).map(|n| parent(&n.path).to_string()).collect();
    let shown = |p: &Pane| p.window.is_some() || (p.loaded && !p.closing && (p.scope.is_empty() || folders.iter().any(|f| is_under(f, &p.scope))));

    let mut used: HashSet<String> = HashSet::new();
    let mut needed: Vec<String> = Vec::new();
    let Model { notes, panes, .. } = model;
    let Panes { list, files, .. } = panes;
    for pane in list.iter_mut() {
        let own = match &pane.references {
            Some(t) => Some((t.clone(), false)),
            None => {
                used.insert(pane.path.clone());
                current(notes, files, &root, &pane.path)
            }
        };
        let Some((text, read_only)) = own else {
            needed.push(pane.path.clone());
            continue;
        };
        if let Some(stamp) = files.get(&pane.path).and_then(|f| f.stamp) {
            pane.stamp = stamp;
        }

        pane.read_only = read_only;
        if pane.parsed.as_ref().is_none_or(|p| !Arc::ptr_eq(&p.text, &text)) {
            let parsed = parse_pane(&pane.path, text);
            pane.meta = parsed.meta.clone();
            if pane.window.is_some() {
                pane.meta = Meta { title: "References".into(), pinned: false, order: None, icon: Some("link".into()) };
            }
            pane.loaded = true;
            pane.parsed = Some(parsed);
        }
        if !shown(pane) {
            continue;
        }
        let Some(parsed) = pane.parsed.as_ref() else { continue };
        let mut resolved = Vec::with_capacity(parsed.embeds.len());
        let mut waiting = false;
        for spec in &parsed.embeds {
            resolved.push(match target(&index, spec) {
                Target::NotOurs => Resolved::NotOurs,
                Target::Missing => Resolved::Missing,
                Target::Note(path) => {
                    used.insert(path.clone());
                    match current(notes, files, &root, &path) {
                        Some((text, read_only)) => Resolved::Note { path, text, read_only },
                        None if files.get(&path).is_some_and(|f| f.gone) => Resolved::Missing,
                        None => {
                            needed.push(path);
                            waiting = true;
                            Resolved::Missing
                        }
                    }
                }
            });
        }
        let unchanged = pane.doc.as_ref().is_some_and(|d| Arc::ptr_eq(&d.pane_text, &parsed.text)) && same(&pane.resolved, &resolved);
        if waiting || unchanged {
            continue;
        }
        pane.recompose(resolved);
    }
    list.sort_by(compare);
    for path in needed {
        files.entry(path).or_default();
    }
    // Files no pane reads any more go once ours are written.
    files.retain(|path, f| used.contains(path) || !f.idle());
    for (path, f) in files.iter_mut() {
        f.kick(path, &root, generation, out);
    }
    show_added(model);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn stamp(mtime: i128) -> Stamp {
        Stamp { id: FileId { dev: 1, ino: 1 }, len: 0, mtime_ns: mtime, ctime_ns: mtime }
    }

    fn content(text: &str, fragment: Option<&str>) -> Option<String> {
        let units: Vec<u16> = text.encode_utf16().collect();
        embed_range(text, fragment).map(|r| String::from_utf16_lossy(&units[r]))
    }

    #[test]
    fn pane_files_and_their_folders() {
        assert_eq!(scope_of(".konijn/panes/Today.md"), Some(""));
        assert_eq!(scope_of("job/X/.konijn/panes/a.MD"), Some("job/X"));
        assert_eq!(scope_of(".konijn/panes/.hidden.md"), None);
        assert_eq!(scope_of(".konijn/panes/sub/a.md"), None);
        assert_eq!(scope_of(".konijn/panes/a.txt"), None);
        assert_eq!(scope_of(".git/.konijn/panes/a.md"), None);
        assert_eq!(scope_of("x.konijn/panes/a.md"), None);
        assert_eq!(scope_of("notes/a.md"), None);
        assert!(is_pane_path(".konijn"));
        assert!(is_pane_path("job/.konijn/panes"));
        assert!(is_pane_path("job/.konijn/panes/a.md"));
        assert!(!is_pane_path(".konijn/plugins/x.json"));
        assert!(!is_pane_path(".git/.konijn"));
        assert!(!is_pane_path("job/panes"));
    }

    #[test]
    fn frontmatter_says_what_a_pane_is() {
        let m = meta(".konijn/panes/day.md", "---\ntitle: Картина дня\npinned: true\norder: 2\nicon: sun.max\n---\nBody\n");
        assert_eq!(m, Meta { title: "Картина дня".into(), pinned: true, order: Some(2.0), icon: Some("sun.max".into()) });
        let m = meta("job/.konijn/panes/Run 3.md", "No frontmatter\n");
        assert_eq!(m, Meta { title: "Run 3".into(), pinned: false, order: None, icon: None });
        assert_eq!(meta("a.md", "---\ntitle: 2026\norder: x\n---\n").title, "2026");
        assert_eq!(number(3.0), "3");
        assert_eq!(number(1.5), "1.5");
    }

    #[test]
    fn panes_sort_pinned_by_order_then_newest() {
        let pane = |path: &str, pinned: bool, order: Option<f64>, title: &str, mtime: i128| {
            let mut p = Pane::new(PaneId(0), path.into(), String::new(), stamp(mtime));
            p.meta = Meta { title: title.into(), pinned, order, icon: None };
            p
        };
        let mut list = [
            pane("a.md", false, None, "a", 5),
            pane("b.md", true, None, "b", 1),
            pane("c.md", true, Some(2.0), "c", 1),
            pane("d.md", true, Some(1.0), "Zed", 1),
            pane("e.md", true, Some(1.0), "alpha", 1),
            pane("f.md", false, None, "f", 9),
            pane("g.md", false, None, "g", 5),
            pane("h.md", true, Some(f64::NAN), "h", 1),
        ];
        list.sort_by(compare);
        let order: Vec<&str> = list.iter().map(|p| p.path.as_str()).collect();
        assert_eq!(order, ["e.md", "d.md", "c.md", "b.md", "h.md", "f.md", "a.md", "g.md"]);
    }

    #[test]
    fn a_block_is_its_line_item_or_paragraph() {
        let note = "---\ntags: x\n---\n# Day\n- [ ] call Bob ^a1b2\n  - [ ] find the number\n- [ ] other\n\nOne\ntwo ^p9\n\n| a | b |\n|---|---|\n| 1 | 2 |\n\n^tbl\n";
        assert_eq!(content(note, Some("^a1b2")).as_deref(), Some("- [ ] call Bob ^a1b2\n  - [ ] find the number"));
        assert_eq!(content(note, Some("^P9")).as_deref(), Some("One\ntwo ^p9"));
        assert_eq!(content(note, Some("^tbl")).as_deref(), Some("| a | b |\n|---|---|\n| 1 | 2 |"));
        assert_eq!(content(note, Some("^nope")), None);
        // An id on an item's continuation line ends that item.
        let cont = "- first\n  more text ^c1\n- second\n";
        assert_eq!(content(cont, Some("^c1")).as_deref(), Some("- first\n  more text ^c1"));
    }

    #[test]
    fn a_section_runs_to_the_next_heading_of_its_level() {
        let note = "# Top\nintro\n## Today\n- [ ] a\n### Inner\nx\n\n## Later\ny\n";
        assert_eq!(content(note, Some("today")).as_deref(), Some("## Today\n- [ ] a\n### Inner\nx"));
        assert_eq!(content(note, Some("Top#Later")).as_deref(), Some("## Later\ny"));
        assert_eq!(content(note, Some("Top")).as_deref(), Some(note.trim_end()));
        assert_eq!(content(note, Some("Missing")), None);
    }

    #[test]
    fn a_whole_note_is_its_body() {
        assert_eq!(content("---\na: 1\n---\n\nBody\nmore\n\n", None).as_deref(), Some("Body\nmore"));
        assert_eq!(content("Just text", None).as_deref(), Some("Just text"));
        assert_eq!(content("---\na: 1\n---\n", None).as_deref(), Some(""));
        assert_eq!(content("", None).as_deref(), Some(""));
    }

    #[test]
    fn line_edits_narrow_to_what_changed() {
        let old = "a\n- [ ] task\nb\n";
        let new = "a\n- [x] task\nb\n";
        let e = narrow(old, merge::edits(old, new));
        assert_eq!(e, [TextEdit { start: 5, end: 6, text: "x".into() }]);
        // Surrogate pairs stay whole.
        let (old, new) = ("😀\n", "😃\n");
        let e = narrow(old, merge::edits(old, new));
        assert_eq!(e, [TextEdit { start: 0, end: 2, text: "😃".into() }]);
        assert_eq!(merge::apply_edits(old, &e), new);
    }
}
