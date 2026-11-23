//! Reconciling the editor's text with changes made on disk (Swift `Merge`).
//!
//! `base` is the last text the editor and the file agreed on, `ours` is the
//! editor's current text and `theirs` is what is on disk now. Changes on
//! different lines merge automatically (a three-way merge, as in git); edits
//! to the same or neighbouring lines are a conflict.
//!
//! The line diff is Myers' algorithm in linear space (the middle-snake
//! divide and conquer), like Swift's `CollectionDifference`.

use std::ops::Range;

use serde::{Deserialize, Serialize};

#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Reconcile {
    /// Nothing to bring in: the disk has nothing new, or already has our text.
    Nothing,
    /// Only the disk changed: take its text.
    TakeTheirs,
    /// Both changed in different places; this is the combined text.
    Merged(String),
    /// Both changed the same lines.
    Conflict,
}

/// A replacement of `start..end` (UTF-16 code units of the old text) by `text`.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct TextEdit {
    pub start: u32,
    pub end: u32,
    pub text: String,
}

pub fn reconcile(base: &str, ours: &str, theirs: &str) -> Reconcile {
    if theirs == ours || theirs == base {
        return Reconcile::Nothing;
    }
    if ours == base {
        return Reconcile::TakeTheirs;
    }
    match merge(base, ours, theirs) {
        None => Reconcile::Conflict,
        Some(merged) if merged == ours => Reconcile::Nothing,
        Some(merged) => Reconcile::Merged(merged),
    }
}

/// The three-way merge of line changes, or `None` when both sides changed
/// the same (or touching) lines differently.
pub fn merge(base: &str, ours: &str, theirs: &str) -> Option<String> {
    let b = lines(base);
    let o = lines(ours);
    let t = lines(theirs);
    let ho = hunks(&b, &o);
    let ht = hunks(&b, &t);
    let mut out: Vec<&str> = Vec::with_capacity(b.len() + 8);
    let mut at = 0;
    let (mut i, mut j) = (0, 0);
    while i < ho.len() || j < ht.len() {
        // The next group: hunks from either side whose base ranges overlap or touch.
        let mut mine: Vec<&Hunk> = Vec::new();
        let mut others: Vec<&Hunk> = Vec::new();
        let first = if j >= ht.len() || (i < ho.len() && ho[i].old.start <= ht[j].old.start) {
            i += 1;
            mine.push(&ho[i - 1]);
            &ho[i - 1]
        } else {
            j += 1;
            others.push(&ht[j - 1]);
            &ht[j - 1]
        };
        let (mut start, mut end) = (first.old.start, first.old.end);
        loop {
            if i < ho.len() && touches(&ho[i].old, start, end) {
                start = start.min(ho[i].old.start);
                end = end.max(ho[i].old.end);
                mine.push(&ho[i]);
                i += 1;
            } else if j < ht.len() && touches(&ht[j].old, start, end) {
                start = start.min(ht[j].old.start);
                end = end.max(ht[j].old.end);
                others.push(&ht[j]);
                j += 1;
            } else {
                break;
            }
        }
        out.extend_from_slice(slice(&b, at..start)?);
        let our_text = apply(&mine, &b, &o, start..end)?;
        let their_text = apply(&others, &b, &t, start..end)?;
        if others.is_empty() || our_text == their_text {
            out.extend(our_text);
        } else if mine.is_empty() {
            out.extend(their_text);
        } else {
            return None;
        }
        at = end;
    }
    out.extend_from_slice(slice(&b, at..b.len())?);
    Some(out.concat())
}

/// Edits (UTF-16 ranges in `old`) that turn `old` into `new`, one per
/// changed group of lines. Applying them instead of replacing the whole
/// text keeps the caret, scroll position and undo history meaningful.
pub fn edits(old: &str, new: &str) -> Vec<TextEdit> {
    let a = lines(old);
    let b = lines(new);
    let at = offsets(&a);
    hunks(&a, &b)
        .into_iter()
        .filter_map(|h| {
            Some(TextEdit {
                start: *at.get(h.old.start)?,
                end: *at.get(h.old.end)?,
                text: slice(&b, h.new)?.concat(),
            })
        })
        .collect()
}

/// Applies edits (in `old`'s coordinates, in order) to `old`.
pub fn apply_edits(old: &str, edits: &[TextEdit]) -> String {
    let units: Vec<u16> = old.encode_utf16().collect();
    let mut out: Vec<u16> = Vec::with_capacity(units.len());
    let mut at = 0usize;
    for e in edits {
        let (s, t) = (e.start as usize, e.end as usize);
        if s < at || t < s || t > units.len() {
            continue;
        }
        out.extend_from_slice(&units[at..s]);
        out.extend(e.text.encode_utf16());
        at = t;
    }
    out.extend_from_slice(&units[at.min(units.len())..]);
    String::from_utf16_lossy(&out)
}

// ----- lines and hunks ------------------------------------------------------

/// A changed region: base lines `old` became side lines `new`.
#[derive(Clone, Debug, PartialEq, Eq)]
struct Hunk {
    old: Range<usize>,
    new: Range<usize>,
}

fn slice<'a, 'b>(v: &'b [&'a str], r: Range<usize>) -> Option<&'b [&'a str]> {
    v.get(r)
}

/// Lines including their trailing newline (the last may have none).
pub(crate) fn lines(s: &str) -> Vec<&str> {
    s.split_inclusive('\n').collect()
}

/// UTF-16 offset of the start of every line, plus the end.
fn offsets(lines: &[&str]) -> Vec<u32> {
    let mut acc = Vec::with_capacity(lines.len() + 1);
    let mut total = 0u32;
    acc.push(0);
    for line in lines {
        total = total.saturating_add(line.encode_utf16().count() as u32);
        acc.push(total);
    }
    acc
}

/// Whether a hunk belongs to the group spanning base lines `start..end`:
/// overlapping, or touching it (edits on neighbouring lines conflict, as in git).
fn touches(r: &Range<usize>, start: usize, end: usize) -> bool {
    r.start <= end && start <= r.end
}

/// The side's text for base lines `range`, given that side's hunks inside it.
fn apply<'a>(hunks: &[&Hunk], base: &[&'a str], side: &[&'a str], range: Range<usize>) -> Option<Vec<&'a str>> {
    let mut out = Vec::new();
    let mut at = range.start;
    for h in hunks {
        out.extend_from_slice(base.get(at..h.old.start)?);
        out.extend_from_slice(side.get(h.new.clone())?);
        at = h.old.end;
    }
    out.extend_from_slice(base.get(at..range.end)?);
    Some(out)
}

/// The changed regions between two line arrays, in order.
fn hunks(a: &[&str], b: &[&str]) -> Vec<Hunk> {
    let (removed, inserted) = diff(a, b);
    let mut out = Vec::new();
    let (mut x, mut y) = (0, 0);
    while x < a.len() || y < b.len() {
        if x < a.len() && y < b.len() && !removed[x] && !inserted[y] {
            x += 1;
            y += 1;
            continue;
        }
        let (sx, sy) = (x, y);
        while x < a.len() && removed[x] {
            x += 1;
        }
        while y < b.len() && inserted[y] {
            y += 1;
        }
        if sx == x && sy == y {
            break; // not reachable with a consistent diff
        }
        out.push(Hunk { old: sx..x, new: sy..y });
    }
    out
}

// ----- Myers ----------------------------------------------------------------

/// Which lines of `a` are removed and which of `b` inserted.
fn diff(a: &[&str], b: &[&str]) -> (Vec<bool>, Vec<bool>) {
    let mut d = Marks { removed: vec![false; a.len()], inserted: vec![false; b.len()] };
    let max_d = (a.len() + b.len()).div_ceil(2) + 1;
    let mut vf = V::new(max_d);
    let mut vb = V::new(max_d);
    conquer(a, 0..a.len(), b, 0..b.len(), &mut vf, &mut vb, &mut d, 0);
    (d.removed, d.inserted)
}

struct Marks {
    removed: Vec<bool>,
    inserted: Vec<bool>,
}

impl Marks {
    fn remove(&mut self, r: Range<usize>) {
        for x in r {
            if let Some(m) = self.removed.get_mut(x) {
                *m = true;
            }
        }
    }

    fn insert(&mut self, r: Range<usize>) {
        for y in r {
            if let Some(m) = self.inserted.get_mut(y) {
                *m = true;
            }
        }
    }
}

/// The furthest x on each diagonal k, indexed from `-max_d - 1`. Reads and
/// writes outside are ignored (they don't happen; no index can panic).
struct V {
    offset: isize,
    v: Vec<usize>,
}

impl V {
    fn new(max_d: usize) -> V {
        V { offset: max_d as isize + 1, v: vec![0; 2 * max_d + 3] }
    }

    fn get(&self, k: isize) -> usize {
        let i = k + self.offset;
        if i < 0 { 0 } else { self.v.get(i as usize).copied().unwrap_or(0) }
    }

    fn set(&mut self, k: isize, x: usize) {
        let i = k + self.offset;
        if i >= 0
            && let Some(slot) = self.v.get_mut(i as usize)
        {
            *slot = x;
        }
    }
}

fn common_prefix(a: &[&str], ar: Range<usize>, b: &[&str], br: Range<usize>) -> usize {
    let n = ar.len().min(br.len());
    (0..n).take_while(|&i| a.get(ar.start + i) == b.get(br.start + i)).count()
}

fn common_suffix(a: &[&str], ar: Range<usize>, b: &[&str], br: Range<usize>) -> usize {
    let n = ar.len().min(br.len());
    (0..n).take_while(|&i| a.get(ar.end - 1 - i) == b.get(br.end - 1 - i)).count()
}

#[allow(clippy::too_many_arguments)]
fn conquer(
    a: &[&str],
    mut ar: Range<usize>,
    b: &[&str],
    mut br: Range<usize>,
    vf: &mut V,
    vb: &mut V,
    d: &mut Marks,
    depth: usize,
) {
    let p = common_prefix(a, ar.clone(), b, br.clone());
    ar.start += p;
    br.start += p;
    let s = common_suffix(a, ar.clone(), b, br.clone());
    ar.end -= s;
    br.end -= s;
    if ar.is_empty() && br.is_empty() {
        return;
    }
    if br.is_empty() {
        return d.remove(ar);
    }
    if ar.is_empty() {
        return d.insert(br);
    }
    if depth < 4096
        && let Some((x, y)) = middle_snake(a, ar.clone(), b, br.clone(), vf, vb)
    {
        let inside = ar.contains(&x) || x == ar.end;
        let inside = inside && (br.contains(&y) || y == br.end);
        let corner = (x == ar.start && y == br.start) || (x == ar.end && y == br.end);
        if inside && !corner {
            conquer(a, ar.start..x, b, br.start..y, vf, vb, d, depth + 1);
            conquer(a, x..ar.end, b, y..br.end, vf, vb, d, depth + 1);
            return;
        }
    }
    d.remove(ar);
    d.insert(br);
}

/// The start of the middle snake of the shortest edit script.
fn middle_snake(a: &[&str], ar: Range<usize>, b: &[&str], br: Range<usize>, vf: &mut V, vb: &mut V) -> Option<(usize, usize)> {
    let n = ar.len();
    let m = br.len();
    let delta = n as isize - m as isize;
    let odd = delta & 1 == 1;
    vf.set(1, 0);
    vb.set(1, 0);
    let d_max = (n + m).div_ceil(2) + 1;
    for d in 0..d_max as isize {
        // Forward.
        let mut k = d;
        while k >= -d {
            let mut x = if k == -d || (k != d && vf.get(k - 1) < vf.get(k + 1)) { vf.get(k + 1) } else { vf.get(k - 1) + 1 };
            let y = x as isize - k;
            if y >= 0 {
                let y = y as usize;
                let (x0, y0) = (x, y);
                if x < n && y < m {
                    x += common_prefix(a, ar.start + x..ar.end, b, br.start + y..br.end);
                }
                vf.set(k, x);
                if odd && (k - delta).abs() < d && vf.get(k) + vb.get(-(k - delta)) >= n {
                    return Some((x0 + ar.start, y0 + br.start));
                }
            }
            k -= 2;
        }
        // Backward.
        let mut k = d;
        while k >= -d {
            let mut x = if k == -d || (k != d && vb.get(k - 1) < vb.get(k + 1)) { vb.get(k + 1) } else { vb.get(k - 1) + 1 };
            let y = x as isize - k;
            if y >= 0 {
                let mut y = y as usize;
                if x < n && y < m {
                    let adv = common_suffix(a, ar.start..ar.start + n - x, b, br.start..br.start + m - y);
                    x += adv;
                    y += adv;
                }
                vb.set(k, x);
                if !odd && (k - delta).abs() <= d && vb.get(k) + vf.get(-(k - delta)) >= n && x <= n && y <= m {
                    return Some((n - x + ar.start, m - y + br.start));
                }
            }
            k -= 2;
        }
    }
    None
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_disk_changed() {
        assert_eq!(reconcile("a\n", "a\n", "b\n"), Reconcile::TakeTheirs);
    }

    #[test]
    fn nothing_new_on_disk() {
        assert_eq!(reconcile("a\n", "a\nmine\n", "a\n"), Reconcile::Nothing);
        assert_eq!(reconcile("a\n", "same\n", "same\n"), Reconcile::Nothing);
    }

    #[test]
    fn separate_edits_merge() {
        let base = "one\ntwo\nthree\nfour\n";
        let ours = "one EDIT\ntwo\nthree\nfour\n";
        let theirs = "one\ntwo\nthree\nfour THEIRS\nfive\n";
        assert_eq!(reconcile(base, ours, theirs), Reconcile::Merged("one EDIT\ntwo\nthree\nfour THEIRS\nfive\n".into()));
    }

    #[test]
    fn same_line_conflicts() {
        assert_eq!(reconcile("x\n", "mine\n", "theirs\n"), Reconcile::Conflict);
    }

    #[test]
    fn neighbouring_lines_conflict() {
        assert_eq!(reconcile("a\nb\n", "A\nb\n", "a\nB\n"), Reconcile::Conflict);
    }

    #[test]
    fn identical_changes_on_both_sides_merge() {
        let base = "a\nb\nc\n";
        assert_eq!(reconcile(base, "a\nB\nc\nmine\n", "a\nB\nc\n"), Reconcile::Nothing);
        assert_eq!(reconcile(base, "x\na\nB\nc\n", "a\nB\nc\ny\n"), Reconcile::Merged("x\na\nB\nc\ny\n".into()));
    }

    #[test]
    fn missing_final_newline() {
        assert_eq!(reconcile("a\nb", "A\nb", "a\nb\n\nc\nd"), Reconcile::Conflict);
        assert_eq!(reconcile("a\nb\nc\nd", "A\nb\nc\nd", "a\nb\nc\nD"), Reconcile::Merged("A\nb\nc\nD".into()));
    }

    #[test]
    fn edits_reproduce_new_text() {
        let cases = [
            ("", "new\n"),
            ("a\nb\nc\n", "a\nB\nc\n"),
            ("a\nb\nc\n", "a\nc\n"),
            ("a\nb", "a\nb\nc"),
            ("héllo\nwörld\n", "héllo\nмир\n"),
            ("😀\nx\n", "😀\ny\n"),
            ("same", "same"),
            ("a\nb\nc\nd\ne\n", "e\nd\nc\nb\na\n"),
            ("x\ny\nz\n", ""),
        ];
        for (old, new) in cases {
            assert_eq!(apply_edits(old, &edits(old, new)), new, "{old:?} -> {new:?}");
        }
    }

    #[test]
    fn edits_touch_only_changed_lines() {
        let e = edits("keep\nold\nkeep\n", "keep\nnew\nkeep\n");
        assert_eq!(e, vec![TextEdit { start: 5, end: 9, text: "new\n".into() }]);
    }

    #[test]
    fn edit_offsets_are_utf16() {
        let e = edits("😀\nold\n", "😀\nnew\n");
        assert_eq!(e.len(), 1);
        assert_eq!((e[0].start, e[0].end), (3, 7));
    }

    #[test]
    fn the_diff_is_minimal_on_shuffles() {
        // Pseudo-random line shuffles: applying the edits always gives the new
        // text, and a one-line change stays one edit.
        let mut seed = 0x2545_F491_4F6C_DD1Du64;
        let mut next = move || {
            seed ^= seed << 13;
            seed ^= seed >> 7;
            seed ^= seed << 17;
            seed
        };
        for _ in 0..200 {
            let n = (next() % 30) as usize;
            let a: Vec<String> = (0..n).map(|_| format!("{}\n", next() % 5)).collect();
            let b: Vec<String> = (0..(next() % 30) as usize).map(|_| format!("{}\n", next() % 5)).collect();
            let (a, b) = (a.concat(), b.concat());
            assert_eq!(apply_edits(&a, &edits(&a, &b)), b);
        }
        let long: String = (0..500).map(|i| format!("line {i}\n")).collect();
        let changed = long.replace("line 250\n", "LINE\n");
        assert_eq!(edits(&long, &changed).len(), 1);
    }
}
