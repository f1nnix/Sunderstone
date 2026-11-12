//! Reconciling the editor's text with changes made on disk.
//!
//! `base` is the last text the editor and the file agreed on, `ours` is the
//! editor's current text and `theirs` is what is on disk now. Changes on
//! different lines merge automatically (three-way merge, as in git); edits
//! to the same lines are a conflict.

use std::ops::Range;

use similar::{DiffOp, TextDiff};

#[derive(Debug, PartialEq, Eq)]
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

pub fn reconcile(base: &str, ours: &str, theirs: &str) -> Reconcile {
    if theirs == ours || theirs == base {
        return Reconcile::Nothing;
    }
    if ours == base {
        return Reconcile::TakeTheirs;
    }
    match diffy::merge(base, ours, theirs) {
        Ok(merged) if merged == ours => Reconcile::Nothing,
        Ok(merged) => Reconcile::Merged(merged),
        Err(_) => Reconcile::Conflict,
    }
}

/// Edits (byte ranges in `old`) that turn `old` into `new`, one per changed
/// group of lines. Applying them instead of replacing the whole text keeps
/// the caret, scroll position and undo history meaningful.
pub fn edits(old: &str, new: &str) -> Vec<(Range<usize>, String)> {
    let diff = TextDiff::from_lines(old, new);
    // The same tokens `from_lines` diffs: lines including their newline.
    let old_lines: Vec<&str> = old.split_inclusive('\n').collect();
    let new_lines: Vec<&str> = new.split_inclusive('\n').collect();
    let offsets = |lines: &[&str]| {
        let mut acc = Vec::with_capacity(lines.len() + 1);
        let mut total = 0;
        acc.push(0);
        for line in lines {
            total += line.len();
            acc.push(total);
        }
        acc
    };
    let old_at = offsets(&old_lines);
    let new_at = offsets(&new_lines);
    let mut out = Vec::new();
    for op in diff.ops() {
        let (old_range, new_range) = match *op {
            DiffOp::Equal { .. } => continue,
            DiffOp::Delete { old_index, old_len, new_index } => (old_index..old_index + old_len, new_index..new_index),
            DiffOp::Insert { old_index, new_index, new_len } => (old_index..old_index, new_index..new_index + new_len),
            DiffOp::Replace { old_index, old_len, new_index, new_len } => {
                (old_index..old_index + old_len, new_index..new_index + new_len)
            }
        };
        let bytes = old_at[old_range.start]..old_at[old_range.end];
        let text = new[new_at[new_range.start]..new_at[new_range.end]].to_string();
        out.push((bytes, text));
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn apply(old: &str, edits: &[(Range<usize>, String)]) -> String {
        let mut s = old.to_string();
        for (r, t) in edits.iter().rev() {
            s.replace_range(r.clone(), t);
        }
        s
    }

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
    fn edits_reproduce_new_text() {
        let cases = [
            ("", "new\n"),
            ("a\nb\nc\n", "a\nB\nc\n"),
            ("a\nb\nc\n", "a\nc\n"),
            ("a\nb", "a\nb\nc"),
            ("héllo\nwörld\n", "héllo\nмир\n"),
            ("same", "same"),
        ];
        for (old, new) in cases {
            assert_eq!(apply(old, &edits(old, new)), new, "{old:?} -> {new:?}");
        }
    }

    #[test]
    fn edits_touch_only_changed_lines() {
        let e = edits("keep\nold\nkeep\n", "keep\nnew\nkeep\n");
        assert_eq!(e, vec![(5..9, "new\n".to_string())]);
    }
}
