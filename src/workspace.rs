//! The window content: file sidebar + editor.

use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::sync::mpsc::Receiver;
use std::time::Duration;

use gpui::{
    App, AppContext, ClickEvent, Context, Entity, FocusHandle, Focusable, InteractiveElement, IntoElement,
    KeyBinding, MouseButton, MouseDownEvent, MouseMoveEvent, ParentElement, PathPromptOptions, Pixels, Render,
    SharedString, StatefulInteractiveElement, Styled, Subscription, Window, div, prelude::FluentBuilder, px,
};
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::component::{ActiveTheme as _, Sizable as _, h_flex, v_flex};

use crate::editor::{Editor, EditorEvent};
use crate::sidebar::Sidebar;
use crate::state::AppState;
use crate::vault::{Vault, VaultIndex};

gpui_kit::actions!(
    workspace,
    [NewNote, NewFolder, OpenFolder, QuickOpen, ToggleSidebar, GoBack, GoForward, RenameNote, DeleteNote, RevealInFinder, Save]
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

struct Switcher {
    input: Entity<InputState>,
    selected: usize,
    _subscription: Subscription,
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
    watcher: Option<(notify::RecommendedWatcher, Receiver<notify::Event>)>,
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
            watcher: None,
            _subscriptions: subscriptions,
        };
        ws.start_watch_loop(window, cx);
        ws
    }

    pub fn editor(&self) -> &Entity<Editor> {
        &self.editor
    }

    // -- Vault --------------------------------------------------------------

    pub fn open_vault(&mut self, root: PathBuf, open: Option<PathBuf>, window: &mut Window, cx: &mut Context<Self>) {
        let Ok((vault, index)) = Vault::open(root) else { return };
        self.editor.update(cx, |e, cx| e.save(cx));
        let state = AppState::load();
        let last = state.last_note_for(&vault.root);
        self.watcher = vault.watch();
        self.history.clear();
        self.history_ix = 0;
        self.vault = Some(vault);
        self.set_index(index, cx);
        let mut s = AppState::load();
        if let Some(v) = &self.vault {
            s.last_vault = Some(v.root.clone());
            window.set_window_title(&v.name);
        }
        s.save();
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

    fn set_index(&mut self, index: VaultIndex, cx: &mut Context<Self>) {
        self.index = Rc::new(index);
        let index = self.index.clone();
        self.editor.update(cx, |e, cx| e.set_index(index, cx));
        if let Some(vault) = &self.vault {
            let (root, tree) = (vault.root.clone(), vault.tree.clone());
            self.sidebar.update(cx, |s, cx| s.set_tree(&root, &tree, cx));
        }
    }

    fn rescan(&mut self, cx: &mut Context<Self>) {
        let Some(vault) = &mut self.vault else { return };
        let index = vault.rescan();
        self.set_index(index, cx);
    }

    fn start_watch_loop(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        cx.spawn_in(window, async move |this, cx| {
            loop {
                cx.background_executor().timer(Duration::from_millis(400)).await;
                let alive = this
                    .update_in(cx, |ws, window, cx| {
                        let mut changed = Vec::new();
                        if let Some((_, rx)) = &ws.watcher {
                            while let Ok(event) = rx.try_recv() {
                                changed.extend(event.paths);
                            }
                        }
                        if !changed.is_empty() {
                            ws.on_fs_change(changed, window, cx);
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

    fn on_fs_change(&mut self, paths: Vec<PathBuf>, window: &mut Window, cx: &mut Context<Self>) {
        self.rescan(cx);
        let current = self.editor.read(cx).path().cloned();
        if let Some(current) = current {
            if !current.exists() {
                self.editor.update(cx, |e, cx| e.close(window, cx));
                self.sidebar.update(cx, |s, cx| s.set_active(None, cx));
            } else if paths.iter().any(|p| same_file(p, &current)) && !self.editor.read(cx).is_dirty()
                && let Ok(text) = std::fs::read_to_string(&current) {
                    self.editor.update(cx, |e, cx| e.reload(text, cx));
                }
        }
    }

    // -- Notes --------------------------------------------------------------

    pub fn open_path(&mut self, path: &Path, window: &mut Window, cx: &mut Context<Self>) {
        self.open_path_inner(path, true, window, cx);
    }

    fn open_path_inner(&mut self, path: &Path, record: bool, window: &mut Window, cx: &mut Context<Self>) {
        let Ok(text) = std::fs::read_to_string(path) else { return };
        let path = path.to_path_buf();
        self.editor.update(cx, |e, cx| {
            e.open(path.clone(), text, window, cx);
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
            self.rescan(cx);
            self.open_path(&path, window, cx);
        }
    }

    pub fn new_note_in(&mut self, dir: &Path, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &self.vault else { return };
        if let Ok(path) = vault.create_note(dir, "Untitled") {
            self.rescan(cx);
            self.open_path(&path, window, cx);
            self.editor.update(cx, |e, cx| e.focus_title(window, cx));
        }
    }

    pub fn new_folder_in(&mut self, dir: &Path, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &self.vault else { return };
        if let Ok(path) = vault.create_folder(dir) {
            self.rescan(cx);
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
                self.rescan(cx);
                let current = self.editor.read(cx).path().cloned();
                if let Some(current) = current {
                    let moved = if current == path {
                        Some(new_path.clone())
                    } else if let Ok(rest) = current.strip_prefix(path) {
                        Some(new_path.join(rest))
                    } else {
                        None
                    };
                    let target = moved.unwrap_or(current);
                    if let Ok(text) = std::fs::read_to_string(&target) {
                        self.editor.update(cx, |e, cx| {
                            e.set_path(target.clone(), window, cx);
                            e.reload(text, cx);
                        });
                        self.sidebar.update(cx, |s, cx| s.set_active(Some(&target), cx));
                    }
                    for h in &mut self.history {
                        if h == path {
                            *h = new_path.clone();
                        }
                    }
                }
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
            self.rescan(cx);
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
            EditorEvent::Edited | EditorEvent::Saved => {}
        }
    }

    // -- Actions ------------------------------------------------------------

    fn new_note(&mut self, _: &NewNote, window: &mut Window, cx: &mut Context<Self>) {
        let Some(vault) = &self.vault else { return };
        let dir = self
            .editor
            .read(cx)
            .path()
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
        if self.history_ix > 0 {
            self.history_ix -= 1;
            let p = self.history[self.history_ix].clone();
            self.open_path_inner(&p, false, window, cx);
        }
    }

    fn go_forward(&mut self, _: &GoForward, window: &mut Window, cx: &mut Context<Self>) {
        if self.history_ix + 1 < self.history.len() {
            self.history_ix += 1;
            let p = self.history[self.history_ix].clone();
            self.open_path_inner(&p, false, window, cx);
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
        if self.switcher.is_some() {
            self.close_switcher(&CloseSwitcher, window, cx);
            return;
        }
        let input = cx.new(|cx| InputState::new(window, cx).placeholder("Find a note…"));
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
        self.switcher = Some(Switcher { input, selected: 0, _subscription: sub });
        cx.notify();
    }

    fn switcher_results(&self, cx: &App) -> Vec<(String, String, PathBuf)> {
        let Some(s) = &self.switcher else { return Vec::new() };
        let query = s.input.read(cx).value().to_string();
        self.index
            .search(&query, 12)
            .into_iter()
            .map(|n| {
                let folder = n.rel.rsplit_once('/').map(|(d, _)| d.to_string()).unwrap_or_default();
                (n.stem.clone(), folder, n.path.clone())
            })
            .collect()
    }

    fn switcher_confirm(&mut self, ix: Option<usize>, window: &mut Window, cx: &mut Context<Self>) {
        let Some(s) = &self.switcher else { return };
        let query = s.input.read(cx).value().trim().to_string();
        let selected = ix.unwrap_or(s.selected);
        let results = self.switcher_results(cx);
        self.switcher = None;
        match results.get(selected) {
            Some((_, _, path)) => {
                let p = path.clone();
                self.open_path(&p, window, cx);
            }
            None if !query.is_empty() => self.open_link(&query, window, cx),
            None => self.editor.update(cx, |e, cx| e.focus(window, cx)),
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
                            v_flex().p_1().children(results.into_iter().enumerate().map(|(i, (name, folder, _))| {
                                let entity = entity.clone();
                                h_flex()
                                    .id(i)
                                    .px_3()
                                    .py(px(6.))
                                    .rounded_md()
                                    .gap_2()
                                    .text_size(px(14.))
                                    .when(i == selected, |d| d.bg(accent))
                                    .child(SharedString::from(name))
                                    .child(div().text_size(px(12.)).text_color(muted).child(SharedString::from(folder)))
                                    .on_click(move |_: &ClickEvent, window, cx| {
                                        entity.update(cx, |ws, cx| ws.switcher_confirm(Some(i), window, cx));
                                    })
                            })),
                        )
                        .when(query_empty && self.index.notes.is_empty(), |d| d.child(div().p_3().text_color(muted).child("No notes yet"))),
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

fn same_file(a: &Path, b: &Path) -> bool {
    a == b || a.canonicalize().ok().as_deref() == b.canonicalize().ok().as_deref()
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
                    // Window drag strip above the text (the title bar is transparent).
                    .child(
                        div()
                            .absolute()
                            .top_0()
                            .left_0()
                            .right_0()
                            .h(px(36.))
                            .on_mouse_down(MouseButton::Left, |e, window, cx| {
                                if e.click_count == 2 {
                                    window.titlebar_double_click();
                                } else {
                                    window.start_window_move();
                                }
                                cx.stop_propagation();
                            }),
                    )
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
