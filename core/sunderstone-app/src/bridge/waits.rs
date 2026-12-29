//! Calls answered later, once something happened: the shell said it ran a
//! command or did what the bridge asked of it ([`ShellRequest`]), a capture
//! of the bridge's own ended, a file job ended, an agent run or a script
//! ended, a pane
//! shows, a file was read, the clock told the day. Each call waiting is a
//! [`Pending`]; most also have a timeout ([`BridgeReply::Timeout`]). After
//! every update [`settle`] answers those whose news came; the shell's
//! answers come as `Event::ShellAnswered` ([`shell_answered`]).
//!
//! The shell does one request at a time: the bridge's queue
//! (`Bridge::shell_requests`) shows its first in the view
//! (`ViewModel::shell_request`); an answer or a timeout takes it off and
//! the next one shows.

use sunderstone_markdown::LocalDate;
use serde_json::{Value, json};

use super::{Answer, BridgeReply, Call, error, reply};
use crate::Out;
use crate::capabilities::*;
use crate::plugins::daily::{self, CaptureResult};
use crate::ids::{JobId, NoteId, RunId, WindowId};
use crate::model::{Model, Reply};
use crate::notes;

pub use sunderstone_api::FAILED;

/// What the bridge asks the shell to do. The shell answers with
/// `Event::ShellAnswered` and the request's number, once it is done.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum ShellRequest {
    /// Every editor (the panes' too) hands its unsent text over
    /// (`EditorInput::TextChanged`), before the answer: `note.read` then
    /// reads what the user sees.
    Flush,
    /// Show or hide the inspector, as View ▸ Show Inspector (⌥⌘I) does:
    /// the vault's choice.
    Inspector { shown: bool },
    /// Window `window`'s editor does `op`, then answers with its selection
    /// ([`EditorState`]) or why it couldn't.
    Editor { window: WindowId, op: EditorOp },
}

/// What an editor is asked (`ShellRequest::Editor`). Lines are 1-based,
/// offsets UTF-16 units of the editor's text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum EditorOp {
    /// Nothing: just its selection.
    Selection,
    /// Select line `line`, without its line break.
    SelectLine(u32),
    /// Select `start..end`.
    SelectRange { start: u32, end: u32 },
    /// Select the next place `text` is after the caret (case aside),
    /// around from the top; an error when it isn't there.
    Find(String),
    /// Replace the selection with `text`, the caret after it: one step
    /// the user can undo. The editor's text then goes to the core.
    Insert(String),
    /// Focus the list item at line `line` as Focus In (⌃⌘↓) does; `0`:
    /// focus out (the whole note).
    Focus(u32),
}

/// An editor's selection after a request: the note it shows, UTF-16
/// offsets, the line (1-based) `start` is on, the selected text.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct EditorState {
    pub note: NoteId,
    pub start: u32,
    pub end: u32,
    pub line: u32,
    pub text: String,
}

/// How long the shell has to answer, in ms: a command run, the editors'
/// text, the editor, the inspector.
pub const SHELL_RUN_MS: u64 = 10_000;
pub const FLUSH_MS: u64 = 3_000;
pub const EDITOR_MS: u64 = 5_000;
/// How long Add to Panes has to show its pane.
pub const PANE_MS: u64 = 10_000;

#[derive(Debug)]
pub(super) struct Pending {
    pub id: u64,
    pub conn: u64,
    pub request: u64,
    pub wait: Wait,
    /// Its timeout, and whether its clock runs: a request of the shell's
    /// queue gets its time once it is the one shown.
    pub timeout_ms: Option<u64>,
    pub armed: bool,
}

impl Pending {
    /// A call waiting with no timeout of its own.
    pub(super) fn new(id: u64, call: &Call, wait: Wait) -> Pending {
        Pending { id, conn: call.conn, request: call.id, wait, timeout_ms: None, armed: false }
    }
}

#[derive(Debug)]
pub(super) enum Wait {
    /// The shell's answer to request `serial` (a `run_request`, a
    /// `shell_request`).
    Shell { serial: u64, then: Then },
    /// A capture of the bridge's own (`super::owns_capture`).
    Capture { request: u64, then: Captured },
    /// A file job (`files::watch`).
    Files { job: JobId, then: Filed },
    /// A rename's links being rewritten.
    Links { from: String, to: String },
    /// Agent run `run` ends (`timeout_s`: what the caller was promised).
    RunEnds { run: RunId, timeout_s: u64 },
    /// Script run `run` ends.
    ScriptEnds { run: RunId, timeout_s: u64 },
    /// The vault's pane that shows the whole note `note`, chosen in
    /// window `window`'s inspector.
    PaneShown { window: WindowId, note: String },
    /// The note file `rel`, read.
    Read { rel: String },
    /// The clock, for the day's note's path.
    Clock { day: Option<LocalDate> },
}

/// What a shell answer is for.
#[derive(Debug)]
pub(super) enum Then {
    /// `app.run`: the command ran.
    Ran { command: String, title: String },
    /// `note.read`: the editors' text is in: the note's text now.
    Read { rel: String },
    /// `editor.*`: the editor's selection.
    Editor { window: WindowId },
    /// `inspector.show`, `inspector.hide`.
    Inspector { shown: bool },
}

/// What a capture's answer becomes.
#[derive(Debug)]
pub(super) enum Captured {
    /// `note.write`, `note.append`, `note.create`.
    Note,
    /// `daily.open`, `daily.add`.
    Day,
}

#[derive(Debug)]
pub(super) enum Filed {
    Renamed { from: String, to: String },
    Trashed { rel: String },
    /// `pane.close`.
    Pane { rel: String },
}

/// Call `call` waits for `wait`, `timeout_ms` at most (`None`: it ends by
/// itself).
pub(super) fn wait(model: &mut Model, call: &Call, wait: Wait, timeout_ms: Option<u64>, out: &mut Out) {
    let id = model.ids.serial();
    model.bridge.pending.push(Pending { timeout_ms, ..Pending::new(id, call, wait) });
    if let Some(ms) = timeout_ms {
        arm(model.bridge.pending.last_mut(), ms, out);
    }
}

fn arm(p: Option<&mut Pending>, ms: u64, out: &mut Out) {
    let Some(p) = p.filter(|p| !p.armed) else { return };
    p.armed = true;
    let id = p.id;
    out.time(TimeOp::Sleep { ms }, move |_| Reply::Bridge(BridgeReply::Timeout(id)));
}

/// The shell's request shown now gets its time.
fn arm_shown(model: &mut Model, out: &mut Out) {
    let Some(serial) = model.bridge.shell_requests.front().map(|(_, s)| *s) else { return };
    let p = model.bridge.pending.iter_mut().find(|p| matches!(&p.wait, Wait::Shell { serial: s, .. } if *s == serial));
    if let Some(ms) = p.as_ref().and_then(|p| p.timeout_ms) {
        arm(p, ms, out);
    }
}

/// Asks the shell `request` for `call`, answered with `then`; `timeout_ms`
/// from when the shell is shown it (one at a time).
pub(super) fn ask_shell(model: &mut Model, call: &Call, request: ShellRequest, then: Then, timeout_ms: u64, out: &mut Out) {
    let serial = model.ids.serial();
    model.bridge.shell_requests.push_back((request, serial));
    let id = model.ids.serial();
    model.bridge.pending.push(Pending { timeout_ms: Some(timeout_ms), ..Pending::new(id, call, Wait::Shell { serial, then }) });
    arm_shown(model, out);
}

/// Waits for the shell to say it ran the `run_request` numbered `serial`.
pub(super) fn wait_for_run(model: &mut Model, call: &Call, serial: u64, command: &str, title: &str, out: &mut Out) {
    let then = Then::Ran { command: command.to_string(), title: title.to_string() };
    wait(model, call, Wait::Shell { serial, then }, Some(SHELL_RUN_MS), out);
}

fn take(model: &mut Model, at: usize) -> Pending {
    model.bridge.pending.remove(at)
}

fn answer(out: &mut Out, p: &Pending, a: Answer) {
    reply(out, p.conn, p.request, a);
}

/// The calls of connection `conn` go (it closed), and what they asked of
/// the shell (the next request shows).
pub(super) fn closed(model: &mut Model, conn: u64, out: &mut Out) {
    let gone: Vec<u64> = model
        .bridge
        .pending
        .iter()
        .filter(|p| p.conn == conn)
        .filter_map(|p| if let Wait::Shell { serial, .. } = p.wait { Some(serial) } else { None })
        .collect();
    model.bridge.pending.retain(|p| p.conn != conn);
    model.bridge.shell_requests.retain(|(_, s)| !gone.contains(s));
    arm_shown(model, out);
}

// ----- the shell's answers -------------------------------------------------------------

/// The shell answered request `serial` (`Event::ShellAnswered`).
pub fn shell_answered(model: &mut Model, serial: u64, result: Result<Option<EditorState>, String>, out: &mut Out) {
    model.bridge.shell_requests.retain(|(_, s)| *s != serial);
    arm_shown(model, out);
    let Some(at) = model.bridge.pending.iter().position(|p| matches!(&p.wait, Wait::Shell { serial: s, .. } if *s == serial)) else { return };
    let p = take(model, at);
    let Wait::Shell { then, .. } = &p.wait else { return };
    match (then, result) {
        (Then::Ran { command, .. }, Ok(_)) => answer(out, &p, Ok(json!({ "command": command, "ran": true }))),
        (Then::Ran { title, .. }, Err(why)) => answer(out, &p, Err(error(FAILED, format!("“{title}” didn’t run: {why}")))),
        (Then::Read { rel }, _) => {
            let rel = rel.clone();
            read_now(model, &p, &rel, out);
        }
        (Then::Editor { window }, Ok(Some(state))) => {
            let a = editor_json(model, *window, &state);
            answer(out, &p, a);
        }
        (Then::Editor { .. }, Ok(None)) => answer(out, &p, Err(error(FAILED, "The editor answered nothing"))),
        (Then::Editor { .. }, Err(why)) => answer(out, &p, Err(error(FAILED, why))),
        (Then::Inspector { shown }, Ok(_)) => answer(out, &p, Ok(json!({ "inspector": if *shown { "shown" } else { "hidden" } }))),
        (Then::Inspector { .. }, Err(why)) => answer(out, &p, Err(error(FAILED, why))),
    }
}

/// An editor's answer as `editor.*` gives it.
fn editor_json(model: &Model, window: WindowId, s: &EditorState) -> Answer {
    let note = notes::find(model, s.note).ok_or_else(|| error(FAILED, "The editor’s note closed meanwhile"))?;
    if note.private.is_some() {
        return Err(error(FAILED, "The note is private"));
    }
    let truncated = s.text.chars().count() > super::SELECTION_CAP;
    let text: String = if truncated { s.text.chars().take(super::SELECTION_CAP).collect() } else { s.text.clone() };
    Ok(json!({
        "window": window.0,
        "path": note.path,
        "abs_path": note.abs(),
        "start": s.start,
        "end": s.end,
        "line": s.line,
        "text": text,
        "truncated": truncated,
    }))
}

// ----- notes' text -------------------------------------------------------------------

/// The note `rel` as `note.read` answers: an open note's text, else its
/// file's (read now).
pub(super) fn read_now(model: &mut Model, p: &Pending, rel: &str, out: &mut Out) {
    match open_text(model, rel) {
        Some(a) => answer(out, p, Ok(a)),
        None => {
            let Some(abs) = model.vault.as_ref().map(|v| v.abs(rel)) else {
                return answer(out, p, Err(error(super::NO_VAULT, "Sunderstone has no vault open")));
            };
            let id = model.ids.serial();
            let wait = Wait::Read { rel: rel.to_string() };
            model.bridge.pending.push(Pending { id, conn: p.conn, request: p.request, wait, timeout_ms: None, armed: false });
            out.fs(FsOp::Read { path: abs }, move |o| Reply::Bridge(BridgeReply::NoteRead { pending: id, out: o }));
        }
    }
}

/// The text Sunderstone has of `rel`, if the note is open.
fn open_text(model: &Model, rel: &str) -> Option<Value> {
    let root = &model.vault.as_ref()?.root;
    let n = model.notes.iter().find(|n| n.root == *root && n.path == rel && !n.discarded)?;
    Some(text_json(&n.path, &n.abs(), &n.public(), n.private.is_some(), n.dirty()))
}

/// `text`: of a private note its front matter, and `private` says so.
fn text_json(path: &str, abs: &str, text: &str, private: bool, unsaved: bool) -> Value {
    let mut said = json!({ "path": path, "abs_path": abs, "text": text, "unsaved": unsaved });
    if private {
        said["private"] = json!(true);
    }
    said
}

/// A note file read for `note.read`.
pub(super) fn note_read(model: &mut Model, pending: u64, answer_out: FsOutput, out: &mut Out) {
    let Some(at) = model.bridge.pending.iter().position(|p| p.id == pending) else { return };
    let p = take(model, at);
    let Wait::Read { rel } = &p.wait else { return };
    // Opened meanwhile: what the editor has.
    if let Some(a) = open_text(model, rel) {
        return answer(out, &p, Ok(a));
    }
    let abs = model.vault.as_ref().map(|v| v.abs(rel)).unwrap_or_default();
    let a = match answer_out {
        FsOutput::Read(file) if file.lossy => Err(error(FAILED, format!("“{rel}” isn’t UTF-8 text"))),
        FsOutput::Read(file) => {
            let private = sunderstone_lock::parts(&file.text);
            let text = private.map_or(file.text.as_str(), |p| p.front);
            Ok(text_json(rel, &abs, text, private.is_some(), false))
        }
        FsOutput::NotFound => Err(error(FAILED, format!("There’s no note “{rel}” in the vault"))),
        FsOutput::Failed(why) => Err(error(FAILED, format!("Couldn’t read “{rel}”: {why}"))),
        other => Err(error(FAILED, format!("Couldn’t read “{rel}”: {other:?}"))),
    };
    answer(out, &p, a);
}

// ----- the day's note ----------------------------------------------------------------

/// The clock answered `daily.path`.
pub(super) fn clock(model: &mut Model, pending: u64, now: TimeOutput, out: &mut Out) {
    let Some(at) = model.bridge.pending.iter().position(|p| p.id == pending) else { return };
    let p = take(model, at);
    let Wait::Clock { day } = p.wait else { return };
    let today = match now {
        TimeOutput::Now(t) => {
            model.now = Some(t);
            crate::dates::Moment::local(&t).map(|m| m.date)
        }
        _ => model.now.as_ref().and_then(crate::dates::Moment::local).map(|m| m.date),
    };
    let Some(day) = day.or(today) else { return reply(out, p.conn, p.request, Err(error(FAILED, "Sunderstone doesn’t know what day it is"))) };
    let Some(vault) = model.vault.as_ref() else { return reply(out, p.conn, p.request, Err(error(super::NO_VAULT, "Sunderstone has no vault open"))) };
    let path = daily::config(model).path_for(day);
    let open = model.notes.iter().any(|n| n.root == vault.root && n.path == path && !n.discarded && !n.missing);
    let exists = open || vault.index.has_file(&path);
    let link = crate::attachments::link_text(&vault.index, &path);
    let a = json!({ "path": path, "abs_path": vault.abs(&path), "link": link, "day": day.to_string(), "exists": exists });
    reply(out, p.conn, p.request, Ok(a));
}

// ----- after every update ----------------------------------------------------------------

/// Answers the calls whose news came (after every update).
pub fn settle(model: &mut Model, out: &mut Out) {
    if model.bridge.pending.is_empty() {
        model.bridge.captured.clear();
        return;
    }
    let mut i = 0;
    while i < model.bridge.pending.len() {
        match check(model, i) {
            Some(a) => {
                let p = take(model, i);
                answer(out, &p, a);
            }
            None => i += 1,
        }
    }
    let waiting: Vec<u64> = model.bridge.pending.iter().filter_map(|p| if let Wait::Capture { request, .. } = p.wait { Some(request) } else { None }).collect();
    model.bridge.captured.retain(|c| waiting.contains(&c.request));
}

/// Pending call `i`'s answer, if it has come.
fn check(model: &mut Model, i: usize) -> Option<Answer> {
    let p = &model.bridge.pending[i];
    match &p.wait {
        Wait::Capture { request, then } => {
            let at = model.bridge.captured.iter().position(|c| c.request == *request)?;
            let result = model.bridge.captured.remove(at);
            Some(captured(model, then, result))
        }
        Wait::Files { job, .. } => {
            let job = *job;
            if !model.files.knows(job) {
                return Some(Err(error(FAILED, "Sunderstone opened another vault meanwhile")));
            }
            let outcome = model.files.take_outcome(job)?;
            let Wait::Files { then, .. } = &model.bridge.pending[i].wait else { return None };
            let next = match (then, outcome) {
                (Filed::Renamed { from, to }, Ok(())) => Wait::Links { from: from.clone(), to: to.clone() },
                (Filed::Trashed { rel }, Ok(())) => {
                    let abs = model.vault.as_ref().map(|v| v.abs(rel)).unwrap_or_default();
                    return Some(Ok(json!({ "path": rel, "abs_path": abs, "trashed": true })));
                }
                (Filed::Pane { rel }, Ok(())) => {
                    let abs = model.vault.as_ref().map(|v| v.abs(rel)).unwrap_or_default();
                    return Some(Ok(json!({ "path": rel, "abs_path": abs, "removed": true })));
                }
                (_, Err(why)) => return Some(Err(error(FAILED, why))),
            };
            model.bridge.pending[i].wait = next;
            check(model, i)
        }
        Wait::Links { from, to } => {
            if !model.files.links_done() {
                return None;
            }
            let abs = model.vault.as_ref().map(|v| v.abs(to)).unwrap_or_default();
            Some(Ok(json!({ "path": to, "abs_path": abs, "from": from })))
        }
        Wait::RunEnds { run, .. } => match model.agents.run(*run) {
            None => Some(Err(error(FAILED, format!("Run {} was dismissed before it ended", run.0)))),
            Some(r) if r.running() => None,
            Some(r) => Some(Ok(super::runs::ended_json(r))),
        },
        Wait::ScriptEnds { run, .. } => match model.scripts.run(*run) {
            None => Some(Err(error(FAILED, "Sunderstone opened another vault before the script ended"))),
            Some(r) if r.running() => None,
            Some(r) => Some(super::scripts::ended_json(model, r)),
        },
        Wait::PaneShown { window, note } => {
            let pane = model.panes.list.iter().find(|p| p.scope.is_empty() && !p.closing && p.loaded && p.shows_whole(note))?;
            let shown = model.windows.iter().find(|w| w.id == *window).is_none_or(|w| w.pane_request == Some(pane.id));
            if !shown {
                return None;
            }
            super::pane_json(model, pane.id).map(Ok)
        }
        Wait::Shell { .. } | Wait::Read { .. } | Wait::Clock { .. } => None,
    }
}

/// A capture's answer as the call gives it.
fn captured(model: &Model, then: &Captured, r: CaptureResult) -> Answer {
    if !r.ok {
        return Err(error(FAILED, r.message.unwrap_or_else(|| "Sunderstone couldn’t do that".into())));
    }
    let path = r.path.unwrap_or_default();
    let abs = model.vault.as_ref().map(|v| v.abs(&path)).unwrap_or_else(|| path.clone());
    Ok(match then {
        Captured::Note => json!({ "path": path, "abs_path": abs, "created": r.created }),
        Captured::Day => json!({ "path": path, "abs_path": abs, "link": r.link }),
    })
}

// ----- timeouts ---------------------------------------------------------------------

/// Pending call `id`'s time is up (if it still waits).
pub(super) fn timed_out(model: &mut Model, id: u64, out: &mut Out) {
    let Some(at) = model.bridge.pending.iter().position(|p| p.id == id) else { return };
    let p = take(model, at);
    if let Wait::Shell { serial, .. } = &p.wait {
        let serial = *serial;
        model.bridge.shell_requests.retain(|(_, s)| *s != serial);
        arm_shown(model, out);
    }
    let a = match &p.wait {
        Wait::Shell { then: Then::Ran { title, .. }, .. } => {
            Err(error(FAILED, format!("Sunderstone’s window didn’t say it ran “{title}” within {} s", SHELL_RUN_MS / 1000)))
        }
        // No answer from the editors: what Sunderstone has.
        Wait::Shell { then: Then::Read { rel }, .. } => {
            let rel = rel.clone();
            return read_now(model, &p, &rel, out);
        }
        Wait::Shell { then: Then::Editor { window }, .. } => Err(error(
            FAILED,
            format!(
                "Window {}’s editor didn’t answer within {} s (does it show the note, not in Reading view?)",
                window.0,
                EDITOR_MS / 1000
            ),
        )),
        Wait::Shell { then: Then::Inspector { .. }, .. } => Err(error(FAILED, "Sunderstone’s window didn’t answer")),
        Wait::RunEnds { run, timeout_s } => Err(error(
            FAILED,
            format!(
                "Run {} is still running after {timeout_s} s (it goes on: sunderstone agent runs shows it, sunderstone agent cancel {} stops it)",
                run.0, run.0
            ),
        )),
        Wait::ScriptEnds { run, timeout_s } => {
            let (name, folder) = model.scripts.run(*run).map(|r| (r.name.clone(), r.folder.clone())).unwrap_or_default();
            let place = if folder.is_empty() { String::new() } else { format!(" --folder '{folder}'") };
            Err(error(
                FAILED,
                format!("“{name}” is still running after {timeout_s} s (it goes on: sunderstone script cancel {name}{place} stops it)"),
            ))
        }
        Wait::PaneShown { note, .. } => Err(error(FAILED, format!("The pane of “{note}” didn’t show within {} s", PANE_MS / 1000))),
        Wait::Capture { .. } | Wait::Files { .. } | Wait::Links { .. } | Wait::Read { .. } | Wait::Clock { .. } => return,
    };
    answer(out, &p, a);
}
