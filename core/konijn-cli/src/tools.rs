//! The operations `konijn mcp` offers as tools and the command line as
//! commands: their schemas, and how each is done (through the app, or,
//! for panes, on the files when the app can't).

use std::os::unix::net::UnixStream;
use std::time::Duration;

use konijn_app::bridge::{self, APPROVE_TIMEOUT_MS, INVALID_PARAMS, NO_VAULT, OTHER_VAULT};
use serde_json::{Value, json};

use crate::client::{self, CallError};
use crate::{Env, blocks, files};

/// Why a tool failed.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolError {
    /// A JSON-RPC style code (`konijn_app::bridge`), or [`NOT_RUNNING`].
    pub code: i64,
    pub message: String,
}

/// The app isn't running (and the operation needs it).
pub const NOT_RUNNING: i64 = -32003;

impl ToolError {
    pub fn invalid(message: impl Into<String>) -> ToolError {
        ToolError { code: INVALID_PARAMS, message: message.into() }
    }

    pub fn failed(message: impl Into<String>) -> ToolError {
        ToolError { code: bridge::FAILED, message: message.into() }
    }
}

impl From<CallError> for ToolError {
    fn from(e: CallError) -> ToolError {
        match e {
            CallError::NotRunning => ToolError { code: NOT_RUNNING, message: "Konijn isn’t running, so this can’t be done (panes can: they are files)".into() },
            CallError::Remote { code, message } => ToolError { code, message },
            CallError::Broken(why) => ToolError::failed(format!("couldn’t talk to Konijn: {why}")),
        }
    }
}

/// A tool: its name, title, description and input schema.
pub struct Tool {
    pub name: &'static str,
    pub title: &'static str,
    pub description: &'static str,
    pub read_only: bool,
    pub destructive: bool,
    pub schema: fn() -> Value,
}

fn object(properties: Value, required: &[&str]) -> Value {
    json!({ "type": "object", "properties": properties, "required": required, "additionalProperties": false })
}

const PANE_REF: &str = "The pane: its name (the file's name without .md) or the path of its file (vault-relative or absolute).";
const FOLDER: &str = "The vault folder whose pane it is (vault-relative or absolute; ./ and ../ from the working folder). Default: the vault's own panes, shown in every window. A folder's panes show while a note in it (or below) is open.";

pub const TOOLS: &[Tool] = &[
    Tool {
        name: "ui_state",
        title: "What the user sees in Konijn",
        description: "What the user is looking at in Konijn, the app they view and edit their notes in: the open vault, the active note (path relative to the vault, absolute path, title, folder), the text they selected (UTF-16 offsets, first line, the text up to 4000 characters), the panes beside the note, the open windows (tabs) and the agent runs. Needs the app.",
        read_only: true,
        destructive: false,
        schema: || object(json!({}), &[]),
    },
    Tool {
        name: "ui_open",
        title: "Open a note in Konijn",
        description: "Opens a note in Konijn for the user (its tab if it has one), optionally with the caret at a line, or in a new tab. Use it to show the user a note you wrote or changed. Needs the app.",
        read_only: false,
        destructive: false,
        schema: || {
            object(
                json!({
                    "path": { "type": "string", "description": "The note: vault-relative or absolute path, or its name as a [[link]] has it." },
                    "line": { "type": "integer", "minimum": 1, "description": "Put the caret at the start of this line (1-based)." },
                    "new_tab": { "type": "boolean", "description": "Open it in a new tab." },
                }),
                &["path"],
            )
        },
    },
    Tool {
        name: "ui_reveal",
        title: "Reveal a file in Konijn",
        description: "Shows a note or folder in Konijn's sidebar (its folders opened, selected, scrolled to); hidden files, or with finder, in the Finder. Needs the app.",
        read_only: false,
        destructive: false,
        schema: || {
            object(
                json!({
                    "path": { "type": "string", "description": "Vault-relative or absolute path." },
                    "finder": { "type": "boolean", "description": "Show it in the Finder instead." },
                }),
                &["path"],
            )
        },
    },
    Tool {
        name: "ui_notify",
        title: "Notify the user",
        description: "Sends the user a system notification from Konijn (and a notice in its window): for news they should see even when they look elsewhere, such as a long task being done. Keep it short. Needs the app.",
        read_only: false,
        destructive: false,
        schema: || {
            object(
                json!({
                    "text": { "type": "string", "description": "What to say (a sentence or two)." },
                    "title": { "type": "string", "description": "A bold first line." },
                }),
                &["text"],
            )
        },
    },
    Tool {
        name: "panes_list",
        title: "List the panes",
        description: "Lists the vault's panes: the Markdown files in .konijn/panes folders that Konijn shows beside the notes (path, name, folder, title, pinned, order, icon, and with the app whether the active window shows it).",
        read_only: true,
        destructive: false,
        schema: || object(json!({}), &[]),
    },
    Tool {
        name: "panes_put",
        title: "Write a pane",
        description: "Writes a pane: <folder>/.konijn/panes/<name>.md, which Konijn shows beside the notes (made or replaced; returns its path). The body is Markdown: a line that is only ![[note#^block-id]], ![[note#Heading]] or ![[note]] shows that part of the note live, and the user's edits there go into the note; [Label](konijn://open?path=<note>&line=<n>) links open notes. The frontmatter the file has (the user may have pinned it) is kept unless the body brings its own; title, pinned, order and icon set those properties.",
        read_only: false,
        destructive: false,
        schema: || {
            object(
                json!({
                    "name": { "type": "string", "description": "The pane's file name without .md (one name, not starting with '.')." },
                    "body": { "type": "string", "description": "The pane's Markdown." },
                    "title": { "type": "string", "description": "Its title (default: the name)." },
                    "pinned": { "type": "boolean", "description": "Pinned panes come first, by order." },
                    "order": { "type": "number", "description": "Its place among the pinned panes." },
                    "icon": { "type": "string", "description": "An SF Symbol name (sun.max, tray, checklist…)." },
                    "folder": { "type": "string", "description": FOLDER },
                }),
                &["name", "body"],
            )
        },
    },
    Tool {
        name: "panes_remove",
        title: "Remove a pane",
        description: "Removes a pane: its file goes to the Trash.",
        read_only: false,
        destructive: true,
        schema: || {
            object(
                json!({
                    "pane": { "type": "string", "description": PANE_REF },
                    "folder": { "type": "string", "description": FOLDER },
                }),
                &["pane"],
            )
        },
    },
    Tool {
        name: "panes_pin",
        title: "Pin or unpin a pane",
        description: "Pins a pane (first in the sidebar, after the other pinned ones) or unpins it.",
        read_only: false,
        destructive: false,
        schema: || {
            object(
                json!({
                    "pane": { "type": "string", "description": PANE_REF },
                    "pinned": { "type": "boolean", "description": "false unpins it (default: true)." },
                    "folder": { "type": "string", "description": FOLDER },
                }),
                &["pane"],
            )
        },
    },
    Tool {
        name: "approve",
        title: "Ask the user in Konijn",
        description: "Claude Code's permission prompt (--permission-prompt-tool mcp__konijn__approve): asks the user in Konijn whether a tool call may run, and answers {\"behavior\":\"allow\",\"updatedInput\":…} or {\"behavior\":\"deny\",\"message\":…}. Not for calling directly.",
        read_only: false,
        destructive: false,
        schema: || {
            object(
                json!({
                    "tool_name": { "type": "string", "description": "The tool that wants to run." },
                    "input": { "type": "object", "description": "Its input." },
                    "tool_use_id": { "type": "string", "description": "The tool call's id." },
                }),
                &["tool_name", "input"],
            )
        },
    },
    Tool {
        name: "blocks_get",
        title: "Read a note's blocks",
        description: "A note's outline as JSON: Konijn's notes are outlines (a block is a list item, with its continuation lines and the items nested under it). Each block: line (1-based), text (without the bullet), more (continuation lines), task (its box: \" \" or \"x\"), id (its ^id, for [[note#^id]] links), children. Lines of text outside lists come as kind \"text\". Without path, a day's page (day, else today). Works without the app.",
        read_only: true,
        destructive: false,
        schema: || {
            object(
                json!({
                    "path": { "type": "string", "description": "The note: vault-relative or absolute path (./ and ../ from the working folder)." },
                    "day": { "type": "string", "description": "YYYY-MM-DD: that day's page (when no path is given; default today)." },
                }),
                &[],
            )
        },
    },
    Tool {
        name: "blocks_add",
        title: "Add a block to a day",
        description: "Adds a block to a day's page (today unless day is given), at the end: the title as its line with the text's paragraphs and lists under it (without a title, the text's first paragraph is the line), or with under_last the text under the page's last block. Through the app when it runs (an open editor gets it at once), else on the file. Prefer it to editing the day's file for quick notes.",
        read_only: false,
        destructive: false,
        schema: || {
            object(
                json!({
                    "text": { "type": "string", "description": "What to add (Markdown; paragraphs and lists become nested blocks)." },
                    "title": { "type": "string", "description": "The block's own line, with the text under it." },
                    "day": { "type": "string", "description": "YYYY-MM-DD; default today." },
                    "under_last": { "type": "boolean", "description": "Put the text under the page's last block instead of a new block." },
                }),
                &["text"],
            )
        },
    },
    Tool {
        name: "blocks_convert",
        title: "Make a note an outline",
        description: "Rewrites a note as an outline, as Format ▸ Convert to Outline does: a heading becomes a block (- ## Heading) with what follows it under it, a paragraph a block, lists stay (a level in under their heading), code, tables and quotes become the content of the block before them; frontmatter stays. A note that is an outline already is left as it is (changed: false). Works on the file, without the app.",
        read_only: false,
        destructive: false,
        schema: || {
            object(
                json!({
                    "path": { "type": "string", "description": "The note: vault-relative or absolute path." },
                }),
                &["path"],
            )
        },
    },
    Tool {
        name: "refs",
        title: "Blocks that link to a note",
        description: "The blocks of other notes that link to a note ([[note]], [[note#…]], ![[note]]), each with its path, line and the block's text (the item with what is under it); for a day's page also the tasks done, scheduled or due that day. Works without the app.",
        read_only: true,
        destructive: false,
        schema: || {
            object(
                json!({
                    "path": { "type": "string", "description": "The note: vault-relative or absolute path." },
                    "day": { "type": "string", "description": "YYYY-MM-DD: the note is that day's page (found by itself for daily/D/D.md)." },
                }),
                &["path"],
            )
        },
    },
];

pub fn find(name: &str) -> Option<&'static Tool> {
    TOOLS.iter().find(|t| t.name == name)
}

/// The tools as `tools/list` has them.
pub fn list() -> Value {
    let tools: Vec<Value> = TOOLS
        .iter()
        .map(|t| {
            json!({
                "name": t.name,
                "title": t.title,
                "description": t.description,
                "inputSchema": (t.schema)(),
                "annotations": {
                    "title": t.title,
                    "readOnlyHint": t.read_only,
                    "destructiveHint": t.destructive,
                    "openWorldHint": false,
                },
            })
        })
        .collect();
    json!({ "tools": tools })
}

/// Hooks for a call under way: the connection to the app, so it can be
/// cancelled (`notifications/cancelled`).
pub type OnConnect<'a> = &'a mut dyn FnMut(&UnixStream);

/// Does tool `name` with `args` (a JSON object). `approve` always answers
/// a decision (a denial when the app can't ask).
pub fn call(env: &Env, name: &str, args: &Value, on_connect: OnConnect<'_>) -> Result<Value, ToolError> {
    let args = if args.is_object() { args.clone() } else { json!({}) };
    match name {
        "ui_state" => app(env, name, json!({}), client::TIMEOUT, on_connect),
        "ui_open" | "ui_reveal" => {
            let mut args = args;
            if let Some(p) = args.get("path").and_then(Value::as_str) {
                args["path"] = json!(env.resolve(p));
            }
            app(env, name, args, client::TIMEOUT, on_connect)
        }
        "ui_notify" => app(env, name, args, client::TIMEOUT, on_connect),
        "panes_list" | "panes_put" | "panes_remove" | "panes_pin" => panes(env, name, args, on_connect),
        "approve" => Ok(approve(env, args, on_connect)),
        "blocks_get" | "blocks_add" | "blocks_convert" | "refs" => blocks_tool(env, name, args, on_connect),
        _ => Err(ToolError::invalid(format!("Konijn has no tool “{name}”"))),
    }
}

fn app(env: &Env, method: &str, params: Value, timeout: Duration, on_connect: OnConnect<'_>) -> Result<Value, ToolError> {
    let stream = client::connect(&env.socket)?;
    on_connect(&stream);
    Ok(client::request(&stream, method, &params, timeout)?)
}

/// Panes through the app, else on the files.
fn panes(env: &Env, name: &str, mut args: Value, on_connect: OnConnect<'_>) -> Result<Value, ToolError> {
    for key in ["folder", "pane", "path"] {
        if let Some(p) = args.get(key).and_then(Value::as_str) {
            args[key] = json!(env.resolve(p));
        }
    }
    let mut params = args.clone();
    if let Some(v) = env.vault.as_ref().and_then(|v| v.to_str()) {
        params["vault"] = json!(v);
    }
    let via_app = app(env, name, params, client::TIMEOUT, on_connect);
    let fall_back = match &via_app {
        Err(e) => e.code == NOT_RUNNING || e.code == OTHER_VAULT || e.code == NO_VAULT,
        Ok(_) => false,
    };
    let Some(vault) = env.vault.as_ref().filter(|_| fall_back) else {
        return via_app.map(|mut v| {
            v["via"] = json!("app");
            v
        });
    };
    let done = match name {
        "panes_list" => files::list(vault),
        "panes_put" => files::put(vault, &args),
        "panes_remove" => files::remove(vault, &args, env.use_trash),
        _ => files::pin(vault, &args),
    };
    done.map(|mut v| {
        v["via"] = json!("files");
        v
    })
}

/// The vault the caller works in: its own (`KONIJN_VAULT`, the folder
/// above), else the app's.
fn vault_of(env: &Env, on_connect: OnConnect<'_>) -> Result<std::path::PathBuf, ToolError> {
    if let Some(v) = &env.vault {
        return Ok(v.clone());
    }
    let state = app(env, "ui_state", json!({}), client::TIMEOUT, on_connect)?;
    state["vault"]["root"].as_str().map(std::path::PathBuf::from).ok_or_else(|| ToolError::failed("no vault: run it in a vault's folder, or open one in Konijn"))
}

/// A day's page: as the app's settings say, else Konijn's default place.
fn day_path(env: &Env, day: &str, on_connect: OnConnect<'_>) -> String {
    let mut params = json!({ "day": day });
    if let Some(v) = env.vault.as_ref().and_then(|v| v.to_str()) {
        params["vault"] = json!(v);
    }
    match app(env, "daily_path", params, client::TIMEOUT, on_connect) {
        Ok(v) => v["path"].as_str().map(str::to_string).unwrap_or_else(|| blocks::default_day_path(day)),
        Err(_) => blocks::default_day_path(day),
    }
}

fn blocks_tool(env: &Env, name: &str, args: Value, on_connect: OnConnect<'_>) -> Result<Value, ToolError> {
    let day = args.get("day").and_then(Value::as_str).map(str::trim).filter(|d| !d.is_empty()).map(str::to_string);
    if let Some(d) = &day
        && konijn_app::dates::day_from_str(d).is_none()
    {
        return Err(ToolError::invalid(format!("“{d}” isn’t a day (YYYY-MM-DD)")));
    }
    let path = args.get("path").and_then(Value::as_str).map(|p| env.resolve(p));
    match name {
        "blocks_get" => {
            let vault = vault_of(env, on_connect)?;
            let path = match path {
                Some(p) => p,
                None => day_path(env, day.as_deref().unwrap_or(&blocks::today()), on_connect),
            };
            blocks::get(&vault, &path)
        }
        "blocks_add" => {
            let text = args.get("text").and_then(Value::as_str).unwrap_or("").to_string();
            let mut params = args.clone();
            if let Some(v) = env.vault.as_ref().and_then(|v| v.to_str()) {
                params["vault"] = json!(v);
            }
            match app(env, "blocks_add", params, client::TIMEOUT, on_connect) {
                Ok(mut v) => {
                    v["via"] = json!("app");
                    Ok(v)
                }
                Err(e) if e.code == NOT_RUNNING || e.code == OTHER_VAULT || e.code == NO_VAULT => {
                    let vault = env.vault.clone().ok_or_else(|| ToolError::failed("no vault: run it in a vault's folder"))?;
                    let day = day.unwrap_or_else(blocks::today);
                    let title = args.get("title").and_then(Value::as_str).map(str::trim).filter(|t| !t.is_empty());
                    let under_last = args.get("under_last").and_then(Value::as_bool).unwrap_or(false);
                    let mut v = blocks::add(&vault, &blocks::default_day_path(&day), &text, title, under_last)?;
                    v["via"] = json!("files");
                    Ok(v)
                }
                Err(e) => Err(e),
            }
        }
        "blocks_convert" => {
            let vault = vault_of(env, on_connect)?;
            let path = path.ok_or_else(|| ToolError::invalid("“path” is missing"))?;
            blocks::convert(&vault, &path)
        }
        _ => {
            let vault = vault_of(env, on_connect)?;
            let path = path.ok_or_else(|| ToolError::invalid("“path” is missing"))?;
            // A day's page in the default place says its day itself.
            let day = day.or_else(|| {
                let p = std::path::Path::new(&path);
                let stem = p.file_stem()?.to_str()?;
                let parent = p.parent()?.file_name()?.to_str()?;
                (stem == parent && konijn_app::dates::day_from_str(stem).is_some()).then(|| stem.to_string())
            });
            blocks::references(&vault, &path, day.as_deref())
        }
    }
}

/// A denial in Claude Code's terms.
fn deny(message: &str) -> Value {
    bridge::decision(false, &Value::Null, message)
}

fn approve(env: &Env, mut args: Value, on_connect: OnConnect<'_>) -> Value {
    if args.get("tool_name").and_then(Value::as_str).is_none_or(|t| t.trim().is_empty()) {
        return deny("The permission request names no tool.");
    }
    if let Some(run) = &env.run {
        args["run"] = json!(run);
    }
    let wait = env.approve_timeout_ms.unwrap_or(APPROVE_TIMEOUT_MS).clamp(1, APPROVE_TIMEOUT_MS);
    if env.approve_timeout_ms.is_some() {
        args["timeout_ms"] = json!(wait);
    }
    // The app answers by its own timeout: wait a little longer than that.
    let timeout = Duration::from_millis(wait) + Duration::from_secs(60);
    match app(env, "approve", args, timeout, on_connect) {
        Ok(decision) if decision.get("behavior").is_some() => decision,
        Ok(_) => deny("Konijn’s answer made no sense, so it was denied."),
        Err(e) if e.code == NOT_RUNNING => deny("Konijn isn’t running, so nobody can allow this."),
        Err(e) => deny(&format!("Konijn couldn’t ask the user: {}", e.message)),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn every_tool_has_an_object_schema() {
        for t in TOOLS {
            let s = (t.schema)();
            assert_eq!(s["type"], "object", "{}", t.name);
            for r in s["required"].as_array().unwrap() {
                assert!(s["properties"].get(r.as_str().unwrap()).is_some(), "{}: {r}", t.name);
            }
        }
        assert_eq!(list()["tools"].as_array().unwrap().len(), 13);
        assert!(find("approve").is_some() && find("nope").is_none());
    }
}
