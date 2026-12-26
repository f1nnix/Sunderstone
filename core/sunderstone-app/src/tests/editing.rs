//! The editor protocol from the editor's side: an editor that follows the
//! rules a shell follows (`NoteView`: load, apply on top of `edits_from`,
//! or hand its text over) stays in step with the core, whatever comes
//! between two looks at the view.

use super::*;
use crate::merge::apply_edits;
use crate::notes::map_offset;
use crate::paths::utf16_len;

/// What a shell's editor does with the notes the view shows.
#[derive(Debug, Default)]
struct Editor {
    note: Option<NoteId>,
    text: String,
    /// The version its text derives from (loaded, applied, or handed over with).
    seen: u64,
    /// The last version it looked at.
    observed: u64,
    /// Typed since it last loaded, applied or handed over.
    dirty: bool,
    caret: Option<u32>,
    applied: usize,
    handovers: usize,
}

impl Editor {
    /// Takes a snapshot: loads, applies, or hands its text over. With
    /// `ack: false`, applies without telling the core (its `Applied` is
    /// still on the way).
    fn look(&mut self, shell: &mut Shell, ack: bool) {
        let n = shell.note();
        if self.note != Some(n.id) {
            self.note = Some(n.id);
            (self.text, self.seen, self.observed, self.dirty, self.caret) = ((*n.text).clone(), n.version, n.version, false, n.caret);
            return;
        }
        if n.version == self.observed {
            return;
        }
        self.observed = n.version;
        match n.kind {
            ContentKind::Load => {
                (self.text, self.seen, self.dirty, self.caret) = ((*n.text).clone(), n.version, false, n.caret);
            }
            ContentKind::Edit if self.seen == n.edits_from && !self.dirty => {
                self.text = apply_edits(&self.text, &n.edits);
                self.seen = n.version;
                self.caret = n.caret;
                self.applied += 1;
                if ack {
                    shell.send(Event::Editor(n.id, EditorInput::Applied { version: n.version }));
                }
            }
            ContentKind::Edit => self.hand_over(shell),
        }
    }

    fn type_text(&mut self, text: &str) {
        self.text = text.into();
        self.dirty = true;
    }

    fn hand_over(&mut self, shell: &mut Shell) {
        let id = self.note.expect("a note");
        self.handovers += 1;
        self.dirty = false;
        shell.send(Event::Editor(id, EditorInput::TextChanged { text: self.text.clone(), seen: self.seen }));
    }

    /// Looks until nothing moves (a shell takes a snapshot per change).
    fn settle(&mut self, shell: &mut Shell) {
        for _ in 0..10 {
            let before = self.observed;
            self.look(shell, true);
            if self.observed == before {
                break;
            }
        }
    }
}

#[test]
fn two_changes_between_looks_compose_into_one_version() {
    let mut shell = Shell::new(&[("N.md", "a\nb\nc\n")]);
    let mut ed = Editor::default();
    ed.look(&mut shell, true);
    let first = shell.note().version;
    // Two changes on disk before the editor looks again.
    shell.put("/v/N.md", "A\nb\nc\n");
    shell.advance(1000);
    shell.put("/v/N.md", "A\nb\nc\nd\n");
    shell.advance(1000);
    let n = shell.note();
    assert_eq!(n.version, first + 2);
    assert_eq!(n.edits_from, first, "on top of what the editor has");
    ed.look(&mut shell, true);
    assert_eq!((ed.text.as_str(), ed.applied, ed.handovers), ("A\nb\nc\nd\n", 1, 0));
    // Acknowledged: the next change is on top of the newest version.
    shell.put("/v/N.md", "A\nB\nc\nd\n");
    shell.advance(1000);
    assert_eq!(shell.note().edits_from, first + 2);
    ed.look(&mut shell, true);
    assert_eq!((ed.text.as_str(), ed.applied, ed.handovers), ("A\nB\nc\nd\n", 2, 0));
}

#[test]
fn an_editor_that_applied_a_version_the_core_hasnt_heard_of_hands_over_once() {
    let mut shell = Shell::new(&[("N.md", "a\nb\nc\n")]);
    let mut ed = Editor::default();
    ed.look(&mut shell, true);
    shell.put("/v/N.md", "A\nb\nc\n");
    shell.advance(1000);
    // Applied, but `Applied` hasn't reached the core yet…
    ed.look(&mut shell, false);
    assert_eq!(ed.text, "A\nb\nc\n");
    // …when the next change comes: it composes on the version before.
    shell.put("/v/N.md", "A\nb\nC\n");
    shell.advance(1000);
    ed.settle(&mut shell);
    assert_eq!(ed.handovers, 1);
    assert_eq!(ed.text, *shell.note().text);
    assert_eq!(ed.text, "A\nb\nC\n");
    assert_eq!(shell.disk("N.md"), "A\nb\nC\n");
}

#[test]
fn after_a_hand_over_the_edits_apply_to_the_text_handed_over() {
    let mut shell = Shell::new(&[("N.md", "a\nb\nc\nd\n")]);
    let mut ed = Editor::default();
    ed.look(&mut shell, true);
    let seen = ed.seen;
    // The editor typed and handed over (autosave); it applied nothing since.
    ed.type_text("a\nb\nc\nd\nmine\n");
    ed.hand_over(&mut shell);
    assert_eq!(shell.disk("N.md"), "a\nb\nc\nd\nmine\n");
    // A change on disk: on top of the text handed over, i.e. of `seen`.
    shell.put("/v/N.md", "A\nb\nc\nd\nmine\n");
    shell.advance(1000);
    assert_eq!(shell.note().edits_from, seen);
    ed.look(&mut shell, true);
    assert_eq!((ed.text.as_str(), ed.applied, ed.handovers), ("A\nb\nc\nd\nmine\n", 1, 1));
}

#[test]
fn a_hand_over_that_crossed_a_change_merges_and_applies_on_top() {
    let mut shell = Shell::new(&[("N.md", "a\nb\nc\nd\n")]);
    let mut ed = Editor::default();
    ed.look(&mut shell, true);
    // The disk changes twice; the editor types meanwhile and hands over
    // without having looked.
    shell.put("/v/N.md", "a\nb\nc\nD\n");
    shell.advance(1000);
    shell.put("/v/N.md", "a\nb\nc\nD\ne\n");
    shell.advance(1000);
    ed.type_text("A\nb\nc\nd\n");
    ed.hand_over(&mut shell);
    // The merge comes back on top of the text handed over.
    let n = shell.note();
    assert_eq!(n.edits_from, ed.seen);
    ed.settle(&mut shell);
    assert_eq!(ed.text, "A\nb\nc\nD\ne\n");
    assert_eq!(*shell.note().text, ed.text);
    assert_eq!(ed.handovers, 1, "no second round");
}

#[test]
fn a_commands_caret_rides_along_through_a_later_change() {
    let list = "- [ ] a\n- b\n";
    let mut shell = Shell::new(&[("List.md", list)]);
    let mut ed = Editor::default();
    ed.look(&mut shell, true);
    let n = shell.note();
    // Extract to Page: the caret goes after the link that takes the item's place.
    shell.send(Event::Editor(n.id, EditorInput::Run { command: "daily.extract-block".into(), text: list.into(), seen: n.version, anchor: 0, head: 0 }));
    let line = "- [ ] [[a]]";
    assert_eq!(*shell.note().text, format!("{line}\n- b\n"));
    assert_eq!(shell.note().caret, Some(utf16_len(line) as u32));
    // Before the editor looks, an agent adds a line on top.
    shell.put("/v/List.md", &format!("top\n{line}\n- b\n"));
    shell.advance(1000);
    let n = shell.note();
    assert_eq!(n.edits_from, ed.seen);
    assert_eq!(n.caret, Some(utf16_len(line) as u32 + 4), "after the new line");
    ed.look(&mut shell, true);
    assert_eq!(ed.text, format!("top\n{line}\n- b\n"));
    assert_eq!((ed.caret, ed.handovers), (n.caret, 0));
}

#[test]
fn offsets_follow_edits() {
    use crate::merge::TextEdit;
    let e = |start: u32, end: u32, text: &str| TextEdit { start, end, text: text.into() };
    let edits = [e(0, 0, "ab"), e(3, 5, "x"), e(8, 8, "€😀")];
    assert_eq!(map_offset(0, &edits), 2, "an insertion right at it goes before it");
    assert_eq!(map_offset(3, &edits), 5, "a replacement starting at it stays after it");
    assert_eq!(map_offset(4, &edits), 6, "inside a replaced range: its end");
    assert_eq!(map_offset(5, &edits), 6);
    assert_eq!(map_offset(9, &edits), 9 + 2 - 1 + 3);
    assert_eq!(map_offset(7, &[]), 7);
}
