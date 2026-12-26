//! Notes and days: `note.read`, `note.write`, `note.append`,
//! `note.create`, `note.rename`, `note.trash`, `note.search`, `daily.path`,
//! `daily.open`, `daily.add`.
//!
//! Reading an open note asks the shell for the editors' text first
//! ([`ShellRequest::Flush`]), so what is answered is what the user sees.
//! Writes go through the core's note text protocol, as captures do (they
//! are captures of the bridge's own, [`super::owns_capture`]): a note open
//! in an editor gets the change as edits and is answered once saved; a
//! closed one is written only if unchanged since it was read. Renames and
//! the Trash are the core's file jobs (links follow a rename).

use serde_json::{Value, json};

use super::waits::{self, Captured, Filed, ShellRequest, Then, Wait};
use super::{BridgeError, BridgeReply, Call, FAILED, OWN, error, flag, folder_rel, invalid, required, text, vault_root};
use crate::capabilities::TimeOp;
use crate::plugins::daily::CaptureAction;
use crate::model::{Model, Reply};
use crate::paths::{self, file_name, has_hidden_component};
use crate::search::{self, Options};
use crate::plugins::daily;
use crate::{Out, dates, files, windows};

/// The most `note.search` answers.
pub const SEARCH_LIMIT: usize = 30;

/// The existing note `said` names (a path or a link's name).
fn existing(model: &Model, said: &str) -> Result<String, BridgeError> {
    let rel = windows::note_at(model, said).ok_or_else(|| error(FAILED, format!("There’s no note “{said}” in the vault")))?;
    let vault = model.vault.as_ref().ok_or_else(|| error(super::NO_VAULT, "Sunderstone has no vault open"))?;
    let open = model.notes.iter().any(|n| n.root == vault.root && n.path == rel && !n.discarded && !n.missing);
    if open || vault.index.has_file(&rel) {
        Ok(rel)
    } else {
        Err(error(FAILED, format!("There’s no note “{said}” in the vault")))
    }
}

/// Where a note `said` is or would be: an existing note it names, else
/// the vault-relative path it says (`.md` added when it has no extension).
fn note_path(model: &Model, said: &str) -> Result<String, BridgeError> {
    if let Ok(rel) = existing(model, said) {
        return Ok(rel);
    }
    let vault = model.vault.as_ref().ok_or_else(|| error(super::NO_VAULT, "Sunderstone has no vault open"))?;
    let rel = vault.rel(said.trim()).ok_or_else(|| invalid(format!("“{said}” isn’t in the vault ({})", vault.root)))?;
    if rel.is_empty() || vault.is_folder(&rel) {
        return Err(invalid(format!("“{said}” is a folder, not a note")));
    }
    if has_hidden_component(&rel) {
        return Err(invalid(format!("“{rel}” is in a hidden folder: Sunderstone doesn’t keep notes there")));
    }
    let rel = if paths::extension(file_name(&rel)).is_empty() { format!("{rel}.{}", paths::NOTE_EXT) } else { rel };
    if !paths::is_note(file_name(&rel)) {
        return Err(invalid(format!("“{rel}” isn’t a note (a .md file)")));
    }
    Ok(rel)
}

/// A capture of the bridge's own for `call`, answered as `then`.
fn capture(model: &mut Model, call: &Call, action: CaptureAction, then: Captured, out: &mut Out) {
    let request = OWN | model.ids.serial();
    daily::capture(model, request, action);
    waits::wait(model, call, Wait::Capture { request, then }, None, out);
}

/// The text a call brings (`text`), as it is.
fn text_param(params: &Value) -> Option<String> {
    params.get("text").and_then(Value::as_str).map(str::to_string)
}

// ----- reading -----------------------------------------------------------------------

pub(super) fn read(model: &mut Model, call: Call, out: &mut Out) {
    let found = (|| {
        vault_root(model, &call.params)?;
        match text(&call.params, "path") {
            Some(said) => existing(model, said),
            None => windows::active_path(model).ok_or_else(|| error(FAILED, "No note is open in Sunderstone’s active window: say which (sunderstone note read <path>)")),
        }
    })();
    let rel = match found {
        Ok(rel) => rel,
        Err(e) => return call.answer(out, Err(e)),
    };
    if model.bridge.info.as_ref().is_some_and(|i| i.shell) {
        // The editors' unsent text first.
        return waits::ask_shell(model, &call, ShellRequest::Flush, Then::Read { rel }, waits::FLUSH_MS, out);
    }
    let id = model.ids.serial();
    let p = waits::Pending::new(id, &call, Wait::Read { rel: rel.clone() });
    waits::read_now(model, &p, &rel, out);
}

// ----- writing -----------------------------------------------------------------------

pub(super) fn write(model: &mut Model, call: Call, out: &mut Out) {
    let prepared = (|| {
        vault_root(model, &call.params)?;
        let rel = note_path(model, required(&call.params, "path")?)?;
        let text = text_param(&call.params).ok_or_else(|| invalid("“text” is missing (the note’s new text)"))?;
        Ok::<_, BridgeError>((rel, text))
    })();
    match prepared {
        Ok((path, text)) => capture(model, &call, CaptureAction::WriteNote { path, text, new: false }, Captured::Note, out),
        Err(e) => call.answer(out, Err(e)),
    }
}

pub(super) fn append(model: &mut Model, call: Call, out: &mut Out) {
    let prepared = (|| {
        vault_root(model, &call.params)?;
        let said = required(&call.params, "path")?;
        let rel = existing(model, said).map_err(|_| error(FAILED, format!("There’s no note “{said}” in the vault (sunderstone note create makes one)")))?;
        let text = text_param(&call.params).ok_or_else(|| invalid("“text” is missing (what to add)"))?;
        if text.trim().is_empty() {
            return Err(invalid("“text” is empty: nothing to add"));
        }
        Ok((rel, text))
    })();
    match prepared {
        Ok((path, text)) => capture(model, &call, CaptureAction::AppendToNote { path, text }, Captured::Note, out),
        Err(e) => call.answer(out, Err(e)),
    }
}

pub(super) fn create(model: &mut Model, call: Call, out: &mut Out) {
    let prepared = (|| {
        vault_root(model, &call.params)?;
        let said = required(&call.params, "path")?;
        if let Ok(rel) = existing(model, said) {
            return Err(error(FAILED, format!("“{rel}” exists already (sunderstone note write replaces its text)")));
        }
        let rel = note_path(model, said)?;
        Ok((rel, text_param(&call.params).unwrap_or_default()))
    })();
    match prepared {
        Ok((path, text)) => capture(model, &call, CaptureAction::WriteNote { path, text, new: true }, Captured::Note, out),
        Err(e) => call.answer(out, Err(e)),
    }
}

// ----- renaming and the Trash -------------------------------------------------------

pub(super) fn rename(model: &mut Model, call: Call, out: &mut Out) {
    let prepared = (|| {
        let root = vault_root(model, &call.params)?;
        let rel = existing(model, required(&call.params, "path")?)?;
        let name = required(&call.params, "name")?;
        let name = name.strip_suffix(".md").unwrap_or(name).trim().to_string();
        if name.contains('/') {
            return Err(invalid("A name can’t have “/” in it: the note stays in its folder"));
        }
        Ok::<_, BridgeError>((root, rel, name))
    })();
    let (root, rel, name) = match prepared {
        Ok(p) => p,
        Err(e) => return call.answer(out, Err(e)),
    };
    match files::rename_job(model, &rel, &name) {
        Ok((job, to)) => {
            files::watch(model, job);
            waits::wait(model, &call, Wait::Files { job, then: Filed::Renamed { from: rel, to } }, None, out);
        }
        Err(None) if name.is_empty() => call.answer(out, Err(invalid("“name” is empty"))),
        Err(None) => call.answer(out, Ok(json!({ "path": rel, "abs_path": paths::join(&root, &rel), "from": rel }))),
        Err(Some(why)) => call.answer(out, Err(error(FAILED, format!("“{rel}” can’t be renamed “{name}”: {why}")))),
    }
}

pub(super) fn trash(model: &mut Model, call: Call, out: &mut Out) {
    let found = (|| {
        vault_root(model, &call.params)?;
        existing(model, required(&call.params, "path")?)
    })();
    let rel = match found {
        Ok(rel) => rel,
        Err(e) => return call.answer(out, Err(e)),
    };
    match files::trash(model, &rel) {
        Some(job) => {
            files::watch(model, job);
            waits::wait(model, &call, Wait::Files { job, then: Filed::Trashed { rel } }, None, out);
        }
        None => call.answer(out, Err(error(super::NO_VAULT, "Sunderstone has no vault open"))),
    }
}

// ----- searching ----------------------------------------------------------------------

pub(super) fn search(model: &mut Model, call: Call, out: &mut Out) {
    let answer = (|| {
        vault_root(model, &call.params)?;
        let query = required(&call.params, "query")?;
        let folder = folder_rel(model, text(&call.params, "folder"))?;
        let titles = flag(&call.params, "titles")?.unwrap_or(false);
        let vault = model.vault.as_ref().ok_or_else(|| error(super::NO_VAULT, "Sunderstone has no vault open"))?;
        let options = Options { full_text: !titles, folder: &folder, limit: SEARCH_LIMIT, recent: &model.recent_notes, current: None };
        let hits: Vec<Value> = search::search(&vault.index, &model.corpus, query, &options)
            .into_iter()
            .map(|h| {
                json!({
                    "path": h.path,
                    "abs_path": vault.abs(&h.path),
                    "title": h.name,
                    "folder": h.folder,
                    "line": h.line,
                    "snippet": h.snippet,
                })
            })
            .collect();
        let complete = titles || model.reader.complete();
        Ok(json!({ "results": hits, "complete": complete }))
    })();
    call.answer(out, answer);
}

// ----- days --------------------------------------------------------------------------

/// The day a call names (`day`, YYYY-MM-DD), if it does.
fn day_param(params: &Value) -> Result<Option<sunderstone_markdown::LocalDate>, BridgeError> {
    match text(params, "day") {
        None => Ok(None),
        Some(d) => dates::day_from_str(d).map(Some).ok_or_else(|| invalid(format!("“{d}” isn’t a day (YYYY-MM-DD)"))),
    }
}

pub(super) fn daily_path(model: &mut Model, call: Call, out: &mut Out) {
    let day = match vault_root(model, &call.params).and_then(|_| day_param(&call.params)) {
        Ok(day) => day,
        Err(e) => return call.answer(out, Err(e)),
    };
    let id = model.ids.serial();
    model.bridge.pending.push(waits::Pending::new(id, &call, Wait::Clock { day }));
    out.time(TimeOp::Now, move |o| Reply::Bridge(BridgeReply::Now { pending: id, out: o }));
}

pub(super) fn daily_open(model: &mut Model, call: Call, out: &mut Out) {
    match vault_root(model, &call.params).and_then(|_| day_param(&call.params)) {
        Ok(day) => {
            let day = day.map(|d| d.to_string());
            capture(model, &call, CaptureAction::OpenDailyNote { day }, Captured::Day, out);
        }
        Err(e) => call.answer(out, Err(e)),
    }
}

pub(super) fn daily_add(model: &mut Model, call: Call, out: &mut Out) {
    let prepared = (|| {
        vault_root(model, &call.params)?;
        let day = day_param(&call.params)?.map(|d| d.to_string());
        let body = text_param(&call.params).ok_or_else(|| invalid("“text” is missing (what to add)"))?;
        let title = text(&call.params, "title").map(|t| t.split_whitespace().collect::<Vec<_>>().join(" "));
        let text = match title {
            Some(t) => daily::capture::lines(&[&t, &daily::capture::clean_text(&body)]),
            None => body,
        };
        if text.trim().is_empty() {
            return Err(invalid("“text” is empty: nothing to add"));
        }
        Ok::<_, BridgeError>((day, text))
    })();
    match prepared {
        Ok((day, text)) => capture(model, &call, CaptureAction::AddToToday { text: Some(text), files: Vec::new(), day }, Captured::Day, out),
        Err(e) => call.answer(out, Err(e)),
    }
}
