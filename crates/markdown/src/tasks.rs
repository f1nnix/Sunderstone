//! Task lines in the format of the Obsidian Tasks plugin (emoji format).
//!
//! ```text
//! - [ ] Call the bank #finance ⏫ 🔁 every month ⏳ 2026-11-14 📅 2026-11-20 ^k3x9qa
//!       └─ description ─────┘ └─ trailing fields (any order) ──────────────┘ └ block id
//! ```
//!
//! As in the plugin, fields are only recognised at the **end** of the line:
//! the parser strips them from the right one by one, together with tags that
//! sit between them, and stops at the first token that is neither. A block id
//! (`^id`) must be the very last token. Tags in front of the first field stay
//! part of the description.
//!
//! [`TaskLine`] edits a single line in place: changing a date replaces just
//! that value, new fields are inserted in the plugin's canonical order, and
//! everything else on the line (indent, quote markers, unknown text) is kept
//! byte for byte.

use std::ops::Range;
use std::sync::OnceLock;

use chrono::{Datelike, Months, NaiveDate, Weekday};
use regex::Regex;

/// A trailing field. The order is the plugin's canonical order, used when a
/// new field is inserted.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash, PartialOrd, Ord)]
pub enum Field {
    Id,
    DependsOn,
    Priority,
    Recurrence,
    OnCompletion,
    Created,
    Start,
    Scheduled,
    Due,
    Cancelled,
    Done,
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

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Hash, Default)]
pub enum Priority {
    Lowest,
    Low,
    #[default]
    None,
    Medium,
    High,
    Highest,
}

impl Priority {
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

    fn from_emoji(c: char) -> Priority {
        match c {
            '⏬' => Priority::Lowest,
            '🔽' => Priority::Low,
            '🔼' => Priority::Medium,
            '⏫' => Priority::High,
            '🔺' => Priority::Highest,
            _ => Priority::None,
        }
    }
}

/// What the character in the box means (the plugin's default statuses).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Status {
    Todo,
    InProgress,
    Done,
    Cancelled,
    /// Any other character: treated as open.
    Other(char),
}

impl Status {
    pub fn from_char(c: char) -> Status {
        match c {
            ' ' => Status::Todo,
            '/' => Status::InProgress,
            'x' | 'X' => Status::Done,
            '-' => Status::Cancelled,
            c => Status::Other(c),
        }
    }

    /// Still to do (not done and not cancelled).
    pub fn is_open(self) -> bool {
        !matches!(self, Status::Done | Status::Cancelled)
    }
}

/// A field found at the end of the line.
#[derive(Clone, Debug, PartialEq)]
pub struct FieldSpan {
    pub field: Field,
    /// The emoji and its value, without surrounding spaces (byte range in the line).
    pub range: Range<usize>,
    /// Just the value (empty for priorities).
    pub value: Range<usize>,
}

/// A parsed task line. All ranges are byte ranges into the line.
#[derive(Clone, Debug, PartialEq)]
pub struct Task {
    pub status: char,
    pub status_range: Range<usize>,
    /// Text after the box, up to the trailing fields (trimmed).
    pub description: Range<usize>,
    /// Trailing fields in line order.
    pub fields: Vec<FieldSpan>,
    /// `^id` including the caret.
    pub block_range: Option<Range<usize>>,
    pub block_id: Option<String>,
    pub created: Option<NaiveDate>,
    pub start: Option<NaiveDate>,
    pub scheduled: Option<NaiveDate>,
    pub due: Option<NaiveDate>,
    pub cancelled: Option<NaiveDate>,
    pub done: Option<NaiveDate>,
    pub priority: Priority,
    pub recurrence: Option<String>,
    pub on_completion: Option<String>,
    pub id: Option<String>,
    pub depends_on: Vec<String>,
}

impl Task {
    pub fn status(&self) -> Status {
        Status::from_char(self.status)
    }

    pub fn is_open(&self) -> bool {
        self.status().is_open()
    }

    /// The day the task is planned for: its scheduled date, otherwise its
    /// due date.
    pub fn day(&self) -> Option<NaiveDate> {
        self.scheduled.or(self.due)
    }

    pub fn date(&self, field: DateField) -> Option<NaiveDate> {
        match field {
            DateField::Created => self.created,
            DateField::Start => self.start,
            DateField::Scheduled => self.scheduled,
            DateField::Due => self.due,
            DateField::Cancelled => self.cancelled,
            DateField::Done => self.done,
        }
    }

    pub fn span(&self, field: Field) -> Option<&FieldSpan> {
        self.fields.iter().find(|f| f.field == field)
    }

    /// Has any date or a recurrence: a task in the plugin's sense, which gets
    /// a done date when it is checked off.
    pub fn has_tasks_fields(&self) -> bool {
        self.fields.iter().any(|f| !matches!(f.field, Field::Id | Field::DependsOn | Field::OnCompletion))
    }
}

fn line_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"^[ \t>]*(?:[-*+]|[0-9]+[.)])[ \t]+\[([^\]])\](?:[ \t]+|$)").unwrap())
}

fn field_res() -> &'static [(Field, Regex)] {
    static RES: OnceLock<Vec<(Field, Regex)>> = OnceLock::new();
    RES.get_or_init(|| {
        let date = r"\x{FE0F}? *(\d{4}-\d{2}-\d{2})$";
        vec![
            (Field::Due, Regex::new(&format!("[📅📆🗓]{date}")).unwrap()),
            (Field::Scheduled, Regex::new(&format!("[⏳⌛]{date}")).unwrap()),
            (Field::Start, Regex::new(&format!("🛫{date}")).unwrap()),
            (Field::Created, Regex::new(&format!("➕{date}")).unwrap()),
            (Field::Done, Regex::new(&format!("✅{date}")).unwrap()),
            (Field::Cancelled, Regex::new(&format!("❌{date}")).unwrap()),
            (Field::Recurrence, Regex::new(r"🔁\x{FE0F}? *([a-zA-Z0-9, !]*[a-zA-Z0-9!])$").unwrap()),
            (Field::OnCompletion, Regex::new(r"🏁\x{FE0F}? *([a-zA-Z]+)$").unwrap()),
            (Field::DependsOn, Regex::new(r"⛔\x{FE0F}? *([a-zA-Z0-9_-]+(?: *, *[a-zA-Z0-9_-]+)*)$").unwrap()),
            (Field::Id, Regex::new(r"🆔\x{FE0F}? *([a-zA-Z0-9_-]+)$").unwrap()),
            (Field::Priority, Regex::new(r"[🔺⏫🔼🔽⏬]\x{FE0F}?()$").unwrap()),
        ]
    })
}

fn tag_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r#"(?:^|\s)(#[^\s!@#$%^&*(),.?":{}|<>]+)$"#).unwrap())
}

fn block_re() -> &'static Regex {
    static RE: OnceLock<Regex> = OnceLock::new();
    RE.get_or_init(|| Regex::new(r"(?:^|\s)(\^([A-Za-z0-9-]+))$").unwrap())
}

/// Parse a task line (`- [ ] …`, `1. [x] …`, also inside `>` quotes).
pub fn parse_task(line: &str) -> Option<Task> {
    let caps = line_re().captures(line)?;
    let status_m = caps.get(1)?;
    let status = status_m.as_str().chars().next()?;
    let body = caps.get(0)?.end();
    let mut task = Task {
        status,
        status_range: status_m.range(),
        description: body..body,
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
    };

    // Items stripped from the right: (start, is_tag).
    let mut items: Vec<(usize, bool)> = Vec::new();
    let mut end = line.len();
    let mut first = true;
    loop {
        end = body + line[body..end].trim_end().len();
        let s = &line[body..end];
        if s.is_empty() {
            break;
        }
        if std::mem::take(&mut first)
            && let Some(c) = block_re().captures(s)
        {
            let whole = c.get(1).unwrap();
            task.block_range = Some(body + whole.start()..body + whole.end());
            task.block_id = Some(c[2].to_string());
            end = body + whole.start();
            continue;
        }
        let mut matched = false;
        for (field, re) in field_res() {
            let Some(c) = re.captures(s) else { continue };
            let whole = c.get(0).unwrap();
            let value = c.get(1).unwrap();
            let range = body + whole.start()..body + whole.end();
            let value_range = body + value.start()..body + value.end();
            let text = value.as_str();
            let date = || NaiveDate::parse_from_str(text, "%Y-%m-%d").ok();
            match field {
                Field::Due => task.due = date(),
                Field::Scheduled => task.scheduled = date(),
                Field::Start => task.start = date(),
                Field::Created => task.created = date(),
                Field::Done => task.done = date(),
                Field::Cancelled => task.cancelled = date(),
                Field::Recurrence => task.recurrence = Some(text.trim().to_string()),
                Field::OnCompletion => task.on_completion = Some(text.to_lowercase()),
                Field::DependsOn => task.depends_on = text.split(',').map(|s| s.trim().to_string()).collect(),
                Field::Id => task.id = Some(text.to_string()),
                Field::Priority => task.priority = Priority::from_emoji(whole.as_str().chars().next().unwrap_or(' ')),
            }
            task.fields.push(FieldSpan { field: *field, range, value: value_range });
            items.push((body + whole.start(), false));
            end = body + whole.start();
            matched = true;
            break;
        }
        if matched {
            continue;
        }
        if let Some(c) = tag_re().captures(s) {
            let tag = c.get(1).unwrap();
            items.push((body + tag.start(), true));
            end = body + tag.start();
            continue;
        }
        break;
    }
    // Tags in front of the first field stay in the description.
    items.sort_by_key(|i| i.0);
    let desc_end = match items.iter().find(|(_, is_tag)| !is_tag) {
        Some(&(first_field, _)) => first_field,
        None => task.block_range.as_ref().map_or(line.len(), |r| r.start),
    };
    let _ = end;
    let desc_end = body + line[body..desc_end].trim_end().len();
    task.description = body..desc_end.max(body);
    task.fields.sort_by_key(|f| f.range.start);
    Some(task)
}

/// A description as plain text, the way Live Preview shows it: Markdown
/// marks dropped (`**`, `[[…|`, `](url)`…), links by their text, comments
/// and block ids removed, whitespace collapsed.
pub fn plain_text(description: &str) -> String {
    const PREFIX: &str = "- [ ] ";
    let one_line = description.replace(['\n', '\r'], " ");
    let text = format!("{PREFIX}{one_line}");
    let doc = crate::parse(&text);
    let Some(line) = doc.lines.first() else { return one_line.trim().to_string() };
    let mut hidden: Vec<Range<usize>> = Vec::new();
    for inline in &line.inlines {
        match inline.kind {
            crate::InlineKind::Comment | crate::InlineKind::BlockId => hidden.push(inline.range.clone()),
            _ => hidden.extend(inline.marks.iter().cloned()),
        }
    }
    let mut out = String::new();
    for (i, ch) in text.char_indices().filter(|(i, _)| line.content.contains(i)) {
        if !hidden.iter().any(|r| r.contains(&i)) {
            out.push(ch);
        }
    }
    out.split_whitespace().collect::<Vec<_>>().join(" ")
}

/// `#tags` in a text, in order.
pub fn tags(text: &str) -> Vec<String> {
    static RE: OnceLock<Regex> = OnceLock::new();
    let re = RE.get_or_init(|| Regex::new(r#"(?:^|\s)(#[^\s!@#$%^&*(),.?":{}|<>]+)"#).unwrap());
    re.captures_iter(text).map(|c| c[1].to_string()).collect()
}

/// A task line that can be edited field by field.
#[derive(Clone, Debug, PartialEq)]
pub struct TaskLine {
    text: String,
    task: Task,
}

impl TaskLine {
    pub fn parse(line: &str) -> Option<TaskLine> {
        Some(TaskLine { task: parse_task(line)?, text: line.to_string() })
    }

    pub fn text(&self) -> &str {
        &self.text
    }

    pub fn into_text(self) -> String {
        self.text
    }

    pub fn task(&self) -> &Task {
        &self.task
    }

    pub fn description(&self) -> &str {
        &self.text[self.task.description.clone()]
    }

    fn replace(&mut self, range: Range<usize>, with: &str) {
        self.text.replace_range(range, with);
        self.task = parse_task(&self.text).expect("an edited task line stays a task line");
    }

    pub fn set_status(&mut self, status: char) {
        let r = self.task.status_range.clone();
        self.replace(r, &status.to_string());
    }

    /// Take a new plain-text title (from Reminders, which shows titles
    /// without Markdown) without losing more of the description than needed:
    /// text added before or after the old title keeps the old Markdown
    /// (links, emphasis), and the note's `#tags` are always kept.
    pub fn set_title(&mut self, title: &str) {
        let raw = self.description().to_string();
        let old = plain_text(&raw);
        let title = title.split_whitespace().collect::<Vec<_>>().join(" ");
        if title == old {
            return;
        }
        let mut next = if !old.is_empty() && title.starts_with(&old) {
            format!("{raw}{}", &title[old.len()..])
        } else if !old.is_empty() && title.ends_with(&old) {
            format!("{}{raw}", &title[..title.len() - old.len()])
        } else {
            title.clone()
        };
        let have = tags(&next);
        for tag in tags(&raw) {
            if !have.contains(&tag) {
                next.push(' ');
                next.push_str(&tag);
            }
        }
        self.set_description(&next);
    }

    pub fn set_description(&mut self, text: &str) {
        // One line, and nothing that would read as a trailing field.
        let mut clean: String = text.split(['\n', '\r']).map(str::trim).filter(|s| !s.is_empty()).collect::<Vec<_>>().join(" ");
        if let Some(t) = parse_task(&format!("- [ ] {clean}")) {
            clean = format!("- [ ] {clean}")[t.description.clone()].to_string();
        }
        let r = self.task.description.clone();
        // Keep one space between the description and what follows.
        let after = &self.text[r.end..];
        let pad = if !after.is_empty() && !after.starts_with(char::is_whitespace) { " " } else { "" };
        self.replace(r, &format!("{clean}{pad}"));
    }

    /// Set or remove a date field.
    pub fn set_date(&mut self, field: DateField, date: Option<NaiveDate>) {
        match (self.task.span(field.field()).cloned(), date) {
            (Some(span), Some(d)) => self.replace(span.value, &d.format("%Y-%m-%d").to_string()),
            (Some(span), None) => self.remove(span.range),
            (None, Some(d)) => self.insert_field(field.field(), &format!("{} {}", field.emoji(), d.format("%Y-%m-%d"))),
            (None, None) => {}
        }
    }

    pub fn set_priority(&mut self, priority: Priority) {
        let span = self.task.span(Field::Priority).cloned();
        match (span, priority.emoji()) {
            (Some(span), Some(e)) => self.replace(span.range, e),
            (Some(span), None) => self.remove(span.range),
            (None, Some(e)) => self.insert_field(Field::Priority, e),
            (None, None) => {}
        }
    }

    /// Set or remove the block id (`^id`, always the last token).
    pub fn set_block_id(&mut self, id: Option<&str>) {
        match (self.task.block_range.clone(), id) {
            (Some(r), Some(id)) => self.replace(r, &format!("^{id}")),
            (Some(r), None) => self.remove(r),
            (None, Some(id)) => {
                let end = self.text.trim_end().len();
                let sep = if self.text[..end].ends_with(char::is_whitespace) || end == 0 { "" } else { " " };
                self.replace(end..self.text.len(), &format!("{sep}^{id}"));
            }
            (None, None) => {}
        }
    }

    /// The planned day: the scheduled date, otherwise the due date.
    pub fn day(&self) -> Option<NaiveDate> {
        self.task.day()
    }

    /// Plan the task for `day`, changing whichever date makes its day (the
    /// scheduled date if present, otherwise the due date; a task with
    /// neither gets a scheduled date). `None` removes both.
    pub fn set_day(&mut self, day: Option<NaiveDate>) {
        match day {
            Some(d) if self.task.scheduled.is_some() || self.task.span(Field::Scheduled).is_some() => {
                self.set_date(DateField::Scheduled, Some(d))
            }
            Some(d) if self.task.span(Field::Due).is_some() => self.set_date(DateField::Due, Some(d)),
            Some(d) => self.set_date(DateField::Scheduled, Some(d)),
            None => {
                self.set_date(DateField::Scheduled, None);
                self.set_date(DateField::Due, None);
            }
        }
    }

    /// Check the task off or reopen it. A task with Tasks fields gets (or
    /// loses) a done date, as the plugin does.
    pub fn set_done(&mut self, done: bool, on: NaiveDate) {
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

    pub fn cancel(&mut self, on: NaiveDate) {
        self.set_status('-');
        self.set_date(DateField::Done, None);
        if self.task.has_tasks_fields() {
            self.set_date(DateField::Cancelled, Some(on));
        }
    }

    /// The next occurrence of a recurring task, as a new open line (dates
    /// moved by the rule, no done date, no block id), like the plugin
    /// writes it above the completed one. `None` if the task doesn't recur or
    /// the rule isn't understood.
    pub fn next_occurrence(&self, today: NaiveDate) -> Option<String> {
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
            let shift = new_ref - reference;
            for field in [DateField::Start, DateField::Scheduled, DateField::Due] {
                if let Some(d) = t.date(field) {
                    next.set_date(field, Some(d + shift));
                }
            }
        }
        Some(next.text)
    }

    /// Complete the task the way the plugin does: check it off with a done
    /// date and, if it recurs, return the next occurrence to insert above it.
    /// With `🏁 delete` the completed line itself goes (`line` is `None`).
    pub fn complete(mut self, on: NaiveDate) -> Completion {
        let next = self.next_occurrence(on);
        self.set_done(true, on);
        let delete = self.task.on_completion.as_deref() == Some("delete") && self.task.recurrence.is_some();
        Completion { line: (!delete).then_some(self.text), next }
    }

    fn remove(&mut self, range: Range<usize>) {
        // Take the whitespace in front of it along, but nothing of the description.
        let start = self.text[..range.start].trim_end().len().max(self.task.description.end).min(range.start);
        self.replace(start..range.end, "");
    }

    /// Insert `token` (emoji + value) where the plugin's order puts it.
    fn insert_field(&mut self, field: Field, token: &str) {
        let t = &self.task;
        let at = match t.fields.iter().find(|f| f.field > field) {
            Some(after) => {
                // Before the first field that comes later in the canonical order.
                let at = after.range.start;
                self.replace(at..at, &format!("{token} "));
                return;
            }
            None => match t.fields.iter().max_by_key(|f| f.range.end) {
                Some(last) => last.range.end,
                None => t.description.end,
            },
        };
        let sep = if at == 0 || self.text[..at].ends_with(char::is_whitespace) { "" } else { " " };
        let tail = &self.text[at..];
        let after = if tail.is_empty() || tail.starts_with(char::is_whitespace) { "" } else { " " };
        self.replace(at..at, &format!("{sep}{token}{after}"));
    }
}

/// Result of [`TaskLine::complete`].
#[derive(Clone, Debug, PartialEq)]
pub struct Completion {
    /// The completed line, or `None` if it should be removed (`🏁 delete`).
    pub line: Option<String>,
    /// The next occurrence, to insert above.
    pub next: Option<String>,
}

/// A recurrence rule such as `every 2 weeks`, `every weekday`,
/// `every monday, thursday`, `every month on the 15th`, optionally followed
/// by `when done`.
#[derive(Clone, Debug, PartialEq)]
pub struct Recurrence {
    pub kind: RecurrenceKind,
    pub when_done: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum RecurrenceKind {
    Days(u32),
    Weeks(u32),
    Months(u32),
    /// Every N months on a fixed day of the month (clamped to the month's end).
    MonthDay(u32, u32),
    Years(u32),
    /// The next of these weekdays.
    Weekdays(Vec<Weekday>),
}

fn weekday(word: &str) -> Option<Weekday> {
    let w = word.trim().trim_end_matches('s');
    Some(match w {
        "monday" | "mon" => Weekday::Mon,
        "tuesday" | "tue" | "tues" => Weekday::Tue,
        "wednesday" | "wed" => Weekday::Wed,
        "thursday" | "thu" | "thurs" => Weekday::Thu,
        "friday" | "fri" => Weekday::Fri,
        "saturday" | "sat" => Weekday::Sat,
        "sunday" | "sun" => Weekday::Sun,
        _ => return None,
    })
}

impl Recurrence {
    pub fn parse(rule: &str) -> Option<Recurrence> {
        let lower = rule.trim().to_lowercase();
        let (rest, when_done) = match lower.strip_suffix("when done") {
            Some(r) => (r.trim().to_string(), true),
            None => (lower.clone(), false),
        };
        let rest = rest.strip_prefix("every")?.trim();
        let (n, rest) = match rest.split_once(' ') {
            Some((num, tail)) if num.parse::<u32>().is_ok() => (num.parse::<u32>().ok()?, tail.trim()),
            Some(("other", tail)) => (2, tail.trim()),
            _ => (1, rest),
        };
        if n == 0 {
            return None;
        }
        let (unit, on) = match rest.split_once(" on ") {
            Some((u, on)) => (u.trim(), Some(on.trim())),
            None => (rest, None),
        };
        let kind = match (unit, on) {
            ("day" | "days", None) => RecurrenceKind::Days(n),
            ("week" | "weeks", None) => RecurrenceKind::Weeks(n),
            ("week" | "weeks", Some(days)) => RecurrenceKind::Weekdays(weekday_list(days)?),
            ("month" | "months", None) => RecurrenceKind::Months(n),
            ("month" | "months", Some(day)) => {
                let digits: String = day.trim_start_matches("the").trim().chars().take_while(char::is_ascii_digit).collect();
                let d: u32 = digits.parse().ok()?;
                if !(1..=31).contains(&d) {
                    return None;
                }
                RecurrenceKind::MonthDay(n, d)
            }
            ("year" | "years", None) => RecurrenceKind::Years(n),
            ("weekday", None) if n == 1 => {
                RecurrenceKind::Weekdays(vec![Weekday::Mon, Weekday::Tue, Weekday::Wed, Weekday::Thu, Weekday::Fri])
            }
            (days, None) if n == 1 => RecurrenceKind::Weekdays(weekday_list(days)?),
            _ => return None,
        };
        Some(Recurrence { kind, when_done })
    }

    /// The first occurrence after `from`.
    pub fn next(&self, from: NaiveDate) -> Option<NaiveDate> {
        match &self.kind {
            RecurrenceKind::Days(n) => from.checked_add_days(chrono::Days::new(*n as u64)),
            RecurrenceKind::Weeks(n) => from.checked_add_days(chrono::Days::new(*n as u64 * 7)),
            RecurrenceKind::Months(n) => from.checked_add_months(Months::new(*n)),
            RecurrenceKind::MonthDay(n, day) => {
                let month = from.with_day(1)?;
                let mut candidate = with_day_clamped(month, *day);
                if candidate <= from {
                    candidate = with_day_clamped(month.checked_add_months(Months::new(*n))?, *day);
                }
                Some(candidate)
            }
            RecurrenceKind::Years(n) => from.checked_add_months(Months::new(n * 12)),
            RecurrenceKind::Weekdays(days) => {
                (1..=7).map(|i| from + chrono::Duration::days(i)).find(|d| days.contains(&d.weekday()))
            }
        }
    }
}

fn weekday_list(s: &str) -> Option<Vec<Weekday>> {
    let days: Option<Vec<Weekday>> =
        s.split([',', ' ']).filter(|w| !w.trim().is_empty() && w.trim() != "and").map(weekday).collect();
    days.filter(|d| !d.is_empty())
}

fn with_day_clamped(month_start: NaiveDate, day: u32) -> NaiveDate {
    let mut d = day;
    loop {
        if let Some(date) = month_start.with_day(d) {
            return date;
        }
        d -= 1;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn d(s: &str) -> NaiveDate {
        NaiveDate::parse_from_str(s, "%Y-%m-%d").unwrap()
    }

    #[test]
    fn parses_fields_from_the_end() {
        let line = "- [ ] Call the bank #finance ⏫ 🔁 every month ⏳ 2026-11-14 📅 2026-11-20 ^k3x9qa";
        let t = parse_task(line).unwrap();
        assert_eq!(t.status, ' ');
        assert_eq!(&line[t.description.clone()], "Call the bank #finance");
        assert_eq!(t.priority, Priority::High);
        assert_eq!(t.recurrence.as_deref(), Some("every month"));
        assert_eq!(t.scheduled, Some(d("2026-11-14")));
        assert_eq!(t.due, Some(d("2026-11-20")));
        assert_eq!(t.block_id.as_deref(), Some("k3x9qa"));
        assert_eq!(t.day(), Some(d("2026-11-14")));
    }

    #[test]
    fn fields_in_the_middle_are_text() {
        let line = "- [ ] Move 📅 2026-11-14 to Friday";
        let t = parse_task(line).unwrap();
        assert_eq!(t.due, None);
        assert_eq!(&line[t.description.clone()], "Move 📅 2026-11-14 to Friday");
    }

    #[test]
    fn variants() {
        for line in ["* [x] Done ✅ 2026-01-02", "1. [x] Done ✅2026-01-02", "> - [x] Done ✅ 2026-01-02", "\t- [x] Done ✅️ 2026-01-02"] {
            let t = parse_task(line).unwrap();
            assert_eq!(t.done, Some(d("2026-01-02")), "{line}");
            assert!(!t.is_open());
        }
        assert!(parse_task("- [ ]").is_some());
        assert!(parse_task("- [x]text").is_none());
        assert!(parse_task("- text").is_none());
        assert!(parse_task("[ ] text").is_none());
        let t = parse_task("- [ ] Plan 📆 2026-03-01").unwrap();
        assert_eq!(t.due, Some(d("2026-03-01")));
        let t = parse_task("- [-] Dropped ❌ 2026-03-01").unwrap();
        assert_eq!(t.status(), Status::Cancelled);
        let t = parse_task("- [/] Doing").unwrap();
        assert!(t.is_open());
    }

    #[test]
    fn interleaved_tags_and_leading_tags() {
        let line = "- [ ] Call #mom ⏳ 2026-11-14 #home 🔼";
        let t = parse_task(line).unwrap();
        assert_eq!(&line[t.description.clone()], "Call #mom");
        assert_eq!(t.priority, Priority::Medium);
        let line = "- [ ] Only #tags #here";
        let t = parse_task(line).unwrap();
        assert_eq!(&line[t.description.clone()], "Only #tags #here");
    }

    #[test]
    fn set_dates_in_place_and_in_order() {
        let mut t = TaskLine::parse("- [ ] Pay rent ^abc").unwrap();
        t.set_date(DateField::Due, Some(d("2026-12-01")));
        assert_eq!(t.text(), "- [ ] Pay rent 📅 2026-12-01 ^abc");
        t.set_date(DateField::Scheduled, Some(d("2026-11-28")));
        assert_eq!(t.text(), "- [ ] Pay rent ⏳ 2026-11-28 📅 2026-12-01 ^abc");
        t.set_priority(Priority::High);
        assert_eq!(t.text(), "- [ ] Pay rent ⏫ ⏳ 2026-11-28 📅 2026-12-01 ^abc");
        t.set_date(DateField::Scheduled, Some(d("2026-11-29")));
        assert_eq!(t.text(), "- [ ] Pay rent ⏫ ⏳ 2026-11-29 📅 2026-12-01 ^abc");
        t.set_date(DateField::Scheduled, None);
        assert_eq!(t.text(), "- [ ] Pay rent ⏫ 📅 2026-12-01 ^abc");
        t.set_priority(Priority::None);
        t.set_date(DateField::Due, None);
        assert_eq!(t.text(), "- [ ] Pay rent ^abc");
        let mut t = TaskLine::parse("- [ ] Pay rent").unwrap();
        t.set_date(DateField::Done, Some(d("2026-12-01")));
        assert_eq!(t.text(), "- [ ] Pay rent ✅ 2026-12-01");
    }

    #[test]
    fn keeps_the_original_emoji_variant() {
        let mut t = TaskLine::parse("- [ ] X 📆 2026-01-01").unwrap();
        t.set_date(DateField::Due, Some(d("2026-01-05")));
        assert_eq!(t.text(), "- [ ] X 📆 2026-01-05");
    }

    #[test]
    fn set_day_changes_the_planned_date() {
        let mut t = TaskLine::parse("- [ ] A").unwrap();
        t.set_day(Some(d("2026-11-14")));
        assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-14");
        let mut t = TaskLine::parse("- [ ] A 📅 2026-11-14").unwrap();
        t.set_day(Some(d("2026-11-15")));
        assert_eq!(t.text(), "- [ ] A 📅 2026-11-15");
        let mut t = TaskLine::parse("- [ ] A ⏳ 2026-11-10 📅 2026-11-14").unwrap();
        t.set_day(Some(d("2026-11-12")));
        assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-12 📅 2026-11-14");
        t.set_day(None);
        assert_eq!(t.text(), "- [ ] A");
    }

    #[test]
    fn block_ids() {
        let mut t = TaskLine::parse("- [ ] A ⏳ 2026-11-14").unwrap();
        t.set_block_id(Some("q1w2e3"));
        assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-14 ^q1w2e3");
        assert_eq!(t.task().block_id.as_deref(), Some("q1w2e3"));
        t.set_block_id(None);
        assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-14");
        let mut t = TaskLine::parse("- [ ] ").unwrap();
        t.set_block_id(Some("x"));
        assert_eq!(t.text(), "- [ ] ^x");
    }

    #[test]
    fn description_edits_keep_fields() {
        let mut t = TaskLine::parse("- [ ] Old **title** ⏳ 2026-11-14 ^id").unwrap();
        t.set_description("New title");
        assert_eq!(t.text(), "- [ ] New title ⏳ 2026-11-14 ^id");
        // A title that looks like a field doesn't become one.
        t.set_description("Trip 📅 2026-01-01");
        assert_eq!(t.task().day(), Some(d("2026-11-14")));
        assert_eq!(t.task().due, None);
        let mut t = TaskLine::parse("- [ ] Old").unwrap();
        t.set_description("Line one\nline two");
        assert_eq!(t.text(), "- [ ] Line one line two");
    }

    #[test]
    fn titles_from_reminders_keep_markdown_and_tags() {
        let mut t = TaskLine::parse("- [ ] Call [[Bob Smith|Bob]] #family ⏳ 2026-11-14 ^id").unwrap();
        t.set_title("Call Bob #family tomorrow");
        assert_eq!(t.text(), "- [ ] Call [[Bob Smith|Bob]] #family tomorrow ⏳ 2026-11-14 ^id");
        t.set_title("Today: Call Bob #family tomorrow");
        assert_eq!(t.description(), "Today: Call [[Bob Smith|Bob]] #family tomorrow");
        // Reminders dropped the tag (it turns typed hashtags into tags): kept.
        t.set_title("Ring Bob");
        assert_eq!(t.description(), "Ring Bob #family");
        // Unchanged plain title: the Markdown stays as it is.
        let mut t = TaskLine::parse("- [ ] **Pay** rent").unwrap();
        t.set_title("Pay rent");
        assert_eq!(t.text(), "- [ ] **Pay** rent");
    }

    #[test]
    fn done_and_undone() {
        let mut t = TaskLine::parse("- [ ] A ⏳ 2026-11-14 ^id").unwrap();
        t.set_done(true, d("2026-11-13"));
        assert_eq!(t.text(), "- [x] A ⏳ 2026-11-14 ✅ 2026-11-13 ^id");
        t.set_done(false, d("2026-11-13"));
        assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-14 ^id");
        // Plain checkboxes get no date.
        let mut t = TaskLine::parse("- [ ] Milk").unwrap();
        t.set_done(true, d("2026-11-13"));
        assert_eq!(t.text(), "- [x] Milk");
        let mut t = TaskLine::parse("- [ ] A 📅 2026-11-14").unwrap();
        t.cancel(d("2026-11-13"));
        assert_eq!(t.text(), "- [-] A 📅 2026-11-14 ❌ 2026-11-13");
    }

    #[test]
    fn plain_titles() {
        assert_eq!(plain_text("Call [[Bob Smith|Bob]] about **the** [invoice](https://x.y) %%secret%% #work"), "Call Bob about the invoice #work");
        assert_eq!(plain_text("Read [[Note]] and `code`  =="), "Read Note and code ==");
        assert_eq!(plain_text("# not a heading"), "# not a heading");
        assert_eq!(plain_text(""), "");
    }

    #[test]
    fn recurrence_rules() {
        let next = |rule: &str, from: &str| Recurrence::parse(rule).and_then(|r| r.next(d(from)));
        assert_eq!(next("every day", "2026-11-13"), Some(d("2026-11-14")));
        assert_eq!(next("every 3 days", "2026-11-13"), Some(d("2026-11-16")));
        assert_eq!(next("every other week", "2026-11-13"), Some(d("2026-11-27")));
        assert_eq!(next("every month", "2026-01-31"), Some(d("2026-02-28")));
        assert_eq!(next("every year", "2028-02-29"), Some(d("2029-02-28")));
        assert_eq!(next("every weekday", "2026-11-13"), Some(d("2026-11-16"))); // Fri → Mon
        assert_eq!(next("every monday, thursday", "2026-11-16"), Some(d("2026-11-19")));
        assert_eq!(next("every week on Sunday", "2026-11-13"), Some(d("2026-11-15")));
        assert_eq!(next("every month on the 15th", "2026-11-13"), Some(d("2026-11-15")));
        assert_eq!(next("every month on the 31st", "2026-11-30"), Some(d("2026-12-31")));
        assert_eq!(next("every fortnight-ish", "2026-11-13"), None);
        assert!(Recurrence::parse("every week when done").unwrap().when_done);
    }

    #[test]
    fn completing_a_recurring_task() {
        let t = TaskLine::parse("- [ ] Water plants 🔁 every week ⏳ 2026-11-12 📅 2026-11-13 ^abc").unwrap();
        let c = t.complete(d("2026-11-13"));
        assert_eq!(c.line.as_deref(), Some("- [x] Water plants 🔁 every week ⏳ 2026-11-12 📅 2026-11-13 ✅ 2026-11-13 ^abc"));
        assert_eq!(c.next.as_deref(), Some("- [ ] Water plants 🔁 every week ⏳ 2026-11-19 📅 2026-11-20"));
        let t = TaskLine::parse("- [ ] Haircut 🔁 every 4 weeks when done 📅 2026-10-01").unwrap();
        let c = t.complete(d("2026-11-13"));
        assert_eq!(c.next.as_deref(), Some("- [ ] Haircut 🔁 every 4 weeks when done 📅 2026-12-11"));
        let t = TaskLine::parse("- [ ] Once 📅 2026-10-01").unwrap();
        assert_eq!(t.complete(d("2026-11-13")).next, None);
    }
}
