//! All of the app's state, and the dispatch of every event to the module
//! that owns it.

use std::collections::BTreeMap;
use std::sync::Arc;

use crate::agents::{self, Agents, AgentsReply};
use crate::attachments::{self, AttachReply, Attachments};
use crate::bridge::{self, Bridge, BridgeReply};
use crate::capabilities::*;
use crate::commands::{self, Focus, Source};
use crate::plugins::daily::{self, Daily, DailyReply};
use crate::files::{self, Files, FilesReply, LinkReply};
use crate::ids::{Ids, NoteId, NoticeId, WindowId};
use crate::keys::KeyTable;
use crate::locks::{self, OpenKeys};
use crate::notes::{self, Note, NoteReply};
use crate::notices::{self, Notice};
use crate::panes::{self, Panes, PanesReply};
use crate::scripts::{self, Scripts, ScriptsReply};
use crate::settings::{self, AppState, Settings, Store};
use crate::sidebar::{self, Sidebar};
use crate::switcher::{self, Switcher};
use crate::vault::{self, Opening, Vault, VaultReply};
use crate::{Event, Out, urls, view, windows};

/// What the shell can do (`Event::Configure`). The default is the Mac's:
/// every command, agents, and the settings' vault opened at launch.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ShellInfo {
    /// Agent runs can start here (child processes in vault folders). Not
    /// on iOS: Ask Agent… and the skills aren't offered, and a start (a
    /// `sunderstone://agent` link) is refused with a notice.
    pub agents: bool,
    /// Commands the shell has no way to carry out (the Mac's window and
    /// app actions on iOS): never enabled, so neither in the palette nor
    /// run. By id; an id ending in `.` stands for every id it starts.
    pub missing: Vec<String>,
    /// Open the settings' vault once they are read (the Mac). A shell that
    /// opens vaults itself says false (iOS: a vault is a security-scoped
    /// folder only the shell can reach; it sends `OpenVault`).
    pub restore_vault: bool,
    /// What New Note and New Folder call what they make.
    pub new_note: String,
    pub new_folder: String,
}

impl Default for ShellInfo {
    fn default() -> ShellInfo {
        ShellInfo { agents: true, missing: Vec::new(), restore_vault: true, new_note: "Untitled".into(), new_folder: "Untitled folder".into() }
    }
}

impl ShellInfo {
    /// The shell can't carry out command `id`.
    pub fn lacks(&self, id: &str) -> bool {
        self.missing.iter().any(|m| m == id || (m.ends_with('.') && id.starts_with(m.as_str())))
    }
}

/// Everything the core knows.
#[derive(Debug, Default)]
pub struct Model {
    pub ids: Ids,
    /// What the shell can do (`Event::Configure`).
    pub shell: ShellInfo,
    /// The last moment the runtime told (launch, conflict copies).
    pub now: Option<LocalTime>,
    /// Settings, state and shortcuts have been read.
    pub ready: bool,
    pub settings: Arc<Settings>,
    pub state: AppState,
    /// The user's shortcuts (keymap.json).
    pub keymap_user: BTreeMap<String, Vec<String>>,
    pub keys: Arc<KeyTable>,
    pub store: Store,
    pub vault: Option<Vault>,
    /// A vault asked for, waiting for its first scan.
    pub opening: Option<Opening>,
    /// A vault asked for before the settings were read (the command line).
    pub pending_vault: Option<(String, Option<String>)>,
    /// Reads the notes' text into `corpus` ([`crate::corpus`]).
    pub reader: crate::corpus::Reader,
    /// In tab order.
    pub windows: Vec<windows::Window>,
    /// The shell has said how its windows are grouped into native windows
    /// (`WindowsArranged`), so `Window::group` means something: Close
    /// Window closes the active window's group, else just the active window.
    pub windows_grouped: bool,
    pub active: Option<WindowId>,
    /// Notes shown in windows, and closed ones still saving.
    pub notes: Vec<Note>,
    /// The private notes that are open, until they are closed again.
    pub open_keys: OpenKeys,
    pub sidebar: Sidebar,
    pub switcher: Option<Switcher>,
    pub notices: Vec<Notice>,
    /// Recently run commands, most recent first.
    pub recent: Vec<String>,
    /// The vault's notes opened lately, most recent first (vault-relative;
    /// state.json keeps them per vault).
    pub recent_notes: Arc<Vec<String>>,
    /// The text of every note read so far (Search Notes' full text).
    pub corpus: Arc<crate::search::Corpus>,
    /// Where the keyboard is (the shell says).
    pub focus: Focus,
    pub files: Files,
    /// Files pasted or dropped on editors, being attached.
    pub attachments: Attachments,
    /// Daily notes' commands under way.
    pub daily: Daily,
    /// The agents' panes of the vault.
    pub panes: Panes,
    /// Agents: the vault's skills, and the runs.
    pub agents: Agents,
    /// The folders' scripts, and their runs.
    pub scripts: Scripts,
    /// The agents' bridge: approvals waiting for the user, pane writes.
    pub bridge: Bridge,
    /// The app is about to quit: saving what is pending.
    pub quitting: bool,
    /// `PlatformOp::Quit` went out.
    pub quit_sent: bool,
    /// Asks the shell to run one of its own commands (the palette chose it),
    /// or a core command that needs the editor's selection.
    pub run_request: Option<(String, u64)>,
    /// What the view hands out, kept between renders.
    pub derived: view::Derived,
}

/// An answer from the runtime, with what is needed to apply it.
#[derive(Debug)]
pub enum Reply {
    Loaded(StoreFile, StoreOutput),
    Saved(StoreFile, StoreOutput),
    StoreTimer,
    Vault(VaultReply),
    /// The read that opens a note in a window.
    Opened { window: WindowId, generation: u64, out: FsOutput },
    Note(NoteId, NoteReply),
    /// A note that might be the missing note `note`, read.
    Candidate { note: NoteId, path: String, out: FsOutput },
    /// The text of a private note that opens in a window, open before.
    OpenedPrivate { window: WindowId, generation: u64, file: Box<NoteFile>, out: LockOutput },
    /// The read of a note no window shows, for what was asked of its lock.
    ToLock { path: String, root: String, ask: crate::locks::Ask, out: FsOutput },
    Files(FilesReply),
    Links(LinkReply),
    Attach(AttachReply),
    Daily(DailyReply),
    Panes(PanesReply),
    Corpus(crate::corpus::ReadReply),
    Agents(AgentsReply),
    Scripts(ScriptsReply),
    Bridge(BridgeReply),
    NoticeExpired(NoticeId),
    /// A request whose answer changes nothing.
    Nothing,
}

pub fn update(event: Event, model: &mut Model, out: &mut Out) {
    match event {
        Event::Start { seed, now } => start(model, seed, now, out),
        Event::Quitting => quit(model, out),
        Event::Configure(shell) => model.shell = shell,
        Event::Names { note, folder } => {
            model.shell.new_note = note;
            model.shell.new_folder = folder;
        }
        Event::OpenVault { path, note } => vault::open(model, path, note, out),
        Event::Activated => vault::activated(model, out),
        Event::Focus(focus) => model.focus = focus,
        Event::Command(id) => {
            commands::run(model, &id, Source::Api, out);
        }
        Event::Window(id, input) => windows::input(model, id, input, out),
        Event::WindowsArranged(groups) => windows::arranged(model, groups, out),
        Event::Editor(id, input) => notes::input(model, id, input, out),
        Event::Sidebar(input) => sidebar::input(model, input, out),
        Event::Files(input) => files::input(model, input, out),
        Event::Lock(input) => locks::input(model, input, out),
        Event::Switcher(input) => switcher::input(model, input, out),
        Event::Settings(edit) => settings::edit(model, edit, out),
        Event::Keys(edit) => commands::edit_keys(model, edit, out),
        Event::Pane(id, input) => panes::input(model, id, input, out),
        Event::Agent(input) => agents::input(model, input, out),
        Event::Script(input) => scripts::input(model, input, out),
        Event::OpenUrl(url) => open_url(model, &url, out),
        Event::DismissNotice(id) => notices::expired(model, id),
        Event::Approve { id, allow } => bridge::answer(model, id, allow, out),
        Event::Capture { request, action } => daily::capture(model, request, action),
        Event::Bridge(event) => bridge::event(model, event, out),
        Event::ShellAnswered { serial, result } => bridge::shell_answered(model, serial, result, out),
        Event::Shell(reply) => self::reply(model, *reply, out),
    }
    bridge::pump(model, out);
    bridge::remote::sync(model, out);
    files::pump(model, out);
    attachments::pump(model, out);
    daily::pump(model, out);
    crate::corpus::refresh(model, out);
    switcher::corpus_changed(model);
    panes::refresh(model, out);
    bridge::settle(model, out);
    notes::cleanup(model);
    if model.quitting {
        finish_quit(model, out);
    }
    view::refresh(model);
}

fn reply(model: &mut Model, reply: Reply, out: &mut Out) {
    match reply {
        Reply::Loaded(file, answer) => {
            if settings::loaded(model, file, answer) {
                model.ready = true;
                commands::rebuild_keys(model);
                let reading = model.settings.opens_in_reading();
                for w in model.windows.iter_mut().filter(|w| w.note.is_none()) {
                    w.reading = reading;
                }
                vault::ready(model, out);
            }
        }
        Reply::Saved(file, answer) => settings::saved(model, file, answer),
        Reply::StoreTimer => settings::timer(model, out),
        Reply::Vault(reply) => vault::reply(model, reply, out),
        Reply::Opened { window, generation, out: answer } => windows::opened(model, window, generation, answer, out),
        Reply::OpenedPrivate { window, generation, file, out: answer } => windows::opened_private(model, window, generation, *file, answer, out),
        Reply::ToLock { path, root, ask, out: answer } => locks::read(model, path, root, ask, answer, out),
        Reply::Note(id, reply) => notes::reply(model, id, reply, out),
        Reply::Candidate { note, path, out: answer } => notes::candidate(model, note, path, answer, out),
        Reply::Files(reply) => files::reply(model, reply, out),
        Reply::Links(reply) => files::link_reply(model, reply, out),
        Reply::Attach(reply) => attachments::reply(model, reply, out),
        Reply::Daily(reply) => daily::reply(model, reply, out),
        Reply::Corpus(reply) => crate::corpus::reply(model, reply, out),
        Reply::Panes(reply) => panes::reply(model, reply, out),
        Reply::Agents(reply) => agents::reply(model, reply, out),
        Reply::Scripts(reply) => scripts::reply(model, reply, out),
        Reply::Bridge(reply) => bridge::reply_in(model, reply, out),
        Reply::NoticeExpired(id) => notices::expired(model, id),
        Reply::Nothing => {}
    }
}

fn start(model: &mut Model, seed: u64, now: LocalTime, out: &mut Out) {
    model.ids.reseed(seed);
    model.now = Some(now);
    commands::rebuild_keys(model);
    // The window is there at once; the vault comes when the settings do.
    windows::ensure_window(model);
    settings::load(model, out);
}

/// The app is quitting (or its last window closed): write what is pending,
/// then tell the shell it may end. Twice is harmless.
pub fn quit(model: &mut Model, out: &mut Out) {
    if model.quitting {
        return;
    }
    model.quitting = true;
    model.switcher = None;
    notes::save_all(model, out);
    settings::flush(model, out);
}

fn finish_quit(model: &mut Model, out: &mut Out) {
    if model.quit_sent {
        return;
    }
    let notes_done = model.notes.iter().all(|n| n.settled() && !n.writing());
    if notes_done && model.store.in_flight == 0 && model.files.idle() && model.attachments.idle() && model.panes.idle() {
        model.quit_sent = true;
        out.platform(PlatformOp::Quit);
    }
}

/// `sunderstone://` links: daily notes' and the Daily Notes plugin's, panes'
/// actions (open a note at a line; ask an agent in the Claude app, in the
/// active note's folder); the routes of removed features are recognized and left alone.
fn open_url(model: &mut Model, url: &str, out: &mut Out) {
    match urls::parse(url) {
        Some(urls::Route::Daily { action, day }) => daily::open_url(model, &action, day),
        Some(urls::Route::Plugin { id, path }) if id == "daily-notes" => daily::open_url(model, &path, urls::query(url, "day")),
        Some(urls::Route::Open { path, line }) => windows::open_location(model, &path, line, out),
        Some(urls::Route::Agent { skill, prompt }) => agents::ask(model, model.active, None, skill, prompt, out),
        Some(urls::Route::Task(_)) | Some(urls::Route::Plugin { .. }) | None => {}
    }
}

/// A shell answer wrapped as an event (tests).
pub fn shell(reply: Reply) -> Event {
    Event::Shell(Box::new(reply))
}
