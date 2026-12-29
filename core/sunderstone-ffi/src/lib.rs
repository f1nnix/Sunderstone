//! Sunderstone's foreign-function layer for the Swift shells (macOS, iOS).
//!
//! A presentation layer, not a second core: it mirrors the core's inputs
//! ([`input::Input`] → `sunderstone_app::Event`) and turns its view model into
//! small records ([`snapshot::Snapshot`]). Every decision stays in
//! `sunderstone-app`.
//!
//! The shell starts a [`Core`] with its [`host::Host`], sends inputs with
//! [`Core::send`] (never blocks), and when the host hears `changed()` takes
//! a [`Core::snapshot`]. The snapshot is small whatever the vault holds;
//! big data (a note's text and edits, the sidebar's tree and rows, the
//! switcher's rows, commands, keys, settings, notices, panes and their
//! documents) comes from fetches
//! on `Core`, called again only when its version in the snapshot moves.
//! Fetches read the view the last snapshot was built from, so they always
//! agree with the snapshot the shell holds.
//!
//! A shell may bring its own file system and vault watcher ([`files`]:
//! iOS, where vaults are security-scoped, coordinated folders), and say
//! what it can't do (`StartOptions.agents`, `missing_commands`,
//! `restore_vault`); the Mac's are the defaults.
//!
//! Besides the core, synchronous helpers the editors call on every
//! keystroke: [`packed`] (the Markdown model), [`editor`] (code
//! highlighting, TeX), [`keys`] (shortcut spelling), and the link queries
//! on `Core` ([`links`]: link styling, `[[` completion).
//!
//! Swift: module `SunderstoneRust` over the C module `SunderstoneRustFFI`
//! (`uniffi.toml`), built by `core/build-apple.sh`.

uniffi::setup_scaffolding!();

pub mod editor;
pub mod files;
pub mod host;
pub mod input;
pub mod keys;
pub mod links;
pub mod lists;
pub mod locks;
pub mod packed;
pub mod snapshot;
mod versions;

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use sunderstone_app::ViewModel;
use sunderstone_runtime::{BridgeConfig, Config, Runtime, Ui};
use parking_lot::Mutex;

use crate::files::{FileSystem, FolderWatcher, ForeignFiles, ForeignWatcher};
use crate::host::{Host, HostUi, Notifier};
use crate::input::{Focus, Input};
use crate::keys::KeyBindingItem;
use crate::snapshot::{
    AgentContext, AgentRun, CaptureResult, CommandItem, FolderScript, NoteEdit, NoticeItem, PaneDocument, PaneItem, SettingsSnapshot, SidebarRow,
    Snapshot, SwitcherRow, Trackers, TreeNode,
};

/// Where the core keeps settings.json, state.json and keymap.json.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum SupportLocation {
    /// This user's support folder (`~/Library/Application Support/Sunderstone`),
    /// adopting the folder of the app's previous name on the first launch.
    Standard,
    /// A fresh temporary folder, removed at shutdown: scripted and test
    /// runs start from the defaults and save nothing over the user's.
    Ephemeral,
    /// This folder, as it is.
    At { path: String },
}

/// What the agents' bridge is doing (`Core::bridge_activity`).
#[derive(uniffi::Record, Clone, Copy, Debug, Default, PartialEq, Eq)]
pub struct BridgeActivity {
    /// Connections open now: an `sunderstone` command or MCP call under way.
    pub connections: u64,
    /// Requests since the start; a change says one came.
    pub requests: u64,
}

#[derive(uniffi::Record, Clone)]
pub struct StartOptions {
    pub support: SupportLocation,
    /// A vault to open instead of the settings' one (the command line,
    /// `--script` runs).
    pub vault: Option<String>,
    /// With `vault`: the note to show (vault-relative or absolute).
    pub note: Option<String>,
    /// Listen for agents (`sunderstone mcp`, the `sunderstone` command line) on the
    /// support folder's `sunderstone.sock` (macOS only); agent runs then get
    /// Sunderstone's MCP server (`--mcp-config`).
    #[uniffi(default = true)]
    pub bridge: bool,
    /// The `sunderstone` program agents start as their MCP server; `None`: the
    /// one in the app's bundle (`Contents/Helpers/sunderstone`), if it is there.
    #[uniffi(default = None)]
    pub helper: Option<String>,
    /// The shell asks the user when an agent wants to run a tool that
    /// isn't a file edit: it shows `Snapshot.approval` (Allow / Deny) and
    /// answers with `Input::Approve`. Without it, those calls are denied at
    /// once (as before the bridge).
    #[uniffi(default = false)]
    pub approvals: bool,
    /// The shell does what the agents' bridge asks of it and says so with
    /// `Input::ShellAnswered`: it acknowledges every `Snapshot.run_request`
    /// it ran (`app.run` waits for that), and does `Snapshot.shell_request`
    /// (the editors' text handed over, an editor's selection read or
    /// changed, the inspector shown). Without it `app.run` of the shell's
    /// commands, `editor.*` and `inspector.*` fail at once.
    #[uniffi(default = false)]
    pub shell_requests: bool,
    /// Carries out the core's file operations (`None`: the local disk, as
    /// on the Mac). iOS: coordinated reads and writes in security-scoped
    /// folders, downloads of what is only in the cloud, the vault's
    /// `.trash` ([`files`]).
    #[uniffi(default = None)]
    pub file_system: Option<Arc<dyn FileSystem>>,
    /// Watches the vault (`None`: the runtime's own watcher, FSEvents on
    /// the Mac). iOS: a file presenter ([`files::FolderWatcher`]).
    #[uniffi(default = None)]
    pub watcher: Option<Arc<dyn FolderWatcher>>,
    /// Agent runs can start here (child processes). iOS: false — Ask
    /// Agent… and the skills aren't offered, and an `sunderstone://agent` link
    /// says agents run on the Mac.
    #[uniffi(default = true)]
    pub agents: bool,
    /// Commands the shell has no way to carry out (the Mac's window and
    /// app actions on iOS): never enabled, so neither in the palette nor
    /// run. By id; an id ending in `.` stands for every id it starts.
    #[uniffi(default = [])]
    pub missing_commands: Vec<String>,
    /// Open the settings' vault at launch (the Mac). A shell that opens
    /// vaults itself (iOS: security-scoped folders only it can reach) says
    /// false, and sends `Input::OpenVault`.
    #[uniffi(default = true)]
    pub restore_vault: bool,
    /// What New Note and New Folder call what they make, in the user's
    /// language.
    #[uniffi(default = "Untitled")]
    pub new_note: String,
    #[uniffi(default = "Untitled folder")]
    pub new_folder: String,
}

impl Default for StartOptions {
    fn default() -> StartOptions {
        StartOptions {
            support: SupportLocation::Standard,
            vault: None,
            note: None,
            bridge: true,
            helper: None,
            approvals: false,
            shell_requests: false,
            file_system: None,
            watcher: None,
            agents: true,
            missing_commands: Vec::new(),
            restore_vault: true,
            new_note: "Untitled".into(),
            new_folder: "Untitled folder".into(),
        }
    }
}

impl std::fmt::Debug for StartOptions {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("StartOptions")
            .field("support", &self.support)
            .field("vault", &self.vault)
            .field("note", &self.note)
            .field("bridge", &self.bridge)
            .field("helper", &self.helper)
            .field("approvals", &self.approvals)
            .field("shell_requests", &self.shell_requests)
            .field("file_system", &self.file_system.is_some())
            .field("watcher", &self.watcher.is_some())
            .field("agents", &self.agents)
            .field("missing_commands", &self.missing_commands)
            .field("restore_vault", &self.restore_vault)
            .finish()
    }
}

impl StartOptions {
    /// What the shell can do, for the core.
    fn shell_info(&self) -> sunderstone_app::ShellInfo {
        sunderstone_app::ShellInfo { agents: self.agents, missing: self.missing_commands.clone(), restore_vault: self.restore_vault, new_note: self.new_note.clone(), new_folder: self.new_folder.clone() }
    }
}

/// The running core and its runtime.
#[derive(uniffi::Object)]
pub struct Core {
    runtime: Runtime,
    /// Shared with the host adapter: a `changed()` is out, no snapshot yet.
    pending: Arc<AtomicBool>,
    state: Mutex<State>,
    /// Shared with the host adapter: where notifications go.
    notifier: Arc<Mutex<Option<Arc<dyn Notifier>>>>,
}

struct State {
    /// The view the last snapshot was built from: what fetches read, so
    /// they agree with the snapshot the shell holds. Kept until the next
    /// snapshot is built, so the version keys' addresses stay live.
    view: Arc<ViewModel>,
    trackers: Trackers,
}

impl Core {
    /// A core on a runtime made elsewhere (tests).
    pub fn with_runtime(runtime: Runtime, pending: Arc<AtomicBool>) -> Arc<Core> {
        Core::with_parts(runtime, pending, Arc::default())
    }

    fn with_parts(runtime: Runtime, pending: Arc<AtomicBool>, notifier: Arc<Mutex<Option<Arc<dyn Notifier>>>>) -> Arc<Core> {
        let view = Arc::new(runtime.view());
        Arc::new(Core { runtime, pending, state: Mutex::new(State { view, trackers: Trackers::default() }), notifier })
    }

    fn view(&self) -> Arc<ViewModel> {
        self.state.lock().view.clone()
    }

    fn config(options: &StartOptions) -> Config {
        let mut config = match &options.support {
            SupportLocation::Standard => Config::standard(),
            SupportLocation::Ephemeral => Config::ephemeral(),
            SupportLocation::At { path } => Config::at(PathBuf::from(path)),
        };
        if let Some(files) = &options.file_system {
            config = config.with_file_system(Arc::new(ForeignFiles(files.clone())));
        }
        if let Some(watcher) = &options.watcher {
            config = config.with_watcher(Arc::new(ForeignWatcher(watcher.clone())));
        }
        if !(options.bridge && cfg!(target_os = "macos")) {
            return config;
        }
        let helper = match &options.helper {
            Some(path) => Some(PathBuf::from(path)),
            None => sunderstone_runtime::bridge::bundled_helper(),
        };
        config.with_bridge(BridgeConfig { helper, approvals: options.approvals, shell: options.shell_requests })
    }
}

#[uniffi::export]
impl Core {
    /// Starts the core and its runtime (which sends `Start`), then opens
    /// `options.vault` if given. Returns at once. Take a `snapshot()` as
    /// soon as it returns: the first `changed()` may come before it does,
    /// and the next one only after a snapshot.
    #[uniffi::constructor]
    pub fn start(host: Arc<dyn Host>, options: StartOptions) -> Arc<Core> {
        let _ = env_logger::Builder::from_env(env_logger::Env::default().default_filter_or("info")).try_init();
        let pending = Arc::new(AtomicBool::new(false));
        let notifier: Arc<Mutex<Option<Arc<dyn Notifier>>>> = Arc::default();
        let ui: Arc<dyn Ui> = Arc::new(HostUi { host, pending: pending.clone(), notifier: notifier.clone() });
        let runtime = Runtime::start(Core::config(&options), ui);
        let shell = options.shell_info();
        if shell != sunderstone_app::ShellInfo::default() {
            // Right after `Start`, before the settings are read.
            runtime.dispatch(sunderstone_app::Event::Configure(shell));
        }
        if let Some(path) = options.vault {
            runtime.dispatch(sunderstone_app::Event::OpenVault { path, note: options.note });
        }
        Core::with_parts(runtime, pending, notifier)
    }

    /// Where system notifications go from now on (an agent's `app.notify`);
    /// until it is set they show only as notices.
    pub fn set_notifier(&self, notifier: Arc<dyn Notifier>) {
        *self.notifier.lock() = Some(notifier);
    }

    /// Queues an input for the core; returns at once.
    pub fn send(&self, input: Input) {
        self.runtime.dispatch(input.into());
    }

    /// What the shell shows now. Also what later fetches read.
    pub fn snapshot(&self) -> Snapshot {
        // Before reading the view: a render from here on calls `changed()`.
        self.pending.store(false, Ordering::Release);
        let view = self.runtime.view();
        let mut state = self.state.lock();
        // The previous view stays cached until the new snapshot is built:
        // the version keys compare against its live `Arc`s.
        let snapshot = snapshot::build(&view, &mut state.trackers);
        state.view = Arc::new(view);
        snapshot
    }

    /// The whole text of note `note` (load it when the note's id is new to
    /// the editor, or its `version` moved with kind `Load`).
    pub fn note_text(&self, note: u64) -> Option<String> {
        let view = self.view();
        snapshot::find_note(&view, note).map(|n| n.text.as_str().to_string())
    }

    /// The edits of note `note`'s current version (kind `Edit`).
    pub fn note_edits(&self, note: u64) -> Vec<NoteEdit> {
        let view = self.view();
        snapshot::find_note(&view, note).map(snapshot::edits).unwrap_or_default()
    }

    /// The vault's whole tree, depth first (`SidebarSnapshot.tree_version`).
    pub fn sidebar_tree(&self) -> Vec<TreeNode> {
        snapshot::tree(&self.view().sidebar.tree)
    }

    /// Rows `start..start + count` of the sidebar (fewer at the end).
    pub fn sidebar_rows(&self, start: u32, count: u32) -> Vec<SidebarRow> {
        let view = self.view();
        snapshot::range(&view.sidebar.rows, start, count).iter().map(snapshot::sidebar_row).collect()
    }

    /// Rows `start..start + count` of the open switcher.
    pub fn switcher_rows(&self, start: u32, count: u32) -> Vec<SwitcherRow> {
        let view = self.view();
        let Some(s) = view.switcher.as_ref() else { return Vec::new() };
        snapshot::range(&s.rows, start, count).iter().map(snapshot::switcher_row).collect()
    }

    /// Every command, for menus, the palette and the Keyboard page.
    pub fn commands(&self) -> Vec<CommandItem> {
        self.view().commands.iter().map(snapshot::command).collect()
    }

    /// Every binding, active or not (the Keyboard page).
    pub fn key_table(&self) -> Vec<KeyBindingItem> {
        keys::table(&self.view().keys)
    }

    /// The command a key press runs with the keyboard at `focus` (each way
    /// of writing the press is one of `keys`), unless its menu item or the
    /// text system handles it anyway: then `None`, and the key goes through.
    pub fn command_for_keys(&self, keys: Vec<String>, focus: Focus) -> Option<String> {
        let view = self.view();
        view.keys.command_for(&keys, &keys::contexts(focus)).map(str::to_string)
    }

    /// The first stroke of a multi-stroke shortcut active at `focus`
    /// (`cmd-k` of `cmd-k cmd-d`) if the press is one, else `None`. Wait
    /// for the next press and look up `"<first> <second>"`.
    pub fn chord_start(&self, keys: Vec<String>, focus: Focus) -> Option<String> {
        let view = self.view();
        view.keys.chord_start(&keys, &keys::contexts(focus))
    }

    pub fn settings(&self) -> SettingsSnapshot {
        snapshot::settings(&self.view())
    }

    pub fn notices(&self) -> Vec<NoticeItem> {
        self.view().notices.iter().map(snapshot::notice).collect()
    }

    /// The vault's panes, in the inspector's order (`Snapshot.panes_version`;
    /// a window shows those its `WindowSnapshot.panes` lists).
    pub fn panes(&self) -> Vec<PaneItem> {
        self.view().panes.iter().map(snapshot::pane).collect()
    }

    /// Pane `pane`'s document (when its `PaneItem.version` moves); `None`
    /// for an unknown pane or one whose document isn't ready.
    pub fn pane_document(&self, pane: u64) -> Option<PaneDocument> {
        let view = self.view();
        view.panes.iter().find(|p| p.id.0 == pane).and_then(snapshot::pane_document)
    }

    /// The agent runs in the background, newest first (`Snapshot.runs_version`).
    pub fn agent_runs(&self) -> Vec<AgentRun> {
        self.view().runs.iter().map(snapshot::agent_run).collect()
    }

    /// The answer to `Input::Capture` number `request`, once it came
    /// (`None` before; the last 16 are kept). Reads the core's state now,
    /// not the last snapshot's, so a background intent can poll it without
    /// taking snapshots: send the capture, then ask every ~50 ms (or when
    /// `Snapshot.capture_version` moves) until it answers or the intent's
    /// time is nearly up (say 10 s; a capture sent at launch first waits
    /// for the vault to open).
    pub fn capture_result(&self, request: u64) -> Option<CaptureResult> {
        self.runtime.view().captures.iter().rev().find(|r| r.request == request).map(snapshot::capture_result)
    }

    /// The agent run started with `AgentInput::Start.request` = `request`
    /// (`None` before it is made, or once newer runs pushed it out or
    /// another vault opened). Reads the core's state now, as `capture_result` does: a
    /// Shortcuts action polls it until `state` is `Done`, `Failed` or
    /// `Cancelled`, then hands `result` (the agent's final text) on.
    pub fn agent_run(&self, request: u64) -> Option<AgentRun> {
        self.runtime.view().runs.iter().find(|r| r.request == Some(request)).map(snapshot::agent_run)
    }

    /// What an agent started in window `window` gets: its note's folder
    /// chain with the rules files, and the skills there
    /// (`WindowSnapshot.agent_version`). `None` for an unknown window.
    pub fn agent_context(&self, window: u64) -> Option<AgentContext> {
        let view = self.view();
        view.windows.iter().find(|w| w.id.0 == window).map(|w| snapshot::agent_context(&w.agent))
    }

    /// What an agent started in `folder` gets (vault-relative or absolute;
    /// `""`: the vault): the folder chain's rules files and the skills
    /// there, its own and those above it, a folder's skill hiding one of
    /// the same name above it (the sidebar's menu of a folder). `None`
    /// without a vault.
    pub fn folder_agent_context(&self, folder: String) -> Option<AgentContext> {
        let view = self.view();
        let vault = view.vault.as_ref()?;
        let rel = sunderstone_app::paths::to_rel(&vault.root, &folder).unwrap_or(folder);
        let rel = rel.trim_matches('/').to_string();
        Some(snapshot::agent_context(&sunderstone_app::agents::context(&view.index, &view.skills, &rel)))
    }

    /// The scripts `folder` can run (vault-relative or absolute; `""`: the
    /// vault): its `.sunderstone/scripts` and those of the folders above it, by
    /// name, a folder's hiding one of the same name above it (the sidebar's
    /// Run Script ▸). None without a vault, and where scripts don't run
    /// (iOS).
    pub fn folder_scripts(&self, folder: String) -> Vec<FolderScript> {
        let view = self.view();
        let Some(vault) = view.vault.as_ref() else { return Vec::new() };
        let rel = sunderstone_app::paths::to_rel(&vault.root, &folder).unwrap_or(folder);
        let rel = rel.trim_matches('/').to_string();
        sunderstone_app::scripts::available(&view.scripts, &rel).iter().map(snapshot::folder_script).collect()
    }

    /// What the agents' bridge is doing now (zeros without it). An Sunderstone
    /// started in the background for an `sunderstone` command quits once idle:
    /// not while a connection is open, nor soon after a request.
    pub fn bridge_activity(&self) -> BridgeActivity {
        let s = self.runtime.bridge_activity();
        BridgeActivity { connections: s.connections, requests: s.requests }
    }

    /// Tells the core the app quits, waits for the last saves (up to ~20 s)
    /// and stops the runtime. Blocks: call it off the main thread, never
    /// from a `Host` method. Later calls do nothing.
    pub fn shutdown(&self) {
        self.runtime.shutdown();
    }
}

/// The core’s version, `0.5.0`.
#[uniffi::export]
pub fn core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

/// The `sunderstone` helper of the running app (`Sunderstone.app/Contents/Helpers/sunderstone`):
/// the MCP server agent runs get when `StartOptions.helper` names none,
/// and what Claude Code outside Sunderstone is set up with. `None` when this
/// copy of the app has none (a test binary, a build without helpers).
#[uniffi::export]
pub fn bundled_helper() -> Option<String> {
    sunderstone_runtime::bridge::bundled_helper().map(|p| p.to_string_lossy().into_owned())
}

/// The permission modes agent runs may start in (Claude Code's
/// `--permission-mode`; `SettingsEdit::AgentPermissionMode`), the default
/// first.
#[uniffi::export]
pub fn agent_permission_modes() -> Vec<String> {
    sunderstone_app::agents::PERMISSION_MODES.iter().map(|m| m.to_string()).collect()
}

#[cfg(test)]
mod tests;
