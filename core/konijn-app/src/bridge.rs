//! The agents' bridge: what agents and scripts ask the running app through
//! `konijn mcp` (an MCP server Claude Code starts) and the `konijn` command
//! line, which reach the runtime over a local socket. Agents do the work in
//! files; the bridge tells them what files can't: what the user is looking
//! at, and lets them show things (a note, a pane, a notification) and ask
//! the user before a tool runs.
//!
//! Each request arrives as `Event::Bridge(BridgeEvent::Request)` with the
//! connection and request ids; the answer goes back as
//! `BridgeOp::Reply` (a notification), at once or, for writes and
//! approvals, when they are done. Nothing here blocks: an approval waits
//! for the user ([`Approval`], in the view) or its timeout. Requests that
//! come while the vault is on its way (the settings being read, a vault
//! being scanned: a Konijn just started for them) wait for it ([`pump`]).
//!
//! The methods are the operations of `konijn_api::OPS` (their names, such
//! as `pane.pin`; params are JSON objects, paths vault-relative or
//! absolute), each done by its handler in [`HANDLERS`]:
//! * `app.state`: the open vault, the active window's note, the editor's
//!   selection, the panes the window shows, the windows, the agent runs.
//!   `app.commands`, `app.run` ([`app`]): the palette's commands; the
//!   shell's run through `run_request`, answered once the shell says so.
//! * `app.notify` (`text`, `title`): a system notification
//!   (`PlatformOp::Notify`) and a notice.
//! * `note.open` (`path`, `line`, `new_tab`), `sidebar.reveal` (`path`, `finder`).
//! * `note.read`, `note.write`, `note.append`, `note.create`, `note.rename`,
//!   `note.trash`, `note.search`, and `daily.path`, `daily.open`,
//!   `daily.add` ([`notes`]): through the core's note text protocol (an
//!   open note's editor gets edits; captures write closed ones), its file
//!   jobs and its search.
//! * `editor.*`, `inspector.*` ([`app`]): asked of the shell
//!   ([`ShellRequest`], one at a time), which answers with
//!   `Event::ShellAnswered`; `sidebar.show`, `sidebar.hide`, `window.*`,
//!   `tab.*`.
//! * `pane.list` (the vault's pane files, or `folder`'s), `pane.put`
//!   (`name`, `body`, `title`, `pinned`, `order`, `icon`, `folder`: writes
//!   `<folder>/.konijn/panes/<name>.md`), `pane.pin`, `pane.unpin` and
//!   `pane.close` (`pane`: a name or a path, `folder`; a pinned pane isn't
//!   closed, as in the window), `pane.add` (Add to Panes), `pane.move`,
//!   `pane.show`.
//! * `agent.ask`, `agent.runs`, `agent.cancel` ([`runs`]).
//! * `script.list`, `script.run`, `script.cancel` ([`scripts`]): the
//!   folders' scripts (`crate::scripts`); the Mac only.
//! * `agent.approve` (`tool_name`, `input`, `tool_use_id`, `run`,
//!   `timeout_ms`): Claude Code's permission prompt; answers
//!   `{"behavior":"allow","updatedInput":…}` or `{"behavior":"deny","message":…}`.
//!
//! Calls that wait for something (the shell, a capture, a file job, a run)
//! are [`waits`]'.
//!
//! And `ping` (the app and its version), which isn't an operation.
//!
//! A request may name the vault its caller works in (`vault`): when that
//! isn't the open vault, requests about paths fail with [`OTHER_VAULT`].
//!
//! Errors use JSON-RPC codes (`konijn_api`): [`INVALID_PARAMS`],
//! [`METHOD_NOT_FOUND`], [`FAILED`] (the request was fine, doing it
//! wasn't), [`NO_VAULT`], [`OTHER_VAULT`].
//!
//! Requests over remote access (MCP over HTTP for agents elsewhere,
//! [`remote`]) come the same way, marked [`BridgeRequest::remote`]: an
//! operation that isn't `OpSpec::remote` is refused, and so is `app.run`
//! of a command that starts an agent or a script.
//!
//! Agent runs ([`crate::agents`]) get the bridge through `--mcp-config`:
//! once the runtime says where the socket and the `konijn` program are
//! ([`BridgeInfo`]), a run's start first writes `mcp.json` in the support
//! folder ([`mcp_setup`]).

mod app;
mod notes;
pub mod remote;
mod runs;
mod scripts;
mod waits;

use std::collections::VecDeque;

use crux_core::Command;
use konijn_markdown::properties::set_property;
use serde_json::{Value, json};

use crate::agents::{self, RunState};
use crate::capabilities::*;
use crate::ids::{ApprovalId, PaneId, RunId};
use crate::model::{Model, Reply};
use crate::panes::{self, PaneInput};
use crate::paths::{self, file_name, has_hidden_component, is_hidden, parent, stem};
use crate::windows::{self, OpenHow};
use crate::daily::CaptureResult;
use crate::{Out, files, notices, sidebar, view};

pub use self::remote::RemoteStatus;
pub use self::waits::{EDITOR_MS, EditorOp, EditorState, FLUSH_MS, PANE_MS, SHELL_RUN_MS, ShellRequest, settle, shell_answered};

pub use konijn_api::{APPROVE_TIMEOUT_MS, FAILED, INVALID_PARAMS, INVALID_REQUEST, METHOD_NOT_FOUND, NO_VAULT, OTHER_VAULT, decision};

/// The bit the bridge's own numbers have (its captures, its agent runs'
/// starts), so they never meet the shell's (1, 2, 3…).
pub const OWN: u64 = 1 << 62;

/// A capture the bridge asked for (`note.write`, `daily.add`…): its answer
/// goes to the bridge, not to the view.
pub fn owns_capture(request: u64) -> bool {
    request & OWN != 0
}

/// The core's version, as `ping` and `app.state` say.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
/// The longest selection `app.state` hands out, in characters.
pub const SELECTION_CAP: usize = 4000;
/// The longest details an approval shows, in characters.
pub const DETAILS_CAP: usize = 4000;
/// The MCP server's name in `mcp.json`: its tools are `mcp__konijn__…`.
pub const SERVER: &str = "konijn";
/// Claude Code's permission prompt tool (`--permission-prompt-tool`):
/// `agent.approve`. Its old name, `mcp__konijn__approve`, still works.
pub const APPROVE_TOOL: &str = "mcp__konijn__agent_approve";

/// What the runtime tells the core about the bridge.
#[derive(Debug)]
pub enum BridgeEvent {
    /// The socket listens (sent once, after `Start`).
    Ready(BridgeInfo),
    /// A request on connection `conn`.
    Request(BridgeRequest),
    /// Connection `conn` closed: its approvals are dropped.
    Closed(u64),
    /// Remote access: where it listens now, or why it can't (answering
    /// `BridgeOp::Remote` and `BridgeOp::NewToken`).
    Remote(RemoteStatus),
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BridgeInfo {
    /// The socket's path (`KONIJN_SOCKET` for agents).
    pub socket: String,
    /// Where `mcp.json` goes (the support folder's `StoreFile::Mcp`).
    pub mcp_config: String,
    /// The `konijn` program (in the app: `Konijn.app/Contents/Helpers/konijn`);
    /// without it agents get no MCP server.
    pub helper: Option<String>,
    /// The shell shows approvals ([`crate::view::ViewModel::approvals`])
    /// and answers them (`Event::Approve`). Without that, `agent.approve` denies
    /// at once and runs don't get the permission prompt tool.
    pub approvals: bool,
    /// The shell does what the bridge asks of it and answers
    /// (`Event::ShellAnswered`): its own commands (`run_request`, for
    /// `app.run`) and [`ShellRequest`]s (`editor.*`, `note.read`'s editors'
    /// text, the inspector). Without it those that need the shell fail at
    /// once, and `note.read` reads the core's text.
    pub shell: bool,
}

#[derive(Clone, Debug)]
pub struct BridgeRequest {
    pub conn: u64,
    pub id: u64,
    pub method: String,
    /// A JSON object (anything else reads as no params).
    pub params: Value,
    /// It came over remote access (the runtime's HTTP transport), not the
    /// socket: only `OpSpec::remote` operations, and `app.run` starts no
    /// agent ([`remote::refused_command`]).
    pub remote: bool,
}

/// A question for the user: may an agent run a tool?
#[derive(Clone, Debug)]
pub struct Approval {
    pub id: ApprovalId,
    conn: u64,
    request: u64,
    /// The run that asks, if known (its `KONIJN_RUN`).
    pub run: Option<RunId>,
    pub tool: String,
    pub tool_use_id: Option<String>,
    pub input: Value,
    /// The tool call in a line: `Bash: git status`.
    pub summary: String,
    /// What it would do, in full (capped): a command, or the input as JSON.
    pub details: String,
}

#[derive(Debug)]
enum OpKind {
    /// `pane.put`: the body, properties to set.
    Put { body: String },
    /// `pane.pin` or `pane.unpin` on a pane the scan hasn't found yet.
    Pin(bool),
    /// `pane.close` on a pane the scan hasn't found yet.
    Close,
}

/// A pane file being written for a request.
#[derive(Debug)]
struct PaneOp {
    op: u64,
    conn: u64,
    request: u64,
    generation: u64,
    rel: String,
    abs: String,
    kind: OpKind,
    props: Vec<(String, String)>,
    existed: bool,
}

/// The bridge's state.
#[derive(Debug, Default)]
pub struct Bridge {
    pub info: Option<BridgeInfo>,
    /// Waiting for the user, oldest first.
    pub approvals: Vec<Approval>,
    ops: Vec<PaneOp>,
    /// Requests that came while the vault was on its way, in order.
    waiting: Vec<BridgeRequest>,
    /// Calls waiting for something before they are answered ([`waits`]).
    pending: Vec<waits::Pending>,
    /// Remote access: what the runtime was told, what it said.
    pub remote: remote::Remote,
    /// What the shell is asked to do, in order: the first shows in the
    /// view (`ViewModel::shell_request`) until it is answered.
    pub shell_requests: VecDeque<(ShellRequest, u64)>,
    /// The answers to the bridge's own captures ([`owns_capture`]), until
    /// [`settle`] takes them.
    pub captured: Vec<CaptureResult>,
}

#[derive(Debug)]
pub enum BridgeReply {
    /// A pane file read before it is written.
    Read { op: u64, out: FsOutput },
    Written { op: u64, out: FsOutput },
    /// An approval's time is up.
    Expired(ApprovalId),
    /// A waiting call's time is up ([`waits`]).
    Timeout(u64),
    /// A note read for `note.read`.
    NoteRead { pending: u64, out: FsOutput },
    /// The clock, for `daily.path`.
    Now { pending: u64, out: TimeOutput },
}

type Answer = Result<Value, BridgeError>;

fn error(code: i64, message: impl Into<String>) -> BridgeError {
    BridgeError { code, message: message.into() }
}

fn invalid(message: impl Into<String>) -> BridgeError {
    error(INVALID_PARAMS, message)
}

/// Answers request `id` of `conn`.
pub fn reply(out: &mut Out, conn: u64, id: u64, answer: Answer) {
    let result = answer.map(|v| v.to_string());
    out.push(Command::notify_shell(BridgeOp::Reply { conn, id, result }).into());
}

pub fn event(model: &mut Model, event: BridgeEvent, out: &mut Out) {
    match event {
        BridgeEvent::Ready(info) => model.bridge.info = Some(info),
        BridgeEvent::Request(r) => request(model, r, out),
        BridgeEvent::Remote(status) => remote::status(model, status, out),
        BridgeEvent::Closed(conn) => {
            model.bridge.waiting.retain(|r| r.conn != conn);
            waits::closed(model, conn, out);
            let gone: Vec<Approval> = model.bridge.approvals.iter().filter(|a| a.conn == conn).cloned().collect();
            model.bridge.approvals.retain(|a| a.conn != conn);
            for a in gone {
                asking_changed(model, a.run);
            }
        }
    }
}

/// A request's handler: it answers (`reply`) at once or later.
pub type Handler = fn(&mut Model, Call, &mut Out);

/// A request being handled.
#[derive(Clone, Debug)]
pub struct Call {
    pub conn: u64,
    pub id: u64,
    /// A JSON object.
    pub params: Value,
    /// Over remote access ([`BridgeRequest::remote`]).
    pub remote: bool,
}

impl Call {
    fn answer(&self, out: &mut Out, answer: Answer) {
        reply(out, self.conn, self.id, answer);
    }
}

/// The handler of each operation of `konijn_api::OPS`, by its name.
pub const HANDLERS: &[(&str, Handler)] = &[
    ("app.state", app_state),
    ("app.commands", app::commands),
    ("app.run", app::run),
    ("app.notify", app_notify),
    ("note.open", note_open),
    ("note.read", notes::read),
    ("note.write", notes::write),
    ("note.append", notes::append),
    ("note.create", notes::create),
    ("note.rename", notes::rename),
    ("note.trash", notes::trash),
    ("note.search", notes::search),
    ("editor.selection", app::editor_selection),
    ("editor.select", app::editor_select),
    ("editor.insert", app::editor_insert),
    ("editor.focus", app::editor_focus),
    ("sidebar.show", app::sidebar_show),
    ("sidebar.hide", app::sidebar_hide),
    ("sidebar.reveal", sidebar_reveal),
    ("inspector.show", app::inspector_show),
    ("inspector.hide", app::inspector_hide),
    ("window.list", app::window_list),
    ("window.focus", app::window_focus),
    ("tab.new", app::tab_new),
    ("tab.close", app::tab_close),
    ("pane.list", pane_list),
    ("pane.put", put),
    ("pane.add", pane_add),
    ("pane.pin", pane_pin),
    ("pane.unpin", pane_unpin),
    ("pane.move", pane_move),
    ("pane.show", pane_show),
    ("pane.close", close),
    ("daily.path", notes::daily_path),
    ("daily.open", notes::daily_open),
    ("daily.add", notes::daily_add),
    ("agent.ask", runs::ask),
    ("agent.runs", runs::list),
    ("agent.cancel", runs::cancel),
    ("agent.approve", approve),
    ("script.list", scripts::list),
    ("script.run", scripts::run),
    ("script.cancel", scripts::cancel),
];

/// The vault is on its way: the settings are being read, a vault is being
/// opened (scanned), or its panes are being looked for and read.
fn vault_coming(model: &mut Model) -> bool {
    if model.quitting {
        return false;
    }
    if !model.ready || model.opening.is_some() || model.pending_vault.is_some() {
        return true;
    }
    model.vault.is_some() && (!model.panes.settled() || !crate::scripts::settled(model) || crate::daily::reading_settings(model))
}

fn request(model: &mut Model, r: BridgeRequest, out: &mut Out) {
    if r.method != "ping" && (!model.bridge.waiting.is_empty() || vault_coming(model)) {
        model.bridge.waiting.push(r);
        return;
    }
    handle(model, r, out);
}

/// The requests that waited for the vault, in order, once it is there (or
/// it is clear there is none). After every event, before the work the
/// requests may queue (`files::pump`).
pub fn pump(model: &mut Model, out: &mut Out) {
    if model.bridge.waiting.is_empty() {
        return;
    }
    // Panes read just now count as read.
    panes::refresh(model, out);
    if vault_coming(model) {
        return;
    }
    for r in std::mem::take(&mut model.bridge.waiting) {
        handle(model, r, out);
    }
}

fn handle(model: &mut Model, r: BridgeRequest, out: &mut Out) {
    let BridgeRequest { conn, id, method, params, remote } = r;
    let params = if params.is_object() { params } else { json!({}) };
    let call = Call { conn, id, params, remote };
    if method == "ping" {
        return call.answer(out, Ok(json!({ "app": "Konijn", "version": VERSION })));
    }
    if remote && konijn_api::find(&method).is_some_and(|op| !op.remote) {
        return call.answer(out, Err(error(METHOD_NOT_FOUND, format!("{method} isn’t offered over remote access"))));
    }
    match HANDLERS.iter().find(|(name, _)| *name == method) {
        Some((_, handler)) => handler(model, call, out),
        None => call.answer(out, Err(error(METHOD_NOT_FOUND, format!("Konijn has no method “{method}”")))),
    }
}

fn app_state(model: &mut Model, call: Call, out: &mut Out) {
    call.answer(out, Ok(state(model)));
}

fn app_notify(model: &mut Model, call: Call, out: &mut Out) {
    let answer = notify(model, &call.params, out);
    call.answer(out, answer);
}

fn note_open(model: &mut Model, call: Call, out: &mut Out) {
    let answer = open(model, &call.params, out);
    call.answer(out, answer);
}

fn sidebar_reveal(model: &mut Model, call: Call, out: &mut Out) {
    let answer = reveal(model, &call.params, out);
    call.answer(out, answer);
}

fn pane_list(model: &mut Model, call: Call, out: &mut Out) {
    let answer = list(model, &call.params);
    call.answer(out, answer);
}

fn pane_pin(model: &mut Model, call: Call, out: &mut Out) {
    pin(model, call, true, out);
}

fn pane_unpin(model: &mut Model, call: Call, out: &mut Out) {
    pin(model, call, false, out);
}

// ----- params ------------------------------------------------------------------------

fn text<'a>(params: &'a Value, key: &str) -> Option<&'a str> {
    params.get(key).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty())
}

fn required<'a>(params: &'a Value, key: &str) -> Result<&'a str, BridgeError> {
    text(params, key).ok_or_else(|| invalid(format!("“{key}” is missing")))
}

fn flag(params: &Value, key: &str) -> Result<Option<bool>, BridgeError> {
    match params.get(key) {
        None | Some(Value::Null) => Ok(None),
        Some(Value::Bool(b)) => Ok(Some(*b)),
        Some(_) => Err(invalid(format!("“{key}” must be true or false"))),
    }
}

/// The open vault, if the caller (who may say where it works) works in it.
fn vault_root(model: &Model, params: &Value) -> Result<String, BridgeError> {
    let Some(vault) = model.vault.as_ref() else { return Err(error(NO_VAULT, "Konijn has no vault open")) };
    if let Some(hint) = text(params, "vault")
        && !(hint.starts_with('/') && paths::to_rel(&vault.root, hint).is_some())
    {
        return Err(error(OTHER_VAULT, format!("Konijn has another vault open ({})", vault.root)));
    }
    Ok(vault.root.clone())
}

/// A vault folder (`""`: the vault) from what a caller said.
fn folder_rel(model: &Model, folder: Option<&str>) -> Result<String, BridgeError> {
    let Some(f) = folder else { return Ok(String::new()) };
    let Some(vault) = model.vault.as_ref() else { return Err(error(NO_VAULT, "Konijn has no vault open")) };
    match vault.rel(f) {
        Some(rel) if rel.is_empty() => Ok(rel),
        Some(rel) if !has_hidden_component(&rel) && vault.is_folder(&rel) => Ok(rel),
        _ => Err(invalid(format!("There’s no folder “{f}” in the vault"))),
    }
}

// ----- panes' files ----------------------------------------------------------------------

/// A pane's name as a file name: without `.md`, one visible path component.
pub fn pane_name(name: &str) -> Result<String, String> {
    let name = name.trim();
    let name = match name.len().checked_sub(3) {
        Some(at) if name.is_char_boundary(at) && name[at..].eq_ignore_ascii_case(".md") => name[..at].trim_end(),
        _ => name,
    };
    if name.is_empty() {
        return Err("a pane needs a name".into());
    }
    if name.contains(['/', '\\']) || name.chars().any(char::is_control) || is_hidden(name) || name.len() > 200 {
        return Err(format!("“{name}” can’t be a pane’s name (one file name, not starting with “.”)"));
    }
    Ok(name.to_string())
}

/// `<folder>/.konijn/panes/<name>.md`.
pub fn pane_path(folder: &str, name: &str) -> String {
    let file = format!("{}/{name}.md", panes::DIR);
    if folder.is_empty() { file } else { format!("{folder}/{file}") }
}

/// The frontmatter block of `text` (its fences and the line break after
/// the closing one), if it starts with one.
pub fn frontmatter(text: &str) -> Option<&str> {
    let mut lines = text.split_inclusive('\n');
    let first = lines.next()?;
    if first.trim_end() != "---" {
        return None;
    }
    let mut end = first.len();
    for line in lines {
        end += line.len();
        if matches!(line.trim_end(), "---" | "...") {
            return Some(&text[..end]);
        }
    }
    None
}

/// A frontmatter value for `s` on one line, quoted when YAML would read it
/// as something else.
pub fn yaml_text(s: &str) -> String {
    let s: String = s.chars().map(|c| if c.is_control() { ' ' } else { c }).collect();
    let special = s.starts_with(['-', '?', ':', ',', '[', ']', '{', '}', '#', '&', '*', '!', '|', '>', '\'', '"', '%', '@', '`']);
    let word = matches!(s.to_lowercase().as_str(), "true" | "false" | "yes" | "no" | "null" | "~" | "on" | "off");
    let plain = !s.is_empty()
        && s.trim() == s
        && !special
        && !word
        && !s.contains(": ")
        && !s.contains(" #")
        && !s.ends_with(':')
        && s.parse::<f64>().is_err();
    if plain {
        s
    } else if !s.contains(['"', '\\']) {
        format!("\"{s}\"")
    } else {
        format!("'{}'", s.replace('\'', "''"))
    }
}

/// The frontmatter properties a `pane.put` sets, from its params.
pub fn pane_props(params: &Value) -> Result<Vec<(String, String)>, String> {
    let mut props = Vec::new();
    if let Some(title) = params.get("title").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()) {
        props.push(("title".to_string(), yaml_text(title)));
    }
    match params.get("pinned") {
        None | Some(Value::Null) => {}
        Some(Value::Bool(b)) => props.push(("pinned".to_string(), b.to_string())),
        Some(_) => return Err("“pinned” must be true or false".into()),
    }
    match params.get("order") {
        None | Some(Value::Null) => {}
        Some(v) => match v.as_f64().filter(|n| n.is_finite()) {
            Some(n) => props.push(("order".to_string(), panes::number(n))),
            None => return Err("“order” must be a number".into()),
        },
    }
    if let Some(icon) = params.get("icon").and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty()) {
        props.push(("icon".to_string(), yaml_text(icon)));
    }
    Ok(props)
}

/// A pane file's new text: `body` (after the frontmatter the file has, if
/// `body` brings none; `None`: the file's text as it is), with `props` set.
/// `None` if there is neither.
pub fn compose_pane(existing: Option<&str>, body: Option<&str>, props: &[(String, String)]) -> Option<String> {
    let mut text = match (body, existing) {
        (Some(b), Some(e)) if frontmatter(b).is_none() => format!("{}{b}", frontmatter(e).unwrap_or("")),
        (Some(b), _) => b.to_string(),
        (None, Some(e)) => e.to_string(),
        (None, None) => return None,
    };
    if !text.is_empty() && !text.ends_with('\n') {
        text.push('\n');
    }
    for (k, v) in props {
        text = set_property(&text, k, v);
    }
    Some(text)
}

/// The pane a request names (`pane`, else `path` or `name`; `folder`): its
/// vault-relative path.
fn find_pane(model: &Model, params: &Value) -> Result<String, BridgeError> {
    let Some(vault) = model.vault.as_ref() else { return Err(error(NO_VAULT, "Konijn has no vault open")) };
    let said = text(params, "pane").or_else(|| text(params, "path")).or_else(|| text(params, "name"));
    let said = said.ok_or_else(|| invalid("“pane” is missing (a pane’s name or the path of its file)"))?;
    if said.contains('/') {
        return match vault.rel(said) {
            Some(rel) if panes::scope_of(&rel).is_some() => Ok(rel),
            _ => Err(invalid(format!("“{said}” isn’t a pane file of the vault (<folder>/.konijn/panes/<name>.md)"))),
        };
    }
    let name = pane_name(said).map_err(invalid)?;
    if let Some(folder) = text(params, "folder") {
        return Ok(pane_path(&folder_rel(model, Some(folder))?, &name));
    }
    let found: Vec<&str> = model
        .panes
        .list
        .iter()
        .filter(|p| !p.closing && stem(file_name(&p.path)) == name)
        .map(|p| p.path.as_str())
        .collect();
    match found.as_slice() {
        [] => Ok(pane_path("", &name)),
        [one] => Ok(one.to_string()),
        many => match many.iter().find(|p| panes::scope_of(p) == Some("")) {
            Some(top) => Ok(top.to_string()),
            None => Err(invalid(format!("Several panes are called “{name}” ({}): say which folder", many.join(", ")))),
        },
    }
}

// ----- what the user sees ---------------------------------------------------------------

fn state(model: &Model) -> Value {
    let vault = model.vault.as_ref();
    let note = windows::active_window(model).and_then(|w| w.note).and_then(|n| crate::notes::find(model, n));
    let folder = note.map(|n| parent(&n.path).to_string());
    let panes: Vec<Value> = panes::visible(model, folder.as_deref()).into_iter().filter_map(|id| pane_json(model, id)).collect();
    let windows: Vec<Value> = model
        .windows
        .iter()
        .map(|w| {
            let n = w.note.and_then(|n| crate::notes::find(model, n));
            json!({
                "id": w.id.0,
                "title": n.map(|n| paths::display_name(&n.path, false).to_string()).or_else(|| vault.map(|v| v.name.clone())),
                "note": n.map(|n| n.path.clone()),
                "active": model.active == Some(w.id),
            })
        })
        .collect();
    json!({
        "app": "Konijn",
        "version": VERSION,
        "vault": vault.map(|v| json!({ "root": v.root, "name": v.name })),
        "note": note.map(|n| json!({
            "path": n.path,
            "abs_path": n.abs(),
            "title": paths::display_name(&n.path, false),
            "folder": parent(&n.path),
            "unsaved": n.dirty(),
        })),
        "selection": note.and_then(selection),
        "focus": windows::active_window(model).and_then(|w| w.focus.as_ref()).map(|f| json!({ "line": f.line + 1, "text": f.text })),
        "panes": panes,
        "windows": windows,
        "runs": model.agents.runs.iter().map(run_json).collect::<Vec<_>>(),
        "approvals_waiting": model.bridge.approvals.len(),
    })
}

/// The active note's selection: UTF-16 offsets, its first line (1-based)
/// and its text (capped).
fn selection(n: &crate::notes::Note) -> Option<Value> {
    let (anchor, head) = n.selection?;
    let units: Vec<u16> = n.text.encode_utf16().collect();
    let len = units.len();
    let (mut start, mut end) = ((anchor.min(head) as usize).min(len), (anchor.max(head) as usize).min(len));
    // Never half a surrogate pair.
    if start > 0 && start < len && (0xDC00..0xE000).contains(&units[start]) {
        start -= 1;
    }
    if end > 0 && end < len && (0xDC00..0xE000).contains(&units[end]) {
        end += 1;
    }
    let text = String::from_utf16_lossy(&units[start..end]);
    let truncated = text.chars().count() > SELECTION_CAP;
    let text: String = if truncated { text.chars().take(SELECTION_CAP).collect() } else { text };
    let line = units[..start].iter().filter(|u| **u == u16::from(b'\n')).count() + 1;
    Some(json!({ "start": start, "end": end, "line": line, "text": text, "truncated": truncated }))
}

pub(crate) fn pane_json(model: &Model, id: PaneId) -> Option<Value> {
    if let Some(r) = model.agents.by_pane(id) {
        return Some(json!({ "path": view::run_pane_path(r.id), "title": r.title, "run": r.id.0 }));
    }
    let root = &model.vault.as_ref()?.root;
    let p = model.panes.get(id)?;
    Some(json!({
        "path": p.path,
        "abs_path": paths::join(root, &p.path),
        "name": stem(file_name(&p.path)),
        "folder": p.scope,
        "title": p.meta.title,
        "pinned": p.meta.pinned,
        "order": p.meta.order,
        "icon": p.meta.icon,
    }))
}

pub(crate) fn run_json(r: &agents::Run) -> Value {
    let (state, message) = match &r.state {
        RunState::Draft => ("draft", None),
        RunState::Starting => ("starting", None),
        RunState::Running => ("running", None),
        RunState::Done { ok: true } => ("done", None),
        RunState::Done { ok: false } => ("done_with_error", None),
        RunState::Failed { message } => ("failed", Some(message.clone())),
        RunState::Cancelled => ("cancelled", None),
    };
    json!({
        "id": r.id.0,
        "title": r.title,
        "state": state,
        "message": message,
        "folder": r.folder,
        "skill": r.skill,
        "prompt": r.prompt,
        "note": r.note,
        "started_ms": r.started.map(|t| t.unix_ms),
        "session": r.session,
        "changed": r.changed,
    })
}

fn open(model: &mut Model, params: &Value, out: &mut Out) -> Answer {
    let root = vault_root(model, params)?;
    let path = required(params, "path")?;
    let line = match params.get("line") {
        None | Some(Value::Null) => None,
        Some(v) => Some(v.as_u64().filter(|l| *l > 0).ok_or_else(|| invalid("“line” must be a line number, from 1"))?),
    };
    let line = line.map(|l| u32::try_from(l).unwrap_or(u32::MAX));
    let new_tab = flag(params, "new_tab")?.unwrap_or(false);
    let rel = windows::note_at(model, path).ok_or_else(|| error(FAILED, format!("There’s no note “{path}” in the vault")))?;
    let w = windows::ensure_window(model);
    windows::open(model, w, &rel, OpenHow { line, new_window: new_tab, ..OpenHow::default() }, out);
    Ok(json!({ "path": rel, "abs_path": paths::join(&root, &rel) }))
}

fn reveal(model: &mut Model, params: &Value, out: &mut Out) -> Answer {
    let root = vault_root(model, params)?;
    let path = required(params, "path")?;
    let finder = flag(params, "finder")?.unwrap_or(false);
    let rel = model.vault.as_ref().and_then(|v| v.rel(path));
    let abs = match &rel {
        Some(rel) => paths::join(&root, rel),
        None if path.starts_with('/') => path.to_string(),
        None => return Err(invalid(format!("“{path}” isn’t in the vault"))),
    };
    let in_tree = rel.as_deref().is_some_and(|r| !r.is_empty() && model.vault.as_ref().is_some_and(|v| v.exists(r)));
    if let (Some(rel), false, true) = (&rel, finder, in_tree) {
        if !model.state.sidebar_visible {
            sidebar::set_visible(model, true, out);
        }
        sidebar::reveal(model, rel);
        return Ok(json!({ "path": rel, "abs_path": abs, "shown_in": "sidebar" }));
    }
    out.platform(PlatformOp::Reveal(abs.clone()));
    Ok(json!({ "path": rel, "abs_path": abs, "shown_in": "finder" }))
}

fn notify(model: &mut Model, params: &Value, out: &mut Out) -> Answer {
    let body = required(params, "text")?.to_string();
    let title = text(params, "title").map(str::to_string);
    let line = |s: &str| s.lines().map(str::trim).find(|l| !l.is_empty()).unwrap_or("").chars().take(200).collect::<String>();
    let notice = match &title {
        Some(t) => format!("{}: {}", line(t), line(&body)),
        None => line(&body),
    };
    out.platform(PlatformOp::Notify { title, body });
    notices::show_with(model, &notice, Some("bell"), 8000, out);
    Ok(json!({ "notified": true }))
}

fn list(model: &Model, params: &Value) -> Answer {
    vault_root(model, params)?;
    let only = match text(params, "folder") {
        Some(f) => Some(folder_rel(model, Some(f))?),
        None => None,
    };
    let folder = windows::active_path(model).map(|p| parent(&p).to_string());
    let shown = panes::visible(model, folder.as_deref());
    let panes: Vec<Value> = model
        .panes
        .list
        .iter()
        .filter(|p| p.loaded && !p.closing)
        .filter(|p| only.as_ref().is_none_or(|f| p.scope == *f))
        .filter_map(|p| {
            let mut v = pane_json(model, p.id)?;
            v["shown"] = json!(shown.contains(&p.id));
            Some(v)
        })
        .collect();
    Ok(json!({ "panes": panes }))
}

fn put(model: &mut Model, call: Call, out: &mut Out) {
    let (conn, id, params) = (call.conn, call.id, &call.params);
    let prepared = (|| {
        let root = vault_root(model, params)?;
        let name = pane_name(required(params, "name")?).map_err(invalid)?;
        let body = match params.get("body") {
            Some(Value::String(b)) => b.clone(),
            _ => return Err(invalid("“body” is missing (the pane’s Markdown)")),
        };
        let props = pane_props(params).map_err(invalid)?;
        let folder = folder_rel(model, text(params, "folder"))?;
        let rel = pane_path(&folder, &name);
        Ok((paths::join(&root, &rel), rel, body, props))
    })();
    match prepared {
        Ok((abs, rel, body, props)) => start_op(model, conn, id, rel, abs, OpKind::Put { body }, props, out),
        Err(e) => reply(out, conn, id, Err(e)),
    }
}

/// Pane file `rel` goes to the Trash: answered once it is there.
fn trash_pane(model: &mut Model, call: &Call, rel: String, out: &mut Out) {
    match files::trash(model, &rel) {
        Some(job) => {
            files::watch(model, job);
            waits::wait(model, call, waits::Wait::Files { job, then: waits::Filed::Pane { rel } }, None, out);
        }
        None => call.answer(out, Err(error(NO_VAULT, "Konijn has no vault open"))),
    }
}

/// A pinned pane isn't closed (the window's Close beeps).
fn pinned_refusal(rel: &str) -> BridgeError {
    error(FAILED, format!("“{rel}” is pinned, so it isn’t closed: unpin it first"))
}

fn close(model: &mut Model, call: Call, out: &mut Out) {
    let (conn, id, params) = (call.conn, call.id, &call.params);
    let found = (|| Ok::<_, BridgeError>((vault_root(model, params)?, find_pane(model, params)?)))();
    let (root, rel) = match found {
        Ok(found) => found,
        Err(e) => return reply(out, conn, id, Err(e)),
    };
    let abs = paths::join(&root, &rel);
    match model.panes.list.iter_mut().find(|p| p.path == rel && !p.closing) {
        Some(p) if p.meta.pinned => reply(out, conn, id, Err(pinned_refusal(&rel))),
        Some(p) => {
            p.closing = true;
            trash_pane(model, &call, rel, out);
        }
        // Not found by a scan yet: there if it can be read.
        None => start_op(model, conn, id, rel, abs, OpKind::Close, Vec::new(), out),
    }
}

fn pin(model: &mut Model, call: Call, pinned: bool, out: &mut Out) {
    let (conn, id, params) = (call.conn, call.id, &call.params);
    let found = (|| Ok::<_, BridgeError>((vault_root(model, params)?, find_pane(model, params)?)))();
    let (root, rel) = match found {
        Ok(found) => found,
        Err(e) => return reply(out, conn, id, Err(e)),
    };
    let abs = paths::join(&root, &rel);
    match model.panes.list.iter().find(|p| p.path == rel && p.loaded && !p.closing) {
        Some(p) if p.read_only => {
            reply(out, conn, id, Err(error(FAILED, format!("“{rel}” isn’t UTF-8 text, so it can’t be changed"))));
        }
        Some(p) => {
            let pane = p.id;
            panes::input(model, pane, PaneInput::Pin(pinned), out);
            reply(out, conn, id, Ok(json!({ "path": rel, "abs_path": abs, "pinned": pinned })));
        }
        // Not found by a scan yet (just written): its file is changed.
        None => start_op(model, conn, id, rel, abs, OpKind::Pin(pinned), vec![("pinned".into(), pinned.to_string())], out),
    }
}

/// `pane.add`: Add to Panes for any note; answered once the window shows its pane.
fn pane_add(model: &mut Model, call: Call, out: &mut Out) {
    let found = (|| {
        let root = vault_root(model, &call.params)?;
        let said = required(&call.params, "note")?;
        let rel = windows::note_at(model, said).ok_or_else(|| error(FAILED, format!("There’s no note “{said}” in the vault")))?;
        if model.vault.as_ref().is_none_or(|v| v.index.note(&rel).is_none()) {
            return Err(error(FAILED, format!("“{rel}” isn’t a note of the vault (Konijn hasn’t found it yet, or it isn’t Markdown)")));
        }
        Ok::<_, BridgeError>((root, rel))
    })();
    let (_, rel) = match found {
        Ok(f) => f,
        Err(e) => return call.answer(out, Err(e)),
    };
    let w = windows::ensure_window(model);
    panes::add_note(model, w, &rel, out);
    waits::wait(model, &call, waits::Wait::PaneShown { window: w, note: rel }, Some(waits::PANE_MS), out);
}

/// The pane a request names, read and not closing: its id and path.
fn loaded_pane(model: &Model, params: &Value) -> Result<(PaneId, String), BridgeError> {
    vault_root(model, params)?;
    let rel = find_pane(model, params)?;
    match model.panes.list.iter().find(|p| p.path == rel && !p.closing) {
        Some(p) if p.loaded => Ok((p.id, rel)),
        _ => Err(error(FAILED, format!("There’s no pane “{rel}” (konijn pane list lists them)"))),
    }
}

/// The file panes the active window's inspector shows, in order.
fn shown_panes(model: &Model) -> Vec<PaneId> {
    let folder = windows::active_path(model).map(|p| parent(&p).to_string());
    panes::visible(model, folder.as_deref()).into_iter().filter(|id| model.agents.by_pane(*id).is_none()).collect()
}

fn pane_move(model: &mut Model, call: Call, out: &mut Out) {
    let answer = (|| {
        let (id, rel) = loaded_pane(model, &call.params)?;
        let right = match text(&call.params, "direction") {
            Some("left") => false,
            Some("right") => true,
            _ => return Err(invalid("“direction” must be left or right")),
        };
        let shown = shown_panes(model);
        let at = shown.iter().position(|p| *p == id).ok_or_else(|| error(FAILED, format!("The active window doesn’t show “{rel}”")))?;
        let next = if right { shown.get(at + 1) } else { at.checked_sub(1).and_then(|i| shown.get(i)) };
        let Some(&target) = next else {
            let which = if right { "last" } else { "first" };
            return Err(error(FAILED, format!("“{rel}” is the {which} pane already")));
        };
        let pinned = |p: PaneId| model.panes.get(p).is_some_and(|p| p.meta.pinned);
        if !pinned(id) && !pinned(target) {
            return Err(error(FAILED, format!("Unpinned panes come in the order they were made: pin “{rel}” to move it")));
        }
        panes::input(model, id, PaneInput::Move { target, after: right }, out);
        let abs = model.vault.as_ref().map(|v| v.abs(&rel)).unwrap_or_default();
        Ok(json!({ "path": rel, "abs_path": abs, "moved": if right { "right" } else { "left" } }))
    })();
    call.answer(out, answer);
}

fn pane_show(model: &mut Model, call: Call, out: &mut Out) {
    let answer = (|| {
        let (id, rel) = loaded_pane(model, &call.params)?;
        if !shown_panes(model).contains(&id) {
            return Err(error(FAILED, format!("The active window doesn’t show “{rel}” (a folder’s panes show with a note of that folder)")));
        }
        let w = windows::ensure_window(model);
        panes::show(model, w, id);
        let abs = model.vault.as_ref().map(|v| v.abs(&rel)).unwrap_or_default();
        Ok(json!({ "path": rel, "abs_path": abs, "window": w.0 }))
    })();
    call.answer(out, answer);
}

#[allow(clippy::too_many_arguments)]
fn start_op(model: &mut Model, conn: u64, request: u64, rel: String, abs: String, kind: OpKind, props: Vec<(String, String)>, out: &mut Out) {
    let generation = model.vault.as_ref().map_or(0, |v| v.generation);
    let op = model.ids.serial();
    out.fs(FsOp::Read { path: abs.clone() }, move |o| Reply::Bridge(BridgeReply::Read { op, out: o }));
    model.bridge.ops.push(PaneOp { op, conn, request, generation, rel, abs, kind, props, existed: false });
}

fn take_op(model: &mut Model, op: u64) -> Option<PaneOp> {
    let at = model.bridge.ops.iter().position(|o| o.op == op)?;
    Some(model.bridge.ops.remove(at))
}

fn read(model: &mut Model, op: u64, answer: FsOutput, out: &mut Out) {
    let Some(mut p) = take_op(model, op) else { return };
    if model.vault.as_ref().map(|v| v.generation) != Some(p.generation) {
        return reply(out, p.conn, p.request, Err(error(FAILED, "Konijn opened another vault meanwhile")));
    }
    if matches!(p.kind, OpKind::Close) {
        return match answer {
            FsOutput::Read(file) if panes::meta(&p.rel, &file.text).pinned => reply(out, p.conn, p.request, Err(pinned_refusal(&p.rel))),
            FsOutput::Read(_) => {
                let call = Call { conn: p.conn, id: p.request, params: Value::Null, remote: false };
                trash_pane(model, &call, p.rel, out)
            }
            _ => reply(out, p.conn, p.request, Err(error(FAILED, format!("There’s no pane “{}”", p.rel)))),
        };
    }
    let existing = match answer {
        FsOutput::Read(file) if file.lossy => {
            return reply(out, p.conn, p.request, Err(error(FAILED, format!("“{}” isn’t UTF-8 text, so it can’t be changed", p.rel))));
        }
        FsOutput::Read(file) => Some(file.text),
        FsOutput::NotFound => None,
        FsOutput::Failed(why) => return reply(out, p.conn, p.request, Err(error(FAILED, why))),
        other => return reply(out, p.conn, p.request, Err(error(FAILED, format!("{other:?}")))),
    };
    p.existed = existing.is_some();
    let body = match &p.kind {
        OpKind::Put { body } => Some(body.as_str()),
        OpKind::Pin(_) | OpKind::Close => None,
    };
    let Some(text) = compose_pane(existing.as_deref(), body, &p.props) else {
        return reply(out, p.conn, p.request, Err(error(FAILED, format!("There’s no pane “{}”", p.rel))));
    };
    if existing.as_deref() == Some(text.as_str()) {
        let answer = done(&p, false);
        return reply(out, p.conn, p.request, Ok(answer));
    }
    let op = p.op;
    out.fs(FsOp::Put { path: p.abs.clone(), text }, move |o| Reply::Bridge(BridgeReply::Written { op, out: o }));
    model.bridge.ops.push(p);
}

fn done(p: &PaneOp, changed: bool) -> Value {
    match p.kind {
        OpKind::Put { .. } => json!({ "path": p.rel, "abs_path": p.abs, "created": !p.existed, "changed": changed }),
        OpKind::Pin(pinned) => json!({ "path": p.rel, "abs_path": p.abs, "pinned": pinned }),
        OpKind::Close => json!({ "path": p.rel, "abs_path": p.abs, "removed": true }),
    }
}

fn written(model: &mut Model, op: u64, answer: FsOutput, out: &mut Out) {
    let Some(p) = take_op(model, op) else { return };
    let answer = match answer {
        FsOutput::Written(_) => {
            panes::rescan(model, out);
            Ok(done(&p, true))
        }
        FsOutput::Failed(why) => Err(error(FAILED, why)),
        other => Err(error(FAILED, format!("{other:?}"))),
    };
    reply(out, p.conn, p.request, answer);
}

// ----- approvals ----------------------------------------------------------------------------

pub const DENIED: &str = "The user denied this in Konijn.";
pub const TIMED_OUT: &str = "Nobody answered in Konijn in time, so it was denied.";
pub const NO_APPROVALS: &str = "Konijn can’t ask the user for permission here, so only file edits are allowed.";

fn cap(s: &str, max: usize) -> String {
    if s.chars().count() <= max { s.to_string() } else { format!("{}…", s.chars().take(max).collect::<String>()) }
}

/// A tool call for a person to read: the command in full, else the input.
fn details(tool: &str, input: &Value) -> String {
    let field = |k: &str| input.get(k).and_then(Value::as_str).map(str::trim).filter(|s| !s.is_empty());
    let text = match tool {
        "Bash" => match (field("command"), field("description")) {
            (Some(c), Some(d)) => format!("{c}\n\n{d}"),
            (Some(c), None) => c.to_string(),
            _ => serde_json::to_string_pretty(input).unwrap_or_default(),
        },
        _ => serde_json::to_string_pretty(input).unwrap_or_default(),
    };
    cap(&text, DETAILS_CAP)
}

fn approve(model: &mut Model, call: Call, out: &mut Out) {
    let Call { conn, id, params, .. } = call;
    let tool = match required(&params, "tool_name") {
        Ok(t) => t.to_string(),
        Err(e) => return reply(out, conn, id, Err(e)),
    };
    let input = params.get("input").cloned().unwrap_or_else(|| json!({}));
    if !model.bridge.info.as_ref().is_some_and(|i| i.approvals) {
        return reply(out, conn, id, Ok(decision(false, &input, NO_APPROVALS)));
    }
    if model.quitting {
        return reply(out, conn, id, Ok(decision(false, &input, "Konijn is quitting.")));
    }
    let run = params
        .get("run")
        .and_then(|v| v.as_u64().or_else(|| v.as_str().and_then(|s| s.trim().parse().ok())))
        .map(RunId)
        .filter(|r| model.agents.run(*r).is_some_and(agents::Run::running));
    let tool_use_id = text(&params, "tool_use_id").map(str::to_string);
    let timeout = params.get("timeout_ms").and_then(Value::as_u64).unwrap_or(APPROVE_TIMEOUT_MS).clamp(1, APPROVE_TIMEOUT_MS);
    let (root, cwd) = match (model.vault.as_ref(), run.and_then(|r| model.agents.run(r))) {
        (Some(v), Some(r)) => (v.root.clone(), r.cwd.clone()),
        (Some(v), None) => (v.root.clone(), v.root.clone()),
        (None, _) => (String::new(), String::new()),
    };
    let summary = agents::stream::summarize(&tool, &input, &root, &cwd).plain();
    let approval = model.ids.approval();
    model.bridge.approvals.push(Approval {
        id: approval,
        conn,
        request: id,
        run,
        details: details(&tool, &input),
        tool,
        tool_use_id,
        input,
        summary,
    });
    asking_changed(model, run);
    out.time(TimeOp::Sleep { ms: timeout }, move |_| Reply::Bridge(BridgeReply::Expired(approval)));
}

/// The user answered approval `id` (`Event::Approve`).
pub fn answer(model: &mut Model, id: ApprovalId, allow: bool, out: &mut Out) {
    settle_approval(model, id, allow, DENIED, out);
}

fn settle_approval(model: &mut Model, id: ApprovalId, allow: bool, message: &str, out: &mut Out) {
    let Some(at) = model.bridge.approvals.iter().position(|a| a.id == id) else { return };
    let a = model.bridge.approvals.remove(at);
    reply(out, a.conn, a.request, Ok(decision(allow, &a.input, message)));
    asking_changed(model, a.run);
}

/// Run `run` ended: what it asked is denied.
pub fn run_ended(model: &mut Model, run: RunId, out: &mut Out) {
    let ids: Vec<ApprovalId> = model.bridge.approvals.iter().filter(|a| a.run == Some(run)).map(|a| a.id).collect();
    for id in ids {
        settle_approval(model, id, false, "The run ended.", out);
    }
}

/// The run an approval is about: the one that said so, else the one whose
/// tool call it is.
pub fn run_of(model: &Model, a: &Approval) -> Option<RunId> {
    a.run.or_else(|| {
        let id = a.tool_use_id.as_deref()?;
        model
            .agents
            .runs
            .iter()
            .find(|r| r.steps.iter().any(|s| matches!(s, agents::Step::Tool { id: Some(x), .. } if x == id)))
            .map(|r| r.id)
    })
}

/// A run's pane says when it waits for the user: the question the shell
/// asks now, the oldest of the run's (`Snapshot.approval` is the first).
fn asking_changed(model: &mut Model, run: Option<RunId>) {
    let Some(run) = run else { return };
    let asking = model.bridge.approvals.iter().find(|a| a.run == Some(run)).map(|a| a.summary.clone());
    let name = model.vault.as_ref().map(|v| v.name.clone()).unwrap_or_default();
    agents::set_asking(model, run, asking, &name);
}

// ----- answers -------------------------------------------------------------------------------

pub fn reply_in(model: &mut Model, reply: BridgeReply, out: &mut Out) {
    match reply {
        BridgeReply::Read { op, out: answer } => read(model, op, answer, out),
        BridgeReply::Written { op, out: answer } => written(model, op, answer, out),
        BridgeReply::Expired(id) => settle_approval(model, id, false, TIMED_OUT, out),
        BridgeReply::Timeout(id) => waits::timed_out(model, id, out),
        BridgeReply::NoteRead { pending, out: answer } => waits::note_read(model, pending, answer, out),
        BridgeReply::Now { pending, out: now } => waits::clock(model, pending, now, out),
    }
}

// ----- agent runs ------------------------------------------------------------------------------

/// What an agent run needs to reach Konijn.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct McpSetup {
    /// Where `mcp.json` goes (`--mcp-config`).
    pub config: String,
    /// What it says.
    pub json: String,
    /// Runs may ask the user (`--permission-prompt-tool`).
    pub approvals: bool,
}

/// The socket agents reach the app through, once it listens.
pub fn socket(model: &Model) -> Option<String> {
    model.bridge.info.as_ref().map(|i| i.socket.clone())
}

/// The `konijn` program, once the runtime said where it is.
pub fn helper(model: &Model) -> Option<String> {
    model.bridge.info.as_ref().and_then(|i| i.helper.clone())
}

/// `mcp.json` for runs in the vault at `root`, if the bridge is there and
/// the `konijn` program is known.
pub fn mcp_setup(model: &Model, root: &str) -> Option<McpSetup> {
    let info = model.bridge.info.as_ref()?;
    let helper = info.helper.as_ref()?;
    let json = json!({
        "mcpServers": {
            SERVER: {
                "command": helper,
                "args": ["mcp"],
                "env": { "KONIJN_SOCKET": info.socket, "KONIJN_VAULT": root },
            }
        }
    });
    let json = serde_json::to_string_pretty(&json).ok()? + "\n";
    Some(McpSetup { config: info.mcp_config.clone(), json, approvals: info.approvals })
}

/// What a run's system prompt adds when it has Konijn's tools: a line per
/// tool (`konijn_api::system_hint`).
pub fn system_hint() -> String {
    konijn_api::system_hint()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn pane_names_are_one_visible_file_name() {
        assert_eq!(pane_name(" Today.md "), Ok("Today".into()));
        assert_eq!(pane_name("Картина дня"), Ok("Картина дня".into()));
        assert_eq!(pane_name("x.MD"), Ok("x".into()));
        assert!(pane_name("").is_err());
        assert!(pane_name(".md").is_err());
        assert!(pane_name("a/b").is_err());
        assert!(pane_name(".hidden").is_err());
        assert!(pane_name("tab\there").is_err());
        assert_eq!(pane_path("", "Today"), ".konijn/panes/Today.md");
        assert_eq!(pane_path("job/X", "Run"), "job/X/.konijn/panes/Run.md");
        assert_eq!(panes::scope_of(&pane_path("job/X", "Run")), Some("job/X"));
    }

    #[test]
    fn frontmatter_values_are_quoted_when_needed() {
        assert_eq!(yaml_text("Day picture"), "Day picture");
        assert_eq!(yaml_text("sun.max"), "sun.max");
        assert_eq!(yaml_text("Inbox: 3 new"), "\"Inbox: 3 new\"");
        assert_eq!(yaml_text("2026"), "\"2026\"");
        assert_eq!(yaml_text("true"), "\"true\"");
        assert_eq!(yaml_text("# not a comment"), "\"# not a comment\"");
        assert_eq!(yaml_text("say \"hi\": now"), "'say \"hi\": now'");
        assert_eq!(yaml_text("two\nlines"), "two lines");
        let props = pane_props(&json!({ "title": "Inbox: 3", "pinned": true, "order": 2, "icon": "tray" })).unwrap();
        let text = compose_pane(None, Some("Body"), &props).unwrap();
        let meta = panes::meta(".konijn/panes/x.md", &text);
        assert_eq!((meta.title.as_str(), meta.pinned, meta.order, meta.icon.as_deref()), ("Inbox: 3", true, Some(2.0), Some("tray")));
        assert!(text.ends_with("---\nBody\n"), "{text}");
        assert!(pane_props(&json!({ "pinned": "yes" })).is_err());
        assert!(pane_props(&json!({ "order": "first" })).is_err());
    }

    #[test]
    fn a_new_body_keeps_the_files_frontmatter() {
        let old = "---\ntitle: Day\npinned: true\norder: 3\n---\nOld body\n";
        // The user pinned it: a new body keeps that.
        assert_eq!(compose_pane(Some(old), Some("New body"), &[]).as_deref(), Some("---\ntitle: Day\npinned: true\norder: 3\n---\nNew body\n"));
        // A body with its own frontmatter replaces the file's.
        assert_eq!(compose_pane(Some(old), Some("---\ntitle: X\n---\nB\n"), &[]).as_deref(), Some("---\ntitle: X\n---\nB\n"));
        // Properties given win.
        let text = compose_pane(Some(old), Some("B"), &[("pinned".into(), "false".into())]).unwrap();
        assert!(text.contains("pinned: false") && !text.contains("pinned: true"), "{text}");
        assert_eq!(compose_pane(None, None, &[]), None);
        assert_eq!(compose_pane(Some("x"), None, &[("pinned".into(), "true".into())]).as_deref(), Some("---\npinned: true\n---\nx\n"));
        assert_eq!(frontmatter("---\na: 1\n...\nrest"), Some("---\na: 1\n...\n"));
        assert_eq!(frontmatter("--- \nno end"), None);
    }

    #[test]
    fn decisions_read_as_claude_code_expects() {
        let input = json!({ "command": "ls" });
        assert_eq!(decision(true, &input, ""), json!({ "behavior": "allow", "updatedInput": { "command": "ls" } }));
        assert_eq!(decision(false, &input, "no"), json!({ "behavior": "deny", "message": "no" }));
        assert_eq!(details("Bash", &json!({ "command": "rm -rf build", "description": "Clean" })), "rm -rf build\n\nClean");
        assert!(details("Write", &json!({ "file_path": "/v/a.md" })).contains("\"file_path\""));
        assert_eq!(cap("abcdef", 3), "abc…");
    }
}
