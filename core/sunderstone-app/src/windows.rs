//! Windows: native windows (tabs of one window group on the Mac), each
//! showing at most one note and keeping its own Back and Forward (Swift
//! `MainWindowController+Tabs`, `NoteHistory`; spec-app.md §2.1.1, §2.5).
//!
//! * A note is open in one window at most: opening it again brings its
//!   window forward.
//! * Opening a note puts it in the active window; "in a new window" (⌘ on
//!   the Mac) and New Tab make a window right after the active one.
//! * Closing a window brings the one to its right forward (the left one at
//!   the end); closing the last one quits. Close Window closes the active
//!   window's native window, every tab of it (just the active window while
//!   the shell hasn't reported its groups).
//! * Windows follow renames and moves of their notes; trashing a note closes
//!   its windows (one stays).
//! * The windows' notes are kept per vault in state.json (`open_tabs`).
//! * The shell reports how the user arranged its windows
//!   ([`Event::WindowsArranged`](crate::Event::WindowsArranged): a tab
//!   dragged, Move Tab to New Window, Merge All Windows): `windows` follows
//!   (one native window's tabs after another's), and so do the saved tabs.
//!   Show Next Tab and Show Tab N stay within the active window's group; a
//!   new window joins the group of the one it is made after.

use std::sync::Arc;

use crate::ids::{NoteId, WindowId};
use crate::model::{self, Model, Reply};
use crate::notes::{self, Note};
use crate::paths::{self, is_under};
use crate::{Out, sidebar};
use crate::capabilities::{FsOp, FsOutput, LockOp, LockOutput, NoteFile};
use sunderstone_lock::{Hidden, Key, With};

/// The block a window shows alone (Focus In): its item's line (0-based)
/// and that line's text (trimmed) when it was focused, which finds it again
/// if lines above it came or went.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct FocusAnchor {
    pub line: u32,
    pub text: String,
}

impl FocusAnchor {
    /// The anchor of the item at `line` of `text`, if that line is one.
    pub fn of_line(text: &str, line: usize) -> Option<FocusAnchor> {
        let l = text.split('\n').nth(line)?;
        let t = l.trim_start();
        let item = t.starts_with(['-', '*', '+']) || t.split_once(['.', ')']).is_some_and(|(n, _)| !n.is_empty() && n.bytes().all(|b| b.is_ascii_digit()));
        item.then(|| FocusAnchor { line: line as u32, text: l.trim().to_string() })
    }
}

/// What a note opens on besides its top: a block (focused) or a place.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum FocusTarget {
    /// The block a Back or Forward step had.
    Anchor(FocusAnchor),
    /// `[[note#^id]]`: the block with that id (focused when it is an item,
    /// else the caret goes to it).
    Block(String),
    /// `[[note#Heading]]`: the caret goes to that heading.
    Heading(String),
}

/// Back and Forward: the notes opened, in order (vault-relative paths),
/// each with the block it focused, if any.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct History {
    paths: Vec<String>,
    focus: Vec<Option<FocusAnchor>>,
    /// -1: none.
    index: isize,
}

impl History {
    pub fn new() -> History {
        History { paths: Vec::new(), focus: Vec::new(), index: -1 }
    }

    pub fn paths(&self) -> &[String] {
        &self.paths
    }

    pub fn current(&self) -> Option<&str> {
        usize::try_from(self.index).ok().and_then(|i| self.paths.get(i)).map(String::as_str)
    }

    /// The current entry's focus.
    pub fn current_focus(&self) -> Option<&FocusAnchor> {
        usize::try_from(self.index).ok().and_then(|i| self.focus.get(i)).and_then(Option::as_ref)
    }

    /// A note was opened (not by Back or Forward): what was ahead is dropped.
    pub fn record(&mut self, path: &str) {
        self.record_focus(path, None);
    }

    /// A note was opened, or a block of it focused (`focus`), not by Back
    /// or Forward: what was ahead is dropped.
    pub fn record_focus(&mut self, path: &str, focus: Option<FocusAnchor>) {
        if self.current() == Some(path) && self.current_focus() == focus.as_ref() {
            return;
        }
        let keep = (self.index + 1).max(0) as usize;
        self.paths.truncate(keep);
        self.focus.truncate(keep);
        self.paths.push(path.to_string());
        self.focus.push(focus);
        self.index = self.paths.len() as isize - 1;
    }

    /// The note `d` steps back (-1) or forward (1) that still exists, which
    /// becomes the current one; `None` if there is none.
    pub fn step(&mut self, d: isize, exists: impl Fn(&str) -> bool) -> Option<String> {
        let mut i = self.index + d;
        while i >= 0 && (i as usize) < self.paths.len() {
            if exists(&self.paths[i as usize]) {
                self.index = i;
                return Some(self.paths[i as usize].clone());
            }
            i += d;
        }
        None
    }

    pub fn can_step(&self, d: isize, exists: impl Fn(&str) -> bool) -> bool {
        self.clone().step(d, exists).is_some()
    }

    /// A note or folder moved: entries for it (or under it) follow.
    pub fn remap(&mut self, from: &str, to: &str) {
        for p in &mut self.paths {
            if let Some(moved) = paths::remap(p, from, to) {
                *p = moved;
            }
        }
    }

    /// A note or folder is gone: its entries go; the last one left is current.
    pub fn remove(&mut self, path: &str) {
        let keep: Vec<bool> = self.paths.iter().map(|p| !is_under(p, path)).collect();
        let mut k = keep.iter();
        self.paths.retain(|_| *k.next().unwrap_or(&true));
        let mut k = keep.iter();
        self.focus.retain(|_| *k.next().unwrap_or(&true));
        self.index = self.paths.len() as isize - 1;
    }

    pub fn clear(&mut self) {
        *self = History::new();
    }
}

#[derive(Debug)]
pub struct Window {
    pub id: WindowId,
    /// The native window (tab group) it is a tab of, as the shell last
    /// reported (`0` until it does).
    pub group: u32,
    pub note: Option<NoteId>,
    pub history: History,
    /// A note being read to show here.
    pub pending: Option<PendingOpen>,
    /// Reading view (View ▸ Reading View).
    pub reading: bool,
    /// The note shown is new or empty: it shows in editing whatever
    /// `reading` says (a blank note in Reading view has nothing to click
    /// into). Set as each note shows, cleared by Reading View.
    pub fresh: bool,
    /// Bumped to ask the shell to start editing the note's name (F2, a new note).
    pub rename_requests: u64,
    /// Bumped to ask the shell to put the keyboard in the editor.
    pub focus_requests: u64,
    /// Bumped to ask the shell to show `pane_request` in the inspector
    /// (Add to Panes).
    pub pane_requests: u64,
    pub pane_request: Option<crate::ids::PaneId>,
    /// The block shown alone, if any (Focus In).
    pub focus: Option<FocusAnchor>,
    /// Bumped when the core sets `focus` (an open, Back, Forward, a link).
    pub focus_serial: u64,
}

impl Window {
    /// What the shell shows: Reading view, unless the note is new or empty.
    pub fn shows_reading(&self) -> bool {
        self.reading && !self.fresh
    }
}

#[derive(Debug)]
pub struct PendingOpen {
    generation: u64,
    path: String,
    how: OpenHow,
}

/// How a note opens.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct OpenHow {
    /// Recorded in Back / Forward (not when going back or forward).
    pub record: bool,
    /// In a new window right after this one (if this one shows a note).
    pub new_window: bool,
    /// Its name goes up for editing once it shows (a new note).
    pub rename: bool,
    pub caret: Option<u32>,
    /// The caret goes to the start of this line (1-based), also when the
    /// note is open already (`sunderstone://open?…&line=`).
    pub line: Option<u32>,
    /// The block it focuses, or the place the caret goes.
    pub focus: Option<FocusTarget>,
}

impl Default for OpenHow {
    fn default() -> Self {
        OpenHow { record: true, new_window: false, rename: false, caret: None, line: None, focus: None }
    }
}

impl OpenHow {
    pub fn new_window(new_window: bool) -> OpenHow {
        OpenHow { new_window, ..OpenHow::default() }
    }
}

/// Input about one window.
#[derive(Clone, Debug, PartialEq, Eq)]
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
    RenameNote(String),
    /// The user focused a block of the note (`None`: the whole note again):
    /// the shell shows it already; Back goes to what it showed before.
    Focus(Option<FocusAnchor>),
}

pub fn input(model: &mut Model, id: WindowId, input: WindowInput, out: &mut Out) {
    if index_of(model, id).is_none() {
        return;
    }
    match input {
        WindowInput::Focused => activate(model, id, out),
        WindowInput::Closed => close(model, id, out),
        WindowInput::Open { path, new_window } => {
            let Some(path) = model.vault.as_ref().and_then(|v| Some(v.index.spelled(&v.rel(&path)?).to_string())) else { return };
            open(model, id, &path, OpenHow::new_window(new_window), out);
        }
        WindowInput::OpenLink { target, new_window } => crate::files::open_link(model, id, &target, new_window, out),
        WindowInput::Back => step(model, id, -1, out),
        WindowInput::Forward => step(model, id, 1, out),
        WindowInput::RenameNote(name) => {
            let Some(path) = note_path(model, id) else { return };
            // An empty name keeps the old one.
            let name = name.trim();
            if name.is_empty() || name == paths::display_name(&path, false) {
                return;
            }
            crate::files::rename(model, &path, name, out);
        }
        WindowInput::Focus(anchor) => {
            let Some(path) = note_path(model, id) else { return };
            let Some(w) = get_mut(model, id) else { return };
            if w.focus == anchor {
                return;
            }
            w.history.record_focus(&path, anchor.clone());
            w.focus = anchor;
            w.focus_serial += 1;
        }
    }
}

// ----- finding ----------------------------------------------------------------

pub fn index_of(model: &Model, id: WindowId) -> Option<usize> {
    model.windows.iter().position(|w| w.id == id)
}

pub fn get_mut(model: &mut Model, id: WindowId) -> Option<&mut Window> {
    model.windows.iter_mut().find(|w| w.id == id)
}

pub fn active_window(model: &Model) -> Option<&Window> {
    model.active.and_then(|a| model.windows.iter().find(|w| w.id == a))
}

pub fn active_note(model: &Model) -> Option<NoteId> {
    active_window(model).and_then(|w| w.note)
}

/// The window showing note `id`.
pub fn window_of(model: &Model, id: NoteId) -> Option<WindowId> {
    model.windows.iter().find(|w| w.note == Some(id)).map(|w| w.id)
}

pub fn note_path(model: &Model, id: WindowId) -> Option<String> {
    let w = model.windows.iter().find(|w| w.id == id)?;
    notes::find(model, w.note?).map(|n| n.path.clone())
}

/// The active window's note's path.
pub fn active_path(model: &Model) -> Option<String> {
    model.active.and_then(|a| note_path(model, a))
}

/// The window showing `path` (of the open vault).
fn window_showing(model: &Model, path: &str) -> Option<WindowId> {
    let root = model.vault.as_ref()?.root.as_str();
    model.windows.iter().find(|w| w.note.and_then(|n| notes::find(model, n)).is_some_and(|n| n.root == root && n.path == path)).map(|w| w.id)
}

/// The window showing the note at `path` (of the open vault), and the note.
pub fn showing(model: &Model, path: &str) -> Option<(WindowId, NoteId)> {
    let w = window_showing(model, path)?;
    Some((w, model.windows.iter().find(|x| x.id == w)?.note?))
}

/// Some window is reading `path` to show it.
pub fn opening(model: &Model, path: &str) -> bool {
    model.windows.iter().any(|w| w.pending.as_ref().is_some_and(|p| p.path == path))
}

// ----- making and closing ---------------------------------------------------------

/// A new window right after `after` (at the end without one).
pub fn create(model: &mut Model, after: Option<WindowId>) -> WindowId {
    let id = model.ids.window();
    let at = after.and_then(|a| index_of(model, a)).map(|i| i + 1).unwrap_or(model.windows.len()).min(model.windows.len());
    // The group of the tab it goes after (or before, at the front).
    let group = at.checked_sub(1).or((!model.windows.is_empty()).then_some(0)).and_then(|i| model.windows.get(i)).map_or(0, |w| w.group);
    let w = Window {
        id,
        group,
        note: None,
        history: History::new(),
        pending: None,
        reading: model.settings.opens_in_reading(),
        fresh: false,
        rename_requests: 0,
        focus_requests: 0,
        pane_requests: 0,
        pane_request: None,
        focus: None,
        focus_serial: 0,
    };
    model.windows.insert(at, w);
    if model.active.is_none() {
        model.active = Some(id);
    }
    id
}

/// The active window, made if there is none.
pub fn ensure_window(model: &mut Model) -> WindowId {
    if let Some(w) = active_window(model) {
        return w.id;
    }
    if let Some(w) = model.windows.first() {
        let id = w.id;
        model.active = Some(id);
        return id;
    }
    let id = create(model, None);
    model.active = Some(id);
    id
}

/// Another vault opens: one window (the active one), no notes, no history.
pub fn reset(model: &mut Model, out: &mut Out) {
    let keep = ensure_window(model);
    model.windows.retain(|w| w.id == keep);
    if let Some(w) = model.windows.first_mut() {
        w.note = None;
        w.pending = None;
        w.history.clear();
    }
    model.active = Some(keep);
    notes::save_all(model, out);
}

/// The windows of the last launch.
pub fn restore(model: &mut Model, saved: &[String], chosen: usize, target: &str, out: &mut Out) {
    let first = ensure_window(model);
    let mut ids = vec![first];
    for _ in 1..saved.len() {
        let after = ids.last().copied();
        ids.push(create(model, after));
    }
    for (i, (w, path)) in ids.iter().zip(saved).enumerate() {
        let (path, how) = if i == chosen { (target, OpenHow::default()) } else { (path.as_str(), OpenHow { record: false, ..OpenHow::default() }) };
        open(model, *w, path, how, out);
    }
    if let Some(w) = ids.get(chosen) {
        model.active = Some(*w);
    }
}

/// New Tab: an empty window right after the active one, brought forward.
pub fn new_tab(model: &mut Model, out: &mut Out) {
    let after = model.active;
    let id = create(model, after);
    activate(model, id, out);
}

/// Close a window, a tab (the last one quits).
pub fn close(model: &mut Model, id: WindowId, out: &mut Out) {
    close_all(model, &[id], out);
}

/// File ▸ Close Window: the active window's native window, all of its
/// tabs; while the shell hasn't said how its windows are grouped
/// ([`Model::windows_grouped`]), just the active window. Closing the last
/// ones quits.
pub fn close_window(model: &mut Model, out: &mut Out) {
    let Some(active) = active_window(model) else { return model::quit(model, out) };
    let (id, group) = (active.id, active.group);
    let ids: Vec<WindowId> =
        if model.windows_grouped { model.windows.iter().filter(|w| w.group == group).map(|w| w.id).collect() } else { vec![id] };
    close_all(model, &ids, out);
}

/// Close windows `ids` (the last ones quit): their notes finish saving in
/// the background; if the active one closes, the tab to its right in its
/// group comes forward, else the one to its left, else (its whole group
/// closed) the window after it.
fn close_all(model: &mut Model, ids: &[WindowId], out: &mut Out) {
    let active = model.active.and_then(|a| index_of(model, a).map(|i| (i, model.windows[i].group)));
    let closing_active = model.active.is_some_and(|a| ids.contains(&a));
    // Where the active window was, among the windows that stay.
    let at = active.map_or(0, |(i, _)| model.windows[..i].iter().filter(|w| !ids.contains(&w.id)).count());
    let mut closed = Vec::new();
    let mut i = 0;
    while i < model.windows.len() {
        if ids.contains(&model.windows[i].id) {
            closed.push(model.windows.remove(i));
        } else {
            i += 1;
        }
    }
    if closed.is_empty() {
        return;
    }
    for w in &closed {
        if let Some(note) = w.note {
            notes::kick(model, note, out);
        }
        if model.switcher.as_ref().is_some_and(|s| s.window == Some(w.id)) {
            model.switcher = None;
        }
    }
    if model.windows.is_empty() {
        model.active = None;
        return model::quit(model, out);
    }
    if closing_active && let Some((_, group)) = active {
        let same = |j: &usize| model.windows.get(*j).is_some_and(|x| x.group == group);
        let j = Some(at).filter(same).or(at.checked_sub(1).filter(same)).unwrap_or(at.min(model.windows.len() - 1));
        let next = model.windows[j].id;
        model.active = None;
        activate(model, next, out);
    }
    save_tabs(model, out);
}

/// The shell's windows as the user arranged them: each group is one native
/// window's tabs, in order. Windows it doesn't list (made since it looked)
/// keep their place after the window they followed. The saved tabs follow.
pub fn arranged(model: &mut Model, groups: Vec<Vec<WindowId>>, out: &mut Out) {
    let mut order: Vec<(WindowId, u32)> = Vec::new();
    for (g, ids) in groups.into_iter().enumerate() {
        let g = u32::try_from(g).unwrap_or(u32::MAX);
        for id in ids {
            if index_of(model, id).is_some() && !order.iter().any(|(o, _)| *o == id) {
                order.push((id, g));
            }
        }
    }
    if order.is_empty() {
        return;
    }
    model.windows_grouped = true;
    let old: Vec<WindowId> = model.windows.iter().map(|w| w.id).collect();
    for (i, id) in old.iter().enumerate() {
        if order.iter().any(|(o, _)| o == id) {
            continue;
        }
        let after = old[..i].iter().rev().find_map(|l| order.iter().position(|(o, _)| o == l));
        match after {
            Some(p) => order.insert(p + 1, (*id, order[p].1)),
            None => order.insert(0, (*id, order[0].1)),
        }
    }
    let mut left = std::mem::take(&mut model.windows);
    for (id, group) in order {
        if let Some(i) = left.iter().position(|w| w.id == id) {
            let mut w = left.remove(i);
            w.group = group;
            model.windows.push(w);
        }
    }
    model.windows.extend(left);
    save_tabs(model, out);
}

/// The windows in the active window's group (its native window's tabs), in order.
pub fn tabs(model: &Model) -> Vec<WindowId> {
    let Some(group) = active_window(model).map(|w| w.group) else { return Vec::new() };
    model.windows.iter().filter(|w| w.group == group).map(|w| w.id).collect()
}

/// The note `id` is gone (deleted, discarded, trashed): its window closes,
/// unless it is the only one, which then shows nothing.
pub fn note_gone(model: &mut Model, id: NoteId, out: &mut Out) {
    if let Some(note) = notes::find_mut(model, id) {
        note.discarded = true;
    }
    let Some(w) = window_of(model, id) else { return };
    if model.windows.len() > 1 {
        return close(model, w, out);
    }
    if let Some(win) = get_mut(model, w) {
        win.note = None;
    }
    if model.active == Some(w) {
        sidebar::set_active(model, None);
    }
    save_tabs(model, out);
}

// ----- choosing -------------------------------------------------------------------

/// Bring window `id` forward: its note may have changed while in the back.
pub fn activate(model: &mut Model, id: WindowId, out: &mut Out) {
    if index_of(model, id).is_none() {
        return;
    }
    if model.active != Some(id) {
        model.active = Some(id);
        if model.switcher.as_ref().is_some_and(|s| s.window != Some(id)) {
            model.switcher = None;
        }
    }
    if let Some(note) = active_note(model) {
        notes::check(model, note, out);
    }
    let path = active_path(model);
    sidebar::set_active(model, path.as_deref());
    save_tabs(model, out);
}

/// Show Next (1) / Previous (-1) Tab, in the active window's group.
pub fn cycle(model: &mut Model, d: isize, out: &mut Out) {
    let tabs = tabs(model);
    let n = tabs.len();
    if n < 2 {
        return;
    }
    let i = model.active.and_then(|a| tabs.iter().position(|t| *t == a)).unwrap_or(0) as isize;
    let next = (i + d).rem_euclid(n as isize) as usize;
    activate(model, tabs[next], out);
}

/// ⌥⌘1…⌥⌘8: that tab of the active window's group; ⌥⌘9: the last.
pub fn select_number(model: &mut Model, n: usize, out: &mut Out) {
    let tabs = tabs(model);
    let count = tabs.len();
    if count < 2 || n == 0 {
        return;
    }
    let i = if n == 9 { count - 1 } else { n - 1 };
    if let Some(id) = tabs.get(i).copied() {
        activate(model, id, out);
    }
}

// ----- opening notes --------------------------------------------------------------

/// Open the note at `path` (vault-relative): in its window if it has one,
/// else in window `target` (or a new one after it).
pub fn open(model: &mut Model, target: WindowId, path: &str, how: OpenHow, out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    if path.is_empty() || index_of(model, target).is_none() {
        return;
    }
    if let Some(shown) = window_showing(model, path) {
        if shown != target || model.active != Some(target) {
            activate(model, shown, out);
        }
        if shown == target {
            shown_here(model, target, path, &how, out);
        }
        return put_line(model, shown, how.line, out);
    }
    let mut target = target;
    if how.new_window && model.windows.iter().any(|w| w.id == target && w.note.is_some()) {
        target = create(model, Some(target));
        activate(model, target, out);
    }
    // A note still finishing its save in the background comes back as it is.
    let detached = model
        .notes
        .iter()
        .find(|n| n.root == root && n.path == path && !n.discarded && !n.missing && window_of(model, n.id).is_none())
        .map(|n| n.id);
    if let Some(id) = detached {
        if let Some(note) = notes::find_mut(model, id) {
            note.reload();
        }
        attach_existing(model, target, id, out);
        shown_here(model, target, path, &how, out);
        return put_line(model, target, how.line, out);
    }
    let generation = model.ids.serial();
    let Some(w) = get_mut(model, target) else { return };
    w.pending = Some(PendingOpen { generation, path: path.to_string(), how });
    let abs = paths::join(&root, path);
    out.fs(FsOp::Read { path: abs }, move |o| Reply::Opened { window: target, generation, out: o });
}

/// The note `path` names (vault-relative): `path` is vault-relative or
/// absolute, `.md` optional, or a note's name as a link has it. A note
/// not scanned yet (an agent just wrote it) counts when its name is a
/// note's: the read says. `None` for a folder or anything else; what
/// opens notes from outside (`sunderstone://open`, `note.open`) asks this.
pub fn note_at(model: &Model, path: &str) -> Option<String> {
    let vault = model.vault.as_ref()?;
    let rel = vault.rel(path.trim())?;
    if rel.is_empty() || vault.is_folder(&rel) {
        return None;
    }
    if vault.index.has_file(&rel) || model.panes.knows(&rel) {
        return Some(rel);
    }
    if let Some(n) = vault.index.resolve_note(&rel) {
        return Some(n.path.clone());
    }
    paths::is_note(paths::file_name(&rel)).then_some(rel)
}

/// `sunderstone://open?path=…&line=…`: the note at `path` ([`note_at`]; nothing
/// for what isn't one) in the active window, the caret at the start of
/// `line` (1-based).
pub fn open_location(model: &mut Model, path: &str, line: Option<u32>, out: &mut Out) {
    let Some(rel) = note_at(model, path) else { return };
    let w = ensure_window(model);
    open(model, w, &rel, OpenHow { line, ..OpenHow::default() }, out);
}

/// The line (0-based) of the heading named `name` (case aside), if any.
fn heading_line(text: &str, name: &str) -> Option<usize> {
    let want = name.trim().to_lowercase();
    text.split('\n').position(|l| {
        let t = l.trim_start_matches('#');
        t.len() < l.len() && l.len() - t.len() <= 6 && t.starts_with(' ') && t.trim().trim_end_matches('#').trim().to_lowercase() == want
    })
}

/// The UTF-16 offset where line `line` (1-based) starts; past the last
/// line, the end.
pub fn line_offset(text: &str, line: u32) -> u32 {
    let mut at = 0usize;
    for (i, l) in text.split('\n').enumerate() {
        if i + 1 >= line as usize {
            return u32::try_from(at).unwrap_or(u32::MAX);
        }
        at += paths::utf16_len(l) + 1;
    }
    u32::try_from(paths::utf16_len(text)).unwrap_or(u32::MAX)
}

/// The caret of window `window`'s note to the start of `line`.
fn put_line(model: &mut Model, window: WindowId, line: Option<u32>, out: &mut Out) {
    let Some(line) = line else { return };
    let Some(id) = model.windows.iter().find(|w| w.id == window).and_then(|w| w.note) else { return };
    let Some(text) = notes::find(model, id).filter(|n| !n.is_closed()).map(|n| (*n.text).clone()) else { return };
    let caret = line_offset(&text, line);
    notes::edit(model, id, text, Some(caret), out);
}

/// The read for an open came back.
pub fn opened(model: &mut Model, window: WindowId, generation: u64, answer: FsOutput, out: &mut Out) {
    let Some(w) = get_mut(model, window) else { return };
    if w.pending.as_ref().is_none_or(|p| p.generation != generation) {
        return;
    }
    let Some(pending) = w.pending.take() else { return };
    // A read error does nothing (Swift: the note doesn't open).
    let FsOutput::Read(file) = answer else { return };
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    if let Some(shown) = window_showing(model, &pending.path) {
        // It opened elsewhere meanwhile.
        return activate(model, shown, out);
    }
    // A private note opened before: its text comes with it, not after it.
    if let (Some(p), Some(key)) = (sunderstone_lock::parts(&file.text), model.open_keys.get(&pending.path)) {
        let op = LockOp::Open { block: p.block.to_string(), with: With::Key(key.clone()) };
        if let Some(w) = get_mut(model, window) {
            w.pending = Some(pending);
        }
        return out.lock(op, move |o| Reply::OpenedPrivate { window, generation, file: Box::new(file), out: o });
    }
    show(model, window, &root, &pending, file, None, out);
}

/// The private note `window` waits for was opened with the key it had.
pub fn opened_private(model: &mut Model, window: WindowId, generation: u64, file: NoteFile, answer: LockOutput, out: &mut Out) {
    let Some(w) = get_mut(model, window) else { return };
    let Some(pending) = w.pending.take_if(|p| p.generation == generation) else { return };
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    if let Some(shown) = window_showing(model, &pending.path) {
        return activate(model, shown, out);
    }
    // Closed meanwhile, or encrypted anew elsewhere: it shows closed.
    let text = match answer {
        LockOutput::Opened { text, key } if model.open_keys.get(&pending.path).is_some() => Some((text, key)),
        _ => None,
    };
    show(model, window, &root, &pending, file, text, out);
}

/// The note read for `pending` in `window`; a private one with its text if
/// that is known.
fn show(model: &mut Model, window: WindowId, root: &str, pending: &PendingOpen, file: NoteFile, text: Option<(Hidden, Key)>, out: &mut Out) {
    let id = model.ids.note();
    let mut note = Note::new(id, root, &pending.path, file, None);
    if let Some((text, key)) = text {
        note.opened(text.as_str(), key);
        note.reload();
    }
    if !note.is_closed() {
        note.content.caret = pending.how.caret.or_else(|| pending.how.line.map(|l| line_offset(&note.text, l)));
    }
    model.notes.push(note);
    crate::locks::keep(model, id);
    attach_existing(model, window, id, out);
    shown_here(model, window, &pending.path, &pending.how, out);
}

/// Window `window` shows note `id` now; the note it showed keeps saving in
/// the background.
fn attach_existing(model: &mut Model, window: WindowId, id: NoteId, out: &mut Out) {
    let Some(w) = get_mut(model, window) else { return };
    let old = w.note.replace(id);
    w.pending = None;
    if let Some(old) = old.filter(|o| *o != id) {
        notes::kick(model, old, out);
    }
}

/// What follows showing `path` in `window`: the block it focuses (or the
/// place the caret goes), history, focus, the sidebar, state.
fn shown_here(model: &mut Model, window: WindowId, path: &str, how: &OpenHow, out: &mut Out) {
    let note = model.windows.iter().find(|w| w.id == window).and_then(|w| w.note);
    let shown = note.and_then(|n| notes::find(model, n));
    let (text, closed) = (shown.map(|n| n.text.clone()), shown.is_some_and(Note::is_closed));
    let mut caret_line: Option<usize> = None;
    let focus = match (&how.focus, &text) {
        (Some(FocusTarget::Anchor(a)), _) => Some(a.clone()),
        (Some(FocusTarget::Block(id)), Some(t)) => match crate::blocks::find_id(t, id) {
            Some(l) => FocusAnchor::of_line(t, l).or_else(|| {
                caret_line = Some(l);
                None
            }),
            None => None,
        },
        (Some(FocusTarget::Heading(h)), Some(t)) => {
            caret_line = heading_line(t, h);
            None
        }
        _ => None,
    };
    let fresh = how.rename || !closed && text.as_ref().is_some_and(|t| t.trim().is_empty());
    if let Some(w) = get_mut(model, window) {
        w.fresh = fresh;
        if how.record {
            w.history.record_focus(path, focus.clone());
        }
        if w.focus != focus || focus.is_some() {
            w.focus = focus;
            w.focus_serial += 1;
        }
        w.focus_requests += 1;
        if how.rename {
            w.rename_requests += 1;
        }
    }
    if let (Some(l), Some(n), Some(t)) = (caret_line, note, text) {
        let caret = line_offset(&t, l as u32 + 1);
        notes::edit(model, n, (*t).clone(), Some(caret), out);
    }
    if model.active == Some(window) {
        sidebar::set_active(model, Some(path));
    }
    save_tabs(model, out);
}

/// Back (-1) or Forward (1) in window `id`.
pub fn step(model: &mut Model, id: WindowId, d: isize, out: &mut Out) {
    let Some(vault) = model.vault.as_ref() else { return };
    let index = vault.index.clone();
    let panes: Vec<String> = model.panes.list.iter().map(|p| p.path.clone()).collect();
    let Some(w) = get_mut(model, id) else { return };
    if let Some(path) = w.history.step(d, |p| index.has_file(p) || panes.iter().any(|x| x == p)) {
        let focus = w.history.current_focus().cloned().map(FocusTarget::Anchor);
        open(model, id, &path, OpenHow { record: false, focus, ..OpenHow::default() }, out);
    }
}

pub fn can_step(model: &Model, id: WindowId, d: isize) -> bool {
    let (Some(vault), Some(w)) = (model.vault.as_ref(), model.windows.iter().find(|w| w.id == id)) else { return false };
    w.history.can_step(d, |p| vault.index.has_file(p) || model.panes.list.iter().any(|x| x.path == p))
}

// ----- following the disk ----------------------------------------------------------

/// `from` (a note, or a folder of them) is now `to`: notes, windows,
/// history and the sidebar follow.
pub fn follow(model: &mut Model, from: &str, to: &str, out: &mut Out) {
    let root = model.vault.as_ref().map(|v| v.root.clone()).unwrap_or_default();
    for note in model.notes.iter_mut().filter(|n| n.root == root) {
        if let Some(p) = paths::remap(&note.path, from, to) {
            note.path = p;
        }
        if let Some(notes::Issue::Conflict { copy }) = &mut note.issue
            && let Some(p) = paths::remap(copy, from, to)
        {
            *copy = p;
        }
    }
    for w in &mut model.windows {
        w.history.remap(from, to);
        if let Some(p) = w.pending.as_mut()
            && let Some(moved) = paths::remap(&p.path, from, to)
        {
            p.path = moved;
        }
    }
    sidebar::follow(model, from, to);
    if model.recent_notes.iter().any(|p| paths::remap(p, from, to).is_some()) {
        let list = Arc::make_mut(&mut model.recent_notes);
        for p in list.iter_mut() {
            if let Some(moved) = paths::remap(p, from, to) {
                *p = moved;
            }
        }
        let mut seen = std::collections::HashSet::new();
        list.retain(|p| seen.insert(p.clone()));
        if save_recent(model, &root) {
            crate::settings::state_changed(model, out);
        }
    }
    model.open_keys.moved(from, to);
    if model.corpus.has_under(from) {
        Arc::make_mut(&mut model.corpus).moved(from, to);
    }
    let path = active_path(model);
    sidebar::set_active(model, path.as_deref());
    save_tabs(model, out);
}

/// `path` went to the Trash: its notes close, its windows close (one
/// stays, and goes back in its history, or to the first note).
pub fn trashed(model: &mut Model, path: &str, out: &mut Out) {
    let root = model.vault.as_ref().map(|v| v.root.clone()).unwrap_or_default();
    let gone: Vec<NoteId> = model.notes.iter().filter(|n| n.root == root && is_under(&n.path, path)).map(|n| n.id).collect();
    for note in model.notes.iter_mut().filter(|n| gone.contains(&n.id)) {
        note.discarded = true;
        note.frozen = false;
    }
    model.open_keys.removed(path);
    for w in &mut model.windows {
        w.history.remove(path);
    }
    let showing: Vec<WindowId> = model.windows.iter().filter(|w| w.note.is_some_and(|n| gone.contains(&n))).map(|w| w.id).collect();
    for w in showing.iter().rev() {
        if model.windows.len() > 1 {
            close(model, *w, out);
        }
    }
    let left: Vec<WindowId> = model.windows.iter().filter(|w| w.note.is_some_and(|n| gone.contains(&n))).map(|w| w.id).collect();
    for w in left {
        let back = model.windows.iter().find(|x| x.id == w).and_then(|x| x.history.current().map(str::to_string));
        if let Some(win) = get_mut(model, w) {
            win.note = None;
        }
        match back.or_else(|| model.vault.as_ref().and_then(|v| v.first_note())) {
            Some(p) if model.windows.iter().any(|x| x.id == w && x.history.current() == Some(p.as_str())) => {
                open(model, w, &p, OpenHow { record: false, ..OpenHow::default() }, out)
            }
            Some(p) => open(model, w, &p, OpenHow::default(), out),
            None => {
                if model.active == Some(w) {
                    sidebar::set_active(model, None);
                }
            }
        }
    }
    save_tabs(model, out);
}

/// The windows' notes and the active one's, for the next launch.
pub fn save_tabs(model: &mut Model, out: &mut Out) {
    let Some(root) = model.vault.as_ref().map(|v| v.root.clone()) else { return };
    let tabs: Vec<String> = model
        .windows
        .iter()
        .filter_map(|w| w.note.and_then(|n| notes::find(model, n)))
        .map(|n| paths::join(&root, &n.path))
        .collect();
    let mut changed = model.state.set_tabs(tabs, &root);
    if let Some(path) = active_path(model) {
        changed |= model.state.set_last_note(&paths::join(&root, &path), &root);
        if model.recent_notes.first() != Some(&path) {
            let list = Arc::make_mut(&mut model.recent_notes);
            list.retain(|p| *p != path);
            list.insert(0, path);
            list.truncate(crate::search::RECENT_LIMIT);
            changed |= save_recent(model, &root);
        }
    }
    if changed {
        crate::settings::state_changed(model, out);
    }
}

/// The recent notes into state.json; false if that changes nothing.
fn save_recent(model: &mut Model, root: &str) -> bool {
    let list = model.recent_notes.iter().map(|p| paths::join(root, p)).collect();
    model.state.set_recent_notes(list, root)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn note_history_goes_back_and_forward() {
        let (a, b, c) = ("a.md", "b.md", "F/c.md");
        let mut h = History::new();
        h.record(a);
        h.record(b);
        h.record(c);
        assert_eq!(h.step(-1, |_| true).as_deref(), Some(b));
        assert!(h.can_step(1, |_| true));
        // Opening another note drops what was ahead.
        h.record(a);
        assert_eq!(h.paths(), [a, b, a]);
        assert!(!h.can_step(1, |_| true));
        // Gone notes are skipped; a moved folder takes its notes along.
        assert_eq!(h.step(-1, |p| p != b).as_deref(), Some(a));
        assert_eq!(h.index, 0);
        h.record(c);
        h.remap("F", "G");
        assert_eq!(h.current(), Some("G/c.md"));
        h.remove("G");
        assert_eq!(h.current(), Some(a));
        h.clear();
        assert_eq!(h.current(), None);
        assert_eq!(h.step(-1, |_| true), None);
    }

    #[test]
    fn history_keeps_the_focused_block() {
        let anchor = |line: u32| FocusAnchor { line, text: format!("- {line}") };
        let mut h = History::new();
        h.record("a.md");
        h.record_focus("a.md", Some(anchor(2)));
        h.record_focus("a.md", Some(anchor(2)));
        h.record_focus("a.md", Some(anchor(5)));
        assert_eq!(h.paths(), ["a.md", "a.md", "a.md"]);
        assert_eq!(h.step(-1, |_| true).as_deref(), Some("a.md"));
        assert_eq!(h.current_focus(), Some(&anchor(2)));
        assert_eq!(h.step(-1, |_| true).as_deref(), Some("a.md"));
        assert_eq!(h.current_focus(), None);
        h.record("b.md");
        h.remove("a.md");
        assert_eq!((h.current(), h.current_focus()), (Some("b.md"), None));
        assert_eq!(FocusAnchor::of_line("x\n\t- [ ] item \n2. two", 1), Some(FocusAnchor { line: 1, text: "- [ ] item".into() }));
        assert_eq!(FocusAnchor::of_line("x\n2. two", 1).map(|a| a.text), Some("2. two".into()));
        assert_eq!(FocusAnchor::of_line("x\ny", 1), None);
        assert_eq!(heading_line("a\n## Plan #\n", "plan"), Some(1));
    }
}
