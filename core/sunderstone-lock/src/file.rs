//! A private note's file: its front matter, and one code block with the
//! rest, encrypted.

const BEGIN: &str = "-----BEGIN AGE ENCRYPTED FILE-----";
const END: &str = "-----END AGE ENCRYPTED FILE-----";

/// The halves of a private note's text (`\n` line ends).
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub struct Parts<'a> {
    /// The front matter with its `---` lines, or nothing.
    pub front: &'a str,
    /// The armoured lines, `BEGIN` to `END`.
    pub block: &'a str,
}

/// The front matter of `text` with both its fences and the line break after
/// the second, or nothing. As the Markdown parser has it.
pub fn front(text: &str) -> &str {
    let mut at = 0;
    for (n, line) in text.split_inclusive('\n').enumerate() {
        at += line.len();
        let bare = line.trim_end();
        if n == 0 {
            if bare != "---" || !line.ends_with('\n') {
                return "";
            }
        } else if bare == "---" || bare == "..." {
            return &text[..at];
        }
    }
    ""
}

/// The halves of `text` if it's a private note: under the front matter one
/// age file and nothing else, in a code block or bare. A note that only
/// quotes an age file among other text isn't one.
pub fn parts(text: &str) -> Option<Parts<'_>> {
    let front = front(text);
    let rest = text[front.len()..].trim();
    let block = match rest.strip_prefix("```") {
        Some(r) => {
            let (info, r) = r.split_once('\n')?;
            if info.contains('`') {
                return None;
            }
            r.strip_suffix("```")?.trim()
        }
        None => rest,
    };
    let inside = block.strip_prefix(BEGIN)?.strip_suffix(END)?;
    // Another one after it, or a fence between them.
    if !inside.starts_with('\n') || !inside.ends_with('\n') || inside.contains(['-', '`', ' ']) {
        return None;
    }
    Some(Parts { front, block })
}

/// The text of a private note's file. In a code block other programs show
/// it as it is instead of looking for Markdown in it.
pub fn compose(front: &str, block: &str) -> String {
    let gap = match front {
        "" => "",
        f if f.ends_with('\n') => "\n",
        _ => "\n\n",
    };
    format!("{front}{gap}```age\n{}\n```\n", block.trim())
}
