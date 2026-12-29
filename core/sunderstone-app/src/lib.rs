//! Sunderstone's Crux core.
//!
//! Every piece of application state lives in [`Model`], and every change to
//! it happens in [`Sunderstone::update`], in answer to an [`Event`]: a command
//! the user chose, a note they typed into, a file the runtime read. The core
//! never touches a file or a clock itself: it asks through [`Effect`]s
//! ([`capabilities`]), and the answers come back as `Event::Shell`. What the
//! shells draw is [`ViewModel`], built by [`Sunderstone::view`].
//!
//! Areas (each a module of free functions on the model):
//! * [`vault`]: opening a vault, scans, the watcher, polls;
//! * [`index`]: link resolution, fuzzy search, link rewriting;
//! * [`names`]: one spelling of a name, however its letters are written;
//! * [`windows`]: windows (native tabs), each with one note and its history;
//! * [`notes`]: open notes ↔ files, with [`merge`];
//! * [`files`]: new, rename, move, trash, links;
//! * [`attachments`]: files pasted or dropped on the editor;
//! * [`sidebar`], [`switcher`] (Quick Open, palette), [`notices`];
//! * [`commands`] and [`keys`]: the registry, menus, shortcuts;
//! * [`settings`]: settings.json, state.json, keymap.json;
//! * [`urls`]: `sunderstone://` links;
//! * [`daily`]: daily notes (the Daily Notes plugin, built in),
//!   with [`dates`] (moment-style date patterns), and captures
//!   ([`daily::capture`]: the Shortcuts actions, with no window needed);
//! * [`panes`]: agents' panes (`.sunderstone/panes/*.md`) with live embeds that
//!   edit the notes they show;
//! * [`corpus`]: every note's text, read in the background, for full-text
//!   search ([`search`]);
//! * [`agents`]: agents in folders: the rules and skills of a folder,
//!   asking in the Claude app, and runs in the background (Claude Code by
//!   default) that say how they went in a notification;
//! * [`scripts`]: folders' scripts (`.sunderstone/scripts`), run from a
//!   folder's menu, the palette or `sunderstone script run` (the Mac only);
//! * [`bridge`]: what agents ask the running app (`sunderstone mcp`, the
//!   `sunderstone` command line): the user's context, panes, notifications and
//!   approvals of their tool calls.
//!
//! Conventions: `core/README.md`.

pub mod agents;
pub mod attachments;
pub mod blocks;
pub mod bridge;
pub mod capabilities;
pub mod commands;
pub mod corpus;
pub mod dates;
pub mod files;
pub mod ids;
pub mod index;
pub mod keys;
pub mod lists;
pub mod locks;
pub mod merge;
pub mod model;
pub mod names;
pub mod notes;
pub mod notices;
pub mod panes;
pub mod paths;
pub mod plugins;
pub mod scripts;
pub mod search;
pub mod settings;
pub mod sidebar;
pub mod switcher;
pub mod urls;
pub mod vault;
pub mod view;
pub mod windows;

use crux_core::macros::effect;
use crux_core::render::{RenderOperation, render};
use crux_core::{App, Command};

pub use crate::agents::AgentInput;
pub use crate::attachments::{Attached, Attachment};
pub use crate::bridge::{BridgeEvent, BridgeInfo, BridgeRequest, EditorOp, EditorState, RemoteStatus, ShellRequest};
pub use crate::capabilities::*;
pub use crate::commands::{Focus, FocusArea, KeysEdit};
pub use crate::plugins::daily::{CaptureAction, CaptureResult};
pub use crate::files::FileInput;
pub use crate::ids::*;
pub use crate::locks::LockInput;
pub use crate::model::{Model, ShellInfo};
pub use crate::notes::{BannerAction, EditorInput};
pub use crate::panes::PaneInput;
pub use crate::scripts::ScriptInput;
pub use crate::settings::SettingsEdit;
pub use crate::sidebar::SidebarInput;
pub use crate::switcher::{SwitcherInput, SwitcherKind};
pub use crate::view::ViewModel;
pub use crate::windows::WindowInput;

pub use sunderstone_lock;
pub use sunderstone_markdown;

#[effect]
pub enum Effect {
    Render(RenderOperation),
    Fs(FsOp),
    Watch(WatchOp),
    Store(StoreOp),
    Time(TimeOp),
    Lock(LockOp),
    Platform(PlatformOp),
    Agent(AgentOp),
    Bridge(BridgeOp),
}

/// A command returned from `update`.
pub type Cmd = Command<Effect, Event>;

/// Something the user did or the runtime finished.
///
/// Events stay in process (the shells reach the core through `sunderstone-ffi`,
/// which mirrors them), so they are not serialized. Paths in events may be
/// vault-relative or absolute (inside the vault).
#[derive(Debug)]
pub enum Event {
    // ----- lifecycle -----
    /// The shell is up. `seed` makes generated names unique; `now` is the
    /// moment of launch.
    Start { seed: u64, now: LocalTime },
    /// The app is about to quit: write what is pending, then
    /// `PlatformOp::Quit`. Twice is harmless.
    Quitting,
    /// What the shell can do, when it isn't the Mac's (iOS): sent once,
    /// right after `Start` ([`ShellInfo`]).
    Configure(ShellInfo),
    /// The user chose another language: what New Note and New Folder call
    /// what they make from now on.
    Names { note: String, folder: String },
    /// Open the vault at `path` (and `note`), e.g. from the command line
    /// (before `Start`'s settings arrive, it replaces the settings' vault)
    /// or File ▸ Open Folder….
    OpenVault { path: String, note: Option<String> },
    /// The app or a window became active: check the notes, rescan.
    Activated,
    /// Where the keyboard is now.
    Focus(Focus),

    // ----- input -----
    /// Run a command by id (menus, keys, toolbar buttons, agents).
    Command(String),
    Window(WindowId, WindowInput),
    /// The user arranged the windows (dragged a tab, Move Tab to New
    /// Window, Merge All Windows): each group is one native window's tabs,
    /// in order, the groups in any order.
    WindowsArranged(Vec<Vec<WindowId>>),
    /// The editor of note `NoteId` (its text, its banner).
    Editor(NoteId, EditorInput),
    Sidebar(SidebarInput),
    Files(FileInput),
    /// A private note: made one, opened, closed ([`locks`]).
    Lock(LockInput),
    Switcher(SwitcherInput),
    Settings(SettingsEdit),
    Keys(KeysEdit),
    /// A pane in the inspector (edits of its document, pin, move, close…).
    Pane(PaneId, PaneInput),
    /// Agent runs: start, cancel, dismiss.
    Agent(AgentInput),
    /// A folder's script: run it, stop it ([`scripts`]).
    Script(ScriptInput),
    /// An `sunderstone://` link opened the app.
    OpenUrl(String),
    /// A notice's close button.
    DismissNotice(NoticeId),
    /// The user answered an agent's question (`ViewModel::approvals`):
    /// allow the tool call or deny it.
    Approve { id: ApprovalId, allow: bool },
    /// A Shortcuts action writes into the vault (or opens a daily note):
    /// answered in `ViewModel::captures` with the shell's `request`
    /// number, also when it fails ([`daily::capture`]).
    Capture { request: u64, action: CaptureAction },

    // ----- answers from the runtime -----
    /// The agents' bridge: the socket is up, a request came, a connection
    /// closed ([`bridge`]).
    Bridge(BridgeEvent),
    /// The shell did what request `serial` asked (a `ViewModel::run_request`
    /// or `shell_request`), or couldn't (why): an editor's request answers
    /// with its selection after it ([`bridge::EditorState`]).
    ShellAnswered { serial: u64, result: Result<Option<bridge::EditorState>, String> },
    Shell(Box<model::Reply>),
}

#[derive(Default)]
pub struct Sunderstone;

impl App for Sunderstone {
    type Event = Event;
    type Model = Model;
    type ViewModel = ViewModel;
    type Effect = Effect;

    fn update(&self, event: Event, model: &mut Model) -> Cmd {
        let mut out = Out::default();
        model::update(event, model, &mut out);
        out.push(render());
        Command::all(out.cmds)
    }

    fn view(&self, model: &Model) -> ViewModel {
        view::view(model)
    }
}

/// The commands an update collects; they run concurrently.
#[derive(Default)]
pub struct Out {
    cmds: Vec<Cmd>,
}

impl Out {
    pub fn push(&mut self, cmd: Cmd) {
        self.cmds.push(cmd);
    }

    pub fn platform(&mut self, op: PlatformOp) {
        self.push(Command::notify_shell(op).into());
    }

    /// Asks the file system something; the answer comes back as `reply(output)`.
    pub fn fs(&mut self, op: FsOp, reply: impl FnOnce(FsOutput) -> model::Reply + Send + 'static) {
        self.push(Command::request_from_shell(op).then_send(move |out| Event::Shell(Box::new(reply(out)))));
    }

    pub fn store(&mut self, op: StoreOp, reply: impl FnOnce(StoreOutput) -> model::Reply + Send + 'static) {
        self.push(Command::request_from_shell(op).then_send(move |out| Event::Shell(Box::new(reply(out)))));
    }

    pub fn time(&mut self, op: TimeOp, reply: impl FnOnce(TimeOutput) -> model::Reply + Send + 'static) {
        self.push(Command::request_from_shell(op).then_send(move |out| Event::Shell(Box::new(reply(out)))));
    }

    pub fn lock(&mut self, op: LockOp, reply: impl FnOnce(LockOutput) -> model::Reply + Send + 'static) {
        self.push(Command::request_from_shell(op).then_send(move |out| Event::Shell(Box::new(reply(out)))));
    }

    /// Watches `root`; every change comes back tagged with `generation`.
    pub fn watch(&mut self, root: String, generation: u64) {
        let op = WatchOp::Start { root, generation };
        self.push(Command::stream_from_shell(op).then_send(move |event| {
            Event::Shell(Box::new(model::Reply::Vault(vault::VaultReply::Watch { generation, event })))
        }));
    }

    /// Ends the watch of `generation` (a notification: it has no answer).
    pub fn watch_stop(&mut self, generation: u64) {
        self.push(Command::notify_shell(WatchOp::Stop { generation }).into());
    }

    /// Starts agent run `run` (`AgentOp::Start`); what it does comes back
    /// tagged with `run`.
    pub fn agent_start(&mut self, run: RunId, op: AgentOp) {
        self.process(op, move |event| model::Reply::Agents(agents::AgentsReply::Run { run, event }));
    }

    /// Starts script run `run` (`AgentOp::Start`, as an agent's).
    pub fn script_start(&mut self, run: RunId, op: AgentOp) {
        self.process(op, move |event| model::Reply::Scripts(scripts::ScriptsReply::Run { run, event }));
    }

    /// A child process; what it does comes back as `reply(event)`.
    fn process(&mut self, op: AgentOp, reply: impl Fn(AgentEvent) -> model::Reply + Send + Sync + 'static) {
        self.push(Command::stream_from_shell(op).then_send(move |event| Event::Shell(Box::new(reply(event)))));
    }

    /// Stops agent or script run `run` (a notification: its stream says
    /// when it ended).
    pub fn agent_cancel(&mut self, run: RunId) {
        self.push(Command::notify_shell(AgentOp::Cancel { run: run.0 }).into());
    }

    pub fn is_empty(&self) -> bool {
        self.cmds.is_empty()
    }
}

#[cfg(test)]
mod tests;
