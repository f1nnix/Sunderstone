//! Task lines in the format of the Obsidian Tasks plugin (emoji format).
//! Swift `Tasks.swift`.
//!
//! ```text
//! - [ ] Call the bank #finance ⏫ 🔁 every month ⏳ 2026-11-14 📅 2026-11-20 ^k3x9qa
//!       └─ description ─────┘ └─ trailing fields (any order) ──────────────┘ └ block id
//! ```
//!
//! As in the plugin, fields are only recognised at the **end** of the line:
//! the parser strips them from the right one by one, together with tags
//! that sit between them, and stops at the first token that is neither. A
//! block id (`^id`) must be the very last token. Tags in front of the first
//! field stay part of the description.
//!
//! [`TaskLine`] edits a single line in place: changing a date replaces just
//! that value, new fields are inserted in the plugin's canonical order, and
//! everything else on the line (indent, quote markers, unknown text) is
//! kept as is.
//!
//! All ranges in this module are UTF-16 offsets into the **line** that was
//! parsed (add the line's start to get document offsets).

use std::ops::Range;

use crate::date::{LocalDate, Weekday};
use crate::model::InlineKind;
use crate::unicode::*;

/// A trailing field. The order is the plugin's canonical order, used when a
/// new field is inserted.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Field {
    /// `🆔 id`
    Id,
    /// `⛔ id1, id2`
    DependsOn,
    /// `🔺 ⏫ 🔼 🔽 ⏬`
    Priority,
    /// `🔁 every week`
    Recurrence,
    /// `🏁 delete` / `🏁 keep`
    OnCompletion,
    /// `➕ YYYY-MM-DD`
    Created,
    /// `🛫 YYYY-MM-DD`
    Start,
    /// `⏳ YYYY-MM-DD` (also `⌛`)
    Scheduled,
    /// `📅 YYYY-MM-DD` (also `📆`, `🗓`)
    Due,
    /// `❌ YYYY-MM-DD`
    Cancelled,
    /// `✅ YYYY-MM-DD`
    Done,
}

impl Field {
    /// Every field in canonical order.
    pub const ALL: [Field; 11] = [
        Field::Id,
        Field::DependsOn,
        Field::Priority,
        Field::Recurrence,
        Field::OnCompletion,
        Field::Created,
        Field::Start,
        Field::Scheduled,
        Field::Due,
        Field::Cancelled,
        Field::Done,
    ];
}

/// Date-valued fields.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum DateField {
    Created,
    Start,
    Scheduled,
    Due,
    Cancelled,
    Done,
}

impl DateField {
    /// Every date field.
    pub const ALL: [DateField; 6] =
        [DateField::Created, DateField::Start, DateField::Scheduled, DateField::Due, DateField::Cancelled, DateField::Done];

    /// The corresponding `Field`.
    pub fn field(self) -> Field {
        match self {
            DateField::Created => Field::Created,
            DateField::Start => Field::Start,
            DateField::Scheduled => Field::Scheduled,
            DateField::Due => Field::Due,
            DateField::Cancelled => Field::Cancelled,
            DateField::Done => Field::Done,
        }
    }

    /// The emoji written for a new field.
    pub fn emoji(self) -> &'static str {
        match self {
            DateField::Created => "➕",
            DateField::Start => "🛫",
            DateField::Scheduled => "⏳",
            DateField::Due => "📅",
            DateField::Cancelled => "❌",
            DateField::Done => "✅",
        }
    }
}

/// Task priority, lowest to highest (`None` is the default, between low and
/// medium).
#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Priority {
    /// `⏬`
    Lowest,
    /// `🔽`
    Low,
    /// No priority emoji.
    #[default]
    None,
    /// `🔼`
    Medium,
    /// `⏫`
    High,
    /// `🔺`
    Highest,
}

impl Priority {
    /// Every priority, lowest first.
    pub const ALL: [Priority; 6] =
        [Priority::Lowest, Priority::Low, Priority::None, Priority::Medium, Priority::High, Priority::Highest];

    /// The emoji written for this priority (`None` for `Priority::None`).
    pub fn emoji(self) -> Option<&'static str> {
        match self {
            Priority::Lowest => Some("⏬"),
            Priority::Low => Some("🔽"),
            Priority::None => None,
            Priority::Medium => Some("🔼"),
            Priority::High => Some("⏫"),
            Priority::Highest => Some("🔺"),
        }
    }

    fn from_emoji(c: u32) -> Priority {
        match c {
            0x23EC => Priority::Lowest,  // ⏬
            0x1F53D => Priority::Low,    // 🔽
            0x1F53C => Priority::Medium, // 🔼
            0x23EB => Priority::High,    // ⏫
            0x1F53A => Priority::Highest, // 🔺
            _ => Priority::None,
        }
    }
}

/// What the character in the box means (the plugin's default statuses).
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum Status {
    /// `[ ]`
    Todo,
    /// `[/]`
    InProgress,
    /// `[x]` or `[X]`
    Done,
    /// `[-]`
    Cancelled,
    /// Any other character: treated as open.
    Other(char),
}

impl Status {
    /// The meaning of the character in the box.
    pub fn from_char(c: char) -> Status {
        match c {
            ' ' => Status::Todo,
            '/' => Status::InProgress,
            'x' | 'X' => Status::Done,
            '-' => Status::Cancelled,
            _ => Status::Other(c),
        }
    }

    /// Still to do (not done and not cancelled).
    pub fn is_open(self) -> bool {
        !matches!(self, Status::Done | Status::Cancelled)
    }
}

/// A field found at the end of the line.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct FieldSpan {
    /// Which field.
    pub field: Field,
    /// The emoji and its value, without surrounding spaces (UTF-16 range in
    /// the line).
    pub range: Range<usize>,
    /// Just the value (empty for priorities).
    pub value: Range<usize>,
}

/// A parsed task line. All ranges are UTF-16 ranges into the line.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Task {
    /// The character in the box (a single Unicode scalar).
    pub status: char,
    /// Where `status` is in the line (one or two UTF-16 units).
    pub status_range: Range<usize>,
    /// Text after the box, up to the trailing fields (trimmed).
    pub description: Range<usize>,
    /// Trailing fields in line order.
    pub fields: Vec<FieldSpan>,
    /// `^id` including the caret.
    pub block_range: Option<Range<usize>>,
    /// The block id without the caret.
    pub block_id: Option<String>,
    /// `➕` date (`None` when absent or not a valid date).
    pub created: Option<LocalDate>,
    /// `🛫` date.
    pub start: Option<LocalDate>,
    /// `⏳` date.
    pub scheduled: Option<LocalDate>,
    /// `📅` date.
    pub due: Option<LocalDate>,
    /// `❌` date.
    pub cancelled: Option<LocalDate>,
    /// `✅` date.
    pub done: Option<LocalDate>,
    /// The priority emoji, `Priority::None` without one.
    pub priority: Priority,
    /// The `🔁` rule as written (`every month`).
    pub recurrence: Option<String>,
    /// The `🏁` action, lowercased (`delete`, `keep`).
    pub on_completion: Option<String>,
    /// The `🆔` id.
    pub id: Option<String>,
    /// The `⛔` ids.
    pub depends_on: Vec<String>,
}

impl Task {
    fn new(status: char, status_range: Range<usize>, description: Range<usize>) -> Self {
        Task {
            status,
            status_range,
            description,
            fields: Vec::new(),
            block_range: None,
            block_id: None,
            created: None,
            start: None,
            scheduled: None,
            due: None,
            cancelled: None,
            done: None,
            priority: Priority::None,
            recurrence: None,
            on_completion: None,
            id: None,
            depends_on: Vec::new(),
        }
    }

    /// What `status` means.
    pub fn status_kind(&self) -> Status {
        Status::from_char(self.status)
    }

    /// Not done and not cancelled.
    pub fn is_open(&self) -> bool {
        self.status_kind().is_open()
    }

    /// The day the task is planned for: its scheduled date, otherwise its
    /// due date.
    pub fn day(&self) -> Option<LocalDate> {
        self.scheduled.or(self.due)
    }

    /// The value of a date field.
    pub fn date(&self, field: DateField) -> Option<LocalDate> {
        match field {
            DateField::Created => self.created,
            DateField::Start => self.start,
            DateField::Scheduled => self.scheduled,
            DateField::Due => self.due,
            DateField::Cancelled => self.cancelled,
            DateField::Done => self.done,
        }
    }

    /// The first field of this kind.
    pub fn span(&self, field: Field) -> Option<&FieldSpan> {
        self.fields.iter().find(|f| f.field == field)
    }

    /// Has any date or a recurrence: a task in the plugin's sense, which
    /// gets a done date when it is checked off.
    pub fn has_tasks_fields(&self) -> bool {
        self.fields.iter().any(|f| !matches!(f.field, Field::Id | Field::DependsOn | Field::OnCompletion))
    }
}

/// Result of [`TaskLine::complete`].
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Completion {
    /// The completed line, or `None` if it should be removed (`🏁 delete`).
    pub line: Option<String>,
    /// The next occurrence, to insert above.
    pub next: Option<String>,
}

// ----- parsing ----------------------------------------------------------------

/// Parse a task line (`- [ ] …`, `1. [x] …`, also inside `>` quotes).
/// Ranges in the result are UTF-16 offsets into `line`.
pub fn parse_task(line: &str) -> Option<Task> {
    parse_task_utf16(&utf16(line))
}

/// [`parse_task`] on UTF-16 code units.
pub fn parse_task_utf16(u: &[u16]) -> Option<Task> {
    let (status_range, status, body) = line_prefix(u)?;
    let mut task = Task::new(status, status_range, body..body);
    let n = u.len();
    // Items stripped from the right: (start, is tag).
    let mut items: Vec<(usize, bool)> = Vec::new();
    let mut end = n;
    let mut first = true;
    'strip: loop {
        end = trim_end(u, body, end);
        if end == body {
            break;
        }
        if first {
            first = false;
            if let Some((whole, id_start)) = block_id_match(u, body, end) {
                task.block_id = Some(string(u, id_start, whole.end));
                end = whole.start;
                task.block_range = Some(whole);
                continue;
            }
        }
        for field in FIELD_ORDER {
            let Some((whole, value)) = field_match(field, u, body, end) else { continue };
            let text = string(u, value.start, value.end);
            match field {
                Field::Due => task.due = LocalDate::parse(&text),
                Field::Scheduled => task.scheduled = LocalDate::parse(&text),
                Field::Start => task.start = LocalDate::parse(&text),
                Field::Created => task.created = LocalDate::parse(&text),
                Field::Done => task.done = LocalDate::parse(&text),
                Field::Cancelled => task.cancelled = LocalDate::parse(&text),
                Field::Recurrence => {
                    let r = trim(u, value.start, value.end);
                    task.recurrence = Some(string(u, r.start, r.end));
                }
                Field::OnCompletion => task.on_completion = Some(text.to_lowercase()),
                Field::DependsOn => task.depends_on = split_trimmed(u, &value, COMMA),
                Field::Id => task.id = Some(text),
                Field::Priority => task.priority = Priority::from_emoji(scalar_at(u, whole.start, n).0),
            }
            items.push((whole.start, false));
            end = whole.start;
            task.fields.push(FieldSpan { field, range: whole, value });
            continue 'strip;
        }
        if let Some(tag) = trailing_tag(u, body, end) {
            items.push((tag, true));
            end = tag;
            continue;
        }
        break;
    }
    // Tags in front of the first field stay in the description.
    items.sort_by_key(|x| x.0);
    let desc_end = items
        .iter()
        .find(|x| !x.1)
        .map(|x| x.0)
        .or(task.block_range.as_ref().map(|r| r.start))
        .unwrap_or(n);
    let trimmed = trim_end(u, body, desc_end.max(body));
    task.description = body..trimmed.max(body);
    task.fields.sort_by_key(|f| f.range.start);
    Some(task)
}

/// The order in which field patterns are tried at the end of the line.
const FIELD_ORDER: [Field; 11] = [
    Field::Due,
    Field::Scheduled,
    Field::Start,
    Field::Created,
    Field::Done,
    Field::Cancelled,
    Field::Recurrence,
    Field::OnCompletion,
    Field::DependsOn,
    Field::Id,
    Field::Priority,
];

/// `^[ \t>]*(?:[-*+]|[0-9]+[.)])[ \t]+\[([^\]])\](?:[ \t]+|$)` →
/// (status range, status, end of the match).
fn line_prefix(u: &[u16]) -> Option<(Range<usize>, char, usize)> {
    let n = u.len();
    let mut i = 0;
    while i < n && (is_ws(u[i]) || u[i] == GT) {
        i += 1;
    }
    if i >= n {
        return None;
    }
    if u[i] == DASH || u[i] == STAR || u[i] == PLUS {
        i += 1;
    } else if is_ascii_digit(u[i]) {
        while i < n && is_ascii_digit(u[i]) {
            i += 1;
        }
        if !(i < n && (u[i] == DOT || u[i] == RPAREN)) {
            return None;
        }
        i += 1;
    } else {
        return None;
    }
    let ws = i;
    while i < n && is_ws(u[i]) {
        i += 1;
    }
    if !(i > ws && i < n && u[i] == LBRACKET) {
        return None;
    }
    i += 1;
    if i >= n {
        return None;
    }
    let (c, len) = scalar_at(u, i, n);
    if c == RBRACKET as u32 {
        return None;
    }
    let status_range = i..i + len;
    i += len;
    if !(i < n && u[i] == RBRACKET) {
        return None;
    }
    i += 1;
    if i < n {
        if !is_ws(u[i]) {
            return None;
        }
        while i < n && is_ws(u[i]) {
            i += 1;
        }
    }
    Some((status_range, to_char(c), i))
}

/// `(?:^|\s)(\^([A-Za-z0-9-]+))$` in `u[s..e]` → (`^id` range, id start).
fn block_id_match(u: &[u16], s: usize, e: usize) -> Option<(Range<usize>, usize)> {
    let mut k = e;
    while k > s && (is_ascii_alnum(u[k - 1]) || u[k - 1] == DASH) {
        k -= 1;
    }
    if !(k < e && k > s && u[k - 1] == CARET) {
        return None;
    }
    let caret = k - 1;
    if !(caret == s || is_whitespace(scalar_before(u, caret, s).0)) {
        return None;
    }
    Some((caret..e, k))
}

/// `(?:^|\s)(#[^\s!@#$%^&*(),.?":{}|<>]+)$` in `u[s..e]` → start of the tag.
fn trailing_tag(u: &[u16], s: usize, e: usize) -> Option<usize> {
    let mut k = e;
    while k > s {
        let (c, l) = scalar_before(u, k, s);
        if !is_tag_char(c) {
            break;
        }
        k -= l;
    }
    if !(k < e && k > s && u[k - 1] == HASH) {
        return None;
    }
    let hash = k - 1;
    if !(hash == s || is_whitespace(scalar_before(u, hash, s).0)) {
        return None;
    }
    Some(hash)
}

/// `[^\s!@#$%^&*(),.?":{}|<>]`
fn is_tag_char(c: u32) -> bool {
    if is_whitespace(c) {
        return false;
    }
    !matches!(
        c,
        0x21 | 0x40 | 0x23 | 0x24 | 0x25 | 0x5E | 0x26 | 0x2A | 0x28 | 0x29 | 0x2C | 0x2E | 0x3F | 0x22 | 0x3A | 0x7B
            | 0x7D | 0x7C | 0x3C | 0x3E
    )
}

/// Matches the pattern of `field` at the end of `u[s..e]` (`s < e`) →
/// (whole match, value). The patterns, all anchored at the end:
///
/// ```text
/// dates         [emoji]\x{FE0F}? *(\d{4}-\d{2}-\d{2})$
/// recurrence    🔁\x{FE0F}? *([a-zA-Z0-9, !]*[a-zA-Z0-9!])$
/// on completion 🏁\x{FE0F}? *([a-zA-Z]+)$
/// depends on    ⛔\x{FE0F}? *([a-zA-Z0-9_-]+(?: *, *[a-zA-Z0-9_-]+)*)$
/// id            🆔\x{FE0F}? *([a-zA-Z0-9_-]+)$
/// priority      [🔺⏫🔼🔽⏬]\x{FE0F}?()$
/// ```
///
/// `\d` is any Unicode decimal digit, as in the `regex` crate.
fn field_match(field: Field, u: &[u16], s: usize, e: usize) -> Option<(Range<usize>, Range<usize>)> {
    if e <= s {
        return None;
    }
    match field {
        Field::Due => date_field(u, s, e, &[0x1F4C5, 0x1F4C6, 0x1F5D3]), // 📅 📆 🗓
        Field::Scheduled => date_field(u, s, e, &[0x23F3, 0x231B]),      // ⏳ ⌛
        Field::Start => date_field(u, s, e, &[0x1F6EB]),                 // 🛫
        Field::Created => date_field(u, s, e, &[0x2795]),                // ➕
        Field::Done => date_field(u, s, e, &[0x2705]),                   // ✅
        Field::Cancelled => date_field(u, s, e, &[0x274C]),              // ❌
        Field::Recurrence => {
            // The run of class characters reaching the end holds both ` *`
            // and the value.
            let mut r = e;
            while r > s && is_recurrence_char(u[r - 1]) {
                r -= 1;
            }
            let last = u[e - 1];
            if !(r < e && (is_ascii_alnum(last) || last == BANG)) {
                return None;
            }
            let start = emoji_before(u, s, r, &[0x1F501])?; // 🔁
            let mut vs = r;
            while vs < e && u[vs] == SPACE {
                vs += 1;
            }
            Some((start..e, vs..e))
        }
        Field::OnCompletion => {
            let mut vs = e;
            while vs > s && is_ascii_alpha(u[vs - 1]) {
                vs -= 1;
            }
            if vs >= e {
                return None;
            }
            let mut k = vs;
            while k > s && u[k - 1] == SPACE {
                k -= 1;
            }
            let start = emoji_before(u, s, k, &[0x1F3C1])?; // 🏁
            Some((start..e, vs..e))
        }
        Field::DependsOn => {
            let mut r = e;
            while r > s && (is_id_char(u[r - 1]) || u[r - 1] == SPACE || u[r - 1] == COMMA) {
                r -= 1;
            }
            if r >= e {
                return None;
            }
            let start = emoji_before(u, s, r, &[0x26D4])?; // ⛔
            let mut vs = r;
            while vs < e && u[vs] == SPACE {
                vs += 1;
            }
            // id( *, *id)*
            let mut k = vs;
            let id = |k: &mut usize| -> bool {
                let a = *k;
                while *k < e && is_id_char(u[*k]) {
                    *k += 1;
                }
                *k > a
            };
            if !id(&mut k) {
                return None;
            }
            while k < e {
                while k < e && u[k] == SPACE {
                    k += 1;
                }
                if !(k < e && u[k] == COMMA) {
                    return None;
                }
                k += 1;
                while k < e && u[k] == SPACE {
                    k += 1;
                }
                if !id(&mut k) {
                    return None;
                }
            }
            Some((start..e, vs..e))
        }
        Field::Id => {
            let mut vs = e;
            while vs > s && is_id_char(u[vs - 1]) {
                vs -= 1;
            }
            if vs >= e {
                return None;
            }
            let mut k = vs;
            while k > s && u[k - 1] == SPACE {
                k -= 1;
            }
            let start = emoji_before(u, s, k, &[0x1F194])?; // 🆔
            Some((start..e, vs..e))
        }
        Field::Priority => {
            let mut k = e;
            if u[k - 1] == VS16 {
                k -= 1;
            }
            if k <= s {
                return None;
            }
            let (c, l) = scalar_before(u, k, s);
            if ![0x1F53A, 0x23EB, 0x1F53C, 0x1F53D, 0x23EC].contains(&c) {
                return None;
            }
            Some((k - l..e, e..e))
        }
    }
}

/// `[emoji]\x{FE0F}? *(\d{4}-\d{2}-\d{2})$`
fn date_field(u: &[u16], s: usize, e: usize, emojis: &[u32]) -> Option<(Range<usize>, Range<usize>)> {
    // The date, scanned backwards: dd-dd-dddd.
    let mut k = e;
    for digit in [true, true, false, true, true, false, true, true, true, true] {
        if k <= s {
            return None;
        }
        let (c, l) = scalar_before(u, k, s);
        if if digit { !is_decimal_digit(c) } else { c != DASH as u32 } {
            return None;
        }
        k -= l;
    }
    let vs = k;
    while k > s && u[k - 1] == SPACE {
        k -= 1;
    }
    let start = emoji_before(u, s, k, emojis)?;
    Some((start..e, vs..e))
}

/// The start of `emoji\x{FE0F}?` ending at `k`, if one of `emojis` is there.
fn emoji_before(u: &[u16], s: usize, mut k: usize, emojis: &[u32]) -> Option<usize> {
    if k > s && u[k - 1] == VS16 {
        k -= 1;
    }
    if k <= s {
        return None;
    }
    let (c, l) = scalar_before(u, k, s);
    if emojis.contains(&c) { Some(k - l) } else { None }
}

/// `[a-zA-Z0-9, !]`
fn is_recurrence_char(c: u16) -> bool {
    is_ascii_alnum(c) || c == COMMA || c == SPACE || c == BANG
}

/// `[a-zA-Z0-9_-]`
fn is_id_char(c: u16) -> bool {
    is_ascii_alnum(c) || c == UNDERSCORE || c == DASH
}

/// `text.split(sep).map(str::trim)`
fn split_trimmed(u: &[u16], r: &Range<usize>, sep: u16) -> Vec<String> {
    let mut out = Vec::new();
    let mut a = r.start;
    for k in r.start..=r.end {
        if k == r.end || u[k] == sep {
            let t = trim(u, a, k);
            out.push(string(u, t.start, t.end));
            a = k + 1;
        }
    }
    out
}

// ----- plain text and tags ------------------------------------------------------

/// A description as plain text, the way Live Preview shows it: Markdown
/// marks dropped (`**`, `[[…|`, `](url)`…), links by their text, comments
/// and block ids removed, whitespace collapsed.
pub fn plain_text(description: &str) -> String {
    let mut text = utf16("- [ ] ");
    text.extend(description.encode_utf16().map(|c| if c == LF || c == CR { SPACE } else { c }));
    let doc = crate::parse_utf16(&text);
    let Some(line) = doc.lines.first() else { return String::new() };
    let mut hidden: Vec<Range<usize>> = Vec::new();
    for inline in &line.inlines {
        match inline.kind {
            InlineKind::Comment | InlineKind::BlockId => hidden.push(inline.range.clone()),
            _ => hidden.extend(inline.marks.iter().cloned()),
        }
    }
    let out: Vec<u16> =
        line.content.clone().filter(|i| !hidden.iter().any(|h| h.contains(i))).map(|i| text[i]).collect();
    String::from_utf16_lossy(&collapse_whitespace(&out))
}

/// `#tags` in a text, in order (`(?:^|\s)(#[^\s!@#$%^&*(),.?":{}|<>]+)`).
pub fn tags(text: &str) -> Vec<String> {
    let u = utf16(text);
    let n = u.len();
    let mut out = Vec::new();
    let mut i = 0;
    while i < n {
        // A match starts at `i`: `^#…` or `\s#…`.
        let (c, l) = scalar_at(&u, i, n);
        let hash = if i == 0 && u[i] == HASH {
            Some(i)
        } else if is_whitespace(c) && i + l < n && u[i + l] == HASH {
            Some(i + l)
        } else {
            None
        };
        if let Some(hash) = hash {
            let mut k = hash + 1;
            while k < n {
                let (t, tl) = scalar_at(&u, k, n);
                if !is_tag_char(t) {
                    break;
                }
                k += tl;
            }
            if k > hash + 1 {
                out.push(string(&u, hash, k));
                i = k;
                continue;
            }
        }
        i += l;
    }
    out
}

// ----- editing --------------------------------------------------------------------

/// A task line that can be edited field by field.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct TaskLine {
    text: String,
    task: Task,
    units: Vec<u16>,
}

impl TaskLine {
    /// `None` if `line` is not a task line.
    pub fn parse(line: &str) -> Option<TaskLine> {
        let units = utf16(line);
        let task = parse_task_utf16(&units)?;
        Some(TaskLine { text: line.to_string(), task, units })
    }

    /// The current line text.
    pub fn text(&self) -> &str {
        &self.text
    }

    /// The parsed task, kept in step with `text`.
    pub fn task(&self) -> &Task {
        &self.task
    }

    /// The line as a `String`.
    pub fn into_text(self) -> String {
        self.text
    }

    /// The text of the description.
    pub fn description(&self) -> String {
        string(&self.units, self.task.description.start, self.task.description.end)
    }

    /// Replace a UTF-16 range of the line. An edit that would stop the line
    /// from being a task line is ignored (as in Swift).
    fn replace(&mut self, range: Range<usize>, s: &[u16]) {
        if range.start > range.end || range.end > self.units.len() {
            return;
        }
        let mut u = self.units.clone();
        u.splice(range, s.iter().copied());
        let Some(t) = parse_task_utf16(&u) else { return };
        self.text = String::from_utf16_lossy(&u);
        self.units = u;
        self.task = t;
    }

    fn replace_str(&mut self, range: Range<usize>, s: &str) {
        self.replace(range, &utf16(s));
    }

    /// Put `status` in the box.
    pub fn set_status(&mut self, status: char) {
        let mut buf = [0u16; 2];
        let r = self.task.status_range.clone();
        self.replace(r, status.encode_utf16(&mut buf));
    }

    /// Take a new plain-text title (from Reminders, which shows titles
    /// without Markdown) without losing more of the description than
    /// needed: text added before or after the old title keeps the old
    /// Markdown (links, emphasis), and the note's `#tags` are always kept.
    pub fn set_title(&mut self, title: &str) {
        let raw = self.description();
        let raw_units = utf16(&raw);
        let old = utf16(&plain_text(&raw));
        let new = collapse_whitespace(&utf16(title));
        if new == old {
            return;
        }
        let mut next: Vec<u16>;
        if !old.is_empty() && new.starts_with(&old) {
            next = raw_units;
            next.extend_from_slice(&new[old.len()..]);
        } else if !old.is_empty() && new.ends_with(&old) {
            next = new[..new.len() - old.len()].to_vec();
            next.extend_from_slice(&raw_units);
        } else {
            next = new;
        }
        let have = tags(&String::from_utf16_lossy(&next));
        for tag in tags(&raw) {
            if !have.contains(&tag) {
                next.push(SPACE);
                next.extend(tag.encode_utf16());
            }
        }
        self.set_description(&String::from_utf16_lossy(&next));
    }

    /// Replace the description, keeping every field. The new text is put on
    /// one line, and a trailing part that would read as a field stays text.
    pub fn set_description(&mut self, text: &str) {
        // One line, and nothing that would read as a trailing field.
        let u = utf16(text);
        let mut clean: Vec<u16> = Vec::new();
        let mut a = 0;
        for k in 0..=u.len() {
            if k == u.len() || u[k] == LF || u[k] == CR {
                let t = trim(&u, a, k);
                if !t.is_empty() {
                    if !clean.is_empty() {
                        clean.push(SPACE);
                    }
                    clean.extend_from_slice(&u[t]);
                }
                a = k + 1;
            }
        }
        let mut probe = utf16("- [ ] ");
        probe.extend_from_slice(&clean);
        if let Some(t) = parse_task_utf16(&probe) {
            clean = probe[t.description].to_vec();
        }
        let r = self.task.description.clone();
        let len = self.units.len();
        // Keep one space between the description and what follows.
        let after_empty = r.end >= len;
        let pad = !after_empty && !is_whitespace(scalar_at(&self.units, r.end, len).0);
        // `- [ ]` at the very end of the line has no space after the box
        // yet; the Rust code panicked here (the edited line is no longer a
        // task), Swift adds the space.
        let lead = !clean.is_empty() && r.start > 0 && !is_whitespace(scalar_before(&self.units, r.start, 0).0);
        let mut s = Vec::with_capacity(clean.len() + 2);
        if lead {
            s.push(SPACE);
        }
        s.extend_from_slice(&clean);
        if pad {
            s.push(SPACE);
        }
        self.replace(r, &s);
    }

    /// Set or remove a date field.
    pub fn set_date(&mut self, field: DateField, date: Option<LocalDate>) {
        let span = self.task.span(field.field()).cloned();
        match (span, date) {
            (Some(span), Some(d)) => self.replace_str(span.value, &d.to_string()),
            (Some(span), None) => self.remove(span.range),
            (None, Some(d)) => self.insert_field(field.field(), &format!("{} {d}", field.emoji())),
            (None, None) => {}
        }
    }

    /// Set, change or remove (`Priority::None`) the priority emoji.
    pub fn set_priority(&mut self, priority: Priority) {
        let span = self.task.span(Field::Priority).cloned();
        match (span, priority.emoji()) {
            (Some(span), Some(e)) => self.replace_str(span.range, e),
            (Some(span), None) => self.remove(span.range),
            (None, Some(e)) => self.insert_field(Field::Priority, e),
            (None, None) => {}
        }
    }

    /// Set or remove the block id (`^id`, always the last token).
    pub fn set_block_id(&mut self, id: Option<&str>) {
        match (self.task.block_range.clone(), id) {
            (Some(r), Some(id)) => self.replace_str(r, &format!("^{id}")),
            (Some(r), None) => self.remove(r),
            (None, Some(id)) => {
                let len = self.units.len();
                let end = trim_end(&self.units, 0, len);
                let ends_with_space = end > 0 && is_whitespace(scalar_before(&self.units, end, 0).0);
                let sep = if ends_with_space || end == 0 { "" } else { " " };
                self.replace_str(end..len, &format!("{sep}^{id}"));
            }
            (None, None) => {}
        }
    }

    /// The planned day: the scheduled date, otherwise the due date.
    pub fn day(&self) -> Option<LocalDate> {
        self.task.day()
    }

    /// Plan the task for `day`, changing whichever date makes its day (the
    /// scheduled date if present, otherwise the due date; a task with
    /// neither gets a scheduled date). `None` removes both.
    pub fn set_day(&mut self, day: Option<LocalDate>) {
        let Some(d) = day else {
            self.set_date(DateField::Scheduled, None);
            self.set_date(DateField::Due, None);
            return;
        };
        if self.task.scheduled.is_some() || self.task.span(Field::Scheduled).is_some() {
            self.set_date(DateField::Scheduled, Some(d));
        } else if self.task.span(Field::Due).is_some() {
            self.set_date(DateField::Due, Some(d));
        } else {
            self.set_date(DateField::Scheduled, Some(d));
        }
    }

    /// Check the task off or reopen it. A task with Tasks fields gets (or
    /// loses) a done date, as the plugin does.
    pub fn set_done(&mut self, done: bool, on: LocalDate) {
        let fields = self.task.has_tasks_fields();
        if done {
            self.set_status('x');
            if fields {
                self.set_date(DateField::Cancelled, None);
                self.set_date(DateField::Done, Some(on));
            }
        } else {
            self.reopen();
        }
    }

    /// Back to open, without a done or cancelled date.
    pub fn reopen(&mut self) {
        self.set_status(' ');
        self.set_date(DateField::Done, None);
        self.set_date(DateField::Cancelled, None);
    }

    /// Mark the task cancelled (`[-]`); a task with Tasks fields gets a
    /// cancelled date.
    pub fn cancel(&mut self, on: LocalDate) {
        self.set_status('-');
        self.set_date(DateField::Done, None);
        if self.task.has_tasks_fields() {
            self.set_date(DateField::Cancelled, Some(on));
        }
    }

    /// The next occurrence of a recurring task, as a new open line (dates
    /// moved by the rule, no done date, no block id), like the plugin
    /// writes it above the completed one. `None` if the task doesn't recur
    /// or the rule isn't understood.
    pub fn next_occurrence(&self, today: LocalDate) -> Option<String> {
        let rule = Recurrence::parse(self.task.recurrence.as_deref()?)?;
        let t = &self.task;
        let reference = t.due.or(t.scheduled).or(t.start);
        let mut next = self.clone();
        next.set_block_id(None);
        next.set_status(' ');
        next.set_date(DateField::Done, None);
        next.set_date(DateField::Cancelled, None);
        if t.created.is_some() {
            next.set_date(DateField::Created, Some(today));
        }
        if let Some(reference) = reference {
            let base = if rule.when_done { today } else { reference };
            let new_ref = rule.next(base)?;
            let shift = new_ref.days_since(reference);
            for field in [DateField::Start, DateField::Scheduled, DateField::Due] {
                if let Some(d) = t.date(field) {
                    let moved = d.adding_days(shift)?;
                    next.set_date(field, Some(moved));
                }
            }
        }
        Some(next.text)
    }

    /// Complete the task the way the plugin does: check it off with a done
    /// date and, if it recurs, return the next occurrence to insert above
    /// it. With `🏁 delete` the completed line itself goes (`line` is
    /// `None`).
    pub fn complete(&self, on: LocalDate) -> Completion {
        let mut line = self.clone();
        let next = line.next_occurrence(on);
        line.set_done(true, on);
        let delete = line.task.on_completion.as_deref() == Some("delete") && line.task.recurrence.is_some();
        Completion { line: if delete { None } else { Some(line.text) }, next }
    }

    fn remove(&mut self, range: Range<usize>) {
        // Take the whitespace in front of it along, but nothing of the description.
        let start = trim_end(&self.units, 0, range.start).max(self.task.description.end).min(range.start);
        self.replace(start..range.end, &[]);
    }

    /// Insert `token` (emoji + value) where the plugin's order puts it.
    fn insert_field(&mut self, field: Field, token: &str) {
        if let Some(after) = self.task.fields.iter().find(|f| f.field > field) {
            // Before the first field that comes later in the canonical order.
            let at = after.range.start;
            self.replace_str(at..at, &format!("{token} "));
            return;
        }
        let len = self.units.len();
        let at = self.task.fields.iter().map(|f| f.range.end).max().unwrap_or(self.task.description.end);
        let before = at == 0 || is_whitespace(scalar_before(&self.units, at, 0).0);
        let sep = if before { "" } else { " " };
        let after = at >= len || is_whitespace(scalar_at(&self.units, at, len).0);
        self.replace_str(at..at, &format!("{sep}{token}{}", if after { "" } else { " " }));
    }
}

// ----- recurrence -------------------------------------------------------------------

/// A recurrence rule such as `every 2 weeks`, `every weekday`,
/// `every monday, thursday`, `every month on the 15th`, optionally followed
/// by `when done`.
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub struct Recurrence {
    /// The interval.
    pub kind: RecurrenceKind,
    /// `when done`: the next occurrence counts from the completion day.
    pub when_done: bool,
}

/// The interval of a [`Recurrence`].
#[derive(Clone, Debug, PartialEq, Eq, Hash)]
pub enum RecurrenceKind {
    /// Every N days.
    Days(u32),
    /// Every N weeks.
    Weeks(u32),
    /// Every N months (clamped to the month's end).
    Months(u32),
    /// Every N months on a fixed day of the month (clamped to the month's
    /// end).
    MonthDay(u32, u32),
    /// Every N years.
    Years(u32),
    /// The next of these weekdays.
    Weekdays(Vec<Weekday>),
}

impl Recurrence {
    /// Parse a rule; `None` if it isn't understood.
    pub fn parse(rule: &str) -> Option<Recurrence> {
        let lower = rule.trim().to_lowercase();
        let (mut rest, when_done) = match lower.strip_suffix("when done") {
            Some(r) => (r.trim().to_string(), true),
            None => (lower.clone(), false),
        };
        rest = rest.strip_prefix("every")?.trim().to_string();
        let mut n: u32 = 1;
        if let Some(space) = rest.find(' ') {
            let (num, tail) = (&rest[..space], &rest[space + 1..]);
            if let Ok(v) = num.parse::<u32>() {
                n = v;
                rest = tail.trim().to_string();
            } else if num == "other" {
                n = 2;
                rest = tail.trim().to_string();
            }
        }
        if n == 0 {
            return None;
        }
        let (unit, on) = match rest.find(" on ") {
            Some(p) => (rest[..p].trim(), Some(rest[p + 4..].trim())),
            None => (rest.as_str(), None),
        };
        let kind = match (unit, on) {
            ("day" | "days", None) => RecurrenceKind::Days(n),
            ("week" | "weeks", None) => RecurrenceKind::Weeks(n),
            ("week" | "weeks", Some(days)) => RecurrenceKind::Weekdays(weekday_list(days)?),
            ("month" | "months", None) => RecurrenceKind::Months(n),
            ("month" | "months", Some(day)) => {
                let mut d = day;
                while let Some(x) = d.strip_prefix("the") {
                    d = x;
                }
                let d = d.trim();
                let digits = &d[..d.bytes().take_while(u8::is_ascii_digit).count()];
                let v = digits.parse::<u32>().ok()?;
                if !(1..=31).contains(&v) {
                    return None;
                }
                RecurrenceKind::MonthDay(n, v)
            }
            ("year" | "years", None) => RecurrenceKind::Years(n),
            ("weekday", None) if n == 1 => RecurrenceKind::Weekdays(vec![
                Weekday::Monday,
                Weekday::Tuesday,
                Weekday::Wednesday,
                Weekday::Thursday,
                Weekday::Friday,
            ]),
            (days, None) if n == 1 => RecurrenceKind::Weekdays(weekday_list(days)?),
            _ => return None,
        };
        Some(Recurrence { kind, when_done })
    }

    /// The first occurrence after `from`.
    pub fn next(&self, from: LocalDate) -> Option<LocalDate> {
        match &self.kind {
            RecurrenceKind::Days(n) => from.adding_days(*n as i64),
            RecurrenceKind::Weeks(n) => from.adding_days(*n as i64 * 7),
            RecurrenceKind::Months(n) => from.adding_months(*n as i64),
            RecurrenceKind::MonthDay(n, day) => {
                let month = from.with_day_clamped(1);
                let mut candidate = month.with_day_clamped(*day as i64);
                if candidate <= from {
                    candidate = month.adding_months(*n as i64)?.with_day_clamped(*day as i64);
                }
                Some(candidate)
            }
            RecurrenceKind::Years(n) => from.adding_months(*n as i64 * 12),
            RecurrenceKind::Weekdays(days) => {
                for i in 1..=7 {
                    let d = from.adding_days(i)?;
                    if days.contains(&d.weekday()) {
                        return Some(d);
                    }
                }
                None
            }
        }
    }
}

fn weekday(word: &str) -> Option<Weekday> {
    Some(match word.trim().trim_end_matches('s') {
        "monday" | "mon" => Weekday::Monday,
        "tuesday" | "tue" | "tues" => Weekday::Tuesday,
        "wednesday" | "wed" => Weekday::Wednesday,
        "thursday" | "thu" | "thurs" => Weekday::Thursday,
        "friday" | "fri" => Weekday::Friday,
        "saturday" | "sat" => Weekday::Saturday,
        "sunday" | "sun" => Weekday::Sunday,
        _ => return None,
    })
}

fn weekday_list(s: &str) -> Option<Vec<Weekday>> {
    let mut days = Vec::new();
    for word in s.split([',', ' ']) {
        let w = word.trim();
        if w.is_empty() || w == "and" {
            continue;
        }
        days.push(weekday(word)?);
    }
    if days.is_empty() { None } else { Some(days) }
}
