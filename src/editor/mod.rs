//! The Markdown editor: a custom GPUI element with Obsidian-style Live Preview.

mod buffer;
mod commands;
mod disk_sync;
mod element;
pub mod layout;
pub mod style;

use std::collections::HashSet;
use std::ops::Range;
use std::path::PathBuf;
use std::rc::Rc;
use std::time::{Duration, Instant};

use gpui::{
    App, AppContext, Bounds, ClickEvent, Context, CursorStyle, Entity, EntityInputHandler, EventEmitter, FocusHandle,
    Focusable, FontWeight, InteractiveElement, IntoElement, KeyBinding, MouseButton, MouseDownEvent,
    MouseMoveEvent, MouseUpEvent, ParentElement, Pixels, Point, Render, ScrollEvent, SharedString,
    StatefulInteractiveElement, Styled, Subscription, Task, UTF16Selection, Window, div, point,
    prelude::FluentBuilder, px,
};
use gpui_kit::component::{ActiveTheme as _, Sizable as _};
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::component::menu::{ContextMenuExt as _, PopupMenuItem};
use safire_markdown::Document;
use unicode_segmentation::UnicodeSegmentation;

pub use buffer::Selection;
pub use disk_sync::{DiskStatus, SyncIssue};
use buffer::{Buffer, EditKind};
use element::EditorElement;
use layout::{Bias, DocLayout, HitAction, ShapeCache};
use style::EditorStyle;

use crate::vault::VaultIndex;

/// Space above the inline title, from the top of the content surface: so
/// the title sits where it would in a plain window, below AppKit's 32 pt
/// title bar and the standard 20 pt content margin (the surface starts a
/// margin below the window's top). That is clear of the traffic lights and
/// the sidebar button when the sidebar is hidden and they are over it.
pub const TITLE_TOP: f32 = 32. + 20. - crate::workspace::MARGIN;
/// The strip above the title that drags the window, as a title bar does.
const DRAG_STRIP: f32 = TITLE_TOP - 10.;
/// The standard 20 pt margin from the content surface's edge (wider when the
/// column is centred at the readable width).
pub const SIDE_PAD: f32 = 20.;

gpui_kit::actions!(
    editor,
    [
        MoveLeft,
        MoveRight,
        MoveUp,
        MoveDown,
        MoveWordLeft,
        MoveWordRight,
        MoveLineStart,
        MoveLineEnd,
        MoveDocStart,
        MoveDocEnd,
        PageUp,
        PageDown,
        SelectLeft,
        SelectRight,
        SelectUp,
        SelectDown,
        SelectWordLeft,
        SelectWordRight,
        SelectLineStart,
        SelectLineEnd,
        SelectDocStart,
        SelectDocEnd,
        SelectPageUp,
        SelectPageDown,
        SelectAll,
        Backspace,
        Delete,
        DeleteWordLeft,
        DeleteWordRight,
        DeleteToLineStart,
        DeleteToLineEnd,
        Newline,
        SoftNewline,
        Tab,
        Outdent,
        Undo,
        Redo,
        Copy,
        Cut,
        Paste,
        Bold,
        Italic,
        Strikethrough,
        Highlight,
        InlineCode,
        InsertLink,
        ToggleTask,
        ToggleChecklistNote,
        Heading0,
        Heading1,
        Heading2,
        Heading3,
        Heading4,
        Heading5,
        Heading6,
        MoveLineUp,
        MoveLineDown,
        DuplicateLine,
        DeleteLine,
        InsertTable,
        TableAddRow,
        TableAddColumn,
        TableDeleteRow,
        TableDeleteColumn,
        Cancel,
        ShowCharacterPalette,
        Find,
        FindNext,
        FindPrevious,
        CloseFind,
        FindAndReplace,
        UseSelectionForFind,
        JumpToSelection,
        PasteAndMatchStyle,
        DeleteSelection,
        MakeUpperCase,
        MakeLowerCase,
        Capitalize,
        StartSpeaking,
    ]
);

/// The find bar's own key; the editor's commands and their shortcuts are in
/// `commands`.
pub fn init(cx: &mut App) {
    cx.bind_keys([KeyBinding::new("escape", CloseFind, Some("FindBar"))]);
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Mode {
    /// Live Preview: markup appears around the caret.
    Editing,
    /// Rendered note: no caret, no editing, comments hidden.
    Reading,
}

#[derive(Clone, Debug)]
pub enum EditorEvent {
    Edited,
    Saved,
    OpenNote(String),
    TitleCommitted(String),
    ModeChanged,
    /// Open another file (e.g. a conflict copy) in the editor.
    OpenPath(PathBuf),
    /// The note was closed from inside the editor.
    Closed,
    /// The note's file is gone; the workspace should look for where it went.
    FileMissing,
    /// A task's box was clicked in a Dataview block: check it off or reopen
    /// it (a vault-relative path, the line and its text when it was read).
    ToggleTaskIn { path: String, line: usize, raw: String },
}

#[derive(Clone, Copy, PartialEq, Eq)]
enum DragMode {
    Char,
    Word(usize, usize),
    Line(usize, usize),
}

pub struct FindState {
    pub input: Entity<InputState>,
    /// Shown by Find and Replace (⌥⌘F).
    pub replace: Option<Entity<InputState>>,
    pub matches: Vec<Range<usize>>,
    pub current: usize,
    _subscriptions: Vec<Subscription>,
}

pub struct Completion {
    /// Offset right after `[[`.
    pub start: usize,
    pub items: Vec<String>,
    pub selected: usize,
}

pub struct Editor {
    focus_handle: FocusHandle,
    pub(crate) buffer: Buffer,
    pub(crate) doc: Rc<Document>,
    pub(crate) selection: Selection,
    marked: Option<Range<usize>>,
    goal_x: Option<Pixels>,
    pub(crate) mode: Mode,
    pub(crate) scroll_y: Pixels,
    pub(crate) style: EditorStyle,
    pub(crate) layout: Option<Rc<DocLayout>>,
    layout_key: Option<LayoutKey>,
    pub(crate) shape_cache: ShapeCache,
    /// Element bounds and text column from the last prepaint.
    pub(crate) bounds: Option<Bounds<Pixels>>,
    pub(crate) column_x: Pixels,
    pub(crate) column_width: Pixels,
    /// How long wrapping the whole note at a new width took, last time.
    rewrap_cost: Duration,
    /// While the sidebar slides: the narrower of the text column's widths
    /// before and after (see [`Self::set_live_resize`]).
    live_width_cap: Option<Pixels>,
    pub(crate) autoscroll: bool,
    /// Scroll this offset into view (centred when `true`) at the next
    /// layout, without moving the caret (plugins' `editor.scrollTo`).
    pub(crate) scroll_target: Option<(usize, bool)>,
    /// AppKit scrolls the editor (see `native_scroll`): the offset follows
    /// an invisible NSScrollView, rubber-banding included.
    #[cfg(target_os = "macos")]
    pub(crate) native_scroll: Option<crate::native_scroll::NativeScroll>,
    /// `scroll_y` as last synced with the native scroll view: a different
    /// value means the editor moved it itself (to the caret, a match…).
    pub(crate) native_seen: Pixels,
    pub(crate) cursor_visible: bool,
    blink_epoch: usize,
    drag: Option<DragMode>,
    pub(crate) folded: HashSet<usize>,
    pub(crate) completion: Option<Completion>,
    pub(crate) index: Rc<VaultIndex>,
    pub(crate) path: Option<PathBuf>,
    title: Entity<InputState>,
    save_task: Option<Task<()>>,
    pub(crate) disk: disk_sync::DiskState,
    pub(crate) issue: Option<SyncIssue>,
    pub(crate) scrollbar_until: Option<Instant>,
    pub(crate) find: Option<FindState>,
    _subscriptions: Vec<Subscription>,
}

#[derive(Clone, PartialEq)]
struct LayoutKey {
    version: u64,
    selection: Range<usize>,
    marked: Option<Range<usize>>,
    mode: Mode,
    width: i32,
    style_dark: bool,
    folded: usize,
    /// Dataview outputs shown changed.
    dataview: u64,
}

impl EventEmitter<EditorEvent> for Editor {}

impl Focusable for Editor {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus_handle.clone()
    }
}

impl Editor {
    pub fn new(window: &mut Window, cx: &mut Context<Self>) -> Self {
        let title = cx.new(|cx| InputState::new(window, cx).placeholder("Untitled"));
        let subscriptions = vec![cx.subscribe_in(&title, window, Self::on_title_event)];
        let focus_handle = cx.focus_handle();
        #[cfg(target_os = "macos")]
        let native_scroll = Self::install_native_scroll(window, cx);
        let mut editor = Self {
            focus_handle,
            buffer: Buffer::new(String::new()),
            doc: Rc::new(safire_markdown::parse("")),
            selection: Selection::default(),
            marked: None,
            goal_x: None,
            mode: if crate::settings::Settings::get(cx).opens_in_reading() { Mode::Reading } else { Mode::Editing },
            scroll_y: px(0.),
            style: EditorStyle::from_theme(cx),
            layout: None,
            layout_key: None,
            shape_cache: ShapeCache::default(),
            bounds: None,
            column_x: px(0.),
            column_width: px(600.),
            rewrap_cost: Duration::ZERO,
            live_width_cap: None,
            autoscroll: false,
            scroll_target: None,
            #[cfg(target_os = "macos")]
            native_scroll: None,
            native_seen: px(0.),
            cursor_visible: true,
            blink_epoch: 0,
            drag: None,
            folded: HashSet::new(),
            completion: None,
            index: Rc::new(VaultIndex::default()),
            path: None,
            title,
            save_task: None,
            disk: Default::default(),
            issue: None,
            scrollbar_until: None,
            find: None,
            _subscriptions: subscriptions,
        };
        #[cfg(target_os = "macos")]
        {
            editor.native_scroll = native_scroll;
        }
        editor
    }

    /// Take AppKit's scroll offset for this frame, once, before anything is
    /// placed by it (the title here, the text in `prepaint`), unless the
    /// editor moved the content itself since the last frame.
    fn follow_native_scroll(&mut self) {
        #[cfg(target_os = "macos")]
        if let Some(native) = &self.native_scroll
            && self.scroll_y == self.native_seen
        {
            self.scroll_y = px(native.offset());
            self.native_seen = self.scroll_y;
        }
    }

    /// The content is where AppKit's scroll view put it (no move of the
    /// editor's own since `follow_native_scroll`).
    pub(crate) fn following_native(&self) -> bool {
        #[cfg(target_os = "macos")]
        {
            self.native_scroll.is_some() && self.scroll_y == self.native_seen
        }
        #[cfg(not(target_os = "macos"))]
        {
            false
        }
    }

    /// AppKit's scroll view, unless `SAFIRE_NATIVE_SCROLL=0` (to compare).
    #[cfg(target_os = "macos")]
    fn install_native_scroll(window: &mut Window, cx: &mut Context<Self>) -> Option<crate::native_scroll::NativeScroll> {
        if std::env::var("SAFIRE_NATIVE_SCROLL").is_ok_and(|v| v == "0") {
            return None;
        }
        let (tx, mut rx) = futures::channel::mpsc::unbounded::<()>();
        let native = crate::native_scroll::NativeScroll::install(window, move || {
            let _ = tx.unbounded_send(());
        })?;
        // A text view's: it stretches even when the note fits.
        native.set_always_bounce(true);
        // Redraw whenever AppKit moves the content (tracking, inertia, bounce).
        // `SAFIRE_SCROLL_DEBUG=1` logs where AppKit put it, frame by frame.
        let debug = std::env::var_os("SAFIRE_SCROLL_DEBUG").is_some();
        let started = Instant::now();
        cx.spawn(async move |this, cx| {
            use futures::StreamExt as _;
            while rx.next().await.is_some() {
                while rx.try_recv().is_ok() {}
                let alive = this.update(cx, |e, cx| {
                    if debug && let Some(native) = &e.native_scroll {
                        eprintln!("appkit {:>7.1} ms  y={:.1}", started.elapsed().as_secs_f64() * 1000., native.offset());
                    }
                    cx.notify();
                });
                if alive.is_err() {
                    break;
                }
            }
        })
        .detach();
        Some(native)
    }

    // -- Document lifecycle -------------------------------------------------

    pub fn open(&mut self, path: PathBuf, file: crate::disk::NoteFile, window: &mut Window, cx: &mut Context<Self>) {
        self.save(cx);
        let title = path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
        self.path = Some(path);
        self.set_disk_state(&file);
        self.buffer.reset(file.text);
        self.reparse();
        // Start below the frontmatter so properties open rendered.
        let start = self
            .doc
            .blocks
            .iter()
            .find(|b| matches!(b.kind, safire_markdown::BlockKind::Frontmatter) && b.range.start == 0)
            .map(|b| (b.range.end + 1).min(self.buffer.len()))
            .unwrap_or(0);
        self.selection = Selection::caret(start);
        self.marked = None;
        self.goal_x = None;
        self.scroll_y = px(0.);
        self.folded.clear();
        self.completion = None;
        self.layout = None;
        self.layout_key = None;
        self.title.update(cx, |t, cx| t.set_value(title, window, cx));
        self.refresh_find(cx);
        cx.notify();
    }

    pub fn close(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.save(cx);
        self.path = None;
        self.disk = Default::default();
        self.issue = None;
        self.buffer.reset(String::new());
        self.reparse();
        self.selection = Selection::caret(0);
        self.title.update(cx, |t, cx| t.set_value("", window, cx));
        cx.notify();
    }

    pub fn path(&self) -> Option<&PathBuf> {
        self.path.as_ref()
    }

    pub fn set_path(&mut self, path: PathBuf, window: &mut Window, cx: &mut Context<Self>) {
        let title = path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default();
        self.path = Some(path);
        self.title.update(cx, |t, cx| t.set_value(title, window, cx));
        cx.notify();
    }

    pub fn reset_title(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        let title = self
            .path
            .as_ref()
            .and_then(|p| p.file_stem())
            .map(|s| s.to_string_lossy().to_string())
            .unwrap_or_default();
        self.title.update(cx, |t, cx| t.set_value(title, window, cx));
    }

    pub fn set_mode(&mut self, mode: Mode, window: &mut Window, cx: &mut Context<Self>) {
        if self.mode == mode {
            return;
        }
        self.mode = mode;
        self.completion = None;
        self.marked = None;
        self.layout_key = None;
        window.focus(&self.focus_handle, cx);
        cx.emit(EditorEvent::ModeChanged);
        cx.notify();
    }

    pub fn mode(&self) -> Mode {
        self.mode
    }

    pub fn text(&self) -> &str {
        self.buffer.text()
    }

    pub fn is_dirty(&self) -> bool {
        self.buffer.is_dirty()
    }

    /// Replace the text after an external change, keeping the caret nearby.
    pub fn set_index(&mut self, index: Rc<VaultIndex>, cx: &mut Context<Self>) {
        self.index = index;
        self.layout_key = None;
        cx.notify();
    }

    fn schedule_save(&mut self, cx: &mut Context<Self>) {
        self.save_task = Some(cx.spawn(async move |this, cx| {
            cx.background_executor().timer(Duration::from_millis(600)).await;
            let _ = this.update(cx, |editor, cx| editor.save(cx));
        }));
    }

    pub(crate) fn reparse(&mut self) {
        let started = Instant::now();
        self.doc = Rc::new(safire_markdown::parse(self.buffer.text()));
        if std::env::var_os("SAFIRE_TIMING").is_some() {
            eprintln!("parse: {:.2} ms", started.elapsed().as_secs_f64() * 1000.);
        }
    }

    pub fn focus(&self, window: &mut Window, cx: &mut App) {
        window.focus(&self.focus_handle, cx);
    }

    pub fn focus_handle_is_focused(&self, window: &Window) -> bool {
        self.focus_handle.is_focused(window)
    }

    /// Put the caret on `line` (zero-based) and scroll it into view.
    pub fn reveal_line(&mut self, line: usize, window: &mut Window, cx: &mut Context<Self>) {
        let line = line.min(self.buffer.line_count().saturating_sub(1));
        let at = self.doc.lines.get(line).map(|l| l.content.start).unwrap_or_else(|| self.buffer.line_range(line).start);
        self.set_selection(Selection::caret(at), cx);
        self.focus(window, cx);
    }

    /// The note is marked `checklist: true` (see the planner).
    pub fn is_checklist(&self) -> bool {
        self.path.is_some()
            && safire_markdown::properties::parse_properties(self.buffer.text()).is_true(crate::tasks::index::CHECKLIST)
    }

    /// File ▸ Mark as Checklist: add or remove `checklist: true`.
    fn toggle_checklist_note(&mut self, _: &ToggleChecklistNote, _: &mut Window, cx: &mut Context<Self>) {
        use safire_markdown::properties::{remove_property, set_property};
        let key = crate::tasks::index::CHECKLIST;
        let text = self.buffer.text();
        let next = if self.is_checklist() { remove_property(text, key) } else { set_property(text, key, "true") };
        let edits = crate::merge::edits(text, &next);
        self.apply_anywhere(edits, cx);
    }

    /// An edit from a click or a command (property checkboxes, the
    /// checklist mark) that applies in Reading view too, without moving the
    /// view.
    fn apply_anywhere(&mut self, edits: Vec<(Range<usize>, String)>, cx: &mut Context<Self>) {
        if self.path.is_none() || self.disk.read_only || edits.is_empty() {
            return;
        }
        let sel = self.selection;
        let sel = Selection::new(commands::map_offset(sel.anchor, &edits), commands::map_offset(sel.head, &edits));
        let mode = std::mem::replace(&mut self.mode, Mode::Editing);
        self.apply(edits, sel, EditKind::Other, cx);
        self.mode = mode;
        self.autoscroll = false;
        if mode == Mode::Reading {
            self.layout_key = None;
        }
    }

    /// The edit that checks off or reopens the task on `line`. Tasks with
    /// dates or a recurrence behave as in the Obsidian Tasks plugin: they get
    /// a done date, and a recurring one gets its next occurrence above.
    pub(crate) fn toggle_task_edit(&self, line: usize) -> Option<(Range<usize>, String)> {
        let range = self.buffer.line_range(line);
        let task = safire_markdown::tasks::TaskLine::parse(self.buffer.slice(range.clone()))?;
        let text = if task.task().is_open() {
            let done = task.complete(crate::tasks::today());
            done.next.into_iter().chain(done.line).collect::<Vec<_>>().join("\n")
        } else {
            let mut task = task;
            task.reopen();
            task.into_text()
        };
        Some((range, text))
    }

    /// Put the caret at the end of the inline title.
    pub(crate) fn focus_title_end(&self, window: &mut Window, cx: &mut App) {
        self.title.update(cx, |t, cx| {
            let len = t.value().len();
            t.focus(window, cx);
            t.set_selected_range(len..len, cx);
        });
    }

    pub fn focus_title(&self, window: &mut Window, cx: &mut App) {
        self.title.update(cx, |t, cx| {
            t.focus(window, cx);
            t.select_all(window, cx);
        });
    }

    // -- Editing primitives -------------------------------------------------

    /// Apply edits (in current coordinates) and set the new selection.
    pub(crate) fn apply(
        &mut self,
        edits: Vec<(Range<usize>, String)>,
        selection: Selection,
        kind: EditKind,
        cx: &mut Context<Self>,
    ) {
        if self.path.is_none() || self.mode == Mode::Reading {
            return;
        }
        if edits.is_empty() {
            self.set_selection(selection, cx);
            return;
        }
        self.shift_folded(&edits);
        let before = self.selection;
        self.buffer.edit(edits, before, selection, kind);
        self.reparse();
        self.selection = Selection::new(self.buffer.clamp(selection.anchor), self.buffer.clamp(selection.head));
        self.marked = None;
        self.goal_x = None;
        self.autoscroll = true;
        self.pause_blink(cx);
        self.update_completion(true);
        self.refresh_find(cx);
        self.schedule_save(cx);
        cx.emit(EditorEvent::Edited);
        cx.notify();
    }

    /// Keep folded-callout anchors pointing at their headers through edits.
    pub(crate) fn shift_folded(&mut self, edits: &[(Range<usize>, String)]) {
        if self.folded.is_empty() {
            return;
        }
        let mut shifted = HashSet::new();
        for &anchor in &self.folded {
            let mut delta: isize = 0;
            let mut dropped = false;
            for (r, s) in edits {
                if r.end <= anchor && !(r.start == anchor && r.is_empty()) {
                    delta += s.len() as isize - r.len() as isize;
                } else if r.start < anchor && anchor < r.end {
                    dropped = true;
                }
            }
            if !dropped {
                shifted.insert((anchor as isize + delta) as usize);
            }
        }
        self.folded = shifted;
    }

    pub(crate) fn replace(&mut self, range: Range<usize>, text: &str, kind: EditKind, cx: &mut Context<Self>) {
        let caret = range.start + text.len();
        self.apply(vec![(range, text.to_string())], Selection::caret(caret), kind, cx);
    }

    pub(crate) fn set_selection(&mut self, selection: Selection, cx: &mut Context<Self>) {
        let selection = Selection::new(self.buffer.clamp(selection.anchor), self.buffer.clamp(selection.head));
        if selection != self.selection {
            self.selection = selection;
            self.buffer.break_undo_group();
        }
        self.autoscroll = true;
        self.pause_blink(cx);
        self.update_completion(false);
        cx.notify();
    }

    pub(crate) fn pause_blink(&mut self, cx: &mut Context<Self>) {
        self.cursor_visible = true;
        self.blink_epoch += 1;
        let epoch = self.blink_epoch;
        cx.spawn(async move |this, cx| {
            loop {
                cx.background_executor().timer(Duration::from_millis(530)).await;
                let keep = this
                    .update(cx, |e, cx| {
                        if e.blink_epoch != epoch {
                            return false;
                        }
                        e.cursor_visible = !e.cursor_visible;
                        cx.notify();
                        true
                    })
                    .unwrap_or(false);
                if !keep {
                    break;
                }
            }
        })
        .detach();
    }

    // -- Layout -------------------------------------------------------------

    pub(crate) fn ensure_layout(&mut self, width: Pixels, window: &mut Window, cx: &mut Context<Self>) {
        let key = LayoutKey {
            version: self.buffer.version(),
            selection: self.selection.range(),
            marked: self.marked.clone(),
            mode: self.mode,
            width: f32::from(width).round() as i32,
            style_dark: self.style.dark,
            folded: self.folded.iter().sum::<usize>() + self.folded.len(),
            dataview: crate::dataview::version(cx),
        };
        if self.layout.is_some() && self.layout_key.as_ref() == Some(&key) {
            return;
        }
        let input = layout::LayoutInput {
            text: self.buffer.text(),
            doc: &self.doc,
            // Reading view reveals nothing.
            selection: if self.mode == Mode::Reading { usize::MAX..usize::MAX } else { self.selection.range() },
            marked: self.marked.clone(),
            source: false,
            reading: self.mode == Mode::Reading,
            width,
            style: &self.style,
            folded: &self.folded,
            resolver: &*self.index,
            note: self.path.as_deref(),
        };
        let started = Instant::now();
        let layout = layout::layout_document(&input, window, cx, &mut self.shape_cache);
        // Most lines wrapped afresh (a new width, another note): what
        // re-wrapping the whole note costs.
        if self.shape_cache.mostly_new() {
            self.rewrap_cost = started.elapsed();
        }
        if std::env::var_os("SAFIRE_TIMING").is_some() {
            eprintln!("layout: {:.2} ms ({} lines)", started.elapsed().as_secs_f64() * 1000., layout.lines.len());
        }
        let pending = layout.pending_images;
        self.layout = Some(Rc::new(layout));
        self.layout_key = if pending { None } else { Some(key) };
    }

    /// The text column's width in `available` points: the readable width,
    /// or less with the standard margins on both sides.
    fn column_width_in(&self, available: Pixels) -> Pixels {
        (available - side_padding() * 2.).min(self.style.max_width).max(px(160.))
    }

    /// The text column's width this frame, for the editor `available`
    /// points wide. While the sidebar slides, a note too long to re-wrap
    /// every frame keeps the narrower of its widths before and after, so
    /// it wraps once (at the start or at the end) instead of stuttering.
    pub(crate) fn column_width_now(&self, available: Pixels) -> Pixels {
        /// Half a frame at 60 Hz.
        const REWRAP_BUDGET: Duration = Duration::from_millis(8);
        let width = self.column_width_in(available);
        match self.live_width_cap {
            Some(cap) if self.rewrap_cost > REWRAP_BUDGET => width.min(cap),
            _ => width,
        }
    }

    /// The editor is about to be resized to `end` points wide, a frame at
    /// a time (the sidebar slides); `None` once it is done.
    pub fn set_live_resize(&mut self, end: Option<Pixels>, cx: &mut Context<Self>) {
        let cap = end.map(|end| {
            let now = self.bounds.map_or(end, |b| b.size.width);
            self.column_width_in(now).min(self.column_width_in(end))
        });
        if cap != self.live_width_cap {
            self.live_width_cap = cap;
            cx.notify();
        }
    }

    pub(crate) fn caret_bounds(&self) -> Option<Bounds<Pixels>> {
        self.offset_bounds(self.selection.head)
    }

    pub(crate) fn offset_bounds(&self, offset: usize) -> Option<Bounds<Pixels>> {
        let layout = self.layout.as_ref()?;
        let offset = self.buffer.clamp(offset);
        layout.caret_bounds(self.buffer.line_of(offset), offset)
    }

    // -- For plugins (offsets in UTF-16 code units, like JavaScript) --------

    pub fn version(&self) -> u64 {
        self.buffer.version()
    }

    pub fn selection(&self) -> Selection {
        self.selection
    }

    /// A UTF-16 offset → a byte offset into the text (`None` past the end or
    /// inside a character).
    pub fn byte_offset(&self, utf16: usize) -> Option<usize> {
        let text = self.buffer.text();
        let mut units = 0;
        for (i, ch) in text.char_indices() {
            if units == utf16 {
                return Some(i);
            }
            units += ch.len_utf16();
            if units > utf16 {
                return None;
            }
        }
        (units == utf16).then_some(text.len())
    }

    /// A byte offset → a UTF-16 offset.
    pub fn utf16_offset(&self, byte: usize) -> usize {
        let text = self.buffer.text();
        let byte = byte.min(text.len());
        let byte = (0..=byte).rev().find(|b| text.is_char_boundary(*b)).unwrap_or(0);
        text[..byte].encode_utf16().count()
    }

    /// Apply a plugin's edits (byte ranges in the current text) as one undo
    /// step, in Reading view too. `false` if they overlap or the note is
    /// read-only.
    pub fn apply_external_edits(
        &mut self,
        mut edits: Vec<(Range<usize>, String)>,
        selection: Option<Selection>,
        reveal: bool,
        cx: &mut Context<Self>,
    ) -> bool {
        if self.path.is_none() || self.disk.read_only {
            return false;
        }
        edits.sort_by_key(|(r, _)| (r.start, r.end));
        if edits.windows(2).any(|w| w[0].0.end > w[1].0.start) || edits.iter().any(|(r, _)| r.end > self.buffer.len()) {
            return false;
        }
        if edits.is_empty() {
            if let Some(sel) = selection {
                self.set_selection(sel, cx);
            }
            return true;
        }
        let sel = selection.unwrap_or_else(|| {
            let s = self.selection;
            Selection::new(commands::map_offset(s.anchor, &edits), commands::map_offset(s.head, &edits))
        });
        self.buffer.break_undo_group();
        let mode = std::mem::replace(&mut self.mode, Mode::Editing);
        self.apply(edits, sel, EditKind::Other, cx);
        self.mode = mode;
        self.buffer.break_undo_group();
        self.autoscroll = reveal;
        if mode == Mode::Reading {
            self.layout_key = None;
        }
        true
    }

    /// Select (byte offsets) and, if asked, scroll the caret into view.
    pub fn select_external(&mut self, selection: Selection, reveal: bool, cx: &mut Context<Self>) {
        self.set_selection(selection, cx);
        self.autoscroll = reveal;
    }

    /// Scroll a byte offset into view without moving the caret.
    pub fn scroll_to_offset(&mut self, offset: usize, center: bool, cx: &mut Context<Self>) {
        self.scroll_target = Some((offset, center));
        cx.notify();
    }

    /// Replace the whole text (a plugin wrote the open note), as one undo
    /// step that keeps the caret nearby.
    pub fn replace_text_external(&mut self, text: &str, cx: &mut Context<Self>) -> bool {
        let edits = crate::merge::edits(self.buffer.text(), text);
        self.apply_external_edits(edits, None, false, cx)
    }

    pub(crate) fn max_scroll(&self) -> Pixels {
        let Some(bounds) = self.bounds else { return px(0.) };
        let Some(layout) = &self.layout else { return px(0.) };
        let content = self.style.top_inset() + layout.height + bounds.size.height * 0.4;
        (content - bounds.size.height).max(px(0.))
    }

    /// Point in window coordinates → point relative to the text column.
    fn to_column(&self, p: Point<Pixels>) -> Point<Pixels> {
        let top = self.bounds.map(|b| b.top()).unwrap_or(px(0.));
        point(p.x - self.column_x, p.y - top - self.style.top_inset() + self.scroll_y)
    }

    fn offset_at_point(&self, p: Point<Pixels>, bias: Bias) -> Option<usize> {
        let layout = self.layout.as_ref()?;
        Some(layout.offset_at(self.to_column(p), bias))
    }

    // -- Mouse --------------------------------------------------------------

    fn on_mouse_down(&mut self, event: &MouseDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        // The title bar is transparent: the strip above the note drags the
        // window (overlays drawn there, like the find bar, get clicks first).
        if let Some(bounds) = self.bounds
            && event.position.y < bounds.top() + px(DRAG_STRIP)
        {
            if event.click_count == 2 {
                window.titlebar_double_click();
            } else {
                window.start_window_move();
            }
            return;
        }
        window.focus(&self.focus_handle, cx);
        let local = self.to_column(event.position);
        if event.click_count == 1
            && !event.modifiers.shift
            && let Some(layout) = &self.layout
            && let Some(hit) = layout.hits.iter().find(|h| h.bounds.contains(&local)).cloned()
        {
            self.perform_hit(hit.action, event.modifiers.platform, cx);
            return;
        }
        let Some(offset) = self.offset_at_point(event.position, Bias::Right) else { return };
        if event.modifiers.platform && event.click_count == 1
            && let Some(action) = self.link_at(offset) {
                self.perform_hit(action, true, cx);
                return;
            }
        match event.click_count {
            2 => {
                let (a, b) = self.word_at(offset);
                self.drag = Some(DragMode::Word(a, b));
                self.set_selection(Selection::new(a, b), cx);
            }
            n if n >= 3 => {
                let line = self.buffer.line_of(offset);
                let r = self.buffer.line_range(line);
                let end = (r.end + 1).min(self.buffer.len());
                self.drag = Some(DragMode::Line(r.start, end));
                self.set_selection(Selection::new(r.start, end), cx);
            }
            _ => {
                self.drag = Some(DragMode::Char);
                if event.modifiers.shift {
                    self.set_selection(Selection::new(self.selection.anchor, offset), cx);
                } else {
                    self.set_selection(Selection::caret(offset), cx);
                }
            }
        }
    }

    fn on_right_mouse_down(&mut self, event: &MouseDownEvent, window: &mut Window, cx: &mut Context<Self>) {
        window.focus(&self.focus_handle, cx);
        if let Some(offset) = self.offset_at_point(event.position, Bias::Right) {
            let r = self.selection.range();
            if !(r.start <= offset && offset <= r.end && !r.is_empty()) {
                self.set_selection(Selection::caret(offset), cx);
            }
        }
    }

    fn on_mouse_move(&mut self, event: &MouseMoveEvent, _: &mut Window, cx: &mut Context<Self>) {
        let Some(drag) = self.drag else { return };
        if event.pressed_button != Some(MouseButton::Left) {
            self.drag = None;
            return;
        }
        // Scroll while dragging past the top or bottom edge.
        if let Some(bounds) = self.bounds {
            let edge = px(24.);
            let dy = if event.position.y < bounds.top() + edge {
                event.position.y - (bounds.top() + edge)
            } else if event.position.y > bounds.bottom() - edge {
                event.position.y - (bounds.bottom() - edge)
            } else {
                px(0.)
            };
            if dy != px(0.) {
                self.scroll_y = (self.scroll_y + dy * 0.5).clamp(px(0.), self.max_scroll());
            }
        }
        let Some(offset) = self.offset_at_point(event.position, Bias::Right) else { return };
        let selection = match drag {
            DragMode::Char => Selection::new(self.selection.anchor, offset),
            DragMode::Word(a, b) => {
                let (wa, wb) = self.word_at(offset);
                if offset < a { Selection::new(b, wa) } else { Selection::new(a, wb.max(b)) }
            }
            DragMode::Line(a, b) => {
                let line = self.buffer.line_of(offset);
                let r = self.buffer.line_range(line);
                if offset < a { Selection::new(b, r.start) } else { Selection::new(a, (r.end + 1).min(self.buffer.len())) }
            }
        };
        self.set_selection(selection, cx);
    }

    fn on_mouse_up(&mut self, _: &MouseUpEvent, _: &mut Window, _: &mut Context<Self>) {
        self.drag = None;
    }

    fn on_scroll(&mut self, event: &ScrollEvent, _: &mut Window, cx: &mut Context<Self>) {
        // AppKit scrolls: give it the trackpad's own event. The offset comes
        // back through the scroll view's bounds (see `prepaint`).
        #[cfg(target_os = "macos")]
        if event.source == gpui::ScrollSource::Pointer
            && let Some(native) = &self.native_scroll
            && native.forward_current_event()
        {
            if std::env::var_os("SAFIRE_SCROLL_DEBUG").is_some() {
                eprintln!("event   {:?} {:?}", event.touch_phase, event.delta);
            }
            self.show_scrollbar(cx);
            cx.stop_propagation();
            return;
        }
        let delta = event.delta.pixel_delta(self.style.line_height);
        let max = self.max_scroll();
        let next = (self.scroll_y - delta.y).clamp(px(0.), max);
        if next != self.scroll_y {
            self.scroll_y = next;
            self.show_scrollbar(cx);
        }
        cx.stop_propagation();
    }

    /// Show the overlay scrollbar for a moment.
    fn show_scrollbar(&mut self, cx: &mut Context<Self>) {
        self.scrollbar_until = Some(Instant::now() + Duration::from_millis(900));
        cx.notify();
        let until = self.scrollbar_until;
        cx.spawn(async move |this, cx| {
            cx.background_executor().timer(Duration::from_millis(950)).await;
            let _ = this.update(cx, |e, cx| {
                if e.scrollbar_until == until {
                    cx.notify();
                }
            });
        })
        .detach();
    }

    fn perform_hit(&mut self, action: HitAction, _cmd: bool, cx: &mut Context<Self>) {
        match action {
            HitAction::ToggleTask(at) => {
                let line = self.buffer.line_of(at);
                let edits = match self.toggle_task_edit(line) {
                    Some(edit) => vec![edit],
                    None => {
                        let state = self.buffer.text().as_bytes().get(at + 1).copied();
                        let new = if state == Some(b' ') { "x" } else { " " };
                        vec![(at + 1..at + 2, new.into())]
                    }
                };
                let sel = self.selection;
                let sel = Selection::new(commands::map_offset(sel.anchor, &edits), commands::map_offset(sel.head, &edits));
                self.apply(edits, sel, EditKind::Other, cx);
                self.autoscroll = false;
            }
            HitAction::ToggleProperty(at) => {
                let text = self.buffer.text();
                let end = text[at..].find('\n').map(|i| at + i).unwrap_or(text.len());
                let word = text[at..end].trim_end();
                let next = if word.eq_ignore_ascii_case("true") { "false" } else { "true" };
                let range = at..at + word.len();
                self.apply_anywhere(vec![(range, next.into())], cx);
            }
            HitAction::OpenNote(target) => cx.emit(EditorEvent::OpenNote(target)),
            HitAction::OpenUrl(url) => cx.open_url(&url),
            HitAction::ToggleCallout(anchor) => {
                if !self.folded.remove(&anchor) {
                    self.folded.insert(anchor);
                }
                cx.notify();
            }
            HitAction::ToggleTaskIn { path, line, raw } => cx.emit(EditorEvent::ToggleTaskIn { path, line, raw }),
        }
    }

    /// The link (wikilink, markdown link or URL) under a buffer offset.
    fn link_at(&self, offset: usize) -> Option<HitAction> {
        use safire_markdown::InlineKind as K;
        let line = self.doc.lines.get(self.buffer.line_of(offset))?;
        let inline = line
            .inlines
            .iter()
            .filter(|i| i.range.start <= offset && offset <= i.range.end)
            .find(|i| matches!(i.kind, K::WikiLink { .. } | K::Link { .. } | K::Autolink { .. } | K::Url { .. }))?;
        Some(match &inline.kind {
            K::WikiLink { target, .. } => HitAction::OpenNote(target.clone()),
            K::Link { url } if !url.contains("://") => HitAction::OpenNote(url.trim_end_matches(".md").replace("%20", " ")),
            K::Link { url } | K::Autolink { url } | K::Url { url } => HitAction::OpenUrl(url.clone()),
            _ => return None,
        })
    }

    fn on_drop_paths(&mut self, paths: &gpui::ExternalPaths, window: &mut Window, cx: &mut Context<Self>) {
        let at = self
            .offset_at_point(window.mouse_position(), Bias::Right)
            .unwrap_or(self.selection.head);
        let mut links = Vec::new();
        for path in paths.paths() {
            let Some(name) = self.index.import_file(path) else { continue };
            let is_note = name.ends_with(".md");
            let label = name.trim_end_matches(".md");
            links.push(if is_note { format!("[[{label}]]") } else { format!("![[{name}]]") });
        }
        if links.is_empty() {
            return;
        }
        let text = links.join("\n");
        window.focus(&self.focus_handle, cx);
        self.replace(at..at, &text, EditKind::Other, cx);
    }

    pub(crate) fn word_at(&self, offset: usize) -> (usize, usize) {
        let line = self.buffer.line_of(offset);
        let r = self.buffer.line_range(line);
        let text = self.buffer.slice(r.clone());
        let local = offset - r.start;
        for (start, word) in text.split_word_bound_indices() {
            let end = start + word.len();
            if local >= start && local < end || (local == end && end == text.len()) {
                if word.chars().all(char::is_whitespace) && local > 0 {
                    continue;
                }
                return (r.start + start, r.start + end);
            }
        }
        (offset, offset)
    }

    // -- Title --------------------------------------------------------------

    /// First offset after the frontmatter (where the body starts).
    fn first_text_offset(&self) -> usize {
        self.doc
            .blocks
            .iter()
            .find(|b| matches!(b.kind, safire_markdown::BlockKind::Frontmatter) && b.range.start == 0)
            .map(|b| (b.range.end + 1).min(self.buffer.len()))
            .unwrap_or(0)
    }

    fn on_title_event(&mut self, state: &Entity<InputState>, event: &InputEvent, window: &mut Window, cx: &mut Context<Self>) {
        match event {
            InputEvent::PressEnter { .. } => {
                let value = state.read(cx).value().to_string();
                cx.emit(EditorEvent::TitleCommitted(value));
                window.focus(&self.focus_handle, cx);
                self.set_selection(Selection::caret(self.first_text_offset()), cx);
            }
            InputEvent::Blur => {
                let value = state.read(cx).value().to_string();
                cx.emit(EditorEvent::TitleCommitted(value));
            }
            _ => {}
        }
    }

    // -- Completion ---------------------------------------------------------

    /// Refresh the `[[` suggestions. They open only while typing
    /// (`may_open`); moving the caret into an existing link never opens
    /// them, it only keeps an already open list in sync or closes it.
    pub(crate) fn update_completion(&mut self, may_open: bool) {
        if !may_open && self.completion.is_none() {
            return;
        }
        let head = self.selection.head;
        if !self.selection.is_empty() {
            self.completion = None;
            return;
        }
        let line = self.buffer.line_of(head);
        let r = self.buffer.line_range(line);
        let before = &self.buffer.text()[r.start..head];
        let Some(open) = before.rfind("[[") else {
            self.completion = None;
            return;
        };
        let query = &before[open + 2..];
        if query.contains("]]") || query.contains('|') || query.contains('#') {
            self.completion = None;
            return;
        }
        let start = r.start + open + 2;
        if !may_open && self.completion.as_ref().is_some_and(|c| c.start != start) {
            self.completion = None;
            return;
        }
        let items = self.index.complete(query, 8);
        if items.is_empty() {
            self.completion = None;
            return;
        }
        let selected = self
            .completion
            .as_ref()
            .filter(|c| c.start == start)
            .map(|c| c.selected.min(items.len() - 1))
            .unwrap_or(0);
        self.completion = Some(Completion { start, items, selected });
    }

    pub(crate) fn accept_completion(&mut self, ix: Option<usize>, cx: &mut Context<Self>) -> bool {
        let Some(c) = self.completion.take() else { return false };
        let Some(name) = c.items.get(ix.unwrap_or(c.selected)).cloned() else { return false };
        let head = self.selection.head;
        // Replace the whole link target, keeping an existing `#heading` or
        // `|alias` and the closing brackets.
        let line_end = self.buffer.line_range(self.buffer.line_of(head)).end;
        let rest = &self.buffer.text()[head..line_end];
        let stop = ["]]", "|", "#"].iter().filter_map(|m| rest.find(m).map(|i| (i, *m))).min_by_key(|(i, _)| *i);
        let (end, insert, caret) = match stop {
            Some((i, "]]")) => (head + i, name.clone(), c.start + name.len() + 2),
            Some((i, _)) => (head + i, name.clone(), c.start + name.len()),
            None => (head, format!("{name}]]"), c.start + name.len() + 2),
        };
        self.apply(vec![(c.start..end, insert)], Selection::caret(caret), EditKind::Other, cx);
        self.completion = None;
        true
    }

    fn render_completion(&self, cx: &mut Context<Self>) -> Option<impl IntoElement + use<>> {
        let c = self.completion.as_ref()?;
        let caret = self.caret_bounds()?;
        let theme = cx.theme();
        let popup_h = px(31. * c.items.len() as f32 + 10.);
        let view_h = self.bounds.map(|b| b.size.height).unwrap_or(px(800.));
        let below = caret.bottom() + self.style.top_inset() - self.scroll_y + px(6.);
        let top = if below + popup_h > view_h - px(8.) {
            caret.top() + self.style.top_inset() - self.scroll_y - popup_h - px(6.)
        } else {
            below
        };
        let left = caret.left() + self.column_x - self.bounds.map(|b| b.left()).unwrap_or(px(0.)) - px(8.);
        let accent = self.style.accent_soft;
        let entity = cx.entity();
        Some(
            div()
                .absolute()
                .top(top)
                .left(left)
                .w(px(300.))
                .py_1()
                .rounded_lg()
                .border_1()
                .border_color(theme.border)
                .bg(theme.popover)
                .shadow_lg()
                .text_size(px(13.))
                .children(c.items.iter().enumerate().map(|(i, item)| {
                    let entity = entity.clone();
                    div()
                        .id(i)
                        .mx_1()
                        .px_2()
                        .py(px(5.))
                        .rounded_md()
                        .when(i == c.selected, |d| d.bg(accent))
                        .child(SharedString::from(item.clone()))
                        .on_click(move |_: &ClickEvent, _, cx| {
                            entity.update(cx, |e, cx| {
                                e.accept_completion(Some(i), cx);
                            });
                        })
                })),
        )
    }
}

impl Render for Editor {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.follow_native_scroll();
        let style = EditorStyle::from_theme(cx);
        if style != self.style {
            self.style = style;
            self.layout_key = None;
        }
        let has_note = self.path.is_some();
        let title_color = self.style.text;
        let title_size = self.style.title_size();
        let reading = self.mode == Mode::Reading;
        let max_width = self.style.max_width;
        let title_height = self.style.title_height();
        let completion = self.render_completion(cx);
        let find_bar = self.render_find(cx);
        let issue_bar = self.render_issue(cx);
        let _ = window;

        let body = div()
            .id("editor-body")
            .key_context("Editor")
            .track_focus(&self.focus_handle)
            .size_full()
            .cursor(CursorStyle::IBeam)
            .on_action(cx.listener(Self::move_left))
            .on_action(cx.listener(Self::move_right))
            .on_action(cx.listener(Self::move_up))
            .on_action(cx.listener(Self::move_down))
            .on_action(cx.listener(Self::move_word_left))
            .on_action(cx.listener(Self::move_word_right))
            .on_action(cx.listener(Self::move_line_start))
            .on_action(cx.listener(Self::move_line_end))
            .on_action(cx.listener(Self::move_doc_start))
            .on_action(cx.listener(Self::move_doc_end))
            .on_action(cx.listener(Self::page_up))
            .on_action(cx.listener(Self::page_down))
            .on_action(cx.listener(Self::select_left))
            .on_action(cx.listener(Self::select_right))
            .on_action(cx.listener(Self::select_up))
            .on_action(cx.listener(Self::select_down))
            .on_action(cx.listener(Self::select_word_left))
            .on_action(cx.listener(Self::select_word_right))
            .on_action(cx.listener(Self::select_line_start))
            .on_action(cx.listener(Self::select_line_end))
            .on_action(cx.listener(Self::select_doc_start))
            .on_action(cx.listener(Self::select_doc_end))
            .on_action(cx.listener(Self::select_page_up))
            .on_action(cx.listener(Self::select_page_down))
            .on_action(cx.listener(Self::select_all))
            .on_action(cx.listener(Self::backspace))
            .on_action(cx.listener(Self::delete))
            .on_action(cx.listener(Self::delete_word_left))
            .on_action(cx.listener(Self::delete_word_right))
            .on_action(cx.listener(Self::delete_to_line_start))
            .on_action(cx.listener(Self::delete_to_line_end))
            .on_action(cx.listener(Self::newline))
            .on_action(cx.listener(Self::soft_newline))
            .on_action(cx.listener(Self::tab))
            .on_action(cx.listener(Self::outdent))
            .on_action(cx.listener(Self::undo))
            .on_action(cx.listener(Self::redo))
            .on_action(cx.listener(Self::copy))
            .on_action(cx.listener(Self::cut))
            .on_action(cx.listener(Self::paste))
            .on_action(cx.listener(Self::bold))
            .on_action(cx.listener(Self::italic))
            .on_action(cx.listener(Self::strikethrough))
            .on_action(cx.listener(Self::highlight))
            .on_action(cx.listener(Self::inline_code))
            .on_action(cx.listener(Self::insert_link))
            .on_action(cx.listener(Self::toggle_task))
            .on_action(cx.listener(Self::toggle_checklist_note))
            .on_action(cx.listener(|e, _: &Heading0, w, cx| e.set_heading(0, w, cx)))
            .on_action(cx.listener(|e, _: &Heading1, w, cx| e.set_heading(1, w, cx)))
            .on_action(cx.listener(|e, _: &Heading2, w, cx| e.set_heading(2, w, cx)))
            .on_action(cx.listener(|e, _: &Heading3, w, cx| e.set_heading(3, w, cx)))
            .on_action(cx.listener(|e, _: &Heading4, w, cx| e.set_heading(4, w, cx)))
            .on_action(cx.listener(|e, _: &Heading5, w, cx| e.set_heading(5, w, cx)))
            .on_action(cx.listener(|e, _: &Heading6, w, cx| e.set_heading(6, w, cx)))
            .on_action(cx.listener(Self::move_line_up))
            .on_action(cx.listener(Self::move_line_down))
            .on_action(cx.listener(Self::duplicate_line))
            .on_action(cx.listener(Self::delete_line))
            .on_action(cx.listener(Self::insert_table))
            .on_action(cx.listener(Self::table_add_row))
            .on_action(cx.listener(Self::table_add_column))
            .on_action(cx.listener(Self::table_delete_row))
            .on_action(cx.listener(Self::table_delete_column))
            .on_action(cx.listener(Self::cancel))
            .on_action(cx.listener(Self::show_character_palette))
            .on_action(cx.listener(Self::open_find))
            .on_action(cx.listener(Self::find_and_replace))
            .on_action(cx.listener(Self::use_selection_for_find))
            .on_action(cx.listener(Self::jump_to_selection))
            .on_action(cx.listener(Self::paste_and_match_style))
            .on_action(cx.listener(Self::delete_selection))
            .on_action(cx.listener(|e, _: &MakeUpperCase, _, cx| e.transform_case(Case::Upper, cx)))
            .on_action(cx.listener(|e, _: &MakeLowerCase, _, cx| e.transform_case(Case::Lower, cx)))
            .on_action(cx.listener(|e, _: &Capitalize, _, cx| e.transform_case(Case::Title, cx)))
            .on_action(cx.listener(Self::start_speaking))
            .on_action(cx.listener(Self::find_next))
            .on_action(cx.listener(Self::find_previous))
            .on_mouse_down(MouseButton::Left, cx.listener(Self::on_mouse_down))
            .on_mouse_down(MouseButton::Right, cx.listener(Self::on_right_mouse_down))
            .on_mouse_up(MouseButton::Left, cx.listener(Self::on_mouse_up))
            .on_mouse_up_out(MouseButton::Left, cx.listener(Self::on_mouse_up))
            .on_mouse_move(cx.listener(Self::on_mouse_move))
            .on_drop(cx.listener(Self::on_drop_paths))
            .child(EditorElement::new(cx.entity()))
            .context_menu({
                let in_table = self.in_table();
                let reading = self.mode == Mode::Reading;
                move |menu, _, _| {
                    if reading {
                        return menu.menu("Copy", Box::new(Copy)).menu("Select All", Box::new(SelectAll));
                    }
                    let mut menu = menu
                        .menu("Cut", Box::new(Cut))
                        .menu("Copy", Box::new(Copy))
                        .menu("Paste", Box::new(Paste))
                        .separator()
                        .menu("Bold", Box::new(Bold))
                        .menu("Italic", Box::new(Italic))
                        .menu("Strikethrough", Box::new(Strikethrough))
                        .menu("Highlight", Box::new(Highlight))
                        .menu("Code", Box::new(InlineCode))
                        .menu("Link", Box::new(InsertLink))
                        .separator()
                        .menu("Toggle checklist", Box::new(ToggleTask));
                    if in_table {
                        menu = menu
                            .separator()
                            .menu("Add row below", Box::new(TableAddRow))
                            .menu("Add column after", Box::new(TableAddColumn))
                            .menu("Delete row", Box::new(TableDeleteRow))
                            .menu("Delete column", Box::new(TableDeleteColumn));
                    } else {
                        menu = menu.menu("Insert table", Box::new(InsertTable));
                    }
                    let _ = PopupMenuItem::separator;
                    menu
                }
            });

        div()
            .relative()
            .size_full()
            .overflow_hidden()
            .on_scroll(cx.listener(Self::on_scroll))
            .child(body)
            .when(has_note, |d| {
                d.child(
                    // Same centring rule as the text column in `EditorElement`.
                    div()
                        .absolute()
                        .top(px(TITLE_TOP) - self.scroll_y)
                        .left_0()
                        .right_0()
                        .px(side_padding())
                        .flex()
                        .justify_center()
                        .child(
                    div()
                        .w_full()
                        .max_w(max_width)
                        .ml(px(-1.))
                        // Down / Enter from the title continue into the text.
                        .capture_key_down(cx.listener(|e, ev: &gpui::KeyDownEvent, window, cx| {
                            if ev.keystroke.key == "down" && ev.keystroke.modifiers == gpui::Modifiers::default() {
                                window.focus(&e.focus_handle, cx);
                                e.set_selection(Selection::caret(e.first_text_offset()), cx);
                                cx.stop_propagation();
                            }
                        }))
                        .child(
                            Input::new(&self.title)
                                .readonly(reading)
                                .appearance(false)
                                .px_0()
                                .h(title_height)
                                .line_height(title_height)
                                .text_size(title_size)
                                .font_weight(FontWeight::BOLD)
                                .text_color(title_color),
                        ),
                        ),
                )
            })
            .children(completion)
            .children(find_bar)
            .children(issue_bar)
    }
}

impl EntityInputHandler for Editor {
    fn text_for_range(
        &mut self,
        range_utf16: Range<usize>,
        actual_range: &mut Option<Range<usize>>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<String> {
        let range = self.range_from_utf16(&range_utf16);
        actual_range.replace(self.range_to_utf16(&range));
        Some(self.buffer.text()[range].to_string())
    }

    fn selected_text_range(&mut self, _: bool, _: &mut Window, _: &mut Context<Self>) -> Option<UTF16Selection> {
        Some(UTF16Selection {
            range: self.range_to_utf16(&self.selection.range()),
            reversed: self.selection.reversed(),
        })
    }

    fn set_selected_text_range(&mut self, range_utf16: Range<usize>, _: &mut Window, cx: &mut Context<Self>) {
        let r = self.range_from_utf16(&range_utf16);
        self.set_selection(Selection::new(r.start, r.end), cx);
    }

    fn text_length_utf16(&mut self, _: &mut Window, _: &mut Context<Self>) -> Option<usize> {
        Some(self.buffer.text().encode_utf16().count())
    }

    fn marked_text_range(&self, _: &mut Window, _: &mut Context<Self>) -> Option<Range<usize>> {
        self.marked.as_ref().map(|r| self.range_to_utf16(r))
    }

    fn unmark_text(&mut self, _: &mut Window, cx: &mut Context<Self>) {
        self.marked = None;
        cx.notify();
    }

    fn replace_text_in_range(
        &mut self,
        range_utf16: Option<Range<usize>>,
        text: &str,
        window: &mut Window,
        cx: &mut Context<Self>,
    ) {
        let explicit = range_utf16.as_ref().map(|r| self.range_from_utf16(r)).or(self.marked.clone());
        self.marked = None;
        match explicit {
            Some(range) => self.replace(range, text, EditKind::Typing, cx),
            None => self.type_text(text, window, cx),
        }
    }

    fn replace_and_mark_text_in_range(
        &mut self,
        range_utf16: Option<Range<usize>>,
        text: &str,
        new_selected_range_utf16: Option<Range<usize>>,
        _: &mut Window,
        cx: &mut Context<Self>,
    ) {
        if self.mode == Mode::Reading {
            return;
        }
        let range = range_utf16
            .as_ref()
            .map(|r| self.range_from_utf16(r))
            .or(self.marked.clone())
            .unwrap_or(self.selection.range());
        let start = range.start;
        self.apply(vec![(range, text.to_string())], Selection::caret(start + text.len()), EditKind::Typing, cx);
        self.marked = (!text.is_empty()).then(|| start..start + text.len());
        if let Some(sel) = new_selected_range_utf16 {
            let base16 = self.offset_to_utf16(start);
            let len16 = text.encode_utf16().count();
            let a = self.offset_from_utf16(base16 + sel.start.min(len16));
            let b = self.offset_from_utf16(base16 + sel.end.min(len16));
            self.selection = Selection::new(a, b);
        }
        cx.notify();
    }

    fn bounds_for_range(
        &mut self,
        range_utf16: Range<usize>,
        element_bounds: Bounds<Pixels>,
        _: &mut Window,
        _: &mut Context<Self>,
    ) -> Option<Bounds<Pixels>> {
        let range = self.range_from_utf16(&range_utf16);
        let layout = self.layout.as_ref()?;
        let line = self.buffer.line_of(range.start);
        let caret = layout.caret_bounds(line, range.start)?;
        let origin = point(self.column_x, element_bounds.top() + self.style.top_inset() - self.scroll_y);
        Some(Bounds::new(caret.origin + origin, caret.size))
    }

    fn character_index_for_point(&mut self, p: Point<Pixels>, _: &mut Window, _: &mut Context<Self>) -> Option<usize> {
        let offset = self.offset_at_point(p, Bias::Right)?;
        Some(self.offset_to_utf16(offset))
    }
}

impl Editor {
    fn offset_from_utf16(&self, offset: usize) -> usize {
        let mut utf8 = 0;
        let mut utf16 = 0;
        for ch in self.buffer.text().chars() {
            if utf16 >= offset {
                break;
            }
            utf16 += ch.len_utf16();
            utf8 += ch.len_utf8();
        }
        utf8
    }

    fn offset_to_utf16(&self, offset: usize) -> usize {
        let offset = self.buffer.clamp(offset);
        self.buffer.text()[..offset].encode_utf16().count()
    }

    fn range_to_utf16(&self, r: &Range<usize>) -> Range<usize> {
        self.offset_to_utf16(r.start)..self.offset_to_utf16(r.end)
    }

    fn range_from_utf16(&self, r: &Range<usize>) -> Range<usize> {
        self.offset_from_utf16(r.start)..self.offset_from_utf16(r.end)
    }
}

pub(crate) fn side_padding() -> Pixels {
    px(SIDE_PAD)
}

// -- Find in note -------------------------------------------------------------

impl Editor {
    fn open_find(&mut self, _: &Find, window: &mut Window, cx: &mut Context<Self>) {
        let selected = self.buffer.slice(self.selection.range()).to_string();
        let seed = (!selected.is_empty() && !selected.contains('\n')).then_some(selected);
        if let Some(find) = &self.find {
            let input = find.input.clone();
            input.update(cx, |i, cx| {
                if let Some(seed) = &seed {
                    i.set_value(seed.clone(), window, cx);
                }
                i.focus(window, cx);
                i.select_all(window, cx);
            });
            self.refresh_find(cx);
            return;
        }
        let input = cx.new(|cx| {
            let state = InputState::new(window, cx).placeholder("Find");
            match &seed {
                Some(seed) => state.default_value(seed.clone()),
                None => state,
            }
        });
        let sub = cx.subscribe_in(&input, window, |e: &mut Self, _, event: &InputEvent, window, cx| match event {
            InputEvent::Change => {
                e.refresh_find(cx);
                e.reveal_match(false, cx);
            }
            InputEvent::PressEnter { shift, .. } => {
                if *shift {
                    e.step_find(false, window, cx);
                } else {
                    e.step_find(true, window, cx);
                }
            }
            _ => {}
        });
        input.update(cx, |i, cx| {
            i.focus(window, cx);
            i.select_all(window, cx);
        });
        self.find = Some(FindState { input, replace: None, matches: Vec::new(), current: 0, _subscriptions: vec![sub] });
        self.refresh_find(cx);
        self.reveal_match(false, cx);
        cx.notify();
    }

    fn close_find(&mut self, _: &CloseFind, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(find) = self.find.take()
            && let Some(m) = find.matches.get(find.current)
        {
            self.selection = Selection::new(m.start, m.end);
        }
        window.focus(&self.focus_handle, cx);
        cx.notify();
    }

    fn find_next(&mut self, _: &FindNext, window: &mut Window, cx: &mut Context<Self>) {
        if self.find.is_none() {
            self.open_find(&Find, window, cx);
        }
        self.step_find(true, window, cx);
    }

    fn find_previous(&mut self, _: &FindPrevious, window: &mut Window, cx: &mut Context<Self>) {
        if self.find.is_none() {
            self.open_find(&Find, window, cx);
        }
        self.step_find(false, window, cx);
    }

    pub(crate) fn refresh_find(&mut self, cx: &mut Context<Self>) {
        let Some(find) = &mut self.find else { return };
        let query = find.input.read(cx).value().to_lowercase();
        find.matches.clear();
        if !query.is_empty() {
            let text = self.buffer.text();
            let lower = text.to_lowercase();
            // Lowercasing can change byte lengths; only trust it when it doesn't.
            if lower.len() == text.len() {
                let mut at = 0;
                while let Some(i) = lower[at..].find(&query) {
                    let start = at + i;
                    find.matches.push(start..start + query.len());
                    at = start + query.len().max(1);
                }
            } else {
                for (i, _) in text.match_indices(find.input.read(cx).value().as_ref()) {
                    find.matches.push(i..i + query.len());
                }
            }
        }
        if find.current >= find.matches.len() {
            find.current = 0;
        }
        cx.notify();
    }

    /// Select the first match at or after the caret (or the current one).
    fn reveal_match(&mut self, keep: bool, cx: &mut Context<Self>) {
        let Some(find) = &mut self.find else { return };
        if find.matches.is_empty() {
            return;
        }
        if !keep {
            let caret = self.selection.range().start;
            find.current = find.matches.iter().position(|m| m.start >= caret).unwrap_or(0);
        }
        let m = find.matches[find.current].clone();
        self.selection = Selection::new(m.start, m.end);
        self.autoscroll = true;
        cx.notify();
    }

    fn step_find(&mut self, forward: bool, _: &mut Window, cx: &mut Context<Self>) {
        let Some(find) = &mut self.find else { return };
        let n = find.matches.len();
        if n == 0 {
            return;
        }
        let caret = self.selection.range();
        let current = find.matches.get(find.current).cloned();
        find.current = if current.as_ref() != Some(&caret) {
            if forward {
                find.matches.iter().position(|m| m.start >= caret.end).unwrap_or(0)
            } else {
                find.matches.iter().rposition(|m| m.end <= caret.start).unwrap_or(n - 1)
            }
        } else if forward {
            (find.current + 1) % n
        } else {
            (find.current + n - 1) % n
        };
        self.reveal_match(true, cx);
    }

    fn render_find(&self, cx: &mut Context<Self>) -> Option<impl IntoElement + use<>> {
        let find = self.find.as_ref()?;
        let theme = cx.theme();
        let count = if find.matches.is_empty() {
            if find.input.read(cx).value().is_empty() { String::new() } else { "No results".into() }
        } else {
            format!("{} of {}", find.current + 1, find.matches.len())
        };
        Some(
            div()
                .absolute()
                .top(px(12.))
                .right(px(16.))
                .key_context("FindBar")
                .on_action(cx.listener(Self::close_find))
                .on_action(cx.listener(Self::find_next))
                .on_action(cx.listener(Self::find_previous))
                .on_action(cx.listener(Self::find_and_replace))
                .w(px(300.))
                .rounded_lg()
                .border_1()
                .border_color(theme.border)
                .bg(theme.popover)
                .shadow_md()
                .child(
                    div()
                        .flex()
                        .items_center()
                        .gap_2()
                        .pl_1()
                        .pr_3()
                        .child(div().flex_1().child(Input::new(&find.input).appearance(false).small()))
                        .child(div().text_size(px(12.)).text_color(theme.muted_foreground).child(SharedString::from(count))),
                )
                .when_some(find.replace.clone(), |d, replace| {
                    d.child(div().h(px(1.)).bg(theme.border)).child(
                        div()
                            .flex()
                            .items_center()
                            .gap_2()
                            .pl_1()
                            .pr_3()
                            .child(div().flex_1().child(Input::new(&replace).appearance(false).small()))
                            .child(div().text_size(px(11.)).text_color(theme.muted_foreground).child("↩ one · ⌘↩ all")),
                    )
                }),
        )
    }
}

// -- Edit menu commands --------------------------------------------------------

#[derive(Clone, Copy)]
pub(crate) enum Case {
    Upper,
    Lower,
    Title,
}

impl Editor {
    fn find_and_replace(&mut self, _: &FindAndReplace, window: &mut Window, cx: &mut Context<Self>) {
        if self.find.is_none() {
            self.open_find(&Find, window, cx);
        }
        let Some(find) = &mut self.find else { return };
        if let Some(replace) = &find.replace {
            let replace = replace.clone();
            replace.update(cx, |i, cx| i.focus(window, cx));
            return;
        }
        let replace = cx.new(|cx| InputState::new(window, cx).placeholder("Replace"));
        let sub = cx.subscribe_in(&replace, window, |e: &mut Self, input, event: &InputEvent, window, cx| {
            if let InputEvent::PressEnter { secondary, .. } = event {
                let with = input.read(cx).value().to_string();
                if *secondary {
                    e.replace_all(&with, cx);
                } else {
                    e.replace_current(&with, window, cx);
                }
            }
        });
        find.replace = Some(replace.clone());
        find._subscriptions.push(sub);
        // Focus the replacement field when there is already something to find.
        if !find.input.read(cx).value().is_empty() {
            replace.update(cx, |i, cx| i.focus(window, cx));
        }
        cx.notify();
    }

    fn replace_current(&mut self, with: &str, window: &mut Window, cx: &mut Context<Self>) {
        let Some(find) = &self.find else { return };
        let Some(m) = find.matches.get(find.current).cloned() else { return };
        if self.selection.range() != m {
            self.reveal_match(true, cx);
            return;
        }
        let caret = m.start + with.len();
        self.apply(vec![(m, with.to_string())], Selection::caret(caret), EditKind::Other, cx);
        self.step_find(true, window, cx);
    }

    fn replace_all(&mut self, with: &str, cx: &mut Context<Self>) {
        let Some(find) = &self.find else { return };
        if find.matches.is_empty() {
            return;
        }
        let edits: Vec<(Range<usize>, String)> = find.matches.iter().map(|m| (m.clone(), with.to_string())).collect();
        let caret = self.selection.head.min(self.buffer.len());
        self.apply(edits, Selection::caret(caret), EditKind::Other, cx);
    }

    /// Edit ▸ Find ▸ Use Selection for Find (⌘E): seed the search without
    /// leaving the text.
    fn use_selection_for_find(&mut self, _: &UseSelectionForFind, window: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        let range = if sel.is_empty() {
            let (a, b) = self.word_at(sel.start);
            a..b
        } else {
            sel
        };
        let text = self.buffer.slice(range.clone()).to_string();
        if text.is_empty() || text.contains('\n') {
            return;
        }
        self.selection = Selection::new(range.start, range.end);
        self.open_find(&Find, window, cx);
        window.focus(&self.focus_handle, cx);
    }

    /// Edit ▸ Find ▸ Jump to Selection (⌘J).
    fn jump_to_selection(&mut self, _: &JumpToSelection, _: &mut Window, cx: &mut Context<Self>) {
        if let (Some(caret), Some(bounds)) = (self.caret_bounds(), self.bounds) {
            let target = caret.top() + self.style.top_inset() - bounds.size.height / 2.;
            self.scroll_y = target.clamp(px(0.), self.max_scroll());
            cx.notify();
        }
    }

    fn paste_and_match_style(&mut self, _: &PasteAndMatchStyle, _: &mut Window, cx: &mut Context<Self>) {
        let Some(text) = cx.read_from_clipboard().and_then(|item| item.text()) else { return };
        let sel = self.selection.range();
        self.replace(sel, &text.replace("\r\n", "\n"), EditKind::Other, cx);
    }

    fn delete_selection(&mut self, _: &DeleteSelection, _: &mut Window, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        if !sel.is_empty() {
            let start = sel.start;
            self.apply(vec![(sel, String::new())], Selection::caret(start), EditKind::Deleting, cx);
        }
    }

    /// Edit ▸ Transformations.
    pub(crate) fn transform_case(&mut self, case: Case, cx: &mut Context<Self>) {
        let sel = self.selection.range();
        let range = if sel.is_empty() {
            let (a, b) = self.word_at(sel.start);
            a..b
        } else {
            sel
        };
        if range.is_empty() {
            return;
        }
        let text = self.buffer.slice(range.clone());
        let new = match case {
            Case::Upper => text.to_uppercase(),
            Case::Lower => text.to_lowercase(),
            Case::Title => {
                let mut out = String::with_capacity(text.len());
                let mut at_word_start = true;
                for ch in text.chars() {
                    if ch.is_alphanumeric() {
                        if at_word_start {
                            out.extend(ch.to_uppercase());
                        } else {
                            out.extend(ch.to_lowercase());
                        }
                        at_word_start = false;
                    } else {
                        out.push(ch);
                        at_word_start = ch.is_whitespace() || ch == '-';
                    }
                }
                out
            }
        };
        let end = range.start + new.len();
        let selection = if self.selection.is_empty() { Selection::caret(self.selection.head.min(end)) } else { Selection::new(range.start, end) };
        self.apply(vec![(range, new)], selection, EditKind::Other, cx);
    }

    /// Edit ▸ Speech ▸ Start Speaking: the selection, or the whole note.
    fn start_speaking(&mut self, _: &StartSpeaking, _: &mut Window, _: &mut Context<Self>) {
        let sel = self.selection.range();
        let text = if sel.is_empty() { self.buffer.text() } else { self.buffer.slice(sel) };
        crate::macos::start_speaking(text);
    }
}
