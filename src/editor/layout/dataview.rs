//! Dataview blocks, rendered in place of their source (`crate::dataview`
//! runs them). The whole output sits on the block's first line: shaped text
//! and quads as decorations, hits for links, rows and checkboxes, and an
//! invisible caret target that reveals the source when clicked (as display
//! math does).
//!
//! Tables read like a source list: rows highlight under the pointer and open
//! their note, a last column is quiet and right-aligned, and a table of one
//! or two columns has no header row. Quiet text (a `<span class="…-preview">`
//! for example) is a smaller, fainter line of its own.

use super::*;
use crate::dataview::{Lang, Node, Output, Part, Rich, TaskItem};

const ROW_PAD_X: f32 = 8.;
const ROW_PAD_Y: f32 = 5.;
const ROW_GAP: f32 = 2.;
/// Space between the nodes of an output (a header, a table, …).
const NODE_GAP: f32 = 8.;
const CHECKBOX: f32 = 14.;

/// Rich text laid out: one shaped line per visual line, top to bottom.
struct Text {
    lines: Vec<ShapedLine>,
}

struct ShapedLine {
    shaped: Option<Rc<WrappedLine>>,
    line_height: Pixels,
    links: Vec<(Range<usize>, HitAction)>,
    pills: Vec<(Range<usize>, Hsla)>,
}

impl Text {
    fn height(&self) -> Pixels {
        self.lines.iter().fold(px(0.), |h, l| h + l.height())
    }

    fn width(&self) -> Pixels {
        self.lines.iter().map(|l| l.shaped.as_ref().map(|s| s.width()).unwrap_or(px(0.))).fold(px(0.), Pixels::max)
    }

    fn first_link(&self) -> Option<HitAction> {
        self.lines.iter().flat_map(|l| l.links.iter()).map(|(_, a)| a.clone()).next()
    }
}

impl ShapedLine {
    fn rows(&self) -> usize {
        self.shaped.as_ref().map(|s| s.wrap_boundaries().len() + 1).unwrap_or(1)
    }

    fn height(&self) -> Pixels {
        self.line_height * self.rows() as f32
    }

    fn width(&self) -> Pixels {
        self.shaped.as_ref().map(|s| s.width()).unwrap_or(px(0.))
    }

    /// A text box over this line at `origin`, for range geometry.
    fn boxed(&self, origin: Point<Pixels>) -> TextBox {
        TextBox {
            origin,
            line_height: self.line_height,
            shaped: self.shaped.clone(),
            map: DisplayMap::default(),
            pills: Vec::new(),
            buf: 0..0,
            editable: false,
        }
    }
}

/// What gets painted for the block, relative to its line.
struct Canvas {
    deco: Vec<Deco>,
    hits: Vec<Hit>,
}

impl Canvas {
    /// Paint `text` with its top-left at `(x, y)`; each line right-aligned
    /// at `x + right` instead when given. Records its links.
    fn text(&mut self, text: &Text, x: Pixels, y: Pixels, right: Option<Pixels>) {
        let mut y = y;
        for line in &text.lines {
            let lx = match right {
                Some(w) => x + (w - line.width()).max(px(0.)),
                None => x,
            };
            let origin = point(lx, y);
            let tb = line.boxed(origin);
            for (range, color) in &line.pills {
                for r in tb.range_rects(range.clone()) {
                    let inset = (line.line_height * 0.14).round();
                    let b = Bounds::new(point(r.left() - px(1.), r.top() + inset), size(r.size.width + px(2.), r.size.height - inset * 2.));
                    self.deco.push(Deco::Quad { bounds: b, color: *color, radius: px(4.), border: None });
                }
            }
            if let Some(shaped) = &line.shaped {
                self.deco.push(Deco::Text { origin, line_height: line.line_height, shaped: shaped.clone() });
            }
            for (range, action) in &line.links {
                for rect in tb.range_rects(range.clone()) {
                    self.hits.push(Hit { bounds: rect, action: action.clone(), highlight: false });
                }
            }
            y += line.height();
        }
    }
}

/// The parts of a rich text, one entry per visual line.
fn visual_lines(rich: &Rich) -> Vec<Vec<Part>> {
    let mut lines: Vec<Vec<Part>> = Vec::new();
    for part in rich {
        for (i, piece) in part.md.split('\n').enumerate() {
            if lines.is_empty() || part.line && i == 0 || i > 0 {
                lines.push(Vec::new());
            }
            if !piece.is_empty() {
                lines.last_mut().expect("a line").push(Part { md: piece.to_string(), line: false, ..part.clone() });
            }
        }
    }
    lines.retain(|l| !l.is_empty());
    lines
}

fn is_blank(rich: &Rich) -> bool {
    rich.iter().all(|p| p.md.trim().is_empty())
}

impl<'a, 'w> Pass<'a, 'w> {
    /// The first line of a Dataview block that isn't being edited: its output.
    pub(super) fn layout_dataview(&mut self, ix: usize, block_ix: usize, lang: Lang, mut out: LineLayout) -> LineLayout {
        let doc = self.input.doc;
        let block = &doc.blocks[block_ix];
        let closed = matches!(block.kind, BlockKind::Code { closed: true, .. });
        let body_end = if closed { block.lines.end - 1 } else { block.lines.end };
        let source = (block.lines.start + 1..body_end.max(block.lines.start + 1))
            .map(|i| &self.text()[doc.lines[i].range.clone()])
            .collect::<Vec<_>>()
            .join("\n");
        let output = self.input.note.and_then(|note| crate::dataview::output(note, lang, &source, self.cx));
        let mut canvas = Canvas { deco: Vec::new(), hits: Vec::new() };
        let height = match output.as_deref() {
            Some(output) => self.layout_output(output, &mut canvas),
            None => px(0.),
        };
        let st = self.st();
        let line = &doc.lines[ix];
        let height = if height <= px(0.) && !self.input.reading {
            // Nothing to show (yet): a quiet label keeps the block in reach.
            let mut b = self.base(1.0);
            (b.size, b.line_height) = st.footnote();
            b.color = st.muted;
            let label = match lang {
                Lang::Js => "dataviewjs",
                Lang::Query => "dataview",
            };
            let shaped = self.plain_box(label, &b, &[], point(px(0.), px(0.)));
            canvas.deco.push(Deco::Text { origin: point(px(0.), px(2.)), line_height: b.line_height, shaped });
            b.line_height + px(4.)
        } else {
            height
        };
        out.height = height;
        out.deco = canvas.deco;
        for hit in canvas.hits {
            self.hits.push((ix, hit));
        }
        // Clicks that land on no link reveal the source, as with display math.
        out.cells.push(TextBox {
            origin: point(px(0.), px(0.)),
            line_height: height.max(px(1.)),
            shaped: None,
            map: DisplayMap { segs: Vec::new(), empty_at: line.range.start },
            pills: Vec::new(),
            buf: line.range.clone(),
            editable: true,
        });
        out
    }

    fn layout_output(&mut self, output: &Output, canvas: &mut Canvas) -> Pixels {
        let mut y = px(0.);
        for node in &output.nodes {
            // A node that shows nothing leaves no gap.
            let h = self.layout_node(node, y, canvas);
            if h > px(0.) {
                y += h + px(NODE_GAP);
            }
        }
        (y - px(NODE_GAP)).max(px(0.))
    }

    fn body_base(&self) -> Base {
        self.base(1.0)
    }

    fn quiet_base(&self) -> Base {
        let st = self.st();
        let mut b = self.base(1.0);
        (b.size, b.line_height) = st.footnote();
        b.color = st.faint;
        b
    }

    /// Shape rich text, wrapped at `wrap`. Lines of only quiet parts are
    /// footnote-sized; `base` is the style of the rest.
    fn shape_rich(&mut self, rich: &Rich, base: &Base, wrap: Option<Pixels>) -> Text {
        let quiet = self.quiet_base();
        let mut lines = Vec::new();
        for parts in visual_lines(rich) {
            let all_quiet = parts.iter().all(|p| p.quiet);
            let b = if all_quiet { quiet } else { *base };
            lines.push(self.shape_parts(&parts, &b, wrap));
        }
        Text { lines }
    }

    fn shape_parts(&mut self, parts: &[Part], base: &Base, wrap: Option<Pixels>) -> ShapedLine {
        let st = self.st();
        let mut text = String::new();
        let mut runs: Vec<(usize, RunStyle)> = Vec::new();
        let mut links = Vec::new();
        let mut pills = Vec::new();
        for part in parts {
            let md = part.md.as_str();
            let doc = safire_markdown::parse(md);
            let Some(line) = doc.lines.first() else { continue };
            let mut decor = Decor::new();
            for inline in &line.inlines {
                self.decorate_inline(md, inline, false, &mut decor, st);
            }
            let mut extra = Vec::new();
            if part.bold {
                extra.push(Layer::Bold);
            }
            if part.italic {
                extra.push(Layer::Italic);
            }
            if part.strike {
                extra.push(Layer::Strike);
            }
            if part.mark {
                extra.push(Layer::Highlight);
            }
            if part.code {
                extra.push(Layer::Code);
                decor.pills.push((line.range.clone(), st.code_bg));
            }
            if part.quiet {
                // Quiet all through: tags and links too, without pills.
                extra.push(Layer::Faint);
                if !part.code {
                    decor.pills.clear();
                }
            }
            let (disp, part_runs, map) = self.build_in(md, line.range.clone(), &decor, base, &extra);
            let at = text.len();
            for (r, action) in decor.links {
                let (a, b) = (map.to_display(r.start), map.to_display(r.end));
                if a < b {
                    links.push((at + a..at + b, action));
                }
            }
            for (r, color) in decor.pills {
                let (a, b) = (map.to_display(r.start), map.to_display(r.end));
                if a < b {
                    pills.push((at + a..at + b, color));
                }
            }
            text.push_str(&disp);
            for (len, style) in part_runs {
                match runs.last_mut() {
                    Some(last) if last.1 == style => last.0 += len,
                    _ => runs.push((len, style)),
                }
            }
        }
        let shaped = self.cache.shape(self.window, &text, &runs, base.size, wrap, st);
        ShapedLine { shaped, line_height: base.line_height, links, pills }
    }

    fn layout_node(&mut self, node: &Node, y: Pixels, canvas: &mut Canvas) -> Pixels {
        let st = self.st();
        let width = self.input.width;
        match node {
            Node::Table { headers, rows } => self.layout_dv_table(headers, rows, y, canvas),
            Node::List { items, ordered } => {
                let mut cursor = y;
                self.layout_items(items, 0, *ordered, &mut cursor, canvas);
                cursor - y
            }
            Node::Tasks { groups } => {
                let mut cursor = y;
                for (gi, group) in groups.iter().enumerate() {
                    if let Some(title) = &group.title {
                        if gi > 0 {
                            cursor += px(4.);
                        }
                        let mut b = self.body_base();
                        b.bold = true;
                        let t = self.shape_rich(title, &b, Some(width));
                        canvas.text(&t, px(0.), cursor, None);
                        cursor += t.height() + px(2.);
                    }
                    for item in &group.items {
                        self.layout_task(item, 0, &mut cursor, canvas);
                    }
                }
                cursor - y
            }
            Node::Header { level, text } => {
                let mut b = self.body_base();
                b.bold = true;
                (b.size, b.line_height) = st.heading(*level);
                if *level >= 6 {
                    b.color = st.faint;
                }
                let t = self.shape_rich(text, &b, Some(width));
                canvas.text(&t, px(0.), y, None);
                t.height()
            }
            Node::Paragraph { text } => {
                let b = self.body_base();
                let t = self.shape_rich(text, &b, Some(width));
                canvas.text(&t, px(0.), y, None);
                t.height()
            }
            Node::Error { message } => {
                let mut b = self.body_base();
                (b.size, b.line_height) = st.callout();
                b.color = st.danger();
                let pad = px(8.);
                let shaped = self.plain_wrapped(message, &b, width - pad * 2.);
                let h = shaped.height() + pad * 2.;
                canvas.deco.push(Deco::Quad {
                    bounds: Bounds::new(point(px(0.), y), size(width, h)),
                    color: st.danger().opacity(if st.dark { 0.14 } else { 0.08 }),
                    radius: px(6.),
                    border: None,
                });
                canvas.text(&Text { lines: vec![shaped] }, pad, y + pad, None);
                h
            }
            Node::Empty { .. } => {
                if self.input.reading {
                    return px(0.);
                }
                let mut b = self.quiet_base();
                b.color = st.muted;
                let shaped = self.plain_box("No results", &b, &[], point(px(0.), px(0.)));
                canvas.deco.push(Deco::Text { origin: point(px(0.), y + px(2.)), line_height: b.line_height, shaped });
                b.line_height + px(4.)
            }
        }
    }

    fn plain_wrapped(&mut self, s: &str, base: &Base, wrap: Pixels) -> ShapedLine {
        let st = self.st();
        let style = run_style(base, &[], st);
        let shaped = self.cache.shape(self.window, s, &[(s.len(), style)], base.size, Some(wrap), st);
        ShapedLine { shaped, line_height: base.line_height, links: Vec::new(), pills: Vec::new() }
    }

    fn layout_dv_table(&mut self, headers: &[Rich], rows: &[Vec<Rich>], y: Pixels, canvas: &mut Canvas) -> Pixels {
        let st = self.st();
        let width = self.input.width;
        let cols = rows.iter().map(Vec::len).max().unwrap_or(0).max(headers.len()).max(1);
        // A list with a detail on the right reads without a header row.
        let quiet_last = cols >= 2;
        let show_header = cols >= 3 && headers.iter().any(|h| !is_blank(h));
        let body = self.body_base();
        let mut quiet = self.base(1.0);
        (quiet.size, quiet.line_height) = st.callout();
        quiet.color = st.faint;
        let base_for = |c: usize| if quiet_last && c == cols - 1 { quiet } else { body };
        // The last column's text is quiet through and through.
        let quieted = |r: &Rich| -> Rich { r.iter().map(|p| Part { quiet: true, ..p.clone() }).collect() };
        let rows: Vec<Vec<Rich>> = rows
            .iter()
            .map(|r| r.iter().enumerate().map(|(c, cell)| if quiet_last && c == cols - 1 { quieted(cell) } else { cell.clone() }).collect())
            .collect();
        let rows = rows.as_slice();
        let mut header_base = self.quiet_base();
        header_base.color = st.faint;
        let empty: Rich = Vec::new();

        // Natural widths, unwrapped.
        let pad_x = px(ROW_PAD_X);
        let mut natural = vec![px(24.); cols];
        for row in rows {
            for (c, w) in natural.iter_mut().enumerate() {
                let cell = row.get(c).unwrap_or(&empty);
                let t = self.shape_rich(cell, &base_for(c), None);
                *w = (*w).max(t.width() + pad_x * 2.);
            }
        }
        if show_header {
            for (c, h) in headers.iter().enumerate().take(cols) {
                let t = self.shape_rich(h, &header_base, None);
                natural[c] = natural[c].max(t.width() + pad_x * 2.);
            }
        }
        // Fill the column: the first column takes what is left (or gives
        // up what is missing first, down to a third of the width).
        let mut widths = natural.clone();
        let total = widths.iter().fold(px(0.), |a, b| a + *b);
        if total < width {
            widths[0] += width - total;
        } else if total > width {
            let mut excess = total - width;
            let floor = (width / 3.).max(px(80.));
            let give = (widths[0] - floor).max(px(0.)).min(excess);
            widths[0] -= give;
            excess -= give;
            if excess > px(0.) {
                let min_w = px(56.);
                let shrinkable = widths.iter().skip(1).map(|w| (*w - min_w).max(px(0.))).fold(px(0.), |a, b| a + b);
                if shrinkable > px(0.) {
                    for w in widths.iter_mut().skip(1) {
                        let share = (*w - min_w).max(px(0.)) / shrinkable;
                        *w = (*w - excess * share).max(min_w);
                    }
                }
            }
        }
        let mut col_x = Vec::with_capacity(cols);
        let mut acc = px(0.);
        for w in &widths {
            col_x.push(acc);
            acc += *w;
        }
        let table_w = acc.min(width);

        let mut cursor = y;
        if show_header {
            let mut h_max = px(0.);
            for c in 0..cols {
                let h = headers.get(c).unwrap_or(&empty);
                let t = self.shape_rich(h, &header_base, Some(widths[c] - pad_x * 2.));
                let right = (quiet_last && c == cols - 1).then_some(widths[c] - pad_x * 2.);
                canvas.text(&t, col_x[c] + pad_x, cursor + px(2.), right);
                h_max = h_max.max(t.height());
            }
            cursor += h_max + px(6.);
            canvas.deco.push(Deco::Quad { bounds: Bounds::new(point(px(0.), cursor - px(2.)), size(table_w, px(1.))), color: st.border, radius: px(0.), border: None });
            cursor += px(ROW_GAP);
        }
        for (ri, row) in rows.iter().enumerate() {
            let texts: Vec<Text> = (0..cols)
                .map(|c| {
                    let cell = row.get(c).unwrap_or(&empty);
                    self.shape_rich(cell, &base_for(c), Some((widths[c] - pad_x * 2.).max(px(20.))))
                })
                .collect();
            let content_h = texts.iter().map(Text::height).fold(px(0.), Pixels::max).max(body.line_height);
            let row_h = content_h + px(ROW_PAD_Y * 2.);
            for (c, t) in texts.iter().enumerate() {
                // Cells shorter than the row sit in its middle.
                let top = cursor + px(ROW_PAD_Y) + ((content_h - t.height()) / 2.).round();
                let right = (quiet_last && c == cols - 1).then_some(widths[c] - pad_x * 2.);
                canvas.text(t, col_x[c] + pad_x, top, right);
            }
            // The whole row opens the note its first cell links to.
            if let Some(action) = texts.first().and_then(Text::first_link).or_else(|| texts.iter().find_map(Text::first_link)) {
                canvas.hits.push(Hit { bounds: Bounds::new(point(px(0.), cursor), size(table_w, row_h)), action, highlight: true });
            }
            cursor += row_h;
            if ri + 1 < rows.len() {
                cursor += px(ROW_GAP);
            }
        }
        cursor - y
    }

    fn layout_items(&mut self, items: &[crate::dataview::Item], level: usize, ordered: bool, cursor: &mut Pixels, canvas: &mut Canvas) {
        let st = self.st();
        let width = self.input.width;
        let base = self.body_base();
        for (i, item) in items.iter().enumerate() {
            let gx = px(INDENT * level as f32);
            let x = gx + px(INDENT);
            if !is_blank(&item.text) {
                let lh = base.line_height;
                if ordered {
                    let mut b = base;
                    b.color = st.faint;
                    let shaped = self.plain_box(&format!("{}.", i + 1), &b, &[], point(px(0.), px(0.)));
                    let w = shaped.width();
                    canvas.deco.push(Deco::Text { origin: point(x - w - px(7.), *cursor), line_height: lh, shaped });
                } else {
                    let r = px(2.8);
                    let c = point(gx + px(INDENT) / 2. - px(2.), *cursor + lh / 2.);
                    canvas.deco.push(Deco::Quad { bounds: Bounds::new(point(c.x - r, c.y - r), size(r * 2., r * 2.)), color: st.faint, radius: r, border: None });
                }
                let t = self.shape_rich(&item.text, &base, Some((width - x).max(px(40.))));
                canvas.text(&t, x, *cursor, None);
                *cursor += t.height().max(lh);
            }
            self.layout_items(&item.children, level + 1, false, cursor, canvas);
        }
    }

    fn layout_task(&mut self, item: &TaskItem, level: usize, cursor: &mut Pixels, canvas: &mut Canvas) {
        let st = self.st();
        let width = self.input.width;
        let mut base = self.body_base();
        let lh = base.line_height;
        let gx = px(INDENT * level as f32);
        let x = gx + px(INDENT);
        let status = item.status.as_deref();
        let checked = status.is_some_and(|s| s != " ");
        match status {
            Some(_) => {
                let s = px(CHECKBOX);
                let bx = gx + (px(INDENT) - s) / 2. - px(2.);
                let bounds = Bounds::new(point(bx, *cursor + (lh - s) / 2.), size(s, s));
                if checked {
                    canvas.deco.push(Deco::Quad { bounds, color: st.accent, radius: px(4.), border: None });
                    let mut b = self.base(0.8);
                    b.bold = true;
                    b.color = gpui::white();
                    let shaped = self.plain_box("✓", &b, &[], point(px(0.), px(0.)));
                    let w = shaped.width();
                    canvas.deco.push(Deco::Text { origin: point(bx + (s - w) / 2., bounds.top() + (s - b.line_height) / 2.), line_height: b.line_height, shaped });
                } else {
                    canvas.deco.push(Deco::Quad { bounds, color: gpui::transparent_black(), radius: px(4.), border: Some((px(1.), st.muted)) });
                }
                canvas.hits.push(Hit {
                    bounds: bounds.dilate(px(3.)),
                    action: HitAction::ToggleTaskIn { path: item.path.clone(), line: item.line, raw: item.raw.clone() },
                    highlight: false,
                });
            }
            None => {
                let r = px(2.8);
                let c = point(gx + px(INDENT) / 2. - px(2.), *cursor + lh / 2.);
                canvas.deco.push(Deco::Quad { bounds: Bounds::new(point(c.x - r, c.y - r), size(r * 2., r * 2.)), color: st.faint, radius: r, border: None });
            }
        }
        if checked {
            base.color = st.faint;
            base.strike = true;
        }
        // The text as the editor shows a task: its Tasks fields quiet.
        let line = format!("- [{}] {}", status.unwrap_or(" "), item.text);
        let prefix = line.len() - item.text.len();
        let doc = safire_markdown::parse(&line);
        let mut decor = Decor::new();
        if let Some(l) = doc.lines.first() {
            for inline in &l.inlines {
                self.decorate_inline(&line, inline, false, &mut decor, st);
            }
        }
        if status.is_some() {
            self.task_fields_in(&line, 0, &mut decor, |_| false);
        }
        let (disp, runs, map) = self.build_in(&line, prefix..line.len(), &decor, &base, &[]);
        let shaped = self.cache.shape(self.window, &disp, &runs, base.size, Some((width - x).max(px(40.))), st);
        let mut links = Vec::new();
        for (r, action) in decor.links {
            let (a, b) = (map.to_display(r.start), map.to_display(r.end));
            if a < b {
                links.push((a..b, action));
            }
        }
        let mut pills = Vec::new();
        for (r, color) in decor.pills {
            let (a, b) = (map.to_display(r.start), map.to_display(r.end));
            if a < b {
                pills.push((a..b, color));
            }
        }
        let text = Text { lines: vec![ShapedLine { shaped, line_height: lh, links, pills }] };
        canvas.text(&text, x, *cursor, None);
        *cursor += text.height().max(lh);
        for child in &item.children {
            self.layout_task(child, level + 1, cursor, canvas);
        }
    }
}
