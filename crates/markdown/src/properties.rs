//! Note properties: the YAML frontmatter at the top of a note, as Obsidian
//! reads it (the Properties view).
//!
//! Only the shapes Obsidian itself writes are understood: `key: value`
//! scalars (text, numbers, `true`/`false`, dates), inline lists `[a, b]`
//! and block lists (`key:` followed by `  - item` lines). That covers what
//! notes hold in practice; anything else is kept as text.
//!
//! [`set_property`] and [`remove_property`] change one key and leave every
//! other line of the note byte for byte, creating or removing the
//! frontmatter block as needed.

use std::ops::Range;

use chrono::NaiveDate;

#[derive(Clone, Debug, PartialEq)]
pub enum Value {
    Empty,
    Bool(bool),
    Number(f64),
    Date(NaiveDate),
    Text(String),
    List(Vec<String>),
}

impl Value {
    fn parse_scalar(raw: &str) -> Value {
        let s = raw.trim();
        if s.is_empty() || s == "~" || s.eq_ignore_ascii_case("null") {
            return Value::Empty;
        }
        if let Some(inner) = s.strip_prefix('[').and_then(|r| r.strip_suffix(']')) {
            return Value::List(inner.split(',').map(unquote).filter(|v| !v.is_empty()).collect());
        }
        if s.starts_with('"') || s.starts_with('\'') {
            return Value::Text(unquote(s));
        }
        match s.to_ascii_lowercase().as_str() {
            "true" | "yes" | "on" => return Value::Bool(true),
            "false" | "no" | "off" => return Value::Bool(false),
            _ => {}
        }
        if let Ok(n) = s.parse::<f64>() {
            return Value::Number(n);
        }
        if let Some(d) = s.get(..10).and_then(|d| NaiveDate::parse_from_str(d, "%Y-%m-%d").ok()) {
            return Value::Date(d);
        }
        Value::Text(s.to_string())
    }

    pub fn as_bool(&self) -> Option<bool> {
        match self {
            Value::Bool(b) => Some(*b),
            _ => None,
        }
    }
}

fn unquote(s: &str) -> String {
    let s = s.trim();
    let quoted = s.len() >= 2 && ((s.starts_with('"') && s.ends_with('"')) || (s.starts_with('\'') && s.ends_with('\'')));
    if quoted { s[1..s.len() - 1].to_string() } else { s.to_string() }
}

/// A note's properties, in the order they are written.
#[derive(Clone, Debug, Default, PartialEq)]
pub struct Properties {
    pub entries: Vec<(String, Value)>,
}

impl Properties {
    /// The value of `key` (keys compare case-insensitively, as in Obsidian).
    pub fn get(&self, key: &str) -> Option<&Value> {
        self.entries.iter().find(|(k, _)| k.eq_ignore_ascii_case(key)).map(|(_, v)| v)
    }

    /// `key: true`.
    pub fn is_true(&self, key: &str) -> bool {
        self.get(key).and_then(Value::as_bool).unwrap_or(false)
    }

    pub fn is_empty(&self) -> bool {
        self.entries.is_empty()
    }
}

/// Byte ranges of the frontmatter: the whole block (fences included, up to
/// and including the closing fence's newline) and the lines between the
/// fences.
fn block(text: &str) -> Option<(Range<usize>, Range<usize>)> {
    let first_end = text.find('\n')?;
    if text[..first_end].trim_end() != "---" {
        return None;
    }
    let body_start = first_end + 1;
    let mut at = body_start;
    while at <= text.len() {
        let end = text[at..].find('\n').map(|i| at + i).unwrap_or(text.len());
        let line = text[at..end].trim_end();
        if line == "---" || line == "..." {
            let block_end = if end < text.len() { end + 1 } else { end };
            return Some((0..block_end, body_start..at));
        }
        if end == text.len() {
            break;
        }
        at = end + 1;
    }
    None
}

/// Lines of the frontmatter body with their byte offset.
fn body_lines(text: &str, body: Range<usize>) -> Vec<(usize, &str)> {
    let mut out = Vec::new();
    let mut at = body.start;
    while at < body.end {
        let end = text[at..body.end].find('\n').map(|i| at + i).unwrap_or(body.end);
        out.push((at, &text[at..end]));
        at = end + 1;
    }
    out
}

/// `key: value` → (key, value) when the line starts a property.
fn split_key(line: &str) -> Option<(&str, &str)> {
    if line.starts_with([' ', '\t', '-', '#']) {
        return None;
    }
    let colon = line.char_indices().find(|&(i, c)| c == ':' && line[i + 1..].chars().next().is_none_or(char::is_whitespace))?.0;
    let key = line[..colon].trim();
    (!key.is_empty()).then(|| (unquote_key(key), line[colon + 1..].trim()))
}

fn unquote_key(key: &str) -> &str {
    key.strip_prefix('"').and_then(|k| k.strip_suffix('"')).unwrap_or(key)
}

/// The note's properties (empty if it has no frontmatter).
pub fn parse_properties(text: &str) -> Properties {
    let Some((_, body)) = block(text) else { return Properties::default() };
    let mut entries: Vec<(String, Value)> = Vec::new();
    for (_, line) in body_lines(text, body) {
        let line = line.trim_end_matches('\r');
        if let Some((key, value)) = split_key(line) {
            entries.push((key.to_string(), Value::parse_scalar(value)));
            continue;
        }
        let trimmed = line.trim_start();
        if let Some(item) = trimmed.strip_prefix('-').filter(|r| r.is_empty() || r.starts_with(char::is_whitespace))
            && let Some((_, value)) = entries.last_mut()
        {
            let item = unquote(item);
            match value {
                Value::List(items) => items.push(item),
                Value::Empty => *value = Value::List(vec![item]),
                _ => {}
            }
        }
    }
    Properties { entries }
}

/// The byte range of `key`'s lines (the key line plus any list items below
/// it), including their newlines.
fn key_lines(text: &str, body: Range<usize>, key: &str) -> Option<Range<usize>> {
    let lines = body_lines(text, body.clone());
    let start = lines.iter().position(|(_, l)| split_key(l).is_some_and(|(k, _)| k.eq_ignore_ascii_case(key)))?;
    let mut end = start + 1;
    while end < lines.len() && split_key(lines[end].1).is_none() && lines[end].1.starts_with([' ', '\t', '-']) {
        end += 1;
    }
    let from = lines[start].0;
    let to = lines.get(end).map(|(at, _)| *at).unwrap_or(body.end);
    Some(from..to)
}

/// Set `key` to `value` (written as is, e.g. `true`). Replaces the key's
/// lines if it exists, otherwise appends it; creates the frontmatter if the
/// note has none.
pub fn set_property(text: &str, key: &str, value: &str) -> String {
    let line = format!("{key}: {value}\n");
    match block(text) {
        Some((_, body)) => match key_lines(text, body.clone(), key) {
            Some(range) => format!("{}{line}{}", &text[..range.start], &text[range.end..]),
            None => format!("{}{line}{}", &text[..body.end], &text[body.end..]),
        },
        None => format!("---\n{line}---\n{text}"),
    }
}

/// Remove `key`. A frontmatter block left empty is removed too.
pub fn remove_property(text: &str, key: &str) -> String {
    let Some((whole, body)) = block(text) else { return text.to_string() };
    let Some(range) = key_lines(text, body.clone(), key) else { return text.to_string() };
    let rest_of_body = format!("{}{}", &text[body.start..range.start], &text[range.end..body.end]);
    if rest_of_body.trim().is_empty() {
        return text[whole.end..].to_string();
    }
    format!("{}{}", &text[..range.start], &text[range.end..])
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_obsidian_shapes() {
        let text = "---\nchecklist: true\nstatus: active\ntags:\n  - home\n  - \"trip\"\naliases: [One, 'Two']\ncreated: 2026-11-13\norder: 3\nempty:\n---\n# Body\nchecklist: false\n";
        let p = parse_properties(text);
        assert!(p.is_true("checklist"));
        assert!(p.is_true("Checklist"));
        assert_eq!(p.get("status"), Some(&Value::Text("active".into())));
        assert_eq!(p.get("tags"), Some(&Value::List(vec!["home".into(), "trip".into()])));
        assert_eq!(p.get("aliases"), Some(&Value::List(vec!["One".into(), "Two".into()])));
        assert_eq!(p.get("created"), Some(&Value::Date(NaiveDate::from_ymd_opt(2026, 11, 13).unwrap())));
        assert_eq!(p.get("order"), Some(&Value::Number(3.)));
        assert_eq!(p.get("empty"), Some(&Value::Empty));
        assert!(!p.is_true("missing"));
    }

    #[test]
    fn no_or_broken_frontmatter() {
        assert!(parse_properties("# Note\nchecklist: true\n").is_empty());
        assert!(parse_properties("---\nchecklist: true\n").is_empty());
        assert!(parse_properties("").is_empty());
        assert!(parse_properties("---\r\nchecklist: true\r\n---\r\n").is_true("checklist"));
        assert!(!parse_properties("---\nchecklist: \"true\"\n---\n").is_true("checklist"));
    }

    #[test]
    fn sets_and_removes_keys_in_place() {
        let text = "---\ntags:\n  - a\nstatus: x\n---\nBody\n";
        let added = set_property(text, "checklist", "true");
        assert_eq!(added, "---\ntags:\n  - a\nstatus: x\nchecklist: true\n---\nBody\n");
        let changed = set_property(&added, "checklist", "false");
        assert_eq!(changed, "---\ntags:\n  - a\nstatus: x\nchecklist: false\n---\nBody\n");
        let replaced_list = set_property(text, "tags", "[b]");
        assert_eq!(replaced_list, "---\ntags: [b]\nstatus: x\n---\nBody\n");
        assert_eq!(remove_property(&added, "checklist"), text);
        assert_eq!(remove_property(text, "tags"), "---\nstatus: x\n---\nBody\n");
        // Created and removed whole.
        let fresh = set_property("# Body\n", "checklist", "true");
        assert_eq!(fresh, "---\nchecklist: true\n---\n# Body\n");
        assert_eq!(remove_property(&fresh, "checklist"), "# Body\n");
        assert_eq!(remove_property("# Body\n", "checklist"), "# Body\n");
    }
}
