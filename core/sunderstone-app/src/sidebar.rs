//! The sidebar: the vault's folders and notes (Swift
//! `SidebarViewController`; spec-app.md §3.2).
//!
//! The tree is the user's: a click only selects (a folder or a note); a
//! double click or Return opens a note or toggles a folder. Opening a note
//! elsewhere selects its row only when the row is already visible — the
//! tree never expands or scrolls by itself; Reveal in Sidebar does that.
//! Expanded folders and the selection survive rescans, and follow renames
//! and moves (here or on disk) by file identity.

use std::collections::{BTreeSet, HashMap};

use crate::capabilities::FileId;
use crate::model::Model;
use crate::paths::{self, is_under, parent};
use crate::vault::Node;
use crate::windows::OpenHow;
use crate::{Out, files, settings, windows};

#[derive(Debug, Default)]
pub struct Sidebar {
    /// Expanded folders, by path.
    pub expanded: BTreeSet<String>,
    /// Folder identity → path, as of the last tree (to follow moves).
    folder_ids: HashMap<FileId, String>,
    /// The selected row (a note or a folder).
    pub selected: Option<String>,
    selected_id: Option<FileId>,
    /// The active window's note (not necessarily selected).
    pub active: Option<String>,
    /// The row whose name is being edited.
    pub renaming: Option<String>,
    /// Asks the shell to scroll a row into view: (path, request number).
    pub reveal: Option<(String, u64)>,
    /// Bumped to ask the shell to put the keyboard in the sidebar.
    pub focus_requests: u64,
    /// Bumped on every change, so the rows are rebuilt only then.
    pub version: u64,
}

/// One visible row, in order.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct SidebarRow {
    pub path: String,
    pub name: String,
    pub depth: u32,
    pub folder: bool,
    pub expanded: bool,
    pub selected: bool,
    /// The active window's note.
    pub active: bool,
    pub renaming: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum SidebarInput {
    /// A click: selects (`None`: clicked the empty area).
    Select(Option<String>),
    /// A double click, Return or ⌘↓: a note opens (⌘: in a new window), a
    /// folder opens or closes.
    Open { path: String, new_window: bool },
    /// The disclosure chevron.
    SetExpanded { path: String, expanded: bool },
    /// Context menu ▸ Rename.
    BeginRename(String),
    /// The name field ended with `name`.
    CommitRename { path: String, name: String },
    CancelRename,
    /// The divider was dragged to `width` (saved at the end of the drag).
    Resized(f64),
    /// The split view showed or hid the sidebar.
    SetVisible(bool),
}

fn changed(model: &mut Model) {
    model.sidebar.version += 1;
}

fn find<'a>(nodes: &'a [Node], path: &str) -> Option<&'a Node> {
    for n in nodes {
        if n.path == path {
            return Some(n);
        }
        if n.folder && is_under(path, &n.path) {
            return find(&n.children, path);
        }
    }
    None
}

fn find_id(nodes: &[Node], id: FileId) -> Option<&Node> {
    nodes.iter().find_map(|n| if n.id == id { Some(n) } else if n.folder { find_id(&n.children, id) } else { None })
}

fn folder_ids(nodes: &[Node], out: &mut HashMap<FileId, String>) {
    for n in nodes.iter().filter(|n| n.folder) {
        out.insert(n.id, n.path.clone());
        folder_ids(&n.children, out);
    }
}

/// Every folder `path` is in is expanded (and the row exists).
fn visible(model: &Model, path: &str) -> bool {
    let Some(vault) = model.vault.as_ref() else { return false };
    if find(&vault.tree, path).is_none() {
        return false;
    }
    let mut dir = parent(path);
    while !dir.is_empty() {
        if !model.sidebar.expanded.contains(dir) {
            return false;
        }
        dir = parent(dir);
    }
    true
}

fn select(model: &mut Model, path: Option<&str>) {
    let id = path.and_then(|p| model.vault.as_ref().and_then(|v| find(&v.tree, p)).map(|n| n.id));
    model.sidebar.selected = path.map(str::to_string);
    model.sidebar.selected_id = id;
    changed(model);
}

/// Another vault: nothing expanded, nothing selected.
pub fn reset(model: &mut Model) {
    let version = model.sidebar.version;
    let focus = model.sidebar.focus_requests;
    model.sidebar = Sidebar { version: version + 1, focus_requests: focus, ..Sidebar::default() };
    if let Some(v) = model.vault.as_ref() {
        folder_ids(&v.tree, &mut model.sidebar.folder_ids);
    }
}

/// A new tree: expanded folders that moved (same identity, new path) stay
/// expanded; the selection follows its item, else the active note's row.
pub fn tree_changed(model: &mut Model, _old: &[Node]) {
    let Some(vault) = model.vault.as_ref() else { return };
    let mut now = HashMap::new();
    folder_ids(&vault.tree, &mut now);
    let sb = &mut model.sidebar;
    let mut expanded = sb.expanded.clone();
    for (id, path) in &now {
        if let Some(old) = sb.folder_ids.get(id)
            && old != path
            && sb.expanded.contains(old)
        {
            expanded.remove(old);
            expanded.insert(path.clone());
        }
    }
    sb.expanded = expanded;
    sb.folder_ids = now;
    let by_id = sb.selected_id.and_then(|id| find_id(&vault.tree, id)).map(|n| n.path.clone());
    let selection = match by_id {
        Some(p) => Some(p),
        None => sb.selected.clone().filter(|p| find(&vault.tree, p).is_some()),
    };
    let active = sb.active.clone();
    match selection {
        Some(p) => select(model, Some(&p)),
        None => match active.filter(|a| visible(model, a)) {
            Some(a) => select(model, Some(&a)),
            None => select(model, None),
        },
    }
}

/// The active window's note changed. Its row is selected if visible;
/// otherwise a selected note (which would look open) is deselected, a
/// selected folder stays. The tree neither expands nor scrolls.
pub fn set_active(model: &mut Model, path: Option<&str>) {
    if model.sidebar.active.as_deref() != path {
        model.sidebar.active = path.map(str::to_string);
        changed(model);
    }
    if let Some(p) = path
        && visible(model, p)
    {
        if model.sidebar.selected.as_deref() != Some(p) {
            select(model, Some(p));
        }
        return;
    }
    let selected_note = model.sidebar.selected.as_deref().is_some_and(|s| model.vault.as_ref().is_some_and(|v| !v.is_folder(s)));
    if selected_note {
        select(model, None);
    }
}

/// Show `path` in the tree: its folders open, it is selected and scrolled to.
pub fn reveal(model: &mut Model, path: &str) {
    let Some(vault) = model.vault.as_ref() else { return };
    if find(&vault.tree, path).is_none() {
        return;
    }
    let mut dir = parent(path);
    while !dir.is_empty() {
        model.sidebar.expanded.insert(dir.to_string());
        dir = parent(dir);
    }
    select(model, Some(path));
    let n = model.ids.serial();
    model.sidebar.reveal = Some((path.to_string(), n));
}

/// A new folder (or note) gets its name edited in place.
pub fn begin_rename(model: &mut Model, path: &str) {
    reveal(model, path);
    model.sidebar.renaming = Some(path.to_string());
    changed(model);
}

/// A rename or move: paths follow.
pub fn follow(model: &mut Model, from: &str, to: &str) {
    let sb = &mut model.sidebar;
    let expanded: BTreeSet<String> = sb.expanded.iter().map(|p| paths::remap(p, from, to).unwrap_or_else(|| p.clone())).collect();
    sb.expanded = expanded;
    for p in [&mut sb.selected, &mut sb.active, &mut sb.renaming].into_iter().flatten() {
        if let Some(moved) = paths::remap(p, from, to) {
            *p = moved;
        }
    }
    for p in sb.folder_ids.values_mut() {
        if let Some(moved) = paths::remap(p, from, to) {
            *p = moved;
        }
    }
    changed(model);
}

pub fn input(model: &mut Model, input: SidebarInput, out: &mut Out) {
    match input {
        SidebarInput::Select(path) => select(model, path.as_deref()),
        SidebarInput::Open { path, new_window } => {
            let Some(vault) = model.vault.as_ref() else { return };
            if vault.is_folder(&path) {
                let expanded = !model.sidebar.expanded.contains(&path);
                set_expanded(model, &path, expanded);
            } else if vault.index.note(&path).is_some() {
                let w = windows::ensure_window(model);
                windows::open(model, w, &path, OpenHow::new_window(new_window), out);
            }
        }
        SidebarInput::SetExpanded { path, expanded } => set_expanded(model, &path, expanded),
        SidebarInput::BeginRename(path) => begin_rename(model, &path),
        SidebarInput::CommitRename { path, name } => {
            model.sidebar.renaming = None;
            changed(model);
            let name = name.trim();
            let folder = model.vault.as_ref().is_some_and(|v| v.is_folder(&path));
            if !name.is_empty() && name != paths::display_name(&path, folder) {
                files::rename(model, &path, name, out);
            }
        }
        SidebarInput::CancelRename => {
            model.sidebar.renaming = None;
            changed(model);
        }
        SidebarInput::Resized(width) if width.is_finite() => {
            let width = width.clamp(180.0, 460.0);
            if model.state.sidebar_width != width {
                model.state.sidebar_width = width;
                settings::state_changed(model, out);
            }
        }
        SidebarInput::Resized(_) => {}
        SidebarInput::SetVisible(visible) => set_visible(model, visible, out),
    }
}

fn set_expanded(model: &mut Model, path: &str, expanded: bool) {
    let sb = &mut model.sidebar;
    let did = if expanded { sb.expanded.insert(path.to_string()) } else { sb.expanded.remove(path) };
    if did {
        changed(model);
    }
}

pub fn set_visible(model: &mut Model, visible: bool, out: &mut Out) {
    if model.state.sidebar_visible != visible {
        model.state.sidebar_visible = visible;
        changed(model);
        settings::state_changed(model, out);
    }
}

/// The visible rows, depth-first.
pub fn rows(model: &Model) -> Vec<SidebarRow> {
    let Some(vault) = model.vault.as_ref() else { return Vec::new() };
    let sb = &model.sidebar;
    let mut out = Vec::new();
    fn walk(nodes: &[Node], depth: u32, sb: &Sidebar, out: &mut Vec<SidebarRow>) {
        for n in nodes {
            let expanded = n.folder && sb.expanded.contains(&n.path);
            out.push(SidebarRow {
                path: n.path.clone(),
                name: n.name.clone(),
                depth,
                folder: n.folder,
                expanded,
                selected: sb.selected.as_deref() == Some(n.path.as_str()),
                active: sb.active.as_deref() == Some(n.path.as_str()),
                renaming: sb.renaming.as_deref() == Some(n.path.as_str()),
            });
            if expanded {
                walk(&n.children, depth + 1, sb, out);
            }
        }
    }
    walk(&vault.tree, 0, sb, &mut out);
    out
}
