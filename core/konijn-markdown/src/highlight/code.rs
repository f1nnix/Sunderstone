//! The table-driven engine for C-like and scripting languages (Swift
//! `HighlightCode.swift`).

use std::sync::LazyLock;

use super::languages::Spec;
use super::*;

/// Shell words after which the next word is a command.
static SHELL_COMMAND_WORDS: LazyLock<WordTable> =
    LazyLock::new(|| WordTable::new(&["then", "do", "else", "elif", "time", "exec", "eval"], false));

/// End of a block comment starting at `from` with `depth` levels open, and
/// the depth still open at the end of the line (0 = closed).
fn block_comment_end(spec: &Spec, b: &[u16], from: usize, depth: u32) -> (usize, u32) {
    let Some((open, close)) = spec.block_comment else { return (b.len(), 0) };
    let mut i = from;
    let mut d = depth.max(1);
    while i < b.len() {
        if spec.nested_comments && open.matches(b, i) {
            d = d.saturating_add(1);
            i += open.count();
        } else if close.matches(b, i) {
            d -= 1;
            i += close.count();
            if d == 0 {
                return (i, 0);
            }
        } else {
            i += 1;
        }
    }
    (b.len(), d)
}

#[inline(always)]
fn line_comment_at(spec: &Spec, b: &[u16], i: usize) -> bool {
    for lc in &spec.line_comments {
        if lc.matches(b, i) {
            let is_hash = lc.c0 == ch::HASH && lc.c1 == 0;
            if !(is_hash && spec.hash_needs_space && i > 0 && !is_ws(b[i - 1])) {
                return true;
            }
        }
    }
    false
}

#[inline(always)]
fn block_comment_at(spec: &Spec, b: &[u16], i: usize) -> bool {
    spec.block_comment.is_some_and(|(open, _)| open.matches(b, i))
}

/// Rust char literal starting at `'`; `None` for a lifetime.
fn rust_char(b: &[u16], i: usize) -> Option<usize> {
    let n = b.len();
    if i + 2 >= n {
        return None;
    }
    if b[i + 1] == ch::BACKSLASH {
        let lim = (i + 14).min(n);
        return position(b, i + 3, lim, ch::APOS).map(|p| p + 1);
    }
    let (c, w) = scalar(b, i + 1);
    let k = i + 1 + w;
    if c != '\'' && k < n && b[k] == ch::APOS { Some(k + 1) } else { None }
}

pub(super) fn code(spec: &Spec, b: &[u16], st: &mut HighlightState, out: &mut Vec<HighlightToken>) {
    let n = b.len();
    let mut i = 0;
    match st.mode() {
        mode::BLOCK_COMMENT => {
            let (end, depth) = block_comment_end(spec, b, 0, st.arg());
            push(out, 0, end, TokenKind::Comment);
            if depth > 0 {
                st.set(mode::BLOCK_COMMENT, depth);
                return;
            }
            st.clear();
            i = end;
        }
        mode::TRIPLE => {
            let q = (st.arg() & 0xff) as u16;
            if let Some(end) = find_triple(b, 0, q) {
                push(out, 0, end, TokenKind::String);
                st.clear();
                i = end;
            } else {
                push(out, 0, n, TokenKind::String);
                return;
            }
        }
        mode::BACKTICK | mode::DQ => {
            let q = if st.mode() == mode::BACKTICK { ch::BACKTICK } else { ch::DQUOTE };
            if let Some(end) = find_quote(b, 0, q) {
                push(out, 0, end.min(n), TokenKind::String);
                st.clear();
                i = end.min(n);
            } else {
                push(out, 0, n, TokenKind::String);
                return;
            }
        }
        _ => st.clear(),
    }

    let first = skip_ws(b, 0);
    let mut pending: Option<TokenKind> = None;
    let mut prev: u16 = 0; // last significant code unit
    let mut cmd_pos = spec.shell;
    while i < n {
        let c = b[i];
        if is_ws(c) {
            i += 1;
            continue;
        }
        if line_comment_at(spec, b, i) {
            push(out, i, n, TokenKind::Comment);
            return;
        }
        if block_comment_at(spec, b, i) {
            let open = spec.block_comment.map_or(2, |(o, _)| o.count());
            let (end, depth) = block_comment_end(spec, b, i + open, 1);
            push(out, i, end, TokenKind::Comment);
            if depth > 0 {
                st.set(mode::BLOCK_COMMENT, depth);
                return;
            }
            i = end;
            continue;
        }
        // strings
        if spec.triple_quotes.contains(c) && at3(b, i, c, c, c) {
            if let Some(end) = find_triple(b, i + 3, c) {
                push(out, i, end, TokenKind::String);
                i = end;
            } else {
                push(out, i, n, TokenKind::String);
                st.set(mode::TRIPLE, c as u32);
                return;
            }
            prev = c;
            pending = None;
            cmd_pos = false;
            continue;
        }
        if c == ch::APOS && spec.rust {
            if let Some(end) = rust_char(b, i) {
                push(out, i, end, TokenKind::String);
                i = end;
                prev = c;
                continue;
            }
            if i + 1 < n && is_ident_start(b, i + 1, false) {
                let e = ident_end(b, i + 1, false, false);
                push(out, i, e, TokenKind::Attribute);
                i = e;
                prev = ch::LOWER_A;
                continue;
            }
        }
        if spec.quotes.contains(c) {
            if let Some(found) = find_quote(b, i + 1, c) {
                let end = found.min(n);
                push(out, i, end, TokenKind::String);
                i = end;
            } else {
                push(out, i, n, TokenKind::String);
                if c == ch::BACKTICK && spec.multiline_backtick {
                    st.set(mode::BACKTICK, 0);
                } else if c == ch::DQUOTE && spec.multiline_dq {
                    st.set(mode::DQ, 0);
                }
                return;
            }
            prev = c;
            pending = None;
            cmd_pos = false;
            continue;
        }
        // numbers
        let prev_unit = if i > 0 { b[i - 1] } else { ch::SPACE };
        let ident_before = is_alnum(prev_unit) || prev_unit == ch::UNDERSCORE;
        if !ident_before && (is_digit(c) || (c == ch::DOT && i + 1 < n && is_digit(b[i + 1]) && prev != ch::DOT)) {
            let end = number_end(b, i);
            push(out, i, end, TokenKind::Number);
            i = end;
            prev = ch::ZERO;
            cmd_pos = false;
            continue;
        }
        // attributes, preprocessor, variables
        if c == ch::AT
            && let Some(kind) = spec.at_kind
        {
            let s = if i + 1 < n && b[i + 1] == ch::AT { i + 2 } else { i + 1 };
            if s < n && is_ident_start(b, s, false) {
                let e = ident_end(b, s, false, false);
                push(out, i, e, kind);
                i = e;
                prev = ch::LOWER_A;
                continue;
            }
        }
        if c == ch::HASH
            && spec.rust
            && i + 1 < n
            && (b[i + 1] == ch::LBRACKET || (b[i + 1] == ch::BANG && i + 2 < n && b[i + 2] == ch::LBRACKET))
        {
            let mut depth = 0i64;
            let mut k = i;
            while k < n {
                if b[k] == ch::LBRACKET {
                    depth += 1;
                } else if b[k] == ch::RBRACKET {
                    depth -= 1;
                    if depth == 0 {
                        k += 1;
                        break;
                    }
                }
                k += 1;
            }
            k = k.min(n);
            push(out, i, k, TokenKind::Attribute);
            i = k;
            continue;
        }
        if c == ch::HASH && spec.preprocessor && i == first {
            let s = skip_ws(b, i + 1);
            let e = ident_end(b, s, false, false);
            push(out, i, e, TokenKind::Attribute);
            i = e;
            let t = skip_ws(b, i);
            if t < n
                && b[t] == ch::LT
                && let Some(p) = position(b, t, n, ch::GT)
            {
                push(out, t, p + 1, TokenKind::String);
                i = p + 1;
            }
            continue;
        }
        if c == ch::DOLLAR && spec.dollar_vars && i + 1 < n {
            let d = b[i + 1];
            let end = if d == ch::LBRACE {
                position(b, i, n, ch::RBRACE).map_or(n, |p| p + 1)
            } else if is_ident_start(b, i + 1, false) {
                ident_end(b, i + 1, false, false)
            } else if is_digit(d) || is_shell_special_var(d) {
                i + 2
            } else {
                i
            };
            if end > i {
                push(out, i, end, TokenKind::Property);
                i = end;
                prev = ch::LOWER_A;
                cmd_pos = false;
                continue;
            }
        }
        if spec.shell
            && c == ch::MINUS
            && (i == 0 || is_ws(b[i - 1]))
            && i + 1 < n
            && (is_alpha(b[i + 1]) || b[i + 1] == ch::MINUS)
        {
            let mut e = i + 1;
            while e < n && (is_alnum(b[e]) || b[e] == ch::MINUS || b[e] == ch::UNDERSCORE) {
                e += 1;
            }
            push(out, i, e, TokenKind::Attribute);
            i = e;
            prev = ch::LOWER_A;
            continue;
        }
        if spec.ruby_symbols
            && c == ch::COLON
            && i + 1 < n
            && !ident_before
            && prev_unit != ch::COLON
            && is_ident_start(b, i + 1, false)
        {
            let e = ident_end(b, i + 1, false, false);
            push(out, i, e, TokenKind::Constant);
            i = e;
            prev = ch::LOWER_A;
            continue;
        }
        // identifiers
        if is_ident_start(b, i, spec.ident_dollar) {
            let e = ident_end(b, i, spec.ident_dollar, spec.shell);
            let after = skip_ws(b, e);
            let next = if after < n { b[after] } else { 0 };
            if spec.rust
                && e + 1 < n
                && b[e] == ch::BANG
                && (b[e + 1] == ch::LPAREN || b[e + 1] == ch::LBRACKET || b[e + 1] == ch::LBRACE)
            {
                push(out, i, e + 1, TokenKind::Function);
                i = e + 1;
                prev = ch::BANG;
                continue;
            }
            if let Some(k) = classify_word(spec, b, i, e, next, prev, &mut pending, &mut cmd_pos) {
                push(out, i, e, k);
            }
            i = e;
            prev = ch::LOWER_A;
            continue;
        }
        if is_operator(c) {
            let mut e = i + 1;
            while e < n && is_operator(b[e]) && !line_comment_at(spec, b, e) && !block_comment_at(spec, b, e) {
                e += 1;
            }
            push(out, i, e, TokenKind::Operator);
            if spec.shell && (position(b, i, e, ch::PIPE).is_some() || position(b, i, e, ch::AMP).is_some()) {
                cmd_pos = true;
            }
            pending = None;
            prev = b[e - 1];
            i = e;
            continue;
        }
        if is_punctuation(c) {
            push(out, i, i + 1, TokenKind::Punctuation);
            if spec.shell && (c == ch::SEMICOLON || c == ch::LPAREN || c == ch::LBRACE) {
                cmd_pos = true;
            }
            pending = None;
            prev = c;
            i += 1;
            continue;
        }
        prev = c;
        i = next_char(b, i);
    }
}

/// `$@ $# $? $$ $! $* $-`.
#[inline(always)]
fn is_shell_special_var(c: u16) -> bool {
    matches!(c, ch::AT | ch::HASH | ch::QUESTION | ch::DOLLAR | ch::BANG | ch::STAR | ch::MINUS)
}

#[allow(clippy::too_many_arguments)]
fn classify_word(
    spec: &Spec,
    b: &[u16],
    start: usize,
    end: usize,
    next: u16,
    prev: u16,
    pending: &mut Option<TokenKind>,
    cmd_pos: &mut bool,
) -> Option<TokenKind> {
    let was_cmd = *cmd_pos;
    *cmd_pos = false;
    // Exact and (for case-insensitive languages) lowercased keys; None for
    // words that cannot be in any table.
    let exact = WordKey::new(b, start, end, false);
    let key = if spec.case_insensitive { WordKey::new(b, start, end, true) } else { exact };
    let is_keyword = key.is_some_and(|k| spec.keywords.contains(k));
    if let Some(k) = pending.take()
        && !is_keyword
    {
        return Some(k);
    }
    if is_keyword {
        if let Some(exact) = exact {
            if spec.fn_keywords.contains(exact) {
                *pending = Some(TokenKind::Function);
            } else if spec.type_keywords.contains(exact) {
                *pending = Some(TokenKind::Type);
            }
            if spec.shell && SHELL_COMMAND_WORDS.contains(exact) {
                *cmd_pos = true;
            }
        }
        return Some(TokenKind::Keyword);
    }
    if let Some(key) = key {
        if spec.constants.contains(key) {
            return Some(TokenKind::Constant);
        }
        if spec.types.contains(key) {
            return Some(TokenKind::Type);
        }
    }
    if spec.shell {
        if next == ch::EQ {
            *cmd_pos = was_cmd;
            return Some(TokenKind::Property);
        }
        return if was_cmd { Some(TokenKind::Function) } else { None };
    }
    let upper = starts_uppercase(b, start);
    if next == ch::LPAREN {
        return Some(if spec.cap_types && upper && prev != ch::DOT { TokenKind::Type } else { TokenKind::Function });
    }
    if prev == ch::DOT {
        return Some(TokenKind::Property);
    }
    if spec.cap_types && upper {
        return Some(if is_all_caps(b, start, end) { TokenKind::Constant } else { TokenKind::Type });
    }
    None
}

#[inline(always)]
fn starts_uppercase(b: &[u16], i: usize) -> bool {
    let c = b[i];
    if c < 0x80 {
        return c.wrapping_sub(0x41) < 26;
    }
    scalar(b, i).0.is_uppercase()
}

/// More than one character, all upper case, ASCII digits or `_`.
///
/// The old Rust code checked `word.len() > 1` in UTF-8 bytes, which made a
/// lone non-ASCII capital (`Ж`) a constant; counting characters makes it a
/// type, like `T`.
fn is_all_caps(b: &[u16], start: usize, end: usize) -> bool {
    let mut k = start;
    let mut chars = 0;
    while k < end {
        let c = b[k];
        if c < 0x80 {
            if !(c.wrapping_sub(0x41) < 26 || is_digit(c) || c == ch::UNDERSCORE) {
                return false;
            }
            k += 1;
        } else {
            let (s, w) = scalar(b, k);
            if !s.is_uppercase() {
                return false;
            }
            k += w;
        }
        chars += 1;
    }
    chars > 1
}
