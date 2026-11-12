//! Keeping the open note and its file in sync.
//!
//! Invariants:
//! * `disk.base` is the last text the editor and the file agreed on.
//! * Nothing is written over a version of the file the editor has not seen:
//!   every save first compares the file's stamp and, if it changed, merges
//!   the new contents in (compare-and-swap).
//! * When both sides changed the same lines, the editor keeps the user's
//!   text and the other version is saved next to the note before anything
//!   is overwritten. If that copy cannot be written, nothing is overwritten.
//! * External changes are applied as minimal edits on the undo stack, so the
//!   caret stays put and the change can be undone.

use std::io;
use std::path::PathBuf;

use gpui::{
    ClickEvent, Context, IntoElement, ParentElement, SharedString, Styled, Window, div, prelude::FluentBuilder, px,
};
use gpui_kit::component::button::{Button, ButtonVariants as _};
use gpui_kit::component::{ActiveTheme as _, Sizable as _, h_flex};

use super::buffer::{EditKind, Selection};
use super::commands::map_offset;
use super::{Editor, EditorEvent};
use crate::disk::{self, NoteFile, Stamp, TextFormat};
use crate::merge::{self, Reconcile};

#[derive(Default)]
pub(crate) struct DiskState {
    /// The last text the editor and the file agreed on (the merge base).
    pub base: String,
    /// The file's stamp when `base` was read or written. `None` until the
    /// file exists.
    pub stamp: Option<Stamp>,
    pub format: TextFormat,
    /// Not valid UTF-8: shown, but never written back.
    pub read_only: bool,
}

#[derive(Clone, Debug, PartialEq)]
pub enum SyncIssue {
    /// Both sides changed the same lines. The editor kept the user's text;
    /// the other version was saved as `copy`.
    Conflict { copy: PathBuf },
    /// The file was deleted on disk while the note had unsaved changes.
    Deleted,
    SaveFailed(String),
    ReadOnly,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum DiskStatus {
    Unchanged,
    /// The disk's text was taken (no local changes).
    Updated,
    /// Both sides changed different lines; the editor now holds the merge.
    Merged,
    /// Both sides changed the same lines; see [`SyncIssue::Conflict`].
    Conflict,
    /// The other version could not be preserved, so nothing may be written.
    Blocked,
    /// The file no longer exists at the note's path.
    Missing,
}

impl Editor {
    pub(crate) fn set_disk_state(&mut self, file: &NoteFile) {
        self.disk = DiskState {
            base: file.text.clone(),
            stamp: Some(file.stamp),
            format: file.format,
            read_only: file.lossy,
        };
        self.issue = file.lossy.then_some(SyncIssue::ReadOnly);
    }

    /// Identity of the open file (survives renames and moves).
    pub fn file_id(&self) -> Option<disk::FileId> {
        self.disk.stamp.map(|s| s.id())
    }

    /// The text last agreed with the file (to recognise it elsewhere).
    pub fn disk_text(&self) -> &str {
        &self.disk.base
    }

    /// Bring in changes other programs made to the file, merging them with
    /// unsaved edits. Cheap when nothing changed (one `stat`).
    pub fn sync_with_disk(&mut self, cx: &mut Context<Self>) -> DiskStatus {
        let status = self.check_disk(cx);
        if matches!(status, DiskStatus::Merged | DiskStatus::Conflict) {
            // Put the combined (or our) text on disk right away; the other
            // version is already safe in the base / conflict copy.
            self.write_to_disk(cx);
        }
        status
    }

    pub(crate) fn check_disk(&mut self, cx: &mut Context<Self>) -> DiskStatus {
        let Some(path) = self.path.clone() else { return DiskStatus::Unchanged };
        let stamp = match Stamp::of(&path) {
            Ok(stamp) => stamp,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return DiskStatus::Missing,
            Err(_) => return DiskStatus::Unchanged,
        };
        if self.disk.stamp == Some(stamp) {
            return DiskStatus::Unchanged;
        }
        let file = match disk::read_note(&path) {
            Ok(file) => file,
            Err(err) if err.kind() == io::ErrorKind::NotFound => return DiskStatus::Missing,
            Err(_) => return DiskStatus::Unchanged,
        };
        self.disk.stamp = Some(file.stamp);
        self.disk.format = file.format;
        if file.lossy && !self.disk.read_only {
            self.disk.read_only = true;
            self.issue = Some(SyncIssue::ReadOnly);
        }
        if matches!(self.issue, Some(SyncIssue::Deleted)) {
            // The file came back (restored from the Trash, re-synced…).
            self.issue = None;
        }
        if file.text == self.disk.base {
            return DiskStatus::Unchanged;
        }
        let ours = self.buffer.text().to_string();
        match merge::reconcile(&self.disk.base, &ours, &file.text) {
            Reconcile::Nothing => {
                self.disk.base = file.text;
                if self.buffer.text() == self.disk.base {
                    self.buffer.mark_saved();
                }
                cx.notify();
                DiskStatus::Unchanged
            }
            Reconcile::TakeTheirs => {
                self.apply_external(&file.text, cx);
                self.disk.base = file.text;
                self.buffer.mark_saved();
                DiskStatus::Updated
            }
            Reconcile::Merged(merged) => {
                self.apply_external(&merged, cx);
                self.disk.base = file.text;
                DiskStatus::Merged
            }
            Reconcile::Conflict => {
                let copy = disk::conflict_copy_path(&path);
                match disk::write_note(&copy, &file.text, file.format) {
                    Ok(_) => {
                        self.disk.base = file.text;
                        self.issue = Some(SyncIssue::Conflict { copy });
                        cx.notify();
                        DiskStatus::Conflict
                    }
                    Err(err) => {
                        // Can't preserve their version: keep both untouched.
                        self.disk.stamp = None;
                        self.issue = Some(SyncIssue::SaveFailed(format!(
                            "The note changed on disk and the other version couldn't be kept ({err}). Not saving."
                        )));
                        cx.notify();
                        DiskStatus::Blocked
                    }
                }
            }
        }
    }

    /// Save unsaved changes, merging in anything new on disk first.
    pub fn save(&mut self, cx: &mut Context<Self>) {
        self.save_task = None;
        if self.path.is_none() || !self.buffer.is_dirty() || self.disk.read_only {
            return;
        }
        if matches!(self.issue, Some(SyncIssue::Deleted)) {
            // Don't silently undo someone else's delete; the banner asks.
            return;
        }
        match self.check_disk(cx) {
            DiskStatus::Missing if self.disk.stamp.is_some() => {
                self.issue = Some(SyncIssue::Deleted);
                cx.emit(EditorEvent::FileMissing);
                cx.notify();
                return;
            }
            DiskStatus::Blocked => return,
            _ => {}
        }
        if self.buffer.is_dirty() {
            self.write_to_disk(cx);
        }
    }

    fn write_to_disk(&mut self, cx: &mut Context<Self>) {
        let Some(path) = self.path.clone() else { return };
        if self.disk.read_only {
            return;
        }
        let text = self.buffer.text().to_string();
        match disk::write_note(&path, &text, self.disk.format) {
            Ok(stamp) => {
                self.disk.base = text;
                self.disk.stamp = Some(stamp);
                self.buffer.mark_saved();
                if matches!(self.issue, Some(SyncIssue::SaveFailed(_))) {
                    self.issue = None;
                }
                cx.emit(EditorEvent::Saved);
            }
            Err(err) => self.issue = Some(SyncIssue::SaveFailed(err.to_string())),
        }
        cx.notify();
    }

    /// Replace the text with `new_text` as one undoable step that touches
    /// only the changed lines, keeping the caret where it was.
    fn apply_external(&mut self, new_text: &str, cx: &mut Context<Self>) {
        let edits = merge::edits(self.buffer.text(), new_text);
        if edits.is_empty() {
            return;
        }
        self.shift_folded(&edits);
        let selection = Selection::new(map_offset(self.selection.anchor, &edits), map_offset(self.selection.head, &edits));
        let before = self.selection;
        self.buffer.edit(edits, before, selection, EditKind::Other);
        self.buffer.break_undo_group();
        self.reparse();
        self.selection = Selection::new(self.buffer.clamp(selection.anchor), self.buffer.clamp(selection.head));
        self.marked = None;
        self.completion = None;
        self.refresh_find(cx);
        cx.notify();
    }

    /// The file was renamed or moved by another program: keep editing it at
    /// its new path. Its contents are checked on the next sync.
    pub fn follow_move(&mut self, path: PathBuf, window: &mut Window, cx: &mut Context<Self>) {
        self.set_path(path, window, cx);
    }

    /// The file is gone and could not be found elsewhere in the vault.
    pub fn mark_deleted(&mut self, cx: &mut Context<Self>) {
        self.save_task = None;
        self.issue = Some(SyncIssue::Deleted);
        cx.notify();
    }

    fn restore_deleted(&mut self, cx: &mut Context<Self>) {
        self.issue = None;
        self.disk.stamp = None;
        self.write_to_disk(cx);
    }

    fn discard_deleted(&mut self, window: &mut Window, cx: &mut Context<Self>) {
        self.issue = None;
        self.buffer.mark_saved();
        self.close(window, cx);
        cx.emit(EditorEvent::Closed);
    }

    fn use_other_version(&mut self, copy: PathBuf, cx: &mut Context<Self>) {
        let Ok(file) = disk::read_note(&copy) else {
            self.issue = Some(SyncIssue::SaveFailed(format!("Couldn't read {}", copy.display())));
            cx.notify();
            return;
        };
        self.apply_external(&file.text, cx);
        self.issue = None;
        self.write_to_disk(cx);
        // Only once their text is safely in the note does the copy go.
        if !self.buffer.is_dirty()
            && let Err(err) = disk::move_to_trash(&copy)
        {
            eprintln!("safire: couldn't move {} to the Trash: {err}", copy.display());
        }
    }

    pub(crate) fn render_issue(&self, cx: &mut Context<Self>) -> Option<impl IntoElement + use<>> {
        let issue = self.issue.clone()?;
        let theme = cx.theme();
        let entity = cx.entity();
        let (message, warn): (SharedString, bool) = match &issue {
            SyncIssue::Conflict { copy } => (
                format!(
                    "Changed on disk while you were editing. Yours is kept; theirs is in “{}”.",
                    copy.file_stem().map(|s| s.to_string_lossy().to_string()).unwrap_or_default()
                )
                .into(),
                true,
            ),
            SyncIssue::Deleted => ("This note was deleted on disk. Your unsaved text is still here.".into(), true),
            SyncIssue::SaveFailed(err) => (format!("Couldn't save: {err}").into(), true),
            SyncIssue::ReadOnly => ("This file isn't UTF-8 text, so it's read-only to avoid damaging it.".into(), false),
        };
        let button = |id: &'static str, label: &'static str| Button::new(id).label(label).small();
        let actions = match issue {
            SyncIssue::Conflict { copy } => {
                let (e1, e2, e3) = (entity.clone(), entity.clone(), entity.clone());
                let (c1, c2) = (copy.clone(), copy);
                vec![
                    button("sync-open", "Open other").on_click(move |_: &ClickEvent, _, cx| {
                        let c = c1.clone();
                        e1.update(cx, |_, cx| cx.emit(EditorEvent::OpenPath(c)));
                    }),
                    button("sync-use", "Use other").on_click(move |_: &ClickEvent, _, cx| {
                        let c = c2.clone();
                        e2.update(cx, |e, cx| e.use_other_version(c, cx));
                    }),
                    button("sync-dismiss", "Dismiss").ghost().on_click(move |_: &ClickEvent, _, cx| {
                        e3.update(cx, |e, cx| {
                            e.issue = None;
                            cx.notify();
                        });
                    }),
                ]
            }
            SyncIssue::Deleted => {
                let (e1, e2) = (entity.clone(), entity.clone());
                vec![
                    button("sync-restore", "Save again").on_click(move |_: &ClickEvent, _, cx| {
                        e1.update(cx, |e, cx| e.restore_deleted(cx));
                    }),
                    button("sync-discard", "Discard").ghost().on_click(move |_: &ClickEvent, window, cx| {
                        e2.update(cx, |e, cx| e.discard_deleted(window, cx));
                    }),
                ]
            }
            SyncIssue::SaveFailed(_) => {
                let e1 = entity.clone();
                vec![button("sync-retry", "Retry").on_click(move |_: &ClickEvent, _, cx| {
                    e1.update(cx, |e, cx| {
                        e.issue = None;
                        e.save(cx);
                    });
                })]
            }
            SyncIssue::ReadOnly => Vec::new(),
        };
        Some(
            div().absolute().top(px(10.)).left_0().right_0().flex().justify_center().child(
                h_flex()
                    .mx_6()
                    .max_w(px(680.))
                    .gap_3()
                    .pl_3()
                    .pr_1p5()
                    .py_1p5()
                    .rounded_lg()
                    .border_1()
                    .border_color(if warn { theme.warning.opacity(0.5) } else { theme.border })
                    .bg(theme.popover)
                    .shadow_md()
                    .text_size(px(12.5))
                    .child(div().flex_1().min_w_0().child(message))
                    .when(!actions.is_empty(), |d| d.child(h_flex().flex_none().gap_1().children(actions))),
            ),
        )
    }
}
