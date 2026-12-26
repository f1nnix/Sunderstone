//! Blocks across notes (spec-editor.md "Outliner"): links to a block
//! (`[[note#^id]]`, Copy Block Link) and where they lead.
//!
//! A block's id is Obsidian's: ` ^id` at the end of its last own line (the
//! item's line or its last continuation line; a paragraph's last line). It
//! is written only when something links to the block.

use sunderstone_markdown::outline::{self, Outline};

use crate::capabilities::PlatformOp;
use crate::ids::NoteId;
use crate::model::Model;
use crate::paths::utf16_len;
use crate::{Out, attachments, notes, notices};

/// The lines (indices) of the block at `line`: an item's own lines, else
/// the paragraph's lines. `None` on a blank line or one of no block.
pub fn own_lines(doc: &sunderstone_markdown::Document, o: &Outline, line: usize) -> Option<std::ops::Range<usize>> {
    if let Some(i) = o.owner(line) {
        let it = &o.items[i];
        if line < it.content_end || line == it.line {
            return Some(it.line..it.content_end);
        }
    }
    use sunderstone_markdown::LineKind;
    let para = |l: usize| matches!(doc.lines[l].kind, LineKind::Paragraph) && doc.lines[l].indent_level == 0 && doc.lines[l].quote.is_none();
    if !para(line) {
        return (!matches!(doc.lines[line].kind, LineKind::Blank)).then_some(line..line + 1);
    }
    let mut start = line;
    while start > 0 && para(start - 1) {
        start -= 1;
    }
    let mut end = line + 1;
    while end < doc.lines.len() && para(end) {
        end += 1;
    }
    Some(start..end)
}

/// The `^id` at the end of `line`, if any.
pub fn id_of(line: &str) -> Option<&str> {
    let (_, id) = line.trim_end().rsplit_once(" ^")?;
    (!id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '-')).then_some(id)
}

/// The line of block `id` in `text` (its first own line), if it has it.
pub fn find_id(text: &str, id: &str) -> Option<usize> {
    let want = id.trim().trim_start_matches('^').to_lowercase();
    let doc = sunderstone_markdown::parse(text);
    let units: Vec<u16> = text.encode_utf16().collect();
    let o = Outline::new(&doc, &units);
    let lines: Vec<&str> = text.split('\n').collect();
    let at = lines.iter().position(|l| id_of(l).is_some_and(|i| i.to_lowercase() == want))?;
    Some(o.owner(at).map(|i| o.items[i].line).filter(|&l| l <= at).unwrap_or_else(|| own_lines(&doc, &o, at).map_or(at, |r| r.start)))
}

/// A new id no line of `text` has: six letters and digits, from `seed`.
fn new_id(text: &str, mut seed: u64) -> String {
    const ABC: &[u8] = b"abcdefghijklmnopqrstuvwxyz0123456789";
    loop {
        // splitmix64: a well-spread id from a serial.
        seed = seed.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = seed;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^= z >> 31;
        let id: String = (0..6).map(|k| ABC[((z >> (k * 6)) % 36) as usize] as char).collect();
        if !text.contains(&format!("^{id}")) {
            return id;
        }
    }
}

/// Copy Block Link: the link to the block at byte `head` of note `note`
/// (`base` its text, `path` its path) goes to the clipboard; the block
/// gets an id first if it has none.
pub fn copy_link(model: &mut Model, note: NoteId, base: &str, path: &str, head: usize, out: &mut Out) {
    let doc = sunderstone_markdown::parse(base);
    let units: Vec<u16> = base.encode_utf16().collect();
    let o = Outline::new(&doc, &units);
    let at = utf16_len(&base[..head.min(base.len())]);
    let line = doc.lines.iter().position(|l| l.range.end >= at).unwrap_or(doc.lines.len() - 1);
    let Some(own) = own_lines(&doc, &o, line).or_else(|| o.at_or_above(line).map(|i| o.items[i].line..o.items[i].content_end)) else {
        notices::show(model, "Put the caret in a block to copy its link", out);
        return;
    };
    let last = &doc.lines[own.end - 1];
    let last_text = &base[outline::byte_of(base, last.range.start)..outline::byte_of(base, last.range.end)];
    let id = match id_of(last_text) {
        Some(id) => id.to_string(),
        None => {
            let id = new_id(base, model.ids.serial() ^ (at as u64) << 20);
            let end = outline::byte_of(base, last.range.end);
            let cut = base[..end].trim_end_matches([' ', '\t']).len();
            let edited = format!("{} ^{id}{}", &base[..cut], &base[end..]);
            if !notes::edit_from(model, note, base, edited, None, out) {
                notices::show(model, "The note changed meanwhile: try again", out);
                return;
            }
            id
        }
    };
    let Some(index) = model.vault.as_ref().map(|v| v.index.clone()) else { return };
    let page = attachments::link_text(&index, path);
    let link = format!("{}#^{id}]]", page.trim_end_matches("]]"));
    notices::show(model, &format!("Copied {link}"), out);
    out.platform(PlatformOp::WriteClipboard(link));
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn ids_are_found_on_a_blocks_last_own_line() {
        let t = "- a\n  more ^x1\n\t- b ^b-2\npara\nlast ^p\n";
        assert_eq!(find_id(t, "x1"), Some(0));
        assert_eq!(find_id(t, "^B-2"), Some(2));
        assert_eq!(find_id(t, "p"), Some(3));
        assert_eq!(find_id(t, "nope"), None);
        assert_eq!(id_of("text ^abc "), Some("abc"));
        assert_eq!(id_of("x^abc"), None);
        assert_eq!(id_of("a ^"), None);
    }

    #[test]
    fn new_ids_are_new() {
        let a = new_id("", 1);
        assert_eq!(a.len(), 6);
        assert_ne!(new_id(&format!("x ^{a}"), 1), a);
    }
}
