//! What a shell sends: every [`konijn_app::Event`] a UI produces, in
//! FFI-friendly form (ids as `u64`, payloads as named fields), with the
//! conversion into the core's event. `Start` is not here: `Core::start`
//! sends it; `Shell` answers come from the runtime only.
//!
//! Paths may be vault-relative or absolute (inside the vault).

use konijn_app as app;
use konijn_app::{NoteId, NoticeId, PaneId, WindowId};

use crate::snapshot::NoteEdit;

/// Everything the UI tells the core.
#[derive(uniffi::Enum, Clone, Debug, PartialEq)]
pub enum Input {
    /// The app is about to quit: the core writes what is pending, then
    /// calls `Host::quit`. Twice is harmless.
    Quitting,
    /// Open the vault at `path` (and `note`): File ▸ Open Folder…, a
    /// dropped folder. (A vault from the command line goes in
    /// `StartOptions`.)
    OpenVault { path: String, note: Option<String> },
    /// The app or a window became active: the core checks the open notes
    /// and rescans.
    Activated,
    /// Where the keyboard is now.
    Focus { focus: Focus },
    /// Run a command by id (menus, keys, toolbar buttons, agents).
    Command { id: String },
    /// Input about one window, by its id in `Snapshot.windows`.
    Window { window: u64, input: WindowInput },
    /// The user arranged the windows: a tab dragged within its window or
    /// out of it, Move Tab to New Window, Merge All Windows. `groups` holds
    /// every native window's tabs (ids of `Snapshot.windows`), in tab
    /// order, one list per window, the windows in any order (a window that
    /// left the group is a list of its own). The core's window order
    /// (`Snapshot.windows`) and the saved tabs follow; Show Next Tab and
    /// Show Tab N stay within the active window's group, and a new window
    /// joins the group of the window before it in `Snapshot.windows`.
    WindowsArranged { groups: Vec<Vec<u64>> },
    /// The editor of note `note` (its id in `NoteSnapshot.id`).
    Editor { note: u64, input: EditorInput },
    Sidebar { input: SidebarInput },
    Files { input: FileInput },
    Switcher { input: SwitcherInput },
    Settings { edit: SettingsEdit },
    Keys { edit: KeysEdit },
    /// A pane of the inspector, by its id in `Core::panes`.
    Pane { pane: u64, input: PaneInput },
    /// A `konijn://` link opened the app (or was clicked in a pane:
    /// `konijn://open?path=…&line=…` opens a note at a line,
    /// `konijn://agent?skill=…&prompt=…` starts an agent run in the active
    /// note's folder).
    OpenUrl { url: String },
    /// A notice's close button.
    DismissNotice { id: u64 },
    /// Agent runs (`Core::agent_runs`).
    Agent { input: AgentInput },
    /// A folder's script (`Core::folder_scripts`): the Mac only.
    Script { input: ScriptInput },
    /// The user answered `Snapshot.approval` (an agent asked to run a
    /// tool): Allow (`allow`) or Deny.
    Approve { id: u64, allow: bool },
    /// A Shortcuts action (App Intents) writes into the vault, or opens a
    /// daily note: no window or editor needed, only an open vault (one
    /// still being opened at launch is waited for). `request` is the
    /// shell's own number (unique while the app runs); the answer, also
    /// when it fails, is `Core::capture_result(request)`
    /// (`Snapshot.capture_version` moves when one comes).
    Capture { request: u64, action: CaptureAction },
    /// The shell did what request `serial` asked (`Snapshot.run_request`,
    /// `Snapshot.shell_request`), or couldn't: `error` says why. An
    /// editor's request (`ShellRequest::Editor`) answers with the editor's
    /// selection after it in `editor`; first the editor hands its text
    /// over (`EditorInput::TextChanged`) if it changed, and its selection
    /// (`EditorInput::Select`).
    ShellAnswered { serial: u64, error: Option<String>, editor: Option<EditorState> },
}

/// An editor's selection, answering `ShellRequest::Editor`: the note it
/// shows (`NoteSnapshot.id`), UTF-16 offsets of its text, the line
/// (1-based) `start` is on, and the selected text.
#[derive(uniffi::Record, Clone, Debug, PartialEq, Eq)]
pub struct EditorState {
    pub note: u64,
    pub start: u32,
    pub end: u32,
    pub line: u32,
    pub text: String,
}

/// What a Shortcuts action asks (`Input::Capture`). Files are absolute
/// paths outside or inside the vault; they are copied into today's folder
/// (with one file a day: where Settings ▸ Attachments puts a file pasted
/// into today's note), keeping their names unless another file of the
/// vault has one (then `name-k3x9qa.ext`). Every action makes today's
/// note from the template if it is missing. Text: `\n` line breaks, blank
/// lines at its ends dropped.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum CaptureAction {
    /// Added at the end of today's page, a paragraph of its own (a blank
    /// line before it): `title` on its own line, the text as it is, then
    /// the files' links (`![[photo.jpg]]`, copied into today's folder), one
    /// a line. `open`: the page opens in the active window, in editing, the
    /// caret at the end of what was added (on a fresh line when there is
    /// nothing), and the answer comes once it shows; otherwise nothing
    /// shows. Answers the page and its link.
    NewBlock { text: Option<String>, files: Vec<String>, title: Option<String>, open: bool },
    /// Text and/or files (their links, after the text) added at the end of
    /// `day`'s page (`YYYY-MM-DD`; `None`: today), a paragraph of its own
    /// (a blank line before it), as it is. A note open in an editor gets it
    /// as an `Edit` (the answer comes once it is saved); otherwise the file
    /// is written only if unchanged since it was read (read again on a
    /// change). Answers the page and its link.
    AddToToday { text: Option<String>, files: Vec<String>, day: Option<String> },
    /// The files copied into today's folder. Answers their paths (and, in
    /// `link`, their links, one per line).
    SaveToDayFolder { files: Vec<String> },
    /// The audio copied into today's folder, then added at the end of
    /// today's page as `NewBlock` adds: `title` on its own line,
    /// `![[audio.m4a]]`, the transcript. Answers the page, its link, and
    /// the audio's path.
    VoiceNote { audio: String, transcript: Option<String>, title: Option<String> },
    /// The note of `day` (`YYYY-MM-DD`; `None`: today), made from the
    /// template if missing, opened in the active window; the answer comes
    /// once it shows.
    OpenDailyNote { day: Option<String> },
    /// The text of `day`'s note (`None`: today; the editor's if it is
    /// open), in the answer's `text`. Fails if the day has no note.
    GetDailyNote { day: Option<String> },
}

impl From<CaptureAction> for app::CaptureAction {
    fn from(a: CaptureAction) -> Self {
        use app::CaptureAction as C;
        match a {
            CaptureAction::NewBlock { text, files, title, open } => C::NewBlock { text, files, title, open },
            CaptureAction::AddToToday { text, files, day } => C::AddToToday { text, files, day },
            CaptureAction::SaveToDayFolder { files } => C::SaveToDayFolder { files },
            CaptureAction::VoiceNote { audio, transcript, title } => C::VoiceNote { audio, transcript, title },
            CaptureAction::OpenDailyNote { day } => C::OpenDailyNote { day },
            CaptureAction::GetDailyNote { day } => C::GetDailyNote { day },
        }
    }
}

/// Agent runs. Ask Agent… needs no input of its own: the command
/// `agent.ask` opens the prompt (the switcher), and Return there starts the
/// run; a skill's command is `agent.skill:<name>`.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum AgentInput {
    /// Start a run in `folder` (vault-relative or absolute; `None`: the
    /// active note's folder) with a skill, a prompt or both (neither:
    /// a beep); `note`: the note it is about (`None`: the active one). It
    /// shows as a transient pane at once. `request`: the shell's own
    /// number (a Shortcuts action that waits for the run): the run carries
    /// it (`AgentRun.request`, `Core::agent_run(request)`), and a start
    /// that can't run (no vault, nothing asked, no such folder) still makes
    /// a run, failed with the reason, instead of a beep or a notice.
    Start {
        folder: Option<String>,
        skill: Option<String>,
        prompt: Option<String>,
        note: Option<String>,
        #[uniffi(default = None)]
        request: Option<u64>,
    },
    /// Stop run `run` (SIGTERM, then SIGKILL after 3 s); it ends as
    /// cancelled.
    Cancel { run: u64 },
    /// Drop run `run` and its pane (one under way is cancelled first).
    Dismiss { run: u64 },
    /// The composer sends `text` to run `run` (`AgentRun.can_reply`,
    /// `PaneItem.can_reply`): a draft starts with it; a run that ended goes
    /// on, its agent's session resumed, in the same pane.
    Reply { run: u64, text: String },
    /// Ask Agent…: the draft (one at a time) for the active window's note,
    /// in `folder` (vault-relative or absolute; `None`: the note's folder),
    /// chosen in that window's inspector (`WindowSnapshot.pane_request`).
    Draft { folder: Option<String> },
}

impl From<AgentInput> for app::AgentInput {
    fn from(i: AgentInput) -> Self {
        use app::AgentInput as A;
        match i {
            AgentInput::Start { folder, skill, prompt, note, request } => A::Start { folder, skill, prompt, note, request },
            AgentInput::Cancel { run } => A::Cancel(app::RunId(run)),
            AgentInput::Dismiss { run } => A::Dismiss(app::RunId(run)),
            AgentInput::Reply { run, text } => A::Reply { run: app::RunId(run), text },
            AgentInput::Draft { folder } => A::Draft { folder },
        }
    }
}

/// A folder's script, from the folder's menu (Run Script ▸). The palette's
/// "Script: <name>" rows run themselves.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum ScriptInput {
    /// Run script `name` for `folder` (vault-relative or absolute; `""`:
    /// the vault; `None`: the active note's folder): the nearest script of
    /// that name of the folder and those above it, in the folder. Nothing
    /// shows while it runs; one that fails, or a folder that has no such
    /// script, or one already running there, says so in a notice.
    Run { name: String, folder: Option<String> },
    /// Stop it, if it runs for that folder (SIGTERM, then SIGKILL after 3 s).
    Cancel { name: String, folder: Option<String> },
}

impl From<ScriptInput> for app::ScriptInput {
    fn from(i: ScriptInput) -> Self {
        match i {
            ScriptInput::Run { name, folder } => app::ScriptInput::Run { name, folder },
            ScriptInput::Cancel { name, folder } => app::ScriptInput::Cancel { name, folder },
        }
    }
}

impl From<Input> for app::Event {
    fn from(input: Input) -> app::Event {
        use app::Event as E;
        match input {
            Input::Quitting => E::Quitting,
            Input::OpenVault { path, note } => E::OpenVault { path, note },
            Input::Activated => E::Activated,
            Input::Focus { focus } => E::Focus(focus.into()),
            Input::Command { id } => E::Command(id),
            Input::Window { window, input } => E::Window(WindowId(window), input.into()),
            Input::WindowsArranged { groups } => {
                E::WindowsArranged(groups.into_iter().map(|g| g.into_iter().map(WindowId).collect()).collect())
            }
            Input::Editor { note, input } => E::Editor(NoteId(note), input.into()),
            Input::Sidebar { input } => E::Sidebar(input.into()),
            Input::Files { input } => E::Files(input.into()),
            Input::Switcher { input } => E::Switcher(input.into()),
            Input::Settings { edit } => E::Settings(edit.into()),
            Input::Keys { edit } => E::Keys(edit.into()),
            Input::Pane { pane, input } => E::Pane(PaneId(pane), input.into()),
            Input::OpenUrl { url } => E::OpenUrl(url),
            Input::DismissNotice { id } => E::DismissNotice(NoticeId(id)),
            Input::Agent { input } => E::Agent(input.into()),
            Input::Script { input } => E::Script(input.into()),
            Input::Approve { id, allow } => E::Approve { id: app::ApprovalId(id), allow },
            Input::Capture { request, action } => E::Capture { request, action: action.into() },
            Input::ShellAnswered { serial, error, editor } => {
                let result = match error {
                    Some(why) => Err(why),
                    None => Ok(editor.map(|e| app::EditorState { note: NoteId(e.note), start: e.start, end: e.end, line: e.line, text: e.text })),
                };
                E::ShellAnswered { serial, result }
            }
        }
    }
}

// ----- focus ---------------------------------------------------------------------

/// What has the keyboard (`konijn_app::FocusArea`).
#[derive(uniffi::Enum, Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub enum FocusArea {
    /// The note's text.
    Editor,
    /// The editor's find bar.
    FindBar,
    Sidebar,
    /// The note's name in the title bar.
    Title,
    Switcher,
    #[default]
    Other,
}

#[derive(uniffi::Record, Clone, Copy, Debug, Default, PartialEq, Eq, Hash)]
pub struct Focus {
    pub area: FocusArea,
    /// The caret is in a Markdown table (the Table commands).
    pub in_table: bool,
}

impl From<FocusArea> for app::FocusArea {
    fn from(a: FocusArea) -> Self {
        match a {
            FocusArea::Editor => app::FocusArea::Editor,
            FocusArea::FindBar => app::FocusArea::FindBar,
            FocusArea::Sidebar => app::FocusArea::Sidebar,
            FocusArea::Title => app::FocusArea::Title,
            FocusArea::Switcher => app::FocusArea::Switcher,
            FocusArea::Other => app::FocusArea::Other,
        }
    }
}

impl From<Focus> for app::Focus {
    fn from(f: Focus) -> Self {
        app::Focus { area: f.area.into(), in_table: f.in_table }
    }
}

// ----- windows ---------------------------------------------------------------------

#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum WindowInput {
    /// It became the key window (a click, the native tab bar).
    Focused,
    /// The user closed it (its close button, the native tab's ×).
    Closed,
    /// Open a note (vault-relative or absolute path).
    Open { path: String, new_window: bool },
    /// A wiki link or Markdown link target: a note, an attachment, or a new note.
    OpenLink { target: String, new_window: bool },
    Back,
    Forward,
    /// The note's name was edited in the window's title.
    RenameNote { name: String },
    /// The user focused a block of the note (Focus In, a bullet's click, the
    /// path bar): its item's `line` (0-based) and that line's text,
    /// trimmed; `line: None`: the whole note again. Back returns to what
    /// the window showed before.
    Focus { line: Option<u32>, text: String },
}

impl From<WindowInput> for app::WindowInput {
    fn from(i: WindowInput) -> Self {
        use app::WindowInput as W;
        match i {
            WindowInput::Focused => W::Focused,
            WindowInput::Closed => W::Closed,
            WindowInput::Open { path, new_window } => W::Open { path, new_window },
            WindowInput::OpenLink { target, new_window } => W::OpenLink { target, new_window },
            WindowInput::Back => W::Back,
            WindowInput::Forward => W::Forward,
            WindowInput::RenameNote { name } => W::RenameNote(name),
            WindowInput::Focus { line, text } => W::Focus(line.map(|line| app::windows::FocusAnchor { line, text })),
        }
    }
}

// ----- the editor ------------------------------------------------------------------

/// From a note's editor. The protocol: when `NoteSnapshot.id` differs from
/// what the editor shows, it loads `Core::note_text`; when only `version`
/// grew, `Load` replaces the text and `Edit` applies `Core::note_edits`
/// (then sends `Applied`) if the version the editor last loaded, applied or
/// handed over with is `NoteSnapshot.edits_from` and it hasn't changed
/// since, else it sends `TextChanged` with its text and that version.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum EditorInput {
    /// The editor's whole text, derived from version `seen` of the core's
    /// (the last version it loaded or applied). Sent on autosave (600 ms
    /// after typing stops on the Mac), before the window shows another
    /// note or closes, and on quit.
    TextChanged { text: String, seen: u64 },
    /// The editor applied `version`'s edits.
    Applied { version: u64 },
    /// A banner button.
    Banner { action: BannerAction },
    /// Run a core command that works on the editor's selection (one whose
    /// context is `Editor`, e.g. `daily.extract-block`): when a menu, a key
    /// or `Snapshot.run_request` asks for it, with the editor's whole text
    /// (derived from version `seen`, as `TextChanged`) and its selection
    /// (UTF-16; `anchor == head` for a caret). The change comes back as an
    /// `Edit` version, maybe with a caret.
    Run { command: String, text: String, seen: u64, anchor: u32, head: u32 },
    /// Files or image data pasted or dropped on the editor. The core links
    /// a file of the vault where it is, copies one from elsewhere into the
    /// note's attachments folder (Settings), saves image bytes as `Pasted
    /// image <time>.<ext>`, and answers in `NoteSnapshot.attached` with
    /// `request` (any number the editor picks, unique per note): the text
    /// to insert where the paste or drop happened (one link per line:
    /// `[[Note]]`, `![[photo.jpg]]`; empty if nothing could be attached, a
    /// notice says why).
    Attach { request: u64, items: Vec<AttachItem> },
    /// The editor's selection settled (UTF-16 of its text; `anchor ==
    /// head` for a caret): send it when it stops moving (debounce ~300 ms)
    /// and when the editor shows a note, so agents can ask what the user
    /// selected (`app.state`). The core decides nothing by it.
    Select { anchor: u32, head: u32 },
}

/// One thing pasted or dropped on the editor.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum AttachItem {
    /// A file by its absolute path (Finder; a promised file written to a
    /// temporary folder: the core copies it before it answers).
    File { path: String },
    /// Image bytes (a pasted picture, dropped image data) and their
    /// extension (`png`).
    Image { bytes: Vec<u8>, ext: String },
}

impl From<AttachItem> for app::Attachment {
    fn from(i: AttachItem) -> Self {
        match i {
            AttachItem::File { path } => app::Attachment::File(path),
            AttachItem::Image { bytes, ext } => app::Attachment::Image { bytes, ext },
        }
    }
}

impl From<EditorInput> for app::EditorInput {
    fn from(i: EditorInput) -> Self {
        use app::EditorInput as E;
        match i {
            EditorInput::TextChanged { text, seen } => E::TextChanged { text, seen },
            EditorInput::Applied { version } => E::Applied { version },
            EditorInput::Banner { action } => E::Banner(action.into()),
            EditorInput::Run { command, text, seen, anchor, head } => E::Run { command, text, seen, anchor, head },
            EditorInput::Select { anchor, head } => E::Select { anchor, head },
            EditorInput::Attach { request, items } => {
                E::Attach { request, items: items.into_iter().map(Into::into).collect() }
            }
        }
    }
}

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum BannerAction {
    /// Conflict: open the other version.
    OpenOther,
    /// Conflict: take the other version's text (and trash the copy).
    UseOther,
    Dismiss,
    /// Deleted: write the note again.
    SaveAgain,
    /// Deleted: drop the unsaved text and close the note.
    Discard,
    /// Save failed: try again.
    Retry,
}

impl From<BannerAction> for app::BannerAction {
    fn from(a: BannerAction) -> Self {
        use app::BannerAction as B;
        match a {
            BannerAction::OpenOther => B::OpenOther,
            BannerAction::UseOther => B::UseOther,
            BannerAction::Dismiss => B::Dismiss,
            BannerAction::SaveAgain => B::SaveAgain,
            BannerAction::Discard => B::Discard,
            BannerAction::Retry => B::Retry,
        }
    }
}

impl From<app::BannerAction> for BannerAction {
    fn from(a: app::BannerAction) -> Self {
        use app::BannerAction as B;
        match a {
            B::OpenOther => BannerAction::OpenOther,
            B::UseOther => BannerAction::UseOther,
            B::Dismiss => BannerAction::Dismiss,
            B::SaveAgain => BannerAction::SaveAgain,
            B::Discard => BannerAction::Discard,
            B::Retry => BannerAction::Retry,
        }
    }
}

// ----- panes -----------------------------------------------------------------------

/// From the inspector, about one pane. Editing: the inspector shows
/// `Core::pane_document`'s text and sends what the user changes, saying
/// which `PaneDocument.version` it was made on; the core writes each change
/// into the file it is from (an embedded note: through its editor if a
/// window has it, else on disk, merged with what changed meanwhile; else
/// the pane's file) and the pane's version moves. When it does, fetch the
/// document: if its text is the inspector's, nothing to do; if not, and
/// the inspector has nothing unsent, take it (an edit that couldn't be
/// made comes back that way: one spanning an embed's edge (with a beep),
/// or one that met a change of the same lines (with a notice)); otherwise
/// send the inspector's text with the version it started from.
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum PaneInput {
    /// Exact edits of the document of version `seen` (UTF-16 ranges of its
    /// text, in order, not overlapping), e.g. a ticked box: `[ ]` → `[x]`
    /// is `{start: box + 1, end: box + 2, text: "x"}`. Send at once.
    Edit { seen: u64, edits: Vec<NoteEdit> },
    /// The inspector's whole text of the pane, derived from version `seen`
    /// (typing, debounced like the editor's autosave). An insertion on an
    /// embed's last line goes into the note; new lines after it, into the
    /// pane.
    TextChanged { text: String, seen: u64 },
    /// Pin (last among the pinned, unless it has an `order`) or unpin: the
    /// pane's frontmatter is rewritten.
    Pin { pinned: bool },
    /// Dragged before (or `after`) pane `target`: next to a pinned one, it
    /// is pinned there (the pinned panes' `order` numbered again); next to
    /// an unpinned one, it is unpinned.
    Move { target: u64, after: bool },
    /// The close button of an unpinned pane: its file goes to the Trash
    /// (pinned ones beep). A run's pane (`PaneItem.transient`): cancels the
    /// run while it runs, dismisses the pane once it ended.
    Close,
    /// A run's pane: stop the run (other panes: nothing).
    Cancel,
    /// Open its file as a note.
    Open { new_window: bool },
    SetCollapsed { collapsed: bool },
}

impl From<PaneInput> for app::PaneInput {
    fn from(i: PaneInput) -> Self {
        use app::PaneInput as P;
        let edit = |e: NoteEdit| app::merge::TextEdit { start: e.start, end: e.end, text: e.text };
        match i {
            PaneInput::Edit { seen, edits } => P::Edit { seen, edits: edits.into_iter().map(edit).collect() },
            PaneInput::TextChanged { text, seen } => P::TextChanged { text, seen },
            PaneInput::Pin { pinned } => P::Pin(pinned),
            PaneInput::Move { target, after } => P::Move { target: PaneId(target), after },
            PaneInput::Close => P::Close,
            PaneInput::Cancel => P::Cancel,
            PaneInput::Open { new_window } => P::Open { new_window },
            PaneInput::SetCollapsed { collapsed } => P::SetCollapsed(collapsed),
        }
    }
}

// ----- the sidebar -----------------------------------------------------------------

#[derive(uniffi::Enum, Clone, Debug, PartialEq)]
pub enum SidebarInput {
    /// A click: selects (`None`: clicked the empty area).
    Select { path: Option<String> },
    /// A double click, Return or ⌘↓: a note opens (⌘: in a new window), a
    /// folder opens or closes.
    Open { path: String, new_window: bool },
    /// The disclosure chevron.
    SetExpanded { path: String, expanded: bool },
    /// Context menu ▸ Rename.
    BeginRename { path: String },
    /// The name field ended with `name`.
    CommitRename { path: String, name: String },
    CancelRename,
    /// The divider was dragged to `width` (saved at the end of the drag).
    Resized { width: f64 },
    /// The split view showed or hid the sidebar.
    SetVisible { visible: bool },
}

impl From<SidebarInput> for app::SidebarInput {
    fn from(i: SidebarInput) -> Self {
        use app::SidebarInput as S;
        match i {
            SidebarInput::Select { path } => S::Select(path),
            SidebarInput::Open { path, new_window } => S::Open { path, new_window },
            SidebarInput::SetExpanded { path, expanded } => S::SetExpanded { path, expanded },
            SidebarInput::BeginRename { path } => S::BeginRename(path),
            SidebarInput::CommitRename { path, name } => S::CommitRename { path, name },
            SidebarInput::CancelRename => S::CancelRename,
            SidebarInput::Resized { width } => S::Resized(width),
            SidebarInput::SetVisible { visible } => S::SetVisible(visible),
        }
    }
}

// ----- files -----------------------------------------------------------------------

#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum FileInput {
    /// A new note: in `folder`, else where Settings ▸ New notes says.
    NewNote { folder: Option<String> },
    /// A new folder: in `folder`, else the vault's root.
    NewFolder { folder: Option<String> },
    /// Rename a note or folder; `name` is the display name (no extension).
    Rename { path: String, name: String },
    /// Move a note or folder to another path; links follow when asked.
    Move { from: String, to: String, update_links: bool },
    Trash { path: String },
    /// Reveal in Finder.
    Reveal { path: String },
    /// Add to Panes: the note beside every note, shown in the active
    /// window's inspector.
    AddToPanes { path: String },
}

impl From<FileInput> for app::FileInput {
    fn from(i: FileInput) -> Self {
        use app::FileInput as F;
        match i {
            FileInput::NewNote { folder } => F::NewNote { folder },
            FileInput::NewFolder { folder } => F::NewFolder { folder },
            FileInput::Rename { path, name } => F::Rename { path, name },
            FileInput::Move { from, to, update_links } => F::Move { from, to, update_links },
            FileInput::Trash { path } => F::Trash { path },
            FileInput::Reveal { path } => F::Reveal { path },
            FileInput::AddToPanes { path } => F::AddToPanes { path },
        }
    }
}

// ----- the switcher ----------------------------------------------------------------

#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum SwitcherKind {
    /// Quick Open.
    Notes,
    /// The command palette.
    Commands,
    /// Daily Note…: a day to open (rows' ids are `YYYY-MM-DD`).
    Days,
}

impl From<SwitcherKind> for app::SwitcherKind {
    fn from(k: SwitcherKind) -> Self {
        match k {
            SwitcherKind::Notes => app::SwitcherKind::Notes,
            SwitcherKind::Commands => app::SwitcherKind::Commands,
            SwitcherKind::Days => app::SwitcherKind::Days,
        }
    }
}

impl From<app::SwitcherKind> for SwitcherKind {
    fn from(k: app::SwitcherKind) -> Self {
        match k {
            app::SwitcherKind::Notes => SwitcherKind::Notes,
            app::SwitcherKind::Commands => SwitcherKind::Commands,
            app::SwitcherKind::Days => SwitcherKind::Days,
            // A panel like the palette's; `SwitcherSnapshot.prompt` says
            // which (a kind of its own would break the shells' switches).
            app::SwitcherKind::Skills | app::SwitcherKind::NewSkill => SwitcherKind::Commands,
        }
    }
}

/// The agents' panels (the palette's kind, `SwitcherSnapshot.prompt` for a
/// typed answer). Ask Agent… is no panel: `AgentInput::Draft`.
#[derive(uniffi::Enum, Clone, Copy, Debug, PartialEq, Eq, Hash)]
pub enum AgentPanel {
    /// Run Skill…: the skills of the folder (its own and those above).
    RunSkill,
    /// New Skill…: a name.
    NewSkill,
}

#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum SwitcherInput {
    /// Opens `kind`, or closes it if it is what's open.
    Open { kind: SwitcherKind },
    /// Opens an agents' panel working in `folder` (vault-relative or
    /// absolute; `""`: the vault), or in the active note's folder (`None`,
    /// as its command does: toggling).
    OpenAgent { panel: AgentPanel, folder: Option<String> },
    /// Search Notes for `folder` (only the notes under it; vault-relative
    /// or absolute) or the whole vault, by name or in the text.
    OpenSearch { folder: Option<String>, full_text: bool },
    Query { query: String },
    /// Search Notes: in the text (Full Text), or by name (Titles).
    FullText { on: bool },
    /// Search Notes: only in `SwitcherSnapshot.scope`, or every note.
    InFolder { on: bool },
    /// ↑ (-1) / ↓ (1).
    Move { delta: i32 },
    /// Return (⌘↩: `new_window`).
    Confirm { new_window: bool },
    /// A click on a row.
    Choose { index: u32, new_window: bool },
    /// Escape, a click outside.
    Close,
}

impl From<SwitcherInput> for app::SwitcherInput {
    fn from(i: SwitcherInput) -> Self {
        use app::SwitcherInput as S;
        match i {
            SwitcherInput::Open { kind } => S::Open(kind.into()),
            SwitcherInput::OpenAgent { panel, folder } => {
                let kind = match panel {
                    AgentPanel::RunSkill => app::SwitcherKind::Skills,
                    AgentPanel::NewSkill => app::SwitcherKind::NewSkill,
                };
                match folder {
                    Some(folder) => S::OpenIn { kind, folder },
                    None => S::Open(kind),
                }
            }
            SwitcherInput::OpenSearch { folder, full_text } => S::OpenSearch { folder, full_text },
            SwitcherInput::Query { query } => S::Query(query),
            SwitcherInput::FullText { on } => S::FullText(on),
            SwitcherInput::InFolder { on } => S::InFolder(on),
            SwitcherInput::Move { delta } => S::Move(delta),
            SwitcherInput::Confirm { new_window } => S::Confirm { new_window },
            SwitcherInput::Choose { index, new_window } => S::Choose { index: index as usize, new_window },
            SwitcherInput::Close => S::Close,
        }
    }
}

// ----- settings and keys -----------------------------------------------------------

/// Edits from the settings window (`konijn_app::SettingsEdit`).
#[derive(uniffi::Enum, Clone, Debug, PartialEq)]
pub enum SettingsEdit {
    /// "system" | "light" | "dark"
    Theme { theme: String },
    /// 0.5…2 (clamped).
    TextScale { scale: f64 },
    ReadableLineLength { on: bool },
    /// "editing" | "reading"
    DefaultView { view: String },
    AutoPair { on: bool },
    /// "tab" | "2" | "4"
    Indent { indent: String },
    /// "current" | "root"
    NewNoteLocation { location: String },
    /// "note" | "folder" | "subfolder"
    AttachmentLocation { location: String },
    AttachmentsFolder { folder: String },
    SerifHeadings { on: bool },
    /// Daily notes: their folder (vault-relative).
    DailyFolder { folder: String },
    /// Daily notes: the name's date pattern (`YYYY-MM-DD/YYYY-MM-DD`).
    DailyFormat { format: String },
    /// Daily notes: the note a new one copies (empty: none).
    DailyTemplate { template: String },
    /// The agent command: program and arguments with `{prompt}`,
    /// `{system}`, `{cwd}` placeholders; `None`: Claude Code's default.
    AgentCommand { command: Option<Vec<String>> },
    /// The permission mode runs start in (one of `PERMISSION_MODES`; any
    /// other: the default).
    AgentPermissionMode { mode: String },
    /// Remote access (MCP over HTTP) on or off.
    RemoteMcpEnabled { on: bool },
    /// Where it listens: an IP address (empty: 127.0.0.1).
    RemoteMcpAddress { address: String },
    /// Its port (0: any free one).
    RemoteMcpPort { port: u16 },
    /// Regenerate: a new token; the old one stops working at once.
    RemoteMcpNewToken,
}

impl From<SettingsEdit> for app::SettingsEdit {
    fn from(e: SettingsEdit) -> Self {
        use app::SettingsEdit as S;
        match e {
            SettingsEdit::Theme { theme } => S::Theme(theme),
            SettingsEdit::TextScale { scale } => S::TextScale(scale),
            SettingsEdit::ReadableLineLength { on } => S::ReadableLineLength(on),
            SettingsEdit::DefaultView { view } => S::DefaultView(view),
            SettingsEdit::AutoPair { on } => S::AutoPair(on),
            SettingsEdit::Indent { indent } => S::Indent(indent),
            SettingsEdit::NewNoteLocation { location } => S::NewNoteLocation(location),
            SettingsEdit::AttachmentLocation { location } => S::AttachmentLocation(location),
            SettingsEdit::AttachmentsFolder { folder } => S::AttachmentsFolder(folder),
            SettingsEdit::SerifHeadings { on } => S::SerifHeadings(on),
            SettingsEdit::DailyFolder { folder } => S::DailyFolder(folder),
            SettingsEdit::DailyFormat { format } => S::DailyFormat(format),
            SettingsEdit::DailyTemplate { template } => S::DailyTemplate(template),
            SettingsEdit::AgentCommand { command } => S::AgentCommand(command),
            SettingsEdit::AgentPermissionMode { mode } => S::AgentPermissionMode(mode),
            SettingsEdit::RemoteMcpEnabled { on } => S::RemoteMcpEnabled(on),
            SettingsEdit::RemoteMcpAddress { address } => S::RemoteMcpAddress(address),
            SettingsEdit::RemoteMcpPort { port } => S::RemoteMcpPort(port),
            SettingsEdit::RemoteMcpNewToken => S::RemoteMcpNewToken,
        }
    }
}

/// Settings ▸ Keyboard (`konijn_app::KeysEdit`).
#[derive(uniffi::Enum, Clone, Debug, PartialEq, Eq)]
pub enum KeysEdit {
    /// A command's shortcuts (normalized; unparsable ones dropped); `None`
    /// goes back to its defaults, an empty list means none.
    Set { command: String, keys: Option<Vec<String>> },
    /// Every command back to its defaults.
    ResetAll,
}

impl From<KeysEdit> for app::KeysEdit {
    fn from(e: KeysEdit) -> Self {
        match e {
            KeysEdit::Set { command, keys } => app::KeysEdit::Set { command, keys },
            KeysEdit::ResetAll => app::KeysEdit::ResetAll,
        }
    }
}
