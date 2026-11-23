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
    /// Saving before the app ends.
    pub quitting: bool,
    /// How many panes the vault has (`Core::panes`).
    pub pane_count: u32,
    /// Moves when a pane came, went, or changed (its frontmatter, its
    /// collapsed state, its document's version).
    pub panes_version: u64,
    /// The last agent run a `konijn://agent` link asked for. Agents don't
    /// run in the app yet: say so once per `serial`.
    pub agent_request: Option<AgentRequest>,
}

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
    /// Grows with every request (run it once per number).
    pub serial: u64,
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
    /// The panes its inspector shows (ids of `Core::panes`), in order: the
    /// vault's, and those of the folders its note is in.
    pub panes: Vec<u64>,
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
    settings: Tracker<usize>,
    panes: Tracker<usize>,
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
        windows: view.windows.iter().map(window).collect(),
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
        }),
        notice_count: u32_of(view.notices.len()),
        notices_version: t.notices.version(list_key(&view.notices)),
        commands_version: t.commands.version(list_key(&view.commands)),
        keys_version: t.keys.version(addr(&view.keys)),
        settings_version: t.settings.version(addr(&view.settings)),
        run_request: view.run_request.as_ref().map(|(c, n)| RunRequest { command: c.clone(), serial: *n }),
        quitting: view.quitting,
        pane_count: u32_of(view.panes.len()),
        panes_version: t.panes.version(list_key(&view.panes)),
        agent_request: view.agent_request.as_ref().map(|a| AgentRequest {
            url: a.url.clone(),
            skill: a.skill.clone(),
            prompt: a.prompt.clone(),
            serial: a.serial,
        }),
    }
}

fn window(w: &app::view::WindowView) -> WindowSnapshot {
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
        panes: w.panes.iter().map(|p| p.0).collect(),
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
    SwitcherRow { id: r.id.clone(), title: r.title.clone(), subtitle: r.subtitle.clone(), detail: r.detail.clone() }
}

pub(crate) fn notice(n: &app::notices::Notice) -> NoticeItem {
    NoticeItem { id: n.id.0, text: n.text.clone(), symbol: n.symbol.clone() }
}

pub(crate) fn command(c: &app::view::CommandView) -> CommandItem {
    CommandItem {
        id: c.id.to_string(),
        name: c.name.to_string(),
        title: c.title.to_string(),
        category: c.category.to_string(),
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

pub(crate) fn settings(s: &app::settings::Settings) -> SettingsSnapshot {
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
    }
}
