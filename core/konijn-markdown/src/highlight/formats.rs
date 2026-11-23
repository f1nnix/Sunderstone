//! Dedicated scanners for data and markup formats: JSON, YAML, TOML,
//! HTML/XML, CSS/SCSS, Markdown and diffs (Swift `HighlightFormats.swift`).

use std::sync::LazyLock;

use super::*;

// ----- JSON ---------------------------------------------------------------------

static JSON_CONSTANTS: LazyLock<WordTable> = LazyLock::new(|| WordTable::new(&["true", "false", "null"], false));

pub(super) fn json(b: &[u16], out: &mut Vec<HighlightToken>) {
    let n = b.len();
    let mut i = 0;
    while i < n {
        let c = b[i];
        if is_ws(c) {
            i += 1;
        } else if at2(b, i, ch::SLASH, ch::SLASH) {
            push(out, i, n, TokenKind::Comment);
            return;
        } else if c == ch::DQUOTE {
            let end = find_quote(b, i + 1, ch::DQUOTE).unwrap_or(n).min(n);
            let after = skip_ws(b, end);
            push(out, i, end, if after < n && b[after] == ch::COLON { TokenKind::Property } else { TokenKind::String });
            i = end;
        } else if is_digit(c) || (c == ch::MINUS && i + 1 < n && is_digit(b[i + 1])) {
            let end = number_end(b, if c == ch::MINUS { i + 1 } else { i });
            push(out, i, end, TokenKind::Number);
            i = end;
        } else if is_alpha(c) {
            let e = ident_end(b, i, false, false);
            if WordKey::new(b, i, e, false).is_some_and(|w| JSON_CONSTANTS.contains(w)) {
                push(out, i, e, TokenKind::Constant);
            }
            i = e;
        } else if matches!(c, ch::LBRACE | ch::RBRACE | ch::LBRACKET | ch::RBRACKET | ch::COMMA | ch::COLON) {
            push(out, i, i + 1, TokenKind::Punctuation);
            i += 1;
        } else {
            i = next_char(b, i);
        }
    }
}

// ----- YAML ---------------------------------------------------------------------

static YAML_CONSTANTS: LazyLock<WordTable> =
    LazyLock::new(|| WordTable::new(&["true", "false", "null", "yes", "no", "on", "off", "~"], false));
static YAML_NUMBER_WORDS: LazyLock<WordTable> = LazyLock::new(|| WordTable::new(&[".inf", "-.inf", ".nan"], false));

fn yaml_scalar_kind(b: &[u16], start: usize, end: usize) -> Option<TokenKind> {
    let lower = WordKey::new(b, start, end, true);
    if lower.is_some_and(|l| YAML_CONSTANTS.contains(l)) {
        return Some(TokenKind::Constant);
    }
    let mut s = start;
    if b[s] == ch::MINUS || b[s] == ch::PLUS {
        s += 1;
    }
    let mut numeric = s < end && is_digit(b[s]);
    let mut k = s;
    while numeric && k < end {
        let c = b[k];
        numeric = if is_alpha(c) {
            is_number_letter(c)
        } else {
            is_digit(c) || c == ch::MINUS || c == ch::COLON || c == ch::DOT || c == ch::UNDERSCORE || c == ch::PLUS
        };
        k += 1;
    }
    if numeric {
        return Some(TokenKind::Number);
    }
    if lower.is_some_and(|l| YAML_NUMBER_WORDS.contains(l)) {
        return Some(TokenKind::Number);
    }
    None
}

/// Letters allowed in a YAML number: `eExXabcdefABCDEFTZo`.
#[inline(always)]
fn is_number_letter(c: u16) -> bool {
    is_hex_digit(c) || c == ch::LOWER_X || c == ch::UPPER_X || c == 0x54 /* T */ || c == 0x5A /* Z */ || c == ch::LOWER_O
}

/// Tokens of a YAML / TOML value starting at `from`.
fn data_value(b: &[u16], from: usize, toml: bool, st: &mut HighlightState, out: &mut Vec<HighlightToken>) {
    let n = b.len();
    let mut i = from;
    while i < n {
        let c = b[i];
        if is_ws(c) {
            i += 1;
            continue;
        }
        if c == ch::HASH && (i == 0 || is_ws(b[i - 1]) || toml) {
            push(out, i, n, TokenKind::Comment);
            return;
        }
        if toml && (c == ch::DQUOTE || c == ch::APOS) && at3(b, i, c, c, c) {
            if let Some(end) = find_triple(b, i + 3, c) {
                push(out, i, end, TokenKind::String);
                i = end;
            } else {
                push(out, i, n, TokenKind::String);
                st.set(mode::TRIPLE, c as u32);
                return;
            }
            continue;
        }
        if c == ch::DQUOTE || c == ch::APOS {
            let end = if c == ch::APOS {
                position(b, i + 1, n, ch::APOS).map_or(n, |p| p + 1)
            } else {
                find_quote(b, i + 1, ch::DQUOTE).unwrap_or(n).min(n)
            };
            push(out, i, end, TokenKind::String);
            i = end;
            continue;
        }
        if matches!(c, ch::LBRACKET | ch::RBRACKET | ch::LBRACE | ch::RBRACE | ch::COMMA) {
            push(out, i, i + 1, TokenKind::Punctuation);
            i += 1;
            continue;
        }
        if c == ch::EQ || ((c == ch::PIPE || c == ch::GT) && !toml) {
            push(out, i, i + 1, TokenKind::Operator);
            i += 1;
            continue;
        }
        if !toml && (c == ch::AMP || c == ch::STAR) && i + 1 < n && !is_ws(b[i + 1]) {
            let mut e = i + 1;
            while e < n && !is_ws(b[e]) && b[e] != ch::COMMA && b[e] != ch::RBRACKET && b[e] != ch::RBRACE {
                e += 1;
            }
            push(out, i, e, TokenKind::Attribute);
            i = e;
            continue;
        }
        if !toml && c == ch::BANG {
            let mut e = i + 1;
            while e < n && !is_ws(b[e]) {
                e += 1;
            }
            push(out, i, e, TokenKind::Type);
            i = e;
            continue;
        }
        // plain word
        let mut e = i;
        while e < n && !is_ws(b[e]) && !is_plain_word_stop(b[e]) {
            e = next_char(b, e);
        }
        if e == i {
            i = next_char(b, i);
            continue;
        }
        let after = skip_ws(b, e);
        let next = if after < n { Some(b[after]) } else { None };
        if toml && next == Some(ch::EQ) {
            push(out, i, e, TokenKind::Property);
        } else if !toml && b[e - 1] == ch::COLON && e - i > 1 {
            push(out, i, e - 1, TokenKind::Property);
            push(out, e - 1, e, TokenKind::Punctuation);
        } else if let Some(k) = yaml_scalar_kind(b, i, e) {
            push(out, i, e, k);
        }
        i = e;
    }
}

#[inline(always)]
fn is_plain_word_stop(c: u16) -> bool {
    matches!(c, ch::COMMA | ch::RBRACKET | ch::RBRACE | ch::EQ | ch::LBRACKET | ch::LBRACE)
}

pub(super) fn yaml(b: &[u16], out: &mut Vec<HighlightToken>) {
    let n = b.len();
    let ws = skip_ws(b, 0);
    if ws == n {
        return;
    }
    if b[ws] == ch::HASH {
        push(out, ws, n, TokenKind::Comment);
        return;
    }
    let t = trim_end(b, ws, n);
    if t - ws == 3 && (at3(b, ws, ch::MINUS, ch::MINUS, ch::MINUS) || at3(b, ws, ch::DOT, ch::DOT, ch::DOT)) {
        push(out, ws, ws + 3, TokenKind::Punctuation);
        return;
    }
    let mut i = ws;
    while i < n && b[i] == ch::MINUS && (i + 1 == n || is_ws(b[i + 1])) {
        push(out, i, i + 1, TokenKind::Punctuation);
        i = skip_ws(b, i + 1);
    }
    if i < n {
        // key: (end, colon)
        let mut key: Option<(usize, usize)> = None;
        if b[i] == ch::DQUOTE || b[i] == ch::APOS {
            if let Some(found) = find_quote(b, i + 1, b[i]) {
                let end = found.min(n);
                let k = skip_ws(b, end);
                if k < n && b[k] == ch::COLON && (k + 1 == n || is_ws(b[k + 1])) {
                    key = Some((end, k));
                }
            }
        } else if !is_flow_start(b[i]) {
            let mut k = i;
            while k < n {
                if b[k] == ch::COLON && (k + 1 == n || is_ws(b[k + 1])) {
                    let mut ke = k;
                    while ke > i && is_ws(b[ke - 1]) {
                        ke -= 1;
                    }
                    key = Some((ke, k));
                    break;
                }
                if b[k] == ch::HASH && k > i && is_ws(b[k - 1]) {
                    break;
                }
                k += 1;
            }
        }
        if let Some((end, colon)) = key {
            push(out, i, end, TokenKind::Property);
            push(out, colon, colon + 1, TokenKind::Punctuation);
            i = colon + 1;
        }
    }
    let mut st = HighlightState::default();
    data_value(b, i, false, &mut st, out);
}

/// `[ { & * ! | >`: a value, not a key, starts here.
#[inline(always)]
fn is_flow_start(c: u16) -> bool {
    matches!(c, ch::LBRACKET | ch::LBRACE | ch::AMP | ch::STAR | ch::BANG | ch::PIPE | ch::GT)
}

// ----- TOML ---------------------------------------------------------------------

pub(super) fn toml(b: &[u16], st: &mut HighlightState, out: &mut Vec<HighlightToken>) {
    let n = b.len();
    let mut i = 0;
    if st.mode() == mode::TRIPLE {
        let q = (st.arg() & 0xff) as u16;
        if let Some(end) = find_triple(b, 0, q) {
            push(out, 0, end, TokenKind::String);
            st.clear();
            i = end;
        } else {
            push(out, 0, n, TokenKind::String);
            return;
        }
    } else {
        st.clear();
    }
    i = skip_ws(b, i);
    if i < n && b[i] == ch::LBRACKET && st.mode() == mode::NORMAL && out.is_empty() {
        let double = i + 1 < n && b[i + 1] == ch::LBRACKET;
        let open = if double { 2 } else { 1 };
        let pat: &[u16] = if double { &[ch::RBRACKET, ch::RBRACKET] } else { &[ch::RBRACKET] };
        let close = find_str(b, i + open, pat).unwrap_or(n);
        push(out, i, i + open, TokenKind::Punctuation);
        push(out, i + open, close, TokenKind::Type);
        let after = (close + open).min(n);
        push(out, close, after, TokenKind::Punctuation);
        data_value(b, after, true, st, out);
        return;
    }
    data_value(b, i, true, st, out);
}

// ----- HTML / XML ---------------------------------------------------------------

const COMMENT_OPEN: [u16; 4] = [ch::LT, ch::BANG, ch::MINUS, ch::MINUS];
const COMMENT_CLOSE: [u16; 3] = [ch::MINUS, ch::MINUS, ch::GT];

pub(super) fn markup(b: &[u16], st: &mut HighlightState, out: &mut Vec<HighlightToken>) {
    let n = b.len();
    let mut i = 0;
    if st.mode() == mode::HTML_COMMENT {
        if let Some(p) = find_str(b, 0, &COMMENT_CLOSE) {
            push(out, 0, p + 3, TokenKind::Comment);
            i = p + 3;
            st.clear();
        } else {
            push(out, 0, n, TokenKind::Comment);
            return;
        }
    }
    let mut in_tag = st.mode() == mode::HTML_TAG;
    st.clear();
    while i < n {
        let c = b[i];
        if in_tag {
            if is_ws(c) {
                i += 1;
            } else if at2(b, i, ch::SLASH, ch::GT) || at2(b, i, ch::QUESTION, ch::GT) {
                push(out, i, i + 2, TokenKind::Punctuation);
                in_tag = false;
                i += 2;
            } else if c == ch::GT {
                push(out, i, i + 1, TokenKind::Punctuation);
                in_tag = false;
                i += 1;
            } else if c == ch::DQUOTE || c == ch::APOS {
                let end = position(b, i + 1, n, c).map_or(n, |p| p + 1);
                push(out, i, end, TokenKind::String);
                i = end;
            } else if c == ch::EQ {
                push(out, i, i + 1, TokenKind::Operator);
                i += 1;
            } else {
                let mut e = i;
                while e < n && !is_ws(b[e]) && !is_attribute_stop(b[e]) {
                    e = next_char(b, e);
                }
                if e == i {
                    e = next_char(b, i);
                }
                push(out, i, e, TokenKind::Attribute);
                i = e;
            }
            continue;
        }
        if starts(b, i, &COMMENT_OPEN) {
            if let Some(p) = find_str(b, i + 4, &COMMENT_CLOSE) {
                push(out, i, p + 3, TokenKind::Comment);
                i = p + 3;
            } else {
                push(out, i, n, TokenKind::Comment);
                st.set(mode::HTML_COMMENT, 0);
                return;
            }
            continue;
        }
        if c == ch::LT && i + 1 < n {
            let d = b[i + 1];
            let special = d == ch::SLASH || d == ch::BANG || d == ch::QUESTION;
            let open = if special { 2 } else { 1 };
            let name_start = i + open;
            if name_start < n && is_alpha(b[name_start]) {
                let mut e = name_start;
                while e < n
                    && (is_alnum(b[e]) || b[e] == ch::COLON || b[e] == ch::UNDERSCORE || b[e] == ch::DOT || b[e] == ch::MINUS)
                {
                    e += 1;
                }
                push(out, i, i + open, TokenKind::Punctuation);
                push(
                    out,
                    name_start,
                    e,
                    if d == ch::BANG || d == ch::QUESTION { TokenKind::Keyword } else { TokenKind::Tag },
                );
                in_tag = true;
                i = e;
                continue;
            }
        }
        if c == ch::AMP
            && let Some(p) = position(b, i, (i + 12).min(n), ch::SEMICOLON)
            && p - i > 1
            && is_entity_body(b, i + 1, p)
        {
            push(out, i, p + 1, TokenKind::Constant);
            i = p + 1;
            continue;
        }
        i = next_char(b, i);
    }
    if in_tag {
        st.set(mode::HTML_TAG, 0);
    }
}

#[inline(always)]
fn is_attribute_stop(c: u16) -> bool {
    matches!(c, ch::EQ | ch::GT | ch::SLASH | ch::DQUOTE | ch::APOS)
}

fn is_entity_body(b: &[u16], from: usize, to: usize) -> bool {
    b[from..to].iter().all(|&c| is_alnum(c) || c == ch::HASH)
}

// ----- CSS / SCSS ---------------------------------------------------------------

const IMPORTANT: [u16; 9] = [0x69, 0x6D, 0x70, 0x6F, 0x72, 0x74, 0x61, 0x6E, 0x74]; // "important"
const CSS_COMMENT_CLOSE: [u16; 2] = [ch::STAR, ch::SLASH];

pub(super) fn css(b: &[u16], scss: bool, st: &mut HighlightState, out: &mut Vec<HighlightToken>) {
    let n = b.len();
    let mut i = 0;
    if st.mode() == mode::BLOCK_COMMENT {
        if let Some(p) = find_str(b, 0, &CSS_COMMENT_CLOSE) {
            push(out, 0, p + 2, TokenKind::Comment);
            i = p + 2;
            st.clear();
        } else {
            push(out, 0, n, TokenKind::Comment);
            return;
        }
    }
    st.clear();
    let t = trim_end(b, 0, n);
    let mut decl = !(t > 0 && (b[t - 1] == ch::LBRACE || b[t - 1] == ch::COMMA)) && position(b, 0, t, ch::COLON).is_some();
    while i < n {
        let c = b[i];
        if is_ws(c) {
            i += 1;
            continue;
        }
        if at2(b, i, ch::SLASH, ch::STAR) {
            if let Some(p) = find_str(b, i + 2, &CSS_COMMENT_CLOSE) {
                push(out, i, p + 2, TokenKind::Comment);
                i = p + 2;
            } else {
                push(out, i, n, TokenKind::Comment);
                st.set(mode::BLOCK_COMMENT, 1);
                return;
            }
            continue;
        }
        if scss && at2(b, i, ch::SLASH, ch::SLASH) {
            push(out, i, n, TokenKind::Comment);
            return;
        }
        if c == ch::DQUOTE || c == ch::APOS {
            let end = find_quote(b, i + 1, c).unwrap_or(n).min(n);
            push(out, i, end, TokenKind::String);
            i = end;
            continue;
        }
        if c == ch::AT && i + 1 < n && is_alpha(b[i + 1]) {
            let e = ident_end(b, i + 1, false, true);
            push(out, i, e, TokenKind::Keyword);
            i = e;
            continue;
        }
        if c == ch::BANG {
            // The old Rust code skipped Unicode whitespace to find
            // `important` but only ASCII whitespace to place the token's end;
            // here both use the former, so the token always ends right after
            // `important`.
            let s = trim_start(b, i + 1, n);
            if starts(b, s, &IMPORTANT) {
                push(out, i, s + IMPORTANT.len(), TokenKind::Keyword);
                i = s + IMPORTANT.len();
                continue;
            }
        }
        if c == ch::HASH && i + 1 < n {
            let e = ident_end(b, i + 1, false, true);
            if e > i + 1 {
                let len = e - i - 1;
                let hex = matches!(len, 3 | 4 | 6 | 8) && b[i + 1..e].iter().all(|&c| is_hex_digit(c));
                push(out, i, e, if hex && decl { TokenKind::Number } else { TokenKind::Type });
                i = e;
                continue;
            }
        }
        // The old Rust `i + 2 < n` counted UTF-8 bytes; in code units `$`
        // plus a one-unit non-ASCII letter at the end of a line is no longer
        // a variable (just as `$a` there never was).
        if (c == ch::DOLLAR || (c == ch::MINUS && i + 1 < n && b[i + 1] == ch::MINUS)) && i + 2 < n {
            let s = if c == ch::DOLLAR { i + 1 } else { i + 2 };
            let e = ident_end(b, s, false, true);
            if e > s {
                push(out, i, e, TokenKind::Property);
                i = e;
                continue;
            }
        }
        let num_start = is_digit(c) || ((c == ch::DOT || c == ch::MINUS) && i + 1 < n && is_digit(b[i + 1]));
        if num_start && (i == 0 || !is_alnum(b[i - 1])) {
            let mut e = i + 1;
            while e < n && (is_digit(b[e]) || b[e] == ch::DOT) {
                e += 1;
            }
            while e < n && (is_alpha(b[e]) || b[e] == ch::PERCENT) {
                e += 1;
            }
            push(out, i, e, TokenKind::Number);
            i = e;
            continue;
        }
        if c == ch::DOT
            && !decl
            && i + 1 < n
            && (is_alpha(b[i + 1]) || b[i + 1] == ch::UNDERSCORE || b[i + 1] == ch::MINUS)
        {
            let e = ident_end(b, i + 1, false, true);
            push(out, i, e, TokenKind::Type);
            i = e;
            continue;
        }
        if is_ident_start(b, i, false) || c == ch::MINUS {
            let e = ident_end(b, if c == ch::MINUS { i + 1 } else { i }, false, true).max(i + 1);
            let after = skip_ws(b, e);
            let next = if after < n { Some(b[after]) } else { None };
            let kind = if next == Some(ch::LPAREN) {
                Some(TokenKind::Function)
            } else if decl && next == Some(ch::COLON) {
                Some(TokenKind::Property)
            } else if !decl && i > 0 && b[i - 1] == ch::COLON {
                Some(TokenKind::Keyword)
            } else if !decl {
                Some(TokenKind::Tag)
            } else {
                None
            };
            if let Some(kind) = kind {
                push(out, i, e, kind);
            }
            i = e;
            continue;
        }
        match c {
            ch::LBRACE => {
                decl = true;
                push(out, i, i + 1, TokenKind::Punctuation);
            }
            ch::RBRACE => {
                decl = false;
                push(out, i, i + 1, TokenKind::Punctuation);
            }
            ch::SEMICOLON | ch::COLON | ch::COMMA | ch::LPAREN | ch::RPAREN | ch::LBRACKET | ch::RBRACKET => {
                push(out, i, i + 1, TokenKind::Punctuation);
            }
            ch::GT | ch::PLUS | ch::TILDE | ch::STAR | ch::EQ | ch::AMP => {
                push(out, i, i + 1, TokenKind::Operator);
            }
            _ => {}
        }
        i = next_char(b, i);
    }
}

// ----- Markdown -----------------------------------------------------------------

pub(super) fn markdown(b: &[u16], out: &mut Vec<HighlightToken>) {
    let n = b.len();
    let ws = skip_ws(b, 0);
    if ws == n {
        return;
    }
    let mut hashes = 0;
    while ws + hashes < n && b[ws + hashes] == ch::HASH {
        hashes += 1;
    }
    if ws <= 3 && (1..=6).contains(&hashes) && (ws + hashes == n || is_ws(b[ws + hashes])) {
        push(out, ws, n, TokenKind::Keyword);
        return;
    }
    if at3(b, ws, ch::BACKTICK, ch::BACKTICK, ch::BACKTICK) || at3(b, ws, ch::TILDE, ch::TILDE, ch::TILDE) {
        push(out, ws, n, TokenKind::Punctuation);
        return;
    }
    if b[ws] == ch::GT {
        push(out, ws, n, TokenKind::Comment);
        return;
    }
    let mut i = ws;
    if (b[i] == ch::MINUS || b[i] == ch::STAR || b[i] == ch::PLUS) && (i + 1 == n || is_ws(b[i + 1])) {
        push(out, i, i + 1, TokenKind::Punctuation);
        i += 1;
    } else if is_digit(b[i]) {
        let mut k = i;
        while k < n && is_digit(b[k]) {
            k += 1;
        }
        if k < n && (b[k] == ch::DOT || b[k] == ch::RPAREN) && (k + 1 == n || is_ws(b[k + 1])) {
            push(out, i, k + 1, TokenKind::Punctuation);
            i = k + 1;
        }
    }
    while i < n {
        let c = b[i];
        if c == ch::BACKTICK {
            let mut run = 0;
            while i + run < n && b[i + run] == ch::BACKTICK {
                run += 1;
            }
            let end = find_str(b, i + run, &b[i..i + run]).map_or(n, |p| p + run);
            push(out, i, end, TokenKind::String);
            i = end;
        } else if at2(b, i, ch::STAR, ch::STAR) || at2(b, i, ch::UNDERSCORE, ch::UNDERSCORE) {
            if let Some(p) = find_str(b, i + 2, &[c, c]) {
                push(out, i, p + 2, TokenKind::Type);
                i = p + 2;
            } else {
                i += 2;
            }
        } else if at2(b, i, ch::LBRACKET, ch::LBRACKET) {
            let end = find_str(b, i + 2, &[ch::RBRACKET, ch::RBRACKET]).map_or(n, |p| p + 2);
            push(out, i, end, TokenKind::Function);
            i = end;
        } else if c == ch::LBRACKET
            && let Some(close) = position(b, i, n, ch::RBRACKET)
            && close + 1 < n
            && b[close + 1] == ch::LPAREN
        {
            let end = position(b, close, n, ch::RPAREN).map_or(n, |p| p + 1);
            push(out, i, close + 1, TokenKind::Function);
            push(out, close + 1, end, TokenKind::String);
            i = end;
        } else if c == ch::HASH && (i == 0 || is_ws(b[i - 1])) && i + 1 < n && is_alnum(b[i + 1]) {
            let e = ident_end(b, i + 1, false, true);
            push(out, i, e, TokenKind::Attribute);
            i = e;
        } else {
            i = next_char(b, i);
        }
    }
}

// ----- diff ---------------------------------------------------------------------

static DIFF_HEADERS: LazyLock<Vec<Vec<u16>>> = LazyLock::new(|| {
    ["diff ", "index ", "new file", "deleted file", "similarity", "rename ", "old mode", "new mode"]
        .iter()
        .map(|s| units(s))
        .collect()
});

pub(super) fn diff(b: &[u16], out: &mut Vec<HighlightToken>) {
    let n = b.len();
    if n == 0 {
        return;
    }
    if at2(b, 0, ch::AT, ch::AT) {
        let end = find_str(b, 2, &[ch::AT, ch::AT]).map_or(n, |p| p + 2);
        push(out, 0, end, TokenKind::Function);
        return;
    }
    let kind = if at3(b, 0, ch::PLUS, ch::PLUS, ch::PLUS) || at3(b, 0, ch::MINUS, ch::MINUS, ch::MINUS) {
        TokenKind::Type
    } else if DIFF_HEADERS.iter().any(|h| starts(b, 0, h)) {
        TokenKind::Keyword
    } else if b[0] == ch::PLUS {
        TokenKind::String
    } else if b[0] == ch::MINUS {
        TokenKind::Attribute
    } else if b[0] == ch::BACKSLASH {
        TokenKind::Comment
    } else {
        return;
    };
    push(out, 0, n, kind);
}
