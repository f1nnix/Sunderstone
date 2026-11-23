//! Konijn's foreign-function layer for the Swift shells (macOS, iOS).
//!
//! A presentation layer, not a second core: it mirrors the core's inputs
//! ([`input::Input`] → `konijn_app::Event`) and turns its view model into
//! small records ([`snapshot::Snapshot`]). Every decision stays in
//! `konijn-app`.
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
//! Besides the core, synchronous helpers the editors call on every
//! keystroke: [`packed`] (the Markdown model), [`editor`] (code
//! highlighting, TeX), [`keys`] (shortcut spelling), and the link queries
//! on `Core` ([`links`]: link styling, `[[` completion).
//!
//! Swift: module `KonijnRust` over the C module `KonijnRustFFI`
//! (`uniffi.toml`), built by `core/build-apple.sh`.

uniffi::setup_scaffolding!();

pub mod editor;
pub mod host;
pub mod input;
pub mod keys;
pub mod links;
pub mod packed;
pub mod snapshot;
mod versions;

use std::path::PathBuf;
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};

use konijn_app::ViewModel;
use konijn_runtime::{BridgeConfig, Config, Runtime, Ui};
use parking_lot::Mutex;

use crate::host::{Host, HostUi, Notifier};
use crate::input::{Focus, Input};
use crate::keys::KeyBindingItem;
use crate::snapshot::{
    AgentContext, AgentRun, CaptureResult, CommandItem, NoteEdit, NoticeItem, PaneDocument, PaneItem, SettingsSnapshot, SidebarRow,
    Snapshot, SwitcherRow, Trackers, TreeNode,
};

/// Where the core keeps settings.json, state.json and keymap.json.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum SupportLocation {
    /// This user's support folder (`~/Library/Application Support/Konijn`),
    /// adopting the folder of the app's previous name on the first launch.
    Standard,
    /// A fresh temporary folder, removed at shutdown: scripted and test
    /// runs start from the defaults and save nothing over the user's.
    Ephemeral,
    /// This folder, as it is.
    At { path: String },
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct StartOptions {
    pub support: SupportLocation,
    /// A vault to open instead of the settings' one (the command line,
    /// `--script` runs).
    pub vault: Option<String>,
    /// With `vault`: the note to show (vault-relative or absolute).
    pub note: Option<String>,
    /// Listen for agents (`konijn mcp`, the `konijn` command line) on the
    /// support folder's `konijn.sock` (macOS only); agent runs then get
    /// Konijn's MCP server (`--mcp-config`).
    #[uniffi(default = true)]
    pub bridge: bool,
    /// The `konijn` program agents start as their MCP server; `None`: the
    /// one in the app's bundle (`Contents/Helpers/konijn`), if it is there.
    #[uniffi(default = None)]
    pub helper: Option<String>,
    /// The shell asks the user when an agent wants to run a tool that
    /// isn't a file edit: it shows `Snapshot.approval` (Allow / Deny) and
    /// answers with `Input::Approve`. Without it, those calls are denied at
    /// once (as before the bridge).
    #[uniffi(default = false)]
    pub approvals: bool,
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
        let config = match &options.support {
            SupportLocation::Standard => Config::standard(),
            SupportLocation::Ephemeral => Config::ephemeral(),
            SupportLocation::At { path } => Config::at(PathBuf::from(path)),
        };
        if !(options.bridge && cfg!(target_os = "macos")) {
            return config;
        }
        let helper = match &options.helper {
            Some(path) => Some(PathBuf::from(path)),
            None => konijn_runtime::bridge::bundled_helper(),
        };
        config.with_bridge(BridgeConfig { helper, approvals: options.approvals })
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
        if let Some(path) = options.vault {
            runtime.dispatch(konijn_app::Event::OpenVault { path, note: options.note });
        }
        Core::with_parts(runtime, pending, notifier)
    }

    /// Where system notifications go from now on (an agent's `ui_notify`);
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
        snapshot::settings(&self.view().settings)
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
    /// for an unknown pane or one whose document isn't ready. An agent
    /// run's pane has the run as Markdown: the prompt, the steps, the
    /// changed files as `[[links]]`, the result.
    pub fn pane_document(&self, pane: u64) -> Option<PaneDocument> {
        let view = self.view();
        view.panes.iter().find(|p| p.id.0 == pane).and_then(snapshot::pane_document)
    }

    /// The agent runs, newest first (`Snapshot.runs_version`).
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
    /// (`None` before it is made, or once it was dismissed or another vault
    /// opened). Reads the core's state now, as `capture_result` does: a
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

    /// Tells the core the app quits, waits for the last saves (up to ~20 s)
    /// and stops the runtime. Blocks: call it off the main thread, never
    /// from a `Host` method. Later calls do nothing.
    pub fn shutdown(&self) {
        self.runtime.shutdown();
    }
}

/// The core's version, `0.4.0`.
#[uniffi::export]
pub fn core_version() -> String {
    env!("CARGO_PKG_VERSION").to_string()
}

#[cfg(test)]
mod tests;
