//! The window content: file sidebar + editor.

use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::Duration;

use gpui::{
    App, AppContext, ClickEvent, Context, Entity, FocusHandle, Focusable, InteractiveElement, IntoElement,
    KeyBinding, MouseButton, MouseDownEvent, MouseMoveEvent, ParentElement, PathPromptOptions, Pixels, Render,
    SharedString, StatefulInteractiveElement, Styled, Subscription, Window, div, prelude::FluentBuilder, px,
};
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::component::{ActiveTheme as _, Sizable as _, h_flex, v_flex};

use crate::disk;
use crate::editor::{DiskStatus, Editor, EditorEvent, Mode};
use crate::sync::{Signal, VaultWatcher};
use crate::sidebar::Sidebar;
use crate::state::AppState;
use crate::vault::{Vault, VaultIndex};

gpui_kit::actions!(
    workspace,
    [
        NewNote,
        NewFolder,
        OpenFolder,
        QuickOpen,
        CommandPalette,
        ToggleSidebar,
        ToggleReadingView,
        GoBack,
        GoForward,
        RenameNote,
        DeleteNote,
        RevealInFinder,
        Save
    ]
);

pub fn init(cx: &mut App) {
    cx.bind_keys([
        KeyBinding::new("cmd-n", NewNote, None),
        KeyBinding::new("cmd-shift-o", OpenFolder, None),
        KeyBinding::new("cmd-o", QuickOpen, None),
        KeyBinding::new("cmd-\\", ToggleSidebar, None),
        KeyBinding::new("ctrl-cmd-s", ToggleSidebar, None),
        KeyBinding::new("cmd-shift-n", NewFolder, None),
        KeyBinding::new("cmd-s", Save, None),
        KeyBinding::new("cmd-p", CommandPalette, None),
        KeyBinding::new("cmd-shift-p", CommandPalette, None),
        KeyBinding::new("cmd-shift-e", ToggleReadingView, None),
        KeyBinding::new("cmd-[", GoBack, None),
        KeyBinding::new("cmd-]", GoForward, None),
        KeyBinding::new("cmd-alt-left", GoBack, None),
        KeyBinding::new("cmd-alt-right", GoForward, None),
        KeyBinding::new("f2", RenameNote, None),
        KeyBinding::new("escape", CloseSwitcher, Some("Switcher")),
        KeyBinding::new("up", SwitcherUp, Some("Switcher")),
        KeyBinding::new("down", SwitcherDown, Some("Switcher")),
    ]);
}

gpui_kit::actions!(switcher, [CloseSwitcher, SwitcherUp, SwitcherDown]);

/// What the picker (⌘O notes, ⌘P commands) is listing.
enum PickerKind {
    Notes,
    Commands(Vec<(SharedString, SharedString, Box<dyn gpui::Action>)>),
}

struct Switcher {
    input: Entity<InputState>,
    selected: usize,
    kind: PickerKind,
    _subscription: Subscription,
}

enum PickerTarget {
    Note(PathBuf),
    Command(usize),
}

struct PickerRow {
    title: String,
    detail: String,
    target: PickerTarget,
}

/// The main window's workspace, so other windows (Settings) can reach it.
pub struct MainWindow {
    pub window: gpui::AnyWindowHandle,
    pub workspace: gpui::WeakEntity<Workspace>,
}

impl gpui::Global for MainWindow {}

/// Open a vault in the main window (from Settings ▸ Vault ▸ Change…).
pub fn open_vault_in_main_window(path: PathBuf, cx: &mut App) {
    let Some(main) = cx.try_global::<MainWindow>() else { return };
    let (window, workspace) = (main.window, main.workspace.clone());
    let _ = window.update(cx, |_, window, cx| {
        let _ = workspace.update(cx, |ws, cx| ws.open_vault(path, None, window, cx));
    });
}

pub struct Workspace {
    focus_handle: FocusHandle,
    vault: Option<Vault>,
    index: Rc<VaultIndex>,
    editor: Entity<Editor>,
    sidebar: Entity<Sidebar>,
    sidebar_visible: bool,
    sidebar_width: Pixels,
    resizing: bool,
    history: Vec<PathBuf>,
    history_ix: usize,
    switcher: Option<Switcher>,
    /// Most recently run commands first.
    recent_commands: Vec<SharedString>,
    // -- Keeping up with the disk --
    watcher: Option<VaultWatcher>,
    /// Receives watcher signals; replaced (and so cancelled) per vault.
    watch_task: Option<gpui::Task<()>>,
    /// A background rescan is running / another one was requested meanwhile.
    scanning: bool,
    rescan_again: bool,
    /// The open note's file vanished; decide after the next rescan whether
    /// it moved (follow it) or was deleted.
    note_missing: bool,
    /// The vault folder itself is gone (deleted, moved, unmounted).
    root_missing: bool,
    _subscriptions: Vec<Subscription>,
}

impl Workspace {
    pub fn new(window: &mut Window, cx: &mut Context<Self>) -> Self {
        let editor = cx.new(|cx| Editor::new(window, cx));
        let weak = cx.entity().downgrade();
        let sidebar = cx.new(|cx| Sidebar::new(weak, cx));
        let subscriptions = vec![cx.subscribe_in(&editor, window, Self::on_editor_event)];
        let state = AppState::load();
        let mut ws = Self {
            focus_handle: cx.focus_handle(),
            vault: None,
            index: Rc::new(VaultIndex::default()),
            editor,
            sidebar,
            sidebar_visible: state.sidebar_visible,
            sidebar_width: px(state.sidebar_width.clamp(180., 460.)),
            resizing: false,
            history: Vec::new(),
            history_ix: 0,
            switcher: None,
            recent_commands: Vec::new(),
            watcher: None,
            watch_task: None,
            scanning: false,
            rescan_again: false,
            note_missing: false,
            root_missing: false,
            _subscriptions: subscriptions,
        };
        // Coming back to the app: catch up with anything that changed meanwhile.
        let activation = cx.observe_window_activation(window, |ws: &mut Self, window, cx| {
            if window.is_window_active() {
                ws.sync_open_note(window, cx);
                ws.request_rescan(window, cx);
            }
        });
        ws._subscriptions.push(activation);
        ws.start_polling(window, cx);
        ws
    }

    pub fn editor(&self) -> &Entity<Editor> {
        &self.editor
    }

    /// Vault-relative paths of every note (debug harness).
    pub fn note_paths(&self) -> Vec<String> {
        self.index.notes.iter().map(|n| n.rel.clone()).collect()
    }

    // -- Vault --------------------------------------------------------------

    pub fn open_vault(&mut self, root: PathBuf, open: Option<PathBuf>, window: &mut Window, cx: &mut Context<Self>) {
        let Ok((vault, index)) = Vault::open(root) else { return };
        self.editor.update(cx, |e, cx| e.save(cx));
        let state = AppState::load();
        let last = state.last_note_for(&vault.root);
        self.history.clear();
        self.history_ix = 0;
        self.vault = Some(vault);
        self.set_index(index, cx);
        if let Some(v) = &self.vault {
            window.set_window_title(&v.name);
            let root = v.root.clone();
            crate::settings::Settings::update(cx, |s| s.vault = Some(root));
        }
        self.start_watching(window, cx);
        let target = open
            .map(|p| if p.is_absolute() { p } else { self.vault.as_ref().unwrap().root.join(p) })
            .filter(|p| p.is_file())
            .or(last.filter(|p| p.is_file()))
            .or_else(|| self.vault.as_ref().and_then(|v| v.first_note()));
        match target {
            Some(path) => self.open_path(&path, window, cx),
            None => self.editor.update(cx, |e, cx| e.close(window, cx)),
        }
        cx.notify();
    }

    fn set_index(&mut self, mut index: VaultIndex, cx: &mut Context<Self>) {
        index.attachments_folder = crate::settings::Settings::get(cx).attachments_folder.clone();
        self.index = Rc::new(index);
        let index = self.index.clone();
        self.editor.update(cx, |e, cx| e.set_index(index, cx));
        if let Some(vault) = &self.vault {
            let (root, tree) = (vault.root.clone(), vault.tree.clone());
            self.sidebar.update(cx, |s, cx| s.set_tree(&root, &tree, cx));
        }
    }

    // -- Keeping up with the disk ------------------------------------------
    //
    // Sources of truth, from fastest to slowest:
    // 1. the OS watcher (FSEvents) signals that something changed;
    // 2. a cheap stamp check of the open note every second;
    // 3. a full background rescan every 10 s and on window activation.
    // The watcher only triggers work; what changed is always read from disk.

    fn start_watching(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.watcher = None;
        self.watch_task = None;
        let Some(root) = self.vault.as_ref().map(|v| v.root.clone()) else { return };
        let (watcher, mut rx) = match crate::sync::watch(&root) {
            Ok(pair) => pair,
            Err(err) => {
                eprintln!("safire: can't watch {}: {err}; relying on polling", root.display());
                return;
            }
        };
        self.watcher = Some(watcher);
        self.watch_task = Some(cx.spawn_in(window, async move |this, cx| {
            use futures::StreamExt as _;
            while let Some(first) = rx.next().await {
                // Let a burst of events (a save, a git checkout) settle.
                cx.background_executor().timer(Duration::from_millis(60)).await;
                let mut signals = vec![first];
                while let Ok(signal) = rx.try_recv() {
                    signals.push(signal);
                }
                if this.update_in(cx, |ws, window, cx| ws.on_signals(&signals, window, cx)).is_err() {
                    break;
                }
            }
        }));
    }

    fn start_polling(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        cx.spawn_in(window, async move |this, cx| {
            let mut tick: u32 = 0;
            loop {
                cx.background_executor().timer(Duration::from_millis(1000)).await;
                tick = tick.wrapping_add(1);
                let alive = this
                    .update_in(cx, |ws, window, cx| {
                        ws.sync_open_note(window, cx);
                        if tick.is_multiple_of(10) || ws.watcher.is_none() {
                            ws.request_rescan(window, cx);
                        }
                    })
                    .is_ok();
                if !alive {
                    break;
                }
            }
        })
        .detach();
    }

    fn on_signals(&mut self, signals: &[Signal], window: &mut Window, cx: &mut Context<Self>) {
        let structure = signals.iter().any(|s| matches!(s, Signal::Resync | Signal::Changed { structure: true }));
        if signals.contains(&Signal::Resync) && self.watcher.is_some() {
            // The watcher lost events; make sure it is still alive.
            self.start_watching(window, cx);
        }
        self.sync_open_note(window, cx);
        if structure {
            self.request_rescan(window, cx);
        }
    }

    /// Bring the open note up to date with its file (cheap if unchanged).
    fn sync_open_note(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.editor.read(cx).path().is_none() {
            return;
        }
        let status = self.editor.update(cx, |e, cx| e.sync_with_disk(cx));
        if status == DiskStatus::Missing && !self.note_missing {
            // Renamed, moved or deleted: the next rescan tells which.
            self.note_missing = true;
            self.request_rescan(window, cx);
        }
    }

    /// Rescan the vault on a background thread; coalesces overlapping requests.
    fn request_rescan(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.scanning {
            self.rescan_again = true;
            return;
        }
        let Some(root) = self.vault.as_ref().map(|v| v.root.clone()) else { return };
        self.scanning = true;
        let scan = cx.background_executor().spawn(async move { crate::vault::scan(&root) });
        cx.spawn_in(window, async move |this, cx| {
            let result = scan.await;
            let _ = this.update_in(cx, |ws, window, cx| {
                ws.scanning = false;
                match result {
                    Ok((tree, index)) => {
                        if std::mem::take(&mut ws.root_missing) {
                            ws.start_watching(window, cx);
                        }
                        ws.apply_scan(tree, index, window, cx);
                    }
                    Err(err) if err.kind() == std::io::ErrorKind::NotFound => ws.on_root_missing(window, cx),
                    Err(err) => eprintln!("safire: vault scan failed: {err}"),
                }
                if std::mem::take(&mut ws.rescan_again) {
                    ws.request_rescan(window, cx);
                }
            });
        })
        .detach();
    }

    /// The vault folder disappeared: show it empty and let the open note go
    /// the way of any deleted file (closed, or kept with a banner if it has
    /// unsaved changes). Polling brings everything back if it reappears.
    fn on_root_missing(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let Some(root) = self.vault.as_ref().map(|v| v.root.clone()) else { return };
        if !self.root_missing {
            eprintln!("safire: vault folder {} is gone", root.display());
        }
        self.root_missing = true;
        self.watcher = None;
        self.watch_task = None;
        self.note_missing = self.editor.read(cx).path().is_some();
        self.apply_scan(Vec::new(), VaultIndex::empty(root), window, cx);
    }

    /// Synchronous rescan, for changes the app itself just made.
    fn rescan_now(&mut self, cx: &mut Context<Self>) {
        let Some(vault) = &mut self.vault else { return };
        let index = vault.rescan();
        self.set_index(index, cx);
    }

    fn apply_scan(&mut self, tree: Vec<crate::vault::Node>, index: VaultIndex, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &mut self.vault else { return };
        if index.root != vault.root {
            return; // A scan of a vault that is no longer open.
        }
        vault.tree = tree;
        self.set_index(index, cx);
        if self.note_missing {
            self.resolve_missing_note(window, cx);
        }
    }

    /// The open note's file is gone from its path. Follow it if it was
    /// renamed or moved (same file identity, or the same text under the
    /// same name elsewhere); otherwise treat it as deleted.
    fn resolve_missing_note(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let editor = self.editor.read(cx);
        let Some(old) = editor.path().cloned() else {
            self.note_missing = false;
            return;
        };
        if old.is_file() {
            self.note_missing = false;
            self.sync_open_note(window, cx);
            return;
        }
        let by_id = editor.file_id().and_then(|id| self.index.by_id.get(&id).cloned()).filter(|p| p.is_file());
        let by_content = || {
            let text = editor.disk_text();
            let name = old.file_name()?;
            let mut hits = self
                .index
                .notes
                .iter()
                .filter(|n| n.path.file_name() == Some(name))
                .filter(|n| disk::read_note(&n.path).is_ok_and(|f| f.text == text));
            let first = hits.next()?.path.clone();
            hits.next().is_none().then_some(first)
        };
        let moved = by_id.or_else(by_content);
        self.note_missing = false;
        match moved {
            Some(new_path) => {
                self.follow_note(&old, &new_path, window, cx);
                self.sync_open_note(window, cx);
            }
            None => {
                let dirty = self.editor.read(cx).is_dirty();
                if dirty {
                    // Keep the unsaved text; the banner offers to save it again.
                    self.editor.update(cx, |e, cx| e.mark_deleted(cx));
                } else {
                    self.editor.update(cx, |e, cx| e.close(window, cx));
                    self.sidebar.update(cx, |s, cx| s.set_active(None, cx));
                }
            }
        }
        cx.notify();
    }

    /// Keep editing the open note at `new` (after a rename or move).
    fn follow_note(&mut self, old: &Path, new: &Path, window: &mut Window, cx: &mut Context<Self>) {
        let new = new.to_path_buf();
        self.editor.update(cx, |e, cx| e.follow_move(new.clone(), window, cx));
        self.sidebar.update(cx, |s, cx| s.set_active(Some(&new), cx));
        // A moved folder moves everything below it.
        let (old_dir, new_dir) = (old.parent().map(Path::to_path_buf), new.parent().map(Path::to_path_buf));
        self.remap_history(old, &new);
        if let (Some(od), Some(nd)) = (old_dir, new_dir)
            && od != nd
        {
            self.remap_history(&od, &nd);
        }
        if let Some(vault) = &self.vault {
            let mut s = AppState::load();
            s.set_last_note(&vault.root, &new);
            s.save();
        }
    }

    /// Point history entries at `old` (or inside it) to `new`.
    fn remap_history(&mut self, old: &Path, new: &Path) {
        for h in &mut self.history {
            if h == old {
                *h = new.to_path_buf();
            } else if let Ok(rest) = h.strip_prefix(old) {
                *h = new.join(rest);
            }
        }
    }

    // -- Notes --------------------------------------------------------------

    pub fn open_path(&mut self, path: &Path, window: &mut Window, cx: &mut Context<Self>) {
        self.open_path_inner(path, true, window, cx);
    }

    fn open_path_inner(&mut self, path: &Path, record: bool, window: &mut Window, cx: &mut Context<Self>) {
        let Ok(file) = disk::read_note(path) else { return };
        let path = path.to_path_buf();
        self.note_missing = false;
        self.editor.update(cx, |e, cx| {
            e.open(path.clone(), file, window, cx);
            e.focus(window, cx);
        });
        self.sidebar.update(cx, |s, cx| s.set_active(Some(&path), cx));
        if record {
            let keep = (self.history_ix + 1).min(self.history.len());
            self.history.truncate(keep);
            if self.history.last() != Some(&path) {
                self.history.push(path.clone());
            }
            self.history_ix = self.history.len().saturating_sub(1);
        }
        if let Some(vault) = &self.vault {
            let mut s = AppState::load();
            s.set_last_note(&vault.root, &path);
            s.save();
        }
        cx.notify();
    }

    fn open_link(&mut self, target: &str, window: &mut Window, cx: &mut Context<Self>) {
        let target = target.split('#').next().unwrap_or("").trim().to_string();
        if target.is_empty() {
            return;
        }
        if let Some(path) = self.index.resolve_note(&target) {
            self.open_path(&path, window, cx);
            return;
        }
        // Attachments open in the default app.
        if let Some(file) = crate::editor::layout::Resolver::resolve_file(&*self.index, &target)
            && !file.extension().is_some_and(|e| e == "md")
        {
            cx.open_with_system(&file);
            return;
        }
        // Unresolved link: create the note (like Obsidian).
        let Some(vault) = &self.vault else { return };
        let (dir, name) = match target.rsplit_once('/') {
            Some((dir, name)) => (vault.root.join(dir), name.to_string()),
            None => (vault.root.clone(), target.clone()),
        };
        if std::fs::create_dir_all(&dir).is_err() {
            return;
        }
        let path = dir.join(format!("{name}.md"));
        if std::fs::write(&path, "").is_ok() {
            self.rescan_now(cx);
            self.open_path(&path, window, cx);
        }
    }

    pub fn new_note_in(&mut self, dir: &Path, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &self.vault else { return };
        if let Ok(path) = vault.create_note(dir, "Untitled") {
            self.rescan_now(cx);
            self.open_path(&path, window, cx);
            self.editor.update(cx, |e, cx| e.focus_title(window, cx));
        }
    }

    pub fn new_folder_in(&mut self, dir: &Path, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &self.vault else { return };
        if let Ok(path) = vault.create_folder(dir) {
            self.rescan_now(cx);
            self.sidebar.update(cx, |s, cx| s.start_rename(path, window, cx));
        }
    }

    pub fn rename_path(&mut self, path: &Path, new_name: &str, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &self.vault else { return };
        let old_stem = path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
        let is_current = self.editor.read(cx).path().is_some_and(|p| p == path);
        if is_current {
            self.editor.update(cx, |e, cx| e.save(cx));
        }
        match vault.rename(path, new_name) {
            Ok(new_path) => {
                let new_stem = new_path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
                if !path.is_dir() && new_path.is_file() {
                    let changed = vault.update_links(&self.index, &old_stem, &new_stem);
                    let _ = changed;
                }
                self.rescan_now(cx);
                let current = self.editor.read(cx).path().cloned();
                if let Some(current) = current {
                    let moved = if current == path {
                        Some(new_path.clone())
                    } else if let Ok(rest) = current.strip_prefix(path) {
                        Some(new_path.join(rest))
                    } else {
                        None
                    };
                    if let Some(target) = moved {
                        self.follow_note(&current, &target, window, cx);
                    }
                    // Link updates may have rewritten the open note too.
                    self.sync_open_note(window, cx);
                }
                self.remap_history(path, &new_path);
            }
            Err(_) => {
                self.editor.update(cx, |e, cx| e.reset_title(window, cx));
            }
        }
        cx.notify();
    }

    pub fn trash_path(&mut self, path: &Path, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &self.vault else { return };
        let is_current = self.editor.read(cx).path().is_some_and(|p| p == path || p.starts_with(path));
        if is_current {
            self.editor.update(cx, |e, cx| e.save(cx));
        }
        if vault.trash(path).is_ok() {
            self.history.retain(|h| !h.starts_with(path));
            self.history_ix = self.history.len().saturating_sub(1);
            self.rescan_now(cx);
            if is_current {
                let next = self.history.last().cloned().or_else(|| self.vault.as_ref().and_then(|v| v.first_note()));
                match next {
                    Some(p) => self.open_path_inner(&p, false, window, cx),
                    None => {
                        self.editor.update(cx, |e, cx| e.close(window, cx));
                        self.sidebar.update(cx, |s, cx| s.set_active(None, cx));
                    }
                }
            }
        }
        cx.notify();
    }

    fn on_editor_event(&mut self, _: &Entity<Editor>, event: &EditorEvent, window: &mut Window, cx: &mut Context<Self>) {
        match event {
            EditorEvent::OpenNote(target) => {
                let target = target.clone();
                self.open_link(&target, window, cx);
            }
            EditorEvent::TitleCommitted(name) => {
                let Some(path) = self.editor.read(cx).path().cloned() else { return };
                let current = path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
                let name = name.trim();
                if name.is_empty() {
                    self.editor.update(cx, |e, cx| e.reset_title(window, cx));
                } else if name != current {
                    self.rename_path(&path, name, window, cx);
                }
            }
            EditorEvent::ModeChanged => {
                let reading = self.editor.read(cx).mode() == Mode::Reading;
                crate::rebuild_menus(reading, cx);
            }
            EditorEvent::OpenPath(path) => {
                let path = path.clone();
                self.request_rescan(window, cx);
                self.open_path(&path, window, cx);
            }
            EditorEvent::Closed => self.sidebar.update(cx, |s, cx| s.set_active(None, cx)),
            EditorEvent::FileMissing => {
                self.note_missing = true;
                self.request_rescan(window, cx);
            }
            EditorEvent::Edited | EditorEvent::Saved => {}
        }
    }

    // -- Actions ------------------------------------------------------------

    fn new_note(&mut self, _: &NewNote, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &self.vault else { return };
        let in_current = crate::settings::Settings::get(cx).new_note_location == "current";
        let dir = self
            .editor
            .read(cx)
            .path()
            .filter(|_| in_current)
            .and_then(|p| p.parent().map(Path::to_path_buf))
            .unwrap_or_else(|| vault.root.clone());
        self.new_note_in(&dir, window, cx);
    }

    fn new_folder(&mut self, _: &NewFolder, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &self.vault else { return };
        let root = vault.root.clone();
        self.new_folder_in(&root, window, cx);
    }

    fn open_folder(&mut self, _: &OpenFolder, window: &mut Window, cx: &mut Context<Self>) {
        let rx = cx.prompt_for_paths(PathPromptOptions {
            files: false,
            directories: true,
            multiple: false,
            prompt: Some("Open Vault".into()),
        });
        cx.spawn_in(window, async move |this, cx| {
            if let Ok(Ok(Some(paths))) = rx.await
                && let Some(path) = paths.into_iter().next()
            {
                let _ = this.update_in(cx, |ws, window, cx| ws.open_vault(path, None, window, cx));
            }
        })
        .detach();
    }

    fn toggle_sidebar(&mut self, _: &ToggleSidebar, _: &mut Window, cx: &mut Context<Self>) {
        self.sidebar_visible = !self.sidebar_visible;
        let mut s = AppState::load();
        s.sidebar_visible = self.sidebar_visible;
        s.save();
        cx.notify();
    }

    fn go_back(&mut self, _: &GoBack, window: &mut Window, cx: &mut Context<Self>) {
        // Skip notes that no longer exist.
        while self.history_ix > 0 {
            self.history_ix -= 1;
            let p = self.history[self.history_ix].clone();
            if p.is_file() {
                self.open_path_inner(&p, false, window, cx);
                return;
            }
        }
    }

    fn go_forward(&mut self, _: &GoForward, window: &mut Window, cx: &mut Context<Self>) {
        while self.history_ix + 1 < self.history.len() {
            self.history_ix += 1;
            let p = self.history[self.history_ix].clone();
            if p.is_file() {
                self.open_path_inner(&p, false, window, cx);
                return;
            }
        }
    }

    fn rename_note(&mut self, _: &RenameNote, window: &mut Window, cx: &mut Context<Self>) {
        self.editor.update(cx, |e, cx| e.focus_title(window, cx));
    }

    fn delete_note(&mut self, _: &DeleteNote, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(p) = self.editor.read(cx).path().cloned() {
            self.trash_path(&p, window, cx);
        }
    }

    fn reveal(&mut self, _: &RevealInFinder, _: &mut Window, cx: &mut Context<Self>) {
        if let Some(p) = self.editor.read(cx).path().cloned() {
            cx.reveal_path(&p);
        }
    }

    // -- Quick switcher -----------------------------------------------------

    fn quick_open(&mut self, _: &QuickOpen, window: &mut Window, cx: &mut Context<Self>) {
        self.open_picker(PickerKind::Notes, "Find a note…", window, cx);
    }

    fn command_palette(&mut self, _: &CommandPalette, window: &mut Window, cx: &mut Context<Self>) {
        let mut commands = Vec::new();
        let os = cx.platform_info().os;
        let keymap = cx.key_bindings();
        for (name, action) in crate::command_list(cx) {
            // First binding in any context (editor shortcuts included), as
            // the menu bar shows them.
            let shortcut = keymap
                .borrow()
                .bindings_for_action(&*action)
                .next()
                .map(|b| b.keystrokes().iter().map(|k| k.display(os).to_string()).collect::<Vec<_>>().join(" "))
                .unwrap_or_default();
            commands.push((name, SharedString::from(shortcut), action));
        }
        let _ = &window;
        self.open_picker(PickerKind::Commands(commands), "Type a command…", window, cx);
    }

    fn toggle_reading_view(&mut self, _: &ToggleReadingView, window: &mut Window, cx: &mut Context<Self>) {
        self.editor.update(cx, |e, cx| {
            let next = if e.mode() == Mode::Reading { Mode::Editing } else { Mode::Reading };
            e.set_mode(next, window, cx);
        });
    }

    fn open_picker(&mut self, kind: PickerKind, placeholder: &'static str, window: &mut Window, cx: &mut Context<Self>) {
        let same = matches!(
            (&self.switcher.as_ref().map(|s| &s.kind), &kind),
            (Some(PickerKind::Notes), PickerKind::Notes) | (Some(PickerKind::Commands(_)), PickerKind::Commands(_))
        );
        if same {
            self.close_switcher(&CloseSwitcher, window, cx);
            return;
        }
        let input = cx.new(|cx| InputState::new(window, cx).placeholder(placeholder));
        let sub = cx.subscribe_in(&input, window, |ws: &mut Self, _, event: &InputEvent, window, cx| match event {
            InputEvent::Change => {
                if let Some(s) = &mut ws.switcher {
                    s.selected = 0;
                }
                cx.notify();
            }
            InputEvent::PressEnter { .. } => ws.switcher_confirm(None, window, cx),
            _ => {}
        });
        input.update(cx, |i, cx| i.focus(window, cx));
        self.switcher = Some(Switcher { input, selected: 0, kind, _subscription: sub });
        cx.notify();
    }

    fn switcher_results(&self, cx: &App) -> Vec<PickerRow> {
        let Some(s) = &self.switcher else { return Vec::new() };
        let query = s.input.read(cx).value().to_string();
        match &s.kind {
            PickerKind::Notes => self
                .index
                .search(&query, 12)
                .into_iter()
                .map(|n| PickerRow {
                    title: n.stem.clone(),
                    detail: n.rel.rsplit_once('/').map(|(d, _)| d.to_string()).unwrap_or_default(),
                    target: PickerTarget::Note(n.path.clone()),
                })
                .collect(),
            PickerKind::Commands(commands) => {
                let mut scored: Vec<(i32, usize)> = commands
                    .iter()
                    .enumerate()
                    .filter_map(|(i, (name, _, _))| {
                        // Match on the command name, then on "Menu: Command".
                        let short = name.split_once(": ").map(|(_, n)| n).unwrap_or(name);
                        let score = crate::vault::fuzzy_score(&query, short)
                            .map(|s| s + 10)
                            .max(crate::vault::fuzzy_score(&query, name))?;
                        let recent = self.recent_commands.iter().position(|r| r == name);
                        let boost = recent.map(|r| 1000 - r as i32 * 10).unwrap_or(0);
                        Some((if query.is_empty() { boost } else { score + boost / 20 }, i))
                    })
                    .collect();
                scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
                scored
                    .into_iter()
                    .take(50)
                    .map(|(_, i)| PickerRow {
                        title: commands[i].0.to_string(),
                        detail: commands[i].1.to_string(),
                        target: PickerTarget::Command(i),
                    })
                    .collect()
            }
        }
    }

    fn switcher_confirm(&mut self, ix: Option<usize>, window: &mut Window, cx: &mut Context<Self>) {
        let Some(s) = &self.switcher else { return };
        let query = s.input.read(cx).value().trim().to_string();
        let selected = ix.unwrap_or(s.selected);
        let rows = self.switcher_results(cx);
        let Some(s) = self.switcher.take() else { return };
        match (rows.into_iter().nth(selected).map(|r| r.target), s.kind) {
            (Some(PickerTarget::Note(path)), _) => self.open_path(&path, window, cx),
            (Some(PickerTarget::Command(i)), PickerKind::Commands(mut commands)) => {
                let (name, _, action) = commands.swap_remove(i);
                self.recent_commands.retain(|r| *r != name);
                self.recent_commands.insert(0, name);
                self.recent_commands.truncate(8);
                // Run it where the user was working: in the editor.
                self.editor.update(cx, |e, cx| e.focus(window, cx));
                window.defer(cx, move |window, cx| window.dispatch_action(action, cx));
            }
            (None, PickerKind::Notes) if !query.is_empty() => self.open_link(&query, window, cx),
            _ => self.editor.update(cx, |e, cx| e.focus(window, cx)),
        }
        cx.notify();
    }

    fn close_switcher(&mut self, _: &CloseSwitcher, window: &mut Window, cx: &mut Context<Self>) {
        self.switcher = None;
        self.editor.update(cx, |e, cx| e.focus(window, cx));
        cx.notify();
    }

    fn switcher_up(&mut self, _: &SwitcherUp, _: &mut Window, cx: &mut Context<Self>) {
        if let Some(s) = &mut self.switcher {
            s.selected = s.selected.saturating_sub(1);
            cx.notify();
        }
    }

    fn switcher_down(&mut self, _: &SwitcherDown, _: &mut Window, cx: &mut Context<Self>) {
        let n = self.switcher_results(cx).len();
        if let Some(s) = &mut self.switcher {
            s.selected = (s.selected + 1).min(n.saturating_sub(1));
            cx.notify();
        }
    }

    fn render_switcher(&self, cx: &mut Context<Self>) -> Option<impl IntoElement + use<>> {
        let s = self.switcher.as_ref()?;
        let theme = cx.theme();
        let results = self.switcher_results(cx);
        let query_empty = s.input.read(cx).value().is_empty();
        let commands = matches!(s.kind, PickerKind::Commands(_));
        let selected = s.selected;
        let accent = theme.accent;
        let muted = theme.muted_foreground;
        let entity = cx.entity();
        Some(
            div()
                .absolute()
                .inset_0()
                .flex()
                .justify_center()
                .items_start()
                .pt(px(90.))
                .on_mouse_down(MouseButton::Left, cx.listener(|ws, _: &MouseDownEvent, w, cx| ws.close_switcher(&CloseSwitcher, w, cx)))
                .child(
                    v_flex()
                        .key_context("Switcher")
                        .on_action(cx.listener(Self::close_switcher))
                        .on_action(cx.listener(Self::switcher_up))
                        .on_action(cx.listener(Self::switcher_down))
                        .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                        .w(px(520.))
                        .max_h(px(420.))
                        .rounded_xl()
                        .border_1()
                        .border_color(theme.border)
                        .bg(theme.popover)
                        .shadow_lg()
                        .overflow_hidden()
                        .child(div().px_2().py_1().child(Input::new(&s.input).appearance(false).large()))
                        .when(!results.is_empty(), |d| d.child(div().h(px(1.)).bg(theme.border)))
                        .child(
                            v_flex().id("picker-rows").p_1().max_h(px(360.)).overflow_y_scroll().children(results.into_iter().enumerate().map(|(i, row)| {
                                let entity = entity.clone();
                                h_flex()
                                    .id(i)
                                    .px_3()
                                    .py(px(6.))
                                    .rounded_md()
                                    .gap_2()
                                    .text_size(px(14.))
                                    .when(i == selected, |d| d.bg(accent))
                                    .when(commands, |d| d.justify_between())
                                    .child(SharedString::from(row.title))
                                    .child(div().text_size(px(12.)).text_color(muted).child(SharedString::from(row.detail)))
                                    .on_click(move |_: &ClickEvent, window, cx| {
                                        entity.update(cx, |ws, cx| ws.switcher_confirm(Some(i), window, cx));
                                    })
                            })),
                        )
                        .when(query_empty && !commands && self.index.notes.is_empty(), |d| d.child(div().p_3().text_color(muted).child("No notes yet"))),
                ),
        )
    }

    // -- Sidebar resizing ---------------------------------------------------

    fn on_resize_move(&mut self, e: &MouseMoveEvent, _: &mut Window, cx: &mut Context<Self>) {
        if self.resizing {
            if e.pressed_button != Some(MouseButton::Left) {
                self.resizing = false;
                let mut s = AppState::load();
                s.sidebar_width = f32::from(self.sidebar_width);
                s.save();
                return;
            }
            self.sidebar_width = e.position.x.clamp(px(180.), px(460.));
            cx.notify();
        }
    }
}


impl Focusable for Workspace {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus_handle.clone()
    }
}

impl Render for Workspace {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let switcher = self.render_switcher(cx);
        let theme = cx.theme();
        let bg = theme.background;
        let fg = theme.foreground;
        let border = theme.sidebar_border;
        let muted = theme.muted_foreground;
        let has_vault = self.vault.is_some();
        let has_note = self.editor.read(cx).path().is_some();
        let _ = window;

        div()
            .id("workspace")
            .key_context("Workspace")
            .track_focus(&self.focus_handle)
            .on_action(cx.listener(Self::new_note))
            .on_action(cx.listener(Self::new_folder))
            .on_action(cx.listener(Self::open_folder))
            .on_action(cx.listener(Self::quick_open))
            .on_action(cx.listener(Self::command_palette))
            .on_action(cx.listener(Self::toggle_reading_view))
            .on_action(cx.listener(Self::toggle_sidebar))
            .on_action(cx.listener(Self::go_back))
            .on_action(cx.listener(Self::go_forward))
            .on_action(cx.listener(Self::rename_note))
            .on_action(cx.listener(Self::delete_note))
            .on_action(cx.listener(Self::reveal))
            .on_action(cx.listener(|ws, _: &Save, _, cx| ws.editor.update(cx, |e, cx| e.save(cx))))
            .on_mouse_move(cx.listener(Self::on_resize_move))
            .on_mouse_up(MouseButton::Left, cx.listener(|ws, _, _, _| ws.resizing = false))
            .relative()
            .size_full()
            .flex()
            .bg(bg)
            .text_color(fg)
            .when(self.sidebar_visible && has_vault, |d| {
                d.child(
                    div()
                        .relative()
                        .flex_none()
                        .w(self.sidebar_width)
                        .h_full()
                        .border_r_1()
                        .border_color(border)
                        .child(self.sidebar.clone())
                        .child(
                            div()
                                .id("sidebar-resize")
                                .absolute()
                                .top_0()
                                .right(px(-3.))
                                .w(px(6.))
                                .h_full()
                                .cursor_col_resize()
                                .on_mouse_down(MouseButton::Left, cx.listener(|ws, _, _, cx| {
                                    ws.resizing = true;
                                    cx.stop_propagation();
                                })),
                        ),
                )
            })
            .child(
                div()
                    .relative()
                    .flex_1()
                    .h_full()
                    .min_w_0()
                    .child(self.editor.clone())
                    .when(!has_note, |d| {
                        d.child(
                            v_flex()
                                .absolute()
                                .inset_0()
                                .items_center()
                                .justify_center()
                                .gap_2()
                                .text_color(muted)
                                .text_size(px(14.))
                                .when(has_vault, |d| d.child("No note open").child(div().text_size(px(12.)).child("⌘N new note · ⌘O open")))
                                .when(!has_vault, |d| {
                                    d.child(
                                        div()
                                            .id("open-folder")
                                            .px_3()
                                            .py_1()
                                            .rounded_md()
                                            .cursor_pointer()
                                            .hover(|s| s.bg(gpui::hsla(0., 0., 0.5, 0.1)))
                                            .child("Open a folder…")
                                            .on_click(cx.listener(|ws, _, w, cx| ws.open_folder(&OpenFolder, w, cx))),
                                    )
                                }),
                        )
                    }),
            )
            .children(switcher)
    }
}
