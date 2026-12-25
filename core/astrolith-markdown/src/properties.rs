//! Note properties: the YAML frontmatter at the top of a note, as Obsidian
//! reads it (the Properties view). Swift `Properties.swift`.
//!
//! Only the shapes Obsidian itself writes are understood: `key: value`
//! scalars (text, numbers, `true`/`false`, dates), inline lists `[a, b]` and
//! block lists (`key:` followed by `  - item` lines). That covers what notes
//! hold in practice; anything else is kept as text.
//!
//! [`set_property`] and [`remove_property`] change one key and leave every
//! other line of the note untouched, creating or removing the frontmatter
//! block as needed. They take and return whole note texts (no offsets).

use std::ops::Range;

use crate::date::LocalDate;
use crate::unicode::*;

/// A property value.
#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    /// Nothing, `~` or `null`.
    Empty,
    /// `true`/`false`, `yes`/`no`, `on`/`off` (any ASCII case).
    Bool(bool),
    /// Anything Rust's `f64` parser accepts (`3`, `1.5e3`, `inf`).
    Number(f64),
    /// A value whose first ten bytes are a `YYYY-MM-DD` date.
    Date(LocalDate),
    /// Anything else (quotes stripped).
    Text(String),
    /// `[a, b]` or `key:` followed by `  - item` lines.
    List(Vec<String>),
}

impl Value {
    /// The value of a `Value::Bool`.
    pub fn as_bool(&self) -> Option<bool> {
        if let Value::Bool(b) = self { Some(*b) } else { None }
    }
}

/// One `key: value` entry.
#[derive(Clone, Debug, PartialEq)]
pub struct Entry {
    /// The key as written (without surrounding double quotes).
    pub key: String,
    pub value: Value,
}

/// A note's properties, in the order they are written.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Properties {
    /// Every property in written order.
    pub entries: Vec<Entry>,
}

impl Properties {
    /// The value of `key` (keys compare ASCII-case-insensitively, as in
    /// Obsidian).
    pub fn get(&self, key: &str) -> Option<&Value> {
        self.entries.iter().find(|e| e.key.eq_ignore_ascii_case(key)).map(|e| &e.value)
    }

    /// `key: true`.
    pub fn is_true(&self, key: &str) -> bool {
        self.get(key).and_then(Value::as_bool).unwrap_or(false)
    }

    /// No properties (or no frontmatter).
    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

/// The note's properties (empty if it has no frontmatter).
pub fn parse_properties(text: &str) -> Properties {
    let u = utf16(text);
    let Some((_, body)) = block(&u) else { return Properties::default() };
    let mut entries: Vec<Entry> = Vec::new();
    for (at, end) in body_lines(&u, &body) {
        // `trim_end_matches('\r')`
        let mut e = end;
        while e > at && u[e - 1] == CR {
            e -= 1;
        }
        if let Some((k, v)) = split_key(&u, at, e) {
            entries.push(Entry { key: string(&u, k.start, k.end), value: parse_scalar(&u, v) });
            continue;
        }
        let ts = trim_start(&u, at, e);
        if !(ts < e && u[ts] == DASH) {
            continue;
        }
        let rest = ts + 1;
        if !(rest == e || is_whitespace(scalar_at(&u, rest, e).0)) {
            continue;
        }
        let Some(last) = entries.last_mut() else { continue };
        let item = unquote(&u, rest..e);
        if let Value::List(items) = &mut last.value {
            items.push(item);
        } else if matches!(last.value, Value::Empty) {
            last.value = Value::List(vec![item]);
        }
    }
    Properties { entries }
}

/// Set `key` to `value` (written as is, e.g. `true`). Replaces the key's
/// lines if it exists, otherwise appends it; creates the frontmatter if the
/// note has none. Returns the new note text.
pub fn set_property(text: &str, key: &str, value: &str) -> String {
    let u = utf16(text);
    let line = utf16(&format!("{key}: {value}\n"));
    let Some((_, body)) = block(&u) else { return format!("---\n{key}: {value}\n---\n{text}") };
    let range = key_lines(&u, &body, key).unwrap_or(body.end..body.end);
    let mut out = Vec::with_capacity(u.len() + line.len());
    out.extend_from_slice(&u[..range.start]);
    out.extend_from_slice(&line);
    out.extend_from_slice(&u[range.end..]);
    String::from_utf16_lossy(&out)
}

/// Remove `key`. A frontmatter block left empty is removed too. Returns the
/// new note text.
pub fn remove_property(text: &str, key: &str) -> String {
    let u = utf16(text);
    let Some((whole, body)) = block(&u) else { return text.to_string() };
    let Some(range) = key_lines(&u, &body, key) else { return text.to_string() };
    let mut rest = u[body.start..range.start].to_vec();
    rest.extend_from_slice(&u[range.end..body.end]);
    if trim(&rest, 0, rest.len()).is_empty() {
        return String::from_utf16_lossy(&u[whole.end..]);
    }
    let mut out = u[..range.start].to_vec();
    out.extend_from_slice(&u[range.end..]);
    String::from_utf16_lossy(&out)
}

// ----- frontmatter scanning on UTF-16 units ----------------------------------

/// Ranges of the frontmatter: the whole block (fences included, up to and
/// including the closing fence's newline) and the lines between the fences.
fn block(u: &[u16]) -> Option<(Range<usize>, Range<usize>)> {
    let first_end = u.iter().position(|&c| c == LF)?;
    if !is_fence(u, 0, first_end, false) {
        return None;
    }
    let body_start = first_end + 1;
    let mut at = body_start;
    while at <= u.len() {
        let end = u[at..].iter().position(|&c| c == LF).map_or(u.len(), |p| at + p);
        if is_fence(u, at, end, true) {
            let block_end = if end < u.len() { end + 1 } else { end };
            return Some((0..block_end, body_start..at));
        }
        if end == u.len() {
            break;
        }
        at = end + 1;
    }
    None
}

/// `u[s..e].trim_end()` is `---` (or `...` when `dots`).
fn is_fence(u: &[u16], s: usize, e: usize, dots: bool) -> bool {
    let te = trim_end(u, s, e);
    if te - s != 3 {
        return false;
    }
    if u[s] == DASH && u[s + 1] == DASH && u[s + 2] == DASH {
        return true;
    }
    dots && u[s] == DOT && u[s + 1] == DOT && u[s + 2] == DOT
}

/// Lines of the frontmatter body as (start, end) offsets.
fn body_lines(u: &[u16], body: &Range<usize>) -> Vec<(usize, usize)> {
    let mut out = Vec::new();
    let mut at = body.start;
    while at < body.end {
        let end = u[at..body.end].iter().position(|&c| c == LF).map_or(body.end, |p| at + p);
        out.push((at, end));
        at = end + 1;
    }
    out
}

/// `key: value` → (key, value) when the line `u[s..e]` starts a property.
fn split_key(u: &[u16], s: usize, e: usize) -> Option<(Range<usize>, Range<usize>)> {
    if s < e && (u[s] == SPACE || u[s] == TAB || u[s] == DASH || u[s] == HASH) {
        return None;
    }
    let colon = (s..e).find(|&k| u[k] == COLON && (k + 1 == e || is_whitespace(scalar_at(u, k + 1, e).0)))?;
    let mut key = trim(u, s, colon);
    if key.is_empty() {
        return None;
    }
    // `unquote_key`: strip a pair of double quotes.
    if key.len() >= 2 && u[key.start] == QUOTE && u[key.end - 1] == QUOTE {
        key = key.start + 1..key.end - 1;
    }
    Some((key, trim(u, colon + 1, e)))
}

/// Strip one pair of matching quotes from the trimmed text.
fn unquote(u: &[u16], r: Range<usize>) -> String {
    let t = trim(u, r.start, r.end);
    if t.len() >= 2 {
        let (a, z) = (u[t.start], u[t.end - 1]);
        if (a == QUOTE && z == QUOTE) || (a == APOS && z == APOS) {
            return string(u, t.start + 1, t.end - 1);
        }
    }
    string(u, t.start, t.end)
}

fn parse_scalar(u: &[u16], raw: Range<usize>) -> Value {
    let r = trim(u, raw.start, raw.end);
    let s = string(u, r.start, r.end);
    if r.is_empty() || s == "~" || s.eq_ignore_ascii_case("null") {
        return Value::Empty;
    }
    let (first, last) = (u[r.start], u[r.end - 1]);
    if first == LBRACKET && r.len() >= 2 && last == RBRACKET {
        let mut items = Vec::new();
        let first = r.start + 1;
        let z = r.end - 1;
        let mut a = first;
        for k in first..=z {
            if k == z || u[k] == COMMA {
                let item = unquote(u, a..k);
                if !item.is_empty() {
                    items.push(item);
                }
                a = k + 1;
            }
        }
        return Value::List(items);
    }
    if first == QUOTE || first == APOS {
        return Value::Text(unquote(u, r));
    }
    match s.to_ascii_lowercase().as_str() {
        "true" | "yes" | "on" => return Value::Bool(true),
        "false" | "no" | "off" => return Value::Bool(false),
        _ => {}
    }
    if let Ok(n) = s.parse::<f64>() {
        // `-nan` is NaN without a sign, as in Swift.
        return Value::Number(if n.is_nan() { f64::NAN } else { n });
    }
    // `s.get(..10)`: the first ten UTF-8 bytes, if that is a char boundary.
    if let Some(d) = s.get(..10).and_then(LocalDate::parse) {
        return Value::Date(d);
    }
    Value::Text(s)
}

/// The range of `key`'s lines (the key line plus any list items below it),
/// including their newlines.
fn key_lines(u: &[u16], body: &Range<usize>, key: &str) -> Option<Range<usize>> {
    let lines = body_lines(u, body);
    let start = lines.iter().position(|&(s, e)| {
        split_key(u, s, e).is_some_and(|(k, _)| string(u, k.start, k.end).eq_ignore_ascii_case(key))
    })?;
    let mut end = start + 1;
    while end < lines.len() {
        let (s, e) = lines[end];
        if split_key(u, s, e).is_some() || s >= e || !(u[s] == SPACE || u[s] == TAB || u[s] == DASH) {
            break;
        }
        end += 1;
    }
    let from = lines[start].0;
    let to = if end < lines.len() { lines[end].0 } else { body.end };
    Some(from..to)
}
