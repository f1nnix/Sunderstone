//! The planner (View ▸ Planner, ⌘T): every open task without a day on the
//! left, the next two weeks on the right with the day's calendar events.
//!
//! Drag a task onto a day to plan it, onto the unplanned list to unplan it.
//! Keyboard: ↑↓ ←→ select, Space checks off, ↩ opens the task in its note,
//! ⌃] / ⌃[ move it a day later / earlier, ⌫ unplans, Esc closes.
//! Planning writes the task's date (⏳) into its note; the Reminders sync
//! picks it up from there. Hold ⌥ while dropping to choose the Reminders
//! list it goes to; a planned task's context menu can move it to another.

use std::collections::BTreeMap;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use chrono::{Datelike, NaiveDate, Weekday};
use gpui::{
    App, AppContext, ClickEvent, Context, Entity, FocusHandle, Focusable, FontWeight, Hsla, InteractiveElement,
    IntoElement, KeyBinding, ParentElement, Pixels, Point, Render, ScrollHandle, SharedString,
    StatefulInteractiveElement, Styled, Subscription, WeakEntity, Window, anchored, deferred, div,
    prelude::FluentBuilder, px,
};
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::checkbox::Checkbox;
use gpui_kit::component::input::{Input, InputEvent, InputState};
use gpui_kit::component::menu::{ContextMenuExt as _, PopupMenuItem};
use gpui_kit::component::scroll::ScrollableElement as _;
use gpui_kit::component::{Disableable as _, Sizable as _, h_flex, v_flex};
use safire_markdown::tasks::{Priority, Status};

use crate::system::SystemColors;
use crate::tasks::edit::{Locator, Request, TaskEdit};
use crate::tasks::eventkit::{Access, CalendarEvent, EventKit, ReminderList};
use crate::tasks::index::{TaskIndex, TaskItem};
use crate::workspace::Workspace;

gpui_kit::actions!(
    planner,
    [
        SelectUp,
        SelectDown,
        SelectLeft,
        SelectRight,
        ToggleDone,
        OpenTask,
        NextDay,
        PreviousDay,
        Unplan,
        ClosePlanner,
        PickerUp,
        PickerDown,
        PickerChoose,
        PickerCancel
    ]
);

/// Arrow keys in the lists; the planner's commands are in `commands`.
pub fn init(cx: &mut App) {
    let c = Some("PlannerList");
    cx.bind_keys([
        KeyBinding::new("up", SelectUp, c),
        KeyBinding::new("down", SelectDown, c),
        KeyBinding::new("left", SelectLeft, c),
        KeyBinding::new("right", SelectRight, c),
        KeyBinding::new("up", PickerUp, Some("ListPicker")),
        KeyBinding::new("down", PickerDown, Some("ListPicker")),
        KeyBinding::new("enter", PickerChoose, Some("ListPicker")),
        KeyBinding::new("escape", PickerCancel, Some("ListPicker")),
    ]);
}

/// Days shown at once.
const DAYS: i64 = 14;
const UNPLANNED_WIDTH: f32 = 300.;
const ROW: f32 = 28.;

/// A task, found again by its line (and text) after the index refreshes.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct TaskKey {
    pub path: PathBuf,
    pub line: usize,
}

impl TaskKey {
    fn of(t: &TaskItem) -> TaskKey {
        TaskKey { path: t.path.clone(), line: t.line }
    }
}

/// What is being dragged.
#[derive(Clone)]
struct DraggedTask {
    key: TaskKey,
    title: SharedString,
}

struct DragPreview(SharedString);

impl Render for DragPreview {
    fn render(&mut self, _: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        let c = SystemColors::get(cx);
        div()
            .px_2()
            .py_1()
            .rounded(px(6.))
            .bg(c.elevated())
            .border_1()
            .border_color(c.separator)
            .shadow_md()
            .text_size(px(13.))
            .text_color(c.label)
            .max_w(px(320.))
            .overflow_hidden()
            .whitespace_nowrap()
            .text_ellipsis()
            .child(self.0.clone())
    }
}

/// The Reminders list menu shown after a ⌥-drop onto a day.
struct ListPicker {
    key: TaskKey,
    day: NaiveDate,
    at: Point<Pixels>,
    selected: usize,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
enum Column {
    Unplanned,
    Days,
}

pub struct Planner {
    focus: FocusHandle,
    workspace: WeakEntity<Workspace>,
    notes: Vec<PathBuf>,
    index: TaskIndex,
    refreshing: bool,
    refresh_again: bool,
    /// First day shown on the right.
    anchor: NaiveDate,
    selected: Option<(Column, TaskKey)>,
    filter: Entity<InputState>,
    events: Vec<CalendarEvent>,
    events_for: Option<(NaiveDate, Instant)>,
    asked_calendar: bool,
    days_scroll: ScrollHandle,
    unplanned_scroll: ScrollHandle,
    /// The lists have focus (selected rows are accent-coloured, not grey).
    list_focused: bool,
    /// Also list the boxes of `checklist: true` notes as unplanned.
    show_checklists: bool,
    list_picker: Option<ListPicker>,
    picker_focus: FocusHandle,
    _subscriptions: Vec<Subscription>,
}

impl Planner {
    pub fn new(workspace: WeakEntity<Workspace>, window: &mut Window, cx: &mut Context<Self>) -> Self {
        let filter = cx.new(|cx| InputState::new(window, cx).placeholder("Filter"));
        let sub = cx.subscribe(&filter, |_: &mut Self, _, _: &InputEvent, cx| cx.notify());
        Self {
            focus: cx.focus_handle(),
            workspace,
            notes: Vec::new(),
            index: TaskIndex::default(),
            refreshing: false,
            refresh_again: false,
            anchor: crate::tasks::today(),
            selected: None,
            filter,
            events: Vec::new(),
            events_for: None,
            asked_calendar: false,
            days_scroll: ScrollHandle::new(),
            unplanned_scroll: ScrollHandle::new(),
            list_focused: false,
            show_checklists: false,
            list_picker: None,
            picker_focus: cx.focus_handle(),
            _subscriptions: vec![sub],
        }
    }

    pub fn focus(&self, window: &mut Window, cx: &mut App) {
        window.focus(&self.focus, cx);
    }

    /// Back to today when the planner is opened.
    pub fn reset(&mut self, cx: &mut Context<Self>) {
        self.anchor = crate::tasks::today();
        self.events_for = None;
        cx.notify();
    }

    // -- Data ---------------------------------------------------------------

    /// The vault's notes changed (or a rescan ran): bring the index up to date
    /// on a background thread.
    pub fn set_notes(&mut self, notes: Vec<PathBuf>, cx: &mut Context<Self>) {
        self.notes = notes;
        self.refresh(cx);
    }

    pub fn refresh(&mut self, cx: &mut Context<Self>) {
        if self.refreshing {
            self.refresh_again = true;
            return;
        }
        self.refreshing = true;
        let mut index = self.index.clone();
        let notes = self.notes.clone();
        let task = cx.background_executor().spawn(async move {
            let changed = index.refresh(&notes);
            (index, changed)
        });
        cx.spawn(async move |this, cx| {
            let (index, changed) = task.await;
            let _ = this.update(cx, |p, cx| {
                p.refreshing = false;
                p.index = index;
                if changed {
                    crate::tasks::poke(cx);
                    cx.notify();
                }
                if std::mem::take(&mut p.refresh_again) {
                    p.refresh(cx);
                }
            });
        })
        .detach();
    }

    /// Re-read one note right away (after the planner or the editor changed it).
    pub fn refresh_file(&mut self, path: &Path, cx: &mut Context<Self>) {
        if self.index.refresh_file(path) {
            crate::tasks::poke(cx);
            cx.notify();
        }
    }

    /// Where the task with block id `id` is, re-reading the notes if needed.
    pub fn find_block(&mut self, id: &str) -> Option<(PathBuf, usize)> {
        let lookup = |index: &TaskIndex| index.tasks().find(|t| t.block_id() == Some(id)).map(|t| (t.path.clone(), t.line));
        lookup(&self.index).or_else(|| {
            self.index.refresh(&self.notes);
            lookup(&self.index)
        })
    }

    fn find(&self, key: &TaskKey) -> Option<&TaskItem> {
        self.index.file_tasks(&key.path).iter().find(|t| t.line == key.line)
    }

    fn query(&self, cx: &App) -> String {
        self.filter.read(cx).value().trim().to_lowercase()
    }

    /// Open tasks without a day, by note. Checklist notes (`checklist: true`)
    /// are left out unless asked for: their boxes are lists to tick off
    /// (packing, shopping), not work to plan. A checklist item that was
    /// given a day still shows on that day.
    fn unplanned(&self, cx: &App) -> Vec<(PathBuf, Vec<&TaskItem>)> {
        let query = self.query(cx);
        let mut groups: BTreeMap<String, (PathBuf, Vec<&TaskItem>)> = BTreeMap::new();
        let shown = |t: &&TaskItem| self.show_checklists || !self.index.is_checklist(&t.path);
        for t in self.index.tasks().filter(|t| t.is_open() && t.day().is_none()).filter(shown) {
            let note = note_name(&t.path);
            if !query.is_empty()
                && crate::vault::fuzzy_score(&query, &t.title).is_none()
                && crate::vault::fuzzy_score(&query, &note).is_none()
            {
                continue;
            }
            groups.entry(note.to_lowercase() + &t.path.to_string_lossy()).or_insert_with(|| (t.path.clone(), Vec::new())).1.push(t);
        }
        groups
            .into_values()
            .map(|(p, mut v)| {
                v.sort_by_key(|t| t.line);
                (p, v)
            })
            .collect()
    }

    /// Open tasks planned before today.
    fn overdue(&self, today: NaiveDate) -> Vec<&TaskItem> {
        let mut v: Vec<&TaskItem> = self.index.tasks().filter(|t| t.is_open() && t.day().is_some_and(|d| d < today)).collect();
        v.sort_by(|a, b| a.day().cmp(&b.day()).then_with(|| order(a, b)));
        v
    }

    fn on_day(&self, day: NaiveDate) -> Vec<&TaskItem> {
        let mut v: Vec<&TaskItem> = self.index.tasks().filter(|t| t.day() == Some(day)).collect();
        v.sort_by(|a, b| a.is_open().cmp(&b.is_open()).reverse().then_with(|| order(a, b)));
        v
    }

    fn days(&self) -> Vec<NaiveDate> {
        (0..DAYS).map(|i| self.anchor + chrono::Duration::days(i)).collect()
    }

    /// Keys in the order the column shows them (for the arrow keys).
    fn column_keys(&self, column: Column, cx: &App) -> Vec<TaskKey> {
        match column {
            Column::Unplanned => self.unplanned(cx).into_iter().flat_map(|(_, v)| v.into_iter().map(TaskKey::of)).collect(),
            Column::Days => {
                let today = crate::tasks::today();
                let mut keys: Vec<TaskKey> = Vec::new();
                if self.anchor <= today {
                    keys.extend(self.overdue(today).into_iter().map(TaskKey::of));
                }
                for day in self.days() {
                    keys.extend(self.on_day(day).into_iter().map(TaskKey::of));
                }
                keys
            }
        }
    }

    /// Writable Reminders lists, the default one, and each task's list.
    fn lists(cx: &App) -> (Vec<ReminderList>, Option<String>, std::sync::Arc<std::collections::HashMap<String, String>>) {
        #[cfg(debug_assertions)]
        if let Ok(spec) = std::env::var("SAFIRE_DEBUG_LISTS") {
            // Test runs (sync off): "Safire,Work,Home" as stand-in lists.
            let lists: Vec<ReminderList> = spec
                .split(',')
                .enumerate()
                .map(|(i, t)| ReminderList {
                    id: t.to_string(),
                    title: t.to_string(),
                    source: String::new(),
                    writable: true,
                    color: Some([[0.0, 0.48, 1.0], [1.0, 0.58, 0.0], [0.2, 0.78, 0.35]][i % 3]),
                })
                .collect();
            let default = lists.first().map(|l| l.id.clone());
            return (lists, default, Default::default());
        }
        if !crate::settings::Settings::get(cx).reminders_sync {
            return (Vec::new(), None, Default::default());
        }
        let state = crate::tasks::sync_state(cx).unwrap_or_default();
        let lists = state.lists.iter().filter(|l| l.writable).cloned().collect();
        (lists, state.default_list.clone(), state.task_lists.clone())
    }

    /// The list a planned task's reminder is in (or goes to).
    fn task_list(t: &TaskItem, default: &Option<String>, task_lists: &std::collections::HashMap<String, String>) -> Option<String> {
        t.block_id().and_then(|id| task_lists.get(id).cloned()).or_else(|| default.clone())
    }

    fn open_list_picker(&mut self, key: TaskKey, day: NaiveDate, at: Point<Pixels>, window: &mut Window, cx: &mut Context<Self>) {
        let (lists, default, _) = Self::lists(cx);
        let selected = default.and_then(|d| lists.iter().position(|l| l.id == d)).unwrap_or(0);
        self.list_picker = Some(ListPicker { key, day, at, selected });
        window.focus(&self.picker_focus, cx);
        cx.notify();
    }

    /// Debug harness: what a ⌥-drop of the task titled like `title` onto
    /// tomorrow shows.
    pub fn debug_list_picker(&mut self, title: &str, window: &mut Window, cx: &mut Context<Self>) {
        let Some(key) = self.index.tasks().find(|t| t.title.contains(title)).map(TaskKey::of) else { return };
        let size = window.viewport_size();
        let at = gpui::point(size.width / 2., size.height / 3.);
        self.open_list_picker(key, crate::tasks::today() + chrono::Duration::days(1), at, window, cx);
    }

    fn close_list_picker(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.list_picker = None;
        self.focus(window, cx);
        cx.notify();
    }

    fn choose_list(&mut self, ix: usize, window: &mut Window, cx: &mut Context<Self>) {
        let Some(picker) = self.list_picker.take() else { return };
        let (lists, _, _) = Self::lists(cx);
        if let Some(list) = lists.get(ix) {
            self.plan(&picker.key, Some(picker.day), Some(list.id.clone()), window, cx);
        }
        self.focus(window, cx);
        cx.notify();
    }

    fn picker_up(&mut self, _: &PickerUp, _: &mut Window, cx: &mut Context<Self>) {
        if let Some(p) = &mut self.list_picker {
            p.selected = p.selected.saturating_sub(1);
            cx.notify();
        }
    }

    fn picker_down(&mut self, _: &PickerDown, _: &mut Window, cx: &mut Context<Self>) {
        let n = Self::lists(cx).0.len();
        if let Some(p) = &mut self.list_picker {
            p.selected = (p.selected + 1).min(n.saturating_sub(1));
            cx.notify();
        }
    }

    fn picker_choose(&mut self, _: &PickerChoose, window: &mut Window, cx: &mut Context<Self>) {
        let ix = self.list_picker.as_ref().map(|p| p.selected).unwrap_or(0);
        self.choose_list(ix, window, cx);
    }

    fn picker_cancel(&mut self, _: &PickerCancel, window: &mut Window, cx: &mut Context<Self>) {
        self.close_list_picker(window, cx);
    }

    fn render_list_picker(&self, cx: &mut Context<Self>) -> Option<impl IntoElement + use<>> {
        let picker = self.list_picker.as_ref()?;
        let (lists, default, _) = Self::lists(cx);
        let c = SystemColors::get(cx);
        let (title, _) = day_title(picker.day, crate::tasks::today());
        let rows: Vec<_> = lists
            .iter()
            .enumerate()
            .map(|(i, l)| {
                let selected = i == picker.selected;
                let dot: Hsla = l.color.map(|[r, g, b]| gpui::Rgba { r, g, b, a: 1. }.into()).unwrap_or(c.gray);
                h_flex()
                    .id(("list", i))
                    .h(px(24.))
                    .px(px(8.))
                    .gap(px(8.))
                    .rounded(px(5.))
                    .text_size(px(13.))
                    .when(selected, |d| d.bg(c.selected_content).text_color(gpui::white()))
                    .child(div().flex_none().size(px(8.)).rounded_full().bg(dot))
                    .child(div().flex_1().min_w_0().overflow_hidden().whitespace_nowrap().text_ellipsis().child(SharedString::from(l.title.clone())))
                    .when(default.as_deref() == Some(l.id.as_str()), |d| {
                        d.child(div().flex_none().text_size(px(11.)).text_color(if selected { gpui::white().opacity(0.8) } else { c.secondary_label }).child("Default"))
                    })
                    .on_mouse_move(cx.listener(move |p, _, _, cx| {
                        if let Some(picker) = &mut p.list_picker
                            && picker.selected != i
                        {
                            picker.selected = i;
                            cx.notify();
                        }
                    }))
                    .on_click(cx.listener(move |p, _: &ClickEvent, window, cx| p.choose_list(i, window, cx)))
            })
            .collect();
        Some(
            deferred(
                anchored().position(picker.at).snap_to_window_with_margin(px(8.)).child(
                    v_flex()
                        .id("list-picker")
                        .key_context("ListPicker")
                        .track_focus(&self.picker_focus)
                        .on_action(cx.listener(Self::picker_up))
                        .on_action(cx.listener(Self::picker_down))
                        .on_action(cx.listener(Self::picker_choose))
                        .on_action(cx.listener(Self::picker_cancel))
                        .on_mouse_down_out(cx.listener(|p, _, window, cx| p.close_list_picker(window, cx)))
                        .min_w(px(200.))
                        .max_w(px(280.))
                        .p(px(5.))
                        .rounded(px(8.))
                        .border_1()
                        .border_color(c.separator)
                        .bg(c.elevated())
                        .shadow_lg()
                        .text_color(c.label)
                        .child(
                            div()
                                .px(px(8.))
                                .pt(px(2.))
                                .pb(px(4.))
                                .text_size(px(11.))
                                .font_weight(FontWeight::SEMIBOLD)
                                .text_color(c.secondary_label)
                                .child(format!("Plan for {title} in")),
                        )
                        .children(rows),
                ),
            )
            .with_priority(2),
        )
    }

    /// Open, undated boxes in checklist notes (what the toggle would add).
    fn checklist_count(&self) -> usize {
        self.index.tasks().filter(|t| t.is_open() && t.day().is_none() && self.index.is_checklist(&t.path)).count()
    }

    // -- Calendar -----------------------------------------------------------

    fn ensure_events(&mut self, cx: &mut Context<Self>) {
        if !crate::settings::Settings::get(cx).planner_calendar {
            self.events.clear();
            return;
        }
        let Some(ek) = crate::tasks::eventkit(cx) else { return };
        let fresh = self.events_for.is_some_and(|(a, at)| a == self.anchor && at.elapsed() < Duration::from_secs(60));
        if fresh {
            return;
        }
        self.events_for = Some((self.anchor, Instant::now()));
        let (from, to) = (self.anchor, self.anchor + chrono::Duration::days(DAYS - 1));
        let ask = !self.asked_calendar;
        self.asked_calendar = true;
        let task = cx.background_executor().spawn(async move { fetch_events(&ek, from, to, ask) });
        cx.spawn(async move |this, cx| {
            let events = task.await;
            let _ = this.update(cx, |p, cx| {
                if p.anchor == from {
                    p.events = events;
                    cx.notify();
                }
            });
        })
        .detach();
    }

    // -- Changing tasks -----------------------------------------------------

    fn edit(&mut self, key: &TaskKey, edits: Vec<TaskEdit>, window: &mut Window, cx: &mut Context<Self>) {
        let Some(t) = self.find(key) else { return };
        let request = Request { locator: Locator::Line { line: t.line, raw: t.raw.clone() }, edits };
        let path = key.path.clone();
        let Some(ws) = self.workspace.upgrade() else { return };
        ws.update(cx, |ws, cx| ws.edit_tasks(&path, vec![request], window, cx));
        self.index.refresh_file(&path);
        cx.notify();
    }

    fn set_day(&mut self, key: &TaskKey, day: Option<NaiveDate>, window: &mut Window, cx: &mut Context<Self>) {
        self.plan(key, day, None, window, cx);
    }

    /// Plan the task for `day` and, if given, into the Reminders list `list`
    /// (which needs the task's block id, added here if it has none).
    fn plan(&mut self, key: &TaskKey, day: Option<NaiveDate>, list: Option<String>, window: &mut Window, cx: &mut Context<Self>) {
        let Some(t) = self.find(key) else { return };
        let mut edits = Vec::new();
        let mut block = t.block_id().map(str::to_string);
        if list.is_some() && block.is_none() {
            let taken = self.index.by_block_id().keys().map(|k| k.to_string()).collect::<std::collections::HashSet<_>>();
            let id = crate::tasks::new_block_id(|c| taken.contains(c));
            edits.push(TaskEdit::SetBlockId(id.clone()));
            block = Some(id);
        }
        if t.day() != day {
            edits.push(TaskEdit::SetDay(day));
        }
        if !edits.is_empty() {
            self.edit(key, edits, window, cx);
        }
        if let (Some(list), Some(block)) = (list, block) {
            crate::tasks::set_task_list(block, list, cx);
        }
        let column = if day.is_some() { Column::Days } else { Column::Unplanned };
        self.selected = Some((column, key.clone()));
        if let Some(day) = day
            && (day < self.anchor || day >= self.anchor + chrono::Duration::days(DAYS))
        {
            self.anchor = day.max(crate::tasks::today());
        }
    }

    fn toggle_done(&mut self, key: &TaskKey, window: &mut Window, cx: &mut Context<Self>) {
        let Some(t) = self.find(key) else { return };
        let edit = if t.is_open() { TaskEdit::Complete(crate::tasks::today()) } else { TaskEdit::Reopen };
        self.edit(key, vec![edit], window, cx);
    }

    fn open_task(&mut self, key: &TaskKey, window: &mut Window, cx: &mut Context<Self>) {
        let Some(ws) = self.workspace.upgrade() else { return };
        let (path, line) = (key.path.clone(), key.line);
        ws.update(cx, |ws, cx| ws.reveal_task(&path, line, window, cx));
    }

    fn selected_key(&self) -> Option<TaskKey> {
        self.selected.as_ref().map(|(_, k)| k.clone()).filter(|k| self.find(k).is_some())
    }

    // -- Actions ------------------------------------------------------------

    fn move_selection(&mut self, delta: i32, cx: &mut Context<Self>) {
        let column = self.selected.as_ref().map(|(c, _)| *c).unwrap_or(Column::Days);
        let keys = self.column_keys(column, cx);
        if keys.is_empty() {
            return;
        }
        let current = self.selected.as_ref().and_then(|(_, k)| keys.iter().position(|x| x == k));
        let next = match current {
            Some(i) => (i as i32 + delta).clamp(0, keys.len() as i32 - 1) as usize,
            None if delta < 0 => keys.len() - 1,
            None => 0,
        };
        self.selected = Some((column, keys[next].clone()));
        cx.notify();
    }

    fn switch_column(&mut self, column: Column, cx: &mut Context<Self>) {
        if let Some(first) = self.column_keys(column, cx).into_iter().next() {
            self.selected = Some((column, first));
            cx.notify();
        }
    }

    fn select_up(&mut self, _: &SelectUp, _: &mut Window, cx: &mut Context<Self>) {
        self.move_selection(-1, cx);
    }

    fn select_down(&mut self, _: &SelectDown, _: &mut Window, cx: &mut Context<Self>) {
        self.move_selection(1, cx);
    }

    fn select_left(&mut self, _: &SelectLeft, _: &mut Window, cx: &mut Context<Self>) {
        self.switch_column(Column::Unplanned, cx);
    }

    fn select_right(&mut self, _: &SelectRight, _: &mut Window, cx: &mut Context<Self>) {
        self.switch_column(Column::Days, cx);
    }

    fn on_toggle_done(&mut self, _: &ToggleDone, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(key) = self.selected_key() {
            self.toggle_done(&key, window, cx);
        }
    }

    fn on_open_task(&mut self, _: &OpenTask, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(key) = self.selected_key() {
            self.open_task(&key, window, cx);
        }
    }

    fn shift_day(&mut self, later: bool, window: &mut Window, cx: &mut Context<Self>) {
        let Some(key) = self.selected_key() else { return };
        let Some(t) = self.find(&key) else { return };
        let today = crate::tasks::today();
        let day = match (t.day(), later) {
            (None, true) => today,
            (None, false) => return,
            (Some(d), true) if d < today => today,
            (Some(d), true) => d + chrono::Duration::days(1),
            (Some(d), false) if d <= today => return,
            (Some(d), false) => d - chrono::Duration::days(1),
        };
        self.set_day(&key, Some(day), window, cx);
    }

    fn on_next_day(&mut self, _: &NextDay, window: &mut Window, cx: &mut Context<Self>) {
        self.shift_day(true, window, cx);
    }

    fn on_previous_day(&mut self, _: &PreviousDay, window: &mut Window, cx: &mut Context<Self>) {
        self.shift_day(false, window, cx);
    }

    fn on_unplan(&mut self, _: &Unplan, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(key) = self.selected_key()
            && self.find(&key).is_some_and(|t| t.day().is_some())
        {
            self.set_day(&key, None, window, cx);
        }
    }

    fn on_close(&mut self, _: &ClosePlanner, window: &mut Window, cx: &mut Context<Self>) {
        if let Some(ws) = self.workspace.upgrade() {
            ws.update(cx, |ws, cx| ws.set_planner_visible(false, window, cx));
        }
    }

    fn shift_anchor(&mut self, days: i64, cx: &mut Context<Self>) {
        let today = crate::tasks::today();
        self.anchor = if days == 0 { today } else { (self.anchor + chrono::Duration::days(days)).max(today) };
        cx.notify();
    }

    // -- Rendering ----------------------------------------------------------

    fn task_row(&self, t: &TaskItem, column: Column, show_day: bool, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let c = SystemColors::get(cx);
        let key = TaskKey::of(t);
        let focused = self.list_focused;
        let selected = self.selected.as_ref().is_some_and(|(col, k)| *col == column && *k == key);
        let today = crate::tasks::today();
        let status = t.task.status();
        let open = status.is_open();
        let (fg, detail_fg) = match (selected, focused) {
            (true, true) => (gpui::white(), gpui::white().opacity(0.8)),
            _ => (if open { c.label } else { c.secondary_label }, c.secondary_label),
        };
        let mut details: Vec<(String, Hsla)> = Vec::new();
        if show_day && let Some(d) = t.day() {
            let late = d < today && open && !(selected && focused);
            details.push((short_date(d), if late { c.red } else { detail_fg }));
        }
        if let (Some(due), Some(day)) = (t.task.due, t.day())
            && due != day
        {
            let late = due < today && open;
            details.push((format!("Due {}", short_date(due)), if late && !(selected && focused) { c.red } else { detail_fg }));
        }
        if t.task.recurrence.is_some() {
            details.push(("↻".into(), detail_fg));
        }
        let (lists, default_list, task_lists) = Self::lists(cx);
        let current_list = if t.day().is_some() { Self::task_list(t, &default_list, &task_lists) } else { None };
        // The list, when it isn't the default one.
        let list_badge = current_list
            .as_ref()
            .filter(|l| Some(*l) != default_list.as_ref())
            .and_then(|l| lists.iter().find(|x| &x.id == l))
            .map(|l| (l.title.clone(), l.color.map(|[r, g, b]| Hsla::from(gpui::Rgba { r, g, b, a: 1. })).unwrap_or(c.gray)));
        if column == Column::Days {
            details.push((note_name(&t.path), detail_fg));
        }
        let menu_lists: Vec<(String, String, bool)> = if t.day().is_some() {
            lists.iter().map(|l| (l.id.clone(), l.title.clone(), current_list.as_deref() == Some(l.id.as_str()))).collect()
        } else {
            Vec::new()
        };
        let bang = match t.task.priority {
            Priority::Highest | Priority::High => "!!! ",
            Priority::Medium => "!! ",
            Priority::Low | Priority::Lowest => "! ",
            Priority::None => "",
        };
        let title: SharedString = if t.title.is_empty() { "Untitled task".into() } else { t.title.clone().into() };
        let drag = DraggedTask { key: key.clone(), title: title.clone() };
        let (k_click, k_box, k_menu) = (key.clone(), key.clone(), key.clone());
        let row_bg = if selected { if focused { Some(c.selected_content) } else { Some(inactive_selection(&c)) } } else { None };
        let check = checkbox(status, &c, selected && focused);
        let has_day = t.day().is_some();
        let entity = cx.entity();

        h_flex()
            .id(SharedString::from(format!("task-{}-{}", t.path.display(), t.line)))
            .flex_none()
            .h(px(ROW))
            .px(px(8.))
            .gap(px(8.))
            .rounded(px(6.))
            .text_size(px(13.))
            .when_some(row_bg, |d, bg| d.bg(bg))
            .child(
                div()
                    .id("box")
                    .flex_none()
                    .child(check)
                    .on_click(cx.listener(move |p, _: &ClickEvent, window, cx| {
                        cx.stop_propagation();
                        p.toggle_done(&k_box, window, cx);
                    })),
            )
            .child(
                h_flex()
                    .flex_1()
                    .min_w_0()
                    .overflow_hidden()
                    .whitespace_nowrap()
                    .text_ellipsis()
                    .when(!bang.is_empty(), |d| d.child(div().flex_none().text_color(if selected && focused { gpui::white() } else { c.orange }).child(bang)))
                    .child(
                        div()
                            .min_w_0()
                            .overflow_hidden()
                            .text_ellipsis()
                            .text_color(fg)
                            .when(!open, |d| d.line_through())
                            .child(title.clone()),
                    ),
            )
            .child(
                h_flex()
                    .flex_none()
                    .gap(px(6.))
                    .text_size(px(11.))
                    .when_some(list_badge, |d, (title, color)| {
                        d.child(
                            h_flex()
                                .gap(px(4.))
                                .text_color(detail_fg)
                                .child(div().size(px(7.)).rounded_full().bg(color))
                                .child(title),
                        )
                    })
                    .children(details.into_iter().map(|(text, color)| div().text_color(color).child(text))),
            )
            .on_click(cx.listener(move |p, e: &ClickEvent, window, cx| {
                p.selected = Some((column, k_click.clone()));
                p.focus(window, cx);
                if e.click_count() >= 2 {
                    p.open_task(&k_click, window, cx);
                }
                cx.notify();
            }))
            .on_drag(drag, |d: &DraggedTask, _, _, cx| cx.new(|_| DragPreview(d.title.clone())))
            .context_menu(move |menu, window, cx| {
                let today = crate::tasks::today();
                let entity = entity.clone();
                let key = k_menu.clone();
                let item = |label: String, day: Option<NaiveDate>| {
                    let (entity, key) = (entity.clone(), key.clone());
                    PopupMenuItem::new(label).on_click(move |_, window, cx| {
                        entity.update(cx, |p, cx| p.set_day(&key, day, window, cx));
                    })
                };
                let saturday = next_weekday(today, Weekday::Sat, true);
                let monday = next_weekday(today, Weekday::Mon, false);
                let mut menu = menu
                    .item(item("Today".into(), Some(today)))
                    .item(item("Tomorrow".into(), Some(today + chrono::Duration::days(1))))
                    .item(item("This Weekend".into(), Some(saturday)))
                    .item(item("Next Week".into(), Some(monday)))
                    .separator();
                for i in 2..7 {
                    let d = today + chrono::Duration::days(i);
                    menu = menu.item(item(format!("{} {}", d.format("%A"), d.day()), Some(d)));
                }
                if has_day {
                    menu = menu.separator().item(item("Unplan".into(), None));
                }
                if !menu_lists.is_empty() {
                    let (entity, key, lists) = (entity.clone(), key.clone(), menu_lists.clone());
                    menu = menu.submenu("List", window, cx, move |mut sub, _, _| {
                        for (id, title, checked) in &lists {
                            let (entity, key, id) = (entity.clone(), key.clone(), id.clone());
                            sub = sub.item(PopupMenuItem::new(title.clone()).checked(*checked).on_click(move |_, window, cx| {
                                entity.update(cx, |p, cx| {
                                    let day = p.find(&key).and_then(|t| t.day());
                                    p.plan(&key, day, Some(id.clone()), window, cx);
                                });
                            }));
                        }
                        sub
                    });
                }
                let (e1, k1) = (entity.clone(), key.clone());
                let (e2, k2) = (entity.clone(), key.clone());
                menu.separator()
                    .item(PopupMenuItem::new(if open { "Mark as Done" } else { "Mark as Not Done" }).on_click(move |_, window, cx| {
                        e1.update(cx, |p, cx| p.toggle_done(&k1, window, cx));
                    }))
                    .item(PopupMenuItem::new("Show in Note").on_click(move |_, window, cx| {
                        e2.update(cx, |p, cx| p.open_task(&k2, window, cx));
                    }))
            })
    }

    fn event_row(&self, e: &CalendarEvent, c: &SystemColors) -> impl IntoElement + use<> {
        let color: Hsla = gpui::Rgba { r: e.color[0], g: e.color[1], b: e.color[2], a: 1. }.into();
        let time = if e.all_day { "all-day".to_string() } else { local_time(e.start) };
        h_flex()
            .flex_none()
            .h(px(22.))
            .px(px(8.))
            .gap(px(8.))
            .text_size(px(12.))
            .child(div().flex_none().w(px(3.)).h(px(14.)).rounded(px(1.5)).bg(color))
            .child(div().flex_none().w(px(44.)).text_color(c.secondary_label).child(time))
            .child(
                div()
                    .flex_1()
                    .min_w_0()
                    .overflow_hidden()
                    .whitespace_nowrap()
                    .text_ellipsis()
                    .text_color(c.label)
                    .child(SharedString::from(e.title.clone())),
            )
    }

    fn section_header(title: String, subtitle: String, c: &SystemColors, accent: bool) -> impl IntoElement {
        h_flex()
            .flex_none()
            .h(px(28.))
            .px(px(8.))
            .gap(px(6.))
            .items_end()
            .pb(px(4.))
            .text_size(px(13.))
            .child(div().font_weight(FontWeight::BOLD).text_color(if accent { c.accent } else { c.label }).child(title))
            .child(div().text_color(c.secondary_label).child(subtitle))
    }

    fn render_days(&mut self, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let c = SystemColors::get(cx);
        let today = crate::tasks::today();
        let mut sections: Vec<gpui::AnyElement> = Vec::new();
        let drop_bg = c.accent.opacity(if c.dark { 0.22 } else { 0.12 });
        if self.anchor <= today {
            let overdue: Vec<TaskItem> = self.overdue(today).into_iter().cloned().collect();
            if !overdue.is_empty() {
                let rows: Vec<_> = overdue.iter().map(|t| self.task_row(t, Column::Days, true, cx).into_any_element()).collect();
                sections.push(
                    v_flex()
                        .flex_none()
                        .pb(px(8.))
                        .child(Self::section_header("Overdue".into(), String::new(), &c, false))
                        .children(rows)
                        .into_any_element(),
                );
            }
        }
        for day in self.days() {
            let tasks: Vec<TaskItem> = self.on_day(day).into_iter().cloned().collect();
            let rows: Vec<_> = tasks.iter().map(|t| self.task_row(t, Column::Days, false, cx).into_any_element()).collect();
            let events: Vec<_> = events_on(&self.events, day).into_iter().map(|e| self.event_row(e, &c).into_any_element()).collect();
            let (title, subtitle) = day_title(day, today);
            sections.push(
                v_flex()
                    .id(SharedString::from(format!("day-{day}")))
                    .flex_none()
                    .min_h(px(44.))
                    .pb(px(8.))
                    .rounded(px(8.))
                    .drag_over::<DraggedTask>(move |s, _, _, _| s.bg(drop_bg))
                    .on_drop(cx.listener(move |p, d: &DraggedTask, window, cx| {
                        // ⌥-drop: choose the Reminders list too.
                        if window.modifiers().alt && !Self::lists(cx).0.is_empty() {
                            let at = window.mouse_position();
                            p.open_list_picker(d.key.clone(), day, at, window, cx);
                        } else {
                            p.set_day(&d.key, Some(day), window, cx);
                        }
                    }))
                    .child(Self::section_header(title, subtitle, &c, day == today))
                    .children(events)
                    .children(rows)
                    .into_any_element(),
            );
        }
        let scroll = self.days_scroll.clone();
        div()
            .relative()
            .flex_1()
            .min_w_0()
            .h_full()
            .child(gpui_kit::base::ScrollBounce::new(
                "planner-days-scroll",
                &scroll,
                v_flex()
                    .id("planner-days")
                    .size_full()
                    .px(px(12.))
                    .pb(px(40.))
                    .track_scroll(&scroll)
                    .overflow_y_scroll()
                    .children(sections),
            ))
            .vertical_scrollbar(&scroll)
    }

    fn render_unplanned(&mut self, cx: &mut Context<Self>) -> impl IntoElement + use<> {
        let c = SystemColors::get(cx);
        let groups: Vec<(PathBuf, Vec<TaskItem>)> =
            self.unplanned(cx).into_iter().map(|(p, v)| (p, v.into_iter().cloned().collect())).collect();
        let count: usize = groups.iter().map(|(_, v)| v.len()).sum();
        let checklists = self.checklist_count();
        let drop_bg = c.accent.opacity(if c.dark { 0.22 } else { 0.12 });
        let mut children: Vec<gpui::AnyElement> = Vec::new();
        for (path, tasks) in &groups {
            children.push(
                div()
                    .flex_none()
                    .px(px(8.))
                    .pt(px(10.))
                    .pb(px(2.))
                    .text_size(px(11.))
                    .font_weight(FontWeight::SEMIBOLD)
                    .text_color(c.secondary_label)
                    .overflow_hidden()
                    .whitespace_nowrap()
                    .text_ellipsis()
                    .child(note_name(path))
                    .into_any_element(),
            );
            for t in tasks {
                children.push(self.task_row(t, Column::Unplanned, false, cx).into_any_element());
            }
        }
        let empty = children.is_empty();
        let filtering = !self.query(cx).is_empty();
        let scroll = self.unplanned_scroll.clone();
        v_flex()
            .id("planner-unplanned")
            .flex_none()
            .w(px(UNPLANNED_WIDTH))
            .h_full()
            .rounded(px(8.))
            .drag_over::<DraggedTask>(move |s, _, _, _| s.bg(drop_bg))
            .on_drop(cx.listener(|p, d: &DraggedTask, window, cx| p.set_day(&d.key, None, window, cx)))
            .child(
                h_flex()
                    .flex_none()
                    .justify_between()
                    .items_end()
                    .child(Self::section_header("Unplanned".into(), if count > 0 { count.to_string() } else { String::new() }, &c, false))
                    .when(checklists > 0, |d| {
                        d.child(
                            div().pb(px(4.)).pr(px(4.)).child(
                                Checkbox::new("planner-checklists")
                                    .label(format!("Checklists ({checklists})"))
                                    .checked(self.show_checklists)
                                    .small()
                                    .on_click(cx.listener(|p, checked: &bool, _, cx| {
                                        p.show_checklists = *checked;
                                        cx.notify();
                                    })),
                            ),
                        )
                    }),
            )
            .child(
                div()
                    .px(px(4.))
                    .pb(px(4.))
                    .key_context("PlannerFilter")
                    .child(Input::new(&self.filter).small().cleanable(true)),
            )
            .child(
                div()
                    .relative()
                    .flex_1()
                    .min_h_0()
                    .child(gpui_kit::base::ScrollBounce::new(
                        "planner-unplanned-scroll",
                        &scroll,
                        v_flex()
                            .id("planner-unplanned-rows")
                            .size_full()
                            .pb(px(40.))
                            .track_scroll(&scroll)
                            .overflow_y_scroll()
                            .children(children)
                            .when(empty, |d| {
                                d.child(
                                    div()
                                        .px(px(8.))
                                        .pt(px(10.))
                                        .text_size(px(12.))
                                        .text_color(c.secondary_label)
                                        .child(if filtering { "No matching tasks" } else { "Every task has a day." }),
                                )
                            }),
                    ))
                    .vertical_scrollbar(&scroll),
            )
    }

    fn render_status(&self, cx: &App) -> Option<impl IntoElement + use<>> {
        let services = cx.try_global::<crate::tasks::TaskServices>()?;
        if !crate::settings::Settings::get(cx).reminders_sync {
            return None;
        }
        let state = services.engine.state();
        let c = SystemColors::get(cx);
        let (text, button): (String, Option<(&str, bool)>) = match state.access {
            Some(Access::Full) | None => (format!("Reminders: {}", state.error.as_ref()?), None),
            Some(Access::NotDetermined) => ("Reminders sync needs access to Reminders.".into(), Some(("Allow…", false))),
            Some(_) => ("Safire can't access Reminders.".into(), Some(("Open Privacy Settings…", true))),
        };
        Some(
            h_flex()
                .gap_2()
                .text_size(px(11.))
                .text_color(c.secondary_label)
                .child(text)
                .when_some(button, |d, (label, settings)| {
                    d.child(Button::new("reminders-access").label(label).xsmall().ghost().on_click(move |_, _, cx| {
                        crate::tasks::request_reminders_access(settings, cx);
                    }))
                }),
        )
    }
}

impl Focusable for Planner {
    fn focus_handle(&self, _: &App) -> FocusHandle {
        self.focus.clone()
    }
}

impl Render for Planner {
    fn render(&mut self, window: &mut Window, cx: &mut Context<Self>) -> impl IntoElement {
        self.list_focused = self.focus.contains_focused(window, cx) && window.is_window_active();
        self.ensure_events(cx);
        let c = SystemColors::get(cx);
        let today = crate::tasks::today();
        let status = self.render_status(cx);
        let days = self.render_days(cx);
        let unplanned = self.render_unplanned(cx);
        let picker = self.render_list_picker(cx);
        let range = format!(
            "{} – {}",
            self.anchor.format("%-d %B"),
            (self.anchor + chrono::Duration::days(DAYS - 1)).format("%-d %B")
        );
        // On the content surface, which paints the background (rounded).
        v_flex()
            .size_full()
            .text_color(c.label)
            .pt(px(crate::editor::TITLE_TOP))
            .child(
                h_flex()
                    .flex_none()
                    .px(px(crate::editor::SIDE_PAD))
                    .pb(px(12.))
                    .gap(px(12.))
                    .items_center()
                    .child(div().text_size(px(26.)).line_height(px(32.)).font_weight(FontWeight::BOLD).child("Planner"))
                    .child(div().flex_1().text_size(px(13.)).text_color(c.secondary_label).child(range))
                    .children(status)
                    .child(
                        h_flex()
                            .gap(px(2.))
                            .child(Button::new("planner-prev").label("‹").small().ghost().disabled(self.anchor <= today).on_click(cx.listener(|p, _, _, cx| p.shift_anchor(-7, cx))))
                            .child(Button::new("planner-today").label("Today").small().ghost().on_click(cx.listener(|p, _, _, cx| p.shift_anchor(0, cx))))
                            .child(Button::new("planner-next").label("›").small().ghost().on_click(cx.listener(|p, _, _, cx| p.shift_anchor(7, cx)))),
                    ),
            )
            .child(
                h_flex()
                    .id("planner-lists")
                    .key_context("PlannerList")
                    .track_focus(&self.focus)
                    .on_action(cx.listener(Self::select_up))
                    .on_action(cx.listener(Self::select_down))
                    .on_action(cx.listener(Self::select_left))
                    .on_action(cx.listener(Self::select_right))
                    .on_action(cx.listener(Self::on_toggle_done))
                    .on_action(cx.listener(Self::on_open_task))
                    .on_action(cx.listener(Self::on_next_day))
                    .on_action(cx.listener(Self::on_previous_day))
                    .on_action(cx.listener(Self::on_unplan))
                    .on_action(cx.listener(Self::on_close))
                    .flex_1()
                    .min_h_0()
                    .items_start()
                    .px(px(crate::editor::SIDE_PAD - 8.))
                    .gap(px(16.))
                    .child(unplanned)
                    .child(div().flex_none().w(px(0.5)).h_full().bg(c.separator))
                    .child(days),
            )
            .children(picker)
    }
}

// -- Helpers ------------------------------------------------------------------

/// Sort within a list: higher priority first, then by note and line.
fn order(a: &TaskItem, b: &TaskItem) -> std::cmp::Ordering {
    b.task.priority.cmp(&a.task.priority).then_with(|| a.path.cmp(&b.path)).then(a.line.cmp(&b.line))
}

pub fn note_name(path: &Path) -> String {
    path.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default()
}

fn short_date(d: NaiveDate) -> String {
    let today = crate::tasks::today();
    if d.year() == today.year() { d.format("%-d %b").to_string() } else { d.format("%-d %b %Y").to_string() }
}

fn day_title(day: NaiveDate, today: NaiveDate) -> (String, String) {
    let offset = (day - today).num_days();
    let title = match offset {
        0 => "Today".to_string(),
        1 => "Tomorrow".to_string(),
        2..=6 => day.format("%A").to_string(),
        _ => day.format("%A").to_string(),
    };
    let subtitle = if offset <= 1 { day.format("%A, %-d %B").to_string() } else { day.format("%-d %B").to_string() };
    (title, subtitle)
}

/// The next `weekday` after today (or today itself if `inclusive`).
fn next_weekday(today: NaiveDate, weekday: Weekday, inclusive: bool) -> NaiveDate {
    let start = if inclusive { 0 } else { 1 };
    (start..start + 7).map(|i| today + chrono::Duration::days(i)).find(|d| d.weekday() == weekday).unwrap_or(today)
}

fn local_time(ts: f64) -> String {
    use chrono::TimeZone as _;
    chrono::Local
        .timestamp_opt(ts as i64, 0)
        .single()
        .map(|t| t.format("%H:%M").to_string())
        .unwrap_or_default()
}

fn day_bounds(day: NaiveDate) -> (f64, f64) {
    use chrono::TimeZone as _;
    let at = |d: NaiveDate| {
        chrono::Local
            .from_local_datetime(&d.and_hms_opt(0, 0, 0).unwrap_or_default())
            .earliest()
            .map(|t| t.timestamp() as f64)
            .unwrap_or(0.)
    };
    (at(day), at(day + chrono::Duration::days(1)))
}

fn events_on(events: &[CalendarEvent], day: NaiveDate) -> Vec<&CalendarEvent> {
    let (start, end) = day_bounds(day);
    let mut v: Vec<&CalendarEvent> = events.iter().filter(|e| e.start < end && e.end > start).collect();
    v.sort_by(|a, b| b.all_day.cmp(&a.all_day).then(a.start.total_cmp(&b.start)));
    v
}

fn fetch_events(ek: &EventKit, from: NaiveDate, to: NaiveDate, ask: bool) -> Vec<CalendarEvent> {
    let mut access = EventKit::calendar_access();
    if access == Access::NotDetermined && ask {
        access = ek.request_calendar_access();
    }
    if access != Access::Full {
        return Vec::new();
    }
    ek.events(from, to).unwrap_or_default()
}

fn inactive_selection(c: &SystemColors) -> Hsla {
    if c.dark { gpui::white().opacity(0.13) } else { gpui::black().opacity(0.088) }
}

/// A 14 pt checkbox like the editor's.
fn checkbox(status: Status, c: &SystemColors, on_accent: bool) -> impl IntoElement {
    let size = px(14.);
    let base = div().size(size).rounded(px(4.)).flex().items_center().justify_center().text_size(px(10.)).font_weight(FontWeight::BOLD);
    match status {
        Status::Done => base.bg(if on_accent { gpui::white() } else { c.accent }).text_color(if on_accent { c.accent } else { gpui::white() }).child("✓"),
        Status::Cancelled => base.bg(c.tertiary_label).text_color(gpui::white()).child("–"),
        _ => base.border_1().border_color(if on_accent { gpui::white() } else { c.tertiary_label }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn day_titles() {
        let today = NaiveDate::from_ymd_opt(2026, 11, 13).unwrap();
        assert_eq!(day_title(today, today).0, "Today");
        assert_eq!(day_title(today + chrono::Duration::days(1), today).0, "Tomorrow");
        assert_eq!(day_title(today + chrono::Duration::days(3), today), ("Monday".into(), "16 November".into()));
        assert_eq!(next_weekday(today, Weekday::Sat, true), NaiveDate::from_ymd_opt(2026, 11, 14).unwrap());
        assert_eq!(next_weekday(today, Weekday::Mon, false), NaiveDate::from_ymd_opt(2026, 11, 16).unwrap());
    }
}
