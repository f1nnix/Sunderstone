//! Language tables for the code engine and the fence-name → scanner mapping
//! (Swift `HighlightLanguages.swift`).

use std::sync::LazyLock;

use super::{AsciiSet, ShortPattern, TokenKind, WordTable};

#[derive(Clone, Copy)]
pub(super) enum Lang {
    Code(&'static Spec),
    Json,
    Yaml,
    Toml,
    Markup,
    Css { scss: bool },
    Markdown,
    Diff,
}

/// The scanner for a fence info string: trimmed, ASCII case-insensitive.
pub(super) fn language(name: &str) -> Lang {
    if let Some(lang) = by_name(name) {
        return lang;
    }
    let trimmed = name.trim();
    if trimmed.len() > 16 {
        return Lang::Code(&GENERIC);
    }
    by_name(&trimmed.to_ascii_lowercase()).unwrap_or(Lang::Code(&GENERIC))
}

fn by_name(name: &str) -> Option<Lang> {
    Some(match name {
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
        // Queries over notes (TABLE … FROM … WHERE) read like SQL.
        "sql" | "mysql" | "postgres" | "postgresql" | "sqlite" | "plsql" | "tsql" | "dataview" => Lang::Code(&SQL),
        "json" | "jsonc" | "json5" => Lang::Json,
        "yaml" | "yml" => Lang::Yaml,
        "toml" => Lang::Toml,
        "html" | "htm" | "xml" | "svg" | "xhtml" | "plist" | "vue" => Lang::Markup,
        "css" => Lang::Css { scss: false },
        "scss" | "sass" | "less" => Lang::Css { scss: true },
        "md" | "markdown" => Lang::Markdown,
        "diff" | "patch" => Lang::Diff,
        _ => return None,
    })
}

// ----- specs ------------------------------------------------------------------

type Words = &'static [&'static str];

/// A language description for the code engine, as written in the tables.
struct SpecConfig {
    keywords: Words,
    types: Words,
    constants: Words,
    line_comments: Words,
    block_comment: Option<(&'static str, &'static str)>,
    nested_comments: bool,
    /// A `#` comment must start a word (shell, generic).
    hash_needs_space: bool,
    quotes: &'static str,
    /// Quote chars that may form `"""` multi-line strings.
    triple_quotes: &'static str,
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
    fn_keywords: Words,
    /// The identifier after one of these is a type name.
    type_keywords: Words,
}

const BASE: SpecConfig = SpecConfig {
    keywords: &[],
    types: &[],
    constants: &[],
    line_comments: &["//"],
    block_comment: Some(("/*", "*/")),
    nested_comments: false,
    hash_needs_space: false,
    quotes: "\"'",
    triple_quotes: "",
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

/// A compiled `SpecConfig`: word tables and code-unit patterns for scanning.
pub(super) struct Spec {
    /// Keywords, types and constants; lowercased when `case_insensitive`.
    pub(super) keywords: WordTable,
    pub(super) types: WordTable,
    pub(super) constants: WordTable,
    pub(super) line_comments: Vec<ShortPattern>,
    pub(super) block_comment: Option<(ShortPattern, ShortPattern)>,
    pub(super) nested_comments: bool,
    pub(super) hash_needs_space: bool,
    pub(super) quotes: AsciiSet,
    pub(super) triple_quotes: AsciiSet,
    pub(super) multiline_backtick: bool,
    pub(super) multiline_dq: bool,
    pub(super) rust: bool,
    pub(super) case_insensitive: bool,
    pub(super) cap_types: bool,
    pub(super) at_kind: Option<TokenKind>,
    pub(super) preprocessor: bool,
    pub(super) dollar_vars: bool,
    pub(super) ident_dollar: bool,
    pub(super) shell: bool,
    pub(super) ruby_symbols: bool,
    /// Matched case-sensitively.
    pub(super) fn_keywords: WordTable,
    pub(super) type_keywords: WordTable,
}

impl Spec {
    fn new(c: &SpecConfig) -> Spec {
        let ci = c.case_insensitive;
        Spec {
            keywords: WordTable::new(c.keywords, ci),
            types: WordTable::new(c.types, ci),
            constants: WordTable::new(c.constants, ci),
            line_comments: c.line_comments.iter().map(|s| ShortPattern::new(s)).collect(),
            block_comment: c.block_comment.map(|(o, z)| (ShortPattern::new(o), ShortPattern::new(z))),
            nested_comments: c.nested_comments,
            hash_needs_space: c.hash_needs_space,
            quotes: AsciiSet::new(c.quotes),
            triple_quotes: AsciiSet::new(c.triple_quotes),
            multiline_backtick: c.multiline_backtick,
            multiline_dq: c.multiline_dq,
            rust: c.rust,
            case_insensitive: ci,
            cap_types: c.cap_types,
            at_kind: c.at_kind,
            preprocessor: c.preprocessor,
            dollar_vars: c.dollar_vars,
            ident_dollar: c.ident_dollar,
            shell: c.shell,
            ruby_symbols: c.ruby_symbols,
            fn_keywords: WordTable::new(c.fn_keywords, false),
            type_keywords: WordTable::new(c.type_keywords, false),
        }
    }
}

static GENERIC: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
        line_comments: &["//", "#"],
        block_comment: None,
        hash_needs_space: true,
        quotes: "\"'`",
        cap_types: false,
        ..BASE
    })
});

static RUST: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
        keywords: &[
            "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "fn",
            "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return", "self",
            "Self", "static", "struct", "super", "trait", "type", "union", "unsafe", "use", "where", "while",
            "yield", "macro_rules",
        ],
        types: &[
            "bool", "char", "str", "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128",
            "isize", "f32", "f64",
        ],
        constants: &["true", "false", "None", "Some", "Ok", "Err"],
        nested_comments: true,
        quotes: "\"",
        multiline_dq: true,
        rust: true,
        fn_keywords: &["fn"],
        type_keywords: &["struct", "enum", "trait", "type", "union"],
        ..BASE
    })
});

static SWIFT: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
        keywords: &[
            "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init",
            "inout", "internal", "let", "open", "operator", "private", "precedencegroup", "protocol", "public",
            "rethrows", "static", "struct", "subscript", "typealias", "var", "break", "case", "catch", "continue",
            "default", "defer", "do", "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return",
            "throw", "switch", "where", "while", "as", "await", "async", "is", "super", "self", "Self", "throws",
            "try", "some", "any", "actor", "final", "lazy", "mutating", "nonmutating", "override", "required",
            "convenience", "weak", "unowned", "dynamic", "indirect", "get", "set", "willSet", "didSet",
            "nonisolated",
        ],
        constants: &["true", "false", "nil"],
        nested_comments: true,
        quotes: "\"",
        triple_quotes: "\"",
        at_kind: Some(TokenKind::Attribute),
        fn_keywords: &["func"],
        type_keywords: &["class", "struct", "enum", "protocol", "extension", "actor", "typealias"],
        ..BASE
    })
});

const JS_CONFIG: SpecConfig = SpecConfig {
    keywords: &[
        "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default", "delete",
        "do", "else", "export", "extends", "finally", "for", "from", "function", "if", "import", "in", "instanceof",
        "let", "new", "of", "return", "static", "super", "switch", "this", "throw", "try", "typeof", "var", "void",
        "while", "with", "yield", "get", "set", "as",
    ],
    constants: &["true", "false", "null", "undefined", "NaN", "Infinity"],
    quotes: "\"'`",
    multiline_backtick: true,
    at_kind: Some(TokenKind::Attribute),
    ident_dollar: true,
    fn_keywords: &["function"],
    type_keywords: &["class", "extends"],
    ..BASE
};

static JS: LazyLock<Spec> = LazyLock::new(|| Spec::new(&JS_CONFIG));

static TS: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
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
        ..JS_CONFIG
    })
});

static PYTHON: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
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
        triple_quotes: "\"'",
        at_kind: Some(TokenKind::Attribute),
        fn_keywords: &["def"],
        type_keywords: &["class"],
        ..BASE
    })
});

static GO: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
        keywords: &[
            "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func",
            "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct",
            "switch", "type", "var",
        ],
        types: &[
            "bool", "byte", "complex64", "complex128", "error", "float32", "float64", "int", "int8", "int16", "int32",
            "int64", "rune", "string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "any",
        ],
        constants: &["true", "false", "nil", "iota"],
        quotes: "\"'`",
        multiline_backtick: true,
        cap_types: false,
        fn_keywords: &["func"],
        type_keywords: &["type"],
        ..BASE
    })
});

const C_CONFIG: SpecConfig = SpecConfig {
    keywords: &[
        "auto", "break", "case", "const", "continue", "default", "do", "else", "enum", "extern", "for", "goto", "if",
        "inline", "register", "restrict", "return", "sizeof", "static", "struct", "switch", "typedef", "union",
        "volatile", "while",
    ],
    types: &[
        "char", "double", "float", "int", "long", "short", "signed", "unsigned", "void", "bool", "_Bool", "size_t",
        "ssize_t", "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t", "uint64_t",
        "uintptr_t", "intptr_t", "ptrdiff_t", "wchar_t",
    ],
    constants: &["NULL", "true", "false"],
    preprocessor: true,
    at_kind: Some(TokenKind::Keyword),
    type_keywords: &["struct", "enum", "union"],
    ..BASE
};

static C: LazyLock<Spec> = LazyLock::new(|| Spec::new(&C_CONFIG));

static CPP: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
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
        ..C_CONFIG
    })
});

static JAVA: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
        keywords: &[
            "abstract", "assert", "break", "case", "catch", "class", "const", "continue", "default", "do", "else",
            "enum", "extends", "final", "finally", "for", "goto", "if", "implements", "import", "instanceof",
            "interface", "native", "new", "package", "private", "protected", "public", "return", "static",
            "strictfp", "super", "switch", "synchronized", "this", "throw", "throws", "transient", "try", "volatile",
            "while", "var", "record", "sealed", "permits", "yield",
        ],
        types: &["boolean", "byte", "char", "double", "float", "int", "long", "short", "void"],
        constants: &["true", "false", "null"],
        triple_quotes: "\"",
        at_kind: Some(TokenKind::Attribute),
        type_keywords: &["class", "interface", "enum", "record", "extends", "implements"],
        ..BASE
    })
});

static KOTLIN: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
        keywords: &[
            "as", "break", "class", "continue", "do", "else", "for", "fun", "if", "in", "interface", "is", "object",
            "package", "return", "super", "this", "throw", "try", "typealias", "typeof", "val", "var", "when",
            "while", "by", "catch", "constructor", "delegate", "dynamic", "field", "file", "finally", "get", "import",
            "init", "param", "property", "receiver", "set", "setparam", "where", "actual", "abstract", "annotation",
            "companion", "const", "crossinline", "data", "enum", "expect", "external", "final", "infix", "inline",
            "inner", "internal", "lateinit", "noinline", "open", "operator", "out", "override", "private",
            "protected", "public", "reified", "sealed", "suspend", "tailrec", "vararg",
        ],
        constants: &["true", "false", "null"],
        triple_quotes: "\"",
        at_kind: Some(TokenKind::Attribute),
        fn_keywords: &["fun"],
        type_keywords: &["class", "interface", "object", "typealias"],
        ..BASE
    })
});

static RUBY: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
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
        at_kind: Some(TokenKind::Property),
        dollar_vars: true,
        ruby_symbols: true,
        fn_keywords: &["def"],
        type_keywords: &["class", "module"],
        ..BASE
    })
});

static PHP: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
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
    })
});

static CSHARP: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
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
        triple_quotes: "\"",
        preprocessor: true,
        type_keywords: &["class", "struct", "interface", "enum", "record"],
        ..BASE
    })
});

static SHELL: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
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
    })
});

static SQL: LazyLock<Spec> = LazyLock::new(|| {
    Spec::new(&SpecConfig {
        keywords: &[
            "select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set", "delete",
            "create", "table", "drop", "alter", "add", "column", "join", "left", "right", "inner", "outer", "full",
            "cross", "on", "group", "by", "order", "having", "limit", "offset", "as", "distinct", "union", "all",
            "is", "in", "like", "ilike", "between", "exists", "case", "when", "then", "else", "end", "primary",
            "key", "foreign", "references", "index", "view", "unique", "default", "check", "constraint", "if",
            "begin", "commit", "rollback", "transaction", "with", "recursive", "returning", "asc", "desc", "database",
            "schema", "grant", "revoke", "cascade", "natural", "using", "over", "partition", "window", "replace",
            "trigger", "function", "procedure", "returns", "declare", "language", "explain", "analyze",
        ],
        types: &[
            "int", "integer", "bigint", "smallint", "tinyint", "serial", "bigserial", "decimal", "numeric", "real",
            "float", "double", "precision", "varchar", "char", "text", "boolean", "bool", "date", "time", "timestamp",
            "timestamptz", "interval", "uuid", "json", "jsonb", "blob", "bytea",
        ],
        constants: &["null", "true", "false"],
        line_comments: &["--"],
        case_insensitive: true,
        cap_types: false,
        ..BASE
    })
});
