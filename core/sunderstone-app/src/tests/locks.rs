//! Private notes: whatever happens to one, its text is on the disk only
//! encrypted, and nobody but its editor sees it.

use serde_json::json;
use sunderstone_lock::{self as lock, Fail, Kind, Secret, To, With};

use super::*;
use crate::bridge::{BridgeEvent, BridgeRequest};
use crate::merge::apply_edits;

const FRONT: &str = "---\ntags: [личное]\nсм: \"[[Old]]\"\n---\n";
const BODY: &str = "\n# Дневник\n\nтайна раз\n\nтайна два\n\nтайна три, [[Old]]\n";

fn note() -> String {
    format!("{FRONT}{BODY}")
}

fn private_vault() -> Shell {
    let text = note();
    let mut shell = Shell::new(&[("Diary.md", &text), ("Old.md", "старая\n"), ("Other.md", "другая\n")]);
    shell.turn_to("Diary.md");
    // What was on the disk before isn't what is looked at.
    shell.ops.clear();
    shell
}

impl Shell {
    fn turn_to(&mut self, path: &str) {
        self.send(Event::Window(self.window().id, WindowInput::Open { path: path.into(), new_window: false }));
    }

    fn lock(&mut self, input: LockInput) {
        self.send(Event::Lock(input));
    }

    /// Makes the note private with a new key, which it answers.
    fn protect(&mut self, path: &str) -> Secret {
        let (code, public) = lock::new_keys();
        self.lock(LockInput::Protect { path: path.into(), to: To::Key(public) });
        code
    }

    fn unlock(&mut self, path: &str, code: &Secret) {
        self.lock(LockInput::Open { path: path.into(), with: With::Keys(vec![code.clone()]) });
    }

    fn private(&self) -> Option<(bool, bool)> {
        self.note().private.map(|p| (p.open, p.busy))
    }

    /// The text the file has, opened with `code`.
    fn secret_disk(&self, rel: &str, code: &Secret) -> String {
        let raw = self.disk(rel);
        let p = lock::parts(&raw).unwrap_or_else(|| panic!("not private: {raw}"));
        let text = lock::open(p.block, &With::Keys(vec![code.clone()])).unwrap().0;
        format!("{}{}", p.front, text.as_str())
    }

    /// Nothing the core asked for since the vault was opened, nothing on
    /// the disk and nothing in the corpus has the text.
    fn assert_no_leak(&self) {
        for op in &self.ops {
            assert!(!format!("{op:?}").contains("тайна"), "{op:?}");
        }
        for (path, file) in &self.files {
            assert!(!file.raw.contains("тайна"), "{path}: {}", file.raw);
        }
        assert!(!format!("{:?} {:?} {:?}", self.saves, self.store, self.platform).contains("тайна"));
        assert!(!self.view().corpus.texts().any(|(_, t)| t.contains("тайна")), "in the corpus");
    }

    fn release_locks(&mut self) {
        self.hold_locks = false;
        for mut req in std::mem::take(&mut self.held_locks) {
            let out = req.operation.clone().run();
            let effects = self.core.resolve(&mut req, out).unwrap();
            self.run(effects);
        }
    }
}

#[test]
fn a_note_made_private_is_closed_at_once() {
    let mut shell = private_vault();
    assert_eq!(shell.private(), None);
    let code = shell.protect("Diary.md");
    let n = shell.note();
    assert_eq!((shell.private(), n.text.as_str(), n.unsaved), (Some((false, false)), FRONT, false));
    assert_eq!((n.private.unwrap().kind, n.kind), (Kind::Key, ContentKind::Load));
    let raw = shell.disk("Diary.md");
    assert!(raw.starts_with(&format!("{FRONT}\n```age\n-----BEGIN AGE ENCRYPTED FILE-----\n")) && raw.ends_with("-----END AGE ENCRYPTED FILE-----\n```\n"), "{raw}");
    assert_eq!(shell.secret_disk("Diary.md", &code), note(), "byte for byte");
    shell.assert_no_leak();
    let v = shell.view();
    assert_eq!((v.corpus.text("Diary.md").unwrap().as_str(), v.corpus.private("Diary.md"), v.corpus.private("Old.md")), (FRONT, Some(false), None));

    shell.unlock("Diary.md", &code);
    let n = shell.note();
    assert_eq!((shell.private(), n.text.as_str(), n.unsaved), (Some((true, false)), note().as_str(), false));
    assert_eq!(shell.disk("Diary.md"), raw, "opening writes nothing");
    assert_eq!(shell.view().corpus.private("Diary.md"), Some(true));
    shell.assert_no_leak();
}

#[test]
fn a_password_and_a_wrong_one() {
    let mut shell = private_vault();
    shell.lock(LockInput::Protect { path: "Diary.md".into(), to: To::Password("да".into()) });
    assert_eq!(shell.note().private.unwrap().kind, Kind::Password);
    let open = |p: &str| LockInput::Open { path: "Diary.md".into(), with: With::Password(p.into()) };
    for n in 1..3 {
        shell.lock(open("нет"));
        let p = shell.note().private.unwrap();
        assert_eq!((p.open, p.busy, p.refused, p.refusals), (false, false, Some(Fail::Wrong), n));
    }
    shell.hold_locks = true;
    shell.lock(open("да"));
    assert_eq!(shell.private(), Some((false, true)), "says it's at it");
    assert_eq!(shell.note().private.unwrap().refused, None);
    shell.release_locks();
    assert_eq!((shell.private(), shell.note().text.as_str()), (Some((true, false)), note().as_str()));
}

#[test]
fn an_open_note_is_saved_encrypted() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    shell.unlock("Diary.md", &code);
    let head = |raw: &str| raw.lines().skip_while(|l| !l.starts_with("-----BEGIN")).nth(1).unwrap().to_string();
    let (first, before) = (shell.disk("Diary.md"), head(&shell.disk("Diary.md")));
    let edited = note().replace("раз", "раз и ещё");
    shell.type_text(&edited);
    assert_eq!(shell.secret_disk("Diary.md", &code), edited);
    assert_eq!(head(&shell.disk("Diary.md")), before, "the same key, no password asked for");
    assert_ne!(shell.disk("Diary.md"), first);
    assert!(!shell.note().unsaved);
    // Only the properties: the encrypted text stays as it is.
    let block = |raw: &str| lock::parts(raw).unwrap().block.to_string();
    let was = block(&shell.disk("Diary.md"));
    shell.type_text(&edited.replace("[личное]", "[личное, ещё]"));
    assert_eq!(block(&shell.disk("Diary.md")), was);
    assert!(shell.disk("Diary.md").contains("[личное, ещё]"));
    assert!(shell.view().corpus.text("Diary.md").unwrap().contains("ещё]"));
    shell.assert_no_leak();
}

#[test]
fn it_stays_open_until_it_is_closed() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    shell.unlock("Diary.md", &code);
    shell.turn_to("Other.md");
    assert_eq!(shell.view().corpus.private("Diary.md"), Some(true));
    // It comes back with its text, never without it first.
    shell.hold_locks = true;
    shell.turn_to("Diary.md");
    assert_eq!(shell.note_path().as_deref(), Some("Other.md"), "not shown until its text is there");
    shell.release_locks();
    let n = shell.note();
    assert_eq!((n.path.as_str(), n.text.as_str(), n.private.unwrap().open), ("Diary.md", note().as_str(), true));

    // Closed from the list while another note shows.
    shell.turn_to("Other.md");
    shell.lock(LockInput::Close { path: "Diary.md".into() });
    assert_eq!(shell.view().corpus.private("Diary.md"), Some(false));
    shell.turn_to("Diary.md");
    assert_eq!((shell.private(), shell.note().text.as_str()), (Some((false, false)), FRONT));

    // And closed while it was about to be shown.
    shell.unlock("Diary.md", &code);
    shell.turn_to("Other.md");
    shell.hold_locks = true;
    shell.turn_to("Diary.md");
    shell.lock(LockInput::CloseAll);
    shell.release_locks();
    assert_eq!(shell.private(), Some((false, false)));
    shell.assert_no_leak();
}

#[test]
fn closing_saves_what_was_typed_first() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    shell.unlock("Diary.md", &code);
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    let edited = note().replace("раз", "раз раз");
    shell.type_text(&edited);
    shell.lock(LockInput::Close { path: "Diary.md".into() });
    assert_eq!(shell.private(), Some((true, true)), "not before it is on the disk");
    shell.release();
    assert_eq!((shell.private(), shell.note().text.as_str()), (Some((false, false)), FRONT));
    assert_eq!(shell.secret_disk("Diary.md", &code), edited);
    shell.assert_no_leak();
}

#[test]
fn a_note_no_window_shows_can_be_made_private() {
    let mut shell = private_vault();
    shell.turn_to("Other.md");
    let code = shell.protect("Diary.md");
    assert_eq!(shell.secret_disk("Diary.md", &code), note());
    assert_eq!(shell.view().corpus.private("Diary.md"), Some(false));
    assert_eq!(shell.note_path().as_deref(), Some("Other.md"));
    shell.assert_no_leak();
    // And an ordinary one again: opened and unprotected, one after another.
    shell.unlock("Diary.md", &code);
    shell.lock(LockInput::Unprotect { path: "Diary.md".into() });
    assert_eq!(shell.disk("Diary.md"), note());
    assert_eq!(shell.view().corpus.private("Diary.md"), None);
}

#[test]
fn an_ordinary_note_again_is_what_it_was() {
    let text = note().replace('\n', "\r\n");
    let raw = format!("\u{feff}{text}");
    for raw in [raw.as_str(), "", "только текст", "---\na: 1\n---", "---\na: 1\n---\nбез строки"] {
        let mut shell = Shell::new(&[("N.md", raw)]);
        let code = shell.protect("N.md");
        assert_eq!(shell.private(), Some((false, false)), "{raw:?}");
        assert!(!shell.window().rename_requests > 0);
        shell.unlock("N.md", &code);
        assert_eq!(shell.disk("N.md").contains("\r\n"), raw.contains("\r\n"));
        shell.lock(LockInput::Unprotect { path: "N.md".into() });
        assert_eq!(shell.private(), None);
        // The line break the block needs before it is all that may be new.
        let back = shell.disk("N.md");
        assert!(back == raw || back == format!("{raw}\n"), "{raw:?} came back as {back:?}");
    }
    // Closed, it can't be: nobody has its text.
    let mut shell = private_vault();
    shell.protect("Diary.md");
    let raw = shell.disk("Diary.md");
    shell.lock(LockInput::Unprotect { path: "Diary.md".into() });
    assert_eq!((shell.disk("Diary.md"), shell.private()), (raw, Some((false, false))));
}

#[test]
fn a_change_elsewhere_merges_into_an_open_note() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    shell.unlock("Diary.md", &code);
    let raw = shell.disk("Diary.md");
    let block = lock::parts(&raw).unwrap().block.to_string();
    let (text, key) = lock::open(&block, &With::Keys(vec![code.clone()])).unwrap();
    // Another device, with the same note open, changed the end; here the
    // beginning is being saved.
    let theirs = lock::relock(&text.as_str().replace("три", "три там"), &key).unwrap();
    let theirs = lock::compose(&FRONT.replace("личное", "личное, там"), &theirs);
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    let ours = note().replace("раз", "раз тут");
    shell.type_text(&ours);
    shell.put("/v/Diary.md", &theirs);
    shell.watch(false, &["Diary.md"]);
    shell.release();
    let n = shell.note();
    let both = note().replace("раз", "раз тут").replace("три", "три там").replace("личное", "личное, там");
    assert_eq!((n.text.as_str(), n.kind), (both.as_str(), ContentKind::Edit));
    assert_eq!(apply_edits(&ours, &n.edits), both);
    assert_eq!(shell.secret_disk("Diary.md", &code), both);
    shell.assert_no_leak();
}

#[test]
fn the_copy_of_a_conflict_is_encrypted_too() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    shell.unlock("Diary.md", &code);
    let raw = shell.disk("Diary.md");
    let (text, key) = lock::open(lock::parts(&raw).unwrap().block, &With::Keys(vec![code.clone()])).unwrap();
    let theirs = lock::compose(FRONT, &lock::relock(&text.as_str().replace("раз", "раз там"), &key).unwrap());
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    let ours = note().replace("раз", "раз тут");
    shell.type_text(&ours);
    shell.put("/v/Diary.md", &theirs);
    shell.watch(false, &["Diary.md"]);
    shell.release();
    let copy = shell.files.keys().find(|p| p.contains("(conflict")).expect("a copy").strip_prefix("/v/").unwrap().to_string();
    assert_eq!(shell.disk(&copy), theirs, "as it was");
    assert_eq!(shell.secret_disk("Diary.md", &code), ours);
    assert!(shell.note().banner.is_some());
    shell.assert_no_leak();
    // The other version is taken, and its copy goes.
    shell.send(Event::Editor(shell.note().id, EditorInput::Banner(BannerAction::UseOther)));
    let there = note().replace("раз", "раз там");
    assert_eq!((shell.note().text.as_str(), shell.exists(&copy)), (there.as_str(), false));
    assert_eq!(shell.secret_disk("Diary.md", &code), there);
    shell.assert_no_leak();
}

#[test]
fn a_closed_note_follows_its_file() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    let raw = shell.disk("Diary.md");
    let block = lock::parts(&raw).unwrap().block.to_string();
    // Its properties, here: the block isn't touched.
    let front = FRONT.replace("личное", "личное, тут");
    shell.type_text(&front);
    assert_eq!(shell.disk("Diary.md"), lock::compose(&front, &block));
    // A text typed into a closed note isn't the note's.
    shell.type_text(&format!("{front}\nнечаянно\n"));
    assert_eq!((shell.disk("Diary.md"), shell.note().text.as_str()), (lock::compose(&front, &block), front.as_str()));
    // Its properties and its text, elsewhere.
    let (_, key) = lock::open(&block, &With::Keys(vec![code.clone()])).unwrap();
    let next = lock::relock("\nтайна новая\n", &key).unwrap();
    shell.put("/v/Diary.md", &lock::compose(FRONT, &next));
    shell.watch(false, &["Diary.md"]);
    assert_eq!((shell.note().text.as_str(), shell.private()), (FRONT, Some((false, false))));
    shell.unlock("Diary.md", &code);
    assert_eq!(*shell.note().text, format!("{FRONT}\nтайна новая\n"));
    shell.assert_no_leak();
}

#[test]
fn a_note_is_made_private_or_ordinary_elsewhere() {
    let mut shell = private_vault();
    let (code, public) = lock::new_keys();
    let (block, _) = lock::lock(BODY, &To::Key(public.clone())).unwrap();
    let private = lock::compose(FRONT, &block);
    shell.put("/v/Diary.md", &private);
    shell.watch(false, &["Diary.md"]);
    assert_eq!((shell.note().text.as_str(), shell.private()), (FRONT, Some((false, false))));
    // Encrypted anew while it is open here: this key is of no use.
    shell.unlock("Diary.md", &code);
    let (again, _) = lock::lock(BODY, &To::Key(public)).unwrap();
    shell.put("/v/Diary.md", &lock::compose(FRONT, &again));
    shell.watch(false, &["Diary.md"]);
    assert_eq!((shell.note().text.as_str(), shell.private()), (FRONT, Some((false, false))));
    shell.assert_no_leak();
    for open in [false, true] {
        if open {
            shell.put("/v/Diary.md", &private);
            shell.watch(false, &["Diary.md"]);
            shell.unlock("Diary.md", &code);
            assert_eq!(shell.private(), Some((true, false)));
        }
        shell.put("/v/Diary.md", &note());
        shell.watch(false, &["Diary.md"]);
        assert_eq!((shell.note().text.as_str(), shell.private()), (note().as_str(), None), "open: {open}");
        assert_eq!(shell.disk("Diary.md"), note());
    }
}

/// The editor hands over what it has a moment late, on top of the text it
/// had before.
#[test]
fn what_was_typed_meanwhile_is_kept() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    let closed = shell.note().version;
    shell.unlock("Diary.md", &code);
    let front = FRONT.replace("личное", "личное, тут");
    let id = shell.note().id;
    shell.send(Event::Editor(id, EditorInput::TextChanged { text: front.clone(), seen: closed }));
    let whole = format!("{front}{BODY}");
    let n = shell.note();
    assert_eq!((n.text.as_str(), n.edits_from), (whole.as_str(), closed));
    assert_eq!(apply_edits(&front, &n.edits), whole);
    assert_eq!(shell.secret_disk("Diary.md", &code), whole);
    // Late the other way: the note is closed, the properties count.
    let open = shell.note().version;
    shell.lock(LockInput::Close { path: "Diary.md".into() });
    let closed = shell.note().version;
    let late = format!("{}{BODY}ещё тайна\n", front.replace("тут", "там"));
    shell.send(Event::Editor(id, EditorInput::TextChanged { text: late, seen: open }));
    let n = shell.note();
    assert_eq!(*n.text, front.replace("тут", "там"));
    assert!(n.version > closed && n.kind == ContentKind::Load, "the editor lets go of the text");
    assert_eq!(shell.secret_disk("Diary.md", &code), format!("{}{BODY}", front.replace("тут", "там")));
    shell.assert_no_leak();
}

#[test]
fn renaming_a_note_follows_into_open_private_ones() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    // Closed: the links anyone can read.
    shell.send(Event::Files(FileInput::Rename { path: "Old.md".into(), name: "Новая".into() }));
    let front = FRONT.replace("Old", "Новая");
    assert_eq!(shell.secret_disk("Diary.md", &code), format!("{front}{BODY}"));
    // Open, whether a window shows it or not: all of them.
    shell.unlock("Diary.md", &code);
    for (from, to, shown) in [("Новая", "Old", true), ("Old", "Снова", false)] {
        shell.turn_to(if shown { "Diary.md" } else { "Other.md" });
        shell.send(Event::Files(FileInput::Rename { path: format!("{from}.md"), name: to.into() }));
        let want = note().replace("Old", to);
        assert_eq!(shell.secret_disk("Diary.md", &code), want, "shown: {shown}");
    }
    // It keeps its key where it goes itself.
    shell.send(Event::Files(FileInput::Rename { path: "Diary.md".into(), name: "Дневник".into() }));
    assert_eq!((shell.view().corpus.private("Дневник.md"), shell.view().corpus.private("Diary.md")), (Some(true), None));
    shell.turn_to("Дневник.md");
    assert_eq!(shell.private(), Some((true, false)));
    shell.assert_no_leak();
}

#[test]
fn what_cannot_be_saved_stays_as_it_was() {
    let mut shell = private_vault();
    // Changed by someone while it was being encrypted: read, merged, then private.
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    let code = shell.protect("Diary.md");
    assert_eq!(shell.private(), None);
    let theirs = note().replace("три", "три там");
    shell.put("/v/Diary.md", &theirs);
    shell.release();
    assert_eq!((shell.private(), shell.secret_disk("Diary.md", &code)), (Some((false, false)), theirs));
    shell.assert_no_leak();

    // A key that isn't one: the note is as it was, and says so.
    let mut shell = private_vault();
    shell.lock(LockInput::Protect { path: "Diary.md".into(), to: To::Key("age1нет".into()) });
    assert_eq!((shell.disk("Diary.md"), shell.private()), (note(), None));
    assert!(shell.note().banner.is_some());
}

#[test]
fn quitting_waits_for_the_last_text() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    shell.unlock("Diary.md", &code);
    shell.hold_locks = true;
    let edited = note().replace("раз", "раз, последнее");
    shell.type_text(&edited);
    shell.send(Event::Quitting);
    assert!(!shell.platform.contains(&PlatformOp::Quit));
    shell.release_locks();
    assert!(shell.platform.contains(&PlatformOp::Quit));
    assert_eq!(shell.secret_disk("Diary.md", &code), edited);
    shell.assert_no_leak();
}

#[test]
fn a_deleted_note_is_saved_again_encrypted() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    shell.unlock("Diary.md", &code);
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    let edited = note().replace("раз", "раз опять");
    shell.type_text(&edited);
    shell.files.remove("/v/Diary.md");
    shell.release();
    // Closing would lose the text: it stays where the user sees it.
    shell.lock(LockInput::Close { path: "Diary.md".into() });
    assert_eq!((shell.private(), shell.note().text.as_str()), (Some((true, false)), edited.as_str()));
    shell.send(Event::Editor(shell.note().id, EditorInput::Banner(BannerAction::SaveAgain)));
    assert_eq!(shell.secret_disk("Diary.md", &code), edited);
    shell.assert_no_leak();
}

/// Agents and Shortcuts get what the file shows anyone.
#[test]
fn an_open_note_is_open_for_its_editor_only() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    shell.unlock("Diary.md", &code);
    let n = shell.note();
    shell.send(Event::Editor(n.id, EditorInput::Select { anchor: 0, head: 200 }));
    shell.fake = Some(super::api::FakeShell::default());
    shell.send(Event::Bridge(BridgeEvent::Ready(super::bridge::info(true, true))));
    let ask = |shell: &mut Shell, id: u64, method: &str, params| {
        shell.bridge.clear();
        shell.send(Event::Bridge(BridgeEvent::Request(BridgeRequest { conn: 1, id, method: method.into(), params, remote: false })));
        format!("{:?}", shell.bridge)
    };
    for (id, open) in [(1, true), (2, false)] {
        if !open {
            shell.turn_to("Other.md");
        }
        let said = ask(&mut shell, id, "note.read", json!({ "path": "Diary.md" }));
        assert!(said.contains("личное") && !said.contains("тайна") && !said.contains("BEGIN AGE"), "{said}");
    }
    shell.turn_to("Diary.md");
    let said = ask(&mut shell, 3, "app.state", json!({}));
    assert!(said.contains("Diary.md") && !said.contains("тайна"), "{said}");
}

#[test]
fn trashing_and_another_folder_forget_the_key() {
    let mut shell = private_vault();
    let code = shell.protect("Diary.md");
    shell.unlock("Diary.md", &code);
    let raw = shell.disk("Diary.md");
    shell.send(Event::Files(FileInput::Trash { path: "Diary.md".into() }));
    assert!(!shell.exists("Diary.md"));
    shell.put("/v/Diary.md", &raw);
    shell.watch(true, &["Diary.md"]);
    shell.turn_to("Diary.md");
    assert_eq!(shell.private(), Some((false, false)));
    shell.unlock("Diary.md", &code);
    shell.send(Event::OpenVault { path: "/v".into(), note: Some("/v/Diary.md".into()) });
    assert_eq!((shell.note_path().as_deref(), shell.private()), (Some("Diary.md"), Some((false, false))));
}

/// Another program made the file, with `й` of two letters in its name.
#[test]
fn both_spellings_of_a_name_are_one_note() {
    let (two, one) = ("Се\u{438}\u{306}ф.md", "Сейф.md");
    let text = note();
    let mut shell = Shell::new(&[(two, &text), ("Other.md", "другая\n")]);
    shell.turn_to(one);
    assert_eq!(shell.note().path, two);
    shell.ops.clear();
    let code = shell.protect(one);
    assert_eq!(shell.private(), Some((false, false)));
    assert_eq!(shell.secret_disk(two, &code), text);
    shell.assert_no_leak();
    shell.unlock(one, &code);
    assert_eq!(shell.private(), Some((true, false)));
    shell.lock(LockInput::Close { path: one.into() });
    assert_eq!(shell.private(), Some((false, false)));
}
