//! JavaScript plugins (docs/plugins): finding them, turning them on and off,
//! keeping their view of Safire up to date, and carrying out what they ask
//! for on the main thread, the way the user's own actions are carried out.
//!
//! Plugins live in the vault, in `.safire/plugins/<id>/` (with their
//! settings and data); built-in ones ship inside Safire. Their code runs on
//! the plugin thread (`host`).

pub(crate) mod host;
pub(crate) mod jsc;
pub(crate) mod meta;
pub mod settings_page;

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::Sender;
use std::time::{Duration, SystemTime};

use gpui::{App, Global, SharedString, Window};
use serde_json::{Value, json};

use crate::commands::{self, MenuPlacement, PluginCommand, Source, When};
use crate::editor::{Mode, Selection};
use crate::workspace::{MainWindow, Workspace};
use host::{ApiError, FromHost, LoadSpec, Mirror, ToHost};

pub use host::{Manifest, log_path};

/// `cmd-shift-d` and `shift-cmd-d` are the same shortcut (for `app.keymap`).
pub fn normalize_keys(keys: &str) -> String {
    keys.split_whitespace()
        .filter_map(|s| {
            gpui::Keystroke::parse_with_os(s, gpui::OperatingSystem::Mac).ok().map(|k| k.unparse(gpui::OperatingSystem::Mac))
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// Plugins that ship with Safire: manifest and code (built from
/// `plugins/<id>/src` by `plugins/build.sh`).
const BUILTIN: &[(&str, &str)] =
    &[(include_str!("../../plugins/daily-notes/manifest.json"), include_str!("../../plugins/daily-notes/main.js"))];

#[derive(Clone, Debug, PartialEq)]
pub enum PluginStatus {
    Off,
    Starting,
    Running,
    Failed(String),
}

pub struct Entry {
    pub manifest: Manifest,
    pub builtin: bool,
    /// The plugin's folder in the vault (its code too, unless built in).
    pub dir: PathBuf,
    code_stamp: Option<SystemTime>,
    pub enabled: bool,
    pub status: PluginStatus,
    /// The settings the plugin declared (`this.settings(...)`), in order.
    pub schema: Vec<(String, Value)>,
    pub settings: serde_json::Map<String, Value>,
}

impl Entry {
    fn code(&self) -> Option<String> {
        if self.builtin {
            return BUILTIN
                .iter()
                .find(|(m, _)| serde_json::from_str::<Manifest>(m).is_ok_and(|m| m.id == self.manifest.id))
                .map(|(_, code)| code.to_string());
        }
        std::fs::read_to_string(self.code_path()).ok()
    }

    fn code_path(&self) -> PathBuf {
        self.dir.join(self.manifest.main.clone().unwrap_or_else(|| "main.js".into()))
    }

    pub fn may(&self, permission: &str) -> bool {
        self.manifest.permissions.iter().any(|p| p == permission)
    }
}

/// What the workspace looked like when last sent to the plugins.
#[derive(Clone, Default, PartialEq)]
struct Seen {
    root: Option<PathBuf>,
    note: Option<String>,
    mode: &'static str,
    view: &'static str,
    sidebar: bool,
    history: (Vec<String>, usize),
    version: u64,
    selection: (usize, usize),
    focused: bool,
    dirty: bool,
}

pub struct Plugins {
    to_host: Sender<ToHost>,
    root: Option<PathBuf>,
    pub entries: Vec<Entry>,
    mirror: Mirror,
    seen: Seen,
    sync_pending: bool,
}

impl Global for Plugins {}

fn running(cx: &App) -> bool {
    cx.try_global::<Plugins>()
        .is_some_and(|p| p.entries.iter().any(|e| matches!(e.status, PluginStatus::Running | PluginStatus::Starting)))
}

fn send(cx: &App, msg: ToHost) {
    if let Some(p) = cx.try_global::<Plugins>() {
        let _ = p.to_host.send(msg);
    }
}

/// Start the plugin thread. Plugins load when a vault opens.
pub fn init(cx: &mut App) {
    let (tx, mut rx) = futures::channel::mpsc::unbounded();
    let to_host = host::spawn(tx);
    let mirror = Mirror { version: env!("CARGO_PKG_VERSION").into(), locale: system_locale(), ..Default::default() };
    cx.set_global(Plugins { to_host, root: None, entries: Vec::new(), mirror, seen: Seen::default(), sync_pending: false });
    cx.spawn(async move |cx| {
        use futures::StreamExt as _;
        while let Some(msg) = rx.next().await {
            cx.update(|cx| handle(msg, cx));
        }
    })
    .detach();
    // Reload a vault plugin when its code changes (while you develop it).
    cx.spawn(async move |cx| {
        loop {
            cx.background_executor().timer(Duration::from_millis(1000)).await;
            cx.update(reload_changed);
        }
    })
    .detach();
}

pub(crate) fn system_locale() -> String {
    #[cfg(target_os = "macos")]
    {
        use objc2_foundation::NSLocale;
        // "en_US@rg=nlzzzz" → "en-US": a language tag JavaScript's Intl accepts.
        let id = NSLocale::currentLocale().localeIdentifier().to_string();
        let id = id.split('@').next().unwrap_or("en_US").replace('_', "-");
        return if id.is_empty() { "en-US".into() } else { id };
    }
    #[allow(unreachable_code)]
    "en-US".into()
}

// -- The vault's plugins -----------------------------------------------------------

fn plugins_dir(root: &Path) -> PathBuf {
    root.join(".safire").join("plugins")
}

fn enabled_file(root: &Path) -> PathBuf {
    root.join(".safire").join("plugins.json")
}

fn valid_id(id: &str) -> bool {
    !id.is_empty() && id.chars().all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == '-')
}

/// Built-in plugins, then the vault's (a vault plugin with a built-in's id
/// takes its place, so it can be developed further).
fn discover(root: &Path) -> Vec<Entry> {
    let enabled: BTreeMap<String, bool> = std::fs::read_to_string(enabled_file(root))
        .ok()
        .and_then(|s| serde_json::from_str(&s).ok())
        .unwrap_or_default();
    let mut entries: Vec<Entry> = Vec::new();
    let add = |manifest: Manifest, builtin: bool, entries: &mut Vec<Entry>| {
        if !valid_id(&manifest.id) {
            return;
        }
        let dir = plugins_dir(root).join(&manifest.id);
        let settings = std::fs::read_to_string(dir.join("settings.json"))
            .ok()
            .and_then(|s| serde_json::from_str(&s).ok())
            .unwrap_or_default();
        let on = enabled.get(&manifest.id).copied().unwrap_or(builtin);
        entries.retain(|e| e.manifest.id != manifest.id);
        entries.push(Entry { manifest, builtin, dir, code_stamp: None, enabled: on, status: PluginStatus::Off, schema: Vec::new(), settings });
    };
    for (manifest, _) in BUILTIN {
        if let Ok(m) = serde_json::from_str::<Manifest>(manifest) {
            add(m, true, &mut entries);
        }
    }
    if let Ok(read) = std::fs::read_dir(plugins_dir(root)) {
        let mut dirs: Vec<PathBuf> = read.flatten().map(|e| e.path()).filter(|p| p.join("manifest.json").is_file()).collect();
        dirs.sort();
        for dir in dirs {
            let manifest = std::fs::read_to_string(dir.join("manifest.json")).ok().and_then(|s| serde_json::from_str::<Manifest>(&s).ok());
            if let Some(m) = manifest.filter(|m| dir.file_name().is_some_and(|n| n.to_string_lossy() == m.id)) {
                add(m, false, &mut entries);
            }
        }
    }
    entries
}

/// The vault changed (or closed): turn off its plugins and start the new one's.
pub fn set_vault(root: Option<PathBuf>, cx: &mut App) {
    if cx.try_global::<Plugins>().is_none() {
        return;
    }
    let ids: Vec<String> = cx.global::<Plugins>().entries.iter().map(|e| e.manifest.id.clone()).collect();
    for id in ids {
        stop(&id, cx);
    }
    let entries = root.as_deref().map(discover).unwrap_or_default();
    {
        let p = cx.global_mut::<Plugins>();
        p.root = root;
        p.entries = entries;
        p.seen = Seen::default();
    }
    sync_now(cx);
    let enabled: Vec<String> = cx.global::<Plugins>().entries.iter().filter(|e| e.enabled).map(|e| e.manifest.id.clone()).collect();
    for id in enabled {
        start(&id, cx);
    }
    cx.refresh_windows();
}

/// Rescan the vault's plugin folder (Settings ▸ Plugins ▸ Reload list).
pub fn rediscover(cx: &mut App) {
    let root = cx.global::<Plugins>().root.clone();
    set_vault(root, cx);
}

fn start(id: &str, cx: &mut App) {
    let Some(root) = cx.global::<Plugins>().root.clone() else { return };
    let Some(e) = cx.global_mut::<Plugins>().entries.iter_mut().find(|e| e.manifest.id == id) else { return };
    let Some(code) = e.code() else {
        e.status = PluginStatus::Failed(format!("can't read {}", e.code_path().display()));
        return;
    };
    e.code_stamp = (!e.builtin).then(|| std::fs::metadata(e.code_path()).and_then(|m| m.modified()).ok()).flatten();
    e.status = PluginStatus::Starting;
    e.schema.clear();
    let spec = LoadSpec { manifest: e.manifest.clone(), code, data_dir: plugins_dir(&root).join(id), settings: e.settings.clone() };
    send(cx, ToHost::Load(Box::new(spec)));
    cx.refresh_windows();
}

fn stop(id: &str, cx: &mut App) {
    send(cx, ToHost::Unload { plugin: id.to_string() });
    commands::remove_plugin(id, cx);
    if let Some(e) = cx.global_mut::<Plugins>().entries.iter_mut().find(|e| e.manifest.id == id) {
        e.status = PluginStatus::Off;
    }
}

/// Turn a plugin on or off (Settings ▸ Plugins), remembered in the vault.
pub fn set_enabled(id: &str, on: bool, cx: &mut App) {
    let Some(root) = cx.global::<Plugins>().root.clone() else { return };
    let mut map = BTreeMap::new();
    for e in cx.global_mut::<Plugins>().entries.iter_mut() {
        if e.manifest.id == id {
            e.enabled = on;
        }
        map.insert(e.manifest.id.clone(), e.enabled);
    }
    if let Ok(json) = serde_json::to_string_pretty(&map) {
        let _ = host::write_atomic(&enabled_file(&root), &json);
    }
    if on { start(id, cx) } else { stop(id, cx) }
    cx.refresh_windows();
}

pub fn reload(id: &str, cx: &mut App) {
    stop(id, cx);
    start(id, cx);
}

fn reload_changed(cx: &mut App) {
    let Some(p) = cx.try_global::<Plugins>() else { return };
    let changed: Vec<String> = p
        .entries
        .iter()
        .filter(|e| !e.builtin && e.enabled && e.status != PluginStatus::Off)
        .filter(|e| std::fs::metadata(e.code_path()).and_then(|m| m.modified()).ok() != e.code_stamp)
        .map(|e| e.manifest.id.clone())
        .collect();
    for id in changed {
        reload(&id, cx);
    }
}

/// Change a plugin setting (its page in Settings ▸ Plugins).
pub fn set_setting(id: &str, key: &str, value: Value, cx: &mut App) {
    let Some(e) = cx.global_mut::<Plugins>().entries.iter_mut().find(|e| e.manifest.id == id) else { return };
    e.settings.insert(key.to_string(), value.clone());
    let _ = host::write_atomic(&e.dir.join("settings.json"), &serde_json::to_string_pretty(&e.settings).unwrap_or_default());
    send(cx, ToHost::Setting { plugin: id.to_string(), key: key.to_string(), value });
}

pub fn setting_value(id: &str, key: &str, cx: &App) -> Value {
    let Some(e) = cx.global::<Plugins>().entries.iter().find(|e| e.manifest.id == id) else { return Value::Null };
    e.settings
        .get(key)
        .cloned()
        .or_else(|| e.schema.iter().find(|(k, _)| k == key).and_then(|(_, s)| s.get("default").cloned()))
        .unwrap_or(Value::Null)
}

// -- What plugins see ----------------------------------------------------------------

fn rel(root: &Path, path: &Path) -> Option<String> {
    path.strip_prefix(root).ok().map(|p| p.to_string_lossy().replace('\\', "/"))
}

fn note_ref(rel: &str) -> Value {
    let title = rel.rsplit('/').next().unwrap_or(rel).trim_end_matches(".md");
    json!({ "path": rel, "title": title })
}

/// Anything shown may have changed: update what plugins see (soon, once).
pub fn schedule_sync(cx: &mut App) {
    if !running(cx) || cx.global::<Plugins>().sync_pending {
        return;
    }
    cx.global_mut::<Plugins>().sync_pending = true;
    cx.defer(|cx| {
        cx.global_mut::<Plugins>().sync_pending = false;
        sync_now(cx);
    });
}

/// Send plugins Safire's current state, and events for what changed.
fn sync_now(cx: &mut App) {
    if cx.try_global::<Plugins>().is_none() {
        return;
    }
    let Some(main) = cx.try_global::<MainWindow>() else { return };
    let (window, Some(ws)) = (main.window, main.workspace.upgrade()) else { return };
    let editor = ws.read(cx).editor().clone();
    let focused = window.update(cx, |_, window, cx| editor.read(cx).focus_handle_is_focused(window)).ok();
    let w = ws.read(cx);
    let e = editor.read(cx);
    let root = w.vault_root().map(Path::to_path_buf);
    let note = e.path().and_then(|p| root.as_deref().and_then(|r| rel(r, p)));
    let sel = e.selection();
    let (history, history_ix) = w.history();
    let seen = Seen {
        root: root.clone(),
        note: note.clone(),
        mode: if e.mode() == Mode::Reading { "reading" } else { "editing" },
        view: if w.planner_visible() { "planner" } else { "editor" },
        sidebar: w.sidebar_visible(),
        history: (history.iter().filter_map(|h| root.as_deref().and_then(|r| rel(r, h))).collect(), history_ix),
        version: e.version(),
        selection: (sel.anchor, sel.head),
        focused: focused.unwrap_or(cx.global::<Plugins>().seen.focused),
        dirty: e.is_dirty(),
    };
    let previous = cx.global::<Plugins>().seen.clone();
    if seen == previous && cx.global::<Plugins>().mirror.root == root {
        return;
    }
    let text_changed = seen.version != previous.version || seen.note != previous.note || cx.global::<Plugins>().mirror.editor.note.is_none() && note.is_some();
    let text: Arc<str> = if text_changed { Arc::from(e.text()) } else { cx.global::<Plugins>().mirror.editor.text.clone() };
    let (anchor, head) = (e.utf16_offset(sel.anchor), e.utf16_offset(sel.head));
    let vault_info = root.as_ref().map(|r| json!({ "name": w.vault_name(), "path": r.to_string_lossy() }));
    let workspace = json!({
        "vault": vault_info,
        "activeNote": note.as_deref().map(note_ref),
        "mode": seen.mode,
        "view": seen.view,
        "sidebarVisible": seen.sidebar,
        "history": { "notes": seen.history.0, "index": seen.history.1 },
    });
    let dark = cx.theme_is_dark();
    let p = cx.global_mut::<Plugins>();
    p.mirror.root = root;
    p.mirror.workspace = workspace;
    p.mirror.dark = dark;
    p.mirror.editor = host::EditorMirror {
        note: note.as_deref().map(note_ref),
        text,
        version: seen.version,
        anchor,
        head,
        focused: seen.focused,
        dirty: seen.dirty,
    };
    p.seen = seen.clone();
    let mirror = Arc::new(p.mirror.clone());
    let _ = p.to_host.send(ToHost::State(mirror));
    // Events, after the state they describe.
    if seen.root != previous.root && seen.root.is_some() {
        emit("workspace:vault-open", json!([vault_info_of(cx)]), cx);
    }
    if seen.note != previous.note {
        emit("workspace:note-open", json!([seen.note.as_deref().map(note_ref)]), cx);
    } else if seen.version != previous.version {
        emit("editor:change", json!([{ "version": seen.version }]), cx);
    }
    if seen.mode != previous.mode {
        emit("workspace:mode-change", json!([seen.mode]), cx);
    }
    if seen.view != previous.view {
        emit("workspace:view-change", json!([seen.view]), cx);
    }
    if seen.selection != previous.selection && seen.note == previous.note {
        emit("editor:selection", json!([{ "anchor": anchor, "head": head }]), cx);
    }
}

fn vault_info_of(cx: &App) -> Value {
    cx.global::<Plugins>().mirror.workspace.get("vault").cloned().unwrap_or(Value::Null)
}

fn emit(name: &str, args: Value, cx: &App) {
    send(cx, ToHost::Event { name: name.to_string(), args });
}

/// Commands or shortcuts changed: plugins see the new ones.
pub fn keymap_changed(cx: &mut App) {
    if cx.try_global::<Plugins>().is_none() {
        return;
    }
    let commands = Arc::new(commands::infos(cx));
    let keymap = Arc::new(commands::active_keymap(cx));
    let p = cx.global_mut::<Plugins>();
    p.mirror.commands = commands;
    p.mirror.keymap = keymap;
    let mirror = Arc::new(p.mirror.clone());
    let _ = p.to_host.send(ToHost::State(mirror));
    emit("keymap:change", json!([]), cx);
}

/// Files in the vault may have changed (for Dataview blocks too).
pub fn vault_changed(cx: &mut App) {
    crate::dataview::vault_changed(cx);
    if running(cx) {
        send(cx, ToHost::VaultChanged);
    }
}

pub fn note_saved(cx: &mut App) {
    if !running(cx) {
        return;
    }
    if let Some(note) = cx.global::<Plugins>().seen.note.clone() {
        emit("editor:save", json!([note_ref(&note)]), cx);
    }
}

pub fn window_focused(cx: &mut App) {
    if running(cx) {
        emit("workspace:window-focus", json!([]), cx);
    }
}

pub fn appearance_changed(cx: &mut App) {
    if running(cx) {
        let dark = cx.theme_is_dark();
        cx.global_mut::<Plugins>().mirror.dark = dark;
        emit("system:appearance-change", json!([dark]), cx);
    }
}

trait ThemeDark {
    fn theme_is_dark(&self) -> bool;
}

impl ThemeDark for App {
    fn theme_is_dark(&self) -> bool {
        use gpui_kit::component::ActiveTheme as _;
        self.theme().mode.is_dark()
    }
}

// -- Commands ----------------------------------------------------------------------

/// Whether a plugin command's `when` holds now. Uses the state last sent
/// to plugins, so it can be asked from inside the workspace's own updates.
pub fn when_holds(when: When, cx: &App) -> bool {
    let Some(p) = cx.try_global::<Plugins>() else { return false };
    let seen = &p.seen;
    let planner = seen.view == "planner";
    match when {
        When::Always => true,
        When::Vault => seen.root.is_some() || p.root.is_some(),
        When::Note => seen.note.is_some(),
        When::Editor => seen.note.is_some() && !planner,
        When::Planner => planner,
    }
}

pub fn run_command(plugin: &str, id: &str, source: Source, args: Option<Value>, cx: &mut App) {
    send(cx, ToHost::Command { plugin: plugin.to_string(), id: id.to_string(), source: source.as_str(), args });
}

/// Every command run, for plugins listening (`app.commands.on("run")`).
pub fn command_ran(id: &str, source: Source, cx: &App) {
    if running(cx) {
        emit("commands:run", json!([{ "id": id, "source": source.as_str() }]), cx);
    }
}

/// `safire://plugin/<id>/<path>?<query>`. `false` if it isn't one.
pub fn open_url(url: &str, cx: &mut App) -> bool {
    let Some(rest) = url.strip_prefix("safire://plugin/") else { return false };
    let (path, query) = rest.split_once('?').unwrap_or((rest, ""));
    let (id, path) = path.split_once('/').unwrap_or((path, ""));
    let params: BTreeMap<String, String> = query
        .split('&')
        .filter(|p| !p.is_empty())
        .map(|p| {
            let (k, v) = p.split_once('=').unwrap_or((p, ""));
            (percent_decode(k), percent_decode(v))
        })
        .collect();
    let running = cx
        .try_global::<Plugins>()
        .is_some_and(|p| p.entries.iter().any(|e| e.manifest.id == id && e.status == PluginStatus::Running));
    if running {
        send(cx, ToHost::Uri { plugin: id.to_string(), path: percent_decode(path.trim_matches('/')), params });
    }
    true
}

fn percent_decode(s: &str) -> String {
    let bytes = s.replace('+', " ").into_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        if bytes[i] == b'%'
            && i + 2 < bytes.len()
            && let Ok(b) = u8::from_str_radix(std::str::from_utf8(&bytes[i + 1..i + 3]).unwrap_or(""), 16)
        {
            out.push(b);
            i += 3;
            continue;
        }
        out.push(bytes[i]);
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

// -- Requests -----------------------------------------------------------------------------

fn handle(msg: FromHost, cx: &mut App) {
    match msg {
        FromHost::Status { plugin, status } => on_status(&plugin, status, cx),
        FromHost::Request { plugin, call, method, args } => {
            let running = cx
                .global::<Plugins>()
                .entries
                .iter()
                .any(|e| e.manifest.id == plugin && matches!(e.status, PluginStatus::Running | PluginStatus::Starting));
            if !running {
                return;
            }
            if let Some(result) = request(&plugin, call, &method, &args, cx) {
                reply(&plugin, call, result, cx);
            }
        }
    }
}

fn on_status(plugin: &str, status: host::Status, cx: &mut App) {
    let name = plugin_name(plugin, cx);
    let Some(e) = cx.global_mut::<Plugins>().entries.iter_mut().find(|e| e.manifest.id == plugin) else { return };
    match status {
        host::Status::Running => {
            if e.status == PluginStatus::Starting {
                e.status = PluginStatus::Running;
            }
            sync_now(cx);
            keymap_changed(cx);
        }
        host::Status::Failed(message) => {
            e.status = PluginStatus::Failed(message.clone());
            commands::remove_plugin(plugin, cx);
            notice(&format!("{name} stopped: {message}"), None, cx);
        }
        host::Status::Stopped => {}
    }
    cx.refresh_windows();
}

fn plugin_name(id: &str, cx: &App) -> String {
    cx.global::<Plugins>().entries.iter().find(|e| e.manifest.id == id).map(|e| e.manifest.name.clone()).unwrap_or_else(|| id.into())
}

/// Answer a request (after updating what plugins see, so a resolved
/// promise always finds the state it caused).
fn reply(plugin: &str, call: u64, result: Result<Value, ApiError>, cx: &mut App) {
    if call == 0 {
        if let Err(ApiError::Failed(e) | ApiError::Permission(e)) = &result {
            eprintln!("safire: plugin {plugin}: {e}");
        }
        return;
    }
    sync_now(cx);
    send(cx, ToHost::Reply { plugin: plugin.to_string(), call, result });
}

/// Show a short message at the bottom of the main window.
pub fn notice(text: &str, timeout: Option<Duration>, cx: &mut App) {
    let text = SharedString::from(text.to_string());
    let timeout = timeout.unwrap_or(Duration::from_secs(4));
    with_ws(cx, move |ws, _, cx| ws.notice(text, timeout, cx));
}

fn with_ws<R>(cx: &mut App, f: impl FnOnce(&mut Workspace, &mut Window, &mut gpui::Context<Workspace>) -> R) -> Option<R> {
    let main = cx.try_global::<MainWindow>()?;
    let (window, ws) = (main.window, main.workspace.upgrade()?);
    window.update(cx, |_, window, cx| ws.update(cx, |ws, cx| f(ws, window, cx))).ok()
}

fn failed(message: impl Into<String>) -> Result<Value, ApiError> {
    Err(ApiError::Failed(message.into()))
}

fn arg<'a>(args: &'a Value, key: &str) -> &'a str {
    args.get(key).and_then(Value::as_str).unwrap_or("")
}

/// Carry out a request; `None` if it answers later by itself.
fn request(plugin: &str, call: u64, method: &str, args: &Value, cx: &mut App) -> Option<Result<Value, ApiError>> {
    let entry_may = |perm: &str, cx: &App| cx.global::<Plugins>().entries.iter().any(|e| e.manifest.id == plugin && e.may(perm));
    let root = cx.global::<Plugins>().root.clone();
    let open_note = cx.global::<Plugins>().seen.note.clone();
    let abs = |rel: &str| -> Result<PathBuf, ApiError> {
        let root = root.as_deref().ok_or_else(|| ApiError::Failed("no vault is open".into()))?;
        host::vault_path(root, rel)
    };
    let needs_vault = |rel: &str, cx: &App| -> Result<(), ApiError> {
        if Some(rel.trim_start_matches('/')) == open_note.as_deref() || entry_may("vault", cx) {
            Ok(())
        } else {
            Err(ApiError::Permission("vault".into()))
        }
    };
    let result = match method {
        // -- Commands --
        "commands.register" => {
            let id = arg(args, "id");
            if !id.starts_with(&format!("{plugin}.")) {
                return Some(failed("bad command id"));
            }
            let menus = args
                .get("menus")
                .and_then(Value::as_array)
                .map(|ms| {
                    ms.iter()
                        .map(|m| MenuPlacement {
                            menu: SharedString::from(arg(m, "menu").to_string()),
                            group: m.get("group").and_then(Value::as_str).map(|g| SharedString::from(g.to_string())),
                        })
                        .collect()
                })
                .unwrap_or_default();
            let hotkeys = args
                .get("hotkeys")
                .and_then(Value::as_array)
                .map(|h| h.iter().filter_map(Value::as_str).map(|k| SharedString::from(k.to_string())).collect())
                .unwrap_or_default();
            commands::add_plugin_command(
                PluginCommand {
                    plugin: plugin.to_string().into(),
                    plugin_name: plugin_name(plugin, cx).into(),
                    id: id.to_string().into(),
                    name: arg(args, "name").to_string().into(),
                    hotkeys,
                    when: When::parse(arg(args, "when")),
                    menus,
                    hidden: args.get("hidden").and_then(Value::as_bool).unwrap_or(false),
                },
                cx,
            );
            Ok(Value::Null)
        }
        "commands.update" => {
            let id = arg(args, "id").to_string();
            if !id.starts_with(&format!("{plugin}.")) {
                return Some(failed("bad command id"));
            }
            let (name, enabled, checked) = (
                args.get("name").and_then(Value::as_str).map(str::to_string),
                args.get("enabled").and_then(Value::as_bool),
                args.get("checked").and_then(Value::as_bool),
            );
            commands::update_plugin_command(
                &id,
                |c| {
                    if let Some(n) = name {
                        c.name = n.into();
                    }
                    if let Some(e) = enabled {
                        c.enabled = e;
                    }
                    if let Some(k) = checked {
                        c.checked = k;
                    }
                },
                cx,
            );
            Ok(Value::Null)
        }
        "commands.unregister" => {
            let id = arg(args, "id");
            if id.starts_with(&format!("{plugin}.")) {
                commands::remove_plugin_command(id, cx);
            }
            Ok(Value::Null)
        }
        "commands.run" => {
            let id = arg(args, "id");
            if commands::run(id, Source::Api, args.get("args").cloned(), cx) { Ok(Value::Null) } else { failed(format!("no command {id}")) }
        }
        // -- Settings --
        "settings.schema" => {
            let schema: Vec<(String, Value)> =
                args.get("schema").and_then(Value::as_object).map(|o| o.iter().map(|(k, v)| (k.clone(), v.clone())).collect()).unwrap_or_default();
            if let Some(e) = cx.global_mut::<Plugins>().entries.iter_mut().find(|e| e.manifest.id == plugin) {
                e.schema = schema;
            }
            cx.refresh_windows();
            Ok(Value::Null)
        }
        "settings.set" => {
            let key = arg(args, "key").to_string();
            let known = cx.global::<Plugins>().entries.iter().any(|e| e.manifest.id == plugin && e.schema.iter().any(|(k, _)| *k == key));
            if !known {
                return Some(failed(format!("no setting {key}")));
            }
            set_setting(plugin, &key, args.get("value").cloned().unwrap_or(Value::Null), cx);
            cx.refresh_windows();
            Ok(Value::Null)
        }
        // -- Interface --
        "ui.notice" => {
            let timeout = args.get("timeout").and_then(Value::as_f64).map(|ms| Duration::from_millis(ms.clamp(500., 60_000.) as u64));
            notice(arg(args, "message"), timeout, cx);
            Ok(Value::Null)
        }
        "ui.error" => {
            let name = plugin_name(plugin, cx);
            notice(&format!("{name}: {}", arg(args, "message")), None, cx);
            Ok(Value::Null)
        }
        "ui.pick" => {
            let items: Vec<(SharedString, SharedString)> = args
                .get("items")
                .and_then(Value::as_array)
                .map(|items| items.iter().map(|i| (arg(i, "title").to_string().into(), arg(i, "detail").to_string().into())).collect())
                .unwrap_or_default();
            let placeholder: SharedString = args.get("placeholder").and_then(Value::as_str).unwrap_or("Choose…").to_string().into();
            let selected = args.get("selected").and_then(Value::as_u64).unwrap_or(0) as usize;
            let rx = with_ws(cx, move |ws, window, cx| ws.pick(items, placeholder, selected, window, cx));
            let plugin = plugin.to_string();
            cx.spawn(async move |cx| {
                let chosen = match rx {
                    Some(rx) => rx.await.ok(),
                    None => None,
                };
                cx.update(|cx| reply(&plugin, call, Ok(json!(chosen)), cx));
            })
            .detach();
            return None;
        }
        "ui.prompt" => {
            let title = args.get("title").and_then(Value::as_str).map(|t| SharedString::from(t.to_string()));
            let placeholder: SharedString = args.get("placeholder").and_then(Value::as_str).unwrap_or("").to_string().into();
            let value = args.get("value").and_then(Value::as_str).map(str::to_string);
            let rx = with_ws(cx, move |ws, window, cx| ws.prompt(title, placeholder, value, window, cx));
            let plugin = plugin.to_string();
            cx.spawn(async move |cx| {
                let text = match rx {
                    Some(rx) => rx.await.ok(),
                    None => None,
                };
                cx.update(|cx| reply(&plugin, call, Ok(json!(text)), cx));
            })
            .detach();
            return None;
        }
        "ui.confirm" => {
            let title = arg(args, "title").to_string();
            let message = args.get("message").and_then(Value::as_str).map(str::to_string);
            let ok = args.get("confirm").and_then(Value::as_str).unwrap_or("OK").to_string();
            let cancel = args.get("cancel").and_then(Value::as_str).unwrap_or("Cancel").to_string();
            let level = if args.get("destructive").and_then(Value::as_bool).unwrap_or(false) {
                gpui::PromptLevel::Critical
            } else {
                gpui::PromptLevel::Info
            };
            let rx = with_ws(cx, move |_, window, cx| {
                let buttons = [gpui::PromptButton::ok(ok), gpui::PromptButton::cancel(cancel)];
                window.prompt(level, &title, message.as_deref(), &buttons, cx)
            });
            let plugin = plugin.to_string();
            cx.spawn(async move |cx| {
                let chosen = match rx {
                    Some(rx) => rx.await.ok(),
                    None => None,
                };
                cx.update(|cx| reply(&plugin, call, Ok(json!(chosen == Some(0))), cx));
            })
            .detach();
            return None;
        }
        // -- Workspace --
        "workspace.open" => {
            let rel = arg(args, "path").trim_start_matches('/').to_string();
            let path = match abs(&rel) {
                Ok(p) => p,
                Err(e) => return Some(Err(e)),
            };
            if !path.is_file() {
                if !args.get("create").and_then(Value::as_bool).unwrap_or(false) {
                    return Some(failed(format!("no note {rel}")));
                }
                if let Err(e) = needs_vault(&rel, cx).and_then(|_| create_file(&path, "").map_err(ApiError::Failed)) {
                    return Some(Err(e));
                }
            }
            let line = args.get("line").and_then(Value::as_u64).map(|l| l as usize);
            let select = args.get("select").cloned();
            let mode = args.get("mode").and_then(Value::as_str).map(str::to_string);
            let focus_title = args.get("focusTitle").and_then(Value::as_bool).unwrap_or(false);
            with_ws(cx, move |ws, window, cx| {
                ws.rescan_now(cx);
                ws.set_planner_visible(false, window, cx);
                ws.open_path(&path, window, cx);
                let editor = ws.editor().clone();
                editor.update(cx, |e, cx| {
                    if let Some(mode) = mode {
                        e.set_mode(if mode == "reading" { Mode::Reading } else { Mode::Editing }, window, cx);
                    }
                    if let Some(range) = select.as_ref().and_then(|r| position_range(e, r)) {
                        e.select_external(range, true, cx);
                    } else if let Some(line) = line {
                        e.reveal_line(line, window, cx);
                    }
                    if focus_title {
                        e.focus_title(window, cx);
                    }
                });
            });
            Ok(Value::Null)
        }
        "workspace.back" | "workspace.forward" => {
            let back = method == "workspace.back";
            with_ws(cx, move |ws, window, cx| if back { ws.go_back(&crate::workspace::GoBack, window, cx) } else { ws.go_forward(&crate::workspace::GoForward, window, cx) });
            Ok(Value::Null)
        }
        "workspace.setMode" => {
            let reading = arg(args, "mode") == "reading";
            with_ws(cx, move |ws, window, cx| {
                ws.editor().clone().update(cx, |e, cx| e.set_mode(if reading { Mode::Reading } else { Mode::Editing }, window, cx))
            });
            Ok(Value::Null)
        }
        "workspace.showPlanner" | "planner.show" => {
            let show = args.get("show").and_then(Value::as_bool).unwrap_or(true);
            with_ws(cx, move |ws, window, cx| ws.set_planner_visible(show, window, cx));
            Ok(Value::Null)
        }
        "workspace.setSidebarVisible" => {
            let visible = args.get("visible").and_then(Value::as_bool).unwrap_or(true);
            with_ws(cx, move |ws, _, cx| ws.set_sidebar_visible(visible, cx));
            Ok(Value::Null)
        }
        "workspace.revealInSidebar" => match abs(arg(args, "path")) {
            Ok(path) => {
                with_ws(cx, move |ws, _, cx| {
                    ws.set_sidebar_visible(true, cx);
                    ws.reveal_in_sidebar(&path, cx)
                });
                Ok(Value::Null)
            }
            Err(e) => Err(e),
        },
        "workspace.openVault" => {
            let path = PathBuf::from(arg(args, "path"));
            if !path.is_dir() {
                return Some(failed("not a folder"));
            }
            with_ws(cx, move |ws, window, cx| ws.open_vault(path, None, window, cx));
            Ok(Value::Null)
        }
        // -- Editor --
        "editor.edit" => {
            let base = args.get("base").and_then(Value::as_u64).unwrap_or(u64::MAX);
            let reveal = args.get("reveal").and_then(Value::as_bool).unwrap_or(false);
            let edits = args.get("edits").and_then(Value::as_array).cloned().unwrap_or_default();
            let selection = args.get("selection").filter(|s| !s.is_null()).cloned();
            let applied = with_ws(cx, move |ws, _, cx| {
                ws.editor().clone().update(cx, |e, cx| {
                    if e.path().is_none() || e.version() != base {
                        return false;
                    }
                    let mut converted = Vec::new();
                    for edit in &edits {
                        let from = edit.get("from").and_then(Value::as_u64).and_then(|o| e.byte_offset(o as usize));
                        let to = edit.get("to").and_then(Value::as_u64).and_then(|o| e.byte_offset(o as usize));
                        let (Some(from), Some(to)) = (from, to) else { return false };
                        converted.push((from.min(to)..from.max(to), arg(edit, "text").to_string()));
                    }
                    // The selection is in the coordinates of the new text.
                    let sel_utf16 = selection.as_ref().map(|s| {
                        (s.get("anchor").and_then(Value::as_u64).unwrap_or(0) as usize, s.get("head").and_then(Value::as_u64).unwrap_or(0) as usize)
                    });
                    let ok = e.apply_external_edits(converted, None, reveal, cx);
                    if ok && let Some((a, h)) = sel_utf16 {
                        let (a, h) = (e.byte_offset(a).unwrap_or(0), e.byte_offset(h).unwrap_or(0));
                        e.select_external(Selection::new(a, h), reveal, cx);
                    }
                    ok
                })
            });
            Ok(json!(applied.unwrap_or(false)))
        }
        "editor.select" => {
            let (a, h) = (args.get("anchor").and_then(Value::as_u64).unwrap_or(0), args.get("head").and_then(Value::as_u64).unwrap_or(0));
            let reveal = args.get("reveal").and_then(Value::as_bool).unwrap_or(true);
            with_ws(cx, move |ws, _, cx| {
                ws.editor().clone().update(cx, |e, cx| {
                    let (Some(a), Some(h)) = (e.byte_offset(a as usize), e.byte_offset(h as usize)) else { return };
                    e.select_external(Selection::new(a, h), reveal, cx);
                })
            });
            Ok(Value::Null)
        }
        "editor.scroll" => {
            let offset = args.get("offset").and_then(Value::as_u64).unwrap_or(0) as usize;
            let center = arg(args, "where") != "nearest";
            with_ws(cx, move |ws, _, cx| {
                ws.editor().clone().update(cx, |e, cx| {
                    if let Some(o) = e.byte_offset(offset) {
                        e.scroll_to_offset(o, center, cx);
                    }
                })
            });
            Ok(Value::Null)
        }
        "editor.focus" => {
            with_ws(cx, |ws, window, cx| {
                ws.set_planner_visible(false, window, cx);
                ws.editor().clone().update(cx, |e, cx| e.focus(window, cx));
            });
            Ok(Value::Null)
        }
        "editor.save" => {
            with_ws(cx, |ws, _, cx| ws.editor().clone().update(cx, |e, cx| e.save(cx)));
            Ok(Value::Null)
        }
        // -- Vault --
        "vault.read" => {
            let rel = arg(args, "path").trim_start_matches('/').to_string();
            if let Err(e) = needs_vault(&rel, cx) {
                return Some(Err(e));
            }
            if Some(rel.as_str()) == open_note.as_deref()
                && let Some(text) = with_ws(cx, |ws, _, cx| ws.editor().read(cx).text().to_string())
            {
                return Some(Ok(json!(text)));
            }
            match abs(&rel).and_then(|p| crate::disk::read_note(&p).map_err(|e| ApiError::Failed(format!("{rel}: {e}")))) {
                Ok(file) => Ok(json!(file.text)),
                Err(e) => Err(e),
            }
        }
        "vault.write" => {
            let rel = arg(args, "path").trim_start_matches('/').to_string();
            let expect = args.get("expect").and_then(Value::as_str).map(str::to_string);
            let text = arg(args, "text").to_string();
            match needs_vault(&rel, cx).and_then(|_| abs(&rel)) {
                Ok(path) => write_note(&path, &text, expect.as_deref(), cx).map(|ok| json!(ok)),
                Err(e) => Err(e),
            }
        }
        "metadata.setProperty" | "metadata.removeProperty" => {
            use safire_markdown::properties::{remove_property, set_property};
            let rel = arg(args, "path").trim_start_matches('/').to_string();
            let key = arg(args, "key").to_string();
            let value = args.get("value").cloned().unwrap_or(Value::Null);
            let path = match needs_vault(&rel, cx).and_then(|_| abs(&rel)) {
                Ok(p) => p,
                Err(e) => return Some(Err(e)),
            };
            let mut result = failed("the note kept changing");
            for _ in 0..5 {
                let current = match read_current(&path, cx) {
                    Ok(t) => t,
                    Err(e) => return Some(failed(e)),
                };
                let next = if method == "metadata.setProperty" { set_property(&current, &key, &yaml_value(&value)) } else { remove_property(&current, &key) };
                match write_note(&path, &next, Some(&current), cx) {
                    Ok(true) => {
                        result = Ok(Value::Null);
                        break;
                    }
                    Ok(false) => continue,
                    Err(e) => {
                        result = Err(e);
                        break;
                    }
                }
            }
            result
        }
        "vault.create" => {
            let rel = arg(args, "path").trim_start_matches('/').to_string();
            if !entry_may("vault", cx) {
                return Some(Err(ApiError::Permission("vault".into())));
            }
            let mut path = match abs(&rel) {
                Ok(p) => p,
                Err(e) => return Some(Err(e)),
            };
            if path.exists() {
                if arg(args, "ifExists") != "unique" {
                    return Some(failed(format!("{rel} already exists")));
                }
                path = unique_path(&path);
            }
            match create_file(&path, arg(args, "text")) {
                Ok(()) => {
                    with_ws(cx, |ws, _, cx| ws.rescan_now(cx));
                    vault_changed(cx);
                    Ok(json!(root.as_deref().and_then(|r| rel_of(r, &path))))
                }
                Err(e) => failed(e),
            }
        }
        "vault.createFolder" => {
            if !entry_may("vault", cx) {
                return Some(Err(ApiError::Permission("vault".into())));
            }
            match abs(arg(args, "path")).and_then(|p| std::fs::create_dir_all(&p).map_err(|e| ApiError::Failed(e.to_string()))) {
                Ok(()) => {
                    with_ws(cx, |ws, _, cx| ws.rescan_now(cx));
                    vault_changed(cx);
                    Ok(Value::Null)
                }
                Err(e) => Err(e),
            }
        }
        "vault.rename" => {
            if !entry_may("vault", cx) {
                return Some(Err(ApiError::Permission("vault".into())));
            }
            let (from, to) = match (abs(arg(args, "path")), abs(arg(args, "newPath"))) {
                (Ok(a), Ok(b)) => (a, b),
                (Err(e), _) | (_, Err(e)) => return Some(Err(e)),
            };
            let update_links = args.get("updateLinks").and_then(Value::as_bool).unwrap_or(true);
            match with_ws(cx, move |ws, window, cx| ws.move_path(&from, &to, update_links, window, cx)) {
                Some(Ok(())) => {
                    vault_changed(cx);
                    Ok(Value::Null)
                }
                Some(Err(e)) => failed(e),
                None => failed("no window"),
            }
        }
        "vault.trash" => {
            if !entry_may("vault", cx) {
                return Some(Err(ApiError::Permission("vault".into())));
            }
            match abs(arg(args, "path")) {
                Ok(path) if path.exists() => {
                    with_ws(cx, move |ws, window, cx| ws.trash_path(&path, window, cx));
                    vault_changed(cx);
                    Ok(Value::Null)
                }
                Ok(_) => failed("no such file"),
                Err(e) => Err(e),
            }
        }
        // -- System --
        "system.openUrl" => {
            cx.open_url(arg(args, "url"));
            Ok(Value::Null)
        }
        "system.revealInFinder" => match abs(arg(args, "path")) {
            Ok(p) => {
                cx.reveal_path(&p);
                Ok(Value::Null)
            }
            Err(e) => Err(e),
        },
        "system.readClipboard" => {
            if !entry_may("clipboard", cx) {
                return Some(Err(ApiError::Permission("clipboard".into())));
            }
            Ok(json!(cx.read_from_clipboard().and_then(|c| c.text()).unwrap_or_default()))
        }
        "system.writeClipboard" => {
            if !entry_may("clipboard", cx) {
                return Some(Err(ApiError::Permission("clipboard".into())));
            }
            cx.write_to_clipboard(gpui::ClipboardItem::new_string(arg(args, "text").to_string()));
            Ok(Value::Null)
        }
        other => failed(format!("{other} is not available in this version of Safire")),
    };
    Some(result)
}

fn rel_of(root: &Path, path: &Path) -> Option<String> {
    rel(root, path)
}

/// `{ from: {line, ch}, to: {line, ch} }` in the editor's text → a selection.
fn position_range(e: &crate::editor::Editor, range: &Value) -> Option<Selection> {
    let text = e.text();
    let offset = |pos: &Value| -> Option<usize> {
        let line = pos.get("line")?.as_u64()? as usize;
        let ch = pos.get("ch")?.as_u64()? as usize;
        let start = text.split('\n').take(line).map(|l| l.len() + 1).sum::<usize>().min(text.len());
        let line_text = text[start..].split('\n').next().unwrap_or("");
        let mut units = 0;
        for (i, c) in line_text.char_indices() {
            if units >= ch {
                return Some(start + i);
            }
            units += c.len_utf16();
        }
        Some(start + line_text.len())
    };
    Some(Selection::new(offset(range.get("from")?)?, offset(range.get("to")?)?))
}

/// A property value as YAML, the way Obsidian writes it.
fn yaml_value(v: &Value) -> String {
    match v {
        Value::Null => String::new(),
        Value::Bool(b) => b.to_string(),
        Value::Number(n) => n.to_string(),
        Value::String(s) => {
            let plain = !s.is_empty()
                && !s.contains(": ")
                && !s.contains(" #")
                && !s.starts_with(['[', '{', '"', '\'', '#', '&', '*', '!', '|', '>', '%', '@', '`', '-', '?', ' '])
                && !matches!(s.to_lowercase().as_str(), "true" | "false" | "yes" | "no" | "null" | "~")
                && s.parse::<f64>().is_err();
            if plain { s.clone() } else { serde_json::to_string(s).unwrap_or_default() }
        }
        Value::Array(items) => format!("[{}]", items.iter().map(yaml_value).collect::<Vec<_>>().join(", ")),
        Value::Object(_) => serde_json::to_string(v).unwrap_or_default(),
    }
}

/// `Untitled.md` → `Untitled 2.md` (the first free one).
fn unique_path(path: &Path) -> PathBuf {
    let dir = path.parent().map(Path::to_path_buf).unwrap_or_default();
    let stem = path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
    let ext = path.extension().map(|e| format!(".{}", e.to_string_lossy())).unwrap_or_default();
    (2..).map(|n| dir.join(format!("{stem} {n}{ext}"))).find(|p| !p.exists()).expect("a free name")
}

/// Create a new file (and its folders); fails if it exists.
fn create_file(path: &Path, text: &str) -> Result<(), String> {
    use std::io::Write as _;
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
    }
    let mut f = std::fs::OpenOptions::new().write(true).create_new(true).open(path).map_err(|e| e.to_string())?;
    f.write_all(text.as_bytes()).map_err(|e| e.to_string())
}

/// A note's text as Safire sees it: the editor's for the open note.
fn read_current(path: &Path, cx: &mut App) -> Result<String, String> {
    let open = with_ws(cx, |ws, _, cx| {
        let e = ws.editor().read(cx);
        (e.path().map(|p| p.as_path()) == Some(path)).then(|| e.text().to_string())
    })
    .flatten();
    match open {
        Some(text) => Ok(text),
        None => crate::disk::read_note(path).map(|f| f.text).map_err(|e| e.to_string()),
    }
}

/// Replace a note's text; with `expect`, only if it still reads that. The
/// open note takes the change in the editor (one undo step); others are
/// written atomically, keeping their encoding and line endings.
fn write_note(path: &Path, text: &str, expect: Option<&str>, cx: &mut App) -> Result<bool, ApiError> {
    let path_owned = path.to_path_buf();
    let text_owned = text.to_string();
    let expect_owned = expect.map(str::to_string);
    let in_editor = with_ws(cx, move |ws, _, cx| {
        ws.editor().clone().update(cx, |e, cx| {
            if e.path() != Some(&path_owned) {
                return None;
            }
            if expect_owned.as_deref().is_some_and(|x| x != e.text()) {
                return Some(false);
            }
            Some(e.replace_text_external(&text_owned, cx))
        })
    })
    .flatten();
    let wrote = match in_editor {
        Some(done) => done,
        None => {
            let file = crate::disk::read_note(path).map_err(|e| ApiError::Failed(e.to_string()))?;
            if expect.is_some_and(|x| x != file.text) {
                return Ok(false);
            }
            if file.text != text {
                crate::disk::write_note(path, text, file.format).map_err(|e| ApiError::Failed(e.to_string()))?;
            }
            true
        }
    };
    if wrote {
        let p = path.to_path_buf();
        with_ws(cx, move |ws, _, cx| ws.planner().clone().update(cx, |pl, cx| pl.refresh_file(&p, cx)));
        crate::tasks::poke(cx);
        vault_changed(cx);
    }
    Ok(wrote)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn yaml_values() {
        assert_eq!(yaml_value(&json!(true)), "true");
        assert_eq!(yaml_value(&json!("plain text")), "plain text");
        assert_eq!(yaml_value(&json!("a: b")), "\"a: b\"");
        assert_eq!(yaml_value(&json!("true")), "\"true\"");
        assert_eq!(yaml_value(&json!("2026")), "\"2026\"");
        assert_eq!(yaml_value(&json!(["a", "b c"])), "[a, b c]");
        assert_eq!(yaml_value(&Value::Null), "");
    }

    #[test]
    fn decodes_links() {
        assert_eq!(percent_decode("a%20b+c"), "a b c");
        assert_eq!(percent_decode("%D0%B4"), "д");
        assert_eq!(percent_decode("100%"), "100%");
    }
}
