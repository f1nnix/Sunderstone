//! Per-line syntax highlighter for fenced code blocks.
//!
//! Hand-written tokenizers: a table-driven engine for C-like and scripting
//! languages plus small dedicated scanners for data/markup formats. Tokens are
//! sorted, non-overlapping byte ranges into the line. [`HighlightState`]
//! carries block comments, multi-line strings and open HTML tags across
//! lines.

use std::ops::Range;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum TokenKind {
    Keyword,
    String,
    Comment,
    Number,
    Type,
    Function,
    Constant,
    Attribute,
    Operator,
    Punctuation,
    Property,
    Tag,
}

/// Carries multi-line state (block comments, multi-line strings) from one
/// line of a code block to the next.
#[derive(Debug, Clone, Default, PartialEq, Eq)]
pub struct HighlightState {
    /// Low byte: mode; upper bits: mode argument (comment depth, quote char).
    pub(crate) inner: u32,
}

const NORMAL: u32 = 0;
const BLOCK_COMMENT: u32 = 1;
const TRIPLE: u32 = 2;
const BACKTICK: u32 = 3;
const DQ: u32 = 4;
const HTML_COMMENT: u32 = 5;
const HTML_TAG: u32 = 6;

impl HighlightState {
    fn mode(&self) -> u32 {
        self.inner & 0xff
    }
    fn arg(&self) -> u32 {
        self.inner >> 8
    }
    fn set(&mut self, mode: u32, arg: u32) {
        self.inner = mode | (arg.min(0x00ff_ffff) << 8);
    }
    fn clear(&mut self) {
        self.inner = NORMAL;
    }
}

type Tokens = Vec<(Range<usize>, TokenKind)>;
use TokenKind as K;

/// Tokenize one line of code. Ranges are byte offsets into `line`.
pub fn highlight_line(lang: &str, line: &str, state: &mut HighlightState) -> Vec<(Range<usize>, TokenKind)> {
    let mut out = Vec::new();
    match lang_of(lang) {
        Lang::Code(spec) => code(spec, line, state, &mut out),
        Lang::Json => json(line, &mut out),
        Lang::Yaml => yaml(line, &mut out),
        Lang::Toml => toml(line, state, &mut out),
        Lang::Markup => markup(line, state, &mut out),
        Lang::Css(scss) => css(line, scss, state, &mut out),
        Lang::Markdown => markdown(line, &mut out),
        Lang::Diff => diff(line, &mut out),
    }
    out
}

enum Lang {
    Code(&'static Spec),
    Json,
    Yaml,
    Toml,
    Markup,
    Css(bool),
    Markdown,
    Diff,
}

fn lang_of(lang: &str) -> Lang {
    let l = lang.trim();
    let mut buf = [0u8; 16];
    let lower = if l.len() <= buf.len() {
        for (d, s) in buf.iter_mut().zip(l.bytes()) {
            *d = s.to_ascii_lowercase();
        }
        std::str::from_utf8(&buf[..l.len()]).unwrap_or("")
    } else {
        ""
    };
    match lower {
        "rust" | "rs" => Lang::Code(&RUST),
        "swift" => Lang::Code(&SWIFT),
        "js" | "javascript" | "jsx" | "mjs" | "cjs" | "node" | "dataviewjs" => Lang::Code(&JS),
        "ts" | "typescript" | "tsx" | "mts" => Lang::Code(&TS),
        "python" | "py" | "python3" | "py3" => Lang::Code(&PYTHON),
        "go" | "golang" => Lang::Code(&GO),
        "c" | "h" | "objc" | "objective-c" => Lang::Code(&C),
        "cpp" | "c++" | "cc" | "cxx" | "hpp" | "hh" => Lang::Code(&CPP),
        "java" => Lang::Code(&JAVA),
        "kotlin" | "kt" | "kts" => Lang::Code(&KOTLIN),
        "ruby" | "rb" => Lang::Code(&RUBY),
        "php" => Lang::Code(&PHP),
        "cs" | "csharp" | "c#" => Lang::Code(&CSHARP),
        "bash" | "sh" | "shell" | "zsh" | "fish" | "console" | "shellscript" | "ksh" => Lang::Code(&SHELL),
        // Dataview queries read like SQL (TABLE … FROM … WHERE).
        "sql" | "mysql" | "postgres" | "postgresql" | "sqlite" | "plsql" | "tsql" | "dataview" => Lang::Code(&SQL),
        "json" | "jsonc" | "json5" => Lang::Json,
        "yaml" | "yml" => Lang::Yaml,
        "toml" => Lang::Toml,
        "html" | "htm" | "xml" | "svg" | "xhtml" | "plist" | "vue" => Lang::Markup,
        "css" => Lang::Css(false),
        "scss" | "sass" | "less" => Lang::Css(true),
        "md" | "markdown" => Lang::Markdown,
        "diff" | "patch" => Lang::Diff,
        _ => Lang::Code(&GENERIC),
    }
}

// ----- language tables --------------------------------------------------------

struct Spec {
    keywords: &'static [&'static str],
    types: &'static [&'static str],
    constants: &'static [&'static str],
    line_comments: &'static [&'static str],
    block_comment: Option<(&'static str, &'static str)>,
    nested_comments: bool,
    /// A `#` comment must start a word (shell, generic).
    hash_needs_space: bool,
    quotes: &'static [u8],
    /// Quote chars that may form `"""` multi-line strings.
    triple_quotes: &'static [u8],
    multiline_backtick: bool,
    multiline_dq: bool,
    /// Rust: `'a'` chars vs `'a` lifetimes, `name!` macros, `#[attr]`.
    rust: bool,
    case_insensitive: bool,
    cap_types: bool,
    /// `@name` → this kind.
    at_kind: Option<TokenKind>,
    preprocessor: bool,
    dollar_vars: bool,
    /// `$` is an identifier character.
    ident_dollar: bool,
    shell: bool,
    ruby_symbols: bool,
    /// The identifier after one of these is a function name.
    fn_keywords: &'static [&'static str],
    /// The identifier after one of these is a type name.
    type_keywords: &'static [&'static str],
}

const BASE: Spec = Spec {
    keywords: &[],
    types: &[],
    constants: &[],
    line_comments: &["//"],
    block_comment: Some(("/*", "*/")),
    nested_comments: false,
    hash_needs_space: false,
    quotes: b"\"'",
    triple_quotes: b"",
    multiline_backtick: false,
    multiline_dq: false,
    rust: false,
    case_insensitive: false,
    cap_types: true,
    at_kind: None,
    preprocessor: false,
    dollar_vars: false,
    ident_dollar: false,
    shell: false,
    ruby_symbols: false,
    fn_keywords: &[],
    type_keywords: &[],
};

static GENERIC: Spec = Spec {
    line_comments: &["//", "#"],
    block_comment: None,
    hash_needs_space: true,
    quotes: b"\"'`",
    cap_types: false,
    ..BASE
};

static RUST: Spec = Spec {
    keywords: &[
        "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "fn",
        "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return",
        "self", "Self", "static", "struct", "super", "trait", "type", "union", "unsafe", "use", "where",
        "while", "yield", "macro_rules",
    ],
    types: &[
        "bool", "char", "str", "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128",
        "isize", "f32", "f64",
    ],
    constants: &["true", "false", "None", "Some", "Ok", "Err"],
    nested_comments: true,
    quotes: b"\"",
    multiline_dq: true,
    rust: true,
    fn_keywords: &["fn"],
    type_keywords: &["struct", "enum", "trait", "type", "union"],
    ..BASE
};

static SWIFT: Spec = Spec {
    keywords: &[
        "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init",
        "inout", "internal", "let", "open", "operator", "private", "precedencegroup", "protocol", "public",
        "rethrows", "static", "struct", "subscript", "typealias", "var", "break", "case", "catch", "continue",
        "default", "defer", "do", "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return",
        "throw", "switch", "where", "while", "as", "await", "async", "is", "super", "self", "Self", "throws",
        "try", "some", "any", "actor", "final", "lazy", "mutating", "nonmutating", "override", "required",
        "convenience", "weak", "unowned", "dynamic", "indirect", "get", "set", "willSet", "didSet", "nonisolated",
    ],
    constants: &["true", "false", "nil"],
    nested_comments: true,
    quotes: b"\"",
    triple_quotes: b"\"",
    at_kind: Some(K::Attribute),
    fn_keywords: &["func"],
    type_keywords: &["class", "struct", "enum", "protocol", "extension", "actor", "typealias"],
    ..BASE
};

const JS_KEYWORDS: &[&str] = &[
    "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete",
    "do", "else", "export", "extends", "finally", "for", "from", "function", "if", "import", "in",
    "instanceof", "let", "new", "of", "return", "static", "super", "switch", "this", "throw", "try", "typeof",
    "var", "void", "while", "with", "yield", "get", "set", "as",
];

static JS: Spec = Spec {
    keywords: JS_KEYWORDS,
    constants: &["true", "false", "null", "undefined", "NaN", "Infinity"],
    quotes: b"\"'`",
    multiline_backtick: true,
    at_kind: Some(K::Attribute),
    ident_dollar: true,
    fn_keywords: &["function"],
    type_keywords: &["class", "extends"],
    ..BASE
};

static TS: Spec = Spec {
    keywords: &[
        "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default",
        "delete", "do", "else", "export", "extends", "finally", "for", "from", "function", "if", "import", "in",
        "instanceof", "let", "new", "of", "return", "static", "super", "switch", "this", "throw", "try",
        "typeof", "var", "void", "while", "with", "yield", "get", "set", "as", "interface", "type", "enum",
        "implements", "namespace", "declare", "abstract", "private", "protected", "public", "readonly", "keyof",
        "infer", "is", "satisfies", "module", "override",
    ],
    types: &["string", "number", "boolean", "any", "unknown", "never", "object", "bigint", "symbol"],
    type_keywords: &["class", "extends", "interface", "type", "enum", "implements"],
    ..JS
};

static PYTHON: Spec = Spec {
    keywords: &[
        "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else",
        "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal", "not",
        "or", "pass", "raise", "return", "try", "while", "with", "yield", "match", "case", "self", "cls",
    ],
    types: &[
        "int", "float", "str", "bool", "list", "dict", "set", "tuple", "bytes", "object", "type", "complex",
        "frozenset", "bytearray",
    ],
    constants: &["True", "False", "None"],
    line_comments: &["#"],
    block_comment: None,
    triple_quotes: b"\"'",
    at_kind: Some(K::Attribute),
    fn_keywords: &["def"],
    type_keywords: &["class"],
    ..BASE
};

static GO: Spec = Spec {
    keywords: &[
        "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func",
        "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct",
        "switch", "type", "var",
    ],
    types: &[
        "bool", "byte", "complex64", "complex128", "error", "float32", "float64", "int", "int8", "int16",
        "int32", "int64", "rune", "string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "any",
    ],
    constants: &["true", "false", "nil", "iota"],
    quotes: b"\"'`",
    multiline_backtick: true,
    cap_types: false,
    fn_keywords: &["func"],
    type_keywords: &["type"],
    ..BASE
};

const C_KEYWORDS: &[&str] = &[
    "auto", "break", "case", "const", "continue", "default", "do", "else", "enum", "extern", "for", "goto",
    "if", "inline", "register", "restrict", "return", "sizeof", "static", "struct", "switch", "typedef",
    "union", "volatile", "while",
];
const C_TYPES: &[&str] = &[
    "char", "double", "float", "int", "long", "short", "signed", "unsigned", "void", "bool", "_Bool", "size_t",
    "ssize_t", "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t",
    "uintptr_t", "intptr_t", "ptrdiff_t", "wchar_t",
];

static C: Spec = Spec {
    keywords: C_KEYWORDS,
    types: C_TYPES,
    constants: &["NULL", "true", "false"],
    preprocessor: true,
    at_kind: Some(K::Keyword),
    type_keywords: &["struct", "enum", "union"],
    ..BASE
};

static CPP: Spec = Spec {
    keywords: &[
        "auto", "break", "case", "const", "continue", "default", "do", "else", "enum", "extern", "for", "goto",
        "if", "inline", "register", "return", "sizeof", "static", "struct", "switch", "typedef", "union",
        "volatile", "while", "alignas", "alignof", "asm", "catch", "class", "constexpr", "consteval",
        "const_cast", "decltype", "delete", "dynamic_cast", "explicit", "export", "friend", "mutable",
        "namespace", "new", "noexcept", "operator", "private", "protected", "public", "reinterpret_cast",
        "static_assert", "static_cast", "template", "this", "thread_local", "throw", "try", "typeid", "typename",
        "using", "virtual", "override", "final", "co_await", "co_return", "co_yield", "concept", "requires",
    ],
    constants: &["NULL", "true", "false", "nullptr"],
    type_keywords: &["struct", "enum", "union", "class", "namespace"],
    ..C
};

static JAVA: Spec = Spec {
    keywords: &[
        "abstract", "assert", "break", "case", "catch", "class", "const", "continue", "default", "do", "else",
        "enum", "extends", "final", "finally", "for", "goto", "if", "implements", "import", "instanceof",
        "interface", "native", "new", "package", "private", "protected", "public", "return", "static",
        "strictfp", "super", "switch", "synchronized", "this", "throw", "throws", "transient", "try",
        "volatile", "while", "var", "record", "sealed", "permits", "yield",
    ],
    types: &["boolean", "byte", "char", "double", "float", "int", "long", "short", "void"],
    constants: &["true", "false", "null"],
    triple_quotes: b"\"",
    at_kind: Some(K::Attribute),
    type_keywords: &["class", "interface", "enum", "record", "extends", "implements"],
    ..BASE
};

static KOTLIN: Spec = Spec {
    keywords: &[
        "as", "break", "class", "continue", "do", "else", "for", "fun", "if", "in", "interface", "is", "object",
        "package", "return", "super", "this", "throw", "try", "typealias", "typeof", "val", "var", "when",
        "while", "by", "catch", "constructor", "delegate", "dynamic", "field", "file", "finally", "get",
        "import", "init", "param", "property", "receiver", "set", "setparam", "where", "actual", "abstract",
        "annotation", "companion", "const", "crossinline", "data", "enum", "expect", "external", "final",
        "infix", "inline", "inner", "internal", "lateinit", "noinline", "open", "operator", "out", "override",
        "private", "protected", "public", "reified", "sealed", "suspend", "tailrec", "vararg",
    ],
    constants: &["true", "false", "null"],
    triple_quotes: b"\"",
    at_kind: Some(K::Attribute),
    fn_keywords: &["fun"],
    type_keywords: &["class", "interface", "object", "typealias"],
    ..BASE
};

static RUBY: Spec = Spec {
    keywords: &[
        "BEGIN", "END", "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else",
        "elsif", "end", "ensure", "for", "if", "in", "module", "next", "not", "or", "redo", "rescue", "retry",
        "return", "self", "super", "then", "undef", "unless", "until", "when", "while", "yield", "require",
        "require_relative", "include", "extend", "attr_accessor", "attr_reader", "attr_writer", "private",
        "protected", "public", "raise", "lambda", "proc", "loop",
    ],
    constants: &["true", "false", "nil"],
    line_comments: &["#"],
    block_comment: None,
    at_kind: Some(K::Property),
    dollar_vars: true,
    ruby_symbols: true,
    fn_keywords: &["def"],
    type_keywords: &["class", "module"],
    ..BASE
};

static PHP: Spec = Spec {
    keywords: &[
        "abstract", "and", "array", "as", "break", "callable", "case", "catch", "class", "clone", "const",
        "continue", "declare", "default", "do", "echo", "else", "elseif", "empty", "enddeclare", "endfor",
        "endforeach", "endif", "endswitch", "endwhile", "extends", "final", "finally", "fn", "for", "foreach",
        "function", "global", "goto", "if", "implements", "include", "include_once", "instanceof", "insteadof",
        "interface", "isset", "list", "match", "namespace", "new", "or", "print", "private", "protected",
        "public", "readonly", "require", "require_once", "return", "static", "switch", "throw", "trait", "try",
        "unset", "use", "var", "while", "xor", "yield", "php",
    ],
    types: &["int", "float", "string", "bool", "void", "mixed", "object", "iterable", "never"],
    constants: &["true", "false", "null", "TRUE", "FALSE", "NULL"],
    line_comments: &["//", "#"],
    dollar_vars: true,
    fn_keywords: &["function", "fn"],
    type_keywords: &["class", "interface", "trait", "extends", "implements", "new"],
    ..BASE
};

static CSHARP: Spec = Spec {
    keywords: &[
        "abstract", "as", "base", "break", "case", "catch", "checked", "class", "const", "continue", "default",
        "delegate", "do", "else", "enum", "event", "explicit", "extern", "finally", "fixed", "for", "foreach",
        "goto", "if", "implicit", "in", "interface", "internal", "is", "lock", "namespace", "new", "operator",
        "out", "override", "params", "private", "protected", "public", "readonly", "ref", "return", "sealed",
        "sizeof", "stackalloc", "static", "struct", "switch", "this", "throw", "try", "typeof", "unchecked",
        "unsafe", "using", "virtual", "volatile", "while", "async", "await", "var", "dynamic", "get", "set",
        "init", "record", "yield", "where", "when", "nameof",
    ],
    types: &[
        "bool", "byte", "char", "decimal", "double", "float", "int", "long", "object", "sbyte", "short", "string",
        "uint", "ulong", "ushort", "void",
    ],
    constants: &["true", "false", "null"],
    triple_quotes: b"\"",
    preprocessor: true,
    type_keywords: &["class", "struct", "interface", "enum", "record"],
    ..BASE
};

static SHELL: Spec = Spec {
    keywords: &[
        "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "function",
        "return", "in", "select", "time", "export", "local", "declare", "readonly", "typeset", "unset", "set",
        "shift", "break", "continue", "trap", "eval", "exec", "source", "alias",
    ],
    constants: &["true", "false"],
    line_comments: &["#"],
    block_comment: None,
    hash_needs_space: true,
    cap_types: false,
    dollar_vars: true,
    shell: true,
    ..BASE
};

static SQL: Spec = Spec {
    keywords: &[
        "select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set", "delete",
        "create", "table", "drop", "alter", "add", "column", "join", "left", "right", "inner", "outer", "full",
        "cross", "on", "group", "by", "order", "having", "limit", "offset", "as", "distinct", "union", "all",
        "is", "in", "like", "ilike", "between", "exists", "case", "when", "then", "else", "end", "primary",
        "key", "foreign", "references", "index", "view", "unique", "default", "check", "constraint", "if",
        "begin", "commit", "rollback", "transaction", "with", "recursive", "returning", "asc", "desc",
        "database", "schema", "grant", "revoke", "cascade", "natural", "using", "over", "partition", "window",
        "replace", "trigger", "function", "procedure", "returns", "declare", "language", "explain", "analyze",
    ],
    types: &[
        "int", "integer", "bigint", "smallint", "tinyint", "serial", "bigserial", "decimal", "numeric", "real",
        "float", "double", "precision", "varchar", "char", "text", "boolean", "bool", "date", "time",
        "timestamp", "timestamptz", "interval", "uuid", "json", "jsonb", "blob", "bytea",
    ],
    constants: &["null", "true", "false"],
    line_comments: &["--"],
    case_insensitive: true,
    cap_types: false,
    ..BASE
};

// ----- shared scanning helpers -------------------------------------------------

#[inline]
fn is_ws(c: u8) -> bool {
    c == b' ' || c == b'\t' || c == b'\r'
}

fn skip_ws(b: &[u8], mut i: usize) -> usize {
    while i < b.len() && is_ws(b[i]) {
        i += 1;
    }
    i
}

/// Advance one character from `i`.
fn next_char(b: &[u8], i: usize) -> usize {
    let mut k = i + 1;
    while k < b.len() && (b[k] & 0xc0) == 0x80 {
        k += 1;
    }
    k
}

fn push(out: &mut Tokens, r: Range<usize>, k: TokenKind) {
    if r.start < r.end {
        out.push((r, k));
    }
}

/// End of a quoted string starting after the opening quote, honouring `\`.
fn find_quote(b: &[u8], mut i: usize, q: u8) -> Option<usize> {
    while i < b.len() {
        if b[i] == b'\\' {
            i += 2;
            continue;
        }
        if b[i] == q {
            return Some(i + 1);
        }
        i += 1;
    }
    None
}

fn find_triple(b: &[u8], mut i: usize, q: u8) -> Option<usize> {
    while i < b.len() {
        if b[i] == b'\\' {
            i += 2;
            continue;
        }
        if b[i] == q && b[i..].starts_with(&[q, q, q]) {
            return Some(i + 3);
        }
        i += 1;
    }
    None
}

fn find_str(b: &[u8], from: usize, pat: &[u8]) -> Option<usize> {
    if from >= b.len() {
        return None;
    }
    b[from..].windows(pat.len()).position(|w| w == pat).map(|p| from + p)
}

fn skip_while(b: &[u8], mut k: usize, f: fn(u8) -> bool) -> usize {
    while k < b.len() && (f(b[k]) || b[k] == b'_') {
        k += 1;
    }
    k
}

fn number_end(b: &[u8], i: usize) -> usize {
    let n = b.len();
    let mut k = i;
    if b[k] == b'0' && k + 1 < n && matches!(b[k + 1], b'x' | b'X' | b'b' | b'B' | b'o' | b'O') {
        k = skip_while(b, k + 2, |c| c.is_ascii_hexdigit());
    } else {
        if b[k] == b'.' {
            k += 1;
        }
        k = skip_while(b, k, |c| c.is_ascii_digit());
        if k + 1 < n && b[k] == b'.' && b[k + 1].is_ascii_digit() {
            k = skip_while(b, k + 1, |c| c.is_ascii_digit());
        }
        if k < n && (b[k] == b'e' || b[k] == b'E') {
            let mut m = k + 1;
            if m < n && (b[m] == b'+' || b[m] == b'-') {
                m += 1;
            }
            if m < n && b[m].is_ascii_digit() {
                k = skip_while(b, m, |c| c.is_ascii_digit());
            }
        }
    }
    while k < n && (b[k].is_ascii_alphanumeric() || b[k] == b'_') {
        k += 1;
    }
    k
}

fn is_ident_start(line: &str, i: usize, dollar: bool) -> bool {
    let c = line.as_bytes()[i];
    if c.is_ascii_alphabetic() || c == b'_' || (dollar && c == b'$') {
        return true;
    }
    c >= 0x80 && line[i..].chars().next().is_some_and(char::is_alphabetic)
}

fn ident_end(line: &str, i: usize, dollar: bool, dash: bool) -> usize {
    let b = line.as_bytes();
    let mut k = i;
    while k < b.len() {
        let c = b[k];
        if c.is_ascii_alphanumeric() || c == b'_' || (dollar && c == b'$') || (dash && c == b'-' && k > i) {
            k += 1;
        } else if c >= 0x80 {
            match line[k..].chars().next() {
                Some(ch) if ch.is_alphanumeric() => k += ch.len_utf8(),
                _ => break,
            }
        } else {
            break;
        }
    }
    k
}

fn is_operator(c: u8) -> bool {
    matches!(c, b'+' | b'-' | b'*' | b'/' | b'%' | b'=' | b'<' | b'>' | b'!' | b'&' | b'|' | b'^' | b'~' | b'?' | b':')
}

fn is_punctuation(c: u8) -> bool {
    matches!(c, b'(' | b')' | b'{' | b'}' | b'[' | b']' | b';' | b',' | b'.')
}

fn word_in(list: &[&str], w: &str, ci: bool) -> bool {
    if ci { list.iter().any(|k| k.eq_ignore_ascii_case(w)) } else { list.contains(&w) }
}

// ----- the code engine ---------------------------------------------------------

fn block_comment_end(spec: &Spec, b: &[u8], from: usize, depth: u32) -> (usize, u32) {
    let Some((open, close)) = spec.block_comment else { return (b.len(), 0) };
    let (open, close) = (open.as_bytes(), close.as_bytes());
    let mut i = from;
    let mut d = depth.max(1);
    while i < b.len() {
        if spec.nested_comments && b[i..].starts_with(open) {
            d += 1;
            i += open.len();
        } else if b[i..].starts_with(close) {
            d -= 1;
            i += close.len();
            if d == 0 {
                return (i, 0);
            }
        } else {
            i += 1;
        }
    }
    (b.len(), d)
}

fn line_comment_at(spec: &Spec, b: &[u8], i: usize) -> bool {
    spec.line_comments.iter().any(|lc| {
        b[i..].starts_with(lc.as_bytes())
            && !(*lc == "#" && spec.hash_needs_space && i > 0 && !is_ws(b[i - 1]))
    })
}

fn block_comment_at(spec: &Spec, b: &[u8], i: usize) -> bool {
    spec.block_comment.is_some_and(|(open, _)| b[i..].starts_with(open.as_bytes()))
}

/// Rust char literal starting at `'`; `None` for a lifetime.
fn rust_char(line: &str, i: usize) -> Option<usize> {
    let b = line.as_bytes();
    let n = b.len();
    if i + 2 >= n {
        return None;
    }
    if b[i + 1] == b'\\' {
        let lim = (i + 14).min(n);
        return (i + 3..lim).find(|&k| b[k] == b'\'').map(|k| k + 1);
    }
    let ch = line[i + 1..].chars().next()?;
    let k = i + 1 + ch.len_utf8();
    (ch != '\'' && k < n && b[k] == b'\'').then_some(k + 1)
}

fn code(spec: &Spec, line: &str, st: &mut HighlightState, out: &mut Tokens) {
    let b = line.as_bytes();
    let n = b.len();
    let mut i = 0;
    match st.mode() {
        BLOCK_COMMENT => {
            let (end, depth) = block_comment_end(spec, b, 0, st.arg());
            push(out, 0..end, K::Comment);
            if depth > 0 {
                st.set(BLOCK_COMMENT, depth);
                return;
            }
            st.clear();
            i = end;
        }
        TRIPLE => {
            let q = st.arg() as u8;
            match find_triple(b, 0, q) {
                Some(end) => {
                    push(out, 0..end, K::String);
                    st.clear();
                    i = end;
                }
                None => {
                    push(out, 0..n, K::String);
                    return;
                }
            }
        }
        BACKTICK | DQ => {
            let q = if st.mode() == BACKTICK { b'`' } else { b'"' };
            match find_quote(b, 0, q) {
                Some(end) => {
                    push(out, 0..end.min(n), K::String);
                    st.clear();
                    i = end.min(n);
                }
                None => {
                    push(out, 0..n, K::String);
                    return;
                }
            }
        }
        _ => st.clear(),
    }

    let first = skip_ws(b, 0);
    let mut pending: Option<TokenKind> = None;
    let mut prev = 0u8; // last significant byte
    let mut cmd_pos = spec.shell;
    while i < n {
        let c = b[i];
        if is_ws(c) {
            i += 1;
            continue;
        }
        if line_comment_at(spec, b, i) {
            push(out, i..n, K::Comment);
            return;
        }
        if block_comment_at(spec, b, i) {
            let open = spec.block_comment.map_or(2, |(o, _)| o.len());
            let (end, depth) = block_comment_end(spec, b, i + open, 1);
            push(out, i..end, K::Comment);
            if depth > 0 {
                st.set(BLOCK_COMMENT, depth);
                return;
            }
            i = end;
            continue;
        }
        // strings
        if spec.triple_quotes.contains(&c) && b[i..].starts_with(&[c, c, c]) {
            match find_triple(b, i + 3, c) {
                Some(end) => {
                    push(out, i..end, K::String);
                    i = end;
                }
                None => {
                    push(out, i..n, K::String);
                    st.set(TRIPLE, c as u32);
                    return;
                }
            }
            prev = c;
            pending = None;
            cmd_pos = false;
            continue;
        }
        if c == b'\'' && spec.rust {
            if let Some(end) = rust_char(line, i) {
                push(out, i..end, K::String);
                i = end;
                prev = c;
                continue;
            }
            if i + 1 < n && is_ident_start(line, i + 1, false) {
                let e = ident_end(line, i + 1, false, false);
                push(out, i..e, K::Attribute);
                i = e;
                prev = b'a';
                continue;
            }
        }
        if spec.quotes.contains(&c) {
            match find_quote(b, i + 1, c) {
                Some(end) => {
                    let end = end.min(n);
                    push(out, i..end, K::String);
                    i = end;
                }
                None => {
                    push(out, i..n, K::String);
                    if c == b'`' && spec.multiline_backtick {
                        st.set(BACKTICK, 0);
                    } else if c == b'"' && spec.multiline_dq {
                        st.set(DQ, 0);
                    }
                    return;
                }
            }
            prev = c;
            pending = None;
            cmd_pos = false;
            continue;
        }
        // numbers
        let prev_byte = if i > 0 { b[i - 1] } else { b' ' };
        let ident_before = prev_byte.is_ascii_alphanumeric() || prev_byte == b'_';
        if !ident_before
            && (c.is_ascii_digit() || (c == b'.' && i + 1 < n && b[i + 1].is_ascii_digit() && prev != b'.'))
        {
            let end = number_end(b, i);
            push(out, i..end, K::Number);
            i = end;
            prev = b'0';
            cmd_pos = false;
            continue;
        }
        // attributes, preprocessor, variables
        if c == b'@'
            && let Some(kind) = spec.at_kind
        {
            let s = if i + 1 < n && b[i + 1] == b'@' { i + 2 } else { i + 1 };
            if s < n && is_ident_start(line, s, false) {
                let e = ident_end(line, s, false, false);
                push(out, i..e, kind);
                i = e;
                prev = b'a';
                continue;
            }
        }
        if c == b'#' && spec.rust && i + 1 < n && (b[i + 1] == b'[' || (b[i + 1] == b'!' && b.get(i + 2) == Some(&b'['))) {
            let mut depth = 0usize;
            let mut k = i;
            while k < n {
                match b[k] {
                    b'[' => depth += 1,
                    b']' => {
                        depth -= 1;
                        if depth == 0 {
                            k += 1;
                            break;
                        }
                    }
                    _ => {}
                }
                k += 1;
            }
            let k = k.min(n);
            push(out, i..k, K::Attribute);
            i = k;
            continue;
        }
        if c == b'#' && spec.preprocessor && i == first {
            let s = skip_ws(b, i + 1);
            let e = ident_end(line, s, false, false);
            push(out, i..e, K::Attribute);
            i = e;
            let s = skip_ws(b, i);
            if s < n && b[s] == b'<'
                && let Some(p) = b[s..].iter().position(|&x| x == b'>')
            {
                push(out, s..s + p + 1, K::String);
                i = s + p + 1;
            }
            continue;
        }
        if c == b'$' && spec.dollar_vars && i + 1 < n {
            let d = b[i + 1];
            let end = if d == b'{' {
                b[i..].iter().position(|&x| x == b'}').map_or(n, |p| i + p + 1)
            } else if is_ident_start(line, i + 1, false) {
                ident_end(line, i + 1, false, false)
            } else if d.is_ascii_digit() || b"@#?$!*-".contains(&d) {
                i + 2
            } else {
                i
            };
            if end > i {
                push(out, i..end, K::Property);
                i = end;
                prev = b'a';
                cmd_pos = false;
                continue;
            }
        }
        if spec.shell && c == b'-' && (i == 0 || is_ws(b[i - 1])) && i + 1 < n && (b[i + 1].is_ascii_alphabetic() || b[i + 1] == b'-') {
            let mut e = i + 1;
            while e < n && (b[e].is_ascii_alphanumeric() || b[e] == b'-' || b[e] == b'_') {
                e += 1;
            }
            push(out, i..e, K::Attribute);
            i = e;
            prev = b'a';
            continue;
        }
        if spec.ruby_symbols
            && c == b':'
            && i + 1 < n
            && !ident_before
            && prev_byte != b':'
            && is_ident_start(line, i + 1, false)
        {
            let e = ident_end(line, i + 1, false, false);
            push(out, i..e, K::Constant);
            i = e;
            prev = b'a';
            continue;
        }
        // identifiers
        if is_ident_start(line, i, spec.ident_dollar) {
            let e = ident_end(line, i, spec.ident_dollar, spec.shell);
            let word = &line[i..e];
            let next = b.get(skip_ws(b, e)).copied().unwrap_or(0);
            if spec.rust && e + 1 < n && b[e] == b'!' && matches!(b[e + 1], b'(' | b'[' | b'{') {
                push(out, i..e + 1, K::Function);
                i = e + 1;
                prev = b'!';
                continue;
            }
            let kind = classify_word(spec, word, next, prev, &mut pending, &mut cmd_pos);
            if let Some(k) = kind {
                push(out, i..e, k);
            }
            i = e;
            prev = b'a';
            continue;
        }
        if is_operator(c) {
            let mut e = i + 1;
            while e < n && is_operator(b[e]) && !line_comment_at(spec, b, e) && !block_comment_at(spec, b, e) {
                e += 1;
            }
            push(out, i..e, K::Operator);
            if spec.shell && (b[i..e].contains(&b'|') || b[i..e].contains(&b'&')) {
                cmd_pos = true;
            }
            pending = None;
            prev = b[e - 1];
            i = e;
            continue;
        }
        if is_punctuation(c) {
            push(out, i..i + 1, K::Punctuation);
            if spec.shell && (c == b';' || c == b'(' || c == b'{') {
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

fn classify_word(
    spec: &Spec,
    word: &str,
    next: u8,
    prev: u8,
    pending: &mut Option<TokenKind>,
    cmd_pos: &mut bool,
) -> Option<TokenKind> {
    let ci = spec.case_insensitive;
    let was_cmd = std::mem::replace(cmd_pos, false);
    if let Some(k) = pending.take()
        && !word_in(spec.keywords, word, ci)
    {
        return Some(k);
    }
    if word_in(spec.keywords, word, ci) {
        if spec.fn_keywords.contains(&word) {
            *pending = Some(K::Function);
        } else if spec.type_keywords.contains(&word) {
            *pending = Some(K::Type);
        }
        if spec.shell && matches!(word, "then" | "do" | "else" | "elif" | "time" | "exec" | "eval") {
            *cmd_pos = true;
        }
        return Some(K::Keyword);
    }
    if word_in(spec.constants, word, ci) {
        return Some(K::Constant);
    }
    if word_in(spec.types, word, ci) {
        return Some(K::Type);
    }
    let upper = word.chars().next().is_some_and(char::is_uppercase);
    if spec.shell {
        if next == b'=' {
            *cmd_pos = was_cmd;
            return Some(K::Property);
        }
        return was_cmd.then_some(K::Function);
    }
    if next == b'(' {
        return Some(if spec.cap_types && upper && prev != b'.' { K::Type } else { K::Function });
    }
    if prev == b'.' {
        return Some(K::Property);
    }
    if spec.cap_types && upper {
        let all_caps = word.len() > 1 && word.chars().all(|c| c.is_uppercase() || c.is_ascii_digit() || c == '_');
        return Some(if all_caps { K::Constant } else { K::Type });
    }
    None
}

// ----- JSON ----------------------------------------------------------------

fn json(line: &str, out: &mut Tokens) {
    let b = line.as_bytes();
    let n = b.len();
    let mut i = 0;
    while i < n {
        let c = b[i];
        if is_ws(c) {
            i += 1;
        } else if b[i..].starts_with(b"//") {
            push(out, i..n, K::Comment);
            return;
        } else if c == b'"' {
            let end = find_quote(b, i + 1, b'"').unwrap_or(n).min(n);
            let next = b.get(skip_ws(b, end)).copied();
            push(out, i..end, if next == Some(b':') { K::Property } else { K::String });
            i = end;
        } else if c.is_ascii_digit() || (c == b'-' && b.get(i + 1).is_some_and(u8::is_ascii_digit)) {
            let end = number_end(b, if c == b'-' { i + 1 } else { i });
            push(out, i..end, K::Number);
            i = end;
        } else if c.is_ascii_alphabetic() {
            let e = ident_end(line, i, false, false);
            if matches!(&line[i..e], "true" | "false" | "null") {
                push(out, i..e, K::Constant);
            }
            i = e;
        } else if matches!(c, b'{' | b'}' | b'[' | b']' | b',' | b':') {
            push(out, i..i + 1, K::Punctuation);
            i += 1;
        } else {
            i = next_char(b, i);
        }
    }
}

// ----- YAML ----------------------------------------------------------------

fn yaml_scalar_kind(w: &str) -> Option<TokenKind> {
    let lower = w.to_ascii_lowercase();
    if matches!(lower.as_str(), "true" | "false" | "null" | "yes" | "no" | "on" | "off" | "~") {
        return Some(K::Constant);
    }
    let body = w.strip_prefix(['-', '+']).unwrap_or(w);
    let numeric = body.as_bytes().first().is_some_and(u8::is_ascii_digit)
        && body.bytes().all(|c| c.is_ascii_alphanumeric() || b"-:._+".contains(&c))
        && body.bytes().filter(u8::is_ascii_alphabetic).all(|c| b"eExXabcdefABCDEFTZo".contains(&c));
    (numeric || matches!(lower.as_str(), ".inf" | "-.inf" | ".nan")).then_some(K::Number)
}

/// Tokens of a YAML / TOML value starting at `i`.
fn data_value(line: &str, mut i: usize, toml: bool, st: &mut HighlightState, out: &mut Tokens) {
    let b = line.as_bytes();
    let n = b.len();
    while i < n {
        let c = b[i];
        if is_ws(c) {
            i += 1;
            continue;
        }
        if c == b'#' && (i == 0 || is_ws(b[i - 1]) || toml) {
            push(out, i..n, K::Comment);
            return;
        }
        if toml && (c == b'"' || c == b'\'') && b[i..].starts_with(&[c, c, c]) {
            match find_triple(b, i + 3, c) {
                Some(end) => {
                    push(out, i..end, K::String);
                    i = end;
                }
                None => {
                    push(out, i..n, K::String);
                    st.set(TRIPLE, c as u32);
                    return;
                }
            }
            continue;
        }
        if c == b'"' || c == b'\'' {
            let end = if c == b'\'' {
                b[i + 1..].iter().position(|&x| x == b'\'').map_or(n, |p| i + p + 2)
            } else {
                find_quote(b, i + 1, b'"').unwrap_or(n).min(n)
            };
            push(out, i..end, K::String);
            i = end;
            continue;
        }
        if matches!(c, b'[' | b']' | b'{' | b'}' | b',') {
            push(out, i..i + 1, K::Punctuation);
            i += 1;
            continue;
        }
        if c == b'=' || ((c == b'|' || c == b'>') && !toml) {
            push(out, i..i + 1, K::Operator);
            i += 1;
            continue;
        }
        if !toml && (c == b'&' || c == b'*') && i + 1 < n && !is_ws(b[i + 1]) {
            let mut e = i + 1;
            while e < n && !is_ws(b[e]) && !matches!(b[e], b',' | b']' | b'}') {
                e += 1;
            }
            push(out, i..e, K::Attribute);
            i = e;
            continue;
        }
        if !toml && c == b'!' {
            let mut e = i + 1;
            while e < n && !is_ws(b[e]) {
                e += 1;
            }
            push(out, i..e, K::Type);
            i = e;
            continue;
        }
        // plain word
        let mut e = i;
        while e < n && !is_ws(b[e]) && !matches!(b[e], b',' | b']' | b'}' | b'=' | b'[' | b'{') {
            e = next_char(b, e);
        }
        if e == i {
            i = next_char(b, i);
            continue;
        }
        let word = &line[i..e];
        let next = b.get(skip_ws(b, e)).copied();
        if toml && next == Some(b'=') {
            push(out, i..e, K::Property);
        } else if !toml && word.ends_with(':') && word.len() > 1 {
            push(out, i..e - 1, K::Property);
            push(out, e - 1..e, K::Punctuation);
        } else if let Some(k) = yaml_scalar_kind(word) {
            push(out, i..e, k);
        }
        i = e;
    }
}

fn yaml(line: &str, out: &mut Tokens) {
    let b = line.as_bytes();
    let n = b.len();
    let ws = skip_ws(b, 0);
    if ws == n {
        return;
    }
    if b[ws] == b'#' {
        push(out, ws..n, K::Comment);
        return;
    }
    let t = line[ws..].trim_end();
    if t == "---" || t == "..." {
        push(out, ws..ws + 3, K::Punctuation);
        return;
    }
    let mut i = ws;
    while i < n && b[i] == b'-' && (i + 1 == n || is_ws(b[i + 1])) {
        push(out, i..i + 1, K::Punctuation);
        i = skip_ws(b, i + 1);
    }
    if i < n {
        // key
        let mut key = None;
        if b[i] == b'"' || b[i] == b'\'' {
            if let Some(end) = find_quote(b, i + 1, b[i]) {
                let k = skip_ws(b, end.min(n));
                if k < n && b[k] == b':' && (k + 1 == n || is_ws(b[k + 1])) {
                    key = Some((end.min(n), k));
                }
            }
        } else if !matches!(b[i], b'[' | b'{' | b'&' | b'*' | b'!' | b'|' | b'>') {
            let mut k = i;
            while k < n {
                if b[k] == b':' && (k + 1 == n || is_ws(b[k + 1])) {
                    let mut ke = k;
                    while ke > i && is_ws(b[ke - 1]) {
                        ke -= 1;
                    }
                    key = Some((ke, k));
                    break;
                }
                if b[k] == b'#' && k > i && is_ws(b[k - 1]) {
                    break;
                }
                k += 1;
            }
        }
        if let Some((ke, colon)) = key {
            push(out, i..ke, K::Property);
            push(out, colon..colon + 1, K::Punctuation);
            i = colon + 1;
        }
    }
    let mut st = HighlightState::default();
    data_value(line, i, false, &mut st, out);
}

// ----- TOML ----------------------------------------------------------------

fn toml(line: &str, st: &mut HighlightState, out: &mut Tokens) {
    let b = line.as_bytes();
    let n = b.len();
    let mut i = 0;
    if st.mode() == TRIPLE {
        let q = st.arg() as u8;
        match find_triple(b, 0, q) {
            Some(end) => {
                push(out, 0..end, K::String);
                st.clear();
                i = end;
            }
            None => {
                push(out, 0..n, K::String);
                return;
            }
        }
    } else {
        st.clear();
    }
    i = skip_ws(b, i);
    if i < n && b[i] == b'[' && st.mode() == NORMAL && out.is_empty() {
        let double = b.get(i + 1) == Some(&b'[');
        let open = if double { 2 } else { 1 };
        let close = find_str(b, i + open, if double { b"]]" } else { b"]" }).unwrap_or(n);
        push(out, i..i + open, K::Punctuation);
        push(out, i + open..close, K::Type);
        let after = (close + open).min(n);
        push(out, close..after, K::Punctuation);
        data_value(line, after, true, st, out);
        return;
    }
    data_value(line, i, true, st, out);
}

// ----- HTML / XML -------------------------------------------------------------

fn markup(line: &str, st: &mut HighlightState, out: &mut Tokens) {
    let b = line.as_bytes();
    let n = b.len();
    let mut i = 0;
    if st.mode() == HTML_COMMENT {
        match find_str(b, 0, b"-->") {
            Some(p) => {
                push(out, 0..p + 3, K::Comment);
                i = p + 3;
                st.clear();
            }
            None => {
                push(out, 0..n, K::Comment);
                return;
            }
        }
    }
    let mut in_tag = st.mode() == HTML_TAG;
    st.clear();
    while i < n {
        let c = b[i];
        if in_tag {
            if is_ws(c) {
                i += 1;
            } else if b[i..].starts_with(b"/>") || b[i..].starts_with(b"?>") {
                push(out, i..i + 2, K::Punctuation);
                in_tag = false;
                i += 2;
            } else if c == b'>' {
                push(out, i..i + 1, K::Punctuation);
                in_tag = false;
                i += 1;
            } else if c == b'"' || c == b'\'' {
                let end = b[i + 1..].iter().position(|&x| x == c).map_or(n, |p| i + p + 2);
                push(out, i..end, K::String);
                i = end;
            } else if c == b'=' {
                push(out, i..i + 1, K::Operator);
                i += 1;
            } else {
                let mut e = i;
                while e < n && !is_ws(b[e]) && !matches!(b[e], b'=' | b'>' | b'/' | b'"' | b'\'') {
                    e = next_char(b, e);
                }
                if e == i {
                    e = next_char(b, i);
                }
                push(out, i..e, K::Attribute);
                i = e;
            }
            continue;
        }
        if b[i..].starts_with(b"<!--") {
            match find_str(b, i + 4, b"-->") {
                Some(p) => {
                    push(out, i..p + 3, K::Comment);
                    i = p + 3;
                }
                None => {
                    push(out, i..n, K::Comment);
                    st.set(HTML_COMMENT, 0);
                    return;
                }
            }
            continue;
        }
        if c == b'<' && i + 1 < n {
            let (open, name_start) = match b[i + 1] {
                b'/' | b'!' | b'?' => (2, i + 2),
                _ => (1, i + 1),
            };
            if name_start < n && b[name_start].is_ascii_alphabetic() {
                let mut e = name_start;
                while e < n && (b[e].is_ascii_alphanumeric() || matches!(b[e], b':' | b'_' | b'.' | b'-')) {
                    e += 1;
                }
                push(out, i..i + open, K::Punctuation);
                let kind = if matches!(b[i + 1], b'!' | b'?') { K::Keyword } else { K::Tag };
                push(out, name_start..e, kind);
                in_tag = true;
                i = e;
                continue;
            }
        }
        if c == b'&'
            && let Some(p) = b[i..(i + 12).min(n)].iter().position(|&x| x == b';')
            && p > 1
            && b[i + 1..i + p].iter().all(|x| x.is_ascii_alphanumeric() || *x == b'#')
        {
            push(out, i..i + p + 1, K::Constant);
            i += p + 1;
            continue;
        }
        i = next_char(b, i);
    }
    if in_tag {
        st.set(HTML_TAG, 0);
    }
}

// ----- CSS / SCSS ----------------------------------------------------------

fn css(line: &str, scss: bool, st: &mut HighlightState, out: &mut Tokens) {
    let b = line.as_bytes();
    let n = b.len();
    let mut i = 0;
    if st.mode() == BLOCK_COMMENT {
        match find_str(b, 0, b"*/") {
            Some(p) => {
                push(out, 0..p + 2, K::Comment);
                i = p + 2;
                st.clear();
            }
            None => {
                push(out, 0..n, K::Comment);
                return;
            }
        }
    }
    st.clear();
    let t = line.trim_end();
    let mut decl = !(t.ends_with('{') || t.ends_with(',')) && t.contains(':');
    while i < n {
        let c = b[i];
        if is_ws(c) {
            i += 1;
            continue;
        }
        if b[i..].starts_with(b"/*") {
            match find_str(b, i + 2, b"*/") {
                Some(p) => {
                    push(out, i..p + 2, K::Comment);
                    i = p + 2;
                }
                None => {
                    push(out, i..n, K::Comment);
                    st.set(BLOCK_COMMENT, 1);
                    return;
                }
            }
            continue;
        }
        if scss && b[i..].starts_with(b"//") {
            push(out, i..n, K::Comment);
            return;
        }
        if c == b'"' || c == b'\'' {
            let end = find_quote(b, i + 1, c).unwrap_or(n).min(n);
            push(out, i..end, K::String);
            i = end;
            continue;
        }
        if c == b'@' && i + 1 < n && b[i + 1].is_ascii_alphabetic() {
            let e = ident_end(line, i + 1, false, true);
            push(out, i..e, K::Keyword);
            i = e;
            continue;
        }
        if c == b'!' && line[i + 1..].trim_start().starts_with("important") {
            let s = skip_ws(b, i + 1);
            push(out, i..s + 9, K::Keyword);
            i = s + 9;
            continue;
        }
        if c == b'#' && i + 1 < n {
            let e = ident_end(line, i + 1, false, true);
            let hex = b[i + 1..e].iter().all(u8::is_ascii_hexdigit) && matches!(e - i - 1, 3 | 4 | 6 | 8);
            if e > i + 1 {
                push(out, i..e, if hex && decl { K::Number } else { K::Type });
                i = e;
                continue;
            }
        }
        if (c == b'$' || (c == b'-' && b.get(i + 1) == Some(&b'-'))) && i + 2 < n {
            let s = if c == b'$' { i + 1 } else { i + 2 };
            let e = ident_end(line, s, false, true);
            if e > s {
                push(out, i..e, K::Property);
                i = e;
                continue;
            }
        }
        let num_start = c.is_ascii_digit()
            || ((c == b'.' || c == b'-') && b.get(i + 1).is_some_and(u8::is_ascii_digit));
        if num_start && (i == 0 || !b[i - 1].is_ascii_alphanumeric()) {
            let mut e = i + 1;
            while e < n && (b[e].is_ascii_digit() || b[e] == b'.') {
                e += 1;
            }
            while e < n && (b[e].is_ascii_alphabetic() || b[e] == b'%') {
                e += 1;
            }
            push(out, i..e, K::Number);
            i = e;
            continue;
        }
        if c == b'.' && !decl && i + 1 < n && (b[i + 1].is_ascii_alphabetic() || b[i + 1] == b'_' || b[i + 1] == b'-') {
            let e = ident_end(line, i + 1, false, true);
            push(out, i..e, K::Type);
            i = e;
            continue;
        }
        if is_ident_start(line, i, false) || c == b'-' {
            let e = ident_end(line, i + usize::from(c == b'-'), false, true);
            let e = e.max(i + 1);
            let next = b.get(skip_ws(b, e)).copied();
            let kind = if next == Some(b'(') {
                Some(K::Function)
            } else if decl && next == Some(b':') {
                Some(K::Property)
            } else if !decl && i > 0 && b[i - 1] == b':' {
                Some(K::Keyword)
            } else if !decl {
                Some(K::Tag)
            } else {
                None
            };
            if let Some(k) = kind {
                push(out, i..e, k);
            }
            i = e;
            continue;
        }
        match c {
            b'{' => {
                decl = true;
                push(out, i..i + 1, K::Punctuation);
            }
            b'}' => {
                decl = false;
                push(out, i..i + 1, K::Punctuation);
            }
            b';' | b':' | b',' | b'(' | b')' | b'[' | b']' => push(out, i..i + 1, K::Punctuation),
            b'>' | b'+' | b'~' | b'*' | b'=' | b'&' => push(out, i..i + 1, K::Operator),
            _ => {}
        }
        i = next_char(b, i);
    }
}

// ----- Markdown ------------------------------------------------------------

fn markdown(line: &str, out: &mut Tokens) {
    let b = line.as_bytes();
    let n = b.len();
    let ws = skip_ws(b, 0);
    if ws == n {
        return;
    }
    let hashes = b[ws..].iter().take_while(|&&c| c == b'#').count();
    if ws <= 3 && (1..=6).contains(&hashes) && (ws + hashes == n || is_ws(b[ws + hashes])) {
        push(out, ws..n, K::Keyword);
        return;
    }
    if b[ws..].starts_with(b"```") || b[ws..].starts_with(b"~~~") {
        push(out, ws..n, K::Punctuation);
        return;
    }
    if b[ws] == b'>' {
        push(out, ws..n, K::Comment);
        return;
    }
    let mut i = ws;
    if matches!(b[i], b'-' | b'*' | b'+') && (i + 1 == n || is_ws(b[i + 1])) {
        push(out, i..i + 1, K::Punctuation);
        i += 1;
    } else if b[i].is_ascii_digit() {
        let mut k = i;
        while k < n && b[k].is_ascii_digit() {
            k += 1;
        }
        if k < n && (b[k] == b'.' || b[k] == b')') && (k + 1 == n || is_ws(b[k + 1])) {
            push(out, i..k + 1, K::Punctuation);
            i = k + 1;
        }
    }
    while i < n {
        let c = b[i];
        if c == b'`' {
            let run = b[i..].iter().take_while(|&&x| x == b'`').count();
            let pat = &b[i..i + run];
            let end = find_str(b, i + run, pat).map_or(n, |p| p + run);
            push(out, i..end, K::String);
            i = end;
        } else if b[i..].starts_with(b"**") || b[i..].starts_with(b"__") {
            match find_str(b, i + 2, &b[i..i + 2]) {
                Some(p) => {
                    push(out, i..p + 2, K::Type);
                    i = p + 2;
                }
                None => i += 2,
            }
        } else if b[i..].starts_with(b"[[") {
            let end = find_str(b, i + 2, b"]]").map_or(n, |p| p + 2);
            push(out, i..end, K::Function);
            i = end;
        } else if c == b'['
            && let Some(close) = b[i..].iter().position(|&x| x == b']').map(|p| i + p)
            && b.get(close + 1) == Some(&b'(')
        {
            let end = b[close..].iter().position(|&x| x == b')').map_or(n, |p| close + p + 1);
            push(out, i..close + 1, K::Function);
            push(out, close + 1..end, K::String);
            i = end;
        } else if c == b'#' && (i == 0 || is_ws(b[i - 1])) && b.get(i + 1).is_some_and(|x| x.is_ascii_alphanumeric()) {
            let e = ident_end(line, i + 1, false, true);
            push(out, i..e, K::Attribute);
            i = e;
        } else {
            i = next_char(b, i);
        }
    }
}

// ----- diff ----------------------------------------------------------------

fn diff(line: &str, out: &mut Tokens) {
    let n = line.len();
    if n == 0 {
        return;
    }
    if let Some(rest) = line.strip_prefix("@@") {
        let end = rest.find("@@").map_or(n, |p| p + 4);
        push(out, 0..end, K::Function);
        return;
    }
    let kind = if line.starts_with("+++") || line.starts_with("---") {
        K::Type
    } else if ["diff ", "index ", "new file", "deleted file", "similarity", "rename ", "old mode", "new mode"]
        .iter()
        .any(|p| line.starts_with(p))
    {
        K::Keyword
    } else if line.starts_with('+') {
        K::String
    } else if line.starts_with('-') {
        K::Attribute
    } else if line.starts_with('\\') {
        K::Comment
    } else {
        return;
    };
    push(out, 0..n, kind);
}

#[cfg(test)]
mod tests {
    use super::*;

    fn toks<'a>(lang: &str, line: &'a str, st: &mut HighlightState) -> Vec<(&'a str, TokenKind)> {
        let t = highlight_line(lang, line, st);
        check(line, &t);
        t.into_iter().map(|(r, k)| (&line[r], k)).collect()
    }

    fn one(lang: &str, line: &str) -> Vec<(String, TokenKind)> {
        let mut st = HighlightState::default();
        toks(lang, line, &mut st).into_iter().map(|(s, k)| (s.to_string(), k)).collect()
    }

    fn has(lang: &str, line: &str, text: &str, kind: TokenKind) -> bool {
        one(lang, line).iter().any(|(s, k)| s == text && *k == kind)
    }

    fn check(line: &str, t: &[(Range<usize>, TokenKind)]) {
        let mut last = 0;
        for (r, _) in t {
            assert!(r.start < r.end, "empty token {r:?} in {line:?}");
            assert!(r.start >= last, "overlap/unsorted {r:?} in {line:?}");
            assert!(r.end <= line.len());
            assert!(line.is_char_boundary(r.start) && line.is_char_boundary(r.end), "{r:?} in {line:?}");
            last = r.end;
        }
    }

    #[test]
    fn rust_tokens() {
        let l = r##"    pub fn render(&self) -> String { format!("# {}", self.title) } // done"##;
        assert!(has("rust", l, "pub", K::Keyword));
        assert!(has("rust", l, "fn", K::Keyword));
        assert!(has("rust", l, "render", K::Function));
        assert!(has("rust", l, "String", K::Type));
        assert!(has("rust", l, "format!", K::Function));
        assert!(has("rust", l, "\"# {}\"", K::String));
        assert!(has("rust", l, "title", K::Property));
        assert!(has("rust", l, "// done", K::Comment));
        assert!(has("rust", "#[derive(Debug, Clone)]", "#[derive(Debug, Clone)]", K::Attribute));
        assert!(has("rust", "let c = 'x'; fn f<'a>() {}", "'x'", K::String));
        assert!(has("rust", "let c = 'x'; fn f<'a>() {}", "'a", K::Attribute));
        assert!(has("rust", "let x = 0xFF_u8 + 1.5e3;", "0xFF_u8", K::Number));
        assert!(has("rust", "let x = 0xFF_u8 + 1.5e3;", "1.5e3", K::Number));
        assert!(has("rust", "for i in 0..10 {}", "0", K::Number));
        assert!(has("rust", "Some(x) => None,", "Some", K::Constant));
        assert!(has("rust", "const MAX_LEN: usize = 3;", "MAX_LEN", K::Constant));
    }

    #[test]
    fn swift_python_js_go() {
        assert!(has("swift", "struct Note: Identifiable {", "Note", K::Type));
        assert!(has("swift", "    @State var title: String // name", "@State", K::Attribute));
        assert!(has("swift", "    let id = UUID()", "UUID", K::Type));
        assert!(has("swift", "    let x = MAX_SIZE", "MAX_SIZE", K::Constant));
        assert!(has("python", "def greet(name): # hi", "greet", K::Function));
        assert!(has("python", "def greet(name): # hi", "# hi", K::Comment));
        assert!(has("python", "x = None if True else 1", "None", K::Constant));
        assert!(has("py", "@app.route('/')", "@app", K::Attribute));
        assert!(has("js", "const x = `tpl ${a}` + 'b';", "`tpl ${a}`", K::String));
        assert!(has("javascript", "function foo() { return null; }", "foo", K::Function));
        assert!(has("ts", "interface Props { a: string }", "string", K::Type));
        assert!(has("go", "func main() { fmt.Println(\"hi\") }", "Println", K::Function));
        assert!(has("go", "var x int64 = 1", "int64", K::Type));
    }

    #[test]
    fn other_languages() {
        assert!(has("c", "#include <stdio.h>", "#include", K::Attribute));
        assert!(has("c", "#include <stdio.h>", "<stdio.h>", K::String));
        assert!(has("cpp", "std::vector<int> v; // c", "int", K::Type));
        assert!(has("java", "@Override public void run() {}", "@Override", K::Attribute));
        assert!(has("kotlin", "fun main() { val x = 1 }", "main", K::Function));
        assert!(has("ruby", "def hello; puts :sym; end", ":sym", K::Constant));
        assert!(has("php", "$name = 'x';", "$name", K::Property));
        assert!(has("cs", "public class Foo { }", "Foo", K::Type));
        assert!(has("bash", "git commit -m \"msg\" --amend # c", "git", K::Function));
        assert!(has("bash", "git commit -m \"msg\" --amend # c", "--amend", K::Attribute));
        assert!(has("sh", "echo $HOME ${PATH}", "$HOME", K::Property));
        assert!(has("sh", "echo a#b # real", "# real", K::Comment));
        assert!(!has("sh", "echo a#b # real", "#b # real", K::Comment));
        assert!(has("sql", "SELECT id FROM users WHERE x = 'a' -- c", "SELECT", K::Keyword));
        assert!(has("sql", "select count(*) from t", "count", K::Function));
        assert!(has("sql", "SELECT id FROM users WHERE x = 'a' -- c", "-- c", K::Comment));
    }

    #[test]
    fn data_formats() {
        assert!(has("json", r#"{"key": "value", "n": -1.5, "ok": true}"#, r#""key""#, K::Property));
        assert!(has("json", r#"{"key": "value", "n": -1.5, "ok": true}"#, r#""value""#, K::String));
        assert!(has("json", r#"{"key": "value", "n": -1.5, "ok": true}"#, "-1.5", K::Number));
        assert!(has("json", r#"{"key": "value", "n": -1.5, "ok": true}"#, "true", K::Constant));
        assert!(has("yaml", "  name: Safire # app", "name", K::Property));
        assert!(has("yaml", "  name: Safire # app", "# app", K::Comment));
        assert!(has("yml", "- item: 42", "42", K::Number));
        assert!(has("yaml", "enabled: yes", "yes", K::Constant));
        assert!(has("toml", "[package]", "package", K::Type));
        assert!(has("toml", "name = \"safire\" # n", "name", K::Property));
        assert!(has("toml", "version = 2", "2", K::Number));
        assert!(has("html", r#"<a href="x">link</a>"#, "a", K::Tag));
        assert!(has("html", r#"<a href="x">link</a>"#, "href", K::Attribute));
        assert!(has("html", r#"<a href="x">link</a>"#, "\"x\"", K::String));
        assert!(has("xml", "<?xml version=\"1.0\"?>", "xml", K::Keyword));
        assert!(has("css", "  color: #fff; margin: 10px;", "color", K::Property));
        assert!(has("css", "  color: #fff; margin: 10px;", "#fff", K::Number));
        assert!(has("css", "  color: #fff; margin: 10px;", "10px", K::Number));
        assert!(has("css", ".note:hover {", ".note", K::Type));
        assert!(has("scss", "@media (max-width: 600px) {", "@media", K::Keyword));
        assert!(has("md", "# Title", "# Title", K::Keyword));
        assert!(has("markdown", "Use `code` and **bold** [[Link]]", "`code`", K::String));
        assert!(has("markdown", "Use `code` and **bold** [[Link]]", "**bold**", K::Type));
        assert!(has("diff", "+added line", "+added line", K::String));
        assert!(has("diff", "-removed", "-removed", K::Attribute));
        assert!(has("diff", "@@ -1,2 +1,3 @@ fn x", "@@ -1,2 +1,3 @@", K::Function));
    }

    #[test]
    fn generic_fallback() {
        assert!(has("unknownlang", "x = \"s\" // c", "\"s\"", K::String));
        assert!(has("", "x = 42 # c", "42", K::Number));
        assert!(has("", "x = 42 # c", "# c", K::Comment));
        assert!(has("whatever", "a // c", "// c", K::Comment));
    }

    #[test]
    fn multi_line_state() {
        let mut st = HighlightState::default();
        let t = toks("rust", "let a = 1; /* start", &mut st);
        assert_eq!(t.last().unwrap(), &("/* start", K::Comment));
        let t = toks("rust", "still /* nested */ comment", &mut st);
        assert_eq!(t, vec![("still /* nested */ comment", K::Comment)]);
        let t = toks("rust", "end */ let b = 2;", &mut st);
        assert_eq!(t[0], ("end */", K::Comment));
        assert!(t.contains(&("let", K::Keyword)));
        assert_eq!(st, HighlightState::default());

        let mut st = HighlightState::default();
        toks("python", "s = \"\"\"doc", &mut st);
        assert_eq!(toks("python", "middle # not a comment", &mut st), vec![("middle # not a comment", K::String)]);
        let t = toks("python", "end\"\"\" + x", &mut st);
        assert_eq!(t[0], ("end\"\"\"", K::String));

        let mut st = HighlightState::default();
        toks("js", "const s = `line one", &mut st);
        let t = toks("js", "two` + 1", &mut st);
        assert_eq!(t[0], ("two`", K::String));
        assert!(t.contains(&("1", K::Number)));

        let mut st = HighlightState::default();
        toks("html", "<!-- a", &mut st);
        assert_eq!(toks("html", "b --> <p>", &mut st)[0], ("b -->", K::Comment));
        let mut st = HighlightState::default();
        toks("html", "<div", &mut st);
        assert!(toks("html", "  class=\"x\">", &mut st).contains(&("class", K::Attribute)));

        let mut st = HighlightState::default();
        toks("css", "/* a", &mut st);
        assert_eq!(toks("css", "b */ p {", &mut st)[0], ("b */", K::Comment));
    }

    #[test]
    fn utf8_and_garbage() {
        let langs = [
            "rust", "swift", "js", "ts", "python", "go", "c", "cpp", "java", "kotlin", "ruby", "php", "cs", "bash",
            "json", "yaml", "toml", "sql", "html", "css", "scss", "md", "diff", "zzz",
        ];
        let lines = [
            "let имя = \"привет\"; // комментарий 🎉",
            "'", "\"", "`", "'\\", "/*", "*/", "<!--", "<", "<a", "&", "#", "#[", "$", "${", "@", "0x", ".5", "1e", "-",
            "--", "\\", "'é'", "'🎉", "#!/bin/sh", "a:b:c", "[[", "**", "@@", "\u{FEFF}x", "x\ty\r",
        ];
        for lang in langs {
            let mut st = HighlightState::default();
            for l in lines {
                let t = highlight_line(lang, l, &mut st);
                check(l, &t);
            }
        }
    }
}
