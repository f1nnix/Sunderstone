//! The plugin thread. Every plugin's JavaScript runs here, each plugin in its
//! own JavaScriptCore context, so a slow or stuck plugin never holds up the
//! app.
//!
//! Safire (the main thread) sends [`ToHost`] messages: plugins to load,
//! replies, events and a [`Mirror`] of its state, which plugins read
//! synchronously. Plugins answer with [`FromHost`] messages: requests that
//! Safire carries out the way a user action would be.
//!
//! The host also answers what it can by itself, off the main thread:
//! listing and watching the vault's files, reading notes' metadata, and the
//! plugin's own data file.

use std::cell::RefCell;
use std::cmp::Reverse;
use std::collections::{BTreeMap, BinaryHeap, HashMap};
use std::ffi::c_void;
use std::io::Write as _;
use std::os::unix::fs::MetadataExt as _;
use std::path::{Component, Path, PathBuf};
use std::sync::Arc;
use std::sync::mpsc::{Receiver, RecvTimeoutError, Sender};
use std::time::{Duration, Instant, UNIX_EPOCH};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

use super::jsc::{self, Ctx, JSContextRef, JSObjectRef, JSValueRef};
use super::meta;

/// How long one run of a plugin's code may take before it is stopped.
const TIME_LIMIT_SECS: f64 = if cfg!(test) { 0.5 } else { 5.0 };

#[derive(Clone, Debug, Default, Serialize, Deserialize, PartialEq)]
pub struct Manifest {
    pub id: String,
    pub name: String,
    #[serde(default)]
    pub version: String,
    #[serde(default)]
    pub description: String,
    #[serde(default)]
    pub author: String,
    #[serde(default, rename = "authorUrl")]
    pub author_url: String,
    #[serde(default)]
    pub main: Option<String>,
    #[serde(default)]
    pub permissions: Vec<String>,
    #[serde(default)]
    pub safire: Option<String>,
}

pub struct LoadSpec {
    pub manifest: Manifest,
    pub code: String,
    /// The plugin's folder in the vault (`.safire/plugins/<id>`): its data,
    /// settings and log.
    pub data_dir: PathBuf,
    pub settings: serde_json::Map<String, Value>,
}

/// What the editor shows, as plugins see it. Offsets are UTF-16.
#[derive(Clone, Default)]
pub struct EditorMirror {
    pub note: Option<Value>,
    pub text: Arc<str>,
    pub version: u64,
    pub anchor: usize,
    pub head: usize,
    pub focused: bool,
    pub dirty: bool,
}

/// Safire's state, copied to the plugin thread whenever it changes.
#[derive(Clone, Default)]
pub struct Mirror {
    pub version: String,
    pub root: Option<PathBuf>,
    /// `{ vault, activeNote, mode, view, sidebarVisible, history }`.
    pub workspace: Value,
    pub editor: EditorMirror,
    pub locale: String,
    pub dark: bool,
    pub commands: Arc<Vec<Value>>,
    /// Shortcut → (command id, its key context).
    pub keymap: Arc<HashMap<String, Vec<(String, String)>>>,
}

pub enum ToHost {
    Load(Box<LoadSpec>),
    Unload { plugin: String },
    Reply { plugin: String, call: u64, result: Result<Value, ApiError> },
    State(Arc<Mirror>),
    /// To every plugin.
    Event { name: String, args: Value },
    Command { plugin: String, id: String, source: &'static str, args: Option<Value> },
    Uri { plugin: String, path: String, params: BTreeMap<String, String> },
    Setting { plugin: String, key: String, value: Value },
    /// Files may have changed (a rescan, a watcher signal, a write).
    VaultChanged,
}

#[derive(Clone, Debug, PartialEq)]
pub enum ApiError {
    Failed(String),
    Permission(String),
}

#[derive(Clone, Debug, PartialEq)]
pub enum Status {
    Running,
    Failed(String),
    Stopped,
}

pub enum FromHost {
    /// `call` 0 wants no reply.
    Request { plugin: String, call: u64, method: String, args: Value },
    Status { plugin: String, status: Status },
}

/// Start the plugin thread.
pub fn spawn(to_main: futures::channel::mpsc::UnboundedSender<FromHost>) -> Sender<ToHost> {
    let (tx, rx) = std::sync::mpsc::channel();
    std::thread::Builder::new()
        .name("safire-plugins".into())
        // JavaScriptCore runs on this thread's stack.
        .stack_size(16 * 1024 * 1024)
        .spawn(move || run(rx, to_main))
        .expect("plugin thread");
    tx
}

// -- State the native functions use ------------------------------------------

struct PluginInfo {
    id: String,
    permissions: Vec<String>,
    data_dir: PathBuf,
    log: Option<std::fs::File>,
}

impl PluginInfo {
    fn may(&self, permission: &str) -> bool {
        self.permissions.iter().any(|p| p == permission)
    }
}

#[derive(Clone)]
pub struct FileEntry {
    pub path: String,
    pub name: String,
    pub stem: String,
    pub folder: String,
    pub ext: String,
    pub size: u64,
    pub modified: u64,
    pub created: u64,
    pub ino: u64,
}

impl FileEntry {
    fn json(&self) -> Value {
        json!({
            "path": self.path, "name": self.name, "stem": self.stem, "folder": self.folder, "ext": self.ext,
            "size": self.size, "modified": self.modified, "created": self.created,
        })
    }
}

pub(crate) struct VaultFiles {
    pub files: Arc<Vec<FileEntry>>,
    pub folders: Arc<Vec<String>>,
    listed: Instant,
}

/// How long a listing of the vault is trusted without news of a change
/// (outside changes reach Safire with a delay).
const LISTING_FRESH: Duration = Duration::from_millis(1000);

impl Shared {
    /// The vault's files, listed again if the last listing may be stale.
    fn listing(&mut self, root: &Path) -> &VaultFiles {
        if self.files.as_ref().is_none_or(|f| f.listed.elapsed() > LISTING_FRESH) {
            self.files = Some(list_vault(root));
        }
        self.files.as_ref().expect("just listed")
    }
}

struct Shared {
    mirror: Arc<Mirror>,
    /// By global context.
    plugins: HashMap<usize, PluginInfo>,
    to_main: futures::channel::mpsc::UnboundedSender<FromHost>,
    timers: BinaryHeap<Reverse<(Instant, u64, usize, u64)>>,
    timer_seq: u64,
    /// The vault's files as last listed (`None`: list again when asked).
    files: Option<VaultFiles>,
    /// Plugins listening for file changes: diff the vault when it changes.
    watchers: Vec<usize>,
    meta: meta::Cache,
    /// The plugin whose code ran past the time limit.
    stopped: Option<usize>,
}

thread_local! {
    static SHARED: RefCell<Option<Shared>> = const { RefCell::new(None) };
}

fn with_shared<R>(f: impl FnOnce(&mut Shared) -> R) -> R {
    SHARED.with(|s| f(s.borrow_mut().as_mut().expect("plugin host state")))
}

// -- Native functions ----------------------------------------------------------

/// The arguments of a native call.
fn args<'a>(argc: usize, argv: *const JSValueRef) -> &'a [JSValueRef] {
    if argc == 0 || argv.is_null() { &[] } else { unsafe { std::slice::from_raw_parts(argv, argc) } }
}

fn throw(ctx: Ctx, exception: *mut JSValueRef, message: &str, permission: Option<&str>) -> JSValueRef {
    let e = ctx.error(message);
    if let (Some(p), Some(o)) = (permission, ctx.object(e)) {
        ctx.set(o, "permission", ctx.string(p));
    }
    if !exception.is_null() {
        unsafe { *exception = e };
    }
    ctx.undefined()
}

unsafe extern "C" fn native_call(
    ctx: JSContextRef,
    _: JSObjectRef,
    _: JSObjectRef,
    argc: usize,
    argv: *const JSValueRef,
    exception: *mut JSValueRef,
) -> JSValueRef {
    let ctx = Ctx(ctx);
    let a = args(argc, argv);
    let method = a.first().map(|v| ctx.to_string(*v)).unwrap_or_default();
    let params: Value = a.get(1).map(|v| ctx.to_string(*v)).and_then(|s| serde_json::from_str(&s).ok()).unwrap_or(Value::Null);
    let global = ctx.global();
    match with_shared(|s| sync_call(s, global, &method, &params)) {
        Ok(Answer::Json(v)) => ctx.json(&v.to_string()),
        Ok(Answer::Text(t)) => ctx.string(&t),
        Err(ApiError::Permission(p)) => throw(ctx, exception, &format!("needs the \"{p}\" permission"), Some(&p)),
        Err(ApiError::Failed(m)) => throw(ctx, exception, &m, None),
    }
}

unsafe extern "C" fn native_send(
    ctx: JSContextRef,
    _: JSObjectRef,
    _: JSObjectRef,
    argc: usize,
    argv: *const JSValueRef,
    _: *mut JSValueRef,
) -> JSValueRef {
    let ctx = Ctx(ctx);
    let a = args(argc, argv);
    let method = a.first().map(|v| ctx.to_string(*v)).unwrap_or_default();
    let params: Value = a.get(1).map(|v| ctx.to_string(*v)).and_then(|s| serde_json::from_str(&s).ok()).unwrap_or(Value::Null);
    let call = a.get(2).map(|v| ctx.to_number(*v)).filter(|n| n.is_finite()).unwrap_or(0.) as u64;
    let global = ctx.global();
    with_shared(|s| {
        if let Some(p) = s.plugins.get(&global) {
            let _ = s.to_main.unbounded_send(FromHost::Request { plugin: p.id.clone(), call, method, args: params });
        }
    });
    ctx.undefined()
}

unsafe extern "C" fn native_log(
    ctx: JSContextRef,
    _: JSObjectRef,
    _: JSObjectRef,
    argc: usize,
    argv: *const JSValueRef,
    _: *mut JSValueRef,
) -> JSValueRef {
    let ctx = Ctx(ctx);
    let a = args(argc, argv);
    let level = a.first().map(|v| ctx.to_string(*v)).unwrap_or_default();
    let text = a.get(1).map(|v| ctx.to_string(*v)).unwrap_or_default();
    let global = ctx.global();
    with_shared(|s| {
        if let Some(p) = s.plugins.get_mut(&global) {
            write_log(p, &level, &text);
        }
    });
    ctx.undefined()
}

unsafe extern "C" fn native_timer(
    ctx: JSContextRef,
    _: JSObjectRef,
    _: JSObjectRef,
    argc: usize,
    argv: *const JSValueRef,
    _: *mut JSValueRef,
) -> JSValueRef {
    let ctx = Ctx(ctx);
    let a = args(argc, argv);
    let id = a.first().map(|v| ctx.to_number(*v)).unwrap_or(0.) as u64;
    let ms = a.get(1).map(|v| ctx.to_number(*v)).filter(|n| n.is_finite()).unwrap_or(0.).clamp(0., 1e9);
    let global = ctx.global();
    with_shared(|s| {
        s.timer_seq += 1;
        let at = Instant::now() + Duration::from_millis(ms as u64);
        s.timers.push(Reverse((at, s.timer_seq, global, id)));
    });
    ctx.undefined()
}

unsafe extern "C" fn time_limit(ctx: JSContextRef, _: *mut c_void) -> bool {
    let global = Ctx(ctx).global();
    with_shared(|s| s.stopped = Some(global));
    true
}

fn write_log(p: &mut PluginInfo, level: &str, text: &str) {
    let stamp = chrono::Local::now().format("%H:%M:%S%.3f");
    let line = format!("{stamp} {level:5} {text}\n");
    if cfg!(debug_assertions) || std::env::var_os("SAFIRE_PLUGIN_LOG").is_some() {
        eprint!("[{}] {line}", p.id);
    }
    if let Some(f) = &mut p.log {
        let _ = f.write_all(line.as_bytes());
    }
}

/// `~/Library/Logs/Safire/Plugins/<id>.log` (a temporary folder for tests
/// and scripted runs, which leave the user's logs alone).
pub fn log_path(id: &str) -> Option<PathBuf> {
    if cfg!(test) || crate::settings::ephemeral() {
        return Some(std::env::temp_dir().join("safire-plugin-logs").join(format!("{id}.log")));
    }
    dirs::home_dir().map(|h| h.join("Library/Logs/Safire/Plugins").join(format!("{id}.log")))
}

// -- Synchronous calls -----------------------------------------------------------

enum Answer {
    Json(Value),
    /// A string handed to JavaScript as is (the editor's text).
    Text(String),
}

fn str_arg<'a>(params: &'a Value, key: &str) -> &'a str {
    params.get(key).and_then(Value::as_str).unwrap_or("")
}

/// A vault path from a plugin, checked to stay inside the vault.
pub fn vault_path(root: &Path, rel: &str) -> Result<PathBuf, ApiError> {
    let rel = rel.trim_start_matches('/');
    let p = Path::new(rel);
    if rel.is_empty() || p.components().any(|c| !matches!(c, Component::Normal(_))) {
        return Err(ApiError::Failed(format!("not a path in the vault: {rel:?}")));
    }
    Ok(root.join(p))
}

fn sync_call(s: &mut Shared, global: usize, method: &str, params: &Value) -> Result<Answer, ApiError> {
    let Some(plugin) = s.plugins.get(&global) else { return Err(ApiError::Failed("unknown plugin".into())) };
    let m = s.mirror.clone();
    let root = m.root.clone();
    let open_note = m.editor.note.as_ref().and_then(|n| n.get("path")).and_then(Value::as_str).map(str::to_string);
    let needs_vault = |path: &str| -> Result<(), ApiError> {
        if Some(path) == open_note.as_deref() || plugin.may("vault") { Ok(()) } else { Err(ApiError::Permission("vault".into())) }
    };
    let json = |v: Value| Ok(Answer::Json(v));
    match method {
        "app.info" => json(json!({ "version": m.version, "locale": m.locale, "dark": m.dark })),
        "workspace.state" => json(m.workspace.clone()),
        "editor.state" => {
            let e = &m.editor;
            json(json!({
                "note": e.note, "version": e.version, "anchor": e.anchor, "head": e.head,
                "focused": e.focused, "dirty": e.dirty,
            }))
        }
        "editor.text" => Ok(Answer::Text(m.editor.text.to_string())),
        "commands.list" => json(Value::Array(m.commands.as_ref().clone())),
        "keymap.hotkeys" => {
            let id = str_arg(params, "id");
            let keys: Vec<&String> = m.keymap.iter().filter(|(_, cmds)| cmds.iter().any(|(c, _)| c == id)).map(|(k, _)| k).collect();
            json(json!(keys))
        }
        "keymap.commandFor" => {
            let keys = super::normalize_keys(str_arg(params, "keys"));
            let when = str_arg(params, "when");
            let context = match when {
                "editor" => "Editor",
                "planner" => "PlannerList",
                _ => "Workspace",
            };
            let found = m.keymap.get(&keys).and_then(|cmds| {
                cmds.iter().rev().find(|(_, ctx)| ctx.is_empty() || ctx == "Workspace" || ctx.contains(context)).map(|(c, _)| c.clone())
            });
            json(json!(found))
        }
        "vault.files" => {
            let Some(root) = &root else { return json(json!([])) };
            let files = s.listing(root).files.clone();
            json(Value::Array(files.iter().map(FileEntry::json).collect()))
        }
        "vault.folders" => {
            let Some(root) = &root else { return json(json!([])) };
            let folders = s.listing(root).folders.clone();
            json(json!(folders.as_ref()))
        }
        "vault.exists" => {
            let Some(root) = &root else { return json(json!(false)) };
            json(json!(vault_path(root, str_arg(params, "path")).map(|p| p.exists()).unwrap_or(false)))
        }
        "vault.stat" => {
            let Some(root) = &root else { return json(Value::Null) };
            let rel = str_arg(params, "path").trim_start_matches('/').to_string();
            let entry = vault_path(root, &rel).ok().and_then(|p| std::fs::metadata(&p).ok().filter(|m| m.is_file())).map(|md| entry_for(&rel, &md));
            json(entry.map(|e| e.json()).unwrap_or(Value::Null))
        }
        "vault.resolveLink" => {
            let Some(root) = &root else { return json(Value::Null) };
            let files = s.listing(root).files.clone();
            json(json!(meta::resolve_link(&files, str_arg(params, "link"), params.get("from").and_then(Value::as_str))))
        }
        "vault.linkTo" => {
            let Some(root) = &root else { return json(Value::Null) };
            let files = s.listing(root).files.clone();
            json(json!(meta::link_to(&files, str_arg(params, "path"))))
        }
        "metadata.properties" | "metadata.headings" | "metadata.links" | "metadata.tags" => {
            let Some(root) = root.clone() else { return json(Value::Null) };
            let path = str_arg(params, "path").trim_start_matches('/').to_string();
            needs_vault(&path)?;
            let text = if Some(path.as_str()) == open_note.as_deref() {
                Some(m.editor.text.to_string())
            } else {
                vault_path(&root, &path).ok().and_then(|p| std::fs::read(p).ok()).map(|b| crate::disk::decode(&b).0)
            };
            let Some(text) = text else {
                return json(if method == "metadata.properties" { Value::Null } else { json!([]) });
            };
            let files = s.listing(&root).files.clone();
            json(match method {
                "metadata.properties" => meta::properties_json(&text),
                "metadata.headings" => meta::headings(&text),
                "metadata.links" => meta::links_json(&files, &text, &path),
                _ => json!(meta::tags(&text)),
            })
        }
        "metadata.backlinks" | "metadata.allTags" => {
            if !plugin.may("vault") {
                return Err(ApiError::Permission("vault".into()));
            }
            let Some(root) = root.clone() else { return json(json!([])) };
            let files = s.listing(&root).files.clone();
            s.meta.refresh(&root, &files);
            json(if method == "metadata.backlinks" {
                json!(s.meta.backlinks(&files, str_arg(params, "path")))
            } else {
                s.meta.all_tags()
            })
        }
        "data.load" => {
            let text = std::fs::read_to_string(plugin.data_dir.join("data.json")).ok();
            json(text.and_then(|t| serde_json::from_str(&t).ok()).unwrap_or(Value::Null))
        }
        "data.save" => {
            let data = params.get("data").cloned().unwrap_or(Value::Null);
            write_atomic(&plugin.data_dir.join("data.json"), &serde_json::to_string_pretty(&data).unwrap_or_default())
                .map_err(|e| ApiError::Failed(format!("couldn't save data: {e}")))?;
            json(Value::Null)
        }
        "plugin.status" => {
            let status = match str_arg(params, "status") {
                "running" => Status::Running,
                _ => Status::Failed(str_arg(params, "message").to_string()),
            };
            let id = plugin.id.clone();
            let _ = s.to_main.unbounded_send(FromHost::Status { plugin: id, status });
            json(Value::Null)
        }
        "events.watchVault" => {
            if !s.watchers.contains(&global) {
                s.watchers.push(global);
            }
            if let Some(root) = &root {
                s.listing(root);
            }
            json(Value::Null)
        }
        other => Err(ApiError::Failed(format!("unknown call {other}"))),
    }
}

pub fn write_atomic(path: &Path, text: &str) -> std::io::Result<()> {
    if let Some(dir) = path.parent() {
        std::fs::create_dir_all(dir)?;
    }
    let tmp = path.with_extension("tmp~");
    std::fs::write(&tmp, text)?;
    std::fs::rename(&tmp, path)
}

// -- The vault's files -----------------------------------------------------------------

fn millis(t: std::io::Result<std::time::SystemTime>) -> u64 {
    t.ok().and_then(|t| t.duration_since(UNIX_EPOCH).ok()).map(|d| d.as_millis() as u64).unwrap_or(0)
}

fn entry_for(rel: &str, md: &std::fs::Metadata) -> FileEntry {
    let name = rel.rsplit('/').next().unwrap_or(rel).to_string();
    let (stem, ext) = match name.rsplit_once('.') {
        Some((stem, ext)) if !stem.is_empty() => (stem.to_string(), ext.to_lowercase()),
        _ => (name.clone(), String::new()),
    };
    FileEntry {
        path: rel.to_string(),
        folder: rel.rsplit_once('/').map(|(f, _)| f.to_string()).unwrap_or_default(),
        name,
        stem,
        ext,
        size: md.len(),
        modified: millis(md.modified()),
        created: millis(md.created()),
        ino: md.ino(),
    }
}

/// Every file and folder of the vault, hidden ones (`.git`, `.safire`) left out.
pub(crate) fn list_vault(root: &Path) -> VaultFiles {
    fn walk(dir: &Path, prefix: &str, files: &mut Vec<FileEntry>, folders: &mut Vec<String>) {
        let Ok(read) = std::fs::read_dir(dir) else { return };
        for entry in read.flatten() {
            let name = entry.file_name().to_string_lossy().to_string();
            if name.starts_with('.') || name == "node_modules" {
                continue;
            }
            let rel = if prefix.is_empty() { name.clone() } else { format!("{prefix}/{name}") };
            let Ok(ft) = entry.file_type() else { continue };
            let md = if ft.is_symlink() { std::fs::metadata(entry.path()) } else { entry.metadata() };
            let Ok(md) = md else { continue };
            if md.is_dir() {
                if !ft.is_symlink() {
                    folders.push(rel.clone());
                    walk(&entry.path(), &rel, files, folders);
                }
            } else if md.is_file() {
                files.push(entry_for(&rel, &md));
            }
        }
    }
    let (mut files, mut folders) = (Vec::new(), Vec::new());
    walk(root, "", &mut files, &mut folders);
    files.sort_by(|a, b| a.path.cmp(&b.path));
    folders.sort();
    VaultFiles { files: Arc::new(files), folders: Arc::new(folders), listed: Instant::now() }
}

/// What changed between two listings: events for plugins.
fn diff(old: &[FileEntry], new: &[FileEntry]) -> Vec<(String, Value)> {
    let old_by: HashMap<&str, &FileEntry> = old.iter().map(|f| (f.path.as_str(), f)).collect();
    let new_by: HashMap<&str, &FileEntry> = new.iter().map(|f| (f.path.as_str(), f)).collect();
    let mut events = Vec::new();
    let gone: Vec<&FileEntry> = old.iter().filter(|f| !new_by.contains_key(f.path.as_str())).collect();
    let mut renamed_from: HashMap<&str, &str> = HashMap::new();
    for f in new.iter().filter(|f| !old_by.contains_key(f.path.as_str())) {
        if let Some(o) = gone.iter().find(|o| o.ino == f.ino && o.ino != 0) {
            renamed_from.insert(f.path.as_str(), o.path.as_str());
            events.push(("vault:rename".to_string(), json!([f.json(), o.path])));
        } else {
            events.push(("vault:create".to_string(), json!([f.json()])));
        }
        if f.ext == "md" {
            events.push(("metadata:change".to_string(), json!([f.path])));
        }
    }
    for o in &gone {
        if !renamed_from.values().any(|p| *p == o.path) {
            events.push(("vault:delete".to_string(), json!([o.json()])));
        }
    }
    for f in new {
        if let Some(o) = old_by.get(f.path.as_str())
            && (o.modified != f.modified || o.size != f.size)
        {
            events.push(("vault:modify".to_string(), json!([f.json()])));
            if f.ext == "md" {
                events.push(("metadata:change".to_string(), json!([f.path])));
            }
        }
    }
    events
}

// -- The loop ------------------------------------------------------------------

struct Loaded {
    id: String,
    global: usize,
    context: jsc::Context,
    /// The prelude's `{ receive, start, unhandled }`.
    api: JSObjectRef,
    receive: JSObjectRef,
}

struct Host {
    loaded: Vec<Loaded>,
    /// When to list the vault again (changes come in bursts).
    vault_due: Option<Instant>,
}

fn run(rx: Receiver<ToHost>, to_main: futures::channel::mpsc::UnboundedSender<FromHost>) {
    SHARED.with(|s| {
        *s.borrow_mut() = Some(Shared {
            mirror: Arc::new(Mirror::default()),
            plugins: HashMap::new(),
            to_main,
            timers: BinaryHeap::new(),
            timer_seq: 0,
            files: None,
            watchers: Vec::new(),
            meta: meta::Cache::default(),
            stopped: None,
        })
    });
    let mut host = Host { loaded: Vec::new(), vault_due: None };
    loop {
        let next_timer = with_shared(|s| s.timers.peek().map(|Reverse((at, ..))| *at));
        let next = [next_timer, host.vault_due].into_iter().flatten().min();
        let msg = match next {
            Some(at) => match rx.recv_timeout(at.saturating_duration_since(Instant::now())) {
                Ok(m) => Some(m),
                Err(RecvTimeoutError::Timeout) => None,
                Err(RecvTimeoutError::Disconnected) => break,
            },
            None => match rx.recv() {
                Ok(m) => Some(m),
                Err(_) => break,
            },
        };
        if let Some(msg) = msg {
            host.handle(msg);
        }
        host.fire_timers();
        if host.vault_due.is_some_and(|at| at <= Instant::now()) {
            host.vault_due = None;
            host.relist_vault();
        }
    }
    for l in std::mem::take(&mut host.loaded) {
        host.unload_loaded(l, Status::Stopped);
    }
}

impl Host {
    fn handle(&mut self, msg: ToHost) {
        match msg {
            ToHost::Load(spec) => self.load(*spec),
            ToHost::Unload { plugin } => {
                if let Some(ix) = self.loaded.iter().position(|l| l.id == plugin) {
                    let l = self.loaded.remove(ix);
                    self.unload_loaded(l, Status::Stopped);
                }
            }
            ToHost::Reply { plugin, call, result } => {
                let payload = match result {
                    Ok(value) => json!({ "id": call, "ok": true, "value": value }),
                    Err(ApiError::Permission(p)) => json!({ "id": call, "ok": false, "error": format!("needs the \"{p}\" permission"), "permission": p }),
                    Err(ApiError::Failed(e)) => json!({ "id": call, "ok": false, "error": e }),
                };
                self.deliver(&plugin, "reply", &payload);
            }
            ToHost::State(mirror) => {
                let root_changed = with_shared(|s| {
                    let changed = s.mirror.root != mirror.root;
                    s.mirror = mirror;
                    if changed {
                        s.files = None;
                        s.meta = meta::Cache::default();
                    }
                    changed
                });
                if root_changed {
                    self.vault_due = None;
                }
            }
            ToHost::Event { name, args } => {
                let payload = json!({ "name": name, "args": args });
                for id in self.loaded.iter().map(|l| l.id.clone()).collect::<Vec<_>>() {
                    self.deliver(&id, "event", &payload);
                }
            }
            ToHost::Command { plugin, id, source, args } => {
                let short = id.strip_prefix(&format!("{plugin}.")).unwrap_or(&id).to_string();
                self.deliver(&plugin, "command", &json!({ "id": short, "source": source, "args": args }));
            }
            ToHost::Uri { plugin, path, params } => self.deliver(&plugin, "uri", &json!({ "path": path, "params": params })),
            ToHost::Setting { plugin, key, value } => self.deliver(&plugin, "setting", &json!({ "key": key, "value": value })),
            ToHost::VaultChanged => {
                let watched = with_shared(|s| {
                    if s.watchers.is_empty() {
                        s.files = None;
                        false
                    } else {
                        true
                    }
                });
                if watched && self.vault_due.is_none() {
                    self.vault_due = Some(Instant::now() + Duration::from_millis(250));
                }
            }
        }
    }

    /// List the vault again and tell watching plugins what changed.
    fn relist_vault(&mut self) {
        let Some(root) = with_shared(|s| s.mirror.root.clone()) else { return };
        let new = list_vault(&root);
        let (old, watchers) = with_shared(|s| {
            let old = s.files.replace(VaultFiles { files: new.files.clone(), folders: new.folders.clone(), listed: new.listed });
            (old, s.watchers.clone())
        });
        let Some(old) = old else { return };
        let events = diff(&old.files, &new.files);
        for (name, args) in events {
            let payload = json!({ "name": name, "args": args });
            for l in self.loaded.iter().filter(|l| watchers.contains(&l.global)).map(|l| l.id.clone()).collect::<Vec<_>>() {
                self.deliver(&l, "event", &payload);
            }
        }
    }

    fn load(&mut self, spec: LoadSpec) {
        let id = spec.manifest.id.clone();
        if let Some(ix) = self.loaded.iter().position(|l| l.id == id) {
            let l = self.loaded.remove(ix);
            self.unload_loaded(l, Status::Stopped);
        }
        let context = jsc::Context::new(&format!("Safire plugin: {}", spec.manifest.name), TIME_LIMIT_SECS, time_limit);
        let ctx = context.ctx();
        let global = ctx.global();
        let log = log_path(&id).and_then(|p| {
            std::fs::create_dir_all(p.parent()?).ok()?;
            std::fs::File::create(p).ok()
        });
        with_shared(|s| {
            s.plugins.insert(
                global,
                PluginInfo { id: id.clone(), permissions: spec.manifest.permissions.clone(), data_dir: spec.data_dir.clone(), log },
            )
        });
        let fail = |host: &mut Host, message: String| {
            with_shared(|s| {
                if let Some(p) = s.plugins.get_mut(&global) {
                    write_log(p, "error", &message);
                }
                s.plugins.remove(&global);
                let _ = s.to_main.unbounded_send(FromHost::Status { plugin: id.clone(), status: Status::Failed(first_line(&message)) });
            });
            let _ = host;
        };
        // The natives, then the prelude.
        let native = ctx.new_object();
        ctx.set(native, "call", ctx.function("call", native_call) as JSValueRef);
        ctx.set(native, "send", ctx.function("send", native_send) as JSValueRef);
        ctx.set(native, "log", ctx.function("log", native_log) as JSValueRef);
        ctx.set(native, "timer", ctx.function("timer", native_timer) as JSValueRef);
        let api = context
            .eval(include_str!("prelude.js"), "safire://prelude.js")
            .and_then(|f| ctx.object(f).ok_or_else(|| "prelude".to_string()))
            .and_then(|f| ctx.call(f, &[native as JSValueRef]))
            .and_then(|o| ctx.object(o).ok_or_else(|| "prelude".to_string()));
        let api = match api {
            Ok(api) => api,
            Err(e) => return fail(self, format!("Safire's plugin runtime failed to start: {e}")),
        };
        ctx.protect(api as JSValueRef);
        let receive = ctx.object(ctx.get(api, "receive"));
        let start = ctx.object(ctx.get(api, "start"));
        let (Some(receive), Some(start)) = (receive, start) else { return fail(self, "Safire's plugin runtime is broken".into()) };
        if let Some(unhandled) = ctx.object(ctx.get(api, "unhandled")) {
            context.on_unhandled_rejection(unhandled);
        }
        let main = spec.manifest.main.clone().unwrap_or_else(|| "main.js".into());
        let source = format!("(function (module, exports, require) {{\n{}\n}})", spec.code);
        let factory = match context.eval(&source, &format!("safire-plugin://{id}/{main}")) {
            Ok(f) => f,
            Err(e) => {
                ctx.unprotect(api as JSValueRef);
                return fail(self, format!("main.js: {e}"));
            }
        };
        let manifest = serde_json::to_string(&spec.manifest).unwrap_or_default();
        let settings = serde_json::to_string(&spec.settings).unwrap_or_else(|_| "{}".into());
        self.loaded.push(Loaded { id: id.clone(), global, context, api, receive });
        let started = {
            let l = self.loaded.last().expect("just pushed");
            let ctx = l.context.ctx();
            ctx.call(start, &[factory, ctx.string(&manifest), ctx.string(&settings)])
        };
        if let Err(e) = started {
            self.log(&id, "error", &e);
        }
        self.check_stopped();
    }

    fn unload_loaded(&mut self, l: Loaded, status: Status) {
        let ctx = l.context.ctx();
        let _ = ctx.call(l.receive, &[ctx.string("unload"), ctx.json("{}")]);
        self.check_stopped();
        ctx.unprotect(l.api as JSValueRef);
        with_shared(|s| {
            s.plugins.remove(&l.global);
            s.watchers.retain(|g| *g != l.global);
            s.timers.retain(|Reverse((_, _, g, _))| *g != l.global);
            if s.stopped == Some(l.global) {
                s.stopped = None;
            }
            let _ = s.to_main.unbounded_send(FromHost::Status { plugin: l.id.clone(), status });
        });
        l.context.collect_garbage();
        drop(l.context);
    }

    fn log(&self, id: &str, level: &str, text: &str) {
        with_shared(|s| {
            if let Some(p) = s.plugins.values_mut().find(|p| p.id == id) {
                write_log(p, level, text);
            }
        });
    }

    /// Call the plugin's `receive(kind, payload)`.
    fn deliver(&mut self, plugin: &str, kind: &str, payload: &Value) {
        let Some(l) = self.loaded.iter().find(|l| l.id == plugin) else { return };
        let ctx = l.context.ctx();
        let r = ctx.call(l.receive, &[ctx.string(kind), ctx.json(&payload.to_string())]);
        if let Err(e) = r {
            let id = l.id.clone();
            self.log(&id, "error", &e);
        }
        self.check_stopped();
    }

    /// A plugin ran past the time limit: it is stopped and turned off.
    fn check_stopped(&mut self) {
        let Some(global) = with_shared(|s| s.stopped.take()) else { return };
        let Some(ix) = self.loaded.iter().position(|l| l.global == global) else { return };
        let l = self.loaded.remove(ix);
        let message = format!("stopped: its code ran for more than {TIME_LIMIT_SECS} seconds");
        self.log(&l.id.clone(), "error", &message);
        // No `onunload`: its code can't be trusted to return.
        let ctx = l.context.ctx();
        ctx.unprotect(l.api as JSValueRef);
        with_shared(|s| {
            s.plugins.remove(&l.global);
            s.watchers.retain(|g| *g != l.global);
            s.timers.retain(|Reverse((_, _, g, _))| *g != l.global);
            let _ = s.to_main.unbounded_send(FromHost::Status { plugin: l.id.clone(), status: Status::Failed(message) });
        });
    }

    fn fire_timers(&mut self) {
        loop {
            let due = with_shared(|s| match s.timers.peek() {
                Some(Reverse((at, ..))) if *at <= Instant::now() => s.timers.pop().map(|Reverse((_, _, g, id))| (g, id)),
                _ => None,
            });
            let Some((global, id)) = due else { break };
            let Some(plugin) = self.loaded.iter().find(|l| l.global == global).map(|l| l.id.clone()) else { continue };
            self.deliver(&plugin, "timer", &json!({ "id": id }));
        }
    }
}

fn first_line(s: &str) -> String {
    s.lines().next().unwrap_or("").to_string()
}

#[cfg(test)]
mod tests {
    use super::*;
    use futures::StreamExt as _;

    fn host() -> (Sender<ToHost>, futures::channel::mpsc::UnboundedReceiver<FromHost>) {
        let (tx, rx) = futures::channel::mpsc::unbounded();
        (spawn(tx), rx)
    }

    fn next(rx: &mut futures::channel::mpsc::UnboundedReceiver<FromHost>) -> FromHost {
        futures::executor::block_on(async {
            let timeout = futures::FutureExt::fuse(futures_timer(Duration::from_secs(5)));
            futures::pin_mut!(timeout);
            futures::select! {
                m = rx.next() => m.expect("host closed"),
                _ = timeout => panic!("no message from the plugin host"),
            }
        })
    }

    async fn futures_timer(d: Duration) {
        let (tx, rx) = futures::channel::oneshot::channel::<()>();
        std::thread::spawn(move || {
            std::thread::sleep(d);
            let _ = tx.send(());
        });
        let _ = rx.await;
    }

    fn spec(id: &str, code: &str, dir: &Path) -> Box<LoadSpec> {
        Box::new(LoadSpec {
            manifest: Manifest { id: id.into(), name: id.into(), version: "1".into(), ..Default::default() },
            code: code.into(),
            data_dir: dir.to_path_buf(),
            settings: Default::default(),
        })
    }

    #[test]
    fn loads_a_plugin_and_runs_its_command() {
        let dir = std::env::temp_dir().join(format!("safire-host-test-{}", std::process::id()));
        let (tx, mut rx) = host();
        let code = r#"
            const { Plugin } = require("safire");
            module.exports = class extends Plugin {
              onload() {
                this.addCommand({ id: "hello", name: "Hello", hotkeys: ["cmd-shift-enter"], run: (ctx) => {
                  this.app.ui.notice("hi from " + ctx.source + " " + this.app.date.addDays("2026-11-13", 1));
                  setTimeout(() => this.app.ui.notice("later"), 10);
                }});
              }
            };"#;
        tx.send(ToHost::Load(spec("test", code, &dir))).unwrap();
        let FromHost::Request { method, args, .. } = next(&mut rx) else { panic!("expected a request") };
        assert_eq!(method, "commands.register");
        assert_eq!(args["id"], "test.hello");
        assert_eq!(args["hotkeys"][0], "cmd-shift-enter");
        let FromHost::Status { status, .. } = next(&mut rx) else { panic!("expected a status") };
        assert_eq!(status, Status::Running);
        tx.send(ToHost::Command { plugin: "test".into(), id: "test.hello".into(), source: "palette", args: None }).unwrap();
        let FromHost::Request { method, args, .. } = next(&mut rx) else { panic!() };
        assert_eq!((method.as_str(), args["message"].as_str()), ("ui.notice", Some("hi from palette 2026-11-14")));
        let FromHost::Request { args, .. } = next(&mut rx) else { panic!() };
        assert_eq!(args["message"], "later");
        tx.send(ToHost::Unload { plugin: "test".into() }).unwrap();
        assert!(matches!(next(&mut rx), FromHost::Status { status: Status::Stopped, .. }));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn async_calls_get_their_replies_and_errors_are_reported() {
        let dir = std::env::temp_dir().join(format!("safire-host-test2-{}", std::process::id()));
        let (tx, mut rx) = host();
        let code = r#"
            const { Plugin, PermissionError } = require("safire");
            module.exports = class extends Plugin {
              async onload() {
                const text = await this.app.vault.read("a.md");
                this.app.ui.notice("read " + text);
                try { await this.app.vault.read("b.md"); } catch (e) { this.app.ui.notice("denied " + (e instanceof PermissionError)); }
                await this.saveData({ n: 1 });
                this.app.ui.notice("data " + JSON.stringify(await this.loadData()));
                throw new Error("boom");
              }
            };"#;
        tx.send(ToHost::Load(spec("t2", code, &dir))).unwrap();
        let FromHost::Request { call, method, .. } = next(&mut rx) else { panic!() };
        assert_eq!(method, "vault.read");
        tx.send(ToHost::Reply { plugin: "t2".into(), call, result: Ok(json!("hello")) }).unwrap();
        let FromHost::Request { args, .. } = next(&mut rx) else { panic!() };
        assert_eq!(args["message"], "read hello");
        let FromHost::Request { call, .. } = next(&mut rx) else { panic!() };
        tx.send(ToHost::Reply { plugin: "t2".into(), call, result: Err(ApiError::Permission("vault".into())) }).unwrap();
        let FromHost::Request { args, .. } = next(&mut rx) else { panic!() };
        assert_eq!(args["message"], "denied true");
        let FromHost::Request { args, .. } = next(&mut rx) else { panic!() };
        assert_eq!(args["message"], "data {\"n\":1}");
        let FromHost::Status { status, .. } = next(&mut rx) else { panic!() };
        assert_eq!(status, Status::Failed("boom".into()));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn a_stuck_plugin_is_stopped() {
        let dir = std::env::temp_dir().join(format!("safire-host-test3-{}", std::process::id()));
        let (tx, mut rx) = host();
        let code = r#"
            const { Plugin } = require("safire");
            module.exports = class extends Plugin {
              onload() { this.addCommand({ id: "spin", name: "Spin", run: () => { while (true) {} } }); }
            };"#;
        tx.send(ToHost::Load(spec("t3", code, &dir))).unwrap();
        assert!(matches!(next(&mut rx), FromHost::Request { .. }));
        assert!(matches!(next(&mut rx), FromHost::Status { status: Status::Running, .. }));
        tx.send(ToHost::Command { plugin: "t3".into(), id: "t3.spin".into(), source: "hotkey", args: None }).unwrap();
        let FromHost::Status { status, .. } = next(&mut rx) else { panic!() };
        assert!(matches!(status, Status::Failed(m) if m.contains("seconds")));
        let _ = std::fs::remove_dir_all(dir);
    }

    #[test]
    fn dates_format_and_parse() {
        let dir = std::env::temp_dir().join(format!("safire-host-test4-{}", std::process::id()));
        let (tx, mut rx) = host();
        tx.send(ToHost::State(Arc::new(Mirror { locale: "ru-RU".into(), ..Default::default() }))).unwrap();
        let code = r#"
            const { Plugin } = require("safire");
            module.exports = class extends Plugin {
              onload() {
                const d = this.app.date;
                this.app.ui.notice([
                  d.format("2026-11-13", "YYYY-MM-DD"),
                  d.format("2026-11-13", "dddd, D MMMM YYYY"),
                  d.format("2026-11-13", "MMMM", { locale: "en-US" }),
                  d.format("2026-03-01", "YYYY/MM/[Week] WW"),
                  d.parse("2026-11-13", "YYYY-MM-DD"),
                  d.parse("2026/11/2026-11-13", "YYYY/MM/YYYY-MM-DD"),
                  d.parse("13 ноября 2026", "D MMMM YYYY"),
                  d.parse("2026-02-30", "YYYY-MM-DD"),
                  d.parse("notes", "YYYY-MM-DD"),
                  d.weekday("2026-11-13"),
                ].join(" | "));
              }
            };"#;
        tx.send(ToHost::Load(spec("t4", code, &dir))).unwrap();
        let FromHost::Request { args, .. } = next(&mut rx) else { panic!() };
        assert_eq!(
            args["message"],
            "2026-11-13 | пятница, 13 ноября 2026 | November | 2026/03/Week 09 | 2026-11-13 | 2026-11-13 | 2026-11-13 |  |  | 5"
        );
        let _ = std::fs::remove_dir_all(dir);
    }
}
