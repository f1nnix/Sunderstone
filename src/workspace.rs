//! The window content: the file sidebar on the window's backdrop, and the
//! editor (or the planner) on a content surface beside it.
//!
//! The layout of modern Mac apps with an inset content area: the sidebar
//! sits right on the backdrop (the system sidebar material, spanning the
//! window), and the content is a rounded surface with a hairline edge and a
//! soft shadow, inset by [`MARGIN`] from the window edges and the sidebar.
//! The sidebar slides out entirely when hidden and the surface takes its
//! place, keeping its margins.

use std::path::{Path, PathBuf};
use std::rc::Rc;
use std::time::{Duration, Instant};

use gpui::{
    App, AppContext, BoxShadow, ClickEvent, Context, Entity, FocusHandle, Focusable, InteractiveElement, IntoElement,
    KeyBinding, MouseButton, MouseDownEvent, MouseMoveEvent, ParentElement, PathPromptOptions, Pixels, Render,
    ScrollHandle, SharedString, StatefulInteractiveElement, Styled, Subscription, Window, div, point,
    prelude::FluentBuilder, px,
};
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::{ActiveTheme as _, Sizable as _, h_flex, v_flex};

use crate::disk;
use crate::editor::{DiskStatus, Editor, EditorEvent, Mode};
use crate::planner::Planner;
use crate::tasks::edit::{Locator, Request, TaskEdit};
use crate::sync::{Signal, VaultWatcher};
use crate::sidebar::Sidebar;
use crate::state::AppState;
use crate::system::SystemColors;
use crate::vault::{Vault, VaultIndex};

/// The content surface's inset from the window edges and from the sidebar.
pub const MARGIN: f32 = 6.;
/// The traffic lights' centre line, from the window's top (and the close
/// button's centre from its left edge): AppKit's 16 pt moved in by the
/// margin, so with the sidebar hidden they keep the room in the surface's
/// corner that a window's corner gives them (9 pt clear).
pub const LIGHTS: f32 = 16. + MARGIN;
/// The title bar row above the sidebar, with the traffic lights and the
/// sidebar button centred in it.
pub const TITLE_BAR: f32 = LIGHTS * 2.;
/// The sidebar button, right of the traffic lights (the zoom button's edge
/// is 55 pt right of the close button's centre): its glyph 14 pt clear of
/// them, its 32 × 28 pt hover capsule centred on their line.
const SIDEBAR_BUTTON_LEFT: f32 = LIGHTS + 62.;
const SIDEBAR_BUTTON: (f32, f32) = (32., 28.);
/// The content surface's corner radius: concentric with the window's
/// 16 pt corners (and so with the close button) at a [`MARGIN`] inset.
pub const SURFACE_RADIUS: f32 = 16. - MARGIN;
/// How long the sidebar takes to slide in or out all the way: as long as
/// `NSSplitViewController`'s sidebar does on macOS 27 (measured).
const SIDEBAR_SLIDE: Duration = Duration::from_millis(225);
const SIDEBAR_MIN: f32 = 180.;
const SIDEBAR_MAX: f32 = 460.;

/// The sidebar sliding in or out: its position (0 hidden, 1 shown) goes
/// from `from` to `to`.
struct Slide {
    from: f32,
    to: f32,
    start: Instant,
    duration: Duration,
    /// Frames drawn so far.
    frames: u32,
}

impl Slide {
    fn position(&self) -> f32 {
        let t = self.start.elapsed().as_secs_f32() / self.duration.as_secs_f32().max(f32::EPSILON);
        self.from + (self.to - self.from) * ease(t.min(1.))
    }

    fn done(&self) -> bool {
        self.start.elapsed() >= self.duration
    }
}

/// Ease in, ease out (`kCAMediaTimingFunctionEaseInEaseOut`, a cubic Bézier
/// through (0.42, 0) and (0.58, 1)): the curve `NSSplitViewController`'s
/// sidebar slides on (measured), gentle at both ends.
fn ease(t: f32) -> f32 {
    let (x1, y1, x2, y2) = (0.42, 0.0, 0.58, 1.0);
    let bezier = |a: f32, b: f32, s: f32| {
        let u = 1. - s;
        3. * u * u * s * a + 3. * u * s * s * b + s * s * s
    };
    // x(s) rises monotonically: find the s where it reaches t.
    let (mut lo, mut hi) = (0f32, 1f32);
    let mut s = t.clamp(0., 1.);
    for _ in 0..24 {
        let x = bezier(x1, x2, s);
        if (x - t).abs() < 1e-5 {
            break;
        }
        if x < t {
            lo = s;
        } else {
            hi = s;
        }
        s = (lo + hi) / 2.;
    }
    bezier(y1, y2, s)
}

/// The content surface's shadow: a contact shadow along the edge and a
/// wider, fainter one under it. Deeper on the dark backdrop, where a light
/// shadow would not show.
fn surface_shadow(c: &SystemColors) -> Vec<BoxShadow> {
    let black = gpui::black();
    let depth = if c.dark { 3. } else { 1. };
    vec![
        BoxShadow {
            color: black.opacity(0.05 * depth),
            offset: point(px(0.), px(0.5)),
            blur_radius: px(1.),
            spread_radius: px(0.),
            inset: false,
        },
        BoxShadow {
            color: black.opacity(0.04 * depth),
            offset: point(px(0.), px(1.)),
            blur_radius: px(4.),
            spread_radius: px(0.),
            inset: false,
        },
    ]
}

/// A 0.5 pt border on every side (one device pixel on Retina displays).
trait Hairline: Styled + Sized {
    fn border_hairline(mut self) -> Self {
        let width: gpui::AbsoluteLength = px(0.5).into();
        let edges = &mut self.style().border_widths;
        edges.top = Some(width);
        edges.right = Some(width);
        edges.bottom = Some(width);
        edges.left = Some(width);
        self
    }
}

impl<T: Styled> Hairline for T {}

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
        Save,
        TogglePlanner
    ]
);

/// The switcher's own keys; the commands' shortcuts are in `commands`.
pub fn init(cx: &mut App) {
    cx.bind_keys([
        KeyBinding::new("escape", CloseSwitcher, Some("Switcher")),
        KeyBinding::new("up", SwitcherUp, Some("Switcher")),
        KeyBinding::new("down", SwitcherDown, Some("Switcher")),
    ]);
}

gpui_kit::actions!(switcher, [CloseSwitcher, SwitcherUp, SwitcherDown]);

/// What the picker (⌘O notes, ⌘P commands) is listing.
enum PickerKind {
    Notes,
    /// Title ("Format: Bold"), shortcut, command id.
    Commands(Vec<(SharedString, SharedString, SharedString)>),
    /// A plugin's list (`app.ui.pick`): title and detail. Answers with the
    /// chosen item's index; closing the picker drops the sender (no choice).
    Choose { items: Vec<(SharedString, SharedString)>, answer: futures::channel::oneshot::Sender<usize> },
    /// One line of text (`app.ui.prompt`).
    Prompt { title: Option<SharedString>, answer: futures::channel::oneshot::Sender<String> },
}

struct Switcher {
    input: Entity<InputState>,
    selected: usize,
    /// The result list's scroll position; follows the selection.
    scroll: ScrollHandle,
    kind: PickerKind,
    _subscription: Subscription,
}

enum PickerTarget {
    Note(PathBuf),
    Command(usize),
    Choice(usize),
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

/// The open vault's folders, relative to it (Settings ▸ Plugins).
pub fn vault_folders(cx: &App) -> Vec<String> {
    fn walk(nodes: &[crate::vault::Node], root: &Path, out: &mut Vec<String>) {
        for n in nodes.iter().filter(|n| n.is_dir) {
            if let Ok(rel) = n.path.strip_prefix(root) {
                out.push(rel.to_string_lossy().replace('\\', "/"));
            }
            walk(&n.children, root, out);
        }
    }
    let Some(ws) = cx.try_global::<MainWindow>().and_then(|m| m.workspace.upgrade()) else { return Vec::new() };
    let Some(vault) = &ws.read(cx).vault else { return Vec::new() };
    let mut out = Vec::new();
    walk(&vault.tree, &vault.root, &mut out);
    out.sort_by_key(|f| f.to_lowercase());
    out
}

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
    /// Shown instead of the editor (View ▸ Planner).
    planner: Entity<Planner>,
    show_planner: bool,
    sidebar_visible: bool,
    /// The sidebar sliding in or out, if it is.
    sidebar_slide: Option<Slide>,
    /// The window's width at the last render.
    viewport_width: Pixels,
    sidebar_width: Pixels,
    /// The system's sidebar material, behind the whole window.
    sidebar_material: Option<crate::system::SidebarMaterial>,
    /// While the sidebar is being resized: where the pointer took hold of
    /// its edge, relative to the sidebar's width.
    resize_grab: Option<Pixels>,
    history: Vec<PathBuf>,
    history_ix: usize,
    switcher: Option<Switcher>,
    /// Most recently run commands first.
    recent_commands: Vec<SharedString>,
    /// Short messages at the bottom of the window (plugins' notices), oldest first.
    notices: Vec<(usize, SharedString)>,
    notice_seq: usize,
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
        let sidebar = cx.new(|cx| Sidebar::new(weak.clone(), cx));
        let planner = cx.new(|cx| Planner::new(weak, window, cx));
        let subscriptions = vec![
            cx.subscribe_in(&editor, window, Self::on_editor_event),
            // Plugins see what the editor and the workspace show.
            cx.observe(&editor, |_, _, cx| crate::plugins::schedule_sync(cx)),
            cx.observe_self(|_, cx| crate::plugins::schedule_sync(cx)),
        ];
        let state = AppState::load();
        let mut ws = Self {
            focus_handle: cx.focus_handle(),
            vault: None,
            index: Rc::new(VaultIndex::default()),
            editor,
            sidebar,
            planner,
            show_planner: false,
            sidebar_visible: state.sidebar_visible,
            sidebar_slide: None,
            viewport_width: window.viewport_size().width,
            sidebar_width: px(state.sidebar_width.clamp(SIDEBAR_MIN, SIDEBAR_MAX)),
            sidebar_material: crate::system::SidebarMaterial::install(window),
            resize_grab: None,
            history: Vec::new(),
            history_ix: 0,
            switcher: None,
            recent_commands: Vec::new(),
            notices: Vec::new(),
            notice_seq: 0,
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
                // The accent or highlight colour may have changed meanwhile.
                crate::system::refresh(cx);
                ws.sync_open_note(window, cx);
                ws.request_rescan(window, cx);
                ws.planner.update(cx, |p, cx| p.refresh(cx));
                crate::tasks::poke(cx);
                crate::plugins::window_focused(cx);
            }
            // Selections turn grey in an inactive window, and the sidebar
            // button dims.
            ws.editor.update(cx, |_, cx| cx.notify());
            cx.notify();
        });
        ws._subscriptions.push(activation);
        ws.start_polling(window, cx);
        ws
    }

    pub fn editor(&self) -> &Entity<Editor> {
        &self.editor
    }

    pub fn planner(&self) -> &Entity<Planner> {
        &self.planner
    }

    // -- For plugins -----------------------------------------------------------

    pub fn vault_root(&self) -> Option<&Path> {
        self.vault.as_ref().map(|v| v.root.as_path())
    }

    pub fn vault_name(&self) -> String {
        self.vault.as_ref().map(|v| v.name.clone()).unwrap_or_default()
    }

    /// The notes of Back / Forward, and where the open one is.
    pub fn history(&self) -> (&[PathBuf], usize) {
        (&self.history, self.history_ix)
    }

    pub fn planner_visible(&self) -> bool {
        self.show_planner
    }

    pub fn sidebar_visible(&self) -> bool {
        self.sidebar_visible
    }

    /// Show or hide the sidebar; it slides in or out, from wherever it is if
    /// it was already moving. Even with Reduce motion on, as AppKit's own
    /// sidebars do: a short sideways slide without bounce is the kind of
    /// motion that setting keeps.
    pub fn set_sidebar_visible(&mut self, visible: bool, cx: &mut Context<Self>) {
        if visible == self.sidebar_visible {
            return;
        }
        let from = self.sidebar_position();
        let to = if visible { 1. } else { 0. };
        self.sidebar_visible = visible;
        self.sidebar_slide = self.vault.is_some().then(|| Slide {
            from,
            to,
            start: Instant::now(),
            // Part of the way back takes part of the time.
            duration: SIDEBAR_SLIDE.mul_f32((to - from).abs()),
            frames: 0,
        });
        if self.sidebar_slide.is_some() {
            // The editor's width at the end: the surface's, less its hairline edges.
            let end = self.viewport_width - px(MARGIN * 2. + 1.) - self.sidebar_width * to;
            self.editor.update(cx, |e, cx| e.set_live_resize(Some(end), cx));
        }
        let mut s = AppState::load();
        s.sidebar_visible = visible;
        s.save();
        cx.notify();
    }

    /// Where the sidebar is now: 0 hidden, 1 shown, between while it slides.
    fn sidebar_position(&self) -> f32 {
        match &self.sidebar_slide {
            Some(slide) => slide.position(),
            None if self.sidebar_visible => 1.,
            None => 0.,
        }
    }

    pub fn reveal_in_sidebar(&mut self, path: &Path, cx: &mut Context<Self>) {
        self.sidebar.update(cx, |s, cx| s.set_active(Some(path), cx));
    }

    /// A short message at the bottom of the window, gone after `timeout`.
    pub fn notice(&mut self, text: SharedString, timeout: Duration, cx: &mut Context<Self>) {
        if cfg!(debug_assertions) {
            eprintln!("safire notice: {text}");
        }
        self.notice_seq += 1;
        let id = self.notice_seq;
        // The same message again (a key held down) shows once, for longer.
        self.notices.retain(|(_, t)| *t != text);
        self.notices.push((id, text));
        if self.notices.len() > 3 {
            self.notices.remove(0);
        }
        cx.spawn(async move |this, cx| {
            cx.background_executor().timer(timeout).await;
            let _ = this.update(cx, |ws, cx| {
                ws.notices.retain(|(i, _)| *i != id);
                cx.notify();
            });
        })
        .detach();
        cx.notify();
    }

    /// Move or rename a note, file or folder to another vault path; links
    /// to a renamed note are updated when asked. The open note follows.
    pub fn move_path(&mut self, from: &Path, to: &Path, update_links: bool, window: &mut Window, cx: &mut Context<Self>) -> Result<(), String> {
        let Some(vault) = &self.vault else { return Err("no vault is open".into()) };
        if !from.exists() {
            return Err("no such file".into());
        }
        let case_only = from.to_string_lossy().to_lowercase() == to.to_string_lossy().to_lowercase();
        if to.exists() && !case_only {
            return Err("a file with that name already exists".into());
        }
        if self.editor.read(cx).path().is_some_and(|p| p.starts_with(from)) {
            self.editor.update(cx, |e, cx| e.save(cx));
        }
        if let Some(dir) = to.parent() {
            std::fs::create_dir_all(dir).map_err(|e| e.to_string())?;
        }
        std::fs::rename(from, to).map_err(|e| e.to_string())?;
        let stem = |p: &Path| p.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
        if update_links && to.is_file() && stem(from) != stem(to) {
            vault.update_links(&self.index, &stem(from), &stem(to));
        }
        self.rescan_now(cx);
        if let Some(current) = self.editor.read(cx).path().cloned() {
            let moved = if current == from { Some(to.to_path_buf()) } else { current.strip_prefix(from).ok().map(|rest| to.join(rest)) };
            if let Some(target) = moved {
                self.follow_note(&current, &target, window, cx);
            }
            self.sync_open_note(window, cx);
        }
        self.remap_history(from, to);
        cx.notify();
        Ok(())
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
            crate::settings::Settings::update(cx, |s| s.vault = Some(root.clone()));
            crate::tasks::set_vault(Some(root.clone()), cx);
            crate::dataview::set_vault(Some(root.clone()), cx);
            // After this update: plugins read the workspace.
            cx.defer(move |cx| crate::plugins::set_vault(Some(root), cx));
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
        let notes: Vec<PathBuf> = self.index.notes.iter().map(|n| n.path.clone()).collect();
        self.planner.update(cx, |p, cx| p.set_notes(notes, cx));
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
        // Task lines may have changed in any note.
        self.planner.update(cx, |p, cx| p.refresh(cx));
        crate::plugins::vault_changed(cx);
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
    pub(crate) fn rescan_now(&mut self, cx: &mut Context<Self>) {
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
        crate::plugins::vault_changed(cx);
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
        self.sync_checklist_menu(cx);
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
            EditorEvent::Closed => {
                self.sidebar.update(cx, |s, cx| s.set_active(None, cx));
                crate::set_menu_checklist(false, cx);
            }
            EditorEvent::FileMissing => {
                self.note_missing = true;
                self.request_rescan(window, cx);
            }
            EditorEvent::Saved => {
                if let Some(path) = self.editor.read(cx).path().cloned() {
                    self.planner.update(cx, |p, cx| p.refresh_file(&path, cx));
                }
                self.sync_checklist_menu(cx);
                crate::plugins::note_saved(cx);
                crate::plugins::vault_changed(cx);
            }
            EditorEvent::Edited => self.sync_checklist_menu(cx),
            EditorEvent::ToggleTaskIn { path, line, raw } => {
                let Some(root) = self.vault.as_ref().map(|v| v.root.clone()) else { return };
                let Ok(path) = crate::plugins::host::vault_path(&root, path) else { return };
                let Some(task) = safire_markdown::tasks::parse_task(raw) else { return };
                let edit = if task.is_open() { TaskEdit::Complete(crate::tasks::today()) } else { TaskEdit::Reopen };
                let request = Request { locator: Locator::Line { line: *line, raw: raw.clone() }, edits: vec![edit] };
                self.edit_tasks(&path, vec![request], window, cx);
                self.planner.update(cx, |p, cx| p.refresh_file(&path, cx));
                crate::plugins::vault_changed(cx);
            }
        }
    }

    // -- Tasks and the planner ---------------------------------------------

    /// File ▸ Mark as Checklist shows whether the open note is one.
    fn sync_checklist_menu(&self, cx: &mut Context<Self>) {
        let checklist = self.editor.read(cx).is_checklist();
        crate::set_menu_checklist(checklist, cx);
    }

    pub fn set_planner_visible(&mut self, visible: bool, window: &mut Window, cx: &mut Context<Self>) {
        if visible == self.show_planner {
            if visible {
                self.planner.update(cx, |p, cx| p.focus(window, cx));
            }
            return;
        }
        self.show_planner = visible;
        if visible {
            self.switcher = None;
            self.editor.update(cx, |e, cx| e.save(cx));
            self.planner.update(cx, |p, cx| {
                p.reset(cx);
                p.refresh(cx);
                p.focus(window, cx);
            });
        } else {
            self.editor.update(cx, |e, cx| e.focus(window, cx));
        }
        cx.notify();
    }

    fn toggle_planner(&mut self, _: &TogglePlanner, window: &mut Window, cx: &mut Context<Self>) {
        if self.vault.is_some() {
            self.set_planner_visible(!self.show_planner, window, cx);
        }
    }

    /// Change task lines in a note (from the planner). The open note is saved
    /// first, and takes the change right away (undoable, like any change
    /// made outside the editor).
    pub fn edit_tasks(&mut self, path: &Path, requests: Vec<Request>, window: &mut Window, cx: &mut Context<Self>) {
        let open = self.editor.read(cx).path().is_some_and(|p| p == path);
        if open {
            self.editor.update(cx, |e, cx| e.save(cx));
        }
        if let Err(err) = crate::tasks::edit::edit_file(path, &requests) {
            eprintln!("safire: couldn't change a task in {}: {err}", path.display());
        }
        if open {
            self.sync_open_note(window, cx);
        }
        crate::tasks::poke(cx);
    }

    /// Open the note and put the caret on the task's line.
    pub fn reveal_task(&mut self, path: &Path, line: usize, window: &mut Window, cx: &mut Context<Self>) {
        self.set_planner_visible(false, window, cx);
        if self.editor.read(cx).path().is_none_or(|p| p != path) {
            self.open_path(path, window, cx);
        }
        self.editor.update(cx, |e, cx| e.reveal_line(line, window, cx));
    }

    /// `safire://task/<id>` (the link in each reminder): show that task.
    pub fn open_task_url(&mut self, url: &str, window: &mut Window, cx: &mut Context<Self>) {
        let Some(id) = crate::tasks::block_id_from_url(url) else { return };
        let found = self.planner.update(cx, |p, _| p.find_block(id));
        if let Some((path, line)) = found {
            self.reveal_task(&path, line, window, cx);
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
        self.set_sidebar_visible(!self.sidebar_visible, cx);
    }

    pub(crate) fn go_back(&mut self, _: &GoBack, window: &mut Window, cx: &mut Context<Self>) {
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

    pub(crate) fn go_forward(&mut self, _: &GoForward, window: &mut Window, cx: &mut Context<Self>) {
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
        self.open_picker(PickerKind::Notes, "Find a note…".into(), None, window, cx);
    }

    fn command_palette(&mut self, _: &CommandPalette, window: &mut Window, cx: &mut Context<Self>) {
        let commands = crate::commands::palette_entries(cx);
        self.open_picker(PickerKind::Commands(commands), "Type a command…".into(), None, window, cx);
    }

    /// A list to choose from, in the ⌘O panel (for plugins). The receiver
    /// gets the chosen item's index, or is cancelled if the panel closes.
    pub fn pick(
        &mut self,
        items: Vec<(SharedString, SharedString)>,
        placeholder: SharedString,
        selected: usize,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> futures::channel::oneshot::Receiver<usize> {
        let (tx, rx) = futures::channel::oneshot::channel();
        self.set_planner_visible(false, window, cx);
        self.switcher = None;
        self.open_picker(PickerKind::Choose { items, answer: tx }, placeholder, None, window, cx);
        if let Some(s) = &mut self.switcher {
            s.selected = selected;
            s.scroll.scroll_to_item(selected);
        }
        rx
    }

    /// One line of text, in the ⌘O panel (for plugins).
    pub fn prompt(
        &mut self,
        title: Option<SharedString>,
        placeholder: SharedString,
        value: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) -> futures::channel::oneshot::Receiver<String> {
        let (tx, rx) = futures::channel::oneshot::channel();
        self.set_planner_visible(false, window, cx);
        self.switcher = None;
        self.open_picker(PickerKind::Prompt { title, answer: tx }, placeholder, value, window, cx);
        rx
    }

    fn toggle_reading_view(&mut self, _: &ToggleReadingView, window: &mut Window, cx: &mut Context<Self>) {
        self.editor.update(cx, |e, cx| {
            let next = if e.mode() == Mode::Reading { Mode::Editing } else { Mode::Reading };
            e.set_mode(next, window, cx);
        });
    }

    fn open_picker(
        &mut self,
        kind: PickerKind,
        placeholder: SharedString,
        value: Option<String>,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let same = matches!(
            (&self.switcher.as_ref().map(|s| &s.kind), &kind),
            (Some(PickerKind::Notes), PickerKind::Notes) | (Some(PickerKind::Commands(_)), PickerKind::Commands(_))
        );
        if same {
            self.close_switcher(&CloseSwitcher, window, cx);
            return;
        }
        let input = cx.new(|cx| {
            let mut input = InputState::new(window, cx).placeholder(placeholder);
            if let Some(value) = value {
                input.set_value(value, window, cx);
            }
            input
        });
        let sub = cx.subscribe_in(&input, window, |ws: &mut Self, _, event: &InputEvent, window, cx| match event {
            InputEvent::Change => {
                if let Some(s) = &mut ws.switcher {
                    s.selected = 0;
                    s.scroll.set_offset(point(px(0.), px(0.)));
                }
                cx.notify();
            }
            InputEvent::PressEnter { .. } => ws.switcher_confirm(None, window, cx),
            _ => {}
        });
        input.update(cx, |i, cx| i.focus(window, cx));
        self.switcher = Some(Switcher { input, selected: 0, scroll: ScrollHandle::new(), kind, _subscription: sub });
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
                    .map(|(_, i)| PickerRow {
                        title: commands[i].0.to_string(),
                        detail: commands[i].1.to_string(),
                        target: PickerTarget::Command(i),
                    })
                    .collect()
            }
            PickerKind::Choose { items, .. } => {
                // In the plugin's order until the user types.
                let mut scored: Vec<(i32, usize)> = items
                    .iter()
                    .enumerate()
                    .filter_map(|(i, (title, detail))| {
                        if query.is_empty() {
                            return Some((0, i));
                        }
                        let score = crate::vault::fuzzy_score(&query, title)
                            .map(|s| s + 10)
                            .max(crate::vault::fuzzy_score(&query, detail))?;
                        Some((score, i))
                    })
                    .collect();
                scored.sort_by(|a, b| b.0.cmp(&a.0).then(a.1.cmp(&b.1)));
                scored
                    .into_iter()
                    .map(|(_, i)| PickerRow {
                        title: items[i].0.to_string(),
                        detail: items[i].1.to_string(),
                        target: PickerTarget::Choice(i),
                    })
                    .collect()
            }
            PickerKind::Prompt { .. } => Vec::new(),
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
                let (name, _, id) = commands.swap_remove(i);
                self.recent_commands.retain(|r| *r != name);
                self.recent_commands.insert(0, name);
                self.recent_commands.truncate(8);
                // Run it where the user was working: in the editor.
                self.editor.update(cx, |e, cx| e.focus(window, cx));
                crate::commands::run(&id, crate::commands::Source::Palette, None, cx);
            }
            (Some(PickerTarget::Choice(i)), PickerKind::Choose { answer, .. }) => {
                self.focus_main(window, cx);
                let _ = answer.send(i);
            }
            (_, PickerKind::Prompt { answer, .. }) => {
                self.focus_main(window, cx);
                let value = s.input.read(cx).value().to_string();
                let _ = answer.send(value);
            }
            (None, PickerKind::Notes) if !query.is_empty() => self.open_link(&query, window, cx),
            _ => self.focus_main(window, cx),
        }
        cx.notify();
    }

    fn close_switcher(&mut self, _: &CloseSwitcher, window: &mut Window, cx: &mut Context<Self>) {
        self.switcher = None;
        self.focus_main(window, cx);
        cx.notify();
    }

    /// Give focus back to what the window shows: the editor or the planner.
    fn focus_main(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        if self.show_planner {
            self.planner.update(cx, |p, cx| p.focus(window, cx));
        } else {
            self.editor.update(cx, |e, cx| e.focus(window, cx));
        }
    }

    fn switcher_up(&mut self, _: &SwitcherUp, _: &mut Window, cx: &mut Context<Self>) {
        if let Some(s) = &mut self.switcher {
            s.selected = s.selected.saturating_sub(1);
            s.scroll.scroll_to_item(s.selected);
            cx.notify();
        }
    }

    fn switcher_down(&mut self, _: &SwitcherDown, _: &mut Window, cx: &mut Context<Self>) {
        let n = self.switcher_results(cx).len();
        if let Some(s) = &mut self.switcher {
            s.selected = (s.selected + 1).min(n.saturating_sub(1));
            s.scroll.scroll_to_item(s.selected);
            cx.notify();
        }
    }

    /// The ⌘O / ⌘P panel, centred over the content surface (whose left
    /// edge is at `surface_left`); a click anywhere else closes it.
    fn render_switcher(&self, surface_left: f32, window: &Window, cx: &mut Context<Self>) -> Option<impl IntoElement + use<>> {
        const TOP: f32 = 90.;
        // 13 pt rows, 28 pt tall, as in AppKit menus and pickers.
        const ROW: f32 = 28.;
        // Room for ten and a half rows: the half row shows there is more
        // below. In a short window, whatever fits under the search field.
        let fits = f32::from(window.viewport_size().height) - TOP - 52. - 24.;
        let list_height = px(fits.clamp(ROW * 2.5, ROW * 10.5));
        let s = self.switcher.as_ref()?;
        let scroll = s.scroll.clone();
        let theme = cx.theme();
        let query_empty = s.input.read(cx).value().is_empty();
        let commands = matches!(s.kind, PickerKind::Commands(_) | PickerKind::Choose { .. });
        let notes = matches!(s.kind, PickerKind::Notes);
        let title = match &s.kind {
            PickerKind::Prompt { title, .. } => title.clone(),
            _ => None,
        };
        // The selected row: accent fill, white text, as a focused list.
        let (accent, muted, white) = (theme.accent, theme.muted_foreground, gpui::white());
        let entity = cx.entity();
        let rows: Vec<_> = self
            .switcher_results(cx)
            .into_iter()
            .enumerate()
            .map(|(i, row)| {
                let entity = entity.clone();
                h_flex()
                    .id(i)
                    .flex_none()
                    .h(px(ROW))
                    .px_3()
                    .rounded_md()
                    .gap_2()
                    .text_size(px(13.))
                    .when(i == s.selected, |d| d.bg(accent).text_color(white))
                    .when(commands, |d| d.justify_between())
                    .child(SharedString::from(row.title))
                    .child(
                        div()
                            .text_size(px(11.))
                            .text_color(if i == s.selected { white.opacity(0.85) } else { muted })
                            .child(SharedString::from(row.detail)),
                    )
                    .on_click(move |_: &ClickEvent, window, cx| {
                        entity.update(cx, |ws, cx| ws.switcher_confirm(Some(i), window, cx));
                    })
            })
            .collect();
        let has_rows = !rows.is_empty();
        let list = div()
            .relative()
            .py_1()
            .child(gpui_kit::base::ScrollBounce::new(
                "picker-scroll",
                &scroll,
                v_flex()
                    .id("picker-rows")
                    .px_1()
                    .max_h(list_height)
                    .track_scroll(&scroll)
                    .overflow_y_scroll()
                    .children(rows),
            ))
            .vertical_scrollbar(&scroll);
        Some(
            div()
                .absolute()
                .inset_0()
                .flex()
                .justify_center()
                .items_start()
                .pt(px(TOP))
                // At least 16 pt clear of the surface's edges.
                .pl(px(surface_left + 16.))
                .pr(px(MARGIN + 16.))
                .on_mouse_down(MouseButton::Left, cx.listener(|ws, _: &MouseDownEvent, w, cx| ws.close_switcher(&CloseSwitcher, w, cx)))
                .child(
                    v_flex()
                        .key_context("Switcher")
                        .on_action(cx.listener(Self::close_switcher))
                        .on_action(cx.listener(Self::switcher_up))
                        .on_action(cx.listener(Self::switcher_down))
                        .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
                        .flex_1()
                        .max_w(px(560.))
                        .rounded(px(12.))
                        .border_1()
                        .border_color(theme.border)
                        .bg(theme.popover)
                        .shadow_lg()
                        .overflow_hidden()
                        .when_some(title, |d, title| {
                            d.child(div().px_3().pt_2().text_size(px(11.)).text_color(muted).child(title))
                        })
                        .child(div().px_2().py_1().child(Input::new(&s.input).appearance(false).large()))
                        .when(has_rows, |d| d.child(div().h(px(1.)).bg(theme.border)).child(list))
                        .when(query_empty && notes && self.index.notes.is_empty(), |d| d.child(div().p_3().text_color(muted).child("No notes yet"))),
                ),
        )
    }

    // -- Sidebar resizing ---------------------------------------------------

    fn on_resize_move(&mut self, e: &MouseMoveEvent, _: &mut Window, cx: &mut Context<Self>) {
        let Some(grab) = self.resize_grab else { return };
        if e.pressed_button != Some(MouseButton::Left) {
            self.end_resize(cx);
            return;
        }
        self.sidebar_width = (e.position.x - grab).clamp(px(SIDEBAR_MIN), px(SIDEBAR_MAX));
        cx.notify();
    }

    fn end_resize(&mut self, cx: &mut Context<Self>) {
        if self.resize_grab.take().is_some() {
            let mut s = AppState::load();
            s.sidebar_width = f32::from(self.sidebar_width);
            s.save();
            cx.notify();
        }
    }

    /// Where the sidebar is this frame (0 hidden … 1 shown), asking for the
    /// next frame while it slides.
    fn sidebar_frame(&mut self, window: &mut Window, cx: &mut Context<Self>) -> f32 {
        if let Some(slide) = &mut self.sidebar_slide {
            slide.frames += 1;
            // A first frame that had to re-wrap a long note doesn't eat the
            // slide: from the second frame on, it runs from where the first
            // frame left it.
            if slide.frames == 2
                && let Some(one_frame_ago) = Instant::now().checked_sub(Duration::from_micros(16_667))
            {
                slide.start = slide.start.max(one_frame_ago);
            }
        }
        if self.sidebar_slide.as_ref().is_some_and(Slide::done) {
            self.sidebar_slide = None;
            self.editor.update(cx, |e, cx| e.set_live_resize(None, cx));
        }
        if self.sidebar_slide.is_some() {
            window.request_animation_frame();
        }
        self.sidebar_position()
    }
}


impl Focusable for Workspace {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus_handle.clone()
    }
}

impl Render for Workspace {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let has_vault = self.vault.is_some();
        let has_note = self.editor.read(cx).path().is_some();
        // 0 hidden … 1 shown; between while the sidebar slides.
        let shown = if has_vault { self.sidebar_frame(window, cx) } else { 0. };
        self.viewport_width = window.viewport_size().width;
        // Whole device pixels, so the surface's hairline stays crisp as it moves.
        let scale = window.scale_factor();
        let snap = |x: f32| (x * scale).round() / scale;
        let sidebar_width = f32::from(self.sidebar_width);
        let sidebar_left = snap(-(1. - shown) * sidebar_width);
        let surface_left = snap(MARGIN + shown * sidebar_width);
        let switcher = self.render_switcher(surface_left, window, cx);
        let c = SystemColors::get(cx);
        let theme = cx.theme();
        let muted = theme.muted_foreground;
        let resizing = self.resize_grab.is_some();

        // The backdrop around the surface moves the window, as a title bar
        // does; a double click in the title bar's height zooms it.
        let drag = |e: &MouseDownEvent, window: &mut Window, _: &mut App| {
            if e.click_count == 2 {
                if e.position.y < px(TITLE_BAR) {
                    window.titlebar_double_click();
                }
            } else {
                window.start_window_move();
            }
        };
        let margin = |id: &'static str| div().id(id).absolute().on_mouse_down(MouseButton::Left, drag);

        let surface = div()
            .id("surface")
            .absolute()
            .top(px(MARGIN))
            .bottom(px(MARGIN))
            .right(px(MARGIN))
            .left(px(surface_left))
            .rounded(px(SURFACE_RADIUS))
            .border_hairline()
            .border_color(c.separator)
            .bg(theme.background)
            .shadow(surface_shadow(&c))
            .overflow_hidden()
            .when(self.show_planner, |d| d.child(self.planner.clone()))
            .when(!self.show_planner, |d| d.child(self.editor.clone()))
            .when(!has_note && !self.show_planner, |d| {
                d.child(
                    v_flex()
                        .absolute()
                        .inset_0()
                        .items_center()
                        .justify_center()
                        .gap_2()
                        .text_color(muted)
                        .text_size(px(13.))
                        .when(has_vault, |d| d.child("No note open").child(div().text_size(px(11.)).child("⌘N new note · ⌘O open")))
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
            });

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
            .on_action(cx.listener(Self::toggle_planner))
            .on_action(cx.listener(|ws, _: &Save, _, cx| ws.editor.update(cx, |e, cx| e.save(cx))))
            .on_mouse_move(cx.listener(Self::on_resize_move))
            .on_mouse_up(MouseButton::Left, cx.listener(|ws, _, _, cx| ws.end_resize(cx)))
            .relative()
            .size_full()
            .overflow_hidden()
            // Transparent: the system material behind the window is the backdrop.
            .when(self.sidebar_material.is_none(), |d| d.bg(c.backdrop()))
            .text_color(theme.foreground)
            // The sidebar, full width even while it slides (it moves, it
            // doesn't squeeze), on the backdrop.
            .when(shown > 0., |d| {
                d.child(
                    div()
                        .absolute()
                        .top_0()
                        .bottom_0()
                        .left(px(sidebar_left))
                        .w(self.sidebar_width)
                        .child(self.sidebar.clone()),
                )
            })
            .child(surface)
            // The margins: above, right of and below the surface, and left
            // of it where the sidebar doesn't reach.
            .child(margin("margin-top").top_0().left(px(surface_left - MARGIN)).right_0().h(px(MARGIN)))
            .child(margin("margin-right").top_0().bottom_0().right_0().w(px(MARGIN)))
            .child(margin("margin-bottom").bottom_0().left(px(surface_left - MARGIN)).right_0().h(px(MARGIN)))
            .when(shown < 1., |d| d.child(margin("margin-left").top_0().bottom_0().left(px(surface_left - MARGIN)).w(px(MARGIN))))
            // The gap between the sidebar and the surface resizes the sidebar.
            .when(shown >= 1., |d| {
                d.child(
                    div()
                        .id("sidebar-resize")
                        .absolute()
                        .top_0()
                        .bottom_0()
                        .left(self.sidebar_width - px(2.))
                        .w(px(MARGIN + 4.))
                        .cursor_col_resize()
                        .on_mouse_down(MouseButton::Left, cx.listener(|ws, e: &MouseDownEvent, _, cx| {
                            ws.resize_grab = Some(e.position.x - ws.sidebar_width);
                            cx.stop_propagation();
                        })),
                )
            })
            // While resizing, the pointer keeps its shape over the surface.
            .when(resizing, |d| d.child(div().id("resize-cover").absolute().inset_0().cursor_col_resize()))
            .when(has_vault, |d| d.child(self.render_sidebar_button(window, cx)))
            .children(switcher)
            .when(!self.notices.is_empty(), |d| d.child(self.render_notices(surface_left, cx)))
    }
}

impl Workspace {
    /// The sidebar button, beside the traffic lights. It stays put while the
    /// sidebar slides under it (so a second click undoes the first), over
    /// the backdrop or, with the sidebar hidden, over the content surface.
    fn render_sidebar_button(&self, window: &Window, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let c = SystemColors::get(cx);
        let (w, h) = SIDEBAR_BUTTON;
        let tip: SharedString = if self.sidebar_visible { "Hide Sidebar" } else { "Show Sidebar" }.into();
        // It dims with the traffic lights when the window isn't active.
        let glyph = if window.is_window_active() { c.secondary_label } else { c.tertiary_label };
        div()
            .id("sidebar-button")
            .absolute()
            .top(px(LIGHTS - h / 2.))
            .left(px(SIDEBAR_BUTTON_LEFT))
            .w(px(w))
            .h(px(h))
            .flex()
            .items_center()
            .justify_center()
            .rounded(px(h / 2.))
            .hover(|s| s.bg(c.tertiary_fill))
            .active(|s| s.bg(c.fill))
            // Not a window drag, as the title bar strip under it is.
            .on_mouse_down(MouseButton::Left, |_, _, cx| cx.stop_propagation())
            .on_click(cx.listener(|ws, _: &ClickEvent, _, cx| ws.set_sidebar_visible(!ws.sidebar_visible, cx)))
            .tooltip(move |window, cx| gpui_kit::component::tooltip::Tooltip::new(tip.clone()).build(window, cx))
            .child(gpui::svg().path("safire/sidebar-left.svg").w(px(22.)).h(px(17.)).text_color(glyph))
    }

    /// Notices, stacked at the bottom centre of the content surface: a small
    /// popover-like capsule each.
    fn render_notices(&self, surface_left: f32, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let theme = cx.theme();
        v_flex()
            .absolute()
            .bottom(px(MARGIN + 16.))
            .left(px(surface_left))
            .right(px(MARGIN))
            .items_center()
            .gap_2()
            .children(self.notices.iter().map(|(id, text)| {
                div()
                    .id(("notice", *id))
                    .max_w(px(460.))
                    .px_3()
                    .py(px(7.))
                    .rounded(px(10.))
                    .border_1()
                    .border_color(theme.border)
                    .bg(theme.popover)
                    .text_color(theme.popover_foreground)
                    .shadow_md()
                    .text_size(px(13.))
                    .child(text.clone())
            }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ease_runs_from_start_to_end_without_overshoot() {
        assert!(ease(0.).abs() < 1e-4);
        assert!((ease(1.) - 1.).abs() < 1e-4);
        // Symmetric, as ease-in-ease-out is.
        assert!((ease(0.5) - 0.5).abs() < 1e-3);
        assert!((ease(0.25) + ease(0.75) - 1.).abs() < 1e-3);
        let mut last = 0.;
        for i in 0..=100 {
            let v = ease(i as f32 / 100.);
            assert!((0. ..=1.).contains(&v) && v >= last, "not monotonic at {i}: {v}");
            last = v;
        }
    }

    #[test]
    fn sliding_back_part_way_takes_part_of_the_time() {
        let slide = Slide { from: 0.4, to: 0., start: Instant::now(), duration: SIDEBAR_SLIDE.mul_f32(0.4), frames: 0 };
        assert!((slide.position() - 0.4).abs() < 0.05);
        assert!(!slide.done());
    }

    #[test]
    fn surface_corners_are_concentric_with_the_window() {
        // macOS 27 rounds this window's corners at 16 pt.
        assert_eq!(SURFACE_RADIUS + MARGIN, 16.);
    }
}
