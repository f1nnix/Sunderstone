//! Capture: what the app's Shortcuts actions (App Intents) write into the
//! vault, with no window and no editor needed (the app may have been
//! launched in the background for the shortcut): only an open vault.
//!
//! `Event::Capture { request, action }` queues a job like the daily
//! commands (one at a time, in order; today and now from `TimeOp::Now`);
//! when it is over, its [`CaptureResult`] (tagged with the shell's
//! `request`) joins the last [`KEPT`] in `ViewModel::captures`. The shell
//! waits for it there: every capture is answered, also when it fails.
//!
//! | action | does | answers |
//! |---|---|---|
//! | `NewBlock { text, files, title, open }` | a new block in today's folder: `title` made a file name (else `Untitled`, `Untitled 1`…), New Block's template (`---\ntags:\n---\n\n`) and the body: the text, then the files (copied into the day's folder) as links, a blank line between; with `open`, it opens in the active window (in editing, the caret at its end) and the answer comes once it shows | the block, `[[link]]`, the files |
//! | `AddToToday { text, files, target }` | the text and the files' links (as above) added to the end of `NewBlock` (a new block), `LastBlock` (today's block changed last, as Resume Last Block picks it; a new block if there is none) or `DayNote` (today's note), a blank line before | the note, its link, the files |
//! | `SaveToDayFolder { files }` | the files copied into today's folder | `paths`; `link`: their links, one per line |
//! | `VoiceNote { audio, transcript, title }` | the audio copied into today's folder, then a new block with `![[audio]]` and the transcript below it | the block, its link, the audio |
//! | `OpenDailyNote { day }` | the day's note (`YYYY-MM-DD`; today without one), made from the template if missing, opened; the answer comes once it shows | the note, its link |
//!
//! Rules:
//! * Every capture first makes today's note from the template if it is
//!   missing, as New Block does (Open Daily Note: the day's).
//! * Blocks need a folder for each day (a note name pattern with folders,
//!   `YYYY-MM-DD/YYYY-MM-DD`): with single-file daily notes, `NewBlock`,
//!   `VoiceNote` and `AddToToday` to a block fail with
//!   [`daily::NO_BLOCKS`](super::NO_BLOCKS).
//! * Files (absolute paths) are copied into today's folder; with
//!   single-file daily notes, where Settings ▸ Attachments puts a file
//!   pasted into today's note. A file keeps its name unless another file
//!   of the vault has it: then it gets a random suffix (`photo-k3x9qa.jpg`),
//!   as attachments do, so `![[photo-k3x9qa.jpg]]` finds it and no other.
//!   A file that can't be copied fails the capture before any note is
//!   written (the files copied before it stay).
//! * Adding to a note: if it is open (a window has it, or it is still
//!   being saved), the text goes in through the note's sync, so its editor
//!   gets it as an `Edit`, and the answer comes once it is saved; otherwise
//!   the file is read and written only if unchanged since
//!   (compare-and-swap), read again and added to on a change, a few times.
//! * Text: line breaks made `\n`, blank lines and spaces at its ends
//!   dropped (the first line keeps its indentation). Paths in answers are
//!   vault-relative; links are the shortest that find the file.
//! * Nothing visible happens (no notice, no window) unless `open` says;
//!   a failure's `message` says why.
//! * Without a vault: a capture waits while one is on its way (the
//!   settings being read at launch, a vault being scanned), else fails
//!   with [`NO_VAULT`]. Captures wait for the vault's Daily Notes plugin
//!   settings, like the other daily commands.

use std::sync::Arc;

use konijn_markdown::LocalDate;

use super::{Action, Config, Halt, Job, Step, What, blocks, ensure_day, folders, fs, index, latest, new_block_named, open, shown};
use crate::attachments;
use crate::capabilities::*;
use crate::dates::{self, Moment};
use crate::ids::NoteId;
use crate::index::attachments_dir;
use crate::model::Model;
use crate::notes::{self, Issue};
use crate::paths::{self, file_name, has_hidden_component, utf16_len};
use crate::{Out, vault};

/// How many answers the view keeps.
pub const KEPT: usize = 16;
/// A capture with no vault open, and none on its way.
pub const NO_VAULT: &str = "Open a vault in Konijn first.";
pub const QUITTING: &str = "Konijn is quitting.";
/// Compare-and-swap writes tried before giving up.
const TRIES: u32 = 5;
/// The longest file name a title makes (characters).
const NAME_MAX: usize = 100;

/// What a Shortcuts action asks (see the module's table).
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum CaptureAction {
    NewBlock { text: Option<String>, files: Vec<String>, title: Option<String>, open: bool },
    AddToToday { text: Option<String>, files: Vec<String>, target: CaptureTarget },
    SaveToDayFolder { files: Vec<String> },
    VoiceNote { audio: String, transcript: Option<String>, title: Option<String> },
    /// `day`: `YYYY-MM-DD`; `None`: today.
    OpenDailyNote { day: Option<String> },
}

/// Where Add to Today puts what it adds.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CaptureTarget {
    /// A new block.
    NewBlock,
    /// Today's block changed last (a new one if there is none).
    LastBlock,
    /// Today's note.
    DayNote,
}

/// A capture's answer.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct CaptureResult {
    /// The shell's number for it (`Event::Capture`).
    pub request: u64,
    pub ok: bool,
    /// The note written or opened (vault-relative).
    pub path: Option<String>,
    /// Its wiki link (`[[Untitled 2]]`); Save to Day Folder: the files'
    /// links, one per line.
    pub link: Option<String>,
    /// The files copied in (vault-relative), in order.
    pub paths: Vec<String>,
    /// Why it failed (or what went wrong after the note was made).
    pub message: Option<String>,
}

/// What a capture job knows (besides what every daily job does).
#[derive(Debug, Default)]
pub(super) struct Facts {
    /// The files copied in so far (vault-relative), in order.
    copied: Vec<String>,
    /// Add to Today: where it goes, once chosen.
    target: Option<Target>,
    /// The note added to, as read for a compare-and-swap write.
    read: Option<NoteFile>,
    /// Compare-and-swap writes that met a change.
    tries: u32,
    /// The addition went into this open note.
    edited: Option<NoteId>,
    /// The addition is on disk.
    written: bool,
    /// Waiting for an open note to be saved (set by each step that waits).
    pub(super) saving: bool,
    error: Option<String>,
    result: Option<CaptureResult>,
}

#[derive(Clone, Debug, PartialEq, Eq)]
enum Target {
    Note(String),
    NewBlock,
}

// ----- the rules -----------------------------------------------------------------

/// A block's file name from a title: line breaks and runs of spaces made
/// one space; `[`, `]`, `|`, `#` and `^` (they end a wiki link's name)
/// dropped; then Swift's `sanitize` (`/`, `\`, `:` → `-`, dots at the ends
/// go), at most 100 characters. `Untitled` when nothing is left.
pub fn block_name(title: Option<&str>) -> String {
    let kept: String = title.unwrap_or("").chars().filter(|c| !matches!(c, '[' | ']' | '|' | '#' | '^')).collect();
    let words = kept.split_whitespace().collect::<Vec<_>>().join(" ");
    let short: String = paths::sanitize(&words).chars().take(NAME_MAX).collect();
    match paths::sanitize(&short) {
        s if s.is_empty() => "Untitled".into(),
        s => s,
    }
}

/// Captured text as a note keeps it: `\n` line breaks, no blank lines or
/// spaces at its ends (the first line keeps its indentation).
pub fn clean_text(text: &str) -> String {
    let text = text.replace("\r\n", "\n").replace('\r', "\n");
    let text = text.trim_end();
    let start = text.find(|c: char| !c.is_whitespace()).map(|i| text[..i].rfind('\n').map_or(0, |n| n + 1)).unwrap_or(text.len());
    text[start..].to_string()
}

/// The parts that aren't empty, a blank line between them.
pub fn compose(parts: &[&str]) -> String {
    parts.iter().filter(|p| !p.is_empty()).copied().collect::<Vec<_>>().join("\n\n")
}

/// `text` with `addition` at its end, a blank line before it: blank lines
/// at the end of `text` go (its last line stays as it is), the result ends
/// with a line break.
pub fn appended(text: &str, addition: &str) -> String {
    let kept = match text.char_indices().rev().find(|(_, c)| !c.is_whitespace()) {
        None => "",
        Some((i, c)) => {
            let after = i + c.len_utf8();
            &text[..text[after..].find('\n').map_or(text.len(), |j| after + j)]
        }
    };
    if kept.is_empty() { format!("{addition}\n") } else { format!("{kept}\n\n{addition}\n") }
}

/// A new block's text: the template, then the body (if any) on its own.
fn block_text(body: &str) -> String {
    if body.is_empty() { super::BLOCK_TEMPLATE.to_string() } else { format!("{}{body}\n", super::BLOCK_TEMPLATE) }
}

// ----- answers ---------------------------------------------------------------------

/// The capture can't go on: `message` is its answer (the first reason wins).
pub(super) fn give_up(job: &mut Job, message: &str) {
    job.failed = true;
    if job.cap.result.is_none() && job.cap.error.is_none() {
        job.cap.error = Some(message.to_string());
    }
}

/// The answer of a capture job that is over (`None` for other jobs).
pub(super) fn result(job: Job) -> Option<CaptureResult> {
    let request = job.capture()?;
    if let Some(r) = job.cap.result {
        return Some(r);
    }
    Some(CaptureResult {
        request,
        ok: false,
        path: job.block.or(job.opened),
        link: None,
        paths: job.cap.copied,
        message: Some(job.cap.error.unwrap_or_else(|| "Konijn couldn’t do that.".into())),
    })
}

/// Kept for the view (the last [`KEPT`]; a request answered again replaces
/// its answer).
pub(super) fn keep(model: &mut Model, result: CaptureResult) {
    let mut list: Vec<CaptureResult> = model.daily.captures.iter().filter(|r| r.request != result.request).cloned().collect();
    list.push(result);
    let drop = list.len().saturating_sub(KEPT);
    list.drain(..drop);
    model.daily.captures = Arc::new(list);
}

fn done(job: &mut Job, path: Option<String>, link: Option<String>) -> Step<()> {
    let Some(request) = job.capture() else { return Err(Halt::Done) };
    job.cap.result = Some(CaptureResult { request, ok: true, path, link, paths: job.cap.copied.clone(), message: None });
    Ok(())
}

fn fail(job: &mut Job, message: &str) -> Halt {
    give_up(job, message);
    Halt::Done
}

// ----- answers from the runtime -----------------------------------------------------

/// The `n`-th file was copied in (or not).
pub(super) fn copied(model: &mut Model, job: &mut Job, n: usize, answer: FsOutput, out: &mut Out) {
    if n != job.cap.copied.len() {
        return;
    }
    let name = match &job.action {
        Action::Capture { action, .. } => files_of(action).get(n).map(|f| file_name(f.trim()).to_string()).unwrap_or_default(),
        _ => String::new(),
    };
    match answer {
        FsOutput::Created { path, stamp } => match model.vault.as_ref().and_then(|v| v.rel(&path)) {
            Some(rel) => {
                if let Some(v) = model.vault.as_mut()
                    && !has_hidden_component(&rel)
                {
                    v.insert(&rel, false, stamp.id);
                }
                job.cap.copied.push(rel);
                vault::rescan(model, out);
            }
            None => give_up(job, &format!("Couldn’t copy “{}”: the folder is outside the vault", name)),
        },
        FsOutput::NotFound => give_up(job, &format!("Couldn’t copy “{}”: no such file", name)),
        FsOutput::Failed(why) => give_up(job, &format!("Couldn’t copy “{}”: {why}", name)),
        other => give_up(job, &format!("Couldn’t copy “{}”: {other:?}", name)),
    }
}

/// The note to add to, read.
pub(super) fn read(job: &mut Job, answer: FsOutput) {
    match answer {
        FsOutput::Read(file) if file.lossy => give_up(job, "The note isn’t UTF-8 text: Konijn doesn’t write to it"),
        FsOutput::Read(file) => job.cap.read = Some(file),
        FsOutput::NotFound => give_up(job, "The note is gone"),
        FsOutput::Failed(why) => give_up(job, &format!("Couldn’t read the note: {why}")),
        other => give_up(job, &format!("Couldn’t read the note: {other:?}")),
    }
}

/// The note added to, written (or changed meanwhile: read again).
pub(super) fn wrote(job: &mut Job, answer: FsOutput) {
    match answer {
        FsOutput::Written(_) => job.cap.written = true,
        FsOutput::Changed(Some(_)) if job.cap.tries + 1 < TRIES => job.cap.tries += 1,
        FsOutput::Changed(Some(_)) => give_up(job, "The note kept changing: nothing was added"),
        FsOutput::Changed(None) | FsOutput::NotFound => give_up(job, "The note was deleted meanwhile"),
        FsOutput::Failed(why) => give_up(job, &format!("Couldn’t save the note: {why}")),
        other => give_up(job, &format!("Couldn’t save the note: {other:?}")),
    }
}

// ----- the steps ------------------------------------------------------------------------

/// The files a capture copies in (blank ones left out).
fn files_of(action: &CaptureAction) -> Vec<String> {
    let files: &[String] = match action {
        CaptureAction::NewBlock { files, .. } | CaptureAction::AddToToday { files, .. } | CaptureAction::SaveToDayFolder { files } => files,
        CaptureAction::VoiceNote { audio, .. } => std::slice::from_ref(audio),
        CaptureAction::OpenDailyNote { .. } => &[],
    };
    files.iter().filter(|f| !f.trim().is_empty()).cloned().collect()
}

/// Today's folder for blocks; fails without one.
fn blocks_folder(job: &mut Job, cfg: &Config, today: LocalDate) -> Step<String> {
    cfg.day_folder(today).ok_or_else(|| fail(job, super::NO_BLOCKS))
}

/// Where today's files go: its folder, else (one file a day) where
/// attachments of today's note go.
fn files_folder(model: &Model, cfg: &Config, today: LocalDate) -> String {
    match cfg.day_folder(today) {
        Some(f) => f,
        None => {
            let s = &model.settings;
            attachments_dir(Some(&cfg.path_for(today)), &s.attachment_location, &s.attachments_folder)
        }
    }
}

/// The files copied into `dir` (made as needed), one at a time; their links.
fn copy_all(model: &mut Model, job: &mut Job, files: &[String], dir: &str, out: &mut Out) -> Step<Vec<String>> {
    if job.cap.copied.len() < files.len() {
        folders(model, job, dir, out)?;
        let n = job.cap.copied.len();
        let src = files[n].trim().to_string();
        if !src.starts_with('/') {
            return Err(fail(job, &format!("Couldn’t copy “{src}”: not a full path")));
        }
        let name = attachments::free_name(model, file_name(&src));
        return fs(model, job, |v| FsOp::CopyIn { src, dir: v.abs(dir), name }, What::Copy(n), out).map(|_| Vec::new());
    }
    let index = index(model)?;
    Ok(job.cap.copied.iter().map(|p| attachments::link_text(&index, p)).collect())
}

/// `addition` at the end of the note at `path`: through the note if it is
/// open, else a compare-and-swap write. Ok once it is on disk.
fn append(model: &mut Model, job: &mut Job, path: &str, addition: &str, out: &mut Out) -> Step<()> {
    if job.cap.written {
        return Ok(());
    }
    if let Some(id) = job.cap.edited {
        let Some(n) = notes::find(model, id) else { return Err(fail(job, "The note closed before it was saved")) };
        if n.discarded {
            return Err(fail(job, "The note closed before it was saved"));
        }
        match &n.issue {
            Some(Issue::SaveFailed(why)) => return Err(fail(job, &format!("Couldn’t save the note: {why}"))),
            Some(Issue::Deleted) => return Err(fail(job, "The note was deleted meanwhile")),
            _ => {}
        }
        if n.settled() && !n.dirty() {
            job.cap.written = true;
            return Ok(());
        }
        job.cap.saving = true;
        return Err(Halt::Wait);
    }
    let root = model.vault.as_ref().map(|v| v.root.clone()).ok_or(Halt::Done)?;
    let open = model.notes.iter().find(|n| n.root == root && n.path == path && !n.discarded).map(|n| (n.id, n.read_only, n.text.clone()));
    if let Some((id, read_only, text)) = open {
        if read_only {
            return Err(fail(job, "The note isn’t UTF-8 text: Konijn doesn’t write to it"));
        }
        if !notes::edit(model, id, appended(&text, addition), None, out) {
            return Err(fail(job, "The note can’t be changed now"));
        }
        job.cap.edited = Some(id);
        return append(model, job, path, addition, out);
    }
    match job.cap.read.take() {
        None => fs(model, job, |v| FsOp::Read { path: v.abs(path) }, What::ReadTarget, out),
        Some(file) => {
            let text = appended(&file.text, addition);
            let op = |v: &vault::Vault| FsOp::Write { path: v.abs(path), text, format: file.format, expect: Some(file.stamp) };
            fs(model, job, op, What::WriteTarget, out)
        }
    }
}

/// A new block in today's `folder` named for `title`, with `body`; opened
/// when `open` says. Done once it is made (and shows).
fn make_block(model: &mut Model, job: &mut Job, folder: &str, title: Option<&str>, body: &str, open_it: bool, out: &mut Out) -> Step<()> {
    let text = block_text(body);
    let block = new_block_named(model, job, folder, &block_name(title), &text, out)?;
    if open_it {
        open(model, job, &block, Some(utf16_len(&text) as u32), true, out);
        if let Err(halt) = shown(model, &block) {
            return match halt {
                Halt::Wait => Err(Halt::Wait),
                Halt::Done => Err(fail(job, "The block was made but couldn’t be opened")),
            };
        }
    }
    let link = attachments::link_text(&*index(model)?, &block);
    done(job, Some(block), Some(link))
}

/// A capture's next steps, from the top, as far as what it knows goes.
pub(super) fn advance(model: &mut Model, job: &mut Job, cfg: &Config, now: Moment, action: &CaptureAction, out: &mut Out) -> Step<()> {
    let today = now.date;
    let files = files_of(action);
    match action {
        CaptureAction::OpenDailyNote { day } => {
            let day = match day.as_deref().map(str::trim).filter(|d| !d.is_empty()) {
                None => today,
                Some(d) => dates::day_from_str(d).ok_or_else(|| fail(job, &format!("“{d}” isn’t a day (YYYY-MM-DD)")))?,
            };
            let path = ensure_day(model, job, cfg, day, now, out)?;
            open(model, job, &path, None, false, out);
            if let Err(halt) = shown(model, &path) {
                return match halt {
                    Halt::Wait => Err(Halt::Wait),
                    Halt::Done => Err(fail(job, "The daily note couldn’t be opened")),
                };
            }
            let link = attachments::link_text(&*index(model)?, &path);
            done(job, Some(path), Some(link))
        }
        CaptureAction::NewBlock { text, title, open: open_it, .. } => {
            let folder = blocks_folder(job, cfg, today)?;
            ensure_day(model, job, cfg, today, now, out)?;
            let links = copy_all(model, job, &files, &folder, out)?.join("\n");
            let text = clean_text(text.as_deref().unwrap_or(""));
            make_block(model, job, &folder, title.as_deref(), &compose(&[&text, &links]), *open_it, out)
        }
        CaptureAction::VoiceNote { transcript, title, .. } => {
            let folder = blocks_folder(job, cfg, today)?;
            if files.is_empty() {
                return Err(fail(job, "No audio file to add"));
            }
            ensure_day(model, job, cfg, today, now, out)?;
            let links = copy_all(model, job, &files, &folder, out)?.join("\n");
            let text = clean_text(transcript.as_deref().unwrap_or(""));
            make_block(model, job, &folder, title.as_deref(), &compose(&[&links, &text]), false, out)
        }
        CaptureAction::SaveToDayFolder { .. } => {
            if files.is_empty() {
                return Err(fail(job, "No files to save"));
            }
            ensure_day(model, job, cfg, today, now, out)?;
            let dir = files_folder(model, cfg, today);
            let links = copy_all(model, job, &files, &dir, out)?;
            done(job, None, Some(links.join("\n")))
        }
        CaptureAction::AddToToday { text, target, .. } => {
            let text = clean_text(text.as_deref().unwrap_or(""));
            if text.is_empty() && files.is_empty() {
                return Err(fail(job, "Nothing to add: no text and no files"));
            }
            let chosen = match job.cap.target.clone() {
                Some(t) => t,
                None => {
                    let t = match target {
                        CaptureTarget::NewBlock => {
                            blocks_folder(job, cfg, today)?;
                            Target::NewBlock
                        }
                        CaptureTarget::LastBlock => {
                            blocks_folder(job, cfg, today)?;
                            ensure_day(model, job, cfg, today, now, out)?;
                            let list = blocks(cfg, &*index(model)?, today);
                            match latest(model, job, &list, out)? {
                                Some(p) => Target::Note(p),
                                None => Target::NewBlock,
                            }
                        }
                        CaptureTarget::DayNote => Target::Note(ensure_day(model, job, cfg, today, now, out)?),
                    };
                    job.cap.target = Some(t.clone());
                    t
                }
            };
            ensure_day(model, job, cfg, today, now, out)?;
            match chosen {
                Target::NewBlock => {
                    let folder = blocks_folder(job, cfg, today)?;
                    let links = copy_all(model, job, &files, &folder, out)?.join("\n");
                    make_block(model, job, &folder, None, &compose(&[&text, &links]), false, out)
                }
                Target::Note(path) => {
                    let dir = files_folder(model, cfg, today);
                    let links = copy_all(model, job, &files, &dir, out)?.join("\n");
                    append(model, job, &path, &compose(&[&text, &links]), out)?;
                    let link = attachments::link_text(&*index(model)?, &path);
                    done(job, Some(path), Some(link))
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn titles_make_file_names() {
        assert_eq!(block_name(None), "Untitled");
        assert_eq!(block_name(Some("   ")), "Untitled");
        assert_eq!(block_name(Some("Call with Anna: notes")), "Call with Anna- notes");
        assert_eq!(block_name(Some("  a/b\\c  ")), "a-b-c");
        assert_eq!(block_name(Some("Meeting #3 [draft] ^x |y")), "Meeting 3 draft x y");
        assert_eq!(block_name(Some("two\nlines\t here")), "two lines here");
        assert_eq!(block_name(Some("..hidden..")), "hidden");
        assert_eq!(block_name(Some("[[]]")), "Untitled");
        let long = "й".repeat(150);
        assert_eq!(block_name(Some(&long)).chars().count(), 100);
        assert_eq!(block_name(Some(&format!("{} .x", "a".repeat(99)))), "a".repeat(99), "trimmed again after the cut");
    }

    #[test]
    fn text_is_cleaned_and_composed() {
        assert_eq!(clean_text("\r\n\n  indented\r\nnext  \n\n"), "  indented\nnext");
        assert_eq!(clean_text(" \n\t\n"), "");
        assert_eq!(clean_text("one\rtwo"), "one\ntwo");
        assert_eq!(compose(&["text", "", "![[a.png]]"]), "text\n\n![[a.png]]");
        assert_eq!(compose(&["", ""]), "");
        assert_eq!(block_text(""), "---\ntags:\n---\n\n");
        assert_eq!(block_text("Hello"), "---\ntags:\n---\n\nHello\n");
    }

    #[test]
    fn additions_go_at_the_end_after_a_blank_line() {
        assert_eq!(appended("", "x"), "x\n");
        assert_eq!(appended(" \n\n", "x"), "x\n");
        assert_eq!(appended("---\ntags:\n---\n\n", "x"), "---\ntags:\n---\n\nx\n");
        assert_eq!(appended("# Day\nline", "x"), "# Day\nline\n\nx\n");
        assert_eq!(appended("# Day\nline  \n \n\n", "x"), "# Day\nline  \n\nx\n", "the last line stays as it is");
        assert_eq!(appended("a\n\nb\n", "x\ny"), "a\n\nb\n\nx\ny\n");
    }
}
