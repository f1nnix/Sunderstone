//! Live Preview layout.
//!
//! Turns the syntax model plus the current selection into positioned, shaped
//! text boxes and decorations. Markup is hidden unless the selection touches
//! the element it belongs to (Obsidian's "reveal on caret" behaviour).
//! All coordinates here are relative to the top-left corner of the text
//! column; the element adds the column origin and scroll offset.

use std::collections::{HashMap, HashSet};
use std::hash::{Hash, Hasher};
use std::ops::Range;
use std::path::PathBuf;
use std::rc::Rc;
use std::sync::Arc;

use gpui::{
    App, Bounds, Hsla, ImgResourceLoader, Pixels, Point, RenderImage, Resource, SharedString,
    StrikethroughStyle, TextRun, UnderlineStyle, Window, WrappedLine, point, px, size,
};
use safire_markdown::{Align, BlockKind, Document, Inline, InlineKind, Line, LineKind};

use super::style::EditorStyle;

mod dataview;

// Spacing for 13 pt body text. A table row comes out at 24 pt, as in an
// AppKit table view.
pub const INDENT: f32 = 22.;
pub const QUOTE_INDENT: f32 = 16.;
const CODE_PAD_X: f32 = 12.;
const CODE_PAD_Y: f32 = 8.;
const CALLOUT_PAD_X: f32 = 12.;
const CALLOUT_PAD_Y: f32 = 8.;
const CELL_PAD_X: f32 = 10.;
const CELL_PAD_Y: f32 = 4.;
const PROP_KEY_W: f32 = 120.;
const TAB_WIDTH: usize = 4;

/// Answers questions about the vault for link colouring and embeds.
pub trait Resolver {
    fn note_exists(&self, target: &str) -> bool;
    fn resolve_file(&self, target: &str) -> Option<PathBuf>;
}

pub struct LayoutInput<'a> {
    pub text: &'a str,
    pub doc: &'a Document,
    pub selection: Range<usize>,
    pub marked: Option<Range<usize>>,
    pub source: bool,
    /// Reading view: also hides comments and block ids.
    pub reading: bool,
    pub width: Pixels,
    pub style: &'a EditorStyle,
    pub folded: &'a HashSet<usize>,
    pub resolver: &'a dyn Resolver,
    /// The note's file (Dataview blocks run against it).
    pub note: Option<&'a std::path::Path>,
}

// ---------------------------------------------------------------------------
// Output

#[derive(Default)]
pub struct DocLayout {
    pub lines: Vec<LineLayout>,
    pub height: Pixels,
    /// Backgrounds and frames spanning several lines (code, callouts, tables).
    pub blocks: Vec<Deco>,
    /// Clickable regions (checkboxes, links, callout folds).
    pub hits: Vec<Hit>,
    /// Some images were still loading; the layout must be rebuilt.
    pub pending_images: bool,
    /// Lines whose rows are table cells; used for caret snapping.
    pub source: bool,
}

pub struct LineLayout {
    pub buf: Range<usize>,
    pub y: Pixels,
    pub height: Pixels,
    pub text: Option<TextBox>,
    /// Table cells or the key/value columns of a property line.
    pub cells: Vec<TextBox>,
    pub deco: Vec<Deco>,
    pub image: Option<ImageBox>,
    pub table_row: bool,
}

pub struct TextBox {
    /// Relative to the line's top-left corner.
    pub origin: Point<Pixels>,
    pub line_height: Pixels,
    pub shaped: Option<Rc<WrappedLine>>,
    pub map: DisplayMap,
    pub pills: Vec<(Range<usize>, Hsla)>,
    /// Buffer range this box represents (for caret lookup).
    pub buf: Range<usize>,
    /// Pass caret lookups through to this box (false for decorative cells).
    pub editable: bool,
}

pub struct ImageBox {
    pub bounds: Bounds<Pixels>,
    pub image: Option<Arc<RenderImage>>,
}

#[derive(Clone)]
pub enum Deco {
    Quad { bounds: Bounds<Pixels>, color: Hsla, radius: Pixels, border: Option<(Pixels, Hsla)> },
    Text { origin: Point<Pixels>, line_height: Pixels, shaped: Rc<WrappedLine> },
    /// An SVG from the bundled icon set (e.g. `icons/chevron-down.svg`).
    Icon { bounds: Bounds<Pixels>, path: SharedString, color: Hsla },
}

#[derive(Clone, Debug)]
pub enum HitAction {
    ToggleTask(usize),
    /// A `true` / `false` property value starting at this offset.
    ToggleProperty(usize),
    OpenNote(String),
    OpenUrl(String),
    ToggleCallout(usize),
    /// Check off or reopen a task line of a note (vault-relative path).
    ToggleTaskIn { path: String, line: usize, raw: String },
}

#[derive(Clone, Debug)]
pub struct Hit {
    pub bounds: Bounds<Pixels>,
    pub action: HitAction,
    /// Highlight `bounds` while the pointer is over it (a row of a
    /// Dataview table that opens its note).
    pub highlight: bool,
}

#[derive(Clone, Debug)]
pub struct Seg {
    pub disp: Range<usize>,
    pub buf: Range<usize>,
    pub atomic: bool,
}

/// Maps between display offsets (in the shaped string) and buffer offsets.
#[derive(Clone, Debug, Default)]
pub struct DisplayMap {
    pub segs: Vec<Seg>,
    /// Buffer offset used when the box shows no buffer text at all.
    pub empty_at: usize,
}

#[derive(Clone, Copy, PartialEq, Eq, Debug)]
pub enum Bias {
    Left,
    Right,
}

impl DisplayMap {
    pub fn to_display(&self, offset: usize) -> usize {
        let mut result = 0;
        for seg in &self.segs {
            if offset < seg.buf.start {
                return result;
            }
            if offset <= seg.buf.end {
                if seg.atomic {
                    return if offset == seg.buf.start { seg.disp.start } else { seg.disp.end };
                }
                return (seg.disp.start + (offset - seg.buf.start)).min(seg.disp.end);
            }
            result = seg.disp.end;
        }
        result
    }

    pub fn to_buffer(&self, disp: usize, bias: Bias) -> usize {
        let segs: Vec<&Seg> = self.segs.iter().filter(|s| !s.disp.is_empty() || !s.buf.is_empty()).collect();
        if segs.is_empty() {
            return self.empty_at;
        }
        let mut candidate: Option<usize> = None;
        for (ix, seg) in segs.iter().enumerate() {
            if disp < seg.disp.start {
                break;
            }
            if disp <= seg.disp.end {
                let value = if seg.atomic {
                    if disp == seg.disp.start {
                        seg.buf.start
                    } else if disp == seg.disp.end {
                        seg.buf.end
                    } else if disp - seg.disp.start < seg.disp.end - disp {
                        seg.buf.start
                    } else {
                        seg.buf.end
                    }
                } else {
                    seg.buf.start + (disp - seg.disp.start)
                };
                let at_end = disp == seg.disp.end;
                let has_next = segs.get(ix + 1).is_some_and(|n| n.disp.start == disp);
                if at_end && has_next {
                    if bias == Bias::Left {
                        return value;
                    }
                    candidate = Some(value);
                    continue;
                }
                return value;
            }
            candidate = Some(seg.buf.end);
        }
        candidate.unwrap_or(segs.last().map(|s| s.buf.end).unwrap_or(self.empty_at))
    }
}

impl TextBox {
    pub fn row_starts(&self) -> Vec<usize> {
        let mut starts = vec![0];
        if let Some(shaped) = &self.shaped {
            for boundary in shaped.wrap_boundaries() {
                let run = &shaped.unwrapped_layout.runs[boundary.run_ix];
                starts.push(run.glyphs[boundary.glyph_ix].index);
            }
        }
        starts
    }

    pub fn len(&self) -> usize {
        self.shaped.as_ref().map(|s| s.len()).unwrap_or(0)
    }

    pub fn rows(&self) -> usize {
        self.shaped.as_ref().map(|s| s.wrap_boundaries().len() + 1).unwrap_or(1)
    }

    pub fn height(&self) -> Pixels {
        self.line_height * self.rows() as f32
    }

    pub fn width(&self) -> Pixels {
        self.shaped.as_ref().map(|s| s.width()).unwrap_or(px(0.))
    }

    fn x_for(&self, ix: usize) -> Pixels {
        self.shaped.as_ref().map(|s| s.unwrapped_layout.x_for_index(ix)).unwrap_or(px(0.))
    }

    /// Position of a display index, relative to the box origin. At a wrap
    /// boundary the position on the next row is returned.
    pub fn position(&self, ix: usize) -> Point<Pixels> {
        let starts = self.row_starts();
        let row = starts.iter().rposition(|s| *s <= ix).unwrap_or(0);
        let x = self.x_for(ix) - self.x_for(starts[row]);
        point(x, self.line_height * row as f32)
    }

    pub fn index_at(&self, p: Point<Pixels>) -> usize {
        let Some(shaped) = &self.shaped else { return 0 };
        let rows = self.rows();
        let row = ((p.y / self.line_height).floor().max(0.) as usize).min(rows - 1);
        let probe = point(p.x.max(px(0.)), self.line_height * row as f32 + self.line_height / 2.);
        match shaped.closest_index_for_position(probe, self.line_height) {
            Ok(ix) | Err(ix) => ix,
        }
    }

    /// Rectangles covering a display range, one per visual row.
    pub fn range_rects(&self, range: Range<usize>) -> Vec<Bounds<Pixels>> {
        let starts = self.row_starts();
        let len = self.len();
        let mut rects = Vec::new();
        for (row, start) in starts.iter().enumerate() {
            let end = starts.get(row + 1).copied().unwrap_or(len);
            let a = range.start.max(*start);
            let b = range.end.min(end);
            if a > b || (a == b && !(range.is_empty() && a == range.start)) {
                continue;
            }
            let base = self.x_for(*start);
            let x0 = self.x_for(a) - base;
            let x1 = self.x_for(b) - base;
            rects.push(Bounds::new(
                point(self.origin.x + x0, self.origin.y + self.line_height * row as f32),
                size(x1 - x0, self.line_height),
            ));
        }
        rects
    }

    pub fn contains_offset(&self, offset: usize) -> bool {
        self.editable && self.buf.start <= offset && offset <= self.buf.end
    }
}

impl DocLayout {
    pub fn line_at_y(&self, y: Pixels) -> usize {
        if self.lines.is_empty() {
            return 0;
        }
        let ix = self.lines.partition_point(|l| l.y + l.height <= y);
        let mut ix = ix.min(self.lines.len() - 1);
        // Skip collapsed lines (they cannot hold the caret).
        while ix + 1 < self.lines.len() && self.lines[ix].height <= px(0.5) {
            ix += 1;
        }
        while ix > 0 && self.lines[ix].height <= px(0.5) {
            ix -= 1;
        }
        ix
    }

    pub(crate) fn box_for_offset<'a>(&'a self, line: &'a LineLayout, offset: usize) -> Option<&'a TextBox> {
        if !line.cells.is_empty() {
            let editable: Vec<&TextBox> = line.cells.iter().filter(|c| c.editable).collect();
            if let Some(cell) = editable.iter().find(|c| c.contains_offset(offset)) {
                return Some(cell);
            }
            if line.text.is_none() {
                // Nearest cell.
                return editable
                    .iter()
                    .min_by_key(|c| {
                        if offset < c.buf.start { c.buf.start - offset } else { offset.saturating_sub(c.buf.end) }
                    })
                    .copied()
                    .or(line.cells.first());
            }
        }
        line.text.as_ref()
    }

    /// Vertical extent of the visual row holding `offset` and of the text box
    /// that row belongs to (both without the line's padding):
    /// `(row_top, row_bottom, box_top, box_bottom)`.
    pub fn row_span(&self, line_ix: usize, offset: usize) -> Option<(Pixels, Pixels, Pixels, Pixels)> {
        let line = self.lines.get(line_ix)?;
        let Some(tb) = self.box_for_offset(line, offset) else {
            return Some((line.y, line.y + line.height, line.y, line.y + line.height));
        };
        let p = tb.position(tb.map.to_display(offset));
        let box_top = line.y + tb.origin.y;
        let row_top = box_top + p.y;
        Some((row_top, row_top + tb.line_height, box_top, box_top + tb.height()))
    }

    /// Caret rectangle for a buffer offset (relative to the column origin).
    pub fn caret_bounds(&self, line_ix: usize, offset: usize) -> Option<Bounds<Pixels>> {
        let line = self.lines.get(line_ix)?;
        let Some(tb) = self.box_for_offset(line, offset) else {
            return Some(Bounds::new(point(px(0.), line.y), size(px(2.), line.height.max(px(18.)))));
        };
        let disp = tb.map.to_display(offset);
        let p = tb.position(disp);
        let inset = (tb.line_height * 0.12).round();
        Some(Bounds::new(
            point(tb.origin.x + p.x, line.y + tb.origin.y + p.y + inset),
            size(px(2.), tb.line_height - inset * 2.),
        ))
    }

    /// Buffer offset under a point (relative to the column origin).
    pub fn offset_at(&self, p: Point<Pixels>, bias: Bias) -> usize {
        if self.lines.is_empty() {
            return 0;
        }
        if p.y < px(0.) {
            return self.lines[0].buf.start;
        }
        if p.y >= self.height {
            return self.lines.last().unwrap().buf.end;
        }
        let line = &self.lines[self.line_at_y(p.y)];
        let local = point(p.x, p.y - line.y);
        let editable_cells: Vec<&TextBox> = line.cells.iter().filter(|c| c.editable).collect();
        let tb = if !editable_cells.is_empty() && line.text.is_none() {
            editable_cells
                .iter()
                .rev()
                .find(|c| local.x >= c.origin.x - px(CELL_PAD_X))
                .copied()
                .unwrap_or(editable_cells[0])
        } else if let Some(tb) = &line.text {
            tb
        } else {
            return line.buf.start;
        };
        let ix = tb.index_at(point(local.x - tb.origin.x, local.y - tb.origin.y));
        tb.map.to_buffer(ix, bias)
    }

    /// Rectangles covering a buffer range (relative to the column origin).
    pub fn selection_rects(&self, range: Range<usize>, line_range: Range<usize>) -> Vec<Bounds<Pixels>> {
        let mut rects = Vec::new();
        for ix in line_range {
            let Some(line) = self.lines.get(ix) else { break };
            if line.height <= px(0.5) {
                continue;
            }
            let boxes: Vec<&TextBox> = if line.cells.iter().any(|c| c.editable) {
                line.cells.iter().filter(|c| c.editable).collect()
            } else {
                line.text.iter().collect()
            };
            if boxes.is_empty() {
                if range.start <= line.buf.start && range.end > line.buf.end {
                    rects.push(Bounds::new(point(px(0.), line.y), size(px(6.), line.height)));
                }
                continue;
            }
            for tb in boxes {
                let start = range.start.max(tb.buf.start);
                let end = range.end.min(tb.buf.end);
                if start < end {
                    let a = tb.map.to_display(start);
                    let b = tb.map.to_display(end);
                    for mut r in tb.range_rects(a..b) {
                        r.origin.y += line.y;
                        rects.push(r);
                    }
                }
                // Show the newline as a small extension when the selection
                // continues past the end of the line.
                if range.end > tb.buf.end && range.start <= tb.buf.end && !line.table_row {
                    let p = tb.position(tb.len());
                    rects.push(Bounds::new(
                        point(tb.origin.x + p.x, line.y + tb.origin.y + p.y),
                        size(px(6.), tb.line_height),
                    ));
                }
            }
        }
        rects
    }

    /// Move an offset out of hidden table separators.
    pub fn snap(&self, offset: usize, forward: bool, line_ix: usize) -> usize {
        if self.source {
            return offset;
        }
        let Some(line) = self.lines.get(line_ix) else { return offset };
        if !line.table_row && !(line.height <= px(0.5) && self.is_table_gap(line_ix)) {
            return offset;
        }
        let cells: Vec<&TextBox> = line.cells.iter().filter(|c| c.editable).collect();
        if cells.iter().any(|c| c.buf.start <= offset && offset <= c.buf.end) {
            return offset;
        }
        if forward {
            if let Some(c) = cells.iter().find(|c| c.buf.start >= offset) {
                return c.buf.start;
            }
            // Next line.
            let mut ix = line_ix + 1;
            while let Some(next) = self.lines.get(ix) {
                if next.table_row
                    && let Some(c) = next.cells.iter().find(|c| c.editable) {
                        return c.buf.start;
                    }
                if next.height > px(0.5) {
                    return next.buf.start;
                }
                ix += 1;
            }
            line.buf.end
        } else {
            if let Some(c) = cells.iter().rev().find(|c| c.buf.end <= offset) {
                return c.buf.end;
            }
            let mut ix = line_ix;
            while ix > 0 {
                ix -= 1;
                let prev = &self.lines[ix];
                if prev.table_row
                    && let Some(c) = prev.cells.iter().rev().find(|c| c.editable) {
                        return c.buf.end;
                    }
                if prev.height > px(0.5) {
                    return prev.buf.end;
                }
            }
            line.buf.start
        }
    }

    fn is_table_gap(&self, line_ix: usize) -> bool {
        let prev = line_ix.checked_sub(1).and_then(|i| self.lines.get(i));
        let next = self.lines.get(line_ix + 1);
        prev.is_some_and(|l| l.table_row) && next.is_some_and(|l| l.table_row)
    }
}

// ---------------------------------------------------------------------------
// Shaping cache

#[derive(Clone, Copy, PartialEq, Debug)]
struct RunStyle {
    mono: bool,
    bold: bool,
    italic: bool,
    strike: bool,
    underline: bool,
    wavy: bool,
    color: Hsla,
    bg: Option<Hsla>,
}

fn hash_hsla(h: &Hsla, state: &mut impl Hasher) {
    h.h.to_bits().hash(state);
    h.s.to_bits().hash(state);
    h.l.to_bits().hash(state);
    h.a.to_bits().hash(state);
}

impl Hash for RunStyle {
    fn hash<H: Hasher>(&self, state: &mut H) {
        (self.mono, self.bold, self.italic, self.strike, self.underline, self.wavy).hash(state);
        hash_hsla(&self.color, state);
        if let Some(bg) = &self.bg {
            hash_hsla(bg, state);
        }
    }
}

#[derive(Default)]
pub struct ShapeCache {
    current: HashMap<u64, Rc<WrappedLine>>,
    previous: HashMap<u64, Rc<WrappedLine>>,
    /// In this pass: texts asked for, and those shaped afresh.
    asked: usize,
    shaped: usize,
}

impl ShapeCache {
    /// Start a layout pass: entries not used during it are dropped at the
    /// next call.
    pub fn begin(&mut self) {
        self.previous = std::mem::take(&mut self.current);
        self.asked = 0;
        self.shaped = 0;
    }

    /// Whether the last pass shaped most of its text afresh (a new width,
    /// another note) rather than reusing the previous pass.
    pub fn mostly_new(&self) -> bool {
        self.shaped * 2 > self.asked
    }

    fn shape(
        &mut self,
        window: &mut Window,
        text: &str,
        runs: &[(usize, RunStyle)],
        font_size: Pixels,
        wrap: Option<Pixels>,
        style: &EditorStyle,
    ) -> Option<Rc<WrappedLine>> {
        if text.is_empty() {
            return None;
        }
        self.asked += 1;
        let mut hasher = std::collections::hash_map::DefaultHasher::new();
        text.hash(&mut hasher);
        runs.hash(&mut hasher);
        f32::from(font_size).to_bits().hash(&mut hasher);
        wrap.map(|w| f32::from(w).round() as i32).hash(&mut hasher);
        let key = hasher.finish();
        if let Some(found) = self.current.get(&key) {
            return Some(found.clone());
        }
        if let Some(found) = self.previous.remove(&key) {
            self.current.insert(key, found.clone());
            return Some(found);
        }
        let text_runs: Vec<TextRun> = runs
            .iter()
            .map(|(len, s)| TextRun {
                len: *len,
                font: style.font(s.mono, s.bold, s.italic),
                color: s.color,
                background_color: s.bg,
                underline: s.underline.then(|| UnderlineStyle { thickness: px(1.), color: Some(s.color.opacity(0.6)), wavy: s.wavy }),
                strikethrough: s.strike.then(|| StrikethroughStyle { thickness: px(1.), color: Some(s.color) }),
            })
            .collect();
        let shaped = window
            .text_system()
            .shape_text(SharedString::from(text.to_string()), font_size, &text_runs, wrap, None)
            .ok()?
            .into_iter()
            .next()?;
        let shaped = Rc::new(shaped);
        self.shaped += 1;
        self.current.insert(key, shaped.clone());
        Some(shaped)
    }
}

// ---------------------------------------------------------------------------
// Line content builder

#[derive(Clone, Copy, PartialEq, Debug)]
enum Layer {
    Bold,
    Italic,
    Strike,
    Code,
    Highlight,
    Link { resolved: bool },
    Tag,
    Mark,
    Faint,
    Accent,
    Math,
    Marked,
    Color(Hsla),
    /// Not struck through even on a done task (its dates and repeat).
    Unstruck,
}

struct Decor {
    hides: Vec<Range<usize>>,
    replaces: Vec<(Range<usize>, String, Vec<Layer>)>,
    spans: Vec<(Range<usize>, Layer)>,
    pills: Vec<(Range<usize>, Hsla)>,
    links: Vec<(Range<usize>, HitAction)>,
}

impl Decor {
    fn new() -> Self {
        Self { hides: Vec::new(), replaces: Vec::new(), spans: Vec::new(), pills: Vec::new(), links: Vec::new() }
    }
}

#[derive(Clone, Copy)]
struct Base {
    size: Pixels,
    line_height: Pixels,
    color: Hsla,
    bold: bool,
    italic: bool,
    mono: bool,
    strike: bool,
}

struct Builder<'a> {
    text: &'a str,
    disp: String,
    segs: Vec<Seg>,
    runs: Vec<(usize, RunStyle)>,
}

impl<'a> Builder<'a> {
    fn new(text: &'a str) -> Self {
        Self { text, disp: String::new(), segs: Vec::new(), runs: Vec::new() }
    }

    fn push_run(&mut self, len: usize, style: RunStyle) {
        if len == 0 {
            return;
        }
        if let Some(last) = self.runs.last_mut()
            && last.1 == style
        {
            last.0 += len;
            return;
        }
        self.runs.push((len, style));
    }

    fn push_seg(&mut self, disp: Range<usize>, buf: Range<usize>, atomic: bool) {
        if let Some(last) = self.segs.last_mut()
            && !atomic
            && !last.atomic
            && last.disp.end == disp.start
            && last.buf.end == buf.start
        {
            last.disp.end = disp.end;
            last.buf.end = buf.end;
            return;
        }
        self.segs.push(Seg { disp, buf, atomic });
    }

    /// Copy buffer text, expanding tabs and control characters.
    fn copy(&mut self, buf: Range<usize>, style: RunStyle) {
        let slice = &self.text[buf.clone()];
        let mut run_start = buf.start;
        for (i, ch) in slice.char_indices() {
            if ch == '\t' || (ch.is_control() && ch != '\n') {
                let at = buf.start + i;
                if at > run_start {
                    self.copy_plain(run_start..at, style);
                }
                let col = self.disp.chars().count();
                let spaces = if ch == '\t' { TAB_WIDTH - col % TAB_WIDTH } else { 1 };
                let d0 = self.disp.len();
                self.disp.push_str(&" ".repeat(spaces));
                self.push_run(spaces, style);
                self.push_seg(d0..self.disp.len(), at..at + ch.len_utf8(), true);
                run_start = at + ch.len_utf8();
            }
        }
        if run_start < buf.end {
            self.copy_plain(run_start..buf.end, style);
        }
    }

    fn copy_plain(&mut self, buf: Range<usize>, style: RunStyle) {
        let d0 = self.disp.len();
        self.disp.push_str(&self.text[buf.clone()]);
        self.push_run(buf.len(), style);
        self.push_seg(d0..self.disp.len(), buf, false);
    }

    fn replace(&mut self, buf: Range<usize>, s: &str, style: RunStyle) {
        let d0 = self.disp.len();
        self.disp.push_str(s);
        self.push_run(s.len(), style);
        self.push_seg(d0..self.disp.len(), buf, true);
    }

    fn finish(self, empty_at: usize) -> (String, Vec<(usize, RunStyle)>, DisplayMap) {
        (self.disp, self.runs, DisplayMap { segs: self.segs, empty_at })
    }
}

fn run_style(base: &Base, layers: &[Layer], st: &EditorStyle) -> RunStyle {
    let mut s = RunStyle {
        mono: base.mono,
        bold: base.bold,
        italic: base.italic,
        strike: base.strike,
        underline: false,
        wavy: false,
        color: base.color,
        bg: None,
    };
    let mut color_rank = 0;
    let mut set_color = |s: &mut RunStyle, rank: i32, c: Hsla| {
        if rank >= color_rank {
            color_rank = rank;
            s.color = c;
        }
    };
    for layer in layers {
        match layer {
            Layer::Bold => s.bold = true,
            Layer::Italic => s.italic = true,
            Layer::Strike => s.strike = true,
            Layer::Code => {
                s.mono = true;
                set_color(&mut s, 1, st.code_text);
            }
            Layer::Highlight => s.bg = Some(st.highlight_bg),
            Layer::Link { resolved } => set_color(&mut s, 2, if *resolved { st.link } else { st.unresolved }),
            Layer::Tag | Layer::Accent => set_color(&mut s, 2, st.accent),
            Layer::Faint => set_color(&mut s, 3, st.faint),
            Layer::Mark => set_color(&mut s, 4, st.muted),
            Layer::Math => s.italic = true,
            Layer::Marked => {
                s.underline = true;
            }
            Layer::Color(c) => set_color(&mut s, 1, *c),
            Layer::Unstruck => s.strike = false,
        }
    }
    s
}

fn superscript(label: &str) -> String {
    let map = |c: char| match c {
        '0' => Some('⁰'),
        '1' => Some('¹'),
        '2' => Some('²'),
        '3' => Some('³'),
        '4' => Some('⁴'),
        '5' => Some('⁵'),
        '6' => Some('⁶'),
        '7' => Some('⁷'),
        '8' => Some('⁸'),
        '9' => Some('⁹'),
        _ => None,
    };
    let mapped: Option<String> = label.chars().map(map).collect();
    mapped.unwrap_or_else(|| format!("[{label}]"))
}

fn touches(sel: &Range<usize>, r: &Range<usize>) -> bool {
    sel.start <= r.end && sel.end >= r.start
}

/// Strict reveal for line prefixes: an end of the selection must be inside
/// the prefix (not just after it). Selecting across list items keeps their
/// bullets rendered.
fn in_prefix(sel: &Range<usize>, prefix: &Range<usize>) -> bool {
    let inside = |p: usize| prefix.start <= p && p < prefix.end;
    inside(sel.start) || inside(sel.end)
}

// ---------------------------------------------------------------------------
// Layout pass

struct Pass<'a, 'w> {
    input: &'a LayoutInput<'a>,
    window: &'w mut Window,
    cx: &'w mut App,
    cache: &'w mut ShapeCache,
    block_revealed: Vec<bool>,
    /// (line index, bounds relative to the line, action)
    hits: Vec<(usize, Hit)>,
    pending_images: bool,
    tables: Vec<(usize, Vec<Pixels>, Vec<Pixels>)>,
    code_tokens: HashMap<usize, Vec<(Range<usize>, safire_markdown::TokenKind)>>,
    /// Lines hidden inside a folded callout (outer or nested).
    folded_away: Vec<bool>,
}

pub fn layout_document(input: &LayoutInput, window: &mut Window, cx: &mut App, cache: &mut ShapeCache) -> DocLayout {
    cache.begin();
    let doc = input.doc;
    let block_revealed: Vec<bool> = doc
        .blocks
        .iter()
        .map(|b| input.source || touches(&input.selection, &b.range))
        .collect();
    // Each folded callout hides its body, unless the caret is inside it.
    let mut folded_away = vec![false; doc.lines.len()];
    if !input.source {
        for (bi, block) in doc.blocks.iter().enumerate() {
            if let BlockKind::Callout { fold, .. } = &block.kind
                && !block_revealed[bi]
                && callout_folded(*fold, &doc.lines[block.lines.start], input.folded)
            {
                for hidden in &mut folded_away[block.lines.start + 1..block.lines.end] {
                    *hidden = true;
                }
            }
        }
    }
    let mut pass = Pass {
        input,
        window,
        cx,
        cache,
        block_revealed,
        hits: Vec::new(),
        pending_images: false,
        tables: Vec::new(),
        code_tokens: HashMap::new(),
        folded_away,
    };

    let mut lines: Vec<LineLayout> = Vec::with_capacity(doc.lines.len());
    let mut ix = 0;
    while ix < doc.lines.len() {
        let line = &doc.lines[ix];
        // Tables are laid out as a unit so columns line up.
        if !input.source
            && let Some(b) = line.block
            && matches!(doc.blocks[b].kind, BlockKind::Table { .. })
            && doc.blocks[b].lines.start == ix
        {
            let mut rows = pass.layout_table(b);
            lines.append(&mut rows);
            ix = doc.blocks[b].lines.end;
            continue;
        }
        let layout = pass.layout_line(ix);
        lines.push(layout);
        ix += 1;
    }

    // Blocks (tables, callouts, code, quotes, math) keep half a line of air
    // from text written right against them, as paragraphs do.
    let boxed = |ix: usize| {
        doc.lines.get(ix).and_then(|l| l.block).filter(|b| {
            matches!(
                doc.blocks[*b].kind,
                BlockKind::Table { .. } | BlockKind::Callout { .. } | BlockKind::Code { .. } | BlockKind::Quote | BlockKind::Math { .. }
            )
        })
    };
    let gap = if input.source { px(0.) } else { (input.style.line_height * 0.5).round() };
    // Space above each heading: what the level asks for, less the blank
    // lines already in front of it; nothing before the note's first text.
    let heading_above: Vec<Pixels> = (0..lines.len())
        .map(|ix| {
            if input.source {
                return px(0.);
            }
            let Some(level) = pass.heading_level(ix) else { return px(0.) };
            let mut blank = px(0.);
            let mut prev = ix;
            while prev > 0 && matches!(doc.lines[prev - 1].kind, LineKind::Blank) {
                prev -= 1;
                blank += lines[prev].height;
            }
            if prev == 0 || matches!(doc.lines[prev - 1].kind, LineKind::FrontmatterFence) {
                return px(0.);
            }
            let under_heading = pass.heading_level(prev - 1).is_some();
            (input.style.heading_space(level, under_heading).0 - blank).max(px(0.))
        })
        .collect();
    let mut y = px(0.);
    for (ix, line) in lines.iter_mut().enumerate() {
        y += heading_above[ix];
        if ix > 0 && gap > px(0.) && line.height > px(0.) {
            let (prev, this) = (&doc.lines[ix - 1].kind, &doc.lines[ix].kind);
            // A heading after a block has its own space above.
            let leaves_block = boxed(ix - 1).is_some()
                && boxed(ix) != boxed(ix - 1)
                && !matches!(this, LineKind::Blank | LineKind::Heading { .. });
            let enters_block = boxed(ix).is_some()
                && boxed(ix) != boxed(ix - 1)
                && !matches!(prev, LineKind::Blank | LineKind::Heading { .. } | LineKind::FrontmatterFence);
            if leaves_block || enters_block {
                y += gap;
            } else if boxed(ix).is_none() && boxed(ix - 1).is_none() {
                // A list and the paragraph next to it are separate blocks too.
                let para = |l: &safire_markdown::Line| {
                    matches!(l.kind, LineKind::Paragraph) && l.indent_level == 0 && l.quote.is_none()
                };
                let (p, t) = (&doc.lines[ix - 1], &doc.lines[ix]);
                let list_edge = (matches!(prev, LineKind::ListItem) && para(t) && pass.heading_level(ix).is_none())
                    || (para(p) && matches!(this, LineKind::ListItem) && pass.heading_level(ix - 1).is_none());
                if list_edge {
                    y += (input.style.line_height * 0.3).round();
                }
            }
        }
        line.y = y;
        y += line.height;
    }
    let hits = std::mem::take(&mut pass.hits)
        .into_iter()
        .map(|(line_ix, mut hit)| {
            hit.bounds.origin.y += lines.get(line_ix).map(|l| l.y).unwrap_or(px(0.));
            hit
        })
        .collect();
    let blocks = pass.block_decorations(&lines);
    DocLayout { lines, height: y, blocks, hits, pending_images: pass.pending_images, source: input.source }
}

impl<'a, 'w> Pass<'a, 'w> {
    fn st(&self) -> &'a EditorStyle {
        self.input.style
    }

    fn base(&self, scale: f32) -> Base {
        let st = self.st();
        Base {
            size: st.font_size * scale,
            line_height: (st.line_height * scale).round(),
            color: st.text,
            bold: false,
            italic: false,
            mono: false,
            strike: false,
        }
    }

    fn mono_base(&self) -> Base {
        let st = self.st();
        Base {
            size: st.mono_size(),
            line_height: st.mono_line_height(),
            color: st.code_text,
            bold: false,
            italic: false,
            mono: true,
            strike: false,
        }
    }

    fn sel(&self) -> &Range<usize> {
        &self.input.selection
    }

    fn text(&self) -> &'a str {
        self.input.text
    }

    fn block_kind(&self, line: &Line) -> Option<&'a BlockKind> {
        line.block.map(|b| &self.input.doc.blocks[b].kind)
    }

    /// Obsidian Tasks fields (`⏳ 2026-11-21`, `🔁 every month`, `⏫`, …)
    /// shown the quiet way, as the planner shows them: `21 Nov`,
    /// `Due 20 Nov` (red when overdue), `↻ every month`, `!!!`. Created
    /// dates and ids are hidden. A field shows as written while the caret
    /// touches it.
    fn task_fields_decor(&self, line: &Line, decor: &mut Decor) {
        let raw = &self.text()[line.range.clone()];
        let reading = self.input.reading;
        self.task_fields_in(raw, line.range.start, decor, |r| !reading && touches(self.sel(), r));
    }

    /// [`Self::task_fields_decor`] for a task line `raw` that starts at
    /// `at` in the text being built. Fields for which `as_written` holds
    /// are left as they are.
    fn task_fields_in(&self, raw: &str, at: usize, decor: &mut Decor, as_written: impl Fn(&Range<usize>) -> bool) {
        use safire_markdown::tasks::{Field, Priority};
        let Some(task) = safire_markdown::tasks::parse_task(raw) else { return };
        let st = self.st();
        let today = crate::tasks::today();
        let open = task.is_open();
        let day = |s: &str| {
            chrono::NaiveDate::parse_from_str(s, "%Y-%m-%d").ok().map(|d| {
                use chrono::Datelike as _;
                if d.year() == today.year() { d.format("%-d %b").to_string() } else { d.format("%-d %b %Y").to_string() }
            })
        };
        let mut shown_count = 0;
        for f in &task.fields {
            let range = at + f.range.start..at + f.range.end;
            if as_written(&range) {
                shown_count += 1;
                continue;
            }
            let value = &raw[f.value.clone()];
            let shown: Option<(String, Layer)> = match f.field {
                Field::Scheduled => day(value).map(|d| (d, Layer::Faint)),
                Field::Due => day(value).map(|d| {
                    let late = open && task.due.is_some_and(|due| due < today);
                    (format!("Due {d}"), if late { Layer::Color(st.danger()) } else { Layer::Faint })
                }),
                Field::Start => day(value).map(|d| (format!("From {d}"), Layer::Faint)),
                Field::Done => day(value).map(|d| (format!("Done {d}"), Layer::Faint)),
                Field::Cancelled => day(value).map(|d| (format!("Cancelled {d}"), Layer::Faint)),
                Field::Recurrence => Some((format!("↻ {}", value.trim()), Layer::Faint)),
                Field::Priority => {
                    let marks = match task.priority {
                        Priority::Highest | Priority::High => "!!!",
                        Priority::Medium => "!!",
                        _ => "!",
                    };
                    Some((marks.to_string(), Layer::Color(st.priority())))
                }
                Field::Created | Field::Id | Field::DependsOn | Field::OnCompletion => {
                    // Hidden, with the space in front.
                    let start = raw[..f.range.start].trim_end().len().max(task.description.end);
                    decor.hides.push(at + start..range.end);
                    continue;
                }
            };
            match shown {
                Some((text, layer)) => {
                    // Fields read as one quiet run: "↻ every month · 21 Nov".
                    // The space in front is part of the replacement, so a
                    // done task's line-through stops at its description.
                    let start = raw[..f.range.start].trim_end().len().max(task.description.end);
                    let lead = if start == f.range.start { "" } else { " " };
                    let text = if shown_count > 0 { format!("{lead}· {text}") } else { format!("{lead}{text}") };
                    shown_count += 1;
                    decor.replaces.push((at + start..range.end, text, vec![layer, Layer::Unstruck]));
                }
                None => shown_count += 1, // An invalid date: left as written.
            }
        }
    }

    /// Heading level of line `ix` as laid out (ATX or setext), if any.
    fn heading_level(&self, ix: usize) -> Option<u8> {
        match &self.input.doc.lines.get(ix)?.kind {
            LineKind::Heading { level, .. } => Some(*level),
            LineKind::Paragraph if self.input.doc.lines[ix].quote.is_none() && self.input.doc.lines[ix].indent_level == 0 => self.setext_level(ix),
            _ => None,
        }
    }

    fn revealed(&self, line: &Line) -> bool {
        line.block.map(|b| self.block_revealed[b]).unwrap_or(self.input.source)
    }

    /// Inline decorations for the inline elements inside `within`.
    fn inline_decor(&self, line: &Line, within: &Range<usize>, decor: &mut Decor) {
        let st = self.st();
        let source = self.input.source;
        for inline in &line.inlines {
            if inline.range.start < within.start || inline.range.end > within.end {
                continue;
            }
            let revealed = source || touches(self.sel(), &inline.range);
            self.decorate_inline(self.text(), inline, revealed, decor, st);
        }
        if let Some(marked) = &self.input.marked {
            let a = marked.start.max(within.start);
            let b = marked.end.min(within.end);
            if a < b {
                decor.spans.push((a..b, Layer::Marked));
            }
        }
    }

    /// Decorations for one inline element of `text` (the note's, or a
    /// Dataview cell's).
    fn decorate_inline(&self, text: &str, inline: &Inline, revealed: bool, decor: &mut Decor, st: &EditorStyle) {
        let marks = |decor: &mut Decor| {
            for m in &inline.marks {
                if revealed {
                    decor.spans.push((m.clone(), Layer::Mark));
                } else {
                    decor.hides.push(m.clone());
                }
            }
        };
        let content = inline.content.clone();
        match &inline.kind {
            InlineKind::Strong => {
                decor.spans.push((content, Layer::Bold));
                marks(decor);
            }
            InlineKind::Emphasis => {
                decor.spans.push((content, Layer::Italic));
                marks(decor);
            }
            InlineKind::Strike => {
                decor.spans.push((content, Layer::Strike));
                marks(decor);
            }
            InlineKind::Highlight => {
                decor.spans.push((content, Layer::Highlight));
                marks(decor);
            }
            InlineKind::Code => {
                decor.spans.push((inline.range.clone(), Layer::Code));
                decor.pills.push((inline.range.clone(), st.code_bg));
                marks(decor);
            }
            InlineKind::Math => {
                if revealed {
                    decor.spans.push((content, Layer::Code));
                    marks(decor);
                } else {
                    let tex = &text[content];
                    decor.replaces.push((inline.range.clone(), safire_markdown::render_tex(tex), vec![Layer::Math]));
                }
            }
            InlineKind::Comment if self.input.reading => {
                // Drop one of the spaces around the comment so no gap is left.
                let bytes = text.as_bytes();
                let start = inline.range.start;
                let space_before = start > 0 && bytes.get(start - 1) == Some(&b' ');
                let space_after = bytes.get(inline.range.end) == Some(&b' ');
                let start = if space_before && space_after { start - 1 } else { start };
                decor.hides.push(start..inline.range.end);
            }
            InlineKind::Comment => {
                decor.spans.push((inline.range.clone(), Layer::Faint));
            }
            InlineKind::BlockId if self.input.reading || !revealed => {
                // Block ids (`^k3x9qa`, also the ones the Reminders sync adds)
                // show only when the caret touches them. Also hide the space
                // in front of the id.
                let start = inline.range.start.saturating_sub(1);
                let start = if text.as_bytes().get(start) == Some(&b' ') { start } else { inline.range.start };
                decor.hides.push(start..inline.range.end);
            }
            InlineKind::WikiLink { target, embed, .. } => {
                let resolved = target.is_empty() || self.input.resolver.note_exists(target);
                decor.spans.push((content.clone(), Layer::Link { resolved }));
                marks(decor);
                if !revealed {
                    let _ = embed;
                    decor.links.push((content, HitAction::OpenNote(target.clone())));
                }
            }
            InlineKind::Link { url } | InlineKind::Image { url } => {
                let internal = !url.contains("://") && !url.starts_with("mailto:");
                let resolved = !internal || self.input.resolver.note_exists(url.trim_end_matches(".md"));
                decor.spans.push((content.clone(), Layer::Link { resolved }));
                marks(decor);
                if !revealed {
                    let action = if internal {
                        HitAction::OpenNote(url.trim_end_matches(".md").replace("%20", " "))
                    } else {
                        HitAction::OpenUrl(url.clone())
                    };
                    decor.links.push((content, action));
                }
            }
            InlineKind::Autolink { url } | InlineKind::Url { url } => {
                decor.spans.push((content.clone(), Layer::Link { resolved: true }));
                marks(decor);
                if !revealed {
                    let url = if url.contains('@') && !url.contains("://") { format!("mailto:{url}") } else { url.clone() };
                    decor.links.push((content, HitAction::OpenUrl(url)));
                }
            }
            InlineKind::Tag => {
                decor.spans.push((inline.range.clone(), Layer::Tag));
                decor.pills.push((inline.range.clone(), st.accent_soft));
            }
            InlineKind::FootnoteRef => {
                if revealed {
                    decor.spans.push((content, Layer::Accent));
                    marks(decor);
                } else {
                    let label = &text[content];
                    decor.replaces.push((inline.range.clone(), superscript(label), vec![Layer::Accent]));
                }
            }
            InlineKind::InlineFootnote => {
                decor.spans.push((content, Layer::Faint));
                marks(decor);
            }
            InlineKind::Escape => {
                marks(decor);
            }
            InlineKind::BlockId | InlineKind::Html => {
                decor.spans.push((inline.range.clone(), Layer::Faint));
            }
        }
    }

    /// Build display text for `range` with decorations applied.
    fn build(&self, range: Range<usize>, decor: &Decor, base: &Base, extra: &[Layer]) -> (String, Vec<(usize, RunStyle)>, DisplayMap) {
        self.build_in(self.text(), range, decor, base, extra)
    }

    /// [`Self::build`] over any text.
    fn build_in(&self, text: &str, range: Range<usize>, decor: &Decor, base: &Base, extra: &[Layer]) -> (String, Vec<(usize, RunStyle)>, DisplayMap) {
        let st = self.st();
        let mut b = Builder::new(text);
        let mut points: Vec<usize> = vec![range.start, range.end];
        let clip = |r: &Range<usize>, points: &mut Vec<usize>| {
            for p in [r.start, r.end] {
                if p > range.start && p < range.end {
                    points.push(p);
                }
            }
        };
        for r in &decor.hides {
            clip(r, &mut points);
        }
        for (r, _, _) in &decor.replaces {
            clip(r, &mut points);
        }
        for (r, _) in &decor.spans {
            clip(r, &mut points);
        }
        points.sort_unstable();
        points.dedup();
        let mut emitted = vec![false; decor.replaces.len()];
        for w in points.windows(2) {
            let (a, c) = (w[0], w[1]);
            if a >= c {
                continue;
            }
            if let Some((ix, (r, s, layers))) =
                decor.replaces.iter().enumerate().find(|(_, (r, _, _))| r.start <= a && c <= r.end)
            {
                if !emitted[ix] {
                    emitted[ix] = true;
                    let mut all: Vec<Layer> = extra.to_vec();
                    all.extend(layers.iter().copied());
                    b.replace(r.clone(), s, run_style(base, &all, st));
                }
                continue;
            }
            if decor.hides.iter().any(|h| h.start <= a && c <= h.end) {
                continue;
            }
            let mut layers: Vec<Layer> = extra.to_vec();
            for (r, layer) in &decor.spans {
                if r.start <= a && c <= r.end {
                    layers.push(*layer);
                }
            }
            b.copy(a..c, run_style(base, &layers, st));
        }
        // Virtual text (empty buffer range) at the end of the range.
        for (r, s, layers) in &decor.replaces {
            if r.is_empty() && r.start == range.end {
                let mut all: Vec<Layer> = extra.to_vec();
                all.extend(layers.iter().copied());
                b.replace(r.clone(), s, run_style(base, &all, st));
            }
        }
        b.finish(range.end)
    }

    fn text_box(
        &mut self,
        range: Range<usize>,
        decor: &Decor,
        base: &Base,
        extra: &[Layer],
        origin: Point<Pixels>,
        wrap: Option<Pixels>,
    ) -> TextBox {
        let (disp, runs, map) = self.build(range.clone(), decor, base, extra);
        let shaped = self.cache.shape(self.window, &disp, &runs, base.size, wrap, self.input.style);
        let mut tb = TextBox {
            origin,
            line_height: base.line_height,
            shaped,
            map,
            pills: Vec::new(),
            buf: range,
            editable: true,
        };
        for (r, color) in &decor.pills {
            let a = tb.map.to_display(r.start);
            let b = tb.map.to_display(r.end);
            if a < b {
                tb.pills.push((a..b, *color));
            }
        }
        tb
    }

    fn plain_box(&mut self, s: &str, base: &Base, layers: &[Layer], origin: Point<Pixels>) -> Rc<WrappedLine> {
        let _ = origin;
        let st = self.input.style;
        let style = run_style(base, layers, st);
        self.cache
            .shape(self.window, s, &[(s.len(), style)], base.size, None, st)
            .unwrap_or_default()
    }

    fn record_links(&mut self, line_ix: usize, tb: &TextBox, decor: &Decor) {
        for (r, action) in &decor.links {
            let a = tb.map.to_display(r.start);
            let b = tb.map.to_display(r.end);
            for rect in tb.range_rects(a..b) {
                self.hits.push((line_ix, Hit { bounds: rect, action: action.clone(), highlight: false }));
            }
        }
    }

    // -----------------------------------------------------------------------

    fn layout_line(&mut self, ix: usize) -> LineLayout {
        let doc = self.input.doc;
        let line = &doc.lines[ix];
        let width = self.input.width;
        let st = self.st();
        let source = self.input.source;
        let mut out = LineLayout {
            buf: line.range.clone(),
            y: px(0.),
            height: px(0.),
            text: None,
            cells: Vec::new(),
            deco: Vec::new(),
            image: None,
            table_row: false,
        };
        let block_kind = self.block_kind(line);
        let block_revealed = self.revealed(line);

        if self.folded_away[ix] {
            return out;
        }

        // A Dataview block shows its output on its first line (unless the
        // caret is in it).
        if !source
            && !block_revealed
            && line.quote.is_none()
            && let Some(BlockKind::Code { lang, .. }) = block_kind
            && let Some(dv) = crate::dataview::Lang::of(lang)
            && let Some(b) = line.block
        {
            if ix == doc.blocks[b].lines.start {
                return self.layout_dataview(ix, b, dv, out);
            }
            return out;
        }

        // Horizontal geometry shared by quotes / callouts.
        let mut x = px(0.);
        let mut decor = Decor::new();
        let in_callout = matches!(block_kind, Some(BlockKind::Callout { .. }));
        if let Some(q) = &line.quote {
            if source {
                decor.spans.push((q.range.clone(), Layer::Mark));
            } else if in_callout {
                x += px(CALLOUT_PAD_X + 18. * q.depth.saturating_sub(1) as f32);
                if block_revealed {
                    decor.spans.push((q.range.clone(), Layer::Mark));
                } else {
                    decor.hides.push(q.range.clone());
                }
            } else {
                let line_revealed = touches(self.sel(), &line.range);
                for d in 0..q.depth {
                    out.deco.push(Deco::Quad {
                        bounds: Bounds::new(point(px(QUOTE_INDENT * d as f32 + 1.), px(0.)), size(px(3.), px(-1.))),
                        color: st.muted,
                        radius: px(0.),
                        border: None,
                    });
                }
                x += px(QUOTE_INDENT * q.depth as f32 + 4.);
                if line_revealed {
                    decor.spans.push((q.range.clone(), Layer::Mark));
                } else {
                    decor.hides.push(q.range.clone());
                }
            }
        }

        let mut base = self.base(1.0);
        let mut pad_top = px(0.);
        let mut pad_bottom = px(0.);
        let mut extra: Vec<Layer> = Vec::new();
        let mut range = line.range.clone();

        match &line.kind {
            LineKind::Heading { level, marker, closing } => {
                base.bold = true;
                if !source {
                    (base.size, base.line_height) = st.heading(*level);
                    pad_bottom = st.heading_space(*level, false).1;
                    if *level >= 6 {
                        base.color = st.faint;
                    }
                }
                let line_revealed = source || touches(self.sel(), &line.range);
                for r in std::iter::once(marker).chain(closing.iter()) {
                    if line_revealed {
                        decor.spans.push((r.clone(), Layer::Mark));
                    } else {
                        decor.hides.push(r.clone());
                    }
                }
                self.inline_decor(line, &line.content, &mut decor);
            }
            LineKind::ListItem => {
                let list = line.list.as_ref().unwrap();
                let level_x = px(INDENT * list.level as f32);
                let revealed = source || in_prefix(self.sel(), &list.prefix);
                let checked = list.task.as_ref().is_some_and(|t| t.is_checked());
                if source {
                    decor.spans.push((list.marker.clone(), Layer::Mark));
                    if let Some(t) = &list.task {
                        decor.spans.push((t.range.clone(), Layer::Mark));
                    }
                } else if revealed {
                    decor.hides.push(list.indent.clone());
                    decor.spans.push((list.marker.start..list.prefix.end, Layer::Mark));
                    x += level_x + px(4.);
                } else {
                    decor.hides.push(list.prefix.clone());
                    let gx = x + level_x;
                    x += level_x + px(INDENT);
                    let lh = base.line_height;
                    if let Some(task) = &list.task {
                        let s = px(14.);
                        let bx = gx + (px(INDENT) - s) / 2. - px(2.);
                        let by = (lh - s) / 2.;
                        let bounds = Bounds::new(point(bx, by), size(s, s));
                        if checked {
                            out.deco.push(Deco::Quad { bounds, color: st.accent, radius: px(4.), border: None });
                            let mut b = self.base(0.8);
                            b.bold = true;
                            b.color = gpui::white();
                            let shaped = self.plain_box("✓", &b, &[], point(px(0.), px(0.)));
                            let w = shaped.width();
                            out.deco.push(Deco::Text {
                                origin: point(bx + (s - w) / 2., by + (s - b.line_height) / 2.),
                                line_height: b.line_height,
                                shaped,
                            });
                        } else {
                            out.deco.push(Deco::Quad {
                                bounds,
                                color: gpui::transparent_black(),
                                radius: px(4.),
                                border: Some((px(1.), st.muted)),
                            });
                        }
                        self.hits.push((ix, Hit { bounds: bounds.dilate(px(3.)), action: HitAction::ToggleTask(task.range.start), highlight: false }));
                    } else if list.ordered.is_some() {
                        let label = &self.text()[list.marker.clone()];
                        let mut b = base;
                        b.color = st.faint;
                        let shaped = self.plain_box(label, &b, &[], point(px(0.), px(0.)));
                        let w = shaped.width();
                        out.deco.push(Deco::Text {
                            origin: point(gx + px(INDENT) - w - px(7.), px(0.)),
                            line_height: lh,
                            shaped,
                        });
                    } else {
                        let r = px(2.8);
                        let c = point(gx + px(INDENT) / 2. - px(2.), lh / 2.);
                        out.deco.push(Deco::Quad {
                            bounds: Bounds::new(point(c.x - r, c.y - r), size(r * 2., r * 2.)),
                            color: st.faint,
                            radius: r,
                            border: None,
                        });
                    }
                    // Indentation guides for nested items.
                    for l in 0..list.level {
                        out.deco.push(Deco::Quad {
                            bounds: Bounds::new(point(px(INDENT * l as f32 + INDENT / 2. - 2.5), px(0.)), size(px(1.), px(-1.))),
                            color: st.border,
                            radius: px(0.),
                            border: None,
                        });
                    }
                }
                if checked && !source {
                    base.color = st.faint;
                    base.strike = true;
                }
                self.inline_decor(line, &line.content, &mut decor);
                if !source && list.task.is_some() {
                    self.task_fields_decor(line, &mut decor);
                }
            }
            LineKind::Paragraph if !source && line.quote.is_none() && line.indent_level == 0 && self.setext_level(ix).is_some() => {
                // Setext heading: text underlined by `===` or `---`.
                let level = self.setext_level(ix).unwrap_or(2);
                base.bold = true;
                (base.size, base.line_height) = st.heading(level);
                pad_bottom = st.heading_space(level, false).1;
                if level >= 6 {
                    base.color = st.faint;
                }
                self.inline_decor(line, &line.content, &mut decor);
            }
            LineKind::Paragraph | LineKind::Hr if !source && self.is_setext_underline(ix) => {
                let heading = &doc.lines[ix - 1];
                if !touches(self.sel(), &line.range) && !touches(self.sel(), &heading.range) {
                    return out;
                }
                decor.spans.push((line.range.clone(), Layer::Mark));
            }
            LineKind::Paragraph | LineKind::Blank => {
                if !source && line.indent_level > 0 {
                    let indent_end = line.content.start;
                    decor.hides.push(line.range.start.max(line.quote.as_ref().map(|q| q.range.end).unwrap_or(0))..indent_end);
                    x += px(INDENT * line.indent_level as f32);
                }
                self.inline_decor(line, &line.content, &mut decor);
            }
            LineKind::Hr => {
                let revealed = source || touches(self.sel(), &line.range);
                if !revealed {
                    let lh = base.line_height;
                    out.deco.push(Deco::Quad {
                        bounds: Bounds::new(point(x, (lh / 2.).round()), size(width - x, px(1.))),
                        color: st.border.opacity(1.6),
                        radius: px(0.),
                        border: None,
                    });
                    out.height = lh;
                    // Invisible caret target: landing here reveals the `---`.
                    out.text = Some(TextBox {
                        origin: point(x, px(0.)),
                        line_height: lh,
                        shaped: None,
                        map: DisplayMap { segs: Vec::new(), empty_at: line.range.end },
                        pills: Vec::new(),
                        buf: line.range.clone(),
                        editable: true,
                    });
                    return out;
                }
                decor.spans.push((line.range.clone(), Layer::Mark));
            }
            LineKind::CalloutHeader { callout, fold, marker, title } => {
                let color = st.callout_color(callout);
                if source || block_revealed {
                    decor.spans.push((marker.clone(), Layer::Mark));
                    self.inline_decor(line, title, &mut decor);
                    if !source {
                        pad_top = px(CALLOUT_PAD_Y);
                    }
                } else {
                    pad_top = px(CALLOUT_PAD_Y);
                    decor.hides.push(marker.clone());
                    let icon_base = Base { color, bold: true, ..base };
                    let icon = self.plain_box(EditorStyle::callout_icon(callout), &icon_base, &[], point(px(0.), px(0.)));
                    let iw = icon.width();
                    out.deco.push(Deco::Text {
                        origin: point(x + (px(18.) - iw) / 2., pad_top),
                        line_height: base.line_height,
                        shaped: icon,
                    });
                    x += px(26.);
                    base.color = color;
                    base.bold = true;
                    self.inline_decor(line, title, &mut decor);
                    if fold.is_some() {
                        let folded = callout_folded(*fold, line, self.input.folded);
                        if folded {
                            // The header is all that shows: close the box under it.
                            pad_bottom = px(CALLOUT_PAD_Y);
                        }
                        // Same icon at the same spot in both states, centred on the title.
                        let s = (st.font_size * 0.95).round();
                        let icon_x = width - px(CALLOUT_PAD_X) - s;
                        let icon_y = pad_top + ((base.line_height - s) / 2.).round();
                        out.deco.push(Deco::Icon {
                            bounds: Bounds::new(point(icon_x, icon_y), size(s, s)),
                            path: if folded { "icons/chevron-right.svg".into() } else { "icons/chevron-down.svg".into() },
                            color: color.opacity(0.85),
                        });
                        let bounds = Bounds::new(point(icon_x - px(8.), pad_top), size(s + px(16.), base.line_height));
                        self.hits.push((ix, Hit { bounds, action: HitAction::ToggleCallout(line.range.start), highlight: false }));
                    }
                }
                if title.is_empty() && !source && !block_revealed {
                    // Default title: the capitalised callout type.
                    let mut t = callout.clone();
                    if let Some(first) = t.get_mut(0..1) {
                        first.make_ascii_uppercase();
                    }
                    decor.replaces.push((line.range.end..line.range.end, t, vec![]));
                }
            }
            LineKind::CodeFence { lang, open } => {
                base = self.mono_base();
                if !source && !block_revealed && line.quote.is_none() {
                    out.height = px(CODE_PAD_Y);
                    if *open && !lang.is_empty() {
                        // Language label in the top-right corner of the block.
                        let mut b = self.base(0.75);
                        b.color = st.muted;
                        let shaped = self.plain_box(lang, &b, &[], point(px(0.), px(0.)));
                        let w = shaped.width();
                        out.deco.push(Deco::Text {
                            origin: point(width - w - px(12.), px(6.)),
                            line_height: b.line_height,
                            shaped,
                        });
                    }
                    return out;
                }
                decor.spans.push((line.range.clone(), Layer::Mark));
                x += px(CODE_PAD_X);
            }
            LineKind::Code => {
                base = self.mono_base();
                x += px(CODE_PAD_X);
                self.code_decor(ix, &mut decor);
            }
            LineKind::MathFence | LineKind::Math { .. } => {
                if !source && !block_revealed {
                    let block = line.block.map(|b| &doc.blocks[b]);
                    let first_tex_line = block.map(|b| {
                        (b.lines.start..b.lines.end)
                            .find(|i| matches!(doc.lines[*i].kind, LineKind::Math { .. }))
                            .unwrap_or(b.lines.start)
                    });
                    if first_tex_line != Some(ix) {
                        return out;
                    }
                    let tex = match block.map(|b| &b.kind) {
                        Some(BlockKind::Math { tex }) => tex.clone(),
                        _ => String::new(),
                    };
                    let rendered = safire_markdown::render_tex(&tex);
                    let mut b = self.base(1.15);
                    b.italic = true;
                    let shaped = self.plain_box(&rendered, &b, &[], point(px(0.), px(0.)));
                    let w = shaped.width().min(width);
                    let tb = TextBox {
                        origin: point(((width - w) / 2.).max(px(0.)), px(8.)),
                        line_height: b.line_height,
                        shaped: Some(shaped),
                        map: DisplayMap { segs: Vec::new(), empty_at: line.range.start },
                        pills: Vec::new(),
                        buf: line.range.clone(),
                        // Arrow keys and clicks land here and reveal the TeX.
                        editable: true,
                    };
                    out.height = tb.height() + px(16.);
                    out.cells.push(tb);
                    return out;
                }
                base = self.mono_base();
                decor.spans.push((line.range.clone(), Layer::Faint));
            }
            LineKind::CommentFence | LineKind::Comment => {
                if self.input.reading {
                    return out;
                }
                base.color = st.faint;
            }
            LineKind::FrontmatterFence => {
                if !source && !block_revealed {
                    out.height = if ix == 0 { px(4.) } else { px(18.) };
                    if ix != 0 {
                        out.deco.push(Deco::Quad {
                            bounds: Bounds::new(point(px(0.), px(9.)), size(width, px(1.))),
                            color: st.border,
                            radius: px(0.),
                            border: None,
                        });
                    }
                    return out;
                }
                base = self.mono_base();
                decor.spans.push((line.range.clone(), Layer::Mark));
            }
            LineKind::Frontmatter { key, value, item } => {
                if !source && !block_revealed {
                    return self.layout_property(ix, key.clone(), value.clone(), item.clone(), out);
                }
                base = self.mono_base();
                if let Some(k) = key {
                    decor.spans.push((k.clone(), Layer::Accent));
                }
            }
            LineKind::TableRow { .. } | LineKind::TableDelimiter => {
                // Only reached in source mode; Live mode lays tables out per block.
                self.inline_decor(line, &line.content, &mut decor);
                for pipe in table_pipes(&line.kind) {
                    decor.spans.push((pipe, Layer::Mark));
                }
                if matches!(line.kind, LineKind::TableDelimiter) {
                    decor.spans.push((line.range.clone(), Layer::Mark));
                }
            }
            LineKind::Embed { target, width: want_w, height: want_h, .. } => {
                let revealed = source || touches(self.sel(), &line.range);
                let image = if source { None } else { self.embed_image(target) };
                if let Some(path) = image {
                    let img = self.load_image(&path);
                    let avail = width - x;
                    let (iw, ih) = match &img {
                        Some(img) => {
                            let s = img.size(0);
                            let scale = 1.0 / self.window.scale_factor().max(1.0);
                            (px(s.width.0 as f32 * scale), px(s.height.0 as f32 * scale))
                        }
                        None => (avail, px(120.)),
                    };
                    let mut w = want_w.map(|w| px(w as f32)).unwrap_or(iw).min(avail);
                    let mut h = if iw > px(0.) { ih * (w / iw) } else { ih };
                    if let Some(hh) = want_h
                        && want_w.is_none() {
                            h = px(*hh as f32).min(ih);
                            w = if ih > px(0.) { iw * (h / ih) } else { w };
                        }
                    let text_h = if revealed {
                        self.inline_decor(line, &line.range, &mut decor);
                        let tb = self.text_box(line.range.clone(), &decor, &base, &[], point(x, px(0.)), Some(width - x));
                        let h = tb.height();
                        out.text = Some(tb);
                        h
                    } else {
                        px(0.)
                    };
                    let top = text_h + px(6.);
                    out.image = Some(ImageBox { bounds: Bounds::new(point(x, top), size(w, h)), image: img });
                    out.height = top + h + px(6.);
                    if !revealed {
                        // Invisible text box so the caret can land on the line.
                        out.text = Some(TextBox {
                            origin: point(x, top),
                            line_height: h.max(px(1.)),
                            shaped: None,
                            map: DisplayMap { segs: Vec::new(), empty_at: line.range.end },
                            pills: Vec::new(),
                            buf: line.range.clone(),
                            editable: true,
                        });
                    }
                    return out;
                }
                self.inline_decor(line, &line.range, &mut decor);
            }
            LineKind::FootnoteDef { label } => {
                decor.spans.push((label.clone(), Layer::Faint));
                self.inline_decor(line, &line.content, &mut decor);
            }
        }

        // Callout headers/bodies get padding inside the tinted box.
        if !source && in_callout {
            let block = &doc.blocks[line.block.unwrap()];
            if ix + 1 == block.lines.end {
                pad_bottom = pad_bottom.max(px(CALLOUT_PAD_Y));
            }
        }
        if let Some(BlockKind::Code { .. }) = block_kind
            && !source
            && line.quote.is_none()
        {
            let block = &doc.blocks[line.block.unwrap()];
            if ix + 1 == block.lines.end && !matches!(line.kind, LineKind::CodeFence { .. }) {
                pad_bottom = px(CODE_PAD_Y);
            }
        }
        if matches!(line.kind, LineKind::Code | LineKind::CodeFence { .. }) && line.quote.is_some() {
            x += px(0.);
        }
        let _ = &mut range;

        let wrap = (width - x).max(px(40.));
        let tb = self.text_box(line.range.clone(), &decor, &base, &extra, point(x, pad_top), Some(wrap));
        extra.clear();
        self.record_links(ix, &tb, &decor);
        let text_h = tb.height();
        out.height = pad_top + text_h + pad_bottom;
        // Quote bars and indent guides span the full line height.
        for d in &mut out.deco {
            if let Deco::Quad { bounds, .. } = d
                && bounds.size.height < px(0.)
            {
                bounds.size.height = out.height;
            }
        }
        out.text = Some(tb);
        out
    }

    /// Syntax colours for a code line. Tokens are computed once per block so
    /// multi-line state (block comments, strings) carries across lines.
    fn underline_char(&self, ix: usize) -> Option<char> {
        let line = self.input.doc.lines.get(ix)?;
        let t = self.text()[line.range.clone()].trim();
        let c = t.chars().next()?;
        ((c == '=' || c == '-') && t.chars().all(|x| x == c) && line.quote.is_none()).then_some(c)
    }

    fn is_setext_underline(&self, ix: usize) -> bool {
        ix > 0 && self.underline_char(ix).is_some() && self.setext_level(ix - 1).is_some()
    }

    /// Level of a setext heading whose text is on line `ix`.
    fn setext_level(&self, ix: usize) -> Option<u8> {
        let doc = self.input.doc;
        let line = doc.lines.get(ix)?;
        if !matches!(line.kind, LineKind::Paragraph) || line.quote.is_some() || line.indent_level > 0 {
            return None;
        }
        if ix > 0 && matches!(doc.lines[ix - 1].kind, LineKind::Paragraph) {
            return None;
        }
        match self.underline_char(ix + 1)? {
            '=' => Some(1),
            _ => Some(2),
        }
    }

    fn code_decor(&mut self, ix: usize, decor: &mut Decor) {
        if !self.code_tokens.contains_key(&ix) {
            let doc = self.input.doc;
            let mut first = ix;
            while first > 0 && matches!(doc.lines[first - 1].kind, LineKind::Code) {
                first -= 1;
            }
            let lang = match first.checked_sub(1).map(|f| &doc.lines[f].kind) {
                Some(LineKind::CodeFence { lang, .. }) => lang.clone(),
                _ => String::new(),
            };
            let mut state = safire_markdown::HighlightState::default();
            let mut li = first;
            while li < doc.lines.len() && matches!(doc.lines[li].kind, LineKind::Code) {
                let r = doc.lines[li].range.clone();
                let tokens = safire_markdown::highlight_line(&lang, &self.text()[r.clone()], &mut state)
                    .into_iter()
                    .map(|(t, k)| (r.start + t.start..r.start + t.end, k))
                    .collect();
                self.code_tokens.insert(li, tokens);
                li += 1;
            }
        }
        let syn = &self.st().syntax;
        for (r, kind) in self.code_tokens.get(&ix).into_iter().flatten() {
            use safire_markdown::TokenKind as T;
            let color = match kind {
                T::Keyword => syn.keyword,
                T::String => syn.string,
                T::Comment => syn.comment,
                T::Number => syn.number,
                T::Type => syn.ty,
                T::Function => syn.function,
                T::Constant => syn.constant,
                T::Attribute => syn.attribute,
                T::Operator | T::Punctuation => syn.punctuation,
                T::Property => syn.property,
                T::Tag => syn.tag,
            };
            decor.spans.push((r.clone(), Layer::Color(color)));
        }
    }

    fn embed_image(&self, target: &str) -> Option<PathBuf> {
        let lower = target.to_ascii_lowercase();
        let is_image = ["png", "jpg", "jpeg", "gif", "webp", "bmp", "svg", "tiff", "heic"]
            .iter()
            .any(|e| lower.ends_with(&format!(".{e}")));
        if !is_image {
            return None;
        }
        if target.starts_with("http://") || target.starts_with("https://") {
            return Some(PathBuf::from(target));
        }
        self.input.resolver.resolve_file(target)
    }

    fn load_image(&mut self, path: &std::path::Path) -> Option<Arc<RenderImage>> {
        let s = path.to_string_lossy();
        let resource = if s.starts_with("http://") || s.starts_with("https://") {
            Resource::Uri(s.to_string().into())
        } else {
            Resource::Path(Arc::from(path))
        };
        match self.window.use_asset::<ImgResourceLoader>(&resource, self.cx) {
            Some(Ok(img)) => Some(img),
            Some(Err(_)) => None,
            None => {
                self.pending_images = true;
                None
            }
        }
    }

    fn layout_property(
        &mut self,
        ix: usize,
        key: Option<Range<usize>>,
        value: Option<Range<usize>>,
        item: Option<Range<usize>>,
        mut out: LineLayout,
    ) -> LineLayout {
        let doc = self.input.doc;
        let st = self.st();
        if item.is_some() && key.is_none() {
            // Merged into the key line above.
            return out;
        }
        let mut base = self.base(1.0);
        (base.size, base.line_height) = st.callout();
        let Some(key) = key else { return out };
        let key_base = Base { color: st.faint, ..base };
        let key_decor = Decor::new();
        let mut key_tb = self.text_box(key.clone(), &key_decor, &key_base, &[], point(px(0.), px(2.)), Some(px(PROP_KEY_W - 8.)));
        key_tb.editable = false;
        let key_name = self.text()[key.clone()].to_string();
        // A boolean is a checkbox, as in Obsidian's Properties view.
        let boolean = value.clone().filter(|v| matches!(self.text()[v.clone()].trim().to_ascii_lowercase().as_str(), "true" | "false"));
        if let Some(v) = boolean {
            let checked = self.text()[v.clone()].trim().eq_ignore_ascii_case("true");
            let s = px(14.);
            let bounds = Bounds::new(point(px(PROP_KEY_W), px(2.) + (base.line_height - s) / 2.), size(s, s));
            if checked {
                out.deco.push(Deco::Quad { bounds, color: st.accent, radius: px(4.), border: None });
                let mut b = self.base(0.8);
                b.bold = true;
                b.color = gpui::white();
                let shaped = self.plain_box("✓", &b, &[], point(px(0.), px(0.)));
                let w = shaped.width();
                out.deco.push(Deco::Text {
                    origin: point(bounds.left() + (s - w) / 2., bounds.top() + (s - b.line_height) / 2.),
                    line_height: b.line_height,
                    shaped,
                });
            } else {
                out.deco.push(Deco::Quad {
                    bounds,
                    color: gpui::transparent_black(),
                    radius: px(4.),
                    border: Some((px(1.), st.muted)),
                });
            }
            self.hits.push((ix, Hit { bounds: bounds.dilate(px(3.)), action: HitAction::ToggleProperty(v.start), highlight: false }));
            out.height = key_tb.height().max(base.line_height) + px(4.);
            out.cells.push(key_tb);
            return out;
        }
        // Collect list items that follow the key.
        let mut values: Vec<String> = Vec::new();
        if let Some(v) = &value {
            let raw = self.text()[v.clone()].trim();
            let raw = raw.trim_start_matches('[').trim_end_matches(']');
            if self.text()[v.clone()].trim().starts_with('[') {
                values.extend(raw.split(',').map(|s| s.trim().trim_matches('"').to_string()).filter(|s| !s.is_empty()));
            } else {
                values.push(raw.trim_matches('"').to_string());
            }
        }
        let mut j = ix + 1;
        while let Some(next) = doc.lines.get(j) {
            match &next.kind {
                LineKind::Frontmatter { key: None, item: Some(it), .. } => {
                    values.push(self.text()[it.clone()].trim().trim_matches('"').to_string());
                    j += 1;
                }
                _ => break,
            }
        }
        let is_tags = matches!(key_name.as_str(), "tags" | "tag" | "aliases" | "alias" | "cssclasses");
        let joined = if is_tags { values.join("   ") } else { values.join(", ") };
        let mut b = Builder::new(self.text());
        let mut pills = Vec::new();
        let value_style = run_style(&base, &[], st);
        if is_tags {
            let tag_style = run_style(&base, &[Layer::Tag], st);
            for (i, v) in values.iter().enumerate() {
                if i > 0 {
                    b.replace(line_end(doc, ix)..line_end(doc, ix), "   ", value_style);
                }
                let d0 = b.disp.len();
                b.replace(line_end(doc, ix)..line_end(doc, ix), v, tag_style);
                pills.push((d0..b.disp.len(), st.accent_soft));
            }
        } else {
            b.replace(line_end(doc, ix)..line_end(doc, ix), &joined, value_style);
        }
        let (disp, runs, map) = b.finish(line_end(doc, ix));
        let shaped = self.cache.shape(self.window, &disp, &runs, base.size, Some(self.input.width - px(PROP_KEY_W)), st);
        let value_tb = TextBox {
            origin: point(px(PROP_KEY_W), px(2.)),
            line_height: base.line_height,
            shaped,
            map,
            pills,
            buf: line_end(doc, ix)..line_end(doc, ix),
            editable: true,
        };
        out.height = key_tb.height().max(value_tb.height()) + px(4.);
        out.cells.push(key_tb);
        out.cells.push(value_tb);
        out
    }

    fn layout_table(&mut self, block_ix: usize) -> Vec<LineLayout> {
        let doc = self.input.doc;
        let block = &doc.blocks[block_ix];
        let aligns = match &block.kind {
            BlockKind::Table { aligns } => aligns.clone(),
            _ => Vec::new(),
        };
        let st = self.st();
        let width = self.input.width;
        let cols = aligns.len().max(1);

        // Pass 1: build every cell unwrapped to measure natural widths.
        struct CellSrc {
            range: Range<usize>,
            header: bool,
        }
        let mut rows: Vec<(usize, Vec<CellSrc>)> = Vec::new();
        for li in block.lines.clone() {
            let line = &doc.lines[li];
            if let LineKind::TableRow { header, cells, .. } = &line.kind {
                let mut srcs: Vec<CellSrc> = cells.iter().map(|r| CellSrc { range: r.clone(), header: *header }).collect();
                srcs.truncate(cols);
                rows.push((li, srcs));
            }
        }
        let mut natural = vec![px(40.); cols];
        let mut built: HashMap<(usize, usize), (Decor, Base)> = HashMap::new();
        for (li, cells) in &rows {
            let line = &doc.lines[*li];
            for (ci, cell) in cells.iter().enumerate() {
                let mut decor = Decor::new();
                self.inline_decor(line, &cell.range, &mut decor);
                let mut base = self.base(1.0);
                base.line_height = st.compact_line_height();
                base.bold = cell.header;
                let tb = self.text_box(cell.range.clone(), &decor, &base, &[], point(px(0.), px(0.)), None);
                natural[ci] = natural[ci].max(tb.width() + px(CELL_PAD_X * 2.) + px(2.));
                built.insert((*li, ci), (decor, base));
            }
        }
        // Fit columns into the available width.
        let total: Pixels = natural.iter().fold(px(0.), |a, b| a + *b);
        let mut widths = natural.clone();
        if total > width {
            let min_w = px(56.);
            let excess = total - width;
            let shrinkable: Pixels = natural.iter().map(|w| (*w - min_w).max(px(0.))).fold(px(0.), |a, b| a + b);
            if shrinkable > px(0.) {
                for w in &mut widths {
                    let share = (*w - min_w).max(px(0.)) / shrinkable;
                    *w = (*w - excess * share).max(min_w);
                }
            }
        }
        let mut col_x = Vec::with_capacity(cols);
        let mut acc = px(0.);
        for w in &widths {
            col_x.push(acc);
            acc += *w;
        }
        let table_w = acc;

        // Pass 2: lay out rows.
        let mut out = Vec::new();
        let mut row_iter = rows.into_iter().peekable();
        for li in block.lines.clone() {
            let line = &doc.lines[li];
            let mut layout = LineLayout {
                buf: line.range.clone(),
                y: px(0.),
                height: px(0.),
                text: None,
                cells: Vec::new(),
                deco: Vec::new(),
                image: None,
                table_row: false,
            };
            if matches!(line.kind, LineKind::TableDelimiter) {
                out.push(layout);
                continue;
            }
            let Some((_, cells)) = row_iter.next_if(|(l, _)| *l == li) else {
                // Shouldn't happen; render raw.
                let l = self.layout_line(li);
                out.push(l);
                continue;
            };
            layout.table_row = true;
            let mut row_h = st.compact_line_height();
            let mut boxes = Vec::new();
            for (ci, cell) in cells.iter().enumerate() {
                let (decor, base) = built.remove(&(li, ci)).unwrap_or_else(|| (Decor::new(), self.base(1.0)));
                let inner_w = widths[ci] - px(CELL_PAD_X * 2.);
                let mut tb = self.text_box(cell.range.clone(), &decor, &base, &[], point(col_x[ci] + px(CELL_PAD_X), px(CELL_PAD_Y)), Some(inner_w));
                let w = tb.width();
                match aligns.get(ci).copied().unwrap_or_default() {
                    Align::Center if tb.rows() == 1 => tb.origin.x += (inner_w - w) / 2.,
                    Align::Right if tb.rows() == 1 => tb.origin.x += inner_w - w,
                    _ => {}
                }
                self.record_links(li, &tb, &decor);
                row_h = row_h.max(tb.height());
                boxes.push(tb);
            }
            // Missing cells (short rows) are not editable but keep the grid.
            layout.height = row_h + px(CELL_PAD_Y * 2.);
            layout.cells = boxes;
            let _ = cells;
            let _ = table_w;
            let _ = st;
            out.push(layout);
        }
        self.tables.push((block_ix, col_x, widths));
        out
    }

    fn block_decorations(&mut self, lines: &[LineLayout]) -> Vec<Deco> {
        let doc = self.input.doc;
        let st = self.st();
        let width = self.input.width;
        let mut decos = Vec::new();
        let tables = std::mem::take(&mut self.tables);
        for (bi, block) in doc.blocks.iter().enumerate() {
            let first = &lines[block.lines.start];
            let last = &lines[block.lines.end - 1];
            let top = first.y;
            let bottom = last.y + last.height;
            if bottom - top <= px(0.5) {
                continue;
            }
            match &block.kind {
                BlockKind::Code { lang, .. } => {
                    if doc.lines[block.lines.start].quote.is_some() {
                        continue;
                    }
                    if crate::dataview::Lang::of(lang).is_some() && !self.input.source && !self.block_revealed[bi] {
                        continue; // Rendered: no code box.
                    }
                    decos.push(Deco::Quad {
                        bounds: Bounds::new(point(px(0.), top), size(width, bottom - top)),
                        color: st.code_bg,
                        radius: px(8.),
                        border: None,
                    });
                }
                BlockKind::Callout { callout, .. } if !self.input.source => {
                    let color = st.callout_color(callout);
                    // Nested callouts sit inside their parent's box.
                    let depth = doc.lines[block.lines.start].quote.as_ref().map(|q| q.depth).unwrap_or(1).max(1);
                    let inset = if depth > 1 { px(CALLOUT_PAD_X - 6. + 18. * (depth - 2) as f32) } else { px(0.) };
                    let (top, bottom) = if depth > 1 { (top + px(2.), bottom - px(4.)) } else { (top, bottom) };
                    decos.push(Deco::Quad {
                        bounds: Bounds::new(point(inset, top), size(width - inset * 2., bottom - top)),
                        color: color.opacity(if st.dark { 0.12 } else { 0.08 }),
                        radius: px(8.),
                        border: None,
                    });
                }
                BlockKind::Table { .. } if !self.input.source => {
                    let Some((_, col_x, widths)) = tables.iter().find(|(b, _, _)| *b == bi) else { continue };
                    let table_w = col_x.last().copied().unwrap_or(px(0.)) + widths.last().copied().unwrap_or(px(0.));
                    let frame = Bounds::new(point(px(0.), top), size(table_w, bottom - top));
                    // Header background.
                    if let Some(header) = lines[block.lines.clone()].iter().find(|l| l.table_row) {
                        decos.push(Deco::Quad {
                            bounds: Bounds::new(point(px(0.), header.y), size(table_w, header.height)),
                            color: st.table_head_bg,
                            radius: px(0.),
                            border: None,
                        });
                    }
                    // Row separators.
                    let mut first_row = true;
                    for l in &lines[block.lines.clone()] {
                        if !l.table_row {
                            continue;
                        }
                        if !first_row {
                            decos.push(Deco::Quad {
                                bounds: Bounds::new(point(px(0.), l.y), size(table_w, px(1.))),
                                color: st.border,
                                radius: px(0.),
                                border: None,
                            });
                        }
                        first_row = false;
                    }
                    for x in col_x.iter().skip(1) {
                        decos.push(Deco::Quad {
                            bounds: Bounds::new(point(*x, top), size(px(1.), bottom - top)),
                            color: st.border,
                            radius: px(0.),
                            border: None,
                        });
                    }
                    decos.push(Deco::Quad {
                        bounds: frame,
                        color: gpui::transparent_black(),
                        radius: px(6.),
                        border: Some((px(1.), st.border.opacity(1.3))),
                    });
                }
                _ => {}
            }
        }
        decos
    }
}

/// Whether a callout starting at `header` is folded: `-` folds by default,
/// and clicking the chevron flips that.
fn callout_folded(fold: Option<char>, header: &Line, toggled: &HashSet<usize>) -> bool {
    fold.is_some() && ((fold == Some('-')) != toggled.contains(&header.range.start))
}

fn line_end(doc: &Document, ix: usize) -> usize {
    doc.lines[ix].range.end
}

fn table_pipes(kind: &LineKind) -> Vec<Range<usize>> {
    match kind {
        LineKind::TableRow { pipes, .. } => pipes.clone(),
        _ => Vec::new(),
    }
}

