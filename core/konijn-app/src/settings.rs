//! User settings (`settings.json`), small app state (`state.json`) and the
//! user's shortcuts (`keymap.json`), in the format the Swift and Rust apps
//! wrote (snake_case keys). Read leniently: a missing or mistyped key keeps
//! its default; keys of removed features (Reminders, the planner, vault
//! colours) and of newer versions are kept as they are and written back.
//!
//! Saving is debounced: an edit marks its file, and the files marked are
//! written together half a second later (`TimeOp::Sleep`), or at once when
//! the app quits.

use std::collections::BTreeMap;
use std::sync::Arc;

use serde_json::{Map, Value};

use crate::capabilities::{StoreFile, StoreOp, StoreOutput, TimeOp};
use crate::model::{Model, Reply};
use crate::{Out, keys};

/// How long edits wait before their file is written.
pub const SAVE_DELAY_MS: u64 = 500;

/// Text zoom steps (View ▸ Zoom In / Out).
pub const TEXT_SCALE_STEPS: [f64; 9] = [0.75, 0.85, 0.92, 1.0, 1.1, 1.2, 1.35, 1.5, 1.75];

#[derive(Clone, Debug, PartialEq)]
pub struct Settings {
    /// The vault opened at launch.
    pub vault: Option<String>,
    /// "system" | "light" | "dark"
    pub theme: String,
    /// Text zoom, 1.0 = actual size (0.5…2).
    pub text_scale: f64,
    /// Limit the text column to a comfortable reading width.
    pub readable_line_length: bool,
    /// "editing" | "reading": the view notes open in.
    pub default_view: String,
    pub auto_pair: bool,
    /// "tab" | "2" | "4"
    pub indent: String,
    /// "current" (the open note's folder) | "root"
    pub new_note_location: String,
    /// Where pasted and dropped files go: "note", "folder" or "subfolder".
    pub attachment_location: String,
    /// The folder for "folder" and "subfolder".
    pub attachments_folder: String,
    /// The note title and headings 1–3 in a serif.
    pub serif_headings: bool,
    /// Daily notes: the folder they are kept in (vault-relative; slashes
    /// around it don't count).
    pub daily_folder: String,
    /// Daily notes: a date pattern for the name, which may include folders
    /// (`YYYY-MM-DD/YYYY-MM-DD`: a folder per day, with blocks; `YYYY-MM-DD`:
    /// one file per day).
    pub daily_format: String,
    /// Daily notes: the note a new daily note copies (vault-relative; empty:
    /// none).
    pub daily_template: String,
    /// The daily settings are the user's (from the file, an edit, or carried
    /// over from the Daily Notes plugin's settings in the vault): written to
    /// the file, and the plugin's are no longer looked for.
    pub daily_saved: bool,
    /// The program agents run as and its arguments, with `{prompt}`,
    /// `{system}`, `{cwd}` (and `{vault}`, `{note}`, `{skill}`) filled in
    /// per run; `None`: Claude Code ([`crate::agents::DEFAULT_COMMAND`]).
    /// In the file: a list of strings, or one string split at spaces.
    pub agent_command: Option<Vec<String>>,
    /// The permission mode runs start in (`{permission_mode}`; one of
    /// [`crate::agents::PERMISSION_MODES`]).
    pub agent_permission_mode: String,
    /// Remote access: MCP over HTTP for agents elsewhere (`remote_mcp`).
    pub remote_mcp: RemoteMcp,
    /// Every other key of the file, kept as it was.
    pub extra: Map<String, Value>,
}

/// Remote access (Settings ▸ Agents ▸ Remote Access): Konijn's MCP tools
/// over HTTP, for agents on other machines or in containers. In the file:
/// `"remote_mcp": {"enabled": false, "address": "127.0.0.1", "port": 7337}`.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct RemoteMcp {
    /// Off until the user turns it on.
    pub enabled: bool,
    /// Where it listens: [`REMOTE_MCP_ADDRESS`] (this Mac only), a
    /// Tailscale address, `0.0.0.0` (every interface).
    pub address: String,
    /// [`REMOTE_MCP_PORT`]; 0: any free port.
    pub port: u16,
    /// Other keys of the object, kept as they were.
    pub extra: Map<String, Value>,
}

/// Remote access listens on this Mac only unless the user says otherwise.
pub const REMOTE_MCP_ADDRESS: &str = "127.0.0.1";
/// Remote access's port: not one of IANA's well-known or common ones.
pub const REMOTE_MCP_PORT: u16 = 7337;

impl Default for RemoteMcp {
    fn default() -> Self {
        RemoteMcp { enabled: false, address: REMOTE_MCP_ADDRESS.into(), port: REMOTE_MCP_PORT, extra: Map::new() }
    }
}

impl RemoteMcp {
    /// The object's keys where they are of their type; the others keep defaults.
    fn from_json(value: Value) -> RemoteMcp {
        let Value::Object(mut map) = value else { return RemoteMcp::default() };
        let mut r = RemoteMcp::default();
        take_bool(&mut map, "enabled", &mut r.enabled);
        take_str(&mut map, "address", &mut r.address);
        r.address = remote_address(&r.address);
        if let Some(port) = map.remove("port").as_ref().and_then(Value::as_u64).and_then(|p| u16::try_from(p).ok()) {
            r.port = port;
        }
        r.extra = map;
        r
    }

    /// Sorted keys, as the file has them.
    fn to_json(&self) -> Value {
        let mut fields: BTreeMap<String, Value> = self.extra.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
        fields.insert("enabled".into(), self.enabled.into());
        fields.insert("address".into(), self.address.clone().into());
        fields.insert("port".into(), self.port.into());
        Value::Object(fields.into_iter().collect())
    }
}

/// An address as typed: trimmed, and empty meaning the default.
fn remote_address(address: &str) -> String {
    let address = address.trim();
    if address.is_empty() { REMOTE_MCP_ADDRESS.into() } else { address.into() }
}

impl Default for Settings {
    fn default() -> Self {
        Settings {
            vault: None,
            theme: "system".into(),
            text_scale: 1.0,
            readable_line_length: true,
            default_view: "editing".into(),
            auto_pair: true,
            indent: "tab".into(),
            new_note_location: "current".into(),
            attachment_location: "note".into(),
            attachments_folder: "Attachments".into(),
            serif_headings: true,
            daily_folder: DAILY_FOLDER.into(),
            daily_format: DAILY_FORMAT.into(),
            daily_template: DAILY_TEMPLATE.into(),
            daily_saved: false,
            agent_command: None,
            agent_permission_mode: crate::agents::DEFAULT_PERMISSION_MODE.into(),
            remote_mcp: RemoteMcp::default(),
            extra: Map::new(),
        }
    }
}

/// The Daily Notes plugin's defaults.
pub const DAILY_FOLDER: &str = "daily";
pub const DAILY_FORMAT: &str = "YYYY-MM-DD/YYYY-MM-DD";
pub const DAILY_TEMPLATE: &str = "templates/Daily Note Template.md";

/// The daily keys of settings.json.
const DAILY_KEYS: [&str; 3] = ["daily_folder", "daily_format", "daily_template"];

fn take_str(map: &mut Map<String, Value>, key: &str, into: &mut String) {
    if let Some(Value::String(s)) = map.remove(key) {
        *into = s;
    }
}

fn take_bool(map: &mut Map<String, Value>, key: &str, into: &mut bool) {
    if let Some(Value::Bool(b)) = map.remove(key) {
        *into = b;
    }
}

fn take_f64(map: &mut Map<String, Value>, key: &str, into: &mut f64) {
    if let Some(v) = map.remove(key)
        && let Some(f) = v.as_f64()
        && f.is_finite()
    {
        *into = f;
    }
}

fn take_opt_str(map: &mut Map<String, Value>, key: &str) -> Option<String> {
    match map.remove(key) {
        Some(Value::String(s)) => Some(s),
        _ => None,
    }
}

/// Pretty JSON with sorted keys (as the Swift app wrote it).
fn write(fields: BTreeMap<String, Value>) -> String {
    serde_json::to_string_pretty(&fields).unwrap_or_else(|_| "{}".into())
}

impl Settings {
    /// `None` if the text is not a JSON object.
    pub fn from_json(json: &str) -> Option<Settings> {
        let Ok(Value::Object(mut map)) = serde_json::from_str::<Value>(json) else { return None };
        let mut s = Settings { vault: take_opt_str(&mut map, "vault"), ..Settings::default() };
        take_str(&mut map, "theme", &mut s.theme);
        take_f64(&mut map, "text_scale", &mut s.text_scale);
        take_bool(&mut map, "readable_line_length", &mut s.readable_line_length);
        take_str(&mut map, "default_view", &mut s.default_view);
        take_bool(&mut map, "auto_pair", &mut s.auto_pair);
        take_str(&mut map, "indent", &mut s.indent);
        take_str(&mut map, "new_note_location", &mut s.new_note_location);
        take_str(&mut map, "attachment_location", &mut s.attachment_location);
        take_str(&mut map, "attachments_folder", &mut s.attachments_folder);
        take_bool(&mut map, "serif_headings", &mut s.serif_headings);
        s.daily_saved = DAILY_KEYS.iter().any(|k| matches!(map.get(*k), Some(Value::String(_))));
        take_str(&mut map, "daily_folder", &mut s.daily_folder);
        take_str(&mut map, "daily_format", &mut s.daily_format);
        take_str(&mut map, "daily_template", &mut s.daily_template);
        s.agent_command = match map.remove("agent_command") {
            Some(Value::Array(items)) => {
                let list: Vec<String> = items.iter().filter_map(|v| v.as_str().map(str::to_string)).collect();
                (list.len() == items.len() && list.first().is_some_and(|p| !p.trim().is_empty())).then_some(list)
            }
            Some(Value::String(line)) => {
                let list: Vec<String> = line.split_whitespace().map(str::to_string).collect();
                (!list.is_empty()).then_some(list)
            }
            _ => None,
        };
        if let Some(Value::String(mode)) = map.remove("agent_permission_mode") {
            s.agent_permission_mode = permission_mode(&mode);
        }
        if let Some(remote) = map.remove("remote_mcp") {
            s.remote_mcp = RemoteMcp::from_json(remote);
        }
        s.text_scale = s.text_scale.clamp(0.5, 2.0);
        s.extra = map;
        Some(s)
    }

    pub fn to_json(&self) -> String {
        let mut fields: BTreeMap<String, Value> = self.extra.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
        // `null` like serde writes it, so the key stays visible in the file.
        fields.insert("vault".into(), self.vault.clone().map(Value::String).unwrap_or(Value::Null));
        fields.insert("theme".into(), self.theme.clone().into());
        fields.insert("text_scale".into(), self.text_scale.into());
        fields.insert("readable_line_length".into(), self.readable_line_length.into());
        fields.insert("default_view".into(), self.default_view.clone().into());
        fields.insert("auto_pair".into(), self.auto_pair.into());
        fields.insert("indent".into(), self.indent.clone().into());
        fields.insert("new_note_location".into(), self.new_note_location.clone().into());
        fields.insert("attachment_location".into(), self.attachment_location.clone().into());
        fields.insert("attachments_folder".into(), self.attachments_folder.clone().into());
        fields.insert("serif_headings".into(), self.serif_headings.into());
        if self.daily_saved {
            fields.insert("daily_folder".into(), self.daily_folder.clone().into());
            fields.insert("daily_format".into(), self.daily_format.clone().into());
            fields.insert("daily_template".into(), self.daily_template.clone().into());
        }
        if let Some(command) = &self.agent_command {
            fields.insert("agent_command".into(), Value::Array(command.iter().cloned().map(Value::String).collect()));
        }
        fields.insert("agent_permission_mode".into(), self.agent_permission_mode.clone().into());
        fields.insert("remote_mcp".into(), self.remote_mcp.to_json());
        write(fields)
    }

    /// Takes the Daily Notes plugin's `settings.json` (in the vault's
    /// `.konijn/plugins/daily-notes/`): its `folder`, `format` and
    /// `template`, where they are text. False if it has none of them.
    pub fn take_daily_plugin(&mut self, json: &str) -> bool {
        let Ok(Value::Object(map)) = serde_json::from_str::<Value>(json) else { return false };
        let mut any = false;
        for (key, into) in [("folder", &mut self.daily_folder), ("format", &mut self.daily_format), ("template", &mut self.daily_template)] {
            if let Some(Value::String(v)) = map.get(key) {
                *into = v.trim().to_string();
                any = true;
            }
        }
        if any {
            self.daily_saved = true;
        }
        any
    }

    /// The text one level of indentation inserts.
    pub fn indent_unit(&self) -> &'static str {
        match self.indent.as_str() {
            "2" => "  ",
            "4" => "    ",
            _ => "\t",
        }
    }

    pub fn opens_in_reading(&self) -> bool {
        self.default_view == "reading"
    }

    /// The agent command template in effect.
    pub fn agent_command(&self) -> Vec<String> {
        match &self.agent_command {
            Some(c) if !c.is_empty() => c.clone(),
            _ => crate::agents::DEFAULT_COMMAND.iter().map(|a| a.to_string()).collect(),
        }
    }
}

/// Small persisted state: last note per vault, open tabs, the sidebar.
#[derive(Clone, Debug, PartialEq)]
pub struct AppState {
    /// Legacy: read only to carry settings over.
    pub last_vault: Option<String>,
    /// Vault path → the note last open in it (absolute paths).
    pub last_notes: BTreeMap<String, String>,
    /// Vault path → the notes open in its windows, in order (two or more).
    pub open_tabs: BTreeMap<String, Vec<String>>,
    /// Vault path → its notes opened lately, most recent first (absolute
    /// paths; Search Notes lists them when nothing is typed).
    pub recent_notes: BTreeMap<String, Vec<String>>,
    /// Vault path → the panes shown collapsed (vault-relative paths of
    /// their files, sorted).
    pub collapsed_panes: BTreeMap<String, Vec<String>>,
    pub sidebar_visible: bool,
    /// 180…460.
    pub sidebar_width: f64,
    /// Legacy.
    pub text_scale: f64,
    pub extra: Map<String, Value>,
}

impl Default for AppState {
    fn default() -> Self {
        AppState {
            last_vault: None,
            last_notes: BTreeMap::new(),
            open_tabs: BTreeMap::new(),
            recent_notes: BTreeMap::new(),
            collapsed_panes: BTreeMap::new(),
            sidebar_visible: true,
            sidebar_width: 250.0,
            text_scale: 1.0,
            extra: Map::new(),
        }
    }
}

impl AppState {
    pub fn from_json(json: &str) -> Option<AppState> {
        let Ok(Value::Object(mut map)) = serde_json::from_str::<Value>(json) else { return None };
        let mut s = AppState { last_vault: take_opt_str(&mut map, "last_vault"), ..AppState::default() };
        if let Some(Value::Object(m)) = map.remove("last_notes") {
            s.last_notes = m.into_iter().filter_map(|(k, v)| Some((k, v.as_str()?.to_string()))).collect();
        }
        let lists = |m: Map<String, Value>| -> BTreeMap<String, Vec<String>> {
            m.into_iter()
                .filter_map(|(k, v)| {
                    let list = v.as_array()?.iter().filter_map(|p| p.as_str().map(str::to_string)).collect();
                    Some((k, list))
                })
                .collect()
        };
        if let Some(Value::Object(m)) = map.remove("open_tabs") {
            s.open_tabs = lists(m);
        }
        if let Some(Value::Object(m)) = map.remove("collapsed_panes") {
            s.collapsed_panes = lists(m);
        }
        if let Some(Value::Object(m)) = map.remove("recent_notes") {
            s.recent_notes = lists(m);
        }
        take_bool(&mut map, "sidebar_visible", &mut s.sidebar_visible);
        take_f64(&mut map, "sidebar_width", &mut s.sidebar_width);
        take_f64(&mut map, "text_scale", &mut s.text_scale);
        s.sidebar_width = s.sidebar_width.clamp(180.0, 460.0);
        s.extra = map;
        Some(s)
    }

    pub fn to_json(&self) -> String {
        let mut fields: BTreeMap<String, Value> = self.extra.iter().map(|(k, v)| (k.clone(), v.clone())).collect();
        fields.insert("last_vault".into(), self.last_vault.clone().map(Value::String).unwrap_or(Value::Null));
        fields.insert(
            "last_notes".into(),
            Value::Object(self.last_notes.iter().map(|(k, v)| (k.clone(), Value::String(v.clone()))).collect()),
        );
        let lists = |m: &BTreeMap<String, Vec<String>>| {
            Value::Object(m.iter().map(|(k, v)| (k.clone(), Value::Array(v.iter().cloned().map(Value::String).collect()))).collect())
        };
        fields.insert("open_tabs".into(), lists(&self.open_tabs));
        if !self.collapsed_panes.is_empty() {
            fields.insert("collapsed_panes".into(), lists(&self.collapsed_panes));
        }
        if !self.recent_notes.is_empty() {
            fields.insert("recent_notes".into(), lists(&self.recent_notes));
        }
        fields.insert("sidebar_visible".into(), self.sidebar_visible.into());
        fields.insert("sidebar_width".into(), self.sidebar_width.into());
        fields.insert("text_scale".into(), self.text_scale.into());
        write(fields)
    }

    pub fn last_note(&self, vault: &str) -> Option<&str> {
        self.last_notes.get(vault).map(String::as_str)
    }

    pub fn set_last_note(&mut self, note: &str, vault: &str) -> bool {
        if self.last_note(vault) == Some(note) {
            return false;
        }
        self.last_notes.insert(vault.into(), note.into());
        true
    }

    /// The vault's notes opened lately, most recent first.
    pub fn recent_notes(&self, vault: &str) -> &[String] {
        self.recent_notes.get(vault).map(Vec::as_slice).unwrap_or(&[])
    }

    /// False if that changes nothing.
    pub fn set_recent_notes(&mut self, notes: Vec<String>, vault: &str) -> bool {
        if self.recent_notes(vault) == notes.as_slice() {
            return false;
        }
        if notes.is_empty() {
            self.recent_notes.remove(vault);
        } else {
            self.recent_notes.insert(vault.into(), notes);
        }
        true
    }

    /// The notes open in the vault's windows (none saved: none).
    pub fn tabs(&self, vault: &str) -> &[String] {
        self.open_tabs.get(vault).map(Vec::as_slice).unwrap_or(&[])
    }

    /// The pane at `path` (vault-relative) is shown collapsed.
    pub fn pane_collapsed(&self, vault: &str, path: &str) -> bool {
        self.collapsed_panes.get(vault).is_some_and(|l| l.iter().any(|p| p == path))
    }

    /// Collapses or expands a pane; false if that changes nothing.
    pub fn set_pane_collapsed(&mut self, vault: &str, path: &str, collapsed: bool) -> bool {
        if self.pane_collapsed(vault, path) == collapsed {
            return false;
        }
        let list = self.collapsed_panes.entry(vault.into()).or_default();
        if collapsed {
            list.push(path.into());
            list.sort();
        } else {
            list.retain(|p| p != path);
        }
        if list.is_empty() {
            self.collapsed_panes.remove(vault);
        }
        true
    }

    /// One window (or none) isn't worth keeping: the last note says it all.
    pub fn set_tabs(&mut self, notes: Vec<String>, vault: &str) -> bool {
        let before = self.open_tabs.get(vault).cloned();
        if notes.len() > 1 {
            self.open_tabs.insert(vault.into(), notes);
        } else {
            self.open_tabs.remove(vault);
        }
        before != self.open_tabs.get(vault).cloned()
    }
}

// ----- edits --------------------------------------------------------------------

/// Edits from the settings window (and the zoom commands).
#[derive(Clone, Debug, PartialEq)]
pub enum SettingsEdit {
    Theme(String),
    TextScale(f64),
    ReadableLineLength(bool),
    DefaultView(String),
    AutoPair(bool),
    Indent(String),
    NewNoteLocation(String),
    AttachmentLocation(String),
    AttachmentsFolder(String),
    SerifHeadings(bool),
    /// Daily notes (trimmed).
    DailyFolder(String),
    DailyFormat(String),
    DailyTemplate(String),
    /// The agent command template; `None`: back to Claude Code.
    AgentCommand(Option<Vec<String>>),
    /// The permission mode runs start in (one that isn't known: the
    /// default).
    AgentPermissionMode(String),
    /// Remote access on or off.
    RemoteMcpEnabled(bool),
    /// Where it listens (trimmed; empty: [`REMOTE_MCP_ADDRESS`]).
    RemoteMcpAddress(String),
    RemoteMcpPort(u16),
    /// Regenerate: a new token, the old one stops working at once (not a
    /// setting: the token is a file of its own, `remote-mcp-token`).
    RemoteMcpNewToken,
}

pub fn edit(model: &mut Model, edit: SettingsEdit, out: &mut Out) {
    let mut next = (*model.settings).clone();
    match edit {
        SettingsEdit::Theme(t) => next.theme = t,
        SettingsEdit::TextScale(s) if s.is_finite() => next.text_scale = s.clamp(0.5, 2.0),
        SettingsEdit::TextScale(_) => {}
        SettingsEdit::ReadableLineLength(b) => next.readable_line_length = b,
        SettingsEdit::DefaultView(v) => next.default_view = v,
        SettingsEdit::AutoPair(b) => next.auto_pair = b,
        SettingsEdit::Indent(i) => next.indent = i,
        SettingsEdit::NewNoteLocation(l) => next.new_note_location = l,
        SettingsEdit::AttachmentLocation(l) => next.attachment_location = l,
        // Trimmed of whitespace and `/` (the settings window's rule).
        SettingsEdit::AttachmentsFolder(f) => next.attachments_folder = f.trim().trim_matches('/').to_string(),
        SettingsEdit::SerifHeadings(b) => next.serif_headings = b,
        SettingsEdit::DailyFolder(f) => (next.daily_folder, next.daily_saved) = (f.trim().to_string(), true),
        SettingsEdit::DailyFormat(f) => (next.daily_format, next.daily_saved) = (f.trim().to_string(), true),
        SettingsEdit::DailyTemplate(t) => (next.daily_template, next.daily_saved) = (t.trim().to_string(), true),
        SettingsEdit::AgentCommand(c) => next.agent_command = c.filter(|c| c.first().is_some_and(|p| !p.trim().is_empty())),
        SettingsEdit::AgentPermissionMode(m) => next.agent_permission_mode = permission_mode(&m),
        SettingsEdit::RemoteMcpEnabled(on) => next.remote_mcp.enabled = on,
        SettingsEdit::RemoteMcpAddress(a) => next.remote_mcp.address = remote_address(&a),
        SettingsEdit::RemoteMcpPort(p) => next.remote_mcp.port = p,
        SettingsEdit::RemoteMcpNewToken => return crate::bridge::remote::new_token(model, out),
    }
    set(model, next, out);
}

/// `mode` if runs may start in it, else the default.
fn permission_mode(mode: &str) -> String {
    let mode = mode.trim();
    let known = crate::agents::PERMISSION_MODES.iter().find(|m| **m == mode);
    known.copied().unwrap_or(crate::agents::DEFAULT_PERMISSION_MODE).to_string()
}

/// Replaces the settings; writes them if they changed.
pub fn set(model: &mut Model, next: Settings, out: &mut Out) {
    if *model.settings == next {
        return;
    }
    model.settings = Arc::new(next);
    mark(model, StoreFile::Settings, out);
}

/// Zoom In / Out: the next step up or down, staying put at the ends.
pub fn zoom(model: &mut Model, up: bool, out: &mut Out) {
    let s = model.settings.text_scale;
    let next = if up {
        TEXT_SCALE_STEPS.iter().copied().find(|&x| x > s + 0.001)
    } else {
        TEXT_SCALE_STEPS.iter().copied().rev().find(|&x| x < s - 0.001)
    };
    if let Some(next) = next {
        edit(model, SettingsEdit::TextScale(next), out);
    }
}

// ----- the files ------------------------------------------------------------------

/// Loading and saving the three files.
#[derive(Debug, Default)]
pub struct Store {
    /// Files asked for at start that haven't come back.
    pub loading: Vec<StoreFile>,
    /// Loaded texts until all three are in.
    loaded: Vec<(StoreFile, Option<String>)>,
    dirty: Vec<StoreFile>,
    timer: bool,
    /// Saves sent and not answered.
    pub in_flight: usize,
}

const FILES: [StoreFile; 3] = [StoreFile::Settings, StoreFile::State, StoreFile::Keymap];

/// At start: ask for the three files.
pub fn load(model: &mut Model, out: &mut Out) {
    model.store.loading = FILES.to_vec();
    for file in FILES {
        out.store(StoreOp::Load(file), move |o| Reply::Loaded(file, o));
    }
}

/// A file came back. Once all three have, the settings apply; returns true then.
pub fn loaded(model: &mut Model, file: StoreFile, answer: StoreOutput) -> bool {
    let Some(at) = model.store.loading.iter().position(|f| *f == file) else { return false };
    model.store.loading.remove(at);
    let text = match answer {
        StoreOutput::Loaded(text) => text,
        _ => None,
    };
    model.store.loaded.push((file, text));
    if !model.store.loading.is_empty() {
        return false;
    }
    let loaded = std::mem::take(&mut model.store.loaded);
    let text_of = |f: StoreFile| loaded.iter().find(|(x, _)| *x == f).and_then(|(_, t)| t.as_deref());
    let state = text_of(StoreFile::State).and_then(AppState::from_json).unwrap_or_default();
    // First run with settings: carry over what older builds kept in state.json.
    let settings = text_of(StoreFile::Settings).and_then(Settings::from_json).unwrap_or_else(|| Settings {
        vault: state.last_vault.clone(),
        text_scale: state.text_scale.clamp(0.5, 2.0),
        ..Settings::default()
    });
    let user = text_of(StoreFile::Keymap).map(keys::parse_keymap).unwrap_or_default();
    model.settings = Arc::new(settings);
    model.state = state;
    model.keymap_user = user;
    true
}

/// `file` changed: write it soon.
pub fn mark(model: &mut Model, file: StoreFile, out: &mut Out) {
    if !model.store.dirty.contains(&file) {
        model.store.dirty.push(file);
    }
    if model.quitting {
        return flush(model, out);
    }
    if !model.store.timer {
        model.store.timer = true;
        out.time(TimeOp::Sleep { ms: SAVE_DELAY_MS }, |_| Reply::StoreTimer);
    }
}

/// The state changed (last notes, tabs, the sidebar).
pub fn state_changed(model: &mut Model, out: &mut Out) {
    mark(model, StoreFile::State, out);
}

pub fn timer(model: &mut Model, out: &mut Out) {
    model.store.timer = false;
    flush(model, out);
}

/// Writes every file marked.
pub fn flush(model: &mut Model, out: &mut Out) {
    for file in std::mem::take(&mut model.store.dirty) {
        let text = match file {
            StoreFile::Settings => model.settings.to_json(),
            StoreFile::State => model.state.to_json(),
            StoreFile::Keymap => keys::keymap_json(&model.keymap_user),
            // Written by agent runs, never marked.
            StoreFile::Mcp => continue,
        };
        model.store.in_flight += 1;
        out.store(StoreOp::Save(file, text), move |o| Reply::Saved(file, o));
    }
}

pub fn saved(model: &mut Model, _file: StoreFile, _answer: StoreOutput) {
    // A failed save is not worth a notice: the next change writes again.
    model.store.in_flight = model.store.in_flight.saturating_sub(1);
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reads_the_rust_settings_file() {
        let json = r#"{
          "vault": "/Users/me/Notes",
          "theme": "dark",
          "text_scale": 1.1,
          "readable_line_length": false,
          "default_view": "reading",
          "auto_pair": true,
          "indent": "2",
          "new_note_location": "root",
          "attachments_folder": "Files",
          "reminders_sync": false,
          "planner_calendar": true
        }"#;
        let s = Settings::from_json(json).unwrap();
        assert_eq!(s.vault.as_deref(), Some("/Users/me/Notes"));
        assert_eq!(s.theme, "dark");
        assert_eq!(s.text_scale, 1.1);
        assert!(!s.readable_line_length);
        assert!(s.opens_in_reading());
        assert_eq!(s.indent_unit(), "  ");
        assert_eq!(s.attachments_folder, "Files");
        // Removed features' keys are kept for the file, not used.
        assert_eq!(s.extra.get("reminders_sync"), Some(&Value::Bool(false)));
    }

    #[test]
    fn missing_or_mistyped_keys_keep_defaults() {
        let s = Settings::from_json(r#"{"theme": "light", "auto_pair": "yes", "text_scale": 9}"#).unwrap();
        assert_eq!(s.theme, "light");
        assert_eq!(s.vault, None);
        assert!(s.auto_pair);
        assert_eq!(s.indent_unit(), "\t");
        assert_eq!(s.attachments_folder, "Attachments");
        assert_eq!(s.attachment_location, "note");
        assert_eq!(s.text_scale, 2.0, "clamped");
        assert!(Settings::from_json("[1]").is_none());
        assert!(Settings::from_json("{").is_none());
    }

    #[test]
    fn round_trips_with_snake_case_keys() {
        let mut s = Settings::from_json(r#"{"planner_show_done": false, "vault_colors": {"/v": "blue"}}"#).unwrap();
        s.vault = Some("/v".into());
        let json = s.to_json();
        let value: Value = serde_json::from_str(&json).unwrap();
        let keys: Vec<&String> = value.as_object().unwrap().keys().collect();
        assert!(keys.contains(&&"text_scale".to_string()));
        assert!(keys.contains(&&"planner_show_done".to_string()), "kept");
        let mut sorted = keys.clone();
        sorted.sort();
        assert_eq!(keys, sorted, "sorted keys");
        assert_eq!(Settings::from_json(&json).unwrap(), s);
        assert!(Settings::default().to_json().contains("\"vault\": null"));
    }

    #[test]
    fn daily_settings_are_written_once_they_are_the_users() {
        let s = Settings::default();
        assert_eq!((s.daily_folder.as_str(), s.daily_format.as_str(), s.daily_template.as_str()), (DAILY_FOLDER, DAILY_FORMAT, DAILY_TEMPLATE));
        assert!(!s.to_json().contains("daily_"), "defaults aren't written");
        let s = Settings::from_json(r#"{"daily_format": "YYYY-MM-DD", "daily_folder": 3}"#).unwrap();
        assert!(s.daily_saved);
        assert_eq!(s.daily_format, "YYYY-MM-DD");
        assert_eq!(s.daily_folder, DAILY_FOLDER, "mistyped");
        let back = Settings::from_json(&s.to_json()).unwrap();
        assert_eq!(back, s);
        assert!(s.to_json().contains(r#""daily_template": "templates/Daily Note Template.md""#));
    }

    #[test]
    fn the_daily_notes_plugins_settings_carry_over() {
        let mut s = Settings::default();
        assert!(!s.take_daily_plugin(r#"{"other": 1}"#));
        assert!(!s.take_daily_plugin("not json"));
        assert!(!s.daily_saved);
        assert!(s.take_daily_plugin("{\n  \"folder\": \"/journal/\",\n  \"format\": \"YYYY-MM-DD\",\n  \"template\": 7\n}"));
        assert!(s.daily_saved);
        assert_eq!(s.daily_folder, "/journal/");
        assert_eq!(s.daily_format, "YYYY-MM-DD");
        assert_eq!(s.daily_template, DAILY_TEMPLATE);
    }

    #[test]
    fn remote_access_is_off_on_this_mac_by_default_and_round_trips() {
        let s = Settings::default();
        assert_eq!((s.remote_mcp.enabled, s.remote_mcp.address.as_str(), s.remote_mcp.port), (false, "127.0.0.1", 7337));
        let written: Value = serde_json::from_str(&s.to_json()).unwrap();
        assert_eq!(written["remote_mcp"], serde_json::json!({ "address": "127.0.0.1", "enabled": false, "port": 7337 }));
        let s = Settings::from_json(r#"{"remote_mcp": {"enabled": true, "address": " 100.64.0.7 ", "port": 8000, "later": [1]}}"#).unwrap();
        assert_eq!((s.remote_mcp.enabled, s.remote_mcp.address.as_str(), s.remote_mcp.port), (true, "100.64.0.7", 8000));
        assert_eq!(Settings::from_json(&s.to_json()).unwrap(), s, "a newer version's key is kept");
        assert!(s.to_json().contains("\"later\""));
        // Mistyped or out of range: the defaults.
        let s = Settings::from_json(r#"{"remote_mcp": {"enabled": "yes", "address": 7, "port": 70000}}"#).unwrap();
        assert_eq!(s.remote_mcp, RemoteMcp::default());
        assert_eq!(Settings::from_json(r#"{"remote_mcp": 1}"#).unwrap().remote_mcp, RemoteMcp::default());
        assert_eq!(Settings::from_json(r#"{"remote_mcp": {"address": ""}}"#).unwrap().remote_mcp.address, "127.0.0.1");
    }

    #[test]
    fn reads_the_rust_state_file() {
        let json = r#"{"last_vault": "/v", "last_notes": {"/v": "/v/a.md"}, "sidebar_visible": false, "sidebar_width": 300.0, "text_scale": 1.0}"#;
        let st = AppState::from_json(json).unwrap();
        assert_eq!(st.last_vault.as_deref(), Some("/v"));
        assert_eq!(st.last_note("/v"), Some("/v/a.md"));
        assert!(!st.sidebar_visible);
        assert_eq!(st.sidebar_width, 300.0);
        assert!(st.tabs("/v").is_empty());
        assert_eq!(AppState::from_json(r#"{"sidebar_width": 9000}"#).unwrap().sidebar_width, 460.0);
    }

    #[test]
    fn a_vaults_tabs_are_kept_in_order() {
        let mut st = AppState::default();
        st.set_tabs(vec!["/v/b.md".into(), "/v/a.md".into()], "/v");
        let back = AppState::from_json(&st.to_json()).unwrap();
        assert_eq!(back.tabs("/v"), ["/v/b.md", "/v/a.md"]);
        // One tab is just the last note.
        st.set_tabs(vec!["/v/a.md".into()], "/v");
        assert!(st.tabs("/v").is_empty());
    }
}
