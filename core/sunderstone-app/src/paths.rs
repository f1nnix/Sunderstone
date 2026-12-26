//! Vault-relative paths: `/`-separated, no leading or trailing `/`, the
//! root itself is `""`. The core keeps these everywhere and joins them with
//! the vault's root only to talk to the runtime.

/// The extension of notes (Swift `noteExtension`).
pub const NOTE_EXT: &str = "md";

/// `root/rel` (`root` for an empty `rel`).
pub fn join(root: &str, rel: &str) -> String {
    let root = root.trim_end_matches('/');
    if rel.is_empty() {
        if root.is_empty() { "/".into() } else { root.into() }
    } else {
        format!("{root}/{rel}")
    }
}

/// `path` relative to `root`: an absolute path inside the root, or a path
/// that is relative already. `None` for absolute paths elsewhere and for
/// anything with `..` in it.
pub fn to_rel(root: &str, path: &str) -> Option<String> {
    let root = root.trim_end_matches('/');
    let rel = if path.starts_with('/') {
        if path.trim_end_matches('/') == root {
            ""
        } else {
            path.strip_prefix(root)?.strip_prefix('/')?
        }
    } else {
        path
    };
    let rel = rel.trim_matches('/');
    if rel.split('/').any(|c| c == ".." || c == ".") {
        return None;
    }
    Some(rel.to_string())
}

/// The folder `rel` is in (`""` at the top).
pub fn parent(rel: &str) -> &str {
    rel.rfind('/').map(|i| &rel[..i]).unwrap_or("")
}

/// The last component.
pub fn file_name(rel: &str) -> &str {
    rel.rfind('/').map(|i| &rel[i + 1..]).unwrap_or(rel)
}

/// A file name's extension, as `URL.pathExtension` gives it: after the last
/// `.`, unless that dot starts the name.
pub fn extension(name: &str) -> &str {
    match name.rfind('.') {
        Some(0) | None => "",
        Some(i) => &name[i + 1..],
    }
}

/// A file name without its extension.
pub fn stem(name: &str) -> &str {
    match name.rfind('.') {
        Some(0) | None => name,
        Some(i) => &name[..i],
    }
}

/// A note's file (`.md`, any case).
pub fn is_note(name: &str) -> bool {
    extension(name).eq_ignore_ascii_case(NOTE_EXT)
}

/// Names the vault never shows or indexes (Swift `isHidden`).
pub fn is_hidden(name: &str) -> bool {
    name.starts_with('.') || name == "node_modules"
}

/// Some component of `rel` is hidden.
pub fn has_hidden_component(rel: &str) -> bool {
    rel.split('/').any(is_hidden)
}

/// `path` is `dir` or inside it.
pub fn is_under(path: &str, dir: &str) -> bool {
    path == dir || dir.is_empty() || (path.len() > dir.len() && path.starts_with(dir) && path.as_bytes()[dir.len()] == b'/')
}

/// Where `path` is after `from` moved to `to` (`None`: not affected).
pub fn remap(path: &str, from: &str, to: &str) -> Option<String> {
    if path == from {
        Some(to.to_string())
    } else if !from.is_empty() && is_under(path, from) {
        Some(format!("{to}{}", &path[from.len()..]))
    } else {
        None
    }
}

/// A user's name for a file or folder, made safe (Swift `sanitize`): trimmed,
/// `/`, `\` and `:` become `-`, and dots at the ends go.
pub fn sanitize(name: &str) -> String {
    let s: String = name.trim().chars().map(|c| if matches!(c, '/' | '\\' | ':') { '-' } else { c }).collect();
    s.trim_matches('.').to_string()
}

/// How the sidebar and tabs name an item: a note without `.md`, a folder as is.
pub fn display_name(rel: &str, folder: bool) -> &str {
    let name = file_name(rel);
    if folder || !is_note(name) { name } else { stem(name) }
}

/// UTF-16 length of a string.
pub fn utf16_len(s: &str) -> usize {
    s.chars().map(char::len_utf16).sum()
}

/// The byte offset of UTF-16 offset `at` (inside a character: its start;
/// past the end: the end).
pub fn byte_at_utf16(text: &str, at: u32) -> usize {
    let mut units = 0u32;
    for (i, c) in text.char_indices() {
        let next = units + c.len_utf16() as u32;
        if next > at {
            return i;
        }
        units = next;
    }
    text.len()
}

/// A `file://` URL for an absolute path (what `PlatformOp::OpenUrl` opens
/// in the file's default app).
pub fn file_url(path: &str) -> String {
    let mut out = String::from("file://");
    for b in path.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'/' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

/// `s` as a URL's query value: every byte but the unreserved ones
/// (letters, digits, `-_.~`) percent-encoded.
pub fn percent_encode(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => out.push(b as char),
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

/// Percent-decoding for URL parts (`+` stays unless `plus` says it is a space).
pub fn percent_decode(s: &str, plus: bool) -> String {
    let bytes = s.as_bytes();
    let mut out = Vec::with_capacity(bytes.len());
    let mut i = 0;
    while i < bytes.len() {
        match bytes[i] {
            b'%' if i + 2 < bytes.len() => {
                let hex = |b: u8| (b as char).to_digit(16);
                match (hex(bytes[i + 1]), hex(bytes[i + 2])) {
                    (Some(h), Some(l)) => {
                        out.push((h * 16 + l) as u8);
                        i += 3;
                        continue;
                    }
                    _ => out.push(b'%'),
                }
            }
            b'+' if plus => out.push(b' '),
            b => out.push(b),
        }
        i += 1;
    }
    String::from_utf8_lossy(&out).into_owned()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn joins_and_relativizes() {
        assert_eq!(join("/v", "a/b.md"), "/v/a/b.md");
        assert_eq!(join("/v/", ""), "/v");
        assert_eq!(to_rel("/v", "/v/a/b.md").as_deref(), Some("a/b.md"));
        assert_eq!(to_rel("/v", "/v").as_deref(), Some(""));
        assert_eq!(to_rel("/v", "/vault/a.md"), None);
        assert_eq!(to_rel("/v", "/w/a.md"), None);
        assert_eq!(to_rel("/v", "a/../b.md"), None);
        assert_eq!(to_rel("/v", "a/b.md").as_deref(), Some("a/b.md"));
    }

    #[test]
    fn names() {
        assert_eq!(parent("a/b/c.md"), "a/b");
        assert_eq!(parent("c.md"), "");
        assert_eq!(file_name("a/b/c.md"), "c.md");
        assert_eq!(stem("c.d.md"), "c.d");
        assert_eq!(extension("c.d.MD"), "MD");
        assert_eq!(extension(".hidden"), "");
        assert!(is_note("x.Md"));
        assert!(!is_note("x.png"));
        assert_eq!(display_name("F/Note.md", false), "Note");
        assert_eq!(display_name("F/a.b", true), "a.b");
    }

    #[test]
    fn under_and_remap() {
        assert!(is_under("a/b.md", "a"));
        assert!(!is_under("ab/b.md", "a"));
        assert!(is_under("a", "a"));
        assert_eq!(remap("F/c.md", "F", "G").as_deref(), Some("G/c.md"));
        assert_eq!(remap("F.md", "F", "G"), None);
        assert_eq!(remap("a.md", "a.md", "b.md").as_deref(), Some("b.md"));
    }

    #[test]
    fn sanitizes_like_swift() {
        assert_eq!(sanitize("New: name"), "New- name");
        assert_eq!(sanitize("  a/b\\c  "), "a-b-c");
        assert_eq!(sanitize("..x.."), "x");
        assert_eq!(sanitize("   "), "");
    }

    #[test]
    fn file_urls_are_encoded() {
        assert_eq!(file_url("/v/My Files/ä.pdf"), "file:///v/My%20Files/%C3%A4.pdf");
        assert_eq!(percent_decode(&file_url("/a b/#c?.png")[7..], false), "/a b/#c?.png");
    }

    #[test]
    fn decodes_percent() {
        assert_eq!(percent_encode("/a b/Ё&q=1"), "%2Fa%20b%2F%D0%81%26q%3D1");
        assert_eq!(percent_decode(&percent_encode("@\"Мой план.md\" "), false), "@\"Мой план.md\" ");
        assert_eq!(percent_decode("a%20b+c", true), "a b c");
        assert_eq!(percent_decode("a%2", false), "a%2");
        assert_eq!(percent_decode("%zz", false), "%zz");
    }
}
