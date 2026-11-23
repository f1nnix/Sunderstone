//! Captures (the Shortcuts actions) end to end against the in-memory shell:
//! no window opens and nothing shows unless asked, every request is
//! answered, notes open in an editor get the change as an edit. The clock
//! says 2026-11-23.

use super::*;
use crate::agents::RunState;
use crate::daily::NO_BLOCKS;
use crate::daily::capture::{KEPT, NO_VAULT};

const T: &str = "2026-11-23";
const TEMPLATE: &str = "# {{title}}\n";
const DAY: &str = "daily/2026-11-23/2026-11-23.md";

fn capture_vault() -> Vec<(&'static str, &'static str)> {
    vec![("Welcome.md", "Hello\n"), ("templates/Daily Note Template.md", TEMPLATE)]
}

fn block(name: &str) -> String {
    format!("daily/{T}/{name}.md")
}

impl Shell {
    fn capture(&mut self, request: u64, action: CaptureAction) {
        self.send(Event::Capture { request, action });
    }

    fn captured(&self, request: u64) -> Option<CaptureResult> {
        self.view().captures.iter().find(|r| r.request == request).cloned()
    }

    fn capture_ok(&self, request: u64) -> CaptureResult {
        let r = self.captured(request).unwrap_or_else(|| panic!("no answer to {request}"));
        assert!(r.ok, "{r:?}");
        r
    }

    fn capture_failed(&self, request: u64) -> String {
        let r = self.captured(request).unwrap_or_else(|| panic!("no answer to {request}"));
        assert!(!r.ok, "{r:?}");
        r.message.expect("a reason")
    }

    /// A file outside the vault (what Shortcuts hands over).
    fn outside(&mut self, path: &str, text: &str) {
        self.put(path, text);
    }

    fn creates(&self) -> usize {
        self.ops.iter().filter(|o| matches!(o, FsOp::Create { .. } | FsOp::CreateFolder { .. } | FsOp::CopyIn { .. })).count()
    }
}

fn new_block(text: Option<&str>, files: &[&str], title: Option<&str>, open: bool) -> CaptureAction {
    CaptureAction::NewBlock {
        text: text.map(str::to_string),
        files: files.iter().map(|f| f.to_string()).collect(),
        title: title.map(str::to_string),
        open,
    }
}

fn add(text: Option<&str>, files: &[&str], target: CaptureTarget) -> CaptureAction {
    CaptureAction::AddToToday { text: text.map(str::to_string), files: files.iter().map(|f| f.to_string()).collect(), target }
}

// ----- New Block --------------------------------------------------------------------------

#[test]
fn new_block_writes_a_named_block_with_its_text_and_files_and_shows_nothing() {
    let mut shell = Shell::new(&capture_vault());
    shell.outside("/in/photo.jpg", "JPG");
    let (windows, active) = (shell.view().windows.len(), shell.note_path());
    let version = shell.note().version;

    shell.capture(1, new_block(Some("\r\n\nHello\r\n  world  \n\n"), &["/in/photo.jpg"], Some("Call: Anna #2"), false));
    let r = shell.capture_ok(1);
    let path = block("Call- Anna 2");
    assert_eq!(r.path.as_deref(), Some(path.as_str()));
    assert_eq!(r.link.as_deref(), Some("[[Call- Anna 2]]"));
    assert_eq!(r.paths, [format!("daily/{T}/photo.jpg")]);
    assert_eq!(r.message, None);
    assert_eq!(shell.disk(&path), "---\ntags:\n---\n\nHello\n  world\n\n![[photo.jpg]]\n");
    assert_eq!(shell.disk(&format!("daily/{T}/photo.jpg")), "JPG");
    // Today's note was made from the template, as New Block does.
    assert_eq!(shell.disk(DAY), format!("# {T}\n"));
    // Nothing visible: no window, no notice, the same note, no beep.
    assert_eq!((shell.view().windows.len(), shell.note_path()), (windows, active));
    assert_eq!(shell.note().version, version);
    assert!(shell.notices().is_empty());
    assert!(shell.platform.is_empty(), "{:?}", shell.platform);
    // The tree knows the block at once.
    assert!(shell.view().index.note_exists("Call- Anna 2"));

    // Names as New Block makes them; an empty capture is New Block's block.
    shell.capture(2, new_block(None, &[], None, false));
    shell.capture(3, new_block(Some("   "), &[], Some(" [[ ]] "), false));
    shell.capture(4, new_block(Some("again"), &[], Some("Call: Anna #2"), false));
    assert_eq!(shell.capture_ok(2).path, Some(block("Untitled")));
    assert_eq!(shell.disk(&block("Untitled")), "---\ntags:\n---\n\n");
    assert_eq!(shell.capture_ok(3).path, Some(block("Untitled 1")));
    assert_eq!(shell.capture_ok(4).path, Some(block("Call- Anna 2 1")));
    assert_eq!(shell.capture_ok(4).link.as_deref(), Some("[[Call- Anna 2 1]]"));

    // A file whose name the vault has gets a suffix, so its link finds it.
    shell.outside("/elsewhere/photo.jpg", "OTHER");
    shell.capture(5, new_block(Some("two"), &["/elsewhere/photo.jpg", "/in/photo.jpg"], None, false));
    let r = shell.capture_ok(5);
    assert_eq!(r.paths.len(), 2);
    let names: Vec<&str> = r.paths.iter().map(|p| paths::file_name(p)).collect();
    assert!(names.iter().all(|n| n.starts_with("photo-") && n.ends_with(".jpg")), "{names:?}");
    assert_ne!(names[0], names[1]);
    assert_eq!(shell.disk(&r.paths[0]), "OTHER");
    let text = shell.disk(r.path.as_deref().unwrap());
    assert_eq!(text, format!("---\ntags:\n---\n\ntwo\n\n![[{}]]\n![[{}]]\n", names[0], names[1]));
    assert!(shell.view().windows.iter().all(|w| w.note.as_ref().is_none_or(|n| n.path == "Welcome.md")));
}

#[test]
fn a_block_that_cant_be_filled_isnt_made() {
    let mut shell = Shell::new(&capture_vault());
    shell.capture(1, new_block(Some("x"), &["/in/missing.pdf"], None, false));
    assert_eq!(shell.capture_failed(1), "Couldn’t copy “missing.pdf”: no such file");
    shell.capture(2, new_block(Some("x"), &["relative/file.pdf"], None, false));
    assert_eq!(shell.capture_failed(2), "Couldn’t copy “relative/file.pdf”: not a full path");
    shell.folders.insert("/in/folder".into());
    shell.capture(3, new_block(Some("x"), &["/in/folder"], None, false));
    assert!(shell.capture_failed(3).starts_with("Couldn’t copy “folder”: "));
    assert!(!shell.exists(&block("Untitled")), "no block without its files");
    assert!(shell.notices().is_empty(), "the answer says it, not a notice");
}

#[test]
fn new_block_opens_when_asked_and_answers_once_it_shows() {
    let mut shell = Shell::new(&capture_vault());
    shell.cmd("view.reading");
    // The block's read is slow: no answer until it shows.
    shell.hold = |op| matches!(op, FsOp::Read { path } if path.ends_with("/Idea.md"));
    shell.capture(1, new_block(Some("An idea"), &[], Some("Idea"), true));
    assert_eq!(shell.captured(1), None);
    assert!(shell.exists(&block("Idea")));
    shell.release();
    let r = shell.capture_ok(1);
    assert_eq!(r.path, Some(block("Idea")));
    assert_eq!(shell.note_path(), Some(block("Idea")));
    // In editing, the caret at the end of the text.
    assert!(!shell.window().reading);
    assert_eq!(shell.note().caret, Some(paths::utf16_len("---\ntags:\n---\n\nAn idea\n") as u32));
}

// ----- one file a day -----------------------------------------------------------------------

#[test]
fn blocks_need_a_folder_for_each_day_the_day_note_doesnt() {
    let settings = r#"{"vault": "/v", "daily_format": "YYYY-MM-DD", "daily_folder": "journal"}"#;
    let mut shell = Shell::with(&capture_vault(), &[("settings.json", settings)]);
    shell.outside("/in/scan.pdf", "PDF");
    shell.outside("/in/memo.m4a", "AUDIO");
    let made = shell.creates();
    shell.capture(1, new_block(Some("x"), &[], None, false));
    shell.capture(2, CaptureAction::VoiceNote { audio: "/in/memo.m4a".into(), transcript: None, title: None });
    shell.capture(3, add(Some("x"), &[], CaptureTarget::LastBlock));
    shell.capture(4, add(Some("x"), &[], CaptureTarget::NewBlock));
    for r in 1..=4 {
        assert_eq!(shell.capture_failed(r), NO_BLOCKS, "request {r}");
    }
    assert_eq!(shell.creates(), made, "nothing was made");

    // The day note is there: made from the template, the text added below;
    // files go where attachments of the day note go (next to it).
    shell.capture(5, add(Some("Bought milk"), &["/in/scan.pdf"], CaptureTarget::DayNote));
    let r = shell.capture_ok(5);
    assert_eq!(r.path.as_deref(), Some("journal/2026-11-23.md"));
    assert_eq!(r.link.as_deref(), Some("[[2026-11-23]]"));
    assert_eq!(r.paths, ["journal/scan.pdf"]);
    assert_eq!(shell.disk("journal/2026-11-23.md"), format!("# {T}\n\nBought milk\n\n![[scan.pdf]]\n"));
    // Save to Day Folder: the attachments' folder of the day note.
    shell.send(Event::Settings(SettingsEdit::AttachmentLocation("folder".into())));
    shell.capture(6, CaptureAction::SaveToDayFolder { files: vec!["/in/scan.pdf".into()] });
    let r = shell.capture_ok(6);
    assert_eq!(r.paths.len(), 1);
    assert!(r.paths[0].starts_with("Attachments/scan-"), "{:?}", r.paths);
    assert_eq!(shell.disk(&r.paths[0]), "PDF");
}

// ----- Add to Today ----------------------------------------------------------------------------

#[test]
fn add_to_today_goes_to_the_last_block_the_day_note_or_a_new_block() {
    let mut shell = Shell::new(&capture_vault());
    // No blocks yet: the last block is a new one.
    shell.capture(1, add(Some("first"), &[], CaptureTarget::LastBlock));
    let r = shell.capture_ok(1);
    assert_eq!(r.path, Some(block("Untitled")));
    assert_eq!(shell.disk(&block("Untitled")), "---\ntags:\n---\n\nfirst\n");

    // The block changed last, as Resume Last Block picks it.
    shell.put(&format!("{ROOT}/{}", block("Zebra")), "---\ntags:\n---\n\nzebra");
    shell.put(&format!("{ROOT}/{}", block("Apple")), "---\ntags:\n---\n\napple\n\n\n");
    shell.watch(true, &[&block("Zebra"), &block("Apple")]);
    shell.put(&format!("{ROOT}/{}", block("Untitled")), "---\ntags:\n---\n\nfirst\nedited\n");
    shell.capture(2, add(Some("second"), &[], CaptureTarget::LastBlock));
    assert_eq!(shell.capture_ok(2).path, Some(block("Untitled")));
    assert_eq!(shell.capture_ok(2).link.as_deref(), Some("[[Untitled]]"));
    assert_eq!(shell.disk(&block("Untitled")), "---\ntags:\n---\n\nfirst\nedited\n\nsecond\n");
    shell.put(&format!("{ROOT}/{}", block("Apple")), "---\ntags:\n---\n\napple\n\n\n");
    shell.capture(3, add(Some("third"), &[], CaptureTarget::LastBlock));
    assert_eq!(shell.capture_ok(3).path, Some(block("Apple")));
    assert_eq!(shell.disk(&block("Apple")), "---\ntags:\n---\n\napple\n\nthird\n", "blank lines at the end go");

    // The day note, with a file: into the day's folder.
    shell.outside("/in/receipt.png", "PNG");
    shell.capture(4, add(Some("paid"), &["/in/receipt.png"], CaptureTarget::DayNote));
    let r = shell.capture_ok(4);
    assert_eq!(r.path.as_deref(), Some(DAY));
    assert_eq!(r.link.as_deref(), Some(format!("[[{T}]]").as_str()));
    assert_eq!(r.paths, [format!("daily/{T}/receipt.png")]);
    assert_eq!(shell.disk(DAY), format!("# {T}\n\npaid\n\n![[receipt.png]]\n"));
    // Files alone.
    shell.capture(5, add(None, &["/in/receipt.png"], CaptureTarget::DayNote));
    let name = paths::file_name(&shell.capture_ok(5).paths[0]).to_string();
    assert!(shell.disk(DAY).ends_with(&format!("![[receipt.png]]\n\n![[{name}]]\n")), "{}", shell.disk(DAY));

    // A new block.
    shell.capture(6, add(Some("new one"), &[], CaptureTarget::NewBlock));
    assert_eq!(shell.capture_ok(6).path, Some(block("Untitled 1")));
    assert_eq!(shell.disk(&block("Untitled 1")), "---\ntags:\n---\n\nnew one\n");

    // Nothing to add.
    shell.capture(7, add(Some(" \n "), &[" "], CaptureTarget::DayNote));
    assert_eq!(shell.capture_failed(7), "Nothing to add: no text and no files");
    // Nothing showed all along.
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"));
    assert!(shell.notices().is_empty());
}

#[test]
fn add_to_today_writes_only_over_what_it_read() {
    let mut shell = Shell::new(&capture_vault());
    shell.put(&format!("{ROOT}/{DAY}"), "# Today\nline one\n");
    shell.watch(true, &[DAY]);
    // Someone writes the note between the capture's read and its write.
    shell.hold = |op| matches!(op, FsOp::Write { path, .. } if path.ends_with("2026-11-23.md"));
    shell.capture(1, add(Some("captured"), &[], CaptureTarget::DayNote));
    assert_eq!(shell.captured(1), None, "not written yet");
    shell.put(&format!("{ROOT}/{DAY}"), "# Today\nline one\nline two by an agent\n");
    shell.release();
    shell.capture_ok(1);
    assert_eq!(shell.disk(DAY), "# Today\nline one\nline two by an agent\n\ncaptured\n", "both kept");
    let writes: Vec<&FsOp> = shell.ops.iter().filter(|o| matches!(o, FsOp::Write { .. })).collect();
    assert!(writes.iter().all(|w| matches!(w, FsOp::Write { expect: Some(_), .. })), "compare-and-swap writes only");
    assert_eq!(writes.len(), 2, "read again and written again");
    // A note that isn't UTF-8 is left alone.
    if let Some(f) = shell.files.get_mut(&format!("{ROOT}/{DAY}")) {
        f.lossy = true;
    }
    shell.capture(2, add(Some("more"), &[], CaptureTarget::DayNote));
    assert_eq!(shell.capture_failed(2), "The note isn’t UTF-8 text: Konijn doesn’t write to it");
}

#[test]
fn a_note_open_in_an_editor_gets_the_addition_as_an_edit() {
    let mut shell = Shell::new(&capture_vault());
    shell.cmd("daily.today");
    assert_eq!(shell.note_path().as_deref(), Some(DAY));
    let before = shell.note();
    // The save of the change is slow: the answer waits for it.
    shell.hold = |op| matches!(op, FsOp::Write { .. });
    shell.capture(1, add(Some("from my phone"), &[], CaptureTarget::DayNote));
    let note = shell.note();
    assert_eq!(note.kind, ContentKind::Edit);
    assert_eq!(note.edits_from, before.version);
    assert_eq!(merge::apply_edits(&before.text, &note.edits), format!("# {T}\n\nfrom my phone\n"));
    assert_eq!(note.caret, None, "the caret stays where the user has it");
    assert_eq!(shell.captured(1), None, "not saved yet");
    shell.release();
    let r = shell.capture_ok(1);
    assert_eq!(r.path.as_deref(), Some(DAY));
    assert_eq!(shell.disk(DAY), format!("# {T}\n\nfrom my phone\n"));
    assert!(!shell.ops.iter().any(|o| matches!(o, FsOp::Write { expect: None, .. })));

    // The user typed meanwhile and hadn't handed the text over: their text
    // and the capture both stay.
    let seen = shell.note().version;
    shell.capture(2, add(Some("second"), &[], CaptureTarget::DayNote));
    let id = shell.note().id;
    shell.send(Event::Editor(id, EditorInput::TextChanged { text: format!("# {T} typed\n\nfrom my phone\n"), seen }));
    shell.capture_ok(2);
    assert_eq!(*shell.note().text, format!("# {T} typed\n\nfrom my phone\n\nsecond\n"));
    assert_eq!(shell.disk(DAY), format!("# {T} typed\n\nfrom my phone\n\nsecond\n"));
}

// ----- Save to Day Folder, Add Voice Note, Open Daily Note --------------------------------------

#[test]
fn save_to_day_folder_and_voice_notes() {
    let mut shell = Shell::new(&capture_vault());
    shell.outside("/in/a.pdf", "A");
    shell.outside("/in/b.pdf", "B");
    shell.capture(1, CaptureAction::SaveToDayFolder { files: vec!["/in/a.pdf".into(), "/in/b.pdf".into()] });
    let r = shell.capture_ok(1);
    assert_eq!(r.paths, [format!("daily/{T}/a.pdf"), format!("daily/{T}/b.pdf")]);
    assert_eq!((r.path, r.link.as_deref()), (None, Some("![[a.pdf]]\n![[b.pdf]]")));
    assert!(shell.exists(DAY), "today's note is made too");
    shell.capture(2, CaptureAction::SaveToDayFolder { files: vec![] });
    assert_eq!(shell.capture_failed(2), "No files to save");

    // A voice note: the audio in the day's folder, a block with it and the
    // transcript below.
    shell.outside("/tmp/Recording.m4a", "AUDIO");
    let voice = CaptureAction::VoiceNote {
        audio: "/tmp/Recording.m4a".into(),
        transcript: Some("Remember to call Bob.\n".into()),
        title: Some("Voice 14:32".into()),
    };
    shell.capture(3, voice);
    let r = shell.capture_ok(3);
    assert_eq!(r.path, Some(block("Voice 14-32")));
    assert_eq!(r.link.as_deref(), Some("[[Voice 14-32]]"));
    assert_eq!(r.paths, [format!("daily/{T}/Recording.m4a")]);
    assert_eq!(shell.disk(&block("Voice 14-32")), "---\ntags:\n---\n\n![[Recording.m4a]]\n\nRemember to call Bob.\n");
    assert_eq!(shell.disk(&format!("daily/{T}/Recording.m4a")), "AUDIO");
    // Without a transcript or a title.
    shell.capture(4, CaptureAction::VoiceNote { audio: "/tmp/Recording.m4a".into(), transcript: None, title: None });
    let r = shell.capture_ok(4);
    assert_eq!(r.path, Some(block("Untitled")));
    let name = paths::file_name(&r.paths[0]).to_string();
    assert_ne!(name, "Recording.m4a");
    assert_eq!(shell.disk(&block("Untitled")), format!("---\ntags:\n---\n\n![[{name}]]\n"));
    shell.capture(5, CaptureAction::VoiceNote { audio: " ".into(), transcript: Some("x".into()), title: None });
    assert_eq!(shell.capture_failed(5), "No audio file to add");
    assert_eq!(shell.note_path().as_deref(), Some("Welcome.md"));
}

#[test]
fn open_daily_note_answers_once_the_note_shows() {
    let mut shell = Shell::new(&capture_vault());
    shell.hold = |op| matches!(op, FsOp::Read { path } if path.ends_with("2001-02-03.md"));
    shell.capture(1, CaptureAction::OpenDailyNote { day: Some("2001-02-03".into()) });
    assert_eq!(shell.captured(1), None, "still reading it");
    shell.release();
    let r = shell.capture_ok(1);
    assert_eq!(r.path, Some("daily/2001-02-03/2001-02-03.md".into()));
    assert_eq!(r.link.as_deref(), Some("[[2001-02-03]]"));
    assert_eq!(shell.note_path(), r.path);
    assert_eq!(shell.disk("daily/2001-02-03/2001-02-03.md"), "# 2001-02-03\n");
    // Today, and a day that isn't one.
    shell.capture(2, CaptureAction::OpenDailyNote { day: None });
    assert_eq!(shell.capture_ok(2).path.as_deref(), Some(DAY));
    assert_eq!(shell.note_path().as_deref(), Some(DAY));
    shell.capture(3, CaptureAction::OpenDailyNote { day: Some("tomorrow".into()) });
    assert_eq!(shell.capture_failed(3), "“tomorrow” isn’t a day (YYYY-MM-DD)");
}

// ----- no vault, no window ---------------------------------------------------------------------

#[test]
fn without_a_vault_captures_fail_and_a_vault_on_its_way_is_waited_for() {
    let mut shell = Shell::with(&capture_vault(), &[]);
    assert!(shell.view().vault.is_none());
    shell.capture(1, new_block(Some("x"), &[], None, false));
    shell.capture(2, CaptureAction::OpenDailyNote { day: None });
    assert_eq!(shell.capture_failed(1), NO_VAULT);
    assert_eq!(shell.capture_failed(2), NO_VAULT);
    assert_eq!(NO_VAULT, "Open a vault in Konijn first.");
    assert!(shell.platform.is_empty() && shell.notices().is_empty());

    // Sent at launch, before the settings are read: done once the vault is open.
    let mut shell = Shell::bare(&capture_vault(), &[("settings.json", r#"{"vault": "/v"}"#)]);
    shell.capture(7, add(Some("at launch"), &[], CaptureTarget::DayNote));
    assert_eq!(shell.captured(7), None);
    shell.send(Event::Start { seed: 3, now: time(0) });
    assert_eq!(shell.capture_ok(7).path.as_deref(), Some(DAY));
    assert_eq!(shell.disk(DAY), format!("# {T}\n\nat launch\n"));

    // A vault that doesn't open: the waiting captures fail.
    let mut shell = Shell::bare(&capture_vault(), &[("settings.json", r#"{"vault": "/gone"}"#)]);
    shell.capture(8, new_block(None, &[], None, false));
    shell.send(Event::Start { seed: 3, now: time(0) });
    assert_eq!(shell.capture_failed(8), NO_VAULT);
}

#[test]
fn captures_need_no_note_open() {
    // A vault with no notes: the window shows nothing, there is no editor.
    let mut shell = Shell::new(&[("img.png", "PNG")]);
    assert!(shell.window().note.is_none());
    shell.capture(1, add(Some("first words"), &[], CaptureTarget::DayNote));
    assert_eq!(shell.capture_ok(1).path.as_deref(), Some(DAY));
    assert_eq!(shell.disk(DAY), "first words\n", "no template: an empty note, then the text");
    shell.capture(2, new_block(Some("a block"), &[], None, false));
    assert_eq!(shell.disk(&block("Untitled")), "---\ntags:\n---\n\na block\n");
    assert!(shell.window().note.is_none(), "still nothing open");
    assert_eq!(shell.view().windows.len(), 1);
}

#[test]
fn captures_use_the_vaults_daily_notes_plugin_settings() {
    let plugin = r#"{"folder": "journal", "format": "YYYY/MM-DD/YYYY-MM-DD"}"#;
    let mut files = capture_vault();
    files.push((".konijn/plugins/daily-notes/settings.json", plugin));
    let mut shell = Shell::bare(&files, &[("settings.json", r#"{"vault": "/v"}"#)]);
    // The plugin's settings are slow to read; a capture right after launch waits.
    shell.hold = |op| matches!(op, FsOp::Read { path } if path.contains("/.konijn/plugins/"));
    shell.send(Event::Start { seed: 3, now: time(0) });
    shell.capture(1, new_block(Some("x"), &[], None, false));
    assert_eq!(shell.captured(1), None);
    shell.release();
    assert_eq!(shell.capture_ok(1).path.as_deref(), Some("journal/2026/11-23/Untitled.md"));
}

#[test]
fn the_view_keeps_the_last_answers() {
    let mut shell = Shell::with(&[], &[]);
    for r in 1..=20 {
        shell.capture(r, CaptureAction::OpenDailyNote { day: None });
    }
    let kept: Vec<u64> = shell.view().captures.iter().map(|r| r.request).collect();
    assert_eq!(kept, (5..=20).collect::<Vec<_>>());
    assert_eq!(kept.len(), KEPT);
    // The same request again: its new answer replaces the old.
    shell.capture(20, CaptureAction::OpenDailyNote { day: None });
    assert_eq!(shell.view().captures.iter().filter(|r| r.request == 20).count(), 1);
    assert_eq!(shell.view().captures.last().map(|r| r.request), Some(20));
}

#[test]
fn another_vault_fails_the_capture_under_way_and_runs_the_next() {
    let mut shell = Shell::new(&capture_vault());
    shell.outside("/in/a.pdf", "A");
    shell.hold = |op| matches!(op, FsOp::CopyIn { .. });
    shell.capture(1, new_block(Some("x"), &["/in/a.pdf"], None, false));
    shell.capture(2, add(Some("in the new vault"), &[], CaptureTarget::DayNote));
    shell.hold = never;
    shell.folders.insert("/w".into());
    shell.put("/w/a.md", "a\n");
    shell.send(Event::OpenVault { path: "/w".into(), note: None });
    assert_eq!(shell.capture_failed(1), "Another vault opened meanwhile.");
    assert_eq!(shell.capture_ok(2).path.as_deref(), Some(DAY));
    assert!(shell.files.contains_key(&format!("/w/{DAY}")));
}

// ----- agents a Shortcut waits for --------------------------------------------------------------

#[test]
fn a_numbered_agent_run_carries_its_number_to_its_result() {
    let mut shell = Shell::new(&capture_vault());
    let start = |folder: Option<&str>, prompt: Option<&str>, request| AgentInput::Start {
        folder: folder.map(str::to_string),
        skill: None,
        prompt: prompt.map(str::to_string),
        note: None,
        request,
    };
    shell.send(Event::Agent(start(None, Some("Summarize today"), Some(41))));
    let run = shell.view().runs.iter().find(|r| r.request == Some(41)).cloned().expect("the run");
    assert_eq!(run.state, RunState::Starting);
    let mut effects = Vec::new();
    if let Some((_, req)) = shell.agent_runs.iter_mut().find(|(r, _)| *r == run.id.0) {
        effects.extend(shell.core.resolve(req, AgentEvent::Started { pid: 9 }).unwrap());
        for line in crate::agents::stream::tests::RUN.lines() {
            effects.extend(shell.core.resolve(req, AgentEvent::Line(line.into())).unwrap());
        }
        effects.extend(shell.core.resolve(req, AgentEvent::Exited { code: Some(0) }).unwrap());
    }
    shell.run(effects);
    let run = shell.view().runs.iter().find(|r| r.request == Some(41)).cloned().unwrap();
    assert_eq!(run.state, RunState::Done { ok: true });
    assert_eq!(run.result.as_deref(), Some("Ticked “call Bob” and made a day pane."));

    // A numbered start that can't run still answers: a failed run.
    shell.send(Event::Agent(start(Some("nowhere"), Some("x"), Some(42))));
    shell.send(Event::Agent(start(None, Some("  "), Some(43))));
    let state = |r: u64| shell.view().runs.iter().find(|x| x.request == Some(r)).map(|x| x.state.clone());
    assert_eq!(state(42), Some(RunState::Failed { message: "There’s no folder “nowhere” in the vault".into() }));
    assert_eq!(state(43), Some(RunState::Failed { message: "Say what the agent should do: a prompt or a skill".into() }));
    assert!(shell.notices().is_empty() && !shell.platform.contains(&PlatformOp::Beep));
    let mut shell = Shell::with(&[], &[]);
    shell.send(Event::Agent(start(None, Some("x"), Some(44))));
    let run = shell.view().runs.first().cloned().unwrap();
    assert_eq!((run.request, run.state), (Some(44), RunState::Failed { message: NO_VAULT.into() }));
}
