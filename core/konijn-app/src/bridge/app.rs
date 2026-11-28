//! The app's commands, the editor, the sidebar, the inspector, windows and
//! tabs: `app.commands`, `app.run`, `editor.*`, `sidebar.show`,
//! `sidebar.hide`, `inspector.*`, `window.*`, `tab.*`.
//!
//! `app.run` runs a core command in the core (over remote access, none that
//! starts an agent or a script: `agent.*`, `agent.skill:<name>`); one that needs the editor's
//! selection, and the shell's own, go to the shell through `run_request`
//! (as the palette's do) and are answered once the shell says it ran them.
//! `editor.*` and `inspector.*` are asked of the shell ([`ShellRequest`]).

use serde_json::{Value, json};

use super::waits::{self, EditorOp, ShellRequest, Then};
use super::{BridgeError, Call, FAILED, error, invalid, required, text};
use crate::Out;
use crate::commands::{self, Owner, Source};
use crate::ids::WindowId;
use crate::model::Model;
use crate::view::{self, CommandView};
use crate::windows::{self, OpenHow};
use crate::{agents, sidebar};

// ----- commands ----------------------------------------------------------------------

/// A command as `app.commands` lists it.
fn command_json(c: &CommandView) -> Value {
    json!({
        "id": c.id,
        "title": format!("{}: {}", c.category, c.name),
        "name": c.name,
        "category": c.category,
        "owner": if c.owner == Owner::Core { "core" } else { "shell" },
        "enabled": c.enabled,
        "keys": c.keys,
        "shortcut": c.shortcut,
    })
}

pub(super) fn commands(model: &mut Model, call: Call, out: &mut Out) {
    let list: Vec<Value> = view::command_views(model).iter().filter(|c| c.palette).map(command_json).collect();
    call.answer(out, Ok(json!({ "commands": list })));
}

/// Why command `c` can't run now, in words.
fn why_disabled(model: &Model, c: &commands::CommandSpec) -> String {
    let note = windows::active_note(model).is_some();
    if model.shell.lacks(c.id) {
        return "Konijn can’t do that here".into();
    }
    if model.vault.is_none() {
        return "Konijn has no vault open".into();
    }
    match c.id {
        "go.back" => "there’s nothing to go back to".into(),
        "go.forward" => "there’s nothing to go forward to".into(),
        id if id.starts_with("window.") => "the window has one tab".into(),
        id if id.starts_with("agent.") => "agents don’t run here".into(),
        id if id.starts_with("table.") => "the caret isn’t in a table".into(),
        _ if !note => "no note is open in the active window".into(),
        _ if c.context.is_some() => "it works in a note’s text: the keyboard isn’t in the note’s editor".into(),
        _ => "it can’t run now".into(),
    }
}

pub(super) fn run(model: &mut Model, call: Call, out: &mut Out) {
    let id = match required(&call.params, "command") {
        Ok(id) => id.to_string(),
        Err(e) => return call.answer(out, Err(e)),
    };
    if call.remote && super::remote::refused_command(&id) {
        let msg = format!("“{id}” starts an agent or a script, which remote access can’t do (only Konijn on this Mac can)");
        return call.answer(out, Err(error(FAILED, msg)));
    }
    if let Some(skill) = agents::skill_command(&id) {
        let known = view::command_views(model).iter().any(|c| c.id == id);
        if !known {
            let msg = format!("The active note’s folder has no skill “{skill}” (konijn app commands lists the commands)");
            return call.answer(out, Err(invalid(msg)));
        }
        let before = model.agents.runs.first().map(|r| r.id);
        commands::run(model, &id, Source::Api, out);
        let started = model.agents.runs.first().filter(|r| Some(r.id) != before).map(|r| r.id.0);
        return call.answer(out, Ok(json!({ "command": id, "ran": true, "run": started })));
    }
    let Some(c) = commands::spec(&id) else {
        return call.answer(out, Err(invalid(format!("Konijn has no command “{id}” (konijn app commands lists them)"))));
    };
    let title = c.title();
    if !commands::enabled(model, c, model.focus) {
        let why = why_disabled(model, c);
        return call.answer(out, Err(error(FAILED, format!("“{title}” can’t run now: {why}"))));
    }
    let shell = model.bridge.info.as_ref().is_some_and(|i| i.shell);
    let before = model.run_request.as_ref().map(|(_, n)| *n);
    match c.owner {
        Owner::Core => {
            commands::run(model, &id, Source::Api, out);
            // It needs the editor's selection: the shell runs it there.
            match model.run_request.as_ref().map(|(_, n)| *n).filter(|n| Some(*n) != before) {
                Some(serial) if shell => waits::wait_for_run(model, &call, serial, &id, &title, out),
                Some(_) => {
                    model.run_request = None;
                    call.answer(out, Err(error(FAILED, format!("“{title}” works in the editor, and there’s no editor here"))));
                }
                None => call.answer(out, Ok(json!({ "command": id, "ran": true }))),
            }
        }
        Owner::Shell if !shell => {
            call.answer(out, Err(error(FAILED, format!("“{title}” is the window’s own command, and there’s no window here to run it"))));
        }
        Owner::Shell => {
            commands::note_recent(model, &id);
            let serial = model.ids.serial();
            model.run_request = Some((id.clone(), serial));
            waits::wait_for_run(model, &call, serial, &id, &title, out);
        }
    }
}

// ----- the editor --------------------------------------------------------------------

/// The window an editor call is about (`window`, else the active one),
/// if its editor can be asked.
fn editor_window(model: &Model, params: &Value) -> Result<WindowId, BridgeError> {
    if !model.bridge.info.as_ref().is_some_and(|i| i.shell) {
        return Err(error(FAILED, "There’s no editor here to ask (the editor commands work in Konijn on the Mac)"));
    }
    let w = match params.get("window").and_then(Value::as_u64) {
        Some(id) => model.windows.iter().find(|w| w.id.0 == id).ok_or_else(|| error(FAILED, format!("There’s no window {id} (konijn window list)")))?,
        None => windows::active_window(model).ok_or_else(|| error(FAILED, "Konijn has no window open"))?,
    };
    if w.note.is_none() {
        return Err(error(FAILED, format!("Window {} shows no note", w.id.0)));
    }
    if w.pending.is_some() {
        return Err(error(FAILED, format!("Window {} is opening a note: ask again in a moment", w.id.0)));
    }
    if w.reading {
        return Err(error(FAILED, format!("Window {} shows its note in Reading view, which has no editor (View ▸ Reading View turns it off)", w.id.0)));
    }
    Ok(w.id)
}

fn ask_editor(model: &mut Model, call: Call, op: Result<EditorOp, BridgeError>, out: &mut Out) {
    let asked = op.and_then(|op| Ok((editor_window(model, &call.params)?, op)));
    match asked {
        Ok((window, op)) => {
            waits::ask_shell(model, &call, ShellRequest::Editor { window, op }, Then::Editor { window }, waits::EDITOR_MS, out);
        }
        Err(e) => call.answer(out, Err(e)),
    }
}

pub(super) fn editor_selection(model: &mut Model, call: Call, out: &mut Out) {
    ask_editor(model, call, Ok(EditorOp::Selection), out);
}

/// `START:END`, UTF-16 offsets.
fn range(s: &str) -> Option<(u32, u32)> {
    let (a, b) = s.split_once(':')?;
    let (a, b) = (a.trim().parse().ok()?, b.trim().parse().ok()?);
    (a <= b).then_some((a, b))
}

pub(super) fn editor_select(model: &mut Model, call: Call, out: &mut Out) {
    let p = &call.params;
    let line = p.get("line").filter(|v| !v.is_null());
    let find = p.get("find").filter(|v| !v.is_null());
    let given = [line.is_some(), text(p, "range").is_some(), find.is_some()].iter().filter(|g| **g).count();
    let op = if given != 1 {
        Err(invalid("Say one of “line”, “range”, “find” (--line N, --range START:END, --find TEXT)"))
    } else if let Some(l) = line {
        match l.as_u64().filter(|l| *l > 0) {
            Some(l) => Ok(EditorOp::SelectLine(u32::try_from(l).unwrap_or(u32::MAX))),
            None => Err(invalid("“line” must be a line number, from 1")),
        }
    } else if let Some(r) = text(p, "range") {
        range(r).map(|(start, end)| EditorOp::SelectRange { start, end }).ok_or_else(|| invalid(format!("“range” must be START:END, UTF-16 offsets with START ≤ END (not “{r}”)")))
    } else {
        match find.and_then(Value::as_str).filter(|f| !f.is_empty()) {
            Some(f) => Ok(EditorOp::Find(f.to_string())),
            None => Err(invalid("“find” must be a text to look for")),
        }
    };
    ask_editor(model, call, op, out);
}

pub(super) fn editor_insert(model: &mut Model, call: Call, out: &mut Out) {
    let op = match call.params.get("text").and_then(Value::as_str) {
        Some(t) => Ok(EditorOp::Insert(t.to_string())),
        None => Err(invalid("“text” is missing (what to insert)")),
    };
    ask_editor(model, call, op, out);
}

pub(super) fn editor_focus(model: &mut Model, call: Call, out: &mut Out) {
    let op = match call.params.get("line").and_then(Value::as_u64) {
        Some(l) => Ok(EditorOp::Focus(u32::try_from(l).unwrap_or(u32::MAX))),
        None => Err(invalid("“line” is missing (the item’s line, from 1; 0 for the whole note)")),
    };
    ask_editor(model, call, op, out);
}

// ----- the sidebar and the inspector ----------------------------------------------------

fn set_sidebar(model: &mut Model, call: Call, visible: bool, out: &mut Out) {
    sidebar::set_visible(model, visible, out);
    call.answer(out, Ok(json!({ "sidebar": if visible { "shown" } else { "hidden" } })));
}

pub(super) fn sidebar_show(model: &mut Model, call: Call, out: &mut Out) {
    set_sidebar(model, call, true, out);
}

pub(super) fn sidebar_hide(model: &mut Model, call: Call, out: &mut Out) {
    set_sidebar(model, call, false, out);
}

fn set_inspector(model: &mut Model, call: Call, shown: bool, out: &mut Out) {
    if !model.bridge.info.as_ref().is_some_and(|i| i.shell) {
        return call.answer(out, Err(error(FAILED, "There’s no window here to show the inspector in")));
    }
    if model.vault.is_none() {
        return call.answer(out, Err(error(super::NO_VAULT, "Konijn has no vault open")));
    }
    waits::ask_shell(model, &call, ShellRequest::Inspector { shown }, Then::Inspector { shown }, waits::EDITOR_MS, out);
}

pub(super) fn inspector_show(model: &mut Model, call: Call, out: &mut Out) {
    set_inspector(model, call, true, out);
}

pub(super) fn inspector_hide(model: &mut Model, call: Call, out: &mut Out) {
    set_inspector(model, call, false, out);
}

// ----- windows and tabs ---------------------------------------------------------------

/// A window as `window.list` lists it.
fn window_json(model: &Model, w: &windows::Window) -> Value {
    let note = w.note.and_then(|n| crate::notes::find(model, n));
    let title = match note {
        Some(n) => crate::paths::display_name(&n.path, false).to_string(),
        None => model.vault.as_ref().map(|v| v.name.clone()).unwrap_or_else(|| "Konijn".into()),
    };
    json!({
        "id": w.id.0,
        "title": title,
        "note": note.map(|n| n.path.clone()),
        "active": model.active == Some(w.id),
        "group": w.group,
        "reading": w.reading,
    })
}

pub(super) fn window_list(model: &mut Model, call: Call, out: &mut Out) {
    let list: Vec<Value> = model.windows.iter().map(|w| window_json(model, w)).collect();
    call.answer(out, Ok(json!({ "windows": list, "active": model.active.map(|w| w.0) })));
}

/// The window `key` names (`None`: the parameter isn't there).
fn window_param(model: &Model, params: &Value, key: &str) -> Result<Option<WindowId>, BridgeError> {
    match params.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(v) => {
            let id = v.as_u64().ok_or_else(|| invalid(format!("“{key}” must be a window’s id")))?;
            match model.windows.iter().find(|w| w.id.0 == id) {
                Some(w) => Ok(Some(w.id)),
                None => Err(error(FAILED, format!("There’s no window {id} (konijn window list)"))),
            }
        }
    }
}

pub(super) fn window_focus(model: &mut Model, call: Call, out: &mut Out) {
    let found = window_param(model, &call.params, "window").and_then(|w| w.ok_or_else(|| invalid("“window” is missing (its id)")));
    match found {
        Ok(w) => {
            windows::activate(model, w, out);
            call.answer(out, Ok(json!({ "window": w.0, "active": true })));
        }
        Err(e) => call.answer(out, Err(e)),
    }
}

pub(super) fn tab_new(model: &mut Model, call: Call, out: &mut Out) {
    let rel = match text(&call.params, "path") {
        Some(path) => {
            if let Err(e) = super::vault_root(model, &call.params) {
                return call.answer(out, Err(e));
            }
            match windows::note_at(model, path) {
                Some(rel) => Some(rel),
                None => return call.answer(out, Err(error(FAILED, format!("There’s no note “{path}” in the vault")))),
            }
        }
        None => None,
    };
    if model.vault.is_none() {
        return call.answer(out, Err(error(super::NO_VAULT, "Konijn has no vault open")));
    }
    // A note has one tab at most: its own comes forward.
    if let Some((w, _)) = rel.as_deref().and_then(|r| windows::showing(model, r)) {
        windows::activate(model, w, out);
        return call.answer(out, Ok(json!({ "window": w.0, "path": rel, "new": false })));
    }
    windows::new_tab(model, out);
    let Some(w) = model.active else { return call.answer(out, Err(error(FAILED, "The tab didn’t open"))) };
    if let Some(rel) = &rel {
        windows::open(model, w, rel, OpenHow::default(), out);
    }
    call.answer(out, Ok(json!({ "window": w.0, "path": rel, "new": true })));
}

pub(super) fn tab_close(model: &mut Model, call: Call, out: &mut Out) {
    let w = match window_param(model, &call.params, "window") {
        Ok(Some(w)) => w,
        Ok(None) => match model.active {
            Some(w) => w,
            None => return call.answer(out, Err(error(FAILED, "Konijn has no tab open"))),
        },
        Err(e) => return call.answer(out, Err(e)),
    };
    if model.windows.len() < 2 {
        return call.answer(out, Err(error(FAILED, "That’s the last tab: closing it would quit Konijn")));
    }
    windows::close(model, w, out);
    call.answer(out, Ok(json!({ "closed": w.0, "active": model.active.map(|a| a.0) })));
}
