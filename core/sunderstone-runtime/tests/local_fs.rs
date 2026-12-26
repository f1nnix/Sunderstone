//! The local file executor on temporary folders: what `FsOp`s do on disk.

use std::fs;
use std::os::unix::fs::{MetadataExt, PermissionsExt, symlink};
use std::path::{Path, PathBuf};

use sunderstone_app::{FsOp, FsOutput, PaneEntry, ScanEntry, Stamp, TextFormat};
use sunderstone_runtime::{FileSystem, LocalFs};

struct Dir {
    _tmp: tempfile::TempDir,
    root: PathBuf,
}

impl Dir {
    fn new() -> Dir {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().join("vault");
        fs::create_dir(&root).unwrap();
        Dir { _tmp: tmp, root }
    }

    fn path(&self, rel: &str) -> PathBuf {
        self.root.join(rel)
    }

    fn s(&self, rel: &str) -> String {
        self.path(rel).to_str().unwrap().to_string()
    }

    fn write(&self, rel: &str, bytes: impl AsRef<[u8]>) {
        let path = self.path(rel);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, bytes).unwrap();
    }

    fn names(&self, rel: &str) -> Vec<String> {
        let mut names: Vec<String> = fs::read_dir(self.path(rel))
            .unwrap()
            .map(|e| e.unwrap().file_name().into_string().unwrap())
            .collect();
        names.sort();
        names
    }
}

fn run(op: FsOp) -> FsOutput {
    LocalFs.execute(op)
}

fn stat(path: &str) -> Stamp {
    match run(FsOp::Stat { path: path.into() }) {
        FsOutput::Stat(stamp) => stamp,
        other => panic!("stat {path}: {other:?}"),
    }
}

fn rels(entries: &[ScanEntry]) -> Vec<(&str, bool)> {
    entries.iter().map(|e| (e.rel.as_str(), e.folder)).collect()
}

// ----- scan ------------------------------------------------------------------------

#[test]
fn scan_lists_visible_files_and_folders() {
    let d = Dir::new();
    d.write("b.md", "");
    d.write("a.md", "");
    d.write("image.png", "");
    d.write("Notes/c.md", "");
    d.write("Notes/Deep/d.md", "");
    d.write(".hidden.md", "");
    d.write(".obsidian/app.json", "");
    d.write("node_modules/x/index.js", "");
    d.write("Notes/.git/HEAD", "");
    let FsOutput::Scanned(entries) = run(FsOp::Scan { root: d.s("") }) else { panic!() };
    assert_eq!(
        rels(&entries),
        [
            ("Notes", true),
            ("Notes/Deep", true),
            ("Notes/Deep/d.md", false),
            ("Notes/c.md", false),
            ("a.md", false),
            ("b.md", false),
            ("image.png", false),
        ]
    );
    let a = entries.iter().find(|e| e.rel == "a.md").unwrap();
    assert_eq!(a.id, stat(&d.s("a.md")).id);
}

#[test]
fn panes_are_found_in_every_visible_folder() {
    let d = Dir::new();
    d.write(".sunderstone/panes/Today.md", "today");
    d.write(".sunderstone/panes/notes.txt", "");
    d.write(".sunderstone/panes/.Today.md.sunderstone-1-2.tmp", "");
    d.write(".sunderstone/panes/Deep/x.md", "");
    d.write(".sunderstone/plugins/daily-notes/settings.json", "{}");
    d.write("job/.sunderstone/panes/Run.MD", "run");
    d.write("job/Deep/.sunderstone/panes/deep.md", "deep");
    d.write("job/note.md", "");
    d.write(".hidden/.sunderstone/panes/no.md", "");
    d.write("node_modules/.sunderstone/panes/no.md", "");
    // A pane linked from elsewhere is followed; a linked folder isn't.
    let outside = d._tmp.path().join("outside");
    fs::create_dir_all(outside.join(".sunderstone/panes")).unwrap();
    fs::write(outside.join("linked.md"), "linked").unwrap();
    fs::write(outside.join(".sunderstone/panes/far.md"), "far").unwrap();
    symlink(outside.join("linked.md"), d.path(".sunderstone/panes/linked.md")).unwrap();
    symlink(&outside, d.path("linked folder")).unwrap();
    let FsOutput::Panes(mut entries) = run(FsOp::ScanPanes { root: d.s("") }) else { panic!() };
    entries.sort_by(|a, b| a.rel.cmp(&b.rel));
    let rels: Vec<&str> = entries.iter().map(|e| e.rel.as_str()).collect();
    assert_eq!(rels, [".sunderstone/panes/Today.md", ".sunderstone/panes/linked.md", "job/.sunderstone/panes/Run.MD", "job/Deep/.sunderstone/panes/deep.md"]);
    let today: &PaneEntry = &entries[0];
    assert_eq!(today.stamp, stat(&d.s(".sunderstone/panes/Today.md")));
    assert_eq!(entries[1].stamp.len, 6, "the link's target");
    // A vault without panes has none; a missing one is not found.
    let empty = Dir::new();
    assert_eq!(run(FsOp::ScanPanes { root: empty.s("") }), FsOutput::Panes(Vec::new()));
    assert_eq!(run(FsOp::ScanPanes { root: empty.s("nope") }), FsOutput::NotFound);
}

#[test]
fn skills_are_found_with_the_panes() {
    let d = Dir::new();
    d.write(".claude/skills/day-picture/SKILL.md", "---\nname: day-picture\n---\n");
    d.write(".claude/skills/day-picture/reference.md", "");
    d.write(".claude/skills/.draft/SKILL.md", "");
    d.write(".claude/skills/empty/notes.md", "");
    d.write(".claude/settings.json", "{}");
    d.write("job/.claude/skills/review/SKILL.md", "review");
    d.write(".hidden/.claude/skills/no/SKILL.md", "");
    // A skill linked from elsewhere is followed.
    let outside = d._tmp.path().join("shared-skill");
    fs::create_dir_all(&outside).unwrap();
    fs::write(outside.join("SKILL.md"), "shared").unwrap();
    symlink(&outside, d.path("job/.claude/skills/shared")).unwrap();
    d.write("job/.sunderstone/panes/run.md", "run");
    let FsOutput::Panes(mut entries) = run(FsOp::ScanPanes { root: d.s("") }) else { panic!() };
    entries.sort_by(|a, b| a.rel.cmp(&b.rel));
    let rels: Vec<&str> = entries.iter().map(|e| e.rel.as_str()).collect();
    assert_eq!(
        rels,
        [".claude/skills/day-picture/SKILL.md", "job/.claude/skills/review/SKILL.md", "job/.claude/skills/shared/SKILL.md", "job/.sunderstone/panes/run.md"]
    );
    assert_eq!(entries[1].stamp, stat(&d.s("job/.claude/skills/review/SKILL.md")));
}

#[test]
fn folder_scripts_are_found_with_the_panes() {
    let d = Dir::new();
    d.write(".sunderstone/scripts/hello.sh", "#!/bin/sh\necho hi\n");
    d.write(".sunderstone/scripts/noext", "echo");
    d.write(".sunderstone/scripts/.hello.sh.swp", "");
    d.write(".sunderstone/scripts/lib/util.sh", "");
    d.write("job/.sunderstone/scripts/build.py", "print()");
    d.write(".hidden/.sunderstone/scripts/no.sh", "");
    // A script linked from elsewhere is followed.
    let outside = d._tmp.path().join("shared.sh");
    fs::write(&outside, "echo shared").unwrap();
    symlink(&outside, d.path("job/.sunderstone/scripts/shared.sh")).unwrap();
    let FsOutput::Panes(mut entries) = run(FsOp::ScanPanes { root: d.s("") }) else { panic!() };
    entries.sort_by(|a, b| a.rel.cmp(&b.rel));
    let rels: Vec<&str> = entries.iter().map(|e| e.rel.as_str()).collect();
    assert_eq!(rels, [".sunderstone/scripts/hello.sh", ".sunderstone/scripts/noext", "job/.sunderstone/scripts/build.py", "job/.sunderstone/scripts/shared.sh"]);
    assert_eq!(entries[0].stamp, stat(&d.s(".sunderstone/scripts/hello.sh")));
    assert_eq!(entries[3].stamp.len, 11, "the link's target");
}

#[test]
fn scan_follows_symlinked_files_but_not_folders() {
    let d = Dir::new();
    let outside = d._tmp.path().join("outside");
    fs::create_dir_all(outside.join("folder")).unwrap();
    fs::write(outside.join("note.md"), "x").unwrap();
    fs::write(outside.join("folder/inner.md"), "y").unwrap();
    symlink(outside.join("note.md"), d.path("linked.md")).unwrap();
    symlink(outside.join("folder"), d.path("linked folder")).unwrap();
    symlink(d.path("missing.md"), d.path("dangling.md")).unwrap();
    // A cycle: the vault inside itself.
    symlink(&d.root, d.path("loop")).unwrap();
    let FsOutput::Scanned(entries) = run(FsOp::Scan { root: d.s("") }) else { panic!() };
    assert_eq!(rels(&entries), [("linked.md", false)]);
    // The identity is the target's.
    assert_eq!(entries[0].id.ino, fs::metadata(outside.join("note.md")).unwrap().ino());
}

#[test]
fn scan_skips_an_unreadable_folder_but_lists_it() {
    let d = Dir::new();
    d.write("Locked/secret.md", "");
    d.write("open.md", "");
    fs::set_permissions(d.path("Locked"), fs::Permissions::from_mode(0o000)).unwrap();
    let readable_anyway = fs::read_dir(d.path("Locked")).is_ok(); // running as root
    let out = run(FsOp::Scan { root: d.s("") });
    fs::set_permissions(d.path("Locked"), fs::Permissions::from_mode(0o755)).unwrap();
    let FsOutput::Scanned(entries) = out else { panic!("{out:?}") };
    if !readable_anyway {
        assert_eq!(rels(&entries), [("Locked", true), ("open.md", false)]);
    }
}

#[test]
fn scan_of_an_unreadable_or_missing_root_fails() {
    let d = Dir::new();
    assert!(matches!(run(FsOp::Scan { root: d.s("nope") }), FsOutput::Failed(_)));
    fs::set_permissions(&d.root, fs::Permissions::from_mode(0o000)).unwrap();
    let readable_anyway = fs::read_dir(&d.root).is_ok();
    let out = run(FsOp::Scan { root: d.s("") });
    fs::set_permissions(&d.root, fs::Permissions::from_mode(0o755)).unwrap();
    if !readable_anyway {
        assert!(matches!(out, FsOutput::Failed(ref m) if m.contains("Permission denied")), "{out:?}");
    }
}

// ----- read and write ---------------------------------------------------------------

#[test]
fn bom_and_crlf_survive_a_round_trip() {
    let d = Dir::new();
    let bytes = b"\xEF\xBB\xBF# Title\r\n\r\nBody\r\n";
    d.write("a.md", bytes);
    let FsOutput::Read(note) = run(FsOp::Read { path: d.s("a.md") }) else { panic!() };
    assert_eq!(note.text, "# Title\n\nBody\n");
    assert_eq!(note.format, TextFormat { bom: true, crlf: true });
    assert!(!note.lossy);
    assert_eq!(note.stamp, stat(&d.s("a.md")));

    let out = run(FsOp::Write {
        path: d.s("a.md"),
        text: format!("{}More\n", note.text),
        format: note.format,
        expect: Some(note.stamp),
    });
    let FsOutput::Written(stamp) = out else { panic!("{out:?}") };
    assert_eq!(fs::read(d.path("a.md")).unwrap(), b"\xEF\xBB\xBF# Title\r\n\r\nBody\r\nMore\r\n");
    assert_eq!(stamp, stat(&d.s("a.md")));
}

#[test]
fn plain_text_stays_plain() {
    let d = Dir::new();
    d.write("a.md", "one\ntwo");
    let FsOutput::Read(note) = run(FsOp::Read { path: d.s("a.md") }) else { panic!() };
    assert_eq!(note.format, TextFormat::default());
    run(FsOp::Write {
        path: d.s("a.md"),
        text: note.text,
        format: note.format,
        expect: None,
    });
    assert_eq!(fs::read(d.path("a.md")).unwrap(), b"one\ntwo");
}

#[test]
fn invalid_utf8_reads_as_lossy() {
    let d = Dir::new();
    d.write("latin1.md", b"caf\xE9\n");
    let FsOutput::Read(note) = run(FsOp::Read { path: d.s("latin1.md") }) else { panic!() };
    assert!(note.lossy);
    assert_eq!(note.text, "caf\u{FFFD}\n");
}

#[test]
fn reading_a_missing_file_is_not_found() {
    let d = Dir::new();
    assert_eq!(run(FsOp::Read { path: d.s("nope.md") }), FsOutput::NotFound);
    assert!(matches!(run(FsOp::Read { path: d.s("") }), FsOutput::Failed(_)));
}

#[test]
fn a_write_with_a_stale_stamp_changes_nothing() {
    let d = Dir::new();
    d.write("a.md", "old");
    let before = stat(&d.s("a.md"));
    // Another program writes the note.
    std::thread::sleep(std::time::Duration::from_millis(10));
    d.write("a.md", "theirs!");
    let now = stat(&d.s("a.md"));
    assert_ne!(before, now);
    let out = run(FsOp::Write {
        path: d.s("a.md"),
        text: "mine".into(),
        format: TextFormat::default(),
        expect: Some(before),
    });
    assert_eq!(out, FsOutput::Changed(Some(now)));
    assert_eq!(fs::read_to_string(d.path("a.md")).unwrap(), "theirs!");

    // Gone since.
    fs::remove_file(d.path("a.md")).unwrap();
    let out = run(FsOp::Write {
        path: d.s("a.md"),
        text: "mine".into(),
        format: TextFormat::default(),
        expect: Some(now),
    });
    assert_eq!(out, FsOutput::Changed(None));
    assert!(!d.path("a.md").exists());
}

#[test]
fn a_write_without_expect_creates_the_file() {
    let d = Dir::new();
    let out = run(FsOp::Write {
        path: d.s("new.md"),
        text: "hello".into(),
        format: TextFormat::default(),
        expect: None,
    });
    assert!(matches!(out, FsOutput::Written(_)));
    assert_eq!(fs::read_to_string(d.path("new.md")).unwrap(), "hello");
    assert_eq!(d.names(""), ["new.md"], "no temporary file is left");
}

#[test]
fn a_write_keeps_permissions_and_the_creation_date() {
    let d = Dir::new();
    d.write("a.md", "old");
    fs::set_permissions(d.path("a.md"), fs::Permissions::from_mode(0o600)).unwrap();
    let created = fs::metadata(d.path("a.md")).unwrap().created().ok();
    std::thread::sleep(std::time::Duration::from_millis(20));
    run(FsOp::Write {
        path: d.s("a.md"),
        text: "new".into(),
        format: TextFormat::default(),
        expect: None,
    });
    let meta = fs::metadata(d.path("a.md")).unwrap();
    assert_eq!(meta.permissions().mode() & 0o777, 0o600);
    if cfg!(target_vendor = "apple") {
        assert_eq!(meta.created().ok(), created);
    }
    assert_eq!(fs::read_to_string(d.path("a.md")).unwrap(), "new");
}

#[cfg(target_vendor = "apple")]
#[test]
fn a_write_keeps_extended_attributes() {
    let d = Dir::new();
    d.write("a.md", "old");
    let ok = std::process::Command::new("xattr")
        .args(["-w", "com.sunderstone.test", "kept"])
        .arg(d.path("a.md"))
        .status()
        .is_ok_and(|s| s.success());
    if !ok {
        return;
    }
    run(FsOp::Write {
        path: d.s("a.md"),
        text: "new".into(),
        format: TextFormat::default(),
        expect: None,
    });
    let out = std::process::Command::new("xattr")
        .args(["-p", "com.sunderstone.test"])
        .arg(d.path("a.md"))
        .output()
        .unwrap();
    assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "kept");
}

#[test]
fn a_symlinked_note_is_written_where_it_points() {
    let d = Dir::new();
    let target = d._tmp.path().join("real.md");
    fs::write(&target, "old").unwrap();
    symlink(&target, d.path("link.md")).unwrap();
    let out = run(FsOp::Write {
        path: d.s("link.md"),
        text: "new".into(),
        format: TextFormat::default(),
        expect: Some(stat(&d.s("link.md"))),
    });
    assert!(matches!(out, FsOutput::Written(_)), "{out:?}");
    assert!(fs::symlink_metadata(d.path("link.md")).unwrap().file_type().is_symlink());
    assert_eq!(fs::read_to_string(&target).unwrap(), "new");
}

#[test]
fn a_write_into_a_missing_folder_fails() {
    let d = Dir::new();
    let out = run(FsOp::Write {
        path: d.s("nope/a.md"),
        text: "x".into(),
        format: TextFormat::default(),
        expect: None,
    });
    assert!(matches!(out, FsOutput::Failed(_)), "{out:?}");
}

// ----- create -------------------------------------------------------------------------

fn created(out: FsOutput) -> String {
    match out {
        FsOutput::Created { path, stamp } => {
            assert_eq!(stamp, stat(&path));
            Path::new(&path).file_name().unwrap().to_str().unwrap().to_string()
        }
        other => panic!("{other:?}"),
    }
}

#[test]
fn create_picks_the_first_free_name() {
    let d = Dir::new();
    let create = || {
        run(FsOp::Create {
            dir: d.s(""),
            base: "Untitled".into(),
            ext: "md".into(),
            text: "# New\n".into(),
        })
    };
    assert_eq!(created(create()), "Untitled.md");
    assert_eq!(created(create()), "Untitled 1.md");
    fs::remove_file(d.path("Untitled.md")).unwrap();
    assert_eq!(created(create()), "Untitled.md");
    assert_eq!(created(create()), "Untitled 2.md");
    assert_eq!(fs::read_to_string(d.path("Untitled 2.md")).unwrap(), "# New\n");
}

#[test]
fn create_folder_picks_the_first_free_name() {
    let d = Dir::new();
    let create = || {
        run(FsOp::CreateFolder {
            dir: d.s(""),
            base: "Untitled folder".into(),
        })
    };
    assert_eq!(created(create()), "Untitled folder");
    assert_eq!(created(create()), "Untitled folder 1");
    assert!(d.path("Untitled folder 1").is_dir());
}

#[test]
fn create_refuses_names_that_leave_the_folder() {
    let d = Dir::new();
    let out = run(FsOp::Create {
        dir: d.s(""),
        base: "../escape".into(),
        ext: "md".into(),
        text: String::new(),
    });
    assert!(matches!(out, FsOutput::Failed(_)), "{out:?}");
    assert!(d.names("").is_empty());
}

#[test]
fn many_creates_at_once_get_different_names() {
    let d = Dir::new();
    let dir = d.s("");
    let names: Vec<String> = std::thread::scope(|s| {
        let handles: Vec<_> = (0..8)
            .map(|_| {
                let dir = dir.clone();
                s.spawn(move || {
                    created(run(FsOp::Create {
                        dir,
                        base: "Untitled".into(),
                        ext: "md".into(),
                        text: String::new(),
                    }))
                })
            })
            .collect();
        handles.into_iter().map(|h| h.join().unwrap()).collect()
    });
    let mut unique = names.clone();
    unique.sort();
    unique.dedup();
    assert_eq!(unique.len(), 8, "{names:?}");
}

// ----- rename -------------------------------------------------------------------------

#[test]
fn rename_moves_a_file() {
    let d = Dir::new();
    d.write("a.md", "x");
    fs::create_dir(d.path("Sub")).unwrap();
    assert_eq!(run(FsOp::Rename { from: d.s("a.md"), to: d.s("Sub/b.md") }), FsOutput::Renamed);
    assert_eq!(fs::read_to_string(d.path("Sub/b.md")).unwrap(), "x");
    assert!(!d.path("a.md").exists());
}

#[test]
fn rename_onto_another_file_is_refused() {
    let d = Dir::new();
    d.write("a.md", "a");
    d.write("b.md", "b");
    assert_eq!(run(FsOp::Rename { from: d.s("a.md"), to: d.s("b.md") }), FsOutput::Exists);
    assert_eq!(fs::read_to_string(d.path("a.md")).unwrap(), "a");
    assert_eq!(fs::read_to_string(d.path("b.md")).unwrap(), "b");
}

#[test]
fn a_case_only_rename_is_allowed() {
    let d = Dir::new();
    d.write("note.md", "x");
    assert_eq!(run(FsOp::Rename { from: d.s("note.md"), to: d.s("Note.md") }), FsOutput::Renamed);
    assert_eq!(d.names(""), ["Note.md"]);
}

#[test]
fn a_case_only_rename_of_a_folder_is_allowed() {
    let d = Dir::new();
    d.write("notes/a.md", "x");
    assert_eq!(run(FsOp::Rename { from: d.s("notes"), to: d.s("Notes") }), FsOutput::Renamed);
    assert_eq!(d.names(""), ["Notes"]);
    assert_eq!(d.names("Notes"), ["a.md"]);
}

#[test]
fn renaming_a_missing_file_is_not_found() {
    let d = Dir::new();
    assert_eq!(run(FsOp::Rename { from: d.s("a.md"), to: d.s("b.md") }), FsOutput::NotFound);
}

#[test]
fn renaming_to_itself_does_nothing() {
    let d = Dir::new();
    d.write("a.md", "x");
    assert_eq!(run(FsOp::Rename { from: d.s("a.md"), to: d.s("a.md") }), FsOutput::Renamed);
    assert_eq!(d.names(""), ["a.md"]);
}

// ----- stat and trash -----------------------------------------------------------------

#[test]
fn stat_follows_the_file() {
    let d = Dir::new();
    d.write("a.md", "12345");
    let stamp = stat(&d.s("a.md"));
    assert_eq!(stamp.len, 5);
    assert_eq!(stamp.id.ino, fs::metadata(d.path("a.md")).unwrap().ino());
    assert_eq!(run(FsOp::Stat { path: d.s("b.md") }), FsOutput::NotFound);
}

#[test]
fn a_writer_that_puts_the_mtime_back_still_changes_the_stamp() {
    let d = Dir::new();
    d.write("a.md", "12345");
    let path = d.path("a.md");
    let before = stat(&d.s("a.md"));
    let mtime = fs::metadata(&path).unwrap().modified().unwrap();
    std::thread::sleep(std::time::Duration::from_millis(20));
    // Same length, and the old modification time put back (rsync -t).
    fs::write(&path, "54321").unwrap();
    fs::File::options().write(true).open(&path).unwrap().set_modified(mtime).unwrap();
    let after = stat(&d.s("a.md"));
    assert_eq!((after.len, after.mtime_ns, after.id), (before.len, before.mtime_ns, before.id));
    assert_ne!(after.ctime_ns, before.ctime_ns);
    assert_ne!(after, before, "the change time tells");
    let meta = fs::metadata(&path).unwrap();
    assert_eq!(after.ctime_ns, i128::from(meta.ctime()) * 1_000_000_000 + i128::from(meta.ctime_nsec()));
}

#[test]
fn scan_tells_when_files_were_made() {
    let d = Dir::new();
    d.write("first.md", "");
    std::thread::sleep(std::time::Duration::from_millis(20));
    d.write("Folder/second.md", "");
    let FsOutput::Scanned(entries) = run(FsOp::Scan { root: d.s("") }) else { panic!() };
    let birth = |rel: &str| entries.iter().find(|e| e.rel == rel).unwrap().birth_ns;
    match fs::metadata(d.path("first.md")).unwrap().created() {
        Ok(created) => {
            let ns = created.duration_since(std::time::UNIX_EPOCH).unwrap().as_nanos() as i128;
            assert_eq!(birth("first.md"), Some(ns));
            assert!(birth("first.md") < birth("Folder/second.md"));
            assert!(birth("Folder").is_some());
        }
        // No creation times here (some Linux file systems).
        Err(_) => assert_eq!(birth("first.md"), None),
    }
    // A write keeps it (the replaced file gets the old one's on Apple platforms).
    let before = birth("first.md");
    run(FsOp::Write { path: d.s("first.md"), text: "new".into(), format: TextFormat::default(), expect: None });
    let FsOutput::Scanned(entries) = run(FsOp::Scan { root: d.s("") }) else { panic!() };
    if cfg!(target_vendor = "apple") {
        assert_eq!(entries.iter().find(|e| e.rel == "first.md").unwrap().birth_ns, before);
    }
}

#[test]
fn trashing_a_missing_file_is_not_found() {
    let d = Dir::new();
    assert_eq!(run(FsOp::Trash { path: d.s("nope.md") }), FsOutput::NotFound);
}

/// Moves a temporary file to the user's real Trash: run with `--ignored`.
#[test]
#[ignore = "puts a file in the user's Trash"]
fn trash_moves_a_file_to_the_trash() {
    let d = Dir::new();
    d.write("sunderstone-runtime-trash-test.md", "bye");
    assert_eq!(run(FsOp::Trash { path: d.s("sunderstone-runtime-trash-test.md") }), FsOutput::Trashed);
    assert!(!d.path("sunderstone-runtime-trash-test.md").exists());
}

// ----- attachments ---------------------------------------------------------------------

#[test]
fn copy_in_keeps_the_name_or_adds_a_suffix() {
    let d = Dir::new();
    let photo = d._tmp.path().join("photo.jpg");
    fs::write(&photo, b"jpeg").unwrap();
    let copy = |name: &str| {
        run(FsOp::CopyIn {
            src: photo.to_str().unwrap().into(),
            dir: d.s("Attachments/Deep"),
            name: name.into(),
        })
    };
    // The folder is made; an empty name is the source's.
    assert_eq!(created(copy("")), "photo.jpg");
    let second = created(copy("photo.jpg"));
    assert!(second.starts_with("photo-") && second.ends_with(".jpg") && second.len() == "photo-xxxxxx.jpg".len(), "{second}");
    assert_eq!(fs::read(d.path("Attachments/Deep").join(&second)).unwrap(), b"jpeg");
    // The name the core chose.
    assert_eq!(created(copy("photo-core12.jpg")), "photo-core12.jpg");
    assert_eq!(
        run(FsOp::CopyIn {
            src: d._tmp.path().join("missing.png").to_str().unwrap().into(),
            dir: d.s(""),
            name: String::new(),
        }),
        FsOutput::NotFound
    );
    // A folder is not copied.
    assert!(matches!(
        run(FsOp::CopyIn { src: d.s("Attachments"), dir: d.s(""), name: String::new() }),
        FsOutput::Failed(m) if m.contains("not a file")
    ));
}

#[test]
fn write_bytes_stores_a_pasted_image() {
    let d = Dir::new();
    let paste = || {
        run(FsOp::WriteBytes {
            dir: d.s(""),
            base: "Pasted image 20261123120000".into(),
            ext: "png".into(),
            bytes: vec![0x89, b'P', b'N', b'G'],
        })
    };
    assert_eq!(created(paste()), "Pasted image 20261123120000.png");
    let second = created(paste());
    assert!(second.starts_with("Pasted image 20261123120000-") && second.ends_with(".png"), "{second}");
    assert_eq!(fs::read(d.path("Pasted image 20261123120000.png")).unwrap(), [0x89, b'P', b'N', b'G']);
}
