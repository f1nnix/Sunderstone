//! What the shells draw: display-ready, platform-neutral. Built after every
//! update; the big parts (windows, the tree, rows, commands, notes' text)
//! are `Arc`s that keep their identity while unchanged, so the FFI can
//! version by pointer and a shell only redraws what changed.
//!
//! Windows map to native windows (on the Mac: tabs of one window group, in
//! `windows` order); a window id that appears is a window to make, one that
//! disappears is one to close, `active_window` is the key one.

use std::sync::Arc;

use crate::agents::{self, AgentContext, Run, RunState};
use crate::attachments::Attached;
use crate::daily::CaptureResult;
use crate::commands::{self, CommandSpec, MenuPlace, Owner};
use crate::ids::{ApprovalId, NoteId, PaneId, RunId, WindowId};
use crate::index::VaultIndex;
use crate::keys::{self, KeyTable};
use crate::merge::TextEdit;
use crate::model::Model;
use crate::notes::{BannerAction, BannerSymbol, ContentKind, Note};
use crate::notices::Notice;
use crate::panes::{self, Embed};
use crate::paths::{self, file_name, parent};
use crate::settings::Settings;
use crate::sidebar::{self, SidebarRow};
use crate::switcher::{SwitcherKind, SwitcherRow};
use crate::vault::Node;
use crate::windows;

#[derive(Clone, Debug, Default, PartialEq)]
pub struct ViewModel {
    /// Settings, state and shortcuts are read (before: draw nothing yet).
    pub ready: bool,
    pub vault: Option<VaultView>,
    /// What links resolve against (empty without a vault): the shells'
    /// link styling, `[[` completion and attachments ask it synchronously.
    pub index: Arc<VaultIndex>,
    /// The notes' text (Search Notes; the shells' own search asks it
    /// synchronously, with `recent_notes`).
    pub corpus: Arc<crate::search::Corpus>,
    /// The vault's notes opened lately, most recent first.
    pub recent_notes: Arc<Vec<String>>,
    pub windows: Arc<Vec<WindowView>>,
    pub active_window: Option<WindowId>,
    pub sidebar: SidebarView,
    pub switcher: Option<SwitcherView>,
    pub notices: Arc<Vec<Notice>>,
    /// Every command, for menus and the Keyboard page.
    pub commands: Arc<Vec<CommandView>>,
    /// Resolved shortcuts, for dispatching key presses.
    pub keys: Arc<KeyTable>,
    pub settings: Arc<Settings>,
    /// A command for the shell to run now: (id, request number). One of its
    /// own (the palette chose it), or a core command that needs the active
    /// editor's state (`daily.extract-block`, `daily.resume-block`…), which
    /// the shell sends back as `EditorInput::Run` with the editor's text and
    /// selection.
    pub run_request: Option<(String, u64)>,
    /// What the agents' bridge asks of the shell now: (the request, its
    /// number). Do it once per number, then answer `Event::ShellAnswered`
    /// with the number ([`crate::bridge::ShellRequest`]).
    pub shell_request: Option<(crate::bridge::ShellRequest, u64)>,
    /// Saving before the app ends.
    pub quitting: bool,
    /// The vault's panes, in the inspector's order (a window shows those
    /// its `WindowView::panes` names): agent runs' first, newest first.
    pub panes: Arc<Vec<PaneView>>,
    /// Agent runs, newest first (each is also a transient pane).
    pub runs: Arc<Vec<RunView>>,
    /// Every skill of the vault (`agents::context` picks a folder's).
    pub skills: Arc<Vec<crate::agents::Skill>>,
    /// Every script of the vault (`scripts::available` picks a folder's);
    /// none where scripts don't run.
    pub scripts: Arc<Vec<crate::scripts::Script>>,
    /// Agents' questions waiting for the user, oldest first: show the
    /// first (Allow / Deny), answer with `Event::Approve`.
    pub approvals: Arc<Vec<ApprovalView>>,
    /// The answers to the last captures (`Event::Capture`), oldest first;
    /// a new `Arc` whenever one comes.
    pub captures: Arc<Vec<CaptureResult>>,
    /// Remote access as the runtime says it is (Settings ▸ Agents; its
    /// settings are `settings.remote_mcp`); a new `Arc` when it changes.
    pub remote_mcp: Arc<crate::bridge::RemoteStatus>,
}

/// An agent asks whether it may run a tool (its permission prompt).
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ApprovalView {
    pub id: ApprovalId,
    /// The run that asks, if known, and its title.
    pub run: Option<RunId>,
    pub run_title: Option<String>,
    /// The tool's name (`Bash`, `WebFetch`, `mcp__x__y`).
    pub tool: String,
    /// The call in a line: `Bash: git push`.
    pub summary: String,
    /// What it would do in full (capped): the command, or the input as JSON.
    pub details: String,
}

/// An agent run.
#[derive(Clone, Debug, PartialEq)]
pub struct RunView {
    pub id: RunId,
    /// The shell's number for the start that made it (`AgentInput::Start`).
    pub request: Option<u64>,
    pub pane: PaneId,
    pub title: String,
    /// Vault-relative (`""`: the vault).
    pub folder: String,
    /// The folder, absolute: the program's working directory.
    pub cwd: String,
    pub skill: Option<String>,
    pub prompt: Option<String>,
    /// The note that was active (vault-relative).
    pub note: Option<String>,
    /// When it started (Unix ms), once the clock said.
    pub started_ms: Option<i64>,
    pub state: RunState,
    pub cancelling: bool,
    pub session: Option<String>,
    /// It ended and can be answered (`AgentInput::Reply`).
    pub can_reply: bool,
    /// What it did, each in a line (the current turn).
    pub steps: Vec<StepView>,
    /// Files it changed: vault-relative, absolute outside the vault (the
    /// current turn).
    pub changed: Vec<String>,
    pub result: Option<String>,
    pub cost_usd: Option<f64>,
    pub duration_ms: Option<u64>,
    pub exit_code: Option<i32>,
    /// It asks the user (an approval): what, in a line.
    pub asking: Option<String>,
    /// Its turns, oldest first, the current one last (a draft: none).
    pub turns: Vec<TurnView>,
}

/// A turn of a run: what was asked, and what came of it.
#[derive(Clone, Debug, PartialEq)]
pub struct TurnView {
    pub prompt: Option<String>,
    /// The skill (the first turn's).
    pub skill: Option<String>,
    pub state: RunState,
    /// Its steps summed up in a line ("Read 2 files, ran a command").
    pub activity: String,
    /// What it did, as its pane shows it (not the result again).
    pub steps: Vec<StepView>,
    pub changed: Vec<String>,
    /// Its final text (Markdown).
    pub result: Option<String>,
    /// How long it took, in how many turns of the agent ("12.3 s · 6 turns").
    pub stats: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum StepKind {
    /// What it said on the way.
    Text,
    /// What it thought.
    Thinking,
    /// A tool it called.
    Tool,
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct StepView {
    pub kind: StepKind,
    /// The tool it called (`Edit`, `Bash`, `mcp__x__y`), `None` for what
    /// it said or thought.
    pub tool: Option<String>,
    /// The step in one line (`Edit daily/…/x.md`).
    pub text: String,
    /// A tool call's label (`Edit`, `Bash:`); empty for what it said or thought.
    pub label: String,
    /// A tool call's subject (a path, a command), or the whole of what it
    /// said or thought.
    pub detail: Option<String>,
    pub failed: bool,
}

/// A pane of the inspector.
#[derive(Clone, Debug)]
pub struct PaneView {
    pub id: PaneId,
    /// Vault-relative path of its file.
    pub path: String,
    pub abs_path: String,
    /// The folder it belongs to (`""`: the vault).
    pub scope: String,
    pub title: String,
    /// An SF Symbol name.
    pub icon: Option<String>,
    pub pinned: bool,
    pub order: Option<f64>,
    pub collapsed: bool,
    /// Its file isn't UTF-8 text: shown, not editable.
    pub read_only: bool,
    /// Moves when the document does (or an edit of it was turned down:
    /// take the document again).
    pub version: u64,
    /// The document: its text after the frontmatter, the embeds' content in
    /// it (`None` until the notes it shows are read).
    pub text: Option<Arc<String>>,
    pub embeds: Arc<Vec<Embed>>,
    /// An agent run's pane (no file; read-only): its run.
    pub run: Option<RunId>,
    /// The run is under way (Close cancels it; once it ended, Close
    /// dismisses the pane).
    pub running: bool,
    /// The run ended and can be answered (`AgentInput::Reply`).
    pub can_reply: bool,
}

impl PartialEq for PaneView {
    fn eq(&self, o: &Self) -> bool {
        self.id == o.id
            && self.version == o.version
            && self.path == o.path
            && self.scope == o.scope
            && self.title == o.title
            && self.icon == o.icon
            && self.pinned == o.pinned
            && self.order.map(f64::to_bits) == o.order.map(f64::to_bits)
            && self.collapsed == o.collapsed
            && self.read_only == o.read_only
            && self.run == o.run
            && self.running == o.running
            && self.can_reply == o.can_reply
            && match (&self.text, &o.text) {
                (Some(a), Some(b)) => Arc::ptr_eq(a, b),
                (None, None) => true,
                _ => false,
            }
            && (Arc::ptr_eq(&self.embeds, &o.embeds) || (self.embeds.is_empty() && o.embeds.is_empty()))
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct VaultView {
    pub root: String,
    pub name: String,
}

#[derive(Clone, Debug, PartialEq)]
pub struct WindowView {
    pub id: WindowId,
    /// The note's name, else the vault's, else "Konijn" (a tab's label).
    pub title: String,
    pub note: Option<NoteView>,
    /// A note is being read to show here.
    pub loading: bool,
    pub can_go_back: bool,
    pub can_go_forward: bool,
    pub reading: bool,
    /// Start editing the note's name when this grows.
    pub rename_requests: u64,
    /// Put the keyboard in the editor when this grows.
    pub focus_requests: u64,
    /// Show `pane_request` in the inspector (chosen) when this grows.
    pub pane_requests: u64,
    pub pane_request: Option<PaneId>,
    /// The block shown alone, if any; `focus_serial` grows when the core
    /// sets it (the shell then shows that block, found by its line and text).
    pub focus: Option<crate::windows::FocusAnchor>,
    pub focus_serial: u64,
    /// The panes its inspector shows, in order: the agent runs', the
    /// vault's, and those of the folders its note is in.
    pub panes: Vec<PaneId>,
    /// What an agent started here gets: the rules and skills of its note's
    /// folder and the folders above (kept while unchanged).
    pub agent: Arc<AgentContext>,
}

/// The note a window shows. When `id` differs from what the editor shows,
/// it loads `text`; when only `version` grew: `Load` replaces the text,
/// `Edit` applies `edits` if the version the editor last loaded or applied
/// (or handed its text over with) is `edits_from` and it hasn't changed
/// since; otherwise it sends its text with the version it has.
#[derive(Clone, Debug)]
pub struct NoteView {
    pub id: NoteId,
    /// Vault-relative, with extension.
    pub path: String,
    pub abs_path: String,
    /// The name without `.md`.
    pub title: String,
    /// The folder it is in (vault-relative, `""` at the top).
    pub folder: String,
    pub version: u64,
    pub kind: ContentKind,
    /// For `Edit`: the version `edits` apply on top of.
    pub edits_from: u64,
    pub text: Arc<String>,
    pub edits: Arc<Vec<TextEdit>>,
    /// Where the caret goes (UTF-16) once this version is shown (loaded,
    /// or its edits applied), if asked.
    pub caret: Option<u32>,
    pub banner: Option<BannerView>,
    /// Not UTF-8: shown, not editable.
    pub read_only: bool,
    /// The core has text the file hasn't yet.
    pub unsaved: bool,
    /// The latest answers to the editor's attach requests, oldest first:
    /// insert the text of a request the editor is waiting for.
    pub attached: Vec<Attached>,
}

impl PartialEq for NoteView {
    fn eq(&self, o: &Self) -> bool {
        self.id == o.id
            && self.path == o.path
            && self.version == o.version
            && self.kind == o.kind
            && self.edits_from == o.edits_from
            && Arc::ptr_eq(&self.text, &o.text)
            && Arc::ptr_eq(&self.edits, &o.edits)
            && self.caret == o.caret
            && self.banner == o.banner
            && self.read_only == o.read_only
            && self.unsaved == o.unsaved
            && self.abs_path == o.abs_path
            && self.attached == o.attached
    }
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct BannerView {
    pub message: String,
    pub symbol: BannerSymbol,
    /// Buttons, in order, with their labels.
    pub actions: Vec<(BannerAction, &'static str)>,
}

#[derive(Clone, Debug, Default, PartialEq)]
pub struct SidebarView {
    pub visible: bool,
    pub width: f64,
    /// The whole tree (an outline view's data).
    pub tree: Arc<Vec<Node>>,
    /// The rows the tree shows now, flattened with depths (a list's data).
    pub rows: Arc<Vec<SidebarRow>>,
    /// Scroll this row into view when the number grows.
    pub reveal: Option<(String, u64)>,
    pub focus_requests: u64,
}

#[derive(Clone, Debug, PartialEq)]
pub struct SwitcherView {
    pub kind: SwitcherKind,
    pub placeholder: &'static str,
    pub query: String,
    pub rows: Arc<Vec<SwitcherRow>>,
    pub selected: Option<usize>,
    /// Instead of rows ("No Notes").
    pub empty: Option<&'static str>,
    /// Search Notes: in the text (else by name).
    pub full_text: bool,
    /// Search Notes: the folder it can be limited to, and whether it is.
    pub scope: Option<String>,
    pub in_folder: bool,
}

/// A command: one of the registry's, or a skill of the active note's
/// folder (`agent.skill:<name>`, category "Skill", no menu, no shortcut),
/// which the palette lists and the Run Command action runs.
#[derive(Clone, Debug, PartialEq)]
pub struct CommandView {
    pub id: String,
    pub name: String,
    /// What its menu item says now ("Hide Sidebar").
    pub title: String,
    pub category: String,
    pub menu: Option<MenuPlace>,
    pub owner: Owner,
    pub palette: bool,
    pub context: Option<&'static str>,
    /// Active shortcuts, canonical; the first is the menu's key equivalent.
    pub keys: Vec<String>,
    /// The first one as menus show it (`⇧⌘D`).
    pub shortcut: Option<String>,
    pub enabled: bool,
    pub checked: bool,
    /// The user changed its shortcuts.
    pub customized: bool,
}

/// The view's parts kept between renders.
#[derive(Debug, Default)]
pub struct Derived {
    windows: Arc<Vec<WindowView>>,
    rows: Arc<Vec<SidebarRow>>,
    rows_key: (usize, u64),
    commands: Arc<Vec<CommandView>>,
    commands_key: Option<CommandsKey>,
    notices: Arc<Vec<Notice>>,
    panes: Arc<Vec<PaneView>>,
    runs: Arc<Vec<RunView>>,
    /// What `runs` was built from: each run's id, revision.
    runs_key: Vec<(RunId, u64)>,
    approvals: Arc<Vec<ApprovalView>>,
}

/// Everything commands' state depends on.
#[derive(Clone, Debug, PartialEq)]
struct CommandsKey {
    keys: u64,
    focus: commands::Focus,
    active: Option<WindowId>,
    windows: usize,
    note: bool,
    vault: bool,
    back: bool,
    forward: bool,
    reading: bool,
    sidebar: bool,
    /// The skills of the active note's folder.
    skills: Vec<String>,
}

fn keep<T: PartialEq>(slot: &mut Arc<T>, next: T) {
    if **slot != next {
        *slot = Arc::new(next);
    }
}

/// Brings the kept parts up to date (end of every update).
pub fn refresh(model: &mut Model) {
    let windows = window_views(model);
    keep(&mut model.derived.windows, windows);

    let tree_ptr = model.vault.as_ref().map(|v| Arc::as_ptr(&v.tree) as usize).unwrap_or(0);
    let rows_key = (tree_ptr, model.sidebar.version);
    if model.derived.rows_key != rows_key {
        model.derived.rows_key = rows_key;
        let rows = sidebar::rows(model);
        keep(&mut model.derived.rows, rows);
    }

    let w = model.active;
    let key = CommandsKey {
        keys: model.keys.version,
        focus: model.focus,
        active: w,
        windows: windows::tabs(model).len(),
        note: windows::active_note(model).is_some(),
        vault: model.vault.is_some(),
        back: w.is_some_and(|w| windows::can_step(model, w, -1)),
        forward: w.is_some_and(|w| windows::can_step(model, w, 1)),
        reading: commands::checked(model, "view.reading"),
        sidebar: model.state.sidebar_visible,
        skills: skill_names(model),
    };
    if model.derived.commands_key.as_ref() != Some(&key) {
        model.derived.commands_key = Some(key);
        let list = command_views(model);
        keep(&mut model.derived.commands, list);
    }

    let notices = model.notices.clone();
    keep(&mut model.derived.notices, notices);

    let panes = pane_views(model);
    keep(&mut model.derived.panes, panes);

    let runs_key: Vec<(RunId, u64)> = model.agents.runs.iter().map(|r| (r.id, r.rev)).collect();
    if model.derived.runs_key != runs_key {
        model.derived.runs_key = runs_key;
        let runs = model.agents.runs.iter().map(run_view).collect();
        keep(&mut model.derived.runs, runs);
    }

    let approvals = model
        .bridge
        .approvals
        .iter()
        .map(|a| {
            let run = crate::bridge::run_of(model, a);
            ApprovalView {
                id: a.id,
                run,
                run_title: run.and_then(|r| model.agents.run(r)).map(|r| r.title.clone()),
                tool: a.tool.clone(),
                summary: a.summary.clone(),
                details: a.details.clone(),
            }
        })
        .collect();
    keep(&mut model.derived.approvals, approvals);
}

fn run_view(r: &Run) -> RunView {
    RunView {
        id: r.id,
        request: r.request,
        pane: r.pane,
        title: r.title.clone(),
        folder: r.folder.clone(),
        cwd: r.cwd.clone(),
        skill: r.skill.clone(),
        prompt: r.prompt.clone(),
        note: r.note.clone(),
        started_ms: r.started.map(|t| t.unix_ms),
        state: r.state.clone(),
        cancelling: r.cancelling,
        session: r.session.clone(),
        can_reply: r.can_reply(),
        steps: r.steps.iter().map(step_view).collect(),
        changed: r.changed.clone(),
        result: r.result.as_ref().and_then(|o| o.text.clone()),
        cost_usd: r.result.as_ref().and_then(|o| o.cost_usd),
        duration_ms: r.result.as_ref().and_then(|o| o.duration_ms),
        exit_code: r.exit_code,
        asking: r.asking.clone(),
        turns: if r.draft() { Vec::new() } else { r.history.iter().cloned().chain([r.turn()]).map(|t| turn_view(&t)).collect() },
    }
}

fn turn_view(t: &agents::Turn) -> TurnView {
    let steps: Vec<agents::Step> = agents::shown_steps(t).into_iter().cloned().collect();
    TurnView {
        prompt: t.prompt.clone(),
        skill: t.skill.clone(),
        state: t.state.clone(),
        activity: agents::activity(&steps),
        steps: steps.iter().map(step_view).collect(),
        changed: t.changed.clone(),
        result: t.result.as_ref().and_then(|o| o.text.clone()).filter(|x| !x.trim().is_empty()),
        stats: t.result.as_ref().map(agents::stats).unwrap_or_default(),
    }
}

fn step_view(s: &agents::Step) -> StepView {
    let (kind, tool, label, detail, failed) = match s {
        agents::Step::Text(t) => (StepKind::Text, None, String::new(), Some(t.clone()), false),
        agents::Step::Thinking(t) => (StepKind::Thinking, None, String::new(), Some(t.clone()), false),
        agents::Step::Tool { name, label, detail, failed, .. } => (StepKind::Tool, Some(name.clone()), label.clone(), detail.clone(), *failed),
    };
    StepView { kind, tool, text: s.line(), label, detail, failed }
}

/// The address an agent run's pane has instead of a file.
pub fn run_pane_path(id: RunId) -> String {
    format!("konijn://agent/run/{}", id.0)
}

fn pane_views(model: &Model) -> Vec<PaneView> {
    let Some(vault) = model.vault.as_ref() else { return Vec::new() };
    let runs = model.agents.runs.iter().map(|r| PaneView {
        id: r.pane,
        path: run_pane_path(r.id),
        abs_path: run_pane_path(r.id),
        scope: String::new(),
        title: r.title.clone(),
        icon: Some(agents::RUN_ICON.to_string()),
        pinned: false,
        order: None,
        collapsed: r.collapsed,
        read_only: true,
        version: r.version,
        text: Some(r.text.clone()),
        embeds: Arc::default(),
        run: Some(r.id),
        running: r.running(),
        can_reply: r.can_reply(),
    });
    let files = model
        .panes
        .list
        .iter()
        .filter(|p| p.loaded && !p.closing)
        .map(|p| PaneView {
            id: p.id,
            path: p.path.clone(),
            abs_path: vault.abs(&p.path),
            scope: p.scope.clone(),
            title: p.meta.title.clone(),
            icon: p.meta.icon.clone(),
            pinned: p.meta.pinned,
            order: p.meta.order,
            collapsed: model.state.pane_collapsed(&vault.root, &p.path),
            read_only: p.read_only,
            version: p.version,
            text: p.doc.as_ref().map(|d| d.text.clone()),
            embeds: p.doc.as_ref().map(|d| d.embeds.clone()).unwrap_or_default(),
            run: None,
            running: false,
            can_reply: false,
        });
    runs.chain(files).collect()
}

fn window_views(model: &Model) -> Vec<WindowView> {
    let fallback = model.vault.as_ref().map(|v| v.name.clone()).unwrap_or_else(|| "Konijn".into());
    let before = &model.derived.windows;
    model
        .windows
        .iter()
        .map(|w| {
            let note = w.note.and_then(|n| crate::notes::find(model, n)).map(note_view);
            let panes = panes::visible(model, note.as_ref().map(|n| n.folder.as_str()));
            let agent = match model.vault.as_ref() {
                Some(v) => agents::context(&v.index, &model.agents.skills, note.as_ref().map_or("", |n| n.folder.as_str())),
                None => AgentContext::default(),
            };
            // The same context keeps its `Arc` (the FFI versions it by address).
            let agent = match before.iter().find(|b| b.id == w.id) {
                Some(b) if *b.agent == agent => b.agent.clone(),
                _ => Arc::new(agent),
            };
            WindowView {
                id: w.id,
                title: note.as_ref().map(|n| n.title.clone()).unwrap_or_else(|| fallback.clone()),
                note,
                loading: w.pending.is_some(),
                can_go_back: windows::can_step(model, w.id, -1),
                can_go_forward: windows::can_step(model, w.id, 1),
                reading: w.reading,
                rename_requests: w.rename_requests,
                focus_requests: w.focus_requests,
                pane_requests: w.pane_requests,
                pane_request: w.pane_request,
                focus: w.focus.clone(),
                focus_serial: w.focus_serial,
                panes,
                agent,
            }
        })
        .collect()
}

fn note_view(n: &Note) -> NoteView {
    NoteView {
        id: n.id,
        path: n.path.clone(),
        abs_path: n.abs(),
        title: paths::display_name(&n.path, false).to_string(),
        folder: parent(&n.path).to_string(),
        version: n.content.version,
        kind: n.content.kind,
        edits_from: n.content.edits_from,
        text: n.text.clone(),
        edits: n.content.edits.clone(),
        caret: n.content.caret,
        banner: n.issue.as_ref().map(|i| BannerView {
            message: i.message(),
            symbol: i.symbol(),
            actions: i.actions().iter().map(|a| (*a, a.label())).collect(),
        }),
        read_only: n.read_only,
        unsaved: n.dirty(),
        attached: n.attached.clone(),
    }
}

/// The skills the active note's folder has (none where agents don't run).
fn skill_names(model: &Model) -> Vec<String> {
    if model.vault.is_none() || !model.shell.agents {
        return Vec::new();
    }
    agents::active_context(model).skills.into_iter().map(|k| k.name).collect()
}

/// Every command, then the active note's folder's skills.
pub fn command_views(model: &Model) -> Vec<CommandView> {
    let skills = skill_names(model).into_iter().map(|name| CommandView {
        id: format!("{}{name}", agents::SKILL_COMMAND),
        title: name.clone(),
        name,
        category: SKILL_CATEGORY.to_string(),
        menu: None,
        owner: Owner::Core,
        palette: true,
        context: None,
        keys: Vec::new(),
        shortcut: None,
        enabled: true,
        checked: false,
        customized: false,
    });
    commands::COMMANDS
        .iter()
        .map(|c: &CommandSpec| {
            let keys: Vec<String> = model.keys.hotkeys(c.id).into_iter().map(str::to_string).collect();
            CommandView {
                id: c.id.to_string(),
                name: c.name.to_string(),
                title: commands::menu_title(model, c).to_string(),
                category: c.category.to_string(),
                menu: c.menu,
                owner: c.owner,
                palette: c.palette,
                context: c.context,
                shortcut: keys.first().map(|k| keys::display(k)),
                keys,
                enabled: commands::enabled(model, c, model.focus),
                checked: commands::checked(model, c.id),
                customized: model.keys.is_customized(c.id),
            }
        })
        .chain(skills)
        .collect()
}

/// The category skills' commands are listed under ("Skill: <name>", as
/// the palette shows them).
pub const SKILL_CATEGORY: &str = "Skill";

pub fn view(model: &Model) -> ViewModel {
    ViewModel {
        ready: model.ready,
        vault: model.vault.as_ref().map(|v| VaultView { root: v.root.clone(), name: v.name.clone() }),
        index: model.vault.as_ref().map(|v| v.index.clone()).unwrap_or_default(),
        corpus: model.corpus.clone(),
        recent_notes: model.recent_notes.clone(),
        windows: model.derived.windows.clone(),
        active_window: model.active,
        sidebar: SidebarView {
            visible: model.state.sidebar_visible,
            width: model.state.sidebar_width,
            tree: model.vault.as_ref().map(|v| v.tree.clone()).unwrap_or_default(),
            rows: model.derived.rows.clone(),
            reveal: model.sidebar.reveal.clone(),
            focus_requests: model.sidebar.focus_requests,
        },
        switcher: model.switcher.as_ref().map(|s| SwitcherView {
            kind: s.kind,
            placeholder: s.kind.placeholder(),
            query: s.query.clone(),
            rows: s.rows.clone(),
            selected: (!s.rows.is_empty()).then_some(s.selected),
            empty: s.empty,
            full_text: s.full_text,
            scope: s.scope.clone(),
            in_folder: s.in_folder,
        }),
        notices: model.derived.notices.clone(),
        commands: model.derived.commands.clone(),
        keys: model.keys.clone(),
        settings: model.settings.clone(),
        run_request: model.run_request.clone(),
        shell_request: model.bridge.shell_requests.front().cloned(),
        quitting: model.quitting,
        panes: model.derived.panes.clone(),
        runs: model.derived.runs.clone(),
        skills: model.agents.skills.clone(),
        scripts: if model.shell.agents { model.scripts.list.clone() } else { Arc::default() },
        approvals: model.derived.approvals.clone(),
        captures: model.daily.captures.clone(),
        remote_mcp: model.bridge.remote.status.clone(),
    }
}

/// The note's file name (tests and shells).
pub fn note_file_name(view: &NoteView) -> &str {
    file_name(&view.path)
}
