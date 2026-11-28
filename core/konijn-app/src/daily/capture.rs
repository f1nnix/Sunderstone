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
//! | `NewBlock { text, files, title, open }` | added at the end of today's page ([`appended`]): `title` on its own line, the text as it is, then the files' links (the files copied into the day's folder, or where today's attachments go), one a line; with `open`, the page opens in the active window (in editing, the caret at the end of what was added; on a fresh line when there is nothing), and the answer comes once it shows | the page, its `[[link]]`, the files |
//! | `AddToToday { text, files, day }` | the text and the files' links (as above) added at the end of `day`'s page (`YYYY-MM-DD`; today without one) | the page, its link, the files |
//! | `SaveToDayFolder { files }` | the files copied into today's folder | `paths`; `link`: their links, one per line |
//! | `VoiceNote { audio, transcript, title }` | the audio copied in, then added at the end of today's page: `title` on its own line, the audio's `![[link]]`, the transcript | the page, its link, the audio |
//! | `OpenDailyNote { day }` | the day's note (`YYYY-MM-DD`; today without one), made from the template if missing, opened; the answer comes once it shows | the note, its link |
//! | `GetDailyNote { day }` | nothing: the day's note's text (the editor's, if it is open) | the note, its link, `text` |
//!
//! Rules:
//! * Every capture that writes first makes the day's note from the
//!   template if it is missing, as New Block does (Open Daily Note: the day's).
//! * Files (absolute paths) are copied into the day's folder; with
//!   single-file daily notes, where Settings ▸ Attachments puts a file
//!   pasted into the day's note. A file keeps its name unless another file
//!   of the vault has it: then it gets a random suffix (`photo-k3x9qa.jpg`),
//!   as attachments do, so `![[photo-k3x9qa.jpg]]` finds it and no other.
//!   A file that can't be copied fails the capture before any note is
//!   written (the files copied before it stay).
//! * Adding to a note: if it is open (a window has it, or it is still
//!   being saved), the text goes in through the note's sync, so its editor
//!   gets it as an `Edit`, and the answer comes once it is saved; otherwise
//!   the file is read and written only if unchanged since
//!   (compare-and-swap), read again and added to on a change, a few times.
//! * What is added goes at the end of the page as a paragraph of its own:
//!   the blank lines at the page's end go, one blank line comes before it
//!   (none on an empty page). No list markers are added.
//! * Text: line breaks made `\n`, blank lines and spaces at its ends
//!   dropped. Paths in answers are vault-relative; links are the shortest
//!   that find the file.
//! * Nothing visible happens (no notice, no window) unless `open` says;
//!   a failure's `message` says why.
//! * Without a vault: a capture waits while one is on its way (the
//!   settings being read at launch, a vault being scanned), else fails
//!   with [`NO_VAULT`]. Captures wait for the vault's Daily Notes plugin
//!   settings, like the other daily commands.

use std::sync::Arc;

use konijn_markdown::LocalDate;

use super::{Action, Config, Halt, Job, Step, What, ensure_day, folders, fs, index, open, shown};
use crate::paths::{parent, stem};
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
    /// `day`: `YYYY-MM-DD`; `None`: today.
    AddToToday { text: Option<String>, files: Vec<String>, day: Option<String> },
    SaveToDayFolder { files: Vec<String> },
    VoiceNote { audio: String, transcript: Option<String>, title: Option<String> },
    /// `day`: `YYYY-MM-DD`; `None`: today.
    OpenDailyNote { day: Option<String> },
    /// `day`: `YYYY-MM-DD`; `None`: today.
    GetDailyNote { day: Option<String> },
    /// The bridge's `note.append`: `text` (cleaned) added at the end of the
    /// note at `path` (vault-relative), as `AddToToday` adds.
    AppendToNote { path: String, text: String },
    /// The bridge's `note.write` and `note.create`: the note at `path`
    /// (vault-relative) gets `text` whole, made (its folders too) if it is
    /// missing; with `new`, it must be missing.
    WriteNote { path: String, text: String, new: bool },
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
    /// Get Daily Note: the note's text.
    pub text: Option<String>,
    /// The note was made for it (`WriteNote`).
    pub created: bool,
}

/// What a capture job knows (besides what every daily job does).
#[derive(Debug, Default)]
pub(super) struct Facts {
    /// The files copied in so far (vault-relative), in order.
    copied: Vec<String>,
    /// Where the caret goes in the note added to (UTF-16 offset).
    caret: Option<usize>,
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

/// The parts that aren't empty, one line after another.
pub fn lines(parts: &[&str]) -> String {
    parts.iter().filter(|p| !p.is_empty()).copied().collect::<Vec<_>>().join("\n")
}

/// `text` with `addition` at its end, a paragraph of its own: the blank
/// lines and spaces at the end of `text` go, a blank line comes before the
/// addition (none when `text` is empty), and a line break after it (none
/// after an empty addition: the end is a fresh line to type on). And the
/// UTF-16 offset of the addition's end (where the caret goes).
pub fn appended(text: &str, addition: &str) -> (String, usize) {
    let kept = text.trim_end();
    let mut out = String::with_capacity(kept.len() + addition.len() + 3);
    out.push_str(kept);
    if !kept.is_empty() {
        out.push_str("\n\n");
    }
    out.push_str(addition);
    let caret = utf16_len(&out);
    if !addition.is_empty() {
        out.push('\n');
    }
    (out, caret)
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
        text: None,
        created: false,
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
    done_with(job, path, link, None)
}

fn done_with(job: &mut Job, path: Option<String>, link: Option<String>, text: Option<String>) -> Step<()> {
    let Some(request) = job.capture() else { return Err(Halt::Done) };
    let created = job.block.is_some();
    job.cap.result = Some(CaptureResult { request, ok: true, path, link, paths: job.cap.copied.clone(), message: None, text, created });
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
        CaptureAction::OpenDailyNote { .. }
        | CaptureAction::GetDailyNote { .. }
        | CaptureAction::AppendToNote { .. }
        | CaptureAction::WriteNote { .. } => &[],
    };
    files.iter().filter(|f| !f.trim().is_empty()).cloned().collect()
}

/// Where a day's files go: its folder, else (one file a day) where
/// attachments of its note go.
fn files_folder(model: &Model, cfg: &Config, day: LocalDate) -> String {
    match cfg.day_folder(day) {
        Some(f) => f,
        None => {
            let s = &model.settings;
            attachments_dir(Some(&cfg.path_for(day)), &s.attachment_location, &s.attachments_folder)
        }
    }
}

/// A title on one line: its runs of spaces and line breaks made one space.
fn one_line(title: Option<&str>) -> String {
    title.unwrap_or("").split_whitespace().collect::<Vec<_>>().join(" ")
}

/// The day a capture names (`YYYY-MM-DD`), else today.
fn day_named(job: &mut Job, day: Option<&str>, today: LocalDate) -> Step<LocalDate> {
    match day.map(str::trim).filter(|d| !d.is_empty()) {
        None => Ok(today),
        Some(d) => dates::day_from_str(d).ok_or_else(|| fail(job, &format!("“{d}” isn’t a day (YYYY-MM-DD)"))),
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

/// The note at `path` changed by `change` (its new text and where the
/// caret goes): through the note if it is open, else a compare-and-swap
/// write. Ok once it is on disk; with `open_it`, once it also shows, the
/// caret where `change` put it.
fn add(model: &mut Model, job: &mut Job, path: &str, change: impl Fn(&str) -> (String, usize), open_it: bool, out: &mut Out) -> Step<()> {
    written(model, job, path, &change, open_it, out)?;
    if open_it {
        open(model, job, path, job.cap.caret.map(|c| c as u32), true, out);
        if let Err(halt) = shown(model, path) {
            return match halt {
                Halt::Wait => Err(Halt::Wait),
                Halt::Done => Err(fail(job, "The note was changed but couldn’t be opened")),
            };
        }
    }
    Ok(())
}

/// `put_caret`: an open note's caret goes where `change` says.
fn written(model: &mut Model, job: &mut Job, path: &str, change: &impl Fn(&str) -> (String, usize), put_caret: bool, out: &mut Out) -> Step<()> {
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
        let (edited, caret) = change(&text);
        job.cap.caret = Some(caret);
        if !notes::edit(model, id, edited, put_caret.then_some(caret as u32), out) {
            return Err(fail(job, "The note can’t be changed now"));
        }
        job.cap.edited = Some(id);
        return written(model, job, path, change, put_caret, out);
    }
    match job.cap.read.take() {
        None => fs(model, job, |v| FsOp::Read { path: v.abs(path) }, What::ReadTarget, out),
        Some(file) => {
            let (text, caret) = change(&file.text);
            job.cap.caret = Some(caret);
            let op = |v: &vault::Vault| FsOp::Write { path: v.abs(path), text, format: file.format, expect: Some(file.stamp) };
            fs(model, job, op, What::WriteTarget, out)
        }
    }
}

/// The note at `path` is there: open, scanned, or found on disk now.
fn note_there(model: &mut Model, job: &mut Job, path: &str, out: &mut Out) -> Step<bool> {
    let root = model.vault.as_ref().map(|v| v.root.clone()).ok_or(Halt::Done)?;
    let open = model.notes.iter().any(|n| n.root == root && n.path == path && !n.discarded && !n.missing);
    if open || index(model)?.has_file(path) || job.present.contains(path) {
        return Ok(true);
    }
    if job.absent.contains(path) {
        return Ok(false);
    }
    let probe = path.to_string();
    fs(model, job, |v| FsOp::Stat { path: v.abs(&probe) }, What::Probe(probe.clone()), out).map(|_| false)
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
            let path = ensure_day(model, job, cfg, today, now, out)?;
            let dir = files_folder(model, cfg, today);
            let links = copy_all(model, job, &files, &dir, out)?;
            let text = clean_text(text.as_deref().unwrap_or(""));
            let title = one_line(title.as_deref());
            let addition = lines(&[&title, &text, &links.join("\n")]);
            if addition.is_empty() && !open_it {
                return Err(fail(job, "Nothing to add: no text and no files"));
            }
            add(model, job, &path, |t| appended(t, &addition), *open_it, out)?;
            let link = attachments::link_text(&*index(model)?, &path);
            done(job, Some(path), Some(link))
        }
        CaptureAction::VoiceNote { transcript, title, .. } => {
            if files.is_empty() {
                return Err(fail(job, "No audio file to add"));
            }
            let path = ensure_day(model, job, cfg, today, now, out)?;
            let dir = files_folder(model, cfg, today);
            let links = copy_all(model, job, &files, &dir, out)?;
            let transcript = clean_text(transcript.as_deref().unwrap_or(""));
            let addition = lines(&[&one_line(title.as_deref()), &links.join("\n"), &transcript]);
            add(model, job, &path, |t| appended(t, &addition), false, out)?;
            let link = attachments::link_text(&*index(model)?, &path);
            done(job, Some(path), Some(link))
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
        CaptureAction::AddToToday { text, day, .. } => {
            let text = clean_text(text.as_deref().unwrap_or(""));
            if text.is_empty() && files.is_empty() {
                return Err(fail(job, "Nothing to add: no text and no files"));
            }
            let day = day_named(job, day.as_deref(), today)?;
            let path = ensure_day(model, job, cfg, day, now, out)?;
            let dir = files_folder(model, cfg, day);
            let links = copy_all(model, job, &files, &dir, out)?;
            let addition = lines(&[&text, &links.join("\n")]);
            add(model, job, &path, |t| appended(t, &addition), false, out)?;
            let link = attachments::link_text(&*index(model)?, &path);
            done(job, Some(path), Some(link))
        }
        CaptureAction::AppendToNote { path, text } => {
            let text = clean_text(text);
            if text.is_empty() {
                return Err(fail(job, "Nothing to add: the text is empty"));
            }
            if !note_there(model, job, path, out)? {
                return Err(fail(job, &format!("There’s no note “{path}” in the vault")));
            }
            add(model, job, path, |t| appended(t, &text), false, out)?;
            let link = attachments::link_text(&*index(model)?, path);
            done(job, Some(path.clone()), Some(link))
        }
        CaptureAction::WriteNote { path, text, new } => {
            if let Some(made) = job.block.clone() {
                let link = attachments::link_text(&*index(model)?, &made);
                return done(job, Some(made), Some(link));
            }
            if note_there(model, job, path, out)? {
                if *new {
                    return Err(fail(job, &format!("“{path}” exists already")));
                }
                add(model, job, path, |_| (text.clone(), utf16_len(text)), false, out)?;
            } else {
                folders(model, job, parent(path), out)?;
                let (dir, base, text) = (parent(path).to_string(), stem(file_name(path)).to_string(), text.clone());
                let ext = paths::extension(file_name(path)).to_string();
                let op = |v: &vault::Vault| FsOp::Create { dir: v.abs(&dir), base, ext, text };
                return fs(model, job, op, What::Block, out);
            }
            let link = attachments::link_text(&*index(model)?, path);
            done(job, Some(path.clone()), Some(link))
        }
        CaptureAction::GetDailyNote { day } => {
            let day = day_named(job, day.as_deref(), today)?;
            let path = cfg.path_for(day);
            let index = index(model)?;
            let root = model.vault.as_ref().map(|v| v.root.clone()).ok_or(Halt::Done)?;
            if let Some(n) = model.notes.iter().find(|n| n.root == root && n.path == path && !n.discarded) {
                let text = (*n.text).clone();
                return done_with(job, Some(path.clone()), Some(attachments::link_text(&index, &path)), Some(text));
            }
            if !index.has_file(&path) {
                return Err(fail(job, &format!("{} has no daily note", day)));
            }
            match job.cap.read.take() {
                None => fs(model, job, |v| FsOp::Read { path: v.abs(&path) }, What::ReadTarget, out),
                Some(file) => done_with(job, Some(path.clone()), Some(attachments::link_text(&index, &path)), Some(file.text)),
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
        assert_eq!(lines(&["text", "", "![[a.png]]"]), "text\n![[a.png]]");
        assert_eq!(lines(&["", ""]), "");
        assert_eq!(one_line(Some("  Call \n Anna ")), "Call Anna");
    }

    #[test]
    fn additions_are_paragraphs_at_the_end() {
        assert_eq!(appended("", "new"), ("new\n".into(), 3), "an empty page: no blank line");
        assert_eq!(appended(" \n\n", "new"), ("new\n".into(), 3));
        assert_eq!(appended("# Day\n- a\n\n\n", "new\nmore"), ("# Day\n- a\n\nnew\nmore\n".into(), 19));
        assert_eq!(appended("# Day", "x"), ("# Day\n\nx\n".into(), 8));
        // Nothing added: a fresh line after a blank one, the caret on it.
        assert_eq!(appended("# Day\n", ""), ("# Day\n\n".into(), 7));
        assert_eq!(appended("# Day\n\n", ""), ("# Day\n\n".into(), 7), "again: the same");
        assert_eq!(appended("", ""), (String::new(), 0));
    }

}
