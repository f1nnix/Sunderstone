//! Port of `PropertiesTests.swift`.

use sunderstone_markdown::LocalDate;
use sunderstone_markdown::properties::*;

fn text(s: &str) -> Value {
    Value::Text(s.into())
}

fn list(items: &[&str]) -> Value {
    Value::List(items.iter().map(|s| s.to_string()).collect())
}

#[test]
fn reads_the_usual_shapes() {
    let text_ = "---\nchecklist: true\nstatus: active\ntags:\n  - home\n  - \"trip\"\naliases: [One, 'Two']\ncreated: 2026-11-13\norder: 3\nempty:\n---\n# Body\nchecklist: false\n";
    let p = parse_properties(text_);
    assert!(p.is_true("checklist"));
    assert!(p.is_true("Checklist"));
    assert_eq!(p.get("status"), Some(&text("active")));
    assert_eq!(p.get("tags"), Some(&list(&["home", "trip"])));
    assert_eq!(p.get("aliases"), Some(&list(&["One", "Two"])));
    assert_eq!(p.get("created"), Some(&Value::Date(LocalDate::new(2026, 11, 13).unwrap())));
    assert_eq!(p.get("order"), Some(&Value::Number(3.0)));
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

// ----- added -----------------------------------------------------------------

#[test]
fn scalar_shapes() {
    let text_ = "---\na: 1.5e3\nb: .5\nc: 0x10\nd: -inf\ne: NULL\nf: ~\ng: yes\nh: Off\ni: 2026-11-13T10:00\nj: 2026-1-5\nk: []\nl: [a, , \"b\"]\n\"q\": quoted key\nm: Привет\n---\n";
    let p = parse_properties(text_);
    assert_eq!(p.get("a"), Some(&Value::Number(1500.0)));
    assert_eq!(p.get("b"), Some(&Value::Number(0.5)));
    assert_eq!(p.get("c"), Some(&text("0x10"))); // Rust's f64 parser has no hex
    assert_eq!(p.get("d"), Some(&Value::Number(f64::NEG_INFINITY)));
    assert_eq!(p.get("e"), Some(&Value::Empty));
    assert_eq!(p.get("f"), Some(&Value::Empty));
    assert_eq!(p.get("g"), Some(&Value::Bool(true)));
    assert_eq!(p.get("h"), Some(&Value::Bool(false)));
    assert_eq!(p.get("i"), Some(&Value::Date(LocalDate::new(2026, 11, 13).unwrap())));
    assert_eq!(p.get("j"), Some(&text("2026-1-5"))); // shorter than ten bytes
    assert_eq!(p.get("k"), Some(&list(&[])));
    assert_eq!(p.get("l"), Some(&list(&["a", "b"])));
    assert_eq!(p.get("q"), Some(&text("quoted key")));
    assert_eq!(p.get("m"), Some(&text("Привет")));
    assert_eq!(
        p.entries.iter().map(|e| e.key.as_str()).collect::<Vec<_>>(),
        ["a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l", "q", "m"]
    );
}

#[test]
fn non_ascii_keys_and_values_survive_edits() {
    let text_ = "---\nзаголовок: Привет 🎉\nstatus: x\n---\nТекст\n";
    let set = set_property(text_, "status", "готово");
    assert_eq!(set, "---\nзаголовок: Привет 🎉\nstatus: готово\n---\nТекст\n");
    assert_eq!(parse_properties(&set).get("заголовок"), Some(&text("Привет 🎉")));
    assert_eq!(remove_property(&set, "заголовок"), "---\nstatus: готово\n---\nТекст\n");
}
