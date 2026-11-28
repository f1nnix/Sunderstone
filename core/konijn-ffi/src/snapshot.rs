//! What the shell draws, as one small record, and the records the fetches
//! on [`crate::Core`] return.
//!
//! [`Snapshot`] stays small whatever the vault holds: it carries the
//! windows (a few fields each, never a note's text), counts and versions.
//! Big data is fetched by version: a note's text and edits when its
//! `version` moves, the sidebar's tree and rows, the switcher's rows, the
//! commands, the key table, the settings and the notices when their
//! `*_version` moves. One-shot requests (focus, rename, reveal, the shell's
//! own commands, agent runs) are counters: the shell acts when one grows.
//!
//! Panes (the inspector): `Snapshot.panes_version` moves when any pane
//! changed (`Core::panes`: titles, icons, order, versions); each window
//! lists the panes it shows (`WindowSnapshot.panes`, in order); a pane's
//! document comes from `Core::pane_document` when its `version` moves.
//!
//! Agents: every agent run is a transient pane (`PaneItem.transient`, its
//! `run` id; first in every window) whose document is the run as Markdown;
//! `Core::agent_runs` has the runs themselves when `Snapshot.runs_version`
//! moves. A window's agent context (the rules and skills of its note's
//! folder chain) comes from `Core::agent_context` when its
//! `WindowSnapshot.agent_version` moves. Ask Agent… is the switcher with
//! `SwitcherSnapshot.prompt` set (its `kind` says `Commands`).
//!
//! Captures (the Shortcuts actions, `Input::Capture`): `capture_version`
//! moves when one is answered; `Core::capture_result(request)` has the
//! answer (and `Core::agent_run(request)` the run a numbered
//! `AgentInput::Start` made). Both read the core's state now, not the last
//! snapshot's, so an intent can poll them without taking snapshots.

use konijn_app as app;
use konijn_app::view::ViewModel;

use crate::input::{BannerAction, SwitcherKind};
use crate::versions::{Tracker, addr, list_key};

#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct Snapshot {
    /// Settings, state and shortcuts are read (before: draw nothing yet).
    pub ready: bool,
    pub vault: Option<VaultSnapshot>,
    /// Moves when the vault's link index changed (a note or attachment
    /// made, renamed or gone, also outside the sidebar's tree): what the
    /// link queries on `Core` (`note_exists`, `resolve_file`…) answer may
    /// have changed, so links drawn as found or missing may need a restyle.
    pub index_version: u64,
    /// Moves when what `Core::search_notes` finds may have changed: a
    /// note's text read or edited, a note opened (the recent ones).
    pub search_version: u64,
    /// Native windows (tabs of one window group on the Mac), in tab order.
    /// A new id is a window to make, a missing one a window to close.
    pub windows: Vec<WindowSnapshot>,
    /// The key window.
    pub active_window: Option<u64>,
    pub sidebar: SidebarSnapshot,
    /// Quick Open or the command palette, when open.
    pub switcher: Option<SwitcherSnapshot>,
    pub notice_count: u32,
    /// Moves when the notices changed (`Core::notices`).
    pub notices_version: u64,
    /// Moves when any command's title, state or shortcut changed
    /// (`Core::commands`: menus, the palette, the Keyboard page).
    pub commands_version: u64,
    /// Moves when the shortcuts changed (`Core::key_table`; the key
    /// lookups `Core::command_for_keys` / `chord_start` follow at once).
    pub keys_version: u64,
    /// Moves when a setting changed (`Core::settings`).
    pub settings_version: u64,
    /// A command for the shell to run now: one of its own (the palette
    /// chose it), or a core command whose context is `Editor`, which the
    /// shell sends back as `EditorInput::Run` with the editor's text and
    /// selection.
    pub run_request: Option<RunRequest>,
    /// What the agents' bridge asks of the shell now (`StartOptions.
    /// shell_requests`): do it once per serial, then answer with
    /// `Input::ShellAnswered` and the serial.
    #[uniffi(default = None)]
    pub shell_request: Option<ShellRequestItem>,
    /// Saving before the app ends.
    pub quitting: bool,
    /// How many panes the vault has (`Core::panes`).
    pub pane_count: u32,
    /// Moves when a pane came, went, or changed (its frontmatter, its
    /// collapsed state, its document's version).
    pub panes_version: u64,
    /// Superseded: `konijn://agent` links start runs in the core now
    /// (`Core::agent_runs`). Always `None`.
    pub agent_request: Option<AgentRequest>,
    /// How many agent runs are kept (`Core::agent_runs`): running ones and
    /// the last few that ended, until dismissed.
    pub run_count: u32,
    /// How many of them are running.
    pub running_runs: u32,
    /// Moves when a run came, went or changed (`Core::agent_runs`).
    pub runs_version: u64,
    /// An agent asks to run a tool (the oldest question waiting): show it
    /// (a sheet, or a notification while the app is in the background)
    /// with Allow and Deny, and answer with `Input::Approve`. A new `id`
    /// is a new question; when it is gone the agent stopped waiting
    /// (answered, timed out, or it ended).
    pub approval: Option<ApprovalItem>,
    /// How many questions wait (`approval` is the first).
    pub approval_count: u32,
    /// Moves when a capture (`Input::Capture`) was answered
    /// (`Core::capture_result`).
    #[uniffi(default = 0)]
    pub capture_version: u64,
}

/// The answer to `Input::Capture` (`Core::capture_result`).
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct CaptureResult {
    /// The shell's number for it.
    pub request: u64,
    pub ok: bool,
    /// The note written or opened (vault-relative: join it to
    /// `Snapshot.vault.root`).
    pub path: Option<String>,
    /// Its wiki link (`[[Untitled 2]]`, the shortest that finds it); Save
    /// to Day Folder: the files' links, one per line.
    pub link: Option<String>,
    /// The files copied in (vault-relative), in order.
    pub paths: Vec<String>,
    /// Why it failed, for the user ("Open a vault in Konijn first.").
    pub message: Option<String>,
    /// Get Daily Note: the note's text.
    pub text: Option<String>,
}

/// An agent's question: may it run this tool?
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct ApprovalItem {
    pub id: u64,
    /// The run that asks (`AgentRun.id`) and its title, if known.
    pub run: Option<u64>,
    pub run_title: Option<String>,
    /// The tool (`Bash`, `WebFetch`, `mcp__server__tool`).
    pub tool: String,
    /// The call in a line: `Bash: git push`.
    pub summary: String,
    /// What it would do in full (at most ~4000 characters): the command,
    /// or the tool's input as JSON.
    pub details: String,
}

/// Superseded (see `Snapshot.agent_request`).
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct AgentRequest {
    /// The link as clicked.
    pub url: String,
    pub skill: Option<String>,
    pub prompt: Option<String>,
    /// Grows with every request.
    pub serial: u64,
}

/// A pane of the inspector (`Core::panes`, in order: the pinned by their
/// order, then the others, the newest first).
#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct PaneItem {
    pub id: u64,
    /// Vault-relative path of its file (`.konijn/panes/Today.md`,
    /// `job/.konijn/panes/run.md`).
    pub path: String,
    pub abs_path: String,
    /// The folder it belongs to: `""` for the vault's panes (every window
    /// shows them), else a folder (windows whose note is in it or below).
    pub scope: String,
    /// Its frontmatter's `title`, else its file's name.
    pub title: String,
    /// An SF Symbol name (frontmatter `icon`).
    pub icon: Option<String>,
    pub pinned: bool,
    pub order: Option<f64>,
    /// Shown collapsed (`PaneInput::SetCollapsed`; kept by the core).
    pub collapsed: bool,
    /// Its file isn't UTF-8 text: shown, not editable.
    pub read_only: bool,
    /// The document's version: fetch `Core::pane_document` when it moves.
    /// It also moves when an edit was turned down: take the document again.
    pub version: u64,
    /// The document is there (`false` while the notes it embeds are read).
    pub ready: bool,
    /// An agent run's pane: no file (`path` is `konijn://agent/run/<id>`),
    /// read-only, can't be pinned, moved or opened. `PaneInput::Close`
    /// cancels the run while it runs (`running`) and dismisses the pane
    /// once it ended; `PaneInput::Cancel` only cancels.
    pub transient: bool,
    /// Its run (`AgentRun.id`), for a transient pane.
    pub run: Option<u64>,
    /// Its run is under way: show a Cancel button.
    pub running: bool,
    /// Its run ended and can be answered (`AgentInput::Reply`).
    #[uniffi(default = false)]
    pub can_reply: bool,
}

/// An agent run (`Core::agent_runs`, newest first).
#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct AgentRun {
    pub id: u64,
    /// The shell's number for the start that made it
    /// (`AgentInput::Start.request`).
    #[uniffi(default = None)]
    pub request: Option<u64>,
    /// Its transient pane in `Core::panes`.
    pub pane: u64,
    /// "Run: <skill>" or "Run: <the prompt's first words>".
    pub title: String,
    /// The vault folder it runs in (`""`: the vault).
    pub folder: String,
    /// That folder, absolute: the program's working directory.
    pub cwd: String,
    pub skill: Option<String>,
    pub prompt: Option<String>,
    /// The note that was active (vault-relative).
    pub note: Option<String>,
    /// When it started (Unix ms).
    pub started_ms: Option<i64>,
    pub state: AgentRunState,
    /// Cancel was asked for: it is being stopped.
    pub cancelling: bool,
    /// The agent's session id (Claude Code's `session_id`: `claude
    /// --resume <id>` continues it).
    pub session: Option<String>,
    /// The composer sends (`AgentInput::Reply`): a draft's prompt, or a
    /// reply to a run that ended.
    #[uniffi(default = false)]
    pub can_reply: bool,
    /// What it did, in order (the current turn).
    pub steps: Vec<AgentStep>,
    /// Files it changed: vault-relative (absolute outside the vault; the
    /// current turn).
    pub changed: Vec<String>,
    /// Its final text (the current turn's).
    pub result: Option<String>,
    pub cost_usd: Option<f64>,
    pub duration_ms: Option<u64>,
    /// The program's exit code (`None` while it runs, or if a signal ended it).
    pub exit_code: Option<i32>,
    /// It waits for the user to allow a tool call: which, in a line.
    #[uniffi(default = None)]
    pub asking: Option<String>,
    /// Its turns, oldest first, the current one last (a draft: none).
    #[uniffi(default = [])]
    pub turns: Vec<AgentTurn>,
}

/// A turn of a run: what was asked, and what came of it.
#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct AgentTurn {
    pub prompt: Option<String>,
    /// The skill (the first turn's).
    pub skill: Option<String>,
    pub state: AgentRunState,
    /// Its steps summed up in a line ("Read 2 files, ran a command"; empty:
    /// no steps).
    pub activity: String,
    /// What it did, in order (not its result again).
    pub steps: Vec<AgentStep>,
    /// Files it changed: vault-relative (absolute outside the vault).
    pub changed: Vec<String>,
    /// Its final text, Markdown.
    pub result: Option<String>,
    /// How long it took, in how many of the agent's turns ("12.3 s · 6
    /// turns"; empty: not said).
    pub stats: String,
}

#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum AgentRunState {
    /// Nothing asked yet: the composer takes the prompt.
    Draft,
    /// Asked for; the program isn't running yet.
    Starting,
    Running,
    /// It ended; `ok` unless its result says it failed.
    Done { ok: bool },
    Failed { message: String },
    Cancelled,
}

/// One thing a run did.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct AgentStep {
    /// The tool it called (`Edit`, `Bash`, `Read`…); `None` for what it
    /// said or thought.
    pub tool: Option<String>,
    /// `Edit daily/…/x.md`, `Bash: git status`, or the first line of what
    /// it said (`Thought: …` for what it thought).
    pub text: String,
    /// The tool call failed (or was turned down).
    pub failed: bool,
    pub kind: AgentStepKind,
    /// A tool call's label (`Edit`, `Bash:`); empty for what it said or
    /// thought.
    #[uniffi(default = "")]
    pub label: String,
    /// A tool call's subject (a path, a command), or the whole of what it
    /// said or thought.
    #[uniffi(default = None)]
    pub detail: Option<String>,
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq)]
pub enum AgentStepKind {
    /// What it said on the way.
    Text,
    /// What it thought.
    Thinking,
    /// A tool it called.
    Tool,
}

/// What an agent started in a window gets (`Core::agent_context`): the
/// rules files of its note's folder and the folders above it, and the
/// skills available there.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct AgentContext {
    /// The folder runs start in (the note's; `""`: the vault).
    pub folder: String,
    /// From the vault down to `folder`.
    pub folders: Vec<AgentFolder>,
    /// By name; a folder's skill hides one of the same name above it.
    pub skills: Vec<AgentSkill>,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct AgentFolder {
    /// Vault-relative (`""`: the vault).
    pub path: String,
    /// Its rules files (`AGENTS.md`, `CLAUDE.md`), vault-relative.
    pub rules: Vec<String>,
}

/// A skill (`.claude/skills/<name>/SKILL.md`); run it with
/// `AgentInput::Start { skill }` or the command `agent.skill:<name>`.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct AgentSkill {
    pub name: String,
    pub description: String,
    /// The folder that has it (`""`: the vault).
    pub folder: String,
    /// Its `SKILL.md`, vault-relative.
    pub path: String,
}

/// A folder's script (`.konijn/scripts/<name>[.<ext>]`, `Core::folder_scripts`);
/// run it with `ScriptInput::Run`.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct FolderScript {
    /// Its file's name without the extension.
    pub name: String,
    /// Its `description:` comment (empty without one): the menu item's tooltip.
    pub description: String,
    /// The folder that has it (`""`: the vault).
    pub folder: String,
    /// Its file, vault-relative.
    pub path: String,
}

pub fn folder_script(s: &konijn_app::scripts::Script) -> FolderScript {
    FolderScript { name: s.name.clone(), description: s.description.clone(), folder: s.folder.clone(), path: s.path.clone() }
}

/// A pane's document (`Core::pane_document`): its text after the
/// frontmatter, with each embed line (`![[note#^id]]`, `![[note#Heading]]`,
/// `![[note]]`) replaced by what it embeds, read live from the note.
/// Render it with Live Preview like a note (`parse_markdown_packed`); the
/// embeds' ranges say which parts come from notes.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct PaneDocument {
    pub version: u64,
    pub text: String,
    /// In order, not overlapping.
    pub embeds: Vec<PaneEmbed>,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct PaneEmbed {
    /// Its range in the document's text (UTF-16).
    pub start: u32,
    pub end: u32,
    /// What is between `![[` and `]]` (`daily/2026-11-23#^a1b2`).
    pub link: String,
    /// The note it shows (vault-relative), if there is one.
    pub source_path: Option<String>,
    /// The line (1-based) of that note where what it shows starts: open it
    /// there with `konijn://open?path=…&line=…` (`Input::OpenUrl`).
    pub source_line: Option<u32>,
    /// The note's name, else the link's target.
    pub source_title: String,
    /// No such note, or no such part of it: the range holds the embed as
    /// written; show it as not found.
    pub missing: bool,
    /// The note isn't UTF-8 text: not editable.
    pub read_only: bool,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct VaultSnapshot {
    /// Absolute, no trailing `/`.
    pub root: String,
    pub name: String,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct RunRequest {
    pub command: String,
    /// Grows with every request (run it once per number); answer with
    /// `Input::ShellAnswered` once it ran (`StartOptions.shell_requests`).
    pub serial: u64,
}

/// A request of the agents' bridge to the shell (`Snapshot.shell_request`).
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct ShellRequestItem {
    /// Grows with every request (do it once per number).
    pub serial: u64,
    pub request: ShellRequest,
}

#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum ShellRequest {
    /// Every editor (the panes' too) hands its unsent text over, then answer.
    Flush,
    /// Show or hide the inspector (as View ▸ Show Inspector: the vault's choice).
    Inspector { shown: bool },
    /// Window `window`'s editor does `op` and answers with its selection
    /// after it (`Input::ShellAnswered.editor`), or why it couldn't.
    Editor { window: u64, op: EditorOp },
}

/// What an editor is asked. Lines are 1-based; offsets are UTF-16 units.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum EditorOp {
    /// Nothing: its selection.
    Selection,
    /// Select the line, without its line break.
    SelectLine { line: u32 },
    SelectRange { start: u32, end: u32 },
    /// Select the next place `text` is after the caret (case aside), around
    /// from the top; an error when it isn't there.
    Find { text: String },
    /// Replace the selection with `text`, the caret after it (one undo step).
    Insert { text: String },
    /// Focus the list item at the line as Focus In does; 0: focus out.
    Focus { line: u32 },
}

fn shell_request(r: &app::ShellRequest) -> ShellRequest {
    match r {
        app::ShellRequest::Flush => ShellRequest::Flush,
        app::ShellRequest::Inspector { shown } => ShellRequest::Inspector { shown: *shown },
        app::ShellRequest::Editor { window, op } => ShellRequest::Editor {
            window: window.0,
            op: match op {
                app::EditorOp::Selection => EditorOp::Selection,
                app::EditorOp::SelectLine(line) => EditorOp::SelectLine { line: *line },
                app::EditorOp::SelectRange { start, end } => EditorOp::SelectRange { start: *start, end: *end },
                app::EditorOp::Find(text) => EditorOp::Find { text: text.clone() },
                app::EditorOp::Insert(text) => EditorOp::Insert { text: text.clone() },
                app::EditorOp::Focus(line) => EditorOp::Focus { line: *line },
            },
        },
    }
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct WindowSnapshot {
    pub id: u64,
    /// The note's name, else the vault's, else "Konijn" (the tab's label).
    pub title: String,
    pub note: Option<NoteSnapshot>,
    /// A note is being read to show here.
    pub loading: bool,
    pub can_go_back: bool,
    pub can_go_forward: bool,
    pub reading: bool,
    /// Start editing the note's name when this grows.
    pub rename_requests: u64,
    /// Put the keyboard in the editor when this grows.
    pub focus_requests: u64,
    /// Show the pane `pane_request` in the inspector, chosen, when this
    /// grows (Add to Panes).
    pub pane_requests: u64,
    pub pane_request: Option<u64>,
    /// The block shown alone (Focus In): its item's line (0-based) and that
    /// line's text when it was focused, to find it by if lines moved. Apply
    /// it when `focus_serial` grows.
    pub focus_line: Option<u32>,
    pub focus_text: String,
    pub focus_serial: u64,
    /// The panes its inspector shows (ids of `Core::panes`), in order: the
    /// agent runs', the vault's, and those of the folders its note is in.
    pub panes: Vec<u64>,
    /// Moves when its agent context changed (`Core::agent_context`).
    pub agent_version: u64,
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum ContentKind {
    /// The note was (re)loaded: the editor takes the text whole, no undo.
    Load,
    /// The core changed the text: `Core::note_edits` turn the text of
    /// version `NoteSnapshot.edits_from` (as the editor has it) into it.
    Edit,
}

/// The note a window shows (see `EditorInput` for the protocol).
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct NoteSnapshot {
    pub id: u64,
    /// Vault-relative, with extension.
    pub path: String,
    pub abs_path: String,
    /// The name without `.md`.
    pub title: String,
    /// The folder it is in (vault-relative, `""` at the top).
    pub folder: String,
    /// Grows whenever the core gives the editor new text.
    pub version: u64,
    pub kind: ContentKind,
    /// For `Edit`: how many edits `Core::note_edits` returns.
    pub edit_count: u32,
    /// For `Edit`: the version the edits apply on top of. Apply them iff
    /// the version the editor last loaded or applied (or handed its text
    /// over with, `EditorInput::TextChanged.seen`) is this one and it
    /// hasn't been edited since; then it has `version`. Otherwise hand the
    /// text over. (Versions can be skipped: the core composes changes the
    /// editor hasn't acknowledged.) For `Load`: `version`.
    pub edits_from: u64,
    /// Where the caret goes (UTF-16) once this version is shown (loaded,
    /// or its edits applied), if asked.
    pub caret: Option<u32>,
    pub banner: Option<Banner>,
    /// Not UTF-8: shown, not editable.
    pub read_only: bool,
    /// The core has text the file hasn't yet.
    pub unsaved: bool,
    /// The latest answers to the editor's `EditorInput::Attach` requests
    /// (a few, oldest first): insert the text of each request the editor
    /// is still waiting for, once.
    pub attached: Vec<AttachedLinks>,
}

/// The answer to `EditorInput::Attach`.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct AttachedLinks {
    /// The editor's number for the request.
    pub request: u64,
    /// What to insert: one link per line; empty when nothing was attached.
    pub text: String,
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum BannerSymbol {
    /// exclamationmark.triangle.fill, yellow.
    Warning,
    /// trash.fill.
    Trash,
    /// lock.fill.
    Lock,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct Banner {
    pub message: String,
    pub symbol: BannerSymbol,
    /// Buttons, in order.
    pub buttons: Vec<BannerButton>,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct BannerButton {
    pub action: BannerAction,
    pub label: String,
}

/// A replacement of `start..end` (UTF-16 code units of the editor's
/// previous text) by `text`; a note's edits are in order.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct NoteEdit {
    pub start: u32,
    pub end: u32,
    pub text: String,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct SidebarSnapshot {
    pub visible: bool,
    pub width: f64,
    /// Moves when the vault's tree changed (`Core::sidebar_tree`).
    pub tree_version: u64,
    /// The rows the tree shows now (`Core::sidebar_rows`).
    pub row_count: u32,
    /// Moves when the rows changed (expanded, selected, renamed…).
    pub rows_version: u64,
    /// Scroll this row into view when `serial` grows.
    pub reveal: Option<Reveal>,
    /// Put the keyboard in the sidebar when this grows.
    pub focus_requests: u64,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct Reveal {
    pub path: String,
    pub serial: u64,
}

/// One file or folder of the vault, in the tree's order (depth first:
/// a folder, then what it holds).
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct TreeNode {
    /// Vault-relative (a note's with `.md`).
    pub path: String,
    /// A note's name without `.md`, a folder's name.
    pub name: String,
    pub folder: bool,
    /// 0 at the top.
    pub depth: u32,
    /// How many nodes follow that are inside this one (skip them to get
    /// to its next sibling).
    pub descendants: u32,
}

/// One visible row of the sidebar, in order.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct SidebarRow {
    pub path: String,
    pub name: String,
    pub depth: u32,
    pub folder: bool,
    pub expanded: bool,
    pub selected: bool,
    /// The active window's note.
    pub active: bool,
    /// Its name is being edited.
    pub renaming: bool,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct SwitcherSnapshot {
    pub kind: SwitcherKind,
    pub placeholder: String,
    pub query: String,
    /// The highlighted row (`None` when there are none).
    pub selected: Option<u32>,
    /// Shown instead of rows ("No Notes").
    pub empty: Option<String>,
    pub row_count: u32,
    /// Moves when the rows changed (`Core::switcher_rows`).
    pub rows_version: u64,
    /// Ask Agent… and New Skill… (`kind` says `Commands`): the query is free
    /// text (for the agent; the skill's name); its one row says what Return
    /// does (the query, and in `detail` the folder the run starts in or the
    /// skill goes to); Return starts the run or makes the skill, with
    /// nothing typed it does nothing. Opened by `agent.ask`,
    /// `agent.new-skill` and `SwitcherInput::OpenAgent`. Run Skill… is a
    /// list as the palette's (rows: a skill's name, its description as the
    /// subtitle, where it comes from as the detail; the last row makes a
    /// new skill); ⌘↩ opens a skill's `SKILL.md`.
    pub prompt: bool,
    /// Search Notes (`Notes`): in the notes' text (Full Text), else by name
    /// (Titles). `SwitcherInput::FullText` changes it.
    pub full_text: bool,
    /// Search Notes: the folder it can be limited to (vault-relative; the
    /// one it was opened for, else the window's note's); `None` at the top.
    pub scope: Option<String>,
    /// Search Notes: only the notes under `scope` (`SwitcherInput::InFolder`).
    pub in_folder: bool,
}

/// A run of text to show marked (what matched): UTF-16 code units.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct TextMark {
    pub start: u32,
    pub length: u32,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct SwitcherRow {
    /// A note's path, or a command's id.
    pub id: String,
    pub title: String,
    /// Quiet text right after the title (a command's category).
    pub subtitle: Option<String>,
    /// Quiet text at the trailing edge, or under the title for notes.
    pub detail: Option<String>,
    /// What matched in `title` and in `subtitle` (Search Notes): bold.
    pub title_marks: Vec<TextMark>,
    pub subtitle_marks: Vec<TextMark>,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct NoticeItem {
    pub id: u64,
    pub text: String,
    /// An SF Symbol name.
    pub symbol: Option<String>,
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum CommandOwner {
    Core,
    /// The shell's own action (the text view's, AppKit's): run it there.
    Shell,
}

/// Where a command sits in the menu bar.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct MenuPlace {
    /// App, File, Edit, Format, View, Go, Window, Help.
    pub menu: String,
    /// Items of one group sit together; a separator goes between groups.
    pub group: String,
    /// A submenu of `menu` (Edit ▸ Find).
    pub submenu: Option<String>,
}

#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct CommandItem {
    /// Stable: keymap.json and agents name commands by it.
    pub id: String,
    pub name: String,
    /// What its menu item says now ("Hide Sidebar").
    pub title: String,
    pub category: String,
    pub menu: Option<MenuPlace>,
    pub owner: CommandOwner,
    /// Listed in the palette.
    pub palette: bool,
    /// Where its shortcuts apply (`None`: everywhere).
    pub context: Option<String>,
    /// Active shortcuts, canonical (`cmd-shift-d`); the first is the menu's
    /// key equivalent.
    pub keys: Vec<String>,
    /// The first one as menus show it (`⇧⌘D`).
    pub shortcut: Option<String>,
    pub enabled: bool,
    pub checked: bool,
    /// The user changed its shortcuts.
    pub customized: bool,
}

/// The typed settings (keys of removed features stay in the core).
#[derive(uniffi::Record, Clone, Debug, PartialEq)]
pub struct SettingsSnapshot {
    /// The vault opened at launch.
    pub vault: Option<String>,
    /// "system" | "light" | "dark"
    pub theme: String,
    /// Text zoom, 1.0 = actual size (0.5…2).
    pub text_scale: f64,
    pub readable_line_length: bool,
    /// "editing" | "reading"
    pub default_view: String,
    pub auto_pair: bool,
    /// "tab" | "2" | "4"
    pub indent: String,
    /// "current" | "root"
    pub new_note_location: String,
    /// "note" | "folder" | "subfolder"
    pub attachment_location: String,
    pub attachments_folder: String,
    pub serif_headings: bool,
    /// Daily notes: their folder (vault-relative).
    pub daily_folder: String,
    /// Daily notes: the name's date pattern, which may include folders.
    pub daily_format: String,
    /// Daily notes: the note a new one copies (empty: none).
    pub daily_template: String,
    /// The program agents run as and its arguments (`{prompt}`, `{system}`,
    /// `{cwd}`, `{vault}`, `{note}`, `{skill}` filled in per run): the
    /// user's, else Claude Code's.
    pub agent_command: Vec<String>,
    /// `agent_command` is the user's (`SettingsEdit::AgentCommand`).
    pub agent_command_custom: bool,
    /// The permission mode runs start in (`{permission_mode}`): one of
    /// `PERMISSION_MODES`.
    #[uniffi(default = "acceptEdits")]
    pub agent_permission_mode: String,
    /// Remote access: MCP over HTTP for agents elsewhere.
    pub remote_mcp: RemoteMcpSnapshot,
}

/// Remote access (Settings ▸ Agents): its settings and what the runtime
/// says of it.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct RemoteMcpSnapshot {
    pub enabled: bool,
    /// Where it listens (127.0.0.1, a Tailscale address, 0.0.0.0).
    pub address: String,
    /// 0: any free port.
    pub port: u16,
    /// Where it listens now (`127.0.0.1:7337`), if it does.
    pub listening: Option<String>,
    /// Why it doesn't, though it is on (the port is in use…).
    pub error: Option<String>,
    /// The token clients send (`Authorization: Bearer …`); `None` until it
    /// is first turned on.
    pub token: Option<String>,
    /// Where clients reach it: `http://127.0.0.1:7337/mcp`.
    pub url: String,
    /// An MCP client's setup for it, with the URL and the token (Copy
    /// Client Setup); `None` without a token.
    pub client_setup: Option<String>,
}

// ----- building ------------------------------------------------------------------

/// The version counters, kept by `Core` between snapshots.
#[derive(Debug, Default)]
pub(crate) struct Trackers {
    index: Tracker<usize>,
    tree: Tracker<usize>,
    rows: Tracker<usize>,
    switcher_rows: Tracker<usize>,
    notices: Tracker<usize>,
    commands: Tracker<usize>,
    keys: Tracker<usize>,
    /// The settings and remote access's state.
    settings: Tracker<(usize, usize)>,
    panes: Tracker<usize>,
    runs: Tracker<usize>,
    captures: Tracker<usize>,
    recent: Tracker<usize>,
    /// Per window: its agent context.
    agent: std::collections::HashMap<u64, Tracker<usize>>,
}

pub(crate) fn u32_of(n: usize) -> u32 {
    u32::try_from(n).unwrap_or(u32::MAX)
}

pub(crate) fn build(view: &ViewModel, t: &mut Trackers) -> Snapshot {
    let s = &view.sidebar;
    Snapshot {
        ready: view.ready,
        vault: view.vault.as_ref().map(|v| VaultSnapshot { root: v.root.clone(), name: v.name.clone() }),
        // Without a vault the view makes a fresh empty index every time.
        index_version: t.index.version(if view.vault.is_none() { 0 } else { addr(&view.index) }),
        search_version: view.corpus.version + t.recent.version(addr(&view.recent_notes)),
        windows: {
            t.agent.retain(|id, _| view.windows.iter().any(|w| w.id.0 == *id));
            view.windows.iter().map(|w| window(w, t.agent.entry(w.id.0).or_default().version(addr(&w.agent)))).collect()
        },
        active_window: view.active_window.map(|w| w.0),
        sidebar: SidebarSnapshot {
            visible: s.visible,
            width: s.width,
            tree_version: t.tree.version(list_key(&s.tree)),
            row_count: u32_of(s.rows.len()),
            rows_version: t.rows.version(list_key(&s.rows)),
            reveal: s.reveal.as_ref().map(|(path, serial)| Reveal { path: path.clone(), serial: *serial }),
            focus_requests: s.focus_requests,
        },
        switcher: view.switcher.as_ref().map(|w| SwitcherSnapshot {
            kind: w.kind.into(),
            placeholder: w.placeholder.to_string(),
            query: w.query.clone(),
            selected: w.selected.map(u32_of),
            empty: w.empty.map(str::to_string),
            row_count: u32_of(w.rows.len()),
            rows_version: t.switcher_rows.version(list_key(&w.rows)),
            prompt: w.kind == app::SwitcherKind::NewSkill,
            full_text: w.full_text,
            scope: w.scope.clone(),
            in_folder: w.in_folder,
        }),
        notice_count: u32_of(view.notices.len()),
        notices_version: t.notices.version(list_key(&view.notices)),
        commands_version: t.commands.version(list_key(&view.commands)),
        keys_version: t.keys.version(addr(&view.keys)),
        settings_version: t.settings.version((addr(&view.settings), addr(&view.remote_mcp))),
        run_request: view.run_request.as_ref().map(|(c, n)| RunRequest { command: c.clone(), serial: *n }),
        shell_request: view.shell_request.as_ref().map(|(r, n)| ShellRequestItem { serial: *n, request: shell_request(r) }),
        quitting: view.quitting,
        pane_count: u32_of(view.panes.len()),
        panes_version: t.panes.version(list_key(&view.panes)),
        agent_request: None,
        run_count: u32_of(view.runs.len()),
        running_runs: u32_of(
            view.runs.iter().filter(|r| matches!(r.state, app::agents::RunState::Starting | app::agents::RunState::Running)).count(),
        ),
        runs_version: t.runs.version(list_key(&view.runs)),
        approval: view.approvals.first().map(|a| ApprovalItem {
            id: a.id.0,
            run: a.run.map(|r| r.0),
            run_title: a.run_title.clone(),
            tool: a.tool.clone(),
            summary: a.summary.clone(),
            details: a.details.clone(),
        }),
        approval_count: u32_of(view.approvals.len()),
        capture_version: t.captures.version(list_key(&view.captures)),
    }
}

pub(crate) fn capture_result(r: &app::CaptureResult) -> CaptureResult {
    CaptureResult {
        request: r.request,
        ok: r.ok,
        path: r.path.clone(),
        link: r.link.clone(),
        paths: r.paths.clone(),
        message: r.message.clone(),
        text: r.text.clone(),
    }
}

fn window(w: &app::view::WindowView, agent_version: u64) -> WindowSnapshot {
    WindowSnapshot {
        id: w.id.0,
        title: w.title.clone(),
        note: w.note.as_ref().map(note),
        loading: w.loading,
        can_go_back: w.can_go_back,
        can_go_forward: w.can_go_forward,
        reading: w.reading,
        rename_requests: w.rename_requests,
        focus_requests: w.focus_requests,
        pane_requests: w.pane_requests,
        pane_request: w.pane_request.map(|p| p.0),
        focus_line: w.focus.as_ref().map(|f| f.line),
        focus_text: w.focus.as_ref().map(|f| f.text.clone()).unwrap_or_default(),
        focus_serial: w.focus_serial,
        panes: w.panes.iter().map(|p| p.0).collect(),
        agent_version,
    }
}

fn note(n: &app::view::NoteView) -> NoteSnapshot {
    NoteSnapshot {
        id: n.id.0,
        path: n.path.clone(),
        abs_path: n.abs_path.clone(),
        title: n.title.clone(),
        folder: n.folder.clone(),
        version: n.version,
        kind: match n.kind {
            app::notes::ContentKind::Load => ContentKind::Load,
            app::notes::ContentKind::Edit => ContentKind::Edit,
        },
        edit_count: u32_of(n.edits.len()),
        edits_from: n.edits_from,
        caret: n.caret,
        banner: n.banner.as_ref().map(|b| Banner {
            message: b.message.clone(),
            symbol: match b.symbol {
                app::notes::BannerSymbol::Warning => BannerSymbol::Warning,
                app::notes::BannerSymbol::Trash => BannerSymbol::Trash,
                app::notes::BannerSymbol::Lock => BannerSymbol::Lock,
            },
            buttons: b.actions.iter().map(|(a, label)| BannerButton { action: (*a).into(), label: label.to_string() }).collect(),
        }),
        read_only: n.read_only,
        unsaved: n.unsaved,
        attached: n.attached.iter().map(|a| AttachedLinks { request: a.request, text: a.text.clone() }).collect(),
    }
}

pub(crate) fn pane(p: &app::view::PaneView) -> PaneItem {
    PaneItem {
        id: p.id.0,
        path: p.path.clone(),
        abs_path: p.abs_path.clone(),
        scope: p.scope.clone(),
        title: p.title.clone(),
        icon: p.icon.clone(),
        pinned: p.pinned,
        order: p.order,
        collapsed: p.collapsed,
        read_only: p.read_only,
        version: p.version,
        ready: p.text.is_some(),
        transient: p.run.is_some(),
        run: p.run.map(|r| r.0),
        running: p.running,
        can_reply: p.can_reply,
    }
}

fn run_state(s: &app::agents::RunState) -> AgentRunState {
    use app::agents::RunState as S;
    match s {
        S::Draft => AgentRunState::Draft,
        S::Starting => AgentRunState::Starting,
        S::Running => AgentRunState::Running,
        S::Done { ok } => AgentRunState::Done { ok: *ok },
        S::Failed { message } => AgentRunState::Failed { message: message.clone() },
        S::Cancelled => AgentRunState::Cancelled,
    }
}

fn agent_step(s: &app::view::StepView) -> AgentStep {
    use app::view::StepKind as K;
    AgentStep {
        tool: s.tool.clone(),
        text: s.text.clone(),
        failed: s.failed,
        kind: match s.kind {
            K::Text => AgentStepKind::Text,
            K::Thinking => AgentStepKind::Thinking,
            K::Tool => AgentStepKind::Tool,
        },
        label: s.label.clone(),
        detail: s.detail.clone(),
    }
}

pub(crate) fn agent_run(r: &app::view::RunView) -> AgentRun {
    AgentRun {
        id: r.id.0,
        request: r.request,
        pane: r.pane.0,
        title: r.title.clone(),
        folder: r.folder.clone(),
        cwd: r.cwd.clone(),
        skill: r.skill.clone(),
        prompt: r.prompt.clone(),
        note: r.note.clone(),
        started_ms: r.started_ms,
        state: run_state(&r.state),
        cancelling: r.cancelling,
        session: r.session.clone(),
        can_reply: r.can_reply,
        steps: r.steps.iter().map(agent_step).collect(),
        changed: r.changed.clone(),
        result: r.result.clone(),
        cost_usd: r.cost_usd,
        duration_ms: r.duration_ms,
        exit_code: r.exit_code,
        asking: r.asking.clone(),
        turns: r
            .turns
            .iter()
            .map(|t| AgentTurn {
                prompt: t.prompt.clone(),
                skill: t.skill.clone(),
                state: run_state(&t.state),
                activity: t.activity.clone(),
                steps: t.steps.iter().map(agent_step).collect(),
                changed: t.changed.clone(),
                result: t.result.clone(),
                stats: t.stats.clone(),
            })
            .collect(),
    }
}

pub(crate) fn agent_context(c: &app::agents::AgentContext) -> AgentContext {
    AgentContext {
        folder: c.folder.clone(),
        folders: c.folders.iter().map(|f| AgentFolder { path: f.path.clone(), rules: f.rules.clone() }).collect(),
        skills: c
            .skills
            .iter()
            .map(|s| AgentSkill { name: s.name.clone(), description: s.description.clone(), folder: s.folder.clone(), path: s.path.clone() })
            .collect(),
    }
}

pub(crate) fn pane_document(p: &app::view::PaneView) -> Option<PaneDocument> {
    let text = p.text.as_ref()?;
    Some(PaneDocument {
        version: p.version,
        text: text.as_str().to_string(),
        embeds: p
            .embeds
            .iter()
            .map(|e| PaneEmbed {
                start: e.start,
                end: e.end,
                link: e.link.clone(),
                source_path: e.source.clone(),
                source_line: e.source_line,
                source_title: e.title.clone(),
                missing: e.missing,
                read_only: e.read_only,
            })
            .collect(),
    })
}

/// The note `id` in any window of `view`.
pub(crate) fn find_note(view: &ViewModel, id: u64) -> Option<&app::view::NoteView> {
    view.windows.iter().filter_map(|w| w.note.as_ref()).find(|n| n.id.0 == id)
}

pub(crate) fn edits(n: &app::view::NoteView) -> Vec<NoteEdit> {
    n.edits.iter().map(|e| NoteEdit { start: e.start, end: e.end, text: e.text.clone() }).collect()
}

pub(crate) fn tree(nodes: &[app::vault::Node]) -> Vec<TreeNode> {
    fn walk(nodes: &[app::vault::Node], depth: u32, out: &mut Vec<TreeNode>) {
        for n in nodes {
            let at = out.len();
            out.push(TreeNode { path: n.path.clone(), name: n.name.clone(), folder: n.folder, depth, descendants: 0 });
            walk(&n.children, depth + 1, out);
            out[at].descendants = u32_of(out.len() - at - 1);
        }
    }
    let mut out = Vec::new();
    walk(nodes, 0, &mut out);
    out
}

/// `start..start + count` of `items` (fewer at the end, none past it).
pub(crate) fn range<T>(items: &[T], start: u32, count: u32) -> &[T] {
    let start = (start as usize).min(items.len());
    let end = start.saturating_add(count as usize).min(items.len());
    &items[start..end]
}

pub(crate) fn sidebar_row(r: &app::sidebar::SidebarRow) -> SidebarRow {
    SidebarRow {
        path: r.path.clone(),
        name: r.name.clone(),
        depth: r.depth,
        folder: r.folder,
        expanded: r.expanded,
        selected: r.selected,
        active: r.active,
        renaming: r.renaming,
    }
}

pub(crate) fn switcher_row(r: &app::switcher::SwitcherRow) -> SwitcherRow {
    SwitcherRow {
        id: r.id.clone(),
        title: r.title.clone(),
        subtitle: r.subtitle.clone(),
        detail: r.detail.clone(),
        title_marks: marks(&r.title_marks),
        subtitle_marks: marks(&r.subtitle_marks),
    }
}

pub(crate) fn marks(m: &[(u32, u32)]) -> Vec<TextMark> {
    m.iter().map(|(start, length)| TextMark { start: *start, length: *length }).collect()
}

pub(crate) fn notice(n: &app::notices::Notice) -> NoticeItem {
    NoticeItem { id: n.id.0, text: n.text.clone(), symbol: n.symbol.clone() }
}

pub(crate) fn command(c: &app::view::CommandView) -> CommandItem {
    CommandItem {
        id: c.id.clone(),
        name: c.name.clone(),
        title: c.title.clone(),
        category: c.category.clone(),
        menu: c.menu.map(|m| MenuPlace {
            menu: m.menu.to_string(),
            group: m.group.to_string(),
            submenu: m.submenu.map(str::to_string),
        }),
        owner: match c.owner {
            app::commands::Owner::Core => CommandOwner::Core,
            app::commands::Owner::Shell => CommandOwner::Shell,
        },
        palette: c.palette,
        context: c.context.map(str::to_string),
        keys: c.keys.clone(),
        shortcut: c.shortcut.clone(),
        enabled: c.enabled,
        checked: c.checked,
        customized: c.customized,
    }
}

pub(crate) fn settings(view: &ViewModel) -> SettingsSnapshot {
    let s = &view.settings;
    let (r, status) = (&s.remote_mcp, &view.remote_mcp);
    let url = app::bridge::remote::url(r, status);
    SettingsSnapshot {
        vault: s.vault.clone(),
        theme: s.theme.clone(),
        text_scale: s.text_scale,
        readable_line_length: s.readable_line_length,
        default_view: s.default_view.clone(),
        auto_pair: s.auto_pair,
        indent: s.indent.clone(),
        new_note_location: s.new_note_location.clone(),
        attachment_location: s.attachment_location.clone(),
        attachments_folder: s.attachments_folder.clone(),
        serif_headings: s.serif_headings,
        daily_folder: s.daily_folder.clone(),
        daily_format: s.daily_format.clone(),
        daily_template: s.daily_template.clone(),
        agent_command: s.agent_command(),
        agent_command_custom: s.agent_command.is_some(),
        agent_permission_mode: s.agent_permission_mode.clone(),
        remote_mcp: RemoteMcpSnapshot {
            enabled: r.enabled,
            address: r.address.clone(),
            port: r.port,
            listening: status.listening.clone(),
            error: status.error.clone(),
            token: status.token.clone(),
            client_setup: status.token.as_deref().map(|t| app::bridge::remote::client_setup(&url, t)),
            url,
        },
    }
}
