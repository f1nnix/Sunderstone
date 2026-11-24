// The editor scenarios of macos/Tests/editor-scenarios.txt, acted out
// headlessly on konijn-editor: an "editor" that is just text, a selection
// and wiki-link completion's list, driven the way iOS's MobileScenarios
// drives a UITextView (typing, Return, Delete, Tab, Shift-Tab, arrows,
// Escape), plus what text alone decides: `run:` editor commands, Mac keys
// bound to editor commands (their default shortcuts), `paste:` and
// `clickbox:`. Anything needing a real view (layout, Live Preview's hidden
// marks, IME, files, app commands) is skipped with the reason.
//
// `cargo test -p konijn-editor --test scenarios -- --nocapture` prints
// PASS / FAIL / SKIP per scenario and a SUMMARY.

use std::fs;
use std::path::{Path, PathBuf};

use konijn_editor::{
    Command, EditOptions, EditPlan, EditorCommands, LocalDate, Selection, TextModel, applying_utf16, mark, unmark,
};
use konijn_markdown::LineKind;

fn scenarios_dir() -> PathBuf {
    Path::new(env!("CARGO_MANIFEST_DIR")).join("../../macos/Tests")
}

struct Scenario {
    name: String,
    lines: Vec<(String, String)>,
}

/// As MobileScenarios.parse: `name:` starts a scenario, `#` lines are
/// comments, everything else is `command:argument`.
fn parse(file: &str) -> Vec<Scenario> {
    let mut out: Vec<Scenario> = Vec::new();
    for line in file.split('\n').filter(|l| !l.is_empty()) {
        if line.starts_with('#') || line.trim().is_empty() {
            continue;
        }
        let (name, arg) = line.split_once(':').unwrap_or((line, ""));
        if name == "name" {
            out.push(Scenario { name: arg.to_string(), lines: Vec::new() });
        } else if let Some(s) = out.last_mut() {
            s.lines.push((name.to_string(), arg.to_string()));
        }
    }
    out
}

fn keys(arg: &str) -> impl Iterator<Item = &str> {
    arg.split(' ').filter(|k| !k.is_empty())
}

/// The keys iOS presses itself (MobileScenarios.simpleKeys).
const SIMPLE_KEYS: [&str; 10] =
    ["enter", "backspace", "tab", "shift-tab", "space", "left", "right", "up", "down", "escape"];

/// Why the iOS runner skips `s` (MobileScenarios.unsupported), or `None`.
fn ios_unsupported(s: &Scenario) -> Option<String> {
    for (name, arg) in &s.lines {
        match name.as_str() {
            "text" | "expect" | "type" => continue,
            "platform" if arg != "ios" => return Some(format!("platform {arg}")),
            "platform" => continue,
            "keys" => {
                if let Some(k) = keys(arg).find(|k| !(SIMPLE_KEYS.contains(k) || k.chars().count() == 1)) {
                    return Some(format!("key {k}"));
                }
            }
            _ => return Some(name.clone()),
        }
    }
    None
}

/// Mac keys bound to the text system's commands that are editor rules
/// (KonijnUI/Commands.swift's `text.*` defaults), beyond the editor
/// commands' own shortcuts.
fn text_binding(key: &str) -> Option<Command> {
    Some(match key {
        "shift-enter" => Command::SoftNewline,
        "delete" | "ctrl-d" => Command::DeleteForward,
        "shift-backspace" | "ctrl-h" => Command::Backspace,
        "alt-backspace" => Command::DeleteWordLeft,
        "alt-delete" => Command::DeleteWordRight,
        "cmd-delete" | "ctrl-k" => Command::DeleteToLineEnd,
        "alt-left" => Command::MoveWordLeft { extend: false },
        "alt-right" => Command::MoveWordRight { extend: false },
        "alt-shift-left" => Command::MoveWordLeft { extend: true },
        "alt-shift-right" => Command::MoveWordRight { extend: true },
        _ => return None,
    })
}

/// The command a Mac key runs, by the default shortcuts.
fn binding(key: &str) -> Option<Command> {
    EditorCommands::all()
        .iter()
        .find(|c| c.defaults.contains(&key))
        .map(|c| c.command.clone())
        .or_else(|| text_binding(key))
}

/// Why this runner can't act out `s` from text alone, or `None`.
fn unsupported(s: &Scenario) -> Option<String> {
    for (name, arg) in &s.lines {
        match name.as_str() {
            "text" | "expect" | "type" | "paste" | "clickbox" => continue,
            "platform" => return Some(format!("platform {arg}: that platform's own caret moves")),
            "run" if Command::from_id(arg).is_none() => {
                return Some(format!("run {arg}: an app command, not an editor rule"));
            }
            "run" => continue,
            "keys" => {
                for k in keys(arg) {
                    if SIMPLE_KEYS.contains(&k) || k.chars().count() == 1 || binding(k).is_some() {
                        continue;
                    }
                    return Some(match k {
                        "cmd-backspace" => "key cmd-backspace: the row start comes from the layout".into(),
                        _ => format!("key {k}: moves by the layout and Live Preview's hidden marks"),
                    });
                }
            }
            "hidden" | "shown" => return Some(format!("{name}: Live Preview's hidden marks (view)")),
            "rowh" | "tableexpect" | "swipe" => return Some(format!("{name}: layout (view)")),
            "mark" | "unmark" => return Some("IME composition (view)".into()),
            "clickprop" => return Some("clickprop: the properties' checkbox (view, not an editor rule)".into()),
            "click" | "clickchevron" => return Some(format!("{name}: hit testing and folding (view)")),
            _ => return Some(format!("{name}: app")),
        }
    }
    None
}

/// Notes for `[[` completion: the scenario vault's, ranked as the vault
/// index ranks them (a name match before a path match, then shorter paths,
/// then the listing's order).
struct Notes(Vec<String>);

impl Notes {
    fn load() -> Notes {
        let mut names: Vec<String> = fs::read_dir(scenarios_dir().join("EditorVault"))
            .map(|d| {
                d.filter_map(|e| e.ok()?.file_name().into_string().ok())
                    .filter_map(|n| n.strip_suffix(".md").map(str::to_string))
                    .collect()
            })
            .unwrap_or_default();
        names.sort();
        Notes(names)
    }

    fn fuzzy(query: &str, s: &str) -> bool {
        let mut hay = s.chars().flat_map(char::to_lowercase);
        query.chars().flat_map(char::to_lowercase).all(|q| hay.any(|c| c == q))
    }

    fn complete(&self, query: &str) -> Vec<String> {
        let mut scored: Vec<(i32, usize, usize, &String)> = Vec::new();
        for (order, n) in self.0.iter().enumerate() {
            let rel = format!("{n}.md");
            let score = if Self::fuzzy(query, n) {
                1
            } else if Self::fuzzy(query, &rel) {
                0
            } else {
                continue;
            };
            scored.push((score, rel.encode_utf16().count(), order, n));
        }
        scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)).then(a.2.cmp(&b.2)));
        scored.into_iter().take(8).map(|s| s.3.clone()).collect()
    }
}

/// The link list (MobileLinkCompletion).
#[derive(Default)]
struct Completion {
    items: Vec<String>,
    selected: usize,
    start: Option<usize>,
    open: bool,
}

/// A headless editor.
struct Editor {
    text: Vec<u16>,
    sel: Selection,
    options: EditOptions,
    completion: Completion,
    notes: Notes,
}

enum Outcome {
    Pass,
    Fail(String),
    Skip(String),
}

impl Editor {
    fn model(&self) -> TextModel {
        TextModel::from_utf16(self.text.clone(), self.sel)
    }

    fn select(&mut self, s: Selection) {
        let n = self.text.len();
        self.sel = Selection::new(s.anchor.min(n), s.head.min(n));
    }

    /// Carry out a plan, then let the link list follow the caret (as the
    /// views' selection-change callbacks do).
    fn perform(&mut self, plan: EditPlan) {
        match plan {
            EditPlan::None => {}
            EditPlan::Select { selection } => self.select(selection),
            EditPlan::Edit { edits, selection, .. } => {
                self.text = applying_utf16(&edits, &self.text);
                self.select(selection);
            }
        }
        self.update_completion(false);
    }

    // MARK: Link completion

    fn update_completion(&mut self, open: bool) {
        let Some(q) = self.model().link_query() else { return self.close_completion() };
        let c = &mut self.completion;
        if !open && !c.open {
            return;
        }
        if !open && c.start != Some(q.start) {
            return self.close_completion();
        }
        let list = self.notes.complete(&q.text);
        if list.is_empty() {
            return self.close_completion();
        }
        let c = &mut self.completion;
        c.selected = if c.start == Some(q.start) { c.selected.min(list.len() - 1) } else { 0 };
        c.start = Some(q.start);
        c.items = list;
        c.open = true;
    }

    fn close_completion(&mut self) {
        self.completion = Completion::default();
    }

    fn accept_completion(&mut self) {
        let c = &self.completion;
        let (Some(start), Some(name)) = (c.start, c.items.get(c.selected).cloned()) else {
            return self.close_completion();
        };
        if self.model().link_query().is_none() {
            return self.close_completion();
        }
        self.close_completion();
        let plan = self.model().accept_link(&name, start);
        self.perform(plan);
    }

    /// A key while the list shows; false if it isn't one of the list's.
    fn completion_key(&mut self, key: &str) -> bool {
        if !self.completion.open {
            return false;
        }
        let n = self.completion.items.len().max(1);
        match key {
            "up" => self.completion.selected = (self.completion.selected + n - 1) % n,
            "down" => self.completion.selected = (self.completion.selected + 1) % n,
            "enter" | "tab" => self.accept_completion(),
            "escape" => self.close_completion(),
            _ => return false,
        }
        true
    }

    // MARK: Input

    /// Typed text, as a text view's delegate sees it.
    fn type_text(&mut self, text: &str) {
        if self.completion.open && (text == "\n" || text == "\t") {
            return self.accept_completion();
        }
        let m = self.model();
        let plan = match text {
            "\n" => m.newline(&self.options),
            "\t" => m.tab(&self.options),
            _ => {
                let plan = m.type_text(text, &self.options);
                self.perform(plan);
                return self.update_completion(true);
            }
        };
        self.perform(plan);
    }

    fn backspace(&mut self) {
        let r = self.sel.range();
        if !r.is_empty() {
            // The text view deletes a selection itself.
            self.text.splice(r.clone(), []);
            self.select(Selection::caret(r.start));
            return self.update_completion(false);
        }
        if r.start == 0 {
            return;
        }
        let plan = self.model().backspace(&self.options);
        self.perform(plan);
        self.update_completion(true);
    }

    fn press(&mut self, key: &str) -> Result<(), String> {
        match key {
            "enter" => self.type_text("\n"),
            "tab" => self.type_text("\t"),
            "space" => self.type_text(" "),
            "backspace" => self.backspace(),
            "shift-tab" => {
                let plan = self.model().shift_tab(&self.options);
                self.perform(plan);
            }
            "left" | "right" | "up" | "down" | "escape" => {
                if self.completion_key(key) {
                    return Ok(());
                }
                let m = self.model();
                let r = self.sel.range();
                let at = match key {
                    "left" if !r.is_empty() => r.start,
                    "left" => m.previous_boundary(r.start),
                    "right" if !r.is_empty() => r.end,
                    "right" => m.next_boundary(r.start),
                    "escape" => return Ok(()),
                    _ => return Err(format!("key {key} outside the link list moves by the layout")),
                };
                self.perform(EditPlan::Select { selection: Selection::caret(at) });
            }
            k if k.chars().count() == 1 => self.type_text(k),
            k => {
                let command = binding(k).ok_or_else(|| format!("key {k}"))?;
                let plan = self.model().run(&command, &self.options);
                self.perform(plan);
            }
        }
        Ok(())
    }

    fn run_scenario(&mut self, s: &Scenario) -> Outcome {
        let mut failures = Vec::new();
        for (name, arg) in &s.lines {
            match name.as_str() {
                "text" => {
                    let (t, sel) = unmark(arg);
                    self.text = t.encode_utf16().collect();
                    self.sel = sel;
                    self.close_completion();
                    // As a note opens: an outline note keeps its lines in blocks.
                    self.options.outline = self.model().is_outline_shaped();
                }
                "type" => self.type_text(arg),
                "keys" => {
                    for k in keys(arg) {
                        if let Err(why) = self.press(k) {
                            return Outcome::Skip(why);
                        }
                    }
                }
                "run" => {
                    if let Some(plan) = self.model().run_id(arg, &self.options) {
                        self.perform(plan);
                    }
                }
                "paste" => {
                    let s = arg.replace("\\r", "\r").replace("\\n", "\n");
                    let plan = self.model().paste_in(&s, false, &self.options);
                    self.perform(plan);
                }
                "clickbox" => {
                    let m = self.model();
                    let task = arg.parse::<usize>().ok().and_then(|li| m.doc().lines.get(li)).and_then(|l| {
                        if matches!(l.kind, LineKind::ListItem) { l.list.as_ref()?.task.as_ref() } else { None }
                    });
                    match task {
                        Some(t) => {
                            let plan = m.click_checkbox(t.range.start, &self.options);
                            self.perform(plan);
                        }
                        None => failures.push(format!("no checkbox on line {arg}")),
                    }
                }
                "expect" => {
                    let caret = if arg.contains('‸') { "‸" } else { "|" };
                    let got = mark(&String::from_utf16_lossy(&self.text), self.sel, caret);
                    let want = arg.replace("\\n", "\n").replace("\\t", "\t");
                    if got != want {
                        failures.push(format!("want: {want:?}\n  got:  {got:?}"));
                    }
                }
                _ => {}
            }
        }
        if failures.is_empty() { Outcome::Pass } else { Outcome::Fail(failures.join("\n  ")) }
    }
}

#[test]
fn editor_scenarios() {
    let path = scenarios_dir().join("editor-scenarios.txt");
    let Ok(file) = fs::read_to_string(&path) else {
        println!("SKIP editor scenarios: can't read {}", path.display());
        return;
    };
    let today = LocalDate::new(2026, 11, 16).expect("a date");
    let mut editor = Editor {
        text: Vec::new(),
        sel: Selection::default(),
        options: EditOptions::new(today),
        completion: Completion::default(),
        notes: Notes::load(),
    };
    let (mut passed, mut failed, mut skipped) = (0, 0, 0);
    let mut ios_missed = Vec::new();
    for s in parse(&file) {
        let ios = ios_unsupported(&s).is_none();
        let outcome = match unsupported(&s) {
            Some(why) => Outcome::Skip(why),
            None => editor.run_scenario(&s),
        };
        match outcome {
            Outcome::Pass => {
                passed += 1;
                println!("PASS {}", s.name);
            }
            Outcome::Fail(why) => {
                failed += 1;
                println!("FAIL {}\n  {why}", s.name);
            }
            Outcome::Skip(why) => {
                skipped += 1;
                println!("SKIP {} ({why})", s.name);
                if ios {
                    ios_missed.push(s.name.clone());
                }
            }
        }
    }
    println!("SUMMARY {passed} passed, {failed} failed, {skipped} skipped");
    assert_eq!(failed, 0, "scenarios failed");
    assert!(ios_missed.is_empty(), "scenarios iOS runs were skipped: {ios_missed:?}");
    assert!(passed >= 27, "fewer scenarios ran than on iOS");
}
