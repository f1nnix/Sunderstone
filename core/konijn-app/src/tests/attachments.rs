//! Files pasted and dropped on the editor (Swift `VaultIndex.importFile`,
//! `saveAttachment`): where they go, what they are called, and the links
//! the editor gets back.

use super::*;

impl Shell {
    fn attach(&mut self, request: u64, items: Vec<Attachment>) {
        let id = self.note().id;
        self.send(Event::Editor(id, EditorInput::Attach { request, items }));
    }

    /// The text the editor gets for `request`.
    fn attached(&self, request: u64) -> Option<String> {
        self.note().attached.iter().find(|a| a.request == request).map(|a| a.text.clone())
    }

    fn open_note(&mut self, path: &str) {
        self.send(Event::Window(self.window().id, WindowInput::Open { path: path.into(), new_window: false }));
    }
}

fn file(path: &str) -> Attachment {
    Attachment::File(path.into())
}

fn image(bytes: &str) -> Attachment {
    Attachment::Image { bytes: bytes.as_bytes().to_vec(), ext: "png".into() }
}

#[test]
fn a_pasted_image_is_saved_next_to_the_note() {
    let mut shell = Shell::new(&vault());
    shell.open_note("Projects/Old.md");
    shell.attach(1, vec![image("PNG1")]);
    assert_eq!(shell.attached(1).as_deref(), Some("![[Pasted image 20261123100000.png]]"));
    assert_eq!(shell.disk("Projects/Pasted image 20261123100000.png"), "PNG1");
    // The same second again: the name is taken in the vault, a suffix makes it unique.
    shell.attach(2, vec![image("PNG2")]);
    let text = shell.attached(2).unwrap();
    let name = text.strip_prefix("![[").and_then(|t| t.strip_suffix("]]")).unwrap().to_string();
    assert!(name.starts_with("Pasted image 20261123100000-") && name.ends_with(".png") && name.len() == "Pasted image 20261123100000-abcdef.png".len(), "{name}");
    assert_eq!(shell.disk(&format!("Projects/{name}")), "PNG2");
    // Both answers are there for the editor, and the tree knows the files.
    assert_eq!(shell.note().attached.len(), 2);
    assert!(shell.view().index.has_file(&format!("Projects/{name}")));
}

#[test]
fn files_from_elsewhere_are_copied_into_the_attachments_folder() {
    let mut shell = Shell::new(&vault());
    shell.send(Event::Settings(SettingsEdit::AttachmentLocation("folder".into())));
    shell.send(Event::Settings(SettingsEdit::AttachmentsFolder("Files/Media".into())));
    shell.put("/outside/photo.jpg", "JPEG");
    shell.put("/outside/img.png", "other PNG");
    shell.put("/outside/Some note.md", "# hi\n");
    shell.attach(7, vec![file("/outside/photo.jpg"), file("/outside/img.png"), file("/outside/Some note.md")]);
    let text = shell.attached(7).unwrap();
    let lines: Vec<&str> = text.lines().collect();
    assert_eq!(lines[0], "![[photo.jpg]]");
    // `img.png` is the name of another file of the vault: a suffix.
    assert!(lines[1].starts_with("![[img-") && lines[1].ends_with(".png]]") && lines[1].len() == "![[img-abcdef.png]]".len(), "{text}");
    // A note is linked as one.
    assert_eq!(lines[2], "[[Some note]]");
    assert_eq!(shell.disk("Files/Media/photo.jpg"), "JPEG");
    assert_eq!(shell.disk(&format!("Files/Media/{}", &lines[1][3..lines[1].len() - 2])), "other PNG");
    assert_eq!(shell.disk("Files/Media/Some note.md"), "# hi\n");
    assert!(shell.rows().contains(&"Files".to_string()), "the folder shows at once");
    // A subfolder next to the note.
    shell.send(Event::Settings(SettingsEdit::AttachmentLocation("subfolder".into())));
    shell.send(Event::Settings(SettingsEdit::AttachmentsFolder("assets".into())));
    shell.open_note("Projects/Old.md");
    shell.put("/outside/a.pdf", "PDF");
    shell.attach(8, vec![file("/outside/a.pdf")]);
    assert_eq!(shell.attached(8).as_deref(), Some("![[a.pdf]]"));
    assert_eq!(shell.disk("Projects/assets/a.pdf"), "PDF");
}

#[test]
fn files_of_the_vault_are_linked_where_they_are() {
    let mut shell = Shell::new(&vault());
    // By path; a note as a note; through another path to the same file
    // (a symlinked vault folder) by its identity.
    let ino = shell.files["/v/Projects/img.png"].ino;
    shell.put("/real/vault/Projects/img.png", "PNG");
    shell.files.get_mut("/real/vault/Projects/img.png").unwrap().ino = ino;
    shell.put("/v/Sub/img.png", "another");
    shell.watch(true, &["Sub/img.png"]);
    let ops = shell.ops.len();
    shell.attach(1, vec![file("/v/Projects/img.png"), file("/v/Welcome.md"), file("/real/vault/Projects/img.png"), file("/v/Sub/img.png")]);
    assert_eq!(shell.attached(1).as_deref(), Some("![[img.png]]\n[[Welcome]]\n![[img.png]]\n![[Sub/img.png]]"));
    assert!(!shell.ops[ops..].iter().any(|o| matches!(o, FsOp::CopyIn { .. })), "nothing copied");
    // A folder, a file that isn't there, a relative path: left out quietly.
    shell.attach(2, vec![file("/v/Projects"), file("/outside/missing.png"), file("img.png")]);
    assert_eq!(shell.attached(2).as_deref(), Some(""));
    assert!(shell.notices().is_empty());
}

#[test]
fn several_images_at_once_are_one_gallery() {
    let mut shell = Shell::new(&vault());
    shell.put("/v/Sub/img.png", "another");
    shell.watch(true, &["Sub/img.png"]);
    shell.put("/outside/a, b.jpg", "JPEG");
    shell.attach(1, vec![file("/v/Projects/img.png"), file("/v/Sub/img.png"), file("/outside/a, b.jpg")]);
    let text = shell.attached(1).unwrap_or_default();
    assert!(text.starts_with("![](img.png, Sub/img.png, <"), "{text}");
    assert!(text.ends_with(".jpg>)") && !text.contains('\n'), "{text}");
    // With something that isn't an image, a link per line as before.
    shell.attach(2, vec![file("/v/Projects/img.png"), file("/v/Welcome.md")]);
    assert_eq!(shell.attached(2).as_deref(), Some("![[img.png]]\n[[Welcome]]"));
    // One image: an embed.
    shell.attach(3, vec![file("/v/Projects/img.png")]);
    assert_eq!(shell.attached(3).as_deref(), Some("![[img.png]]"));
}

#[test]
fn what_cant_be_attached_says_why() {
    let mut shell = Shell::new(&vault());
    shell.read_only_dirs.push("/v".into());
    shell.put("/outside/photo.jpg", "JPEG");
    shell.attach(1, vec![file("/outside/photo.jpg"), image("PNG")]);
    assert_eq!(shell.attached(1).as_deref(), Some(""));
    assert_eq!(
        shell.notices(),
        ["Couldn’t attach “photo.jpg”: /v: Permission denied", "Couldn’t attach “Pasted image 20261123100000.png”: /v: Permission denied"]
    );
}

#[test]
fn requests_run_in_order_and_the_note_keeps_the_last_few() {
    let mut shell = Shell::new(&vault());
    shell.hold = |op| matches!(op, FsOp::WriteBytes { .. });
    shell.attach(1, vec![image("a")]);
    shell.attach(2, vec![image("b")]);
    assert_eq!(shell.held.len(), 1, "one at a time");
    shell.release();
    let one = shell.attached(1).unwrap();
    let two = shell.attached(2).unwrap();
    assert_ne!(one, two, "the second name is free of the first");
    for request in 3..=12 {
        shell.attach(request, vec![]);
    }
    let kept: Vec<u64> = shell.note().attached.iter().map(|a| a.request).collect();
    assert_eq!(kept, (5..=12).collect::<Vec<_>>());
}

#[test]
fn a_read_only_note_takes_no_attachments() {
    let mut shell = Shell::bare(&[("L.md", "caf?\n")], &[("settings.json", r#"{"vault": "/v"}"#)]);
    shell.files.get_mut("/v/L.md").unwrap().lossy = true;
    shell.send(Event::Start { seed: 1, now: time(0) });
    assert!(shell.note().read_only);
    let ops = shell.ops.len();
    shell.attach(1, vec![image("PNG")]);
    assert_eq!(shell.attached(1).as_deref(), Some(""));
    assert!(!shell.ops[ops..].iter().any(|o| matches!(o, FsOp::WriteBytes { .. })));
}
