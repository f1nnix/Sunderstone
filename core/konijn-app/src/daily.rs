//! Daily notes and blocks (spec-app.md §8): what the Daily Notes plugin of
//! earlier versions did, built into the core, with its commands, links and
//! settings.
//!
//! A note for every day, made from a template: the day's page, an outline
//! ([`konijn_markdown::outline`]) whose top-level items are the day's
//! blocks, in the order they were written. The note name is a date pattern
//! (`dates`) and may contain folders: by default every day has a folder,
//! `daily/2026-11-13/`, with the day's page of the same name in it
//! (`2026-11-13.md`) and the pages made from its blocks (Extract to Page)
//! next to it. With a plain pattern such as `YYYY-MM-DD`, daily notes are
//! single files (`daily/2026-11-13.md`).
//!
//! | id | | keys |
//! |---|---|---|
//! | `daily.today` | Go ▸ Today’s Note: made from the template if missing | ⇧⌘↩ |
//! | `daily.previous`, `daily.next` | Go ▸ the nearest day with notes before / after the open note's (or today) | ⌥⌘←, ⌥⌘→ |
//! | `daily.pick` | Go ▸ Daily Note…: the days, newest first | |
//! | `daily.new-block` | File ▸ New Block: a new item at the end of today's page, the caret in it | ⇧⌘M |
//! | `daily.resume-block` | Go ▸ Resume Last Block: today's page, the caret at the end of its last block | ⇧⌘J |
//! | `daily.extract-block` | Edit ▸ Extract to Page: the selection, or the caret's block with what is under it, into a new page next to the note, a link in its place | ⌥⌘X |
//! | `daily.schedule-today`, `daily.push-day` | Format ▸ ⏳ on the caret's line | |
//!
//! Links: `konijn://daily/today[?day=YYYY-MM-DD]`, `…/new-block`,
//! `…/resume-block` (and the plugin's `konijn://plugin/daily-notes/…`).
//!
//! The three editor commands work on the editor's selection: they come as
//! `EditorInput::Run` with the editor's text (a menu or key that sends
//! `Event::Command` for them gets a `run_request` back, as the palette does).
//! New Block and Resume Last Block edit today's page; when it is open in an
//! editor already, they ask for the editor's text the same way first.
//!
//! Commands run one at a time, in order (a job each). Today and now come
//! from the clock (`TimeOp::Now`) when a command starts. A job's steps ask
//! the runtime and wait; every answer is a fact the job keeps (the clock,
//! the template's text, which paths exist, modification times), and the job
//! then runs again from the top, skipping what it knows.
//!
//! Capture ([`capture`]): what the app's Shortcuts actions write into the
//! vault (a new block, text or files added to a day, files saved in the
//! day's folder, a voice note), Open Daily Note and Get Daily Note, as jobs
//! of their own, each answered with a [`CaptureResult`] for its request.
//!
//! File times: a day's blocks are in the order they were made (the scan's
//! creation times, `ScanEntry::birth_ns`), then by name (numbers by value:
//! `Untitled`, `Untitled 1`, `Untitled 2`…), as the plugin had them; where
//! the platform keeps no creation times, by name alone, which is the order
//! New Block makes them in. "Changed last" is the modification time
//! (`Stamp::mtime_ns`, by `FsOp::Stat`).

pub mod capture;

use std::cmp::Ordering;
use std::collections::{BTreeMap, BTreeSet, VecDeque};
use std::sync::Arc;

use konijn_markdown::LocalDate;
use konijn_markdown::outline;
use konijn_markdown::tasks::{DateField, TaskLine};

use crate::capabilities::*;
use crate::commands;
use crate::dates::{self, Moment};
use crate::ids::{NoteId, WindowId};
use crate::index::VaultIndex;
use crate::model::{Model, Reply};
use crate::paths::{self, file_name, is_under, parent, stem, utf16_len};
use crate::settings::{self, Settings};
use crate::switcher::{self, SwitcherKind, SwitcherRow};
use crate::windows::{self, OpenHow};
use crate::{Out, attachments, notes, notices, vault};

pub use self::capture::{CaptureAction, CaptureResult, CaptureTarget};

/// The picker's titles.
pub const PICK_TITLE: &str = "dddd, D MMMM YYYY";
/// What a new block starts as.
pub const NEW_ITEM: &str = "- ";
/// The Daily Notes plugin's settings in a vault, under the app's names, newest first.
pub const PLUGIN_SETTINGS: [&str; 3] =
    [".konijn/plugins/daily-notes/settings.json", ".larch/plugins/daily-notes/settings.json", ".safire/plugins/daily-notes/settings.json"];

// ----- the rules ------------------------------------------------------------------

/// The settings, as the rules use them.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Config {
    /// Vault-relative, no slashes around it; `""`: the vault's root.
    pub folder: String,
    /// The note name's date pattern (the default when the setting is empty).
    pub format: String,
    /// Vault-relative; `""`: none.
    pub template: String,
}

/// The note is a day's page (not a page in a day's folder).
pub fn is_day_page(model: &Model, path: &str) -> bool {
    let cfg = Config::new(&model.settings);
    let year = model.now.map_or(2026, |n| n.year);
    cfg.day_of(path, year).is_some_and(|d| cfg.path_for(d) == path)
}

impl Config {
    pub fn new(s: &Settings) -> Config {
        let format = s.daily_format.trim();
        Config {
            folder: s.daily_folder.trim().trim_matches('/').to_string(),
            format: if format.is_empty() { settings::DAILY_FORMAT } else { format }.to_string(),
            template: s.daily_template.trim().trim_matches('/').to_string(),
        }
    }

    /// `daily/2026-11-13/2026-11-13.md` for a day.
    pub fn path_for(&self, day: LocalDate) -> String {
        let name = dates::format(Moment::day(day), &self.format);
        if self.folder.is_empty() { format!("{name}.md") } else { format!("{}/{name}.md", self.folder) }
    }

    /// The day a note belongs to: the day it is the daily note of, or, when
    /// the pattern has folders, the day of the folders it is in (so a block
    /// belongs to its folder's day). `this_year` for patterns without one.
    pub fn day_of(&self, path: &str, this_year: i32) -> Option<LocalDate> {
        let rel = path.strip_suffix(".md")?;
        let rel = if self.folder.is_empty() { rel } else { rel.strip_prefix(self.folder.as_str())?.strip_prefix('/')? };
        if let Some(day) = dates::parse(rel, &self.format, this_year) {
            return Some(day);
        }
        let parts: Vec<&str> = self.format.split('/').collect();
        if parts.len() < 2 {
            return None;
        }
        let segments: Vec<&str> = rel.split('/').collect();
        if segments.len() < parts.len() {
            return None;
        }
        let n = parts.len() - 1;
        dates::parse(&segments[..n].join("/"), &parts[..n].join("/"), this_year)
    }

    /// The folder of a day's notes, `daily/2026-11-13`; `None` when every day
    /// is a single file.
    pub fn day_folder(&self, day: LocalDate) -> Option<String> {
        self.format.contains('/').then(|| parent(&self.path_for(day)).to_string())
    }
}

/// A day with notes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Day {
    pub day: LocalDate,
    /// Its daily note.
    pub note: Option<String>,
    /// Its other notes (blocks, and notes in folders inside its own), by path.
    pub others: Vec<String>,
}

/// Every day with notes, oldest first.
pub fn days(cfg: &Config, index: &VaultIndex, this_year: i32) -> Vec<Day> {
    let mut by_day: BTreeMap<LocalDate, Day> = BTreeMap::new();
    for n in index.notes.iter().filter(|n| is_under(&n.path, &cfg.folder)) {
        let Some(day) = cfg.day_of(&n.path, this_year) else { continue };
        let entry = by_day.entry(day).or_insert_with(|| Day { day, note: None, others: Vec::new() });
        if n.path == cfg.path_for(day) {
            entry.note = Some(n.path.clone());
        } else {
            entry.others.push(n.path.clone());
        }
    }
    let mut out: Vec<Day> = by_day.into_values().collect();
    for d in &mut out {
        d.others.sort();
    }
    out
}

/// The day's blocks: the notes in its folder other than its daily note, in
/// the order they were made (the plugin's `created`), then by name (numbers
/// by value). A note without a creation time (one the core made since the
/// last scan, or a platform that keeps none) comes after those with one.
pub fn blocks(cfg: &Config, index: &VaultIndex, day: LocalDate) -> Vec<String> {
    let Some(folder) = cfg.day_folder(day) else { return Vec::new() };
    let note = cfg.path_for(day);
    let mut out: Vec<(Option<i128>, &str)> =
        index.notes.iter().filter(|n| parent(&n.path) == folder && n.path != note).map(|n| (n.birth_ns, n.path.as_str())).collect();
    out.sort_by(|(x, a), (y, b)| {
        x.is_none()
            .cmp(&y.is_none())
            .then_with(|| x.cmp(y))
            .then_with(|| natural(stem(file_name(a)), stem(file_name(b))))
            .then_with(|| a.cmp(b))
    });
    out.into_iter().map(|(_, p)| p.to_string()).collect()
}

/// Names compared the way people count: runs of digits by their value, the
/// rest ignoring case.
pub fn natural(a: &str, b: &str) -> Ordering {
    let (mut x, mut y) = (a.chars().peekable(), b.chars().peekable());
    let digits = |it: &mut std::iter::Peekable<std::str::Chars>| {
        let mut s = String::new();
        while let Some(c) = it.peek().copied().filter(char::is_ascii_digit) {
            s.push(c);
            it.next();
        }
        s
    };
    loop {
        match (x.peek().copied(), y.peek().copied()) {
            (None, None) => return Ordering::Equal,
            (None, Some(_)) => return Ordering::Less,
            (Some(_), None) => return Ordering::Greater,
            (Some(c), Some(d)) if c.is_ascii_digit() && d.is_ascii_digit() => {
                let (n, m) = (digits(&mut x), digits(&mut y));
                let (n0, m0) = (n.trim_start_matches('0'), m.trim_start_matches('0'));
                let o = n0.len().cmp(&m0.len()).then_with(|| n0.cmp(m0)).then_with(|| n.len().cmp(&m.len()));
                if o != Ordering::Equal {
                    return o;
                }
            }
            (Some(c), Some(d)) => {
                let o = c.to_lowercase().cmp(d.to_lowercase());
                if o != Ordering::Equal {
                    return o;
                }
                x.next();
                y.next();
            }
        }
    }
}

/// A new daily note's text: the template with `{{date:FORMAT}}` (the day),
/// `{{time:FORMAT}}` (now), `{{date}}` (`YYYY-MM-DD`), `{{time}}` (`HH:mm`)
/// and `{{title}}` (the last part of the note's name) filled in.
pub fn render(template: &str, cfg: &Config, day: LocalDate, now: Moment) -> String {
    let start = Moment::day(day);
    let name = dates::format(start, &cfg.format);
    let title = name.rsplit('/').next().unwrap_or_default();
    let text = fill(template, "{{date:", |p| dates::format(start, p.trim()));
    let text = fill(&text, "{{time:", |p| dates::format(now, p.trim()));
    text.replace("{{date}}", &day.to_string()).replace("{{time}}", &dates::format(now, "HH:mm")).replace("{{title}}", title)
}

/// `<open>PATTERN}}` (PATTERN: one or more characters other than `}`)
/// replaced by `f(PATTERN)`, everywhere.
fn fill(text: &str, open: &str, f: impl Fn(&str) -> String) -> String {
    let mut out = String::with_capacity(text.len());
    let mut rest = text;
    while let Some(at) = rest.find(open) {
        let after = &rest[at + open.len()..];
        let len = after.find('}').unwrap_or(after.len());
        if len > 0 && after[len..].starts_with("}}") {
            out.push_str(&rest[..at]);
            out.push_str(&f(&after[..len]));
            rest = &after[len + 2..];
        } else {
            // `{` is one byte: look again just after it.
            out.push_str(&rest[..at + 1]);
            rest = &rest[at + 1..];
        }
    }
    out.push_str(rest);
    out
}

/// The caret's line with `⏳ day`: today (Schedule Today), or the day after
/// the line's ⏳, else after today (Push One Day). A line that isn't a task
/// becomes one; the scheduled date goes where the Tasks plugin puts it
/// (replacing one there, else in its field order: before 📅, ✅…, with a
/// block id last); 📅 is left alone. `None` for a blank line.
pub fn schedule_line(line: &str, today: LocalDate, push: bool) -> Option<String> {
    if line.trim().is_empty() {
        return None;
    }
    let mut task = match TaskLine::parse(line) {
        Some(t) => t,
        None => TaskLine::parse(&as_task(line))?,
    };
    let day = if push { task.task().scheduled.unwrap_or(today).adding_days(1)? } else { today };
    task.set_date(DateField::Scheduled, Some(day));
    Some(task.into_text())
}

/// A line made a task as the plugin did:
/// `^(\s*)(?:([-*+]|\d+[.)])\s+)?(?:\[(.)\]\s*)?(.*)$` →
/// `<indent><marker or -> [<status or space>] <rest>`.
fn as_task(line: &str) -> String {
    let body = line.trim_start();
    let indent = &line[..line.len() - body.len()];
    let mut rest = body;
    let mut marker = "-";
    let len = if rest.starts_with(['-', '*', '+']) {
        1
    } else {
        let digits = rest.bytes().take_while(u8::is_ascii_digit).count();
        if digits > 0 && rest[digits..].starts_with(['.', ')']) { digits + 1 } else { 0 }
    };
    if len > 0 {
        let after = rest[len..].trim_start();
        if after.len() < rest.len() - len {
            marker = &rest[..len];
            rest = after;
        }
    }
    let mut status = ' ';
    let mut chars = rest.chars();
    if chars.next() == Some('[')
        && let Some(c) = chars.next()
        && chars.next() == Some(']')
    {
        status = c;
        rest = chars.as_str().trim_start();
    }
    format!("{indent}{marker} [{status}] {rest}")
}

/// Daily Note…'s rows, newest first (ids `YYYY-MM-DD`): the days with notes,
/// and today first ("Today, new") when it has none; and where today is.
pub fn pick_rows(days: &[Day], today: LocalDate) -> (Vec<SwitcherRow>, usize) {
    let row = |day: LocalDate, detail: String| SwitcherRow {
        id: day.to_string(),
        title: dates::format(Moment::day(day), PICK_TITLE),
        subtitle: None,
        detail: (!detail.is_empty()).then_some(detail),
        ..SwitcherRow::default()
    };
    let mut rows: Vec<SwitcherRow> =
        days.iter().rev().map(|d| row(d.day, if d.day == today { "Today".into() } else { describe(d) })).collect();
    if !days.iter().any(|d| d.day == today) {
        rows.insert(0, row(today, "Today, new".into()));
    }
    let today = today.to_string();
    let selected = rows.iter().position(|r| r.id == today).unwrap_or(0);
    (rows, selected)
}

/// "3 notes" for a day with blocks; nothing for a day that is just its note.
fn describe(d: &Day) -> String {
    match d.others.len() {
        0 => String::new(),
        1 => "1 note".into(),
        n => format!("{n} notes"),
    }
}

/// The byte offset of UTF-16 offset `at` (inside a character: its start;
/// past the end: the end).
fn byte_at(text: &str, at: u32) -> usize {
    let mut units = 0u32;
    for (i, c) in text.char_indices() {
        let next = units + c.len_utf16() as u32;
        if next > at {
            return i;
        }
        units = next;
    }
    text.len()
}

// ----- jobs ----------------------------------------------------------------------

/// What a job does.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Action {
    /// Today's Note.
    Today,
    /// A day's note (a link's `?day=`).
    Day(LocalDate),
    /// Previous (-1) / Next (1) Daily Note.
    Step(i32),
    /// Daily Note…: the picker opens.
    Pick,
    /// The picker chose a day.
    Picked(LocalDate),
    /// New Block; `synced` as Resume Last Block's.
    NewBlock { synced: Option<NoteId> },
    /// Resume Last Block; `synced`: run from that note's editor, whose text
    /// the core has just been given.
    ResumeBlock { synced: Option<NoteId> },
    /// Extract to Page from note `note` at `path`, whose text was `base`:
    /// the page `name` with `text`; bytes `cut` of `base` become `prefix`
    /// and the page's link.
    Extract { note: NoteId, path: String, base: Arc<String>, cut: std::ops::Range<usize>, prefix: String, name: String, text: String },
    /// Schedule Today (`push`: Push One Day) on the line of byte `head` of
    /// `note`, whose text was `base`.
    Schedule { note: NoteId, base: Arc<String>, head: usize, push: bool },
    /// A capture (Shortcuts): answered with a [`CaptureResult`] for `request`.
    Capture { request: u64, action: CaptureAction },
}

#[derive(Debug, Default)]
pub struct Daily {
    queue: VecDeque<Job>,
    running: Option<Job>,
    /// The vault's Daily Notes plugin settings are being looked for: jobs
    /// wait for them (a capture right after launch must use them).
    reading_plugin: bool,
    /// The captures' answers, oldest first (the last [`capture::KEPT`]).
    pub captures: Arc<Vec<CaptureResult>>,
}

#[derive(Debug)]
struct Job {
    id: u64,
    action: Action,
    /// Answers still to come.
    in_flight: usize,
    clock: Option<Moment>,
    /// The template's text, once read (empty without one).
    template: Option<String>,
    /// Paths found or made, and found missing (notes and folders).
    present: BTreeSet<String>,
    absent: BTreeSet<String>,
    /// The block it made.
    block: Option<String>,
    /// Modification times (ns; `i128::MIN`: unknown), and the paths asked.
    times: BTreeMap<String, i128>,
    asked: BTreeSet<String>,
    /// The note it asked a window to open, and whether a window showed it
    /// already (its editor may have text the core hasn't).
    opened: Option<String>,
    was_shown: bool,
    /// Something failed (a notice said what): nothing more is done.
    failed: bool,
    /// What a capture knows.
    cap: capture::Facts,
}

/// Why a step stops.
enum Halt {
    /// An answer is to come (or a note to show).
    Wait,
    /// The job is over.
    Done,
}

type Step<T> = Result<T, Halt>;

/// An answer for daily notes.
#[derive(Debug)]
pub struct DailyReply(Kind);

#[derive(Debug)]
enum Kind {
    Job { job: u64, what: What, answer: Answer },
    /// The plugin's settings read from the vault (`n`: which of `PLUGIN_SETTINGS`).
    Plugin { generation: u64, n: usize, out: FsOutput },
}

#[derive(Debug)]
enum What {
    Clock,
    Template,
    /// Is this note or folder there?
    Probe(String),
    MakeFolder(String),
    MakeNote(String),
    Block,
    Time(String),
    /// A capture copying its `n`-th file in.
    Copy(usize),
    /// A capture reading the note it adds to, and writing it.
    ReadTarget,
    WriteTarget,
}

#[derive(Debug)]
enum Answer {
    Fs(FsOutput),
    Time(TimeOutput),
}

fn push(model: &mut Model, action: Action) {
    if model.vault.is_none() {
        return;
    }
    let job = new_job(model, action);
    model.daily.queue.push_back(job);
}

fn new_job(model: &mut Model, action: Action) -> Job {
    Job {
        id: model.ids.serial(),
        action,
        in_flight: 0,
        clock: None,
        template: None,
        present: BTreeSet::new(),
        absent: BTreeSet::new(),
        block: None,
        times: BTreeMap::new(),
        asked: BTreeSet::new(),
        opened: None,
        was_shown: false,
        failed: false,
        cap: capture::Facts::default(),
    }
}

impl Job {
    fn capture(&self) -> Option<u64> {
        match self.action {
            Action::Capture { request, .. } => Some(request),
            _ => None,
        }
    }
}

// ----- input -----------------------------------------------------------------------

/// A `daily.*` command (menus, keys, the palette, agents).
pub fn command(model: &mut Model, id: &str) {
    match id {
        "daily.today" => push(model, Action::Today),
        "daily.previous" => push(model, Action::Step(-1)),
        "daily.next" => push(model, Action::Step(1)),
        "daily.pick" => switcher::toggle(model, SwitcherKind::Days),
        "daily.new-block" => push(model, Action::NewBlock { synced: None }),
        "daily.resume-block" => push(model, Action::ResumeBlock { synced: None }),
        // They need the editor's selection: the shell sends them with it.
        "daily.extract-block" | "daily.schedule-today" | "daily.push-day" | "outline.copy-link" => {
            let n = model.ids.serial();
            model.run_request = Some((id.to_string(), n));
        }
        _ => {}
    }
}

/// A Shortcuts action ([`capture`]): queued with or without a vault (the
/// queue decides when it runs, or that it fails).
pub fn capture(model: &mut Model, request: u64, action: CaptureAction) {
    let job = new_job(model, Action::Capture { request, action });
    model.daily.queue.push_back(job);
}

/// Daily Note… opens (its rows need today).
pub fn pick(model: &mut Model) {
    push(model, Action::Pick);
}

/// The picker chose the day `day` (`YYYY-MM-DD`).
pub fn picked(model: &mut Model, day: &str) {
    if let Some(day) = dates::day_from_str(day) {
        push(model, Action::Picked(day));
    }
}

/// A `konijn://daily/<action>?day=…` link (or the plugin's).
pub fn open_url(model: &mut Model, action: &str, day: Option<String>) {
    match (action, day) {
        ("today", None) => push(model, Action::Today),
        ("today", Some(day)) => {
            if let Some(day) = dates::day_from_str(&day) {
                push(model, Action::Day(day));
            }
        }
        ("new-block", _) => push(model, Action::NewBlock { synced: None }),
        ("resume-block", _) => push(model, Action::ResumeBlock { synced: None }),
        _ => {}
    }
}

/// An editor command with the editor's selection (`EditorInput::Run`; the
/// note's text is the editor's).
pub fn run_in_editor(model: &mut Model, note: NoteId, command: &str, anchor: u32, head: u32, out: &mut Out) {
    let Some(n) = notes::find(model, note) else { return };
    let (base, path) = (n.text.clone(), n.path.clone());
    let (a, h) = (byte_at(&base, anchor), byte_at(&base, head));
    match command {
        "daily.extract-block" => {
            commands::note_recent(model, command);
            match extraction(&base, a.min(h), a.max(h)) {
                Some(x) => push(model, Action::Extract { note, path, base, cut: x.cut, prefix: x.prefix, name: x.name, text: x.text }),
                None => notices::show(model, "Select text, or put the caret in a block, to extract it", out),
            }
        }
        "daily.schedule-today" | "daily.push-day" => {
            commands::note_recent(model, command);
            push(model, Action::Schedule { note, base, head: h, push: command == "daily.push-day" });
        }
        "daily.resume-block" => {
            commands::note_recent(model, command);
            push(model, Action::ResumeBlock { synced: Some(note) });
        }
        "daily.new-block" => {
            commands::note_recent(model, command);
            push(model, Action::NewBlock { synced: Some(note) });
        }
        "outline.copy-link" => {
            commands::note_recent(model, command);
            crate::blocks::copy_link(model, note, &base, &path, h, out);
        }
        other => {
            commands::run(model, other, commands::Source::Api, out);
        }
    }
}

// ----- the plugin's settings --------------------------------------------------------

/// Another vault opened: what was under way is dropped, and until the daily
/// settings are the user's, the Daily Notes plugin's are looked for in it.
/// Captures that haven't started yet stay: they were for whichever vault
/// is open (one sent at launch waits for the first). The running one fails.
pub fn vault_opened(model: &mut Model, out: &mut Out) {
    model.daily.queue.retain(|j| j.capture().is_some());
    if let Some(mut job) = model.daily.running.take() {
        capture::give_up(&mut job, "Another vault opened meanwhile.");
        finish(model, job);
    }
    model.daily.reading_plugin = !model.settings.daily_saved;
    if model.daily.reading_plugin {
        read_plugin_settings(model, 0, out);
    }
}

fn read_plugin_settings(model: &mut Model, n: usize, out: &mut Out) {
    let (Some(v), Some(rel)) = (model.vault.as_ref(), PLUGIN_SETTINGS.get(n)) else {
        model.daily.reading_plugin = false;
        return;
    };
    let generation = v.generation;
    out.fs(FsOp::Read { path: v.abs(rel) }, move |o| Reply::Daily(DailyReply(Kind::Plugin { generation, n, out: o })));
}

fn plugin_settings(model: &mut Model, generation: u64, n: usize, answer: FsOutput, out: &mut Out) {
    if model.vault.as_ref().is_none_or(|v| v.generation != generation) {
        return;
    }
    if model.settings.daily_saved {
        model.daily.reading_plugin = false;
        return;
    }
    match answer {
        FsOutput::Read(file) => {
            model.daily.reading_plugin = false;
            let mut next = (*model.settings).clone();
            if next.take_daily_plugin(&file.text) {
                settings::set(model, next, out);
            }
        }
        _ => read_plugin_settings(model, n + 1, out),
    }
}

// ----- running jobs -----------------------------------------------------------------

pub fn reply(model: &mut Model, reply: DailyReply, out: &mut Out) {
    let (job, what, answer) = match reply.0 {
        Kind::Plugin { generation, n, out: answer } => return plugin_settings(model, generation, n, answer, out),
        Kind::Job { job, what, answer } => (job, what, answer),
    };
    let Some(mut j) = model.daily.running.take() else { return };
    if j.id != job {
        model.daily.running = Some(j);
        return;
    }
    j.in_flight = j.in_flight.saturating_sub(1);
    took(model, &mut j, what, answer, out);
    model.daily.running = Some(j);
}

/// An answer becomes a fact of the job.
fn took(model: &mut Model, job: &mut Job, what: What, answer: Answer, out: &mut Out) {
    let rel = |model: &Model, path: &str| model.vault.as_ref().and_then(|v| v.rel(path));
    match (what, answer) {
        (What::Clock, Answer::Time(TimeOutput::Now(t))) => {
            model.now = Some(t);
            job.clock = Moment::local(&t);
        }
        (What::Clock, _) => {
            job.clock = model.now.as_ref().and_then(Moment::local);
            job.failed = job.clock.is_none();
        }
        (What::Template, Answer::Fs(FsOutput::Read(file))) => job.template = Some(file.text),
        // No template there: an empty note.
        (What::Template, _) => job.template = Some(String::new()),
        (What::Probe(p), Answer::Fs(FsOutput::Stat(_))) => {
            job.present.insert(p);
        }
        (What::Probe(p), _) => {
            job.absent.insert(p);
        }
        (What::MakeFolder(dir), Answer::Fs(FsOutput::Created { path, stamp })) => match rel(model, &path) {
            Some(made) if made == dir => {
                if let Some(v) = model.vault.as_mut() {
                    v.insert(&made, true, stamp.id);
                }
                job.present.insert(dir);
            }
            _ => fail(model, job, &format!("Couldn’t create the folder “{dir}”: a file has its name"), out),
        },
        (What::MakeNote(p), Answer::Fs(FsOutput::Created { path, stamp })) => {
            if let Some(made) = rel(model, &path) {
                if let Some(v) = model.vault.as_mut() {
                    v.insert(&made, false, stamp.id);
                }
                job.present.insert(made);
            }
            // Another name was free: the note was there after all.
            job.present.insert(p);
            vault::rescan(model, out);
        }
        (What::Block, Answer::Fs(FsOutput::Created { path, stamp })) => match rel(model, &path) {
            Some(made) => {
                if let Some(v) = model.vault.as_mut() {
                    v.insert(&made, false, stamp.id);
                }
                job.block = Some(made);
                vault::rescan(model, out);
            }
            None => job.failed = true,
        },
        (What::MakeFolder(p) | What::MakeNote(p), Answer::Fs(answer)) => {
            fail(model, job, &format!("Couldn’t create “{}”: {}", stem(file_name(&p)), why(answer)), out)
        }
        (What::Block, Answer::Fs(answer)) => fail(model, job, &format!("Couldn’t create the block: {}", why(answer)), out),
        (What::Time(p), Answer::Fs(FsOutput::Stat(stamp))) => {
            job.times.insert(p, stamp.mtime_ns);
        }
        (What::Time(p), _) => {
            job.times.insert(p, i128::MIN);
        }
        (What::Copy(n), Answer::Fs(answer)) => capture::copied(model, job, n, answer, out),
        (What::ReadTarget, Answer::Fs(answer)) => capture::read(job, answer),
        (What::WriteTarget, Answer::Fs(answer)) => capture::wrote(job, answer),
        (_, Answer::Time(_)) => job.failed = true,
    }
}

fn why(answer: FsOutput) -> String {
    match answer {
        FsOutput::Failed(why) => why,
        FsOutput::NotFound => "no such folder".into(),
        FsOutput::Exists => "a file with that name already exists".into(),
        other => format!("{other:?}"),
    }
}

/// The job fails: a notice says why (a capture's answer does instead).
fn fail(model: &mut Model, job: &mut Job, message: &str, out: &mut Out) {
    job.failed = true;
    if job.capture().is_some() {
        capture::give_up(job, message);
    } else {
        notices::show(model, message, out);
    }
}

/// Runs the jobs (after every update): the one under way once its answers
/// are in, then the next.
/// Without a vault, captures wait while one is on its way (the settings
/// are being read, a vault scanned) and fail otherwise; the rest is dropped.
pub fn pump(model: &mut Model, out: &mut Out) {
    if model.quitting || model.vault.is_none() {
        let coming = !model.quitting && (!model.ready || model.opening.is_some() || model.pending_vault.is_some());
        let why = if model.quitting { capture::QUITTING } else { capture::NO_VAULT };
        let jobs: Vec<Job> = model.daily.running.take().into_iter().chain(std::mem::take(&mut model.daily.queue)).collect();
        for mut job in jobs {
            if coming && job.capture().is_some() && job.clock.is_none() {
                model.daily.queue.push_back(job);
            } else {
                capture::give_up(&mut job, why);
                finish(model, job);
            }
        }
        return;
    }
    if model.daily.reading_plugin {
        return;
    }
    loop {
        if model.daily.running.as_ref().is_some_and(|j| j.in_flight > 0) {
            return;
        }
        let Some(mut job) = model.daily.running.take().or_else(|| model.daily.queue.pop_front()) else { return };
        job.cap.saving = false;
        let waiting = match advance(model, &mut job, out) {
            Ok(()) | Err(Halt::Done) => false,
            // Waiting for answers, for the note it opened to show, or for a
            // note it changed to be saved.
            Err(Halt::Wait) => {
                job.in_flight > 0 || job.opened.as_deref().is_some_and(|p| windows::opening(model, p)) || job.cap.saving
            }
        };
        if waiting {
            model.daily.running = Some(job);
            return;
        }
        finish(model, job);
    }
}

/// A job is over: a capture's answer is kept for its request.
fn finish(model: &mut Model, job: Job) {
    if let Some(result) = capture::result(job) {
        capture::keep(model, result);
    }
}

fn fs(model: &Model, job: &mut Job, op: impl FnOnce(&vault::Vault) -> FsOp, what: What, out: &mut Out) -> Step<()> {
    let Some(v) = model.vault.as_ref() else { return Err(Halt::Done) };
    job.in_flight += 1;
    let id = job.id;
    out.fs(op(v), move |o| Reply::Daily(DailyReply(Kind::Job { job: id, what, answer: Answer::Fs(o) })));
    Err(Halt::Wait)
}

fn index(model: &Model) -> Step<Arc<VaultIndex>> {
    model.vault.as_ref().map(|v| v.index.clone()).ok_or(Halt::Done)
}

/// Today and now.
fn clock(job: &mut Job, out: &mut Out) -> Step<Moment> {
    if let Some(m) = job.clock {
        return Ok(m);
    }
    job.in_flight += 1;
    let id = job.id;
    out.time(TimeOp::Now, move |o| Reply::Daily(DailyReply(Kind::Job { job: id, what: What::Clock, answer: Answer::Time(o) })));
    Err(Halt::Wait)
}

/// The template's text (empty without one).
fn template(model: &Model, job: &mut Job, cfg: &Config, out: &mut Out) -> Step<String> {
    if let Some(t) = &job.template {
        return Ok(t.clone());
    }
    match paths::to_rel("", &cfg.template).filter(|t| !t.is_empty()) {
        Some(t) => fs(model, job, |v| FsOp::Read { path: v.abs(&t) }, What::Template, out).map(|_| String::new()),
        None => {
            job.template = Some(String::new());
            Ok(String::new())
        }
    }
}

/// The folder `dir` and those it is in, made where missing.
fn folders(model: &Model, job: &mut Job, dir: &str, out: &mut Out) -> Step<()> {
    let index = index(model)?;
    let mut chain = Vec::new();
    let mut d = dir;
    while !d.is_empty() {
        chain.push(d.to_string());
        d = parent(d);
    }
    for d in chain.into_iter().rev() {
        if index.has_folder(&d) || job.present.contains(&d) {
            continue;
        }
        if !job.absent.contains(&d) {
            return fs(model, job, |v| FsOp::Stat { path: v.abs(&d) }, What::Probe(d.clone()), out);
        }
        let base = file_name(&d).to_string();
        return fs(model, job, |v| FsOp::CreateFolder { dir: v.abs(parent(&d)), base }, What::MakeFolder(d.clone()), out);
    }
    Ok(())
}

/// The day's note, made from the template where it isn't there.
fn ensure_day(model: &Model, job: &mut Job, cfg: &Config, day: LocalDate, now: Moment, out: &mut Out) -> Step<String> {
    let path = cfg.path_for(day);
    if index(model)?.has_file(&path) || job.present.contains(&path) {
        return Ok(path);
    }
    // Made since the last scan?
    if !job.absent.contains(&path) {
        return fs(model, job, |v| FsOp::Stat { path: v.abs(&path) }, What::Probe(path.clone()), out).map(|_| String::new());
    }
    let text = render(&template(model, job, cfg, out)?, cfg, day, now);
    folders(model, job, parent(&path), out)?;
    let (dir, base) = (parent(&path).to_string(), stem(file_name(&path)).to_string());
    let op = |v: &vault::Vault| FsOp::Create { dir: v.abs(&dir), base, ext: paths::NOTE_EXT.into(), text };
    fs(model, job, op, What::MakeNote(path.clone()), out).map(|_| String::new())
}

/// A new block in `dir` named `base` (else `base 1`, `base 2`…) with `text`.
fn new_block_named(model: &Model, job: &mut Job, dir: &str, base: &str, text: &str, out: &mut Out) -> Step<String> {
    if let Some(b) = &job.block {
        return Ok(b.clone());
    }
    folders(model, job, dir, out)?;
    let op = |v: &vault::Vault| FsOp::Create { dir: v.abs(dir), base: base.into(), ext: paths::NOTE_EXT.into(), text: text.into() };
    fs(model, job, op, What::Block, out).map(|_| String::new())
}

/// Of `paths`, the one changed last (ties: the first).
fn latest(model: &Model, job: &mut Job, paths: &[String], out: &mut Out) -> Step<Option<String>> {
    let missing: Vec<String> = paths.iter().filter(|p| !job.times.contains_key(*p)).cloned().collect();
    if !missing.is_empty() {
        for p in missing {
            if job.asked.insert(p.clone()) {
                let _ = fs(model, job, |v| FsOp::Stat { path: v.abs(&p) }, What::Time(p.clone()), out);
            }
        }
        return Err(Halt::Wait);
    }
    let mut best: Option<(&String, i128)> = None;
    for p in paths {
        let t = job.times.get(p).copied().unwrap_or(i128::MIN);
        if best.is_none_or(|(_, b)| t > b) {
            best = Some((p, t));
        }
    }
    Ok(best.map(|(p, _)| p.clone()))
}

/// What to open for a day: its note, else the note of it changed last.
fn target(model: &Model, job: &mut Job, day: &Day, out: &mut Out) -> Step<Option<String>> {
    match &day.note {
        Some(n) => Ok(Some(n.clone())),
        None => latest(model, job, &day.others, out),
    }
}

/// Opens `path` in the active window (once), with the caret at `caret`;
/// `editing`: not in Reading view.
fn open(model: &mut Model, job: &mut Job, path: &str, caret: Option<u32>, editing: bool, out: &mut Out) {
    if job.opened.is_some() {
        return;
    }
    job.opened = Some(path.to_string());
    job.was_shown = windows::showing(model, path).is_some();
    let w = windows::ensure_window(model);
    if editing && let Some(win) = windows::get_mut(model, w) {
        win.reading = false;
    }
    windows::open(model, w, path, OpenHow { caret, ..OpenHow::default() }, out);
}

/// The window showing `path` now, and its note (waiting while it is read).
fn shown(model: &Model, path: &str) -> Step<(WindowId, NoteId)> {
    match windows::showing(model, path) {
        Some(x) => Ok(x),
        None if windows::opening(model, path) => Err(Halt::Wait),
        None => Err(Halt::Done),
    }
}

/// Runs the job from the top, as far as what it knows goes.
fn advance(model: &mut Model, job: &mut Job, out: &mut Out) -> Step<()> {
    if job.failed {
        return Err(Halt::Done);
    }
    let now = clock(job, out)?;
    let today = now.date;
    let year = today.year();
    let cfg = Config::new(&model.settings);
    match job.action.clone() {
        Action::Today => open_day(model, job, &cfg, today, now, out),
        Action::Day(day) => open_day(model, job, &cfg, day, now, out),
        Action::Step(d) => {
            let from = windows::active_path(model).and_then(|p| cfg.day_of(&p, year)).unwrap_or(today);
            let days = days(&cfg, &*index(model)?, year);
            let day = if d < 0 { days.iter().rev().find(|e| e.day < from) } else { days.iter().find(|e| e.day > from) };
            let path = match day {
                Some(day) => target(model, job, day, out)?,
                None => None,
            };
            match path {
                Some(p) => open(model, job, &p, None, false, out),
                None => notices::show(model, if d < 0 { "No earlier daily note" } else { "No later daily note" }, out),
            }
            Ok(())
        }
        Action::Pick => {
            let days = days(&cfg, &*index(model)?, year);
            let (rows, selected) = pick_rows(&days, today);
            switcher::show(model, SwitcherKind::Days, rows, selected);
            Ok(())
        }
        Action::Picked(day) => {
            let days = days(&cfg, &*index(model)?, year);
            match days.iter().find(|e| e.day == day).filter(|e| e.note.is_none()) {
                // A day without its note: its latest block.
                Some(e) => {
                    if let Some(p) = latest(model, job, &e.others, out)? {
                        open(model, job, &p, None, false, out);
                    }
                    Ok(())
                }
                None => open_day(model, job, &cfg, day, now, out),
            }
        }
        Action::NewBlock { synced } => today_page(model, job, &cfg, now, synced, true, out),
        Action::ResumeBlock { synced } => today_page(model, job, &cfg, now, synced, false, out),
        Action::Extract { note, path, base, cut, prefix, name, text } => {
            let folder = parent(&path).to_string();
            if let Some(day) = cfg.day_of(&path, year).filter(|d| cfg.day_folder(*d).as_deref() == Some(folder.as_str())) {
                ensure_day(model, job, &cfg, day, now, out)?;
            }
            let page = new_block_named(model, job, &folder, &name, &text, out)?;
            let link = attachments::link_text(&*index(model)?, &page);
            let edited = format!("{}{prefix}{link}{}", &base[..cut.start], &base[cut.end..]);
            let caret = (utf16_len(&base[..cut.start]) + utf16_len(&prefix) + utf16_len(&link)) as u32;
            if notes::edit_from(model, note, &base, edited, Some(caret), out) {
                notices::show(model, &format!("Extracted to {link}"), out);
            } else {
                notices::show(model, &format!("The note changed meanwhile: the text was copied to {link}, not moved"), out);
            }
            Ok(())
        }
        Action::Schedule { note, base, head, push } => {
            let head = head.min(base.len());
            let start = base[..head].rfind('\n').map(|i| i + 1).unwrap_or(0);
            let end = base[head..].find('\n').map(|i| head + i).unwrap_or(base.len());
            let Some(line) = schedule_line(&base[start..end], today, push) else { return Ok(()) };
            let caret = (utf16_len(&base[..start]) + utf16_len(&line)) as u32;
            let text = format!("{}{line}{}", &base[..start], &base[end..]);
            if !notes::edit_from(model, note, &base, text, Some(caret), out) {
                out.platform(PlatformOp::Beep);
            }
            Ok(())
        }
        Action::Capture { action, .. } => capture::advance(model, job, &cfg, now, &action, out),
    }
}

fn open_day(model: &mut Model, job: &mut Job, cfg: &Config, day: LocalDate, now: Moment, out: &mut Out) -> Step<()> {
    let path = ensure_day(model, job, cfg, day, now, out)?;
    open(model, job, &path, None, false, out);
    Ok(())
}

/// New Block (`new`) and Resume Last Block: today's page in editing, the
/// caret in a new item at its end, or at the end of its last block (in a
/// new item when it has none).
fn today_page(model: &mut Model, job: &mut Job, cfg: &Config, now: Moment, synced: Option<NoteId>, new: bool, out: &mut Out) -> Step<()> {
    let path = ensure_day(model, job, cfg, now.date, now, out)?;
    open(model, job, &path, None, true, out);
    let (w, note) = shown(model, &path)?;
    if let Some(win) = windows::get_mut(model, w) {
        win.reading = false;
    }
    if job.was_shown && synced.is_none() {
        // Its editor may be ahead of the core: it runs this again with its text.
        let n = model.ids.serial();
        let id = if new { "daily.new-block" } else { "daily.resume-block" };
        model.run_request = Some((id.to_string(), n));
        return Ok(());
    }
    let Some(text) = notes::find(model, note).map(|n| n.text.clone()) else { return Ok(()) };
    let kept = text.trim_end();
    let has_block = !kept.is_empty() && !kept.rsplit('\n').next().is_some_and(|l| l.trim() == "-" || is_fence(l, kept));
    if new || !has_block {
        let (edited, caret) = outline::append(&text, &[NEW_ITEM.to_string()]);
        notes::edit(model, note, edited, Some(caret as u32), out);
    } else {
        notes::edit(model, note, (*text).clone(), Some(utf16_len(kept) as u32), out);
    }
    Ok(())
}

/// Whether `last`, the last line of `text`, closes its frontmatter.
fn is_fence(last: &str, text: &str) -> bool {
    last.trim() == "---" && text.starts_with("---") && text.matches("\n---").count() == 1
}

/// What Extract to Page takes from a note.
#[derive(Debug, PartialEq, Eq)]
struct Extraction {
    /// Bytes of the note replaced by `prefix` and the page's link.
    cut: std::ops::Range<usize>,
    prefix: String,
    name: String,
    text: String,
}

/// The selection (bytes `from..to` of `text`), or with none the caret's
/// block and what is under it: the page's name (its first line), its text
/// and where the link goes. `None` with nothing to take.
fn extraction(text: &str, from: usize, to: usize) -> Option<Extraction> {
    if from < to {
        let selected = &text[from..to];
        let trimmed = selected.trim();
        if trimmed.is_empty() {
            return None;
        }
        let lead = selected.len() - selected.trim_start().len();
        let tail = selected.len() - selected.trim_end().len();
        let lines: Vec<&str> = trimmed.lines().collect();
        let (name, first) = page_name(strip_marker(lines[0]));
        let mut body = dedent(&lines[1..]);
        if let Some(f) = first {
            body.insert(0, f);
        }
        return Some(Extraction { cut: from + lead..to - tail, prefix: String::new(), name, text: page_text(&body, &[]) });
    }
    let doc = konijn_markdown::parse(text);
    let units: Vec<u16> = text.encode_utf16().collect();
    let o = outline::Outline::new(&doc, &units);
    let at = utf16_len(&text[..from]);
    let line = doc.lines.iter().position(|l| l.range.end >= at).unwrap_or(doc.lines.len() - 1);
    let i = o.at_or_above(line)?;
    let it = &o.items[i];
    let first = &doc.lines[it.line];
    let m = first.list.as_ref()?;
    let start = outline::byte_of(text, first.range.start);
    let end = outline::byte_of(text, doc.lines[it.end - 1].range.end);
    let prefix_end = outline::byte_of(text, m.prefix.end);
    let content = &text[prefix_end..outline::byte_of(text, first.range.end)];
    let (tags, content) = split_tags(content);
    let (name, full) = page_name(&content);
    let line_text = |l: usize| &text[outline::byte_of(text, doc.lines[l].range.start)..outline::byte_of(text, doc.lines[l].range.end)];
    // The page: the block's first line when the name doesn't keep all of
    // it and its continuation lines, then what is under it, at the top.
    let mut para: Vec<String> = full.into_iter().collect();
    para.extend((it.line + 1..it.content_end).map(|l| line_text(l).trim().to_string()).filter(|l| !l.is_empty()));
    let mut lines: Vec<String> = Vec::new();
    if let Some((head, more)) = para.split_first() {
        lines.push(format!("- {head}"));
        lines.extend(more.iter().map(|c| format!("  {c}")));
    }
    let rest: Vec<&str> = (it.content_end..it.end).map(line_text).collect();
    lines.extend(dedent(&rest));
    Some(Extraction { cut: start..end, prefix: text[start..prefix_end].to_string(), name, text: page_text(&lines, &tags) })
}

/// A list line without its indent and marker (and task box).
fn strip_marker(line: &str) -> &str {
    let t = line.trim_start();
    let t = t.strip_prefix(['-', '*', '+']).map(str::trim_start).unwrap_or(t);
    let t = t.strip_prefix("[ ] ").or_else(|| t.strip_prefix("[x] ")).or_else(|| t.strip_prefix("[X] ")).unwrap_or(t);
    t.trim()
}

/// `lines` with the indentation they share removed (tabs and spaces).
fn dedent(lines: &[&str]) -> Vec<String> {
    let ws = |l: &str| l.len() - l.trim_start_matches([' ', '\t']).len();
    let common = lines.iter().filter(|l| !l.trim().is_empty()).map(|l| ws(l)).min().unwrap_or(0);
    let mut out: Vec<String> = lines.iter().map(|l| if l.trim().is_empty() { String::new() } else { l[common.min(ws(l))..].to_string() }).collect();
    while out.last().is_some_and(|l| l.is_empty()) {
        out.pop();
    }
    out
}

/// `#tags` of a block's first line, and the line without them.
fn split_tags(content: &str) -> (Vec<String>, String) {
    let mut tags = Vec::new();
    let mut kept = Vec::new();
    for w in content.split(' ') {
        match w.strip_prefix('#') {
            Some(t) if !t.is_empty() && !t.starts_with('#') && t.chars().all(|c| c.is_alphanumeric() || matches!(c, '/' | '_' | '-')) => tags.push(t.to_string()),
            _ => kept.push(w),
        }
    }
    (tags, kept.join(" ").trim().to_string())
}

/// A page's name from a block's first line, and the line itself when the
/// name doesn't keep all of it (a long or decorated line: it opens the page).
fn page_name(line: &str) -> (String, Option<String>) {
    let line = line.trim();
    let no_id = match line.rsplit_once(" ^") {
        Some((head, id)) if !id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-') => head.trim_end(),
        _ => line,
    };
    let plain: String = no_id.replace("[[", "").replace("]]", "").chars().filter(|c| !matches!(c, '*' | '_' | '`' | '=' | '~')).collect();
    let words: Vec<&str> = plain.split_whitespace().collect();
    let mut name = String::new();
    for w in &words {
        if name.chars().count() + w.chars().count() + 1 > 80 {
            break;
        }
        if !name.is_empty() {
            name.push(' ');
        }
        name.push_str(w);
    }
    if name.is_empty() {
        name = words.first().map(|w| w.chars().take(80).collect()).unwrap_or_default();
    }
    let name = capture::block_name(Some(&name));
    let whole = name == capture::block_name(Some(&plain)) && no_id == plain.trim();
    (name, (!whole && !line.is_empty()).then(|| line.to_string()))
}

/// A new page's text: tags as its property, then `lines`.
fn page_text(lines: &[String], tags: &[String]) -> String {
    let mut out = String::new();
    if !tags.is_empty() {
        out.push_str("---\ntags:\n");
        for t in tags {
            out.push_str(&format!("  - {t}\n"));
        }
        out.push_str("---\n");
    }
    for l in lines {
        out.push_str(l);
        out.push('\n');
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::index::tests::entries;

    fn day(s: &str) -> LocalDate {
        dates::day_from_str(s).unwrap()
    }

    fn cfg(folder: &str, format: &str, template: &str) -> Config {
        let s = Settings { daily_folder: folder.into(), daily_format: format.into(), daily_template: template.into(), ..Settings::default() };
        Config::new(&s)
    }

    #[test]
    fn paths_and_days_like_the_plugin() {
        let c = Config::new(&Settings::default());
        assert_eq!(c, cfg("daily", "YYYY-MM-DD/YYYY-MM-DD", "templates/Daily Note Template.md"));
        assert_eq!(c.path_for(day("2026-11-13")), "daily/2026-11-13/2026-11-13.md");
        assert_eq!(c.day_folder(day("2026-11-13")).as_deref(), Some("daily/2026-11-13"));
        assert_eq!(c.day_of("daily/2026-11-13/2026-11-13.md", 2000), Some(day("2026-11-13")));
        // A block belongs to its folder's day, also in folders inside it.
        assert_eq!(c.day_of("daily/2026-11-13/Untitled.md", 2000), Some(day("2026-11-13")));
        assert_eq!(c.day_of("daily/2026-11-13/sub/deep.md", 2000), Some(day("2026-11-13")));
        assert_eq!(c.day_of("daily/Untitled.md", 2000), None, "not in a day's folder");
        assert_eq!(c.day_of("other/2026-11-13/2026-11-13.md", 2000), None, "not in the folder");
        assert_eq!(c.day_of("daily/2026-11-13/2026-11-13.MD", 2000), None, "the plugin's .md");
        assert_eq!(c.day_of("daily/2026-13-13/x.md", 2000), None);
        // Slashes around the folder don't count; an empty pattern is the default.
        let c = cfg(" /journal/ ", "YYYY-MM-DD", "");
        assert_eq!(c.folder, "journal");
        assert_eq!(c.path_for(day("2026-01-05")), "journal/2026-01-05.md");
        assert_eq!(c.day_folder(day("2026-01-05")), None, "one file a day: no blocks");
        assert_eq!(c.day_of("journal/2026-01-05.md", 2000), Some(day("2026-01-05")));
        assert_eq!(c.day_of("journal/2026-01-05/x.md", 2000), None);
        assert_eq!(cfg("", "  ", "").format, settings::DAILY_FORMAT);
        // At the vault's root, with a pattern of folders.
        let c = cfg("/", "YYYY/MM/YYYY-MM-DD", "");
        assert_eq!(c.path_for(day("2026-11-13")), "2026/11/2026-11-13.md");
        assert_eq!(c.day_of("2026/11/Untitled.md", 2000), Some(day("2026-11-01")), "the folders name a month: its first");
        assert_eq!(c.day_of("Welcome.md", 2000), None);
        // A pattern without a year: this year.
        let c = cfg("d", "MM-DD", "");
        assert_eq!(c.day_of("d/11-13.md", 2031), Some(day("2031-11-13")));
    }

    #[test]
    fn days_group_notes_oldest_first() {
        let c = Config::new(&Settings::default());
        let index = VaultIndex::build(&entries(&[
            "daily/2026-11-13/2026-11-13.md",
            "daily/2026-11-13/b.md",
            "daily/2026-11-13/A.md",
            "daily/2020-01-01/2020-01-01.md",
            "daily/2099-12-31/Some block.md",
            "daily/notes.md",
            "Welcome.md",
        ]));
        let d = days(&c, &index, 2026);
        assert_eq!(d.iter().map(|d| d.day.to_string()).collect::<Vec<_>>(), ["2020-01-01", "2026-11-13", "2099-12-31"]);
        assert_eq!(d[1].note.as_deref(), Some("daily/2026-11-13/2026-11-13.md"));
        assert_eq!(d[1].others, ["daily/2026-11-13/A.md", "daily/2026-11-13/b.md"]);
        assert_eq!(d[2].note, None);
        assert_eq!(describe(&d[0]), "");
        assert_eq!(describe(&d[1]), "2 notes");
        assert_eq!(describe(&d[2]), "1 note");
    }

    #[test]
    fn blocks_are_in_the_order_they_were_made_then_by_name() {
        let c = Config::new(&Settings::default());
        let made = |rel: &str, birth: Option<i128>| ScanEntry {
            rel: rel.into(),
            folder: false,
            id: FileId { dev: 1, ino: rel.len() as u64 },
            birth_ns: birth,
        };
        let index = VaultIndex::build(&[
            made("daily/2026-11-13/2026-11-13.md", Some(1)),
            made("daily/2026-11-13/Untitled.md", Some(30)),
            made("daily/2026-11-13/Untitled 1.md", Some(20)),
            made("daily/2026-11-13/b.md", Some(20)),
            made("daily/2026-11-13/Untitled 2.md", None),
            made("daily/2026-11-13/a.md", None),
            made("daily/2026-11-13/older.md", Some(-5)),
        ]);
        let b = blocks(&c, &index, day("2026-11-13"));
        let names: Vec<&str> = b.iter().map(|p| file_name(p)).collect();
        // Made first, first; the same moment by name; not known yet: last.
        assert_eq!(names, ["older.md", "b.md", "Untitled 1.md", "Untitled.md", "a.md", "Untitled 2.md"]);
    }

    #[test]
    fn blocks_without_creation_times_are_in_name_order_numbers_by_value() {
        let c = Config::new(&Settings::default());
        let index = VaultIndex::build(&entries(&[
            "daily/2026-11-13/Untitled 10.md",
            "daily/2026-11-13/Untitled 2.md",
            "daily/2026-11-13/2026-11-13.md",
            "daily/2026-11-13/untitled 1.md",
            "daily/2026-11-13/Untitled.md",
            "daily/2026-11-13/a call.md",
            "daily/2026-11-13/sub/deeper.md",
            "daily/2026-11-13/image.png",
        ]));
        let b = blocks(&c, &index, day("2026-11-13"));
        let names: Vec<&str> = b.iter().map(|p| file_name(p)).collect();
        assert_eq!(names, ["a call.md", "Untitled.md", "untitled 1.md", "Untitled 2.md", "Untitled 10.md"]);
        assert!(blocks(&cfg("daily", "YYYY-MM-DD", ""), &index, day("2026-11-13")).is_empty());
        assert_eq!(natural("x 007", "x 7"), Ordering::Greater, "same value: the shorter first");
        assert_eq!(natural("Ä", "ä"), Ordering::Equal);
    }

    #[test]
    fn templates_fill_their_placeholders() {
        let c = Config::new(&Settings::default());
        let now = Moment { date: day("2026-11-23"), hour: 9, minute: 5, second: 0 };
        let t = "# {{title}}\n{{date:dddd}} {{date}} {{time:YYYY}}\n";
        assert_eq!(render(t, &c, day("2001-02-03"), now), "# 2001-02-03\nSaturday 2001-02-03 2026\n");
        assert_eq!(render("{{time}} {{time: HH.mm }} {{date: D MMMM }} {{date:[W]W}}", &c, day("2001-02-03"), now), "09:05 09.05 3 February W5");
        // Not placeholders: left as they are.
        assert_eq!(render("{{date:}} {{date:a}b}} {{name}} {{{date}}}", &c, day("2001-02-03"), now), "{{date:}} {{date:a}b}} {{name}} {2001-02-03}");
        // {{date:…}} is filled before {{title}}, as the plugin did.
        assert_eq!(render("{{date:[{{title]}}", &c, day("2001-02-03"), now), "{{title");
        let single = cfg("j", "[Day] DD.MM", "");
        assert_eq!(render("{{title}}", &single, day("2001-02-03"), now), "Day 03.02");
        assert_eq!(render("", &c, day("2001-02-03"), now), "");
    }

    #[test]
    fn scheduling_follows_the_tasks_plugin() {
        let today = day("2026-11-23");
        let s = |line: &str, push: bool| schedule_line(line, today, push);
        // A new ⏳ goes before 📅, and the block id stays last.
        assert_eq!(s("- [ ] Buy milk 📅 2026-12-01 ^abc", false).as_deref(), Some("- [ ] Buy milk ⏳ 2026-11-23 📅 2026-12-01 ^abc"));
        assert_eq!(s("- [ ] Call ^k3x9qa", false).as_deref(), Some("- [ ] Call ⏳ 2026-11-23 ^k3x9qa"));
        // In the Tasks field order: after 🔁 and ⏫, before ✅.
        assert_eq!(s("- [x] Pay ⏫ 🔁 every month ✅ 2026-11-01", false).as_deref(), Some("- [x] Pay ⏫ 🔁 every month ⏳ 2026-11-23 ✅ 2026-11-01"));
        // An existing ⏳ is replaced (⌛ too), 📅 is left alone.
        assert_eq!(s("  * [/] going ⏳ 2026-01-31", false).as_deref(), Some("  * [/] going ⏳ 2026-11-23"));
        assert_eq!(s("- [ ] x ⌛ 2026-01-31 📅 2026-02-01", false).as_deref(), Some("- [ ] x ⌛ 2026-11-23 📅 2026-02-01"));
        // Push One Day: a day after the ⏳, else tomorrow.
        assert_eq!(s("  * [/] going ⏳ 2026-01-31", true).as_deref(), Some("  * [/] going ⏳ 2026-02-01"));
        assert_eq!(s("- [ ] x ⏳ 2026-12-31", true).as_deref(), Some("- [ ] x ⏳ 2027-01-01"));
        assert_eq!(s("- [ ] Buy milk 📅 2026-12-01", true).as_deref(), Some("- [ ] Buy milk ⏳ 2026-11-24 📅 2026-12-01"));
        // A line that isn't a task becomes one.
        assert_eq!(s("plain line", false).as_deref(), Some("- [ ] plain line ⏳ 2026-11-23"));
        assert_eq!(s("\t* bullet", false).as_deref(), Some("\t* [ ] bullet ⏳ 2026-11-23"));
        assert_eq!(s("1. first", false).as_deref(), Some("1. [ ] first ⏳ 2026-11-23"));
        assert_eq!(s("[x] done", false).as_deref(), Some("- [x] done ⏳ 2026-11-23"));
        assert_eq!(s("-dash", false).as_deref(), Some("- [ ] -dash ⏳ 2026-11-23"));
        assert_eq!(s("- ", false).as_deref(), Some("- [ ] ⏳ 2026-11-23"), "a bare marker, as the plugin did");
        assert_eq!(s("> - [ ] quoted", false).as_deref(), Some("> - [ ] quoted ⏳ 2026-11-23"));
        // A blank line stays as it is.
        assert_eq!(s("   ", false), None);
        assert_eq!(s("", true), None);
    }

    #[test]
    fn the_picker_lists_days_newest_first_with_today_selected() {
        let today = day("2026-11-23");
        let d = |s: &str, note: bool, others: usize| Day {
            day: day(s),
            note: note.then(|| format!("daily/{s}/{s}.md")),
            others: (0..others).map(|i| format!("daily/{s}/{i}.md")).collect(),
        };
        let (rows, selected) = pick_rows(&[d("2020-01-01", true, 0), d("2026-11-23", true, 3), d("2099-12-31", false, 1)], today);
        let shown: Vec<(&str, Option<&str>)> = rows.iter().map(|r| (r.title.as_str(), r.detail.as_deref())).collect();
        assert_eq!(
            shown,
            [("Thursday, 31 December 2099", Some("1 note")), ("Monday, 23 November 2026", Some("Today")), ("Wednesday, 1 January 2020", None)]
        );
        assert_eq!(rows[2].id, "2020-01-01");
        assert_eq!(selected, 1);
        // Today without notes goes first.
        let (rows, selected) = pick_rows(&[d("2099-12-31", true, 2)], today);
        assert_eq!(rows[0].title, "Monday, 23 November 2026");
        assert_eq!(rows[0].detail.as_deref(), Some("Today, new"));
        assert_eq!(rows[1].detail.as_deref(), Some("2 notes"));
        assert_eq!(selected, 0);
    }

    #[test]
    fn utf16_offsets_become_byte_offsets() {
        let t = "a😀é\nb";
        assert_eq!(byte_at(t, 0), 0);
        assert_eq!(byte_at(t, 1), 1);
        assert_eq!(byte_at(t, 2), 1, "inside the emoji: its start");
        assert_eq!(byte_at(t, 3), 5);
        assert_eq!(byte_at(t, 4), 7);
        assert_eq!(byte_at(t, 99), t.len());
    }
}
