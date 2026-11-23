//! Port of `TasksTests.swift`.

use konijn_markdown::tasks::*;
use konijn_markdown::{LocalDate, Weekday};

use crate::support::*;

fn d(s: &str) -> LocalDate {
    LocalDate::parse(s).unwrap()
}

fn line(s: &str) -> TaskLine {
    TaskLine::parse(s).unwrap()
}

#[test]
fn parses_fields_from_the_end() {
    let line = "- [ ] Call the bank #finance ⏫ 🔁 every month ⏳ 2026-11-14 📅 2026-11-20 ^k3x9qa";
    let t = parse_task(line).unwrap();
    assert_eq!(t.status, ' ');
    assert_eq!(slice(line, &t.description), "Call the bank #finance");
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
    assert_eq!(slice(line, &t.description), "Move 📅 2026-11-14 to Friday");
}

#[test]
fn variants() {
    for line in [
        "* [x] Done ✅ 2026-01-02",
        "1. [x] Done ✅2026-01-02",
        "> - [x] Done ✅ 2026-01-02",
        "\t- [x] Done ✅\u{FE0F} 2026-01-02",
    ] {
        let t = parse_task(line);
        assert_eq!(t.as_ref().and_then(|t| t.done), Some(d("2026-01-02")), "{line}");
        assert_eq!(t.map(|t| t.is_open()), Some(false));
    }
    assert!(parse_task("- [ ]").is_some());
    assert!(parse_task("- [x]text").is_none());
    assert!(parse_task("- text").is_none());
    assert!(parse_task("[ ] text").is_none());
    let mut t = parse_task("- [ ] Plan 📆 2026-03-01").unwrap();
    assert_eq!(t.due, Some(d("2026-03-01")));
    t = parse_task("- [-] Dropped ❌ 2026-03-01").unwrap();
    assert_eq!(t.status_kind(), Status::Cancelled);
    t = parse_task("- [/] Doing").unwrap();
    assert!(t.is_open());
}

#[test]
fn interleaved_tags_and_leading_tags() {
    let mut line = "- [ ] Call #mom ⏳ 2026-11-14 #home 🔼";
    let mut t = parse_task(line).unwrap();
    assert_eq!(slice(line, &t.description), "Call #mom");
    assert_eq!(t.priority, Priority::Medium);
    line = "- [ ] Only #tags #here";
    t = parse_task(line).unwrap();
    assert_eq!(slice(line, &t.description), "Only #tags #here");
}

#[test]
fn set_dates_in_place_and_in_order() {
    let mut t = line("- [ ] Pay rent ^abc");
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
    t = line("- [ ] Pay rent");
    t.set_date(DateField::Done, Some(d("2026-12-01")));
    assert_eq!(t.text(), "- [ ] Pay rent ✅ 2026-12-01");
}

#[test]
fn keeps_the_original_emoji_variant() {
    let mut t = line("- [ ] X 📆 2026-01-01");
    t.set_date(DateField::Due, Some(d("2026-01-05")));
    assert_eq!(t.text(), "- [ ] X 📆 2026-01-05");
}

#[test]
fn set_day_changes_the_planned_date() {
    let mut t = line("- [ ] A");
    t.set_day(Some(d("2026-11-14")));
    assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-14");
    t = line("- [ ] A 📅 2026-11-14");
    t.set_day(Some(d("2026-11-15")));
    assert_eq!(t.text(), "- [ ] A 📅 2026-11-15");
    t = line("- [ ] A ⏳ 2026-11-10 📅 2026-11-14");
    t.set_day(Some(d("2026-11-12")));
    assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-12 📅 2026-11-14");
    t.set_day(None);
    assert_eq!(t.text(), "- [ ] A");
}

#[test]
fn block_ids() {
    let mut t = line("- [ ] A ⏳ 2026-11-14");
    t.set_block_id(Some("q1w2e3"));
    assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-14 ^q1w2e3");
    assert_eq!(t.task().block_id.as_deref(), Some("q1w2e3"));
    t.set_block_id(None);
    assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-14");
    t = line("- [ ] ");
    t.set_block_id(Some("x"));
    assert_eq!(t.text(), "- [ ] ^x");
}

#[test]
fn description_edits_keep_fields() {
    let mut t = line("- [ ] Old **title** ⏳ 2026-11-14 ^id");
    t.set_description("New title");
    assert_eq!(t.text(), "- [ ] New title ⏳ 2026-11-14 ^id");
    // A title that looks like a field doesn't become one.
    t.set_description("Trip 📅 2026-01-01");
    assert_eq!(t.task().day(), Some(d("2026-11-14")));
    assert_eq!(t.task().due, None);
    t = line("- [ ] Old");
    t.set_description("Line one\nline two");
    assert_eq!(t.text(), "- [ ] Line one line two");
}

#[test]
fn titles_from_reminders_keep_markdown_and_tags() {
    let mut t = line("- [ ] Call [[Bob Smith|Bob]] #family ⏳ 2026-11-14 ^id");
    t.set_title("Call Bob #family tomorrow");
    assert_eq!(t.text(), "- [ ] Call [[Bob Smith|Bob]] #family tomorrow ⏳ 2026-11-14 ^id");
    t.set_title("Today: Call Bob #family tomorrow");
    assert_eq!(t.description(), "Today: Call [[Bob Smith|Bob]] #family tomorrow");
    // Reminders dropped the tag (it turns typed hashtags into tags): kept.
    t.set_title("Ring Bob");
    assert_eq!(t.description(), "Ring Bob #family");
    // Unchanged plain title: the Markdown stays as it is.
    t = line("- [ ] **Pay** rent");
    t.set_title("Pay rent");
    assert_eq!(t.text(), "- [ ] **Pay** rent");
}

#[test]
fn done_and_undone() {
    let mut t = line("- [ ] A ⏳ 2026-11-14 ^id");
    t.set_done(true, d("2026-11-13"));
    assert_eq!(t.text(), "- [x] A ⏳ 2026-11-14 ✅ 2026-11-13 ^id");
    t.set_done(false, d("2026-11-13"));
    assert_eq!(t.text(), "- [ ] A ⏳ 2026-11-14 ^id");
    // Plain checkboxes get no date.
    t = line("- [ ] Milk");
    t.set_done(true, d("2026-11-13"));
    assert_eq!(t.text(), "- [x] Milk");
    t = line("- [ ] A 📅 2026-11-14");
    t.cancel(d("2026-11-13"));
    assert_eq!(t.text(), "- [-] A 📅 2026-11-14 ❌ 2026-11-13");
}

#[test]
fn plain_titles() {
    assert_eq!(
        plain_text("Call [[Bob Smith|Bob]] about **the** [invoice](https://x.y) %%secret%% #work"),
        "Call Bob about the invoice #work"
    );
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
    let mut t = line("- [ ] Water plants 🔁 every week ⏳ 2026-11-12 📅 2026-11-13 ^abc");
    let mut c = t.complete(d("2026-11-13"));
    assert_eq!(c.line.as_deref(), Some("- [x] Water plants 🔁 every week ⏳ 2026-11-12 📅 2026-11-13 ✅ 2026-11-13 ^abc"));
    assert_eq!(c.next.as_deref(), Some("- [ ] Water plants 🔁 every week ⏳ 2026-11-19 📅 2026-11-20"));
    t = line("- [ ] Haircut 🔁 every 4 weeks when done 📅 2026-10-01");
    c = t.complete(d("2026-11-13"));
    assert_eq!(c.next.as_deref(), Some("- [ ] Haircut 🔁 every 4 weeks when done 📅 2026-12-11"));
    t = line("- [ ] Once 📅 2026-10-01");
    assert_eq!(t.complete(d("2026-11-13")).next, None);
}

// ----- added: UTF-16 offsets and the remaining fields ------------------------

#[test]
fn task_ranges_are_utf16() {
    // 📅 and ⏫ are a surrogate pair / one unit; Cyrillic is one unit each.
    let line = "- [ ] Позвонить маме #дом ⏫ 📅 2026-11-20 ^id-1";
    let t = parse_task(line).unwrap();
    assert_eq!(slice(line, &t.description), "Позвонить маме #дом");
    assert_eq!(t.description, 6..25);
    let due = t.span(Field::Due).unwrap();
    assert_eq!(slice(line, &due.range), "📅 2026-11-20");
    assert_eq!(due.range, 28..41); // "📅" is two units
    assert_eq!(slice(line, &due.value), "2026-11-20");
    let pr = t.span(Field::Priority).unwrap();
    assert_eq!(slice(line, &pr.range), "⏫");
    assert_eq!(pr.range, 26..27);
    assert_eq!(pr.value, 27..27);
    assert_eq!(slice(line, t.block_range.as_ref().unwrap()), "^id-1");
    assert_eq!(t.status_range, 3..4);
    // A status that is a surrogate pair.
    let wide = "- [🙂] x";
    let w = parse_task(wide).unwrap();
    assert_eq!(w.status, '🙂');
    assert_eq!(w.status_range, 3..5);
    assert_eq!(slice(wide, &w.description), "x");
}

#[test]
fn other_fields() {
    let line = "- [ ] Ship it 🆔 abc123 ⛔ dep1, dep2 🏁 Delete ➕ 2026-11-01 🛫 2026-11-02";
    let t = parse_task(line).unwrap();
    assert_eq!(slice(line, &t.description), "Ship it");
    assert_eq!(t.id.as_deref(), Some("abc123"));
    assert_eq!(t.depends_on, ["dep1", "dep2"]);
    assert_eq!(t.on_completion.as_deref(), Some("delete"));
    assert_eq!(t.created, Some(d("2026-11-01")));
    assert_eq!(t.start, Some(d("2026-11-02")));
    assert_eq!(
        t.fields.iter().map(|f| f.field).collect::<Vec<_>>(),
        [Field::Id, Field::DependsOn, Field::OnCompletion, Field::Created, Field::Start]
    );
    assert!(t.has_tasks_fields());
    assert!(!parse_task("- [ ] x 🆔 a1").unwrap().has_tasks_fields());
    // An invalid date is still a field, without a value.
    let bad = parse_task("- [ ] x 📅 2026-13-40").unwrap();
    assert!(bad.span(Field::Due).is_some() && bad.due.is_none());
}

#[test]
fn delete_on_completion() {
    let t = line("- [ ] Daily 🔁 every day 🏁 delete 📅 2026-11-13");
    let c = t.complete(d("2026-11-13"));
    assert_eq!(c.line, None);
    assert_eq!(c.next.as_deref(), Some("- [ ] Daily 🔁 every day 🏁 delete 📅 2026-11-14"));
}

#[test]
fn title_on_a_bare_box() {
    // The old Rust code panicked here (the edited line would read
    // `- [x]New`); Swift and this port add the missing space.
    let mut t = line("- [x]");
    t.set_title("New title");
    assert_eq!(t.text(), "- [x] New title");
    t = line("1. [ ]");
    t.set_description("Text");
    assert_eq!(t.text(), "1. [ ] Text");
    // An edit that would break the task prefix is ignored.
    t.set_status(']');
    assert_eq!(t.text(), "1. [ ] Text");
}

#[test]
fn tags_helper() {
    assert_eq!(tags("#a #b x#c #d#e (#f) #тег"), ["#a", "#b", "#d", "#тег"]);
    assert!(tags("").is_empty());
}

#[test]
fn local_dates() {
    assert_eq!(LocalDate::parse("2026-11-14").map(|x| x.to_string()).as_deref(), Some("2026-11-14"));
    assert_eq!(LocalDate::parse("2026-2-3"), LocalDate::new(2026, 2, 3));
    assert_eq!(LocalDate::parse("2026-02-30"), None);
    assert_eq!(LocalDate::parse("2026-11-14x"), None);
    assert_eq!(LocalDate::parse("12026-11-14"), None);
    assert_eq!(LocalDate::parse("+12026-11-14").map(|x| x.to_string()).as_deref(), Some("+12026-11-14"));
    assert_eq!(LocalDate::new(2026, 11, 16).map(|x| x.weekday()), Some(Weekday::Monday));
    assert_eq!(LocalDate::new(1970, 1, 1).map(|x| x.weekday()), Some(Weekday::Thursday));
    assert_eq!(d("2026-01-31").adding_months(1), Some(d("2026-02-28")));
    assert_eq!(d("2026-12-31").adding_days(1), Some(d("2027-01-01")));
    assert_eq!(d("2026-03-01").days_since(d("2026-02-01")), 28);
}
