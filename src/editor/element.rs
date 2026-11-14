//! The GPUI element that paints the editor.

use std::rc::Rc;
use std::time::Instant;

use gpui::{
    App, BorderStyle, Bounds, ContentMask, CursorStyle, Element, ElementId, ElementInputHandler, Entity,
    GlobalElementId, HitboxBehavior, InspectorElementId, IntoElement, LayoutId, Pixels, Point, Style,
    TextAlign, Window, fill, point, px, quad, relative, size,
};

use super::layout::{Deco, DocLayout};
use super::Editor;

pub struct EditorElement {
    editor: Entity<Editor>,
}

impl EditorElement {
    pub fn new(editor: Entity<Editor>) -> Self {
        Self { editor }
    }
}

pub struct Prepaint {
    layout: Option<Rc<DocLayout>>,
    origin: Point<Pixels>,
    hitboxes: Vec<gpui::Hitbox>,
    /// The hitboxes of hits that highlight under the pointer, with their
    /// bounds (window coordinates).
    highlights: Vec<(gpui::Hitbox, Bounds<Pixels>)>,
}

impl IntoElement for EditorElement {
    type Element = Self;
    fn into_element(self) -> Self {
        self
    }
}

impl Element for EditorElement {
    type RequestLayoutState = ();
    type PrepaintState = Prepaint;

    fn id(&self) -> Option<ElementId> {
        None
    }

    fn source_location(&self) -> Option<&'static core::panic::Location<'static>> {
        None
    }

    fn request_layout(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        window: &mut Window,
        cx: &mut App,
    ) -> (LayoutId, ()) {
        let mut style = Style::default();
        style.size.width = relative(1.).into();
        style.size.height = relative(1.).into();
        (window.request_layout(style, [], cx), ())
    }

    fn prepaint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        bounds: Bounds<Pixels>,
        _: &mut (),
        window: &mut Window,
        cx: &mut App,
    ) -> Prepaint {
        self.editor.update(cx, |editor, cx| {
            let width = editor.column_width_now(bounds.size.width);
            let column_x = bounds.left() + ((bounds.size.width - width) / 2.).max(px(16.));
            let moved = editor.column_x != column_x.round() || editor.column_width != width;
            editor.bounds = Some(bounds);
            editor.column_x = column_x.round();
            editor.column_width = width;
            if moved {
                // The title overlay is positioned from these in `render`.
                cx.notify();
            }
            editor.ensure_layout(width, window, cx);

            // With AppKit scrolling, `render` already took the scroll view's
            // offset for this frame (the title and the text must agree);
            // here only its size follows the note.
            let content = editor.max_scroll() + bounds.size.height;
            #[cfg(target_os = "macos")]
            if let Some(native) = &mut editor.native_scroll {
                native.set_geometry(bounds, content);
            }
            #[cfg(not(target_os = "macos"))]
            let _ = content;

            if let Some((offset, center)) = editor.scroll_target.take()
                && let Some(target) = editor.offset_bounds(offset)
            {
                let view_h = bounds.size.height;
                let inset = editor.style.top_inset();
                let (top, bottom) = (target.top() + inset, target.bottom() + inset);
                if center {
                    editor.scroll_y = (top - (view_h - target.size.height) / 2.).max(px(0.));
                } else if top < editor.scroll_y || bottom > editor.scroll_y + view_h {
                    editor.scroll_y = (top - px(48.).min(view_h / 4.)).max(px(0.));
                }
                editor.autoscroll = false;
            }
            if editor.autoscroll {
                editor.autoscroll = false;
                if let Some(caret) = editor.caret_bounds() {
                    let view_h = bounds.size.height;
                    let inset = editor.style.top_inset();
                    let top = caret.top() + inset;
                    let bottom = caret.bottom() + inset;
                    let margin = px(48.).min(view_h / 4.);
                    if top - margin < editor.scroll_y {
                        editor.scroll_y = (top - margin).max(px(0.));
                    } else if bottom + margin > editor.scroll_y + view_h {
                        editor.scroll_y = bottom + margin - view_h;
                    }
                    // A caret near the top keeps the title visible.
                    if caret.top() < px(80.) {
                        editor.scroll_y = editor.scroll_y.min(px(0.).max(top - view_h + margin));
                    }
                }
            }
            if editor.following_native() {
                // AppKit's offset, stretched past an edge or not.
            } else {
                // The editor moved the content itself (to the caret, a match…):
                // AppKit's scroll view goes there too.
                editor.scroll_y = editor.scroll_y.clamp(px(0.), editor.max_scroll());
                #[cfg(target_os = "macos")]
                if let Some(native) = &editor.native_scroll {
                    native.scroll_to(f32::from(editor.scroll_y));
                }
                editor.native_seen = editor.scroll_y;
            }
            if editor.layout.as_ref().is_some_and(|l| l.pending_images) {
                window.request_animation_frame();
            }
            let origin = point(editor.column_x, bounds.top() + editor.style.top_inset() - editor.scroll_y);
            let mut hitboxes = Vec::new();
            let mut highlights = Vec::new();
            if let Some(layout) = &editor.layout {
                for hit in &layout.hits {
                    let b = Bounds::new(hit.bounds.origin + origin, hit.bounds.size);
                    if b.bottom() < bounds.top() || b.top() > bounds.bottom() {
                        continue;
                    }
                    let hitbox = window.insert_hitbox(b, HitboxBehavior::Normal);
                    if hit.highlight {
                        highlights.push((hitbox.clone(), b));
                    }
                    hitboxes.push(hitbox);
                }
            }
            Prepaint { layout: editor.layout.clone(), origin, hitboxes, highlights }
        })
    }

    fn paint(
        &mut self,
        _: Option<&GlobalElementId>,
        _: Option<&InspectorElementId>,
        bounds: Bounds<Pixels>,
        _: &mut (),
        prepaint: &mut Prepaint,
        window: &mut Window,
        cx: &mut App,
    ) {
        let editor = self.editor.read(cx);
        let focus = editor.focus_handle.clone();
        let focused = focus.is_focused(window);
        let style = editor.style.clone();
        // As in AppKit: the selection turns grey when the text view or its
        // window loses focus.
        let selection_color = if focused && window.is_window_active() { style.selection } else { style.selection_inactive };
        let selection = editor.selection.range();
        let head = editor.selection.head;
        let head_line = editor.buffer.line_of(head);
        let sel_lines = editor.buffer.line_of(selection.start)..editor.buffer.line_of(selection.end) + 1;
        let cursor_visible = editor.cursor_visible && focused && selection.is_empty() && editor.mode == super::Mode::Editing;
        let scroll_y = editor.scroll_y;
        let max_scroll = editor.max_scroll();
        let show_scrollbar = editor.scrollbar_until.is_some_and(|t| t > Instant::now());
        let has_note = editor.path.is_some();
        let (matches, current_match) = match &editor.find {
            Some(f) => (f.matches.clone(), f.current),
            None => (Vec::new(), 0),
        };
        let line_starts: Vec<usize> = (0..editor.buffer.line_count()).map(|l| editor.buffer.line_range(l).start).collect();
        let line_of = |o: usize| line_starts.partition_point(|s| *s <= o).saturating_sub(1);
        let Some(layout) = prepaint.layout.clone() else { return };
        let origin = prepaint.origin;

        window.handle_input(&focus, ElementInputHandler::new(bounds, self.editor.clone()), cx);
        if !has_note {
            return;
        }

        window.with_content_mask(Some(ContentMask { bounds }), |window| {
            let view_top = bounds.top() - origin.y;
            let view_bottom = view_top + bounds.size.height;

            // Multi-line backgrounds (code blocks, callouts, tables).
            for deco in &layout.blocks {
                paint_deco(deco, origin, window, cx);
            }

            // The row under the pointer (Dataview tables), and a repaint
            // when the pointer moves to another one.
            let hovered = prepaint.highlights.iter().position(|(h, _)| h.is_hovered(window));
            if let Some(ix) = hovered {
                let b = prepaint.highlights[ix].1;
                window.paint_quad(quad(b, px(6.), style.table_head_bg, px(0.), gpui::transparent_black(), BorderStyle::default()));
            }
            if !prepaint.highlights.is_empty() {
                let boxes: Vec<gpui::Hitbox> = prepaint.highlights.iter().map(|(h, _)| h.clone()).collect();
                window.on_mouse_event(move |_: &gpui::MouseMoveEvent, phase, window, _| {
                    if phase == gpui::DispatchPhase::Bubble && boxes.iter().position(|h| h.is_hovered(window)) != hovered {
                        window.refresh();
                    }
                });
            }

            // Find matches.
            for (i, m) in matches.iter().enumerate() {
                let lines = line_of(m.start)..line_of(m.end) + 1;
                let color = if i == current_match { style.highlight_bg.opacity(1.6) } else { style.highlight_bg };
                for rect in layout.selection_rects(m.clone(), lines) {
                    window.paint_quad(quad(Bounds::new(rect.origin + origin, rect.size), px(3.), color, px(0.), gpui::transparent_black(), BorderStyle::default()));
                }
            }

            // Selection.
            if !selection.is_empty() {
                for rect in layout.selection_rects(selection.clone(), sel_lines.clone()) {
                    window.paint_quad(fill(Bounds::new(rect.origin + origin, rect.size), selection_color));
                }
            }

            let first = layout.line_at_y(view_top.max(px(0.)));
            for line in layout.lines[first.saturating_sub(1)..].iter() {
                if line.y > view_bottom {
                    break;
                }
                if line.y + line.height < view_top || line.height <= px(0.) {
                    continue;
                }
                let line_origin = point(origin.x, origin.y + line.y);
                for deco in &line.deco {
                    paint_deco(deco, line_origin, window, cx);
                }
                for tb in line.text.iter().chain(line.cells.iter()) {
                    let o = line_origin + tb.origin;
                    for (range, color) in &tb.pills {
                        for r in tb.range_rects(range.clone()) {
                            let inset = (tb.line_height * 0.14).round();
                            let r = Bounds::new(point(r.left() - tb.origin.x - px(1.), r.top() - tb.origin.y + inset) + o, size(r.size.width + px(2.), r.size.height - inset * 2.));
                            window.paint_quad(quad(r, px(4.), *color, px(0.), gpui::transparent_black(), BorderStyle::default()));
                        }
                    }
                    if let Some(shaped) = &tb.shaped {
                        let _ = shaped.paint_background(o, tb.line_height, TextAlign::Left, None, window, cx);
                        let _ = shaped.paint(o, tb.line_height, TextAlign::Left, None, window, cx);
                    }
                }
                if let Some(image) = &line.image {
                    let b = Bounds::new(line_origin + image.bounds.origin, image.bounds.size);
                    match &image.image {
                        Some(img) => {
                            let _ = window.paint_image(b, b, px(6.).into(), img.clone(), 0, false);
                        }
                        None => window.paint_quad(quad(b, px(6.), style.code_bg, px(0.), gpui::transparent_black(), BorderStyle::default())),
                    }
                }
            }

            // Pointer cursor over links and checkboxes.
            for hitbox in &prepaint.hitboxes {
                window.set_cursor_style(CursorStyle::PointingHand, hitbox);
            }

            // Caret.
            if cursor_visible
                && let Some(caret) = layout.caret_bounds(head_line, head)
            {
                window.paint_quad(fill(Bounds::new(caret.origin + origin, caret.size), style.caret));
            }

            // Overlay scrollbar while scrolling.
            if show_scrollbar && max_scroll > px(0.) {
                let view_h = bounds.size.height;
                let content_h = view_h + max_scroll;
                let thumb_h = (view_h * (view_h / content_h)).max(px(28.));
                let t = (scroll_y / max_scroll).clamp(0., 1.);
                let y = bounds.top() + px(4.) + (view_h - thumb_h - px(8.)) * t;
                let b = Bounds::new(point(bounds.right() - px(9.), y), size(px(5.), thumb_h));
                window.paint_quad(quad(b, px(2.5), style.text.opacity(0.22), px(0.), gpui::transparent_black(), BorderStyle::default()));
            }
        });
    }
}

fn paint_deco(deco: &Deco, origin: Point<Pixels>, window: &mut Window, cx: &mut App) {
    match deco {
        Deco::Quad { bounds, color, radius, border } => {
            let b = Bounds::new(bounds.origin + origin, bounds.size);
            let (bw, bc) = border.unwrap_or((px(0.), gpui::transparent_black()));
            window.paint_quad(quad(b, *radius, *color, bw, bc, BorderStyle::default()));
        }
        Deco::Text { origin: o, line_height, shaped } => {
            let _ = shaped.paint(origin + *o, *line_height, TextAlign::Left, None, window, cx);
        }
        Deco::Icon { bounds, path, color } => {
            let b = Bounds::new(bounds.origin + origin, bounds.size);
            let _ = window.paint_svg(b, path.clone(), None, gpui::TransformationMatrix::unit(), *color, cx);
        }
    }
}
