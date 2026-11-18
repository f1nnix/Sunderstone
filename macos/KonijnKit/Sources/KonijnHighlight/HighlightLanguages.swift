// Language tables for the code engine and the fence-name → scanner mapping.

enum Lang: Sendable {
    case code(Spec)
    case json
    case yaml
    case toml
    case markup
    case css(scss: Bool)
    case markdown
    case diff
}

/// The scanner for a fence info string: trimmed, ASCII case-insensitive.
func language(of name: String) -> Lang {
    if let lang = langTable[name] {
        return lang
    }
    let all = name.unicodeScalars
    var start = all.startIndex
    var end = all.endIndex
    while start < end && all[start].properties.isWhitespace {
        start = all.index(after: start)
    }
    while end > start && all[all.index(before: end)].properties.isWhitespace {
        end = all.index(before: end)
    }
    var lower = String.UnicodeScalarView()
    var utf8 = 0
    for s in all[start..<end] {
        utf8 += UTF8.width(s)
        if utf8 > 16 {
            return .code(Specs.generic)
        }
        lower.append(s.value &- 0x41 < 26 ? Unicode.Scalar(UInt8(s.value | 0x20)) : s)
    }
    return langTable[String(lower)] ?? .code(Specs.generic)
}

private let langTable: [String: Lang] = {
    var t: [String: Lang] = [:]
    func add(_ names: [String], _ lang: Lang) {
        for n in names {
            t[n] = lang
        }
    }
    add(["rust", "rs"], .code(Specs.rust))
    add(["swift"], .code(Specs.swift))
    add(["js", "javascript", "jsx", "mjs", "cjs", "node", "dataviewjs"], .code(Specs.js))
    add(["ts", "typescript", "tsx", "mts"], .code(Specs.ts))
    add(["python", "py", "python3", "py3"], .code(Specs.python))
    add(["go", "golang"], .code(Specs.go))
    add(["c", "h", "objc", "objective-c"], .code(Specs.c))
    add(["cpp", "c++", "cc", "cxx", "hpp", "hh"], .code(Specs.cpp))
    add(["java"], .code(Specs.java))
    add(["kotlin", "kt", "kts"], .code(Specs.kotlin))
    add(["ruby", "rb"], .code(Specs.ruby))
    add(["php"], .code(Specs.php))
    add(["cs", "csharp", "c#"], .code(Specs.csharp))
    add(["bash", "sh", "shell", "zsh", "fish", "console", "shellscript", "ksh"], .code(Specs.shell))
    // Dataview queries read like SQL (TABLE … FROM … WHERE).
    add(["sql", "mysql", "postgres", "postgresql", "sqlite", "plsql", "tsql", "dataview"], .code(Specs.sql))
    add(["json", "jsonc", "json5"], .json)
    add(["yaml", "yml"], .yaml)
    add(["toml"], .toml)
    add(["html", "htm", "xml", "svg", "xhtml", "plist", "vue"], .markup)
    add(["css"], .css(scss: false))
    add(["scss", "sass", "less"], .css(scss: true))
    add(["md", "markdown"], .markdown)
    add(["diff", "patch"], .diff)
    return t
}()

// MARK: - Specs

/// A language description for the code engine, as written in the tables.
struct SpecConfig: Sendable {
    var keywords: [String] = []
    var types: [String] = []
    var constants: [String] = []
    var lineComments: [String] = ["//"]
    var blockComment: (open: String, close: String)? = ("/*", "*/")
    var nestedComments = false
    /// A `#` comment must start a word (shell, generic).
    var hashNeedsSpace = false
    var quotes = "\"'"
    /// Quote chars that may form `"""` multi-line strings.
    var tripleQuotes = ""
    var multilineBacktick = false
    var multilineDQ = false
    /// Rust: `'a'` chars vs `'a` lifetimes, `name!` macros, `#[attr]`.
    var rust = false
    var caseInsensitive = false
    var capTypes = true
    /// `@name` → this kind.
    var atKind: TokenKind? = nil
    var preprocessor = false
    var dollarVars = false
    /// `$` is an identifier character.
    var identDollar = false
    var shell = false
    var rubySymbols = false
    /// The identifier after one of these is a function name.
    var fnKeywords: [String] = []
    /// The identifier after one of these is a type name.
    var typeKeywords: [String] = []

    /// `base` with `edit` applied (Rust's `Spec { …, ..BASE }`).
    static func with(_ base: SpecConfig = SpecConfig(), _ edit: (inout SpecConfig) -> Void) -> SpecConfig {
        var s = base
        edit(&s)
        return s
    }
}

/// A compiled `SpecConfig`: word tables and code-unit patterns for scanning.
final class Spec: Sendable {
    /// Keywords, types and constants; lowercased when `caseInsensitive`.
    let keywords: WordTable
    let types: WordTable
    let constants: WordTable
    let lineComments: [ShortPattern]
    let blockComment: (open: ShortPattern, close: ShortPattern)?
    let nestedComments: Bool
    let hashNeedsSpace: Bool
    let quotes: AsciiSet
    let tripleQuotes: AsciiSet
    let multilineBacktick: Bool
    let multilineDQ: Bool
    let rust: Bool
    let caseInsensitive: Bool
    let capTypes: Bool
    let atKind: TokenKind?
    let preprocessor: Bool
    let dollarVars: Bool
    let identDollar: Bool
    let shell: Bool
    let rubySymbols: Bool
    /// Matched case-sensitively, like the Rust code.
    let fnKeywords: WordTable
    let typeKeywords: WordTable

    init(_ c: SpecConfig) {
        let ci = c.caseInsensitive
        keywords = WordTable(c.keywords, lower: ci)
        types = WordTable(c.types, lower: ci)
        constants = WordTable(c.constants, lower: ci)
        lineComments = c.lineComments.map(ShortPattern.init)
        blockComment = c.blockComment.map { (ShortPattern($0.open), ShortPattern($0.close)) }
        nestedComments = c.nestedComments
        hashNeedsSpace = c.hashNeedsSpace
        quotes = AsciiSet(c.quotes)
        tripleQuotes = AsciiSet(c.tripleQuotes)
        multilineBacktick = c.multilineBacktick
        multilineDQ = c.multilineDQ
        rust = c.rust
        caseInsensitive = ci
        capTypes = c.capTypes
        atKind = c.atKind
        preprocessor = c.preprocessor
        dollarVars = c.dollarVars
        identDollar = c.identDollar
        shell = c.shell
        rubySymbols = c.rubySymbols
        fnKeywords = WordTable(c.fnKeywords)
        typeKeywords = WordTable(c.typeKeywords)
    }
}

enum Specs {
    static let generic = Spec(.with {
        $0.lineComments = ["//", "#"]
        $0.blockComment = nil
        $0.hashNeedsSpace = true
        $0.quotes = "\"'`"
        $0.capTypes = false
    })

    static let rust = Spec(.with {
        $0.keywords = [
            "as", "async", "await", "break", "const", "continue", "crate", "dyn", "else", "enum", "extern", "fn",
            "for", "if", "impl", "in", "let", "loop", "match", "mod", "move", "mut", "pub", "ref", "return",
            "self", "Self", "static", "struct", "super", "trait", "type", "union", "unsafe", "use", "where",
            "while", "yield", "macro_rules",
        ]
        $0.types = [
            "bool", "char", "str", "u8", "u16", "u32", "u64", "u128", "usize", "i8", "i16", "i32", "i64", "i128",
            "isize", "f32", "f64",
        ]
        $0.constants = ["true", "false", "None", "Some", "Ok", "Err"]
        $0.nestedComments = true
        $0.quotes = "\""
        $0.multilineDQ = true
        $0.rust = true
        $0.fnKeywords = ["fn"]
        $0.typeKeywords = ["struct", "enum", "trait", "type", "union"]
    })

    static let swift = Spec(.with {
        $0.keywords = [
            "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func", "import", "init",
            "inout", "internal", "let", "open", "operator", "private", "precedencegroup", "protocol", "public",
            "rethrows", "static", "struct", "subscript", "typealias", "var", "break", "case", "catch", "continue",
            "default", "defer", "do", "else", "fallthrough", "for", "guard", "if", "in", "repeat", "return",
            "throw", "switch", "where", "while", "as", "await", "async", "is", "super", "self", "Self", "throws",
            "try", "some", "any", "actor", "final", "lazy", "mutating", "nonmutating", "override", "required",
            "convenience", "weak", "unowned", "dynamic", "indirect", "get", "set", "willSet", "didSet",
            "nonisolated",
        ]
        $0.constants = ["true", "false", "nil"]
        $0.nestedComments = true
        $0.quotes = "\""
        $0.tripleQuotes = "\""
        $0.atKind = .attribute
        $0.fnKeywords = ["func"]
        $0.typeKeywords = ["class", "struct", "enum", "protocol", "extension", "actor", "typealias"]
    })

    private static let jsConfig = SpecConfig.with {
        $0.keywords = [
            "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default",
            "delete", "do", "else", "export", "extends", "finally", "for", "from", "function", "if", "import", "in",
            "instanceof", "let", "new", "of", "return", "static", "super", "switch", "this", "throw", "try",
            "typeof", "var", "void", "while", "with", "yield", "get", "set", "as",
        ]
        $0.constants = ["true", "false", "null", "undefined", "NaN", "Infinity"]
        $0.quotes = "\"'`"
        $0.multilineBacktick = true
        $0.atKind = .attribute
        $0.identDollar = true
        $0.fnKeywords = ["function"]
        $0.typeKeywords = ["class", "extends"]
    }

    static let js = Spec(jsConfig)

    static let ts = Spec(.with(jsConfig) {
        $0.keywords = [
            "async", "await", "break", "case", "catch", "class", "const", "continue", "debugger", "default",
            "delete", "do", "else", "export", "extends", "finally", "for", "from", "function", "if", "import", "in",
            "instanceof", "let", "new", "of", "return", "static", "super", "switch", "this", "throw", "try",
            "typeof", "var", "void", "while", "with", "yield", "get", "set", "as", "interface", "type", "enum",
            "implements", "namespace", "declare", "abstract", "private", "protected", "public", "readonly",
            "keyof", "infer", "is", "satisfies", "module", "override",
        ]
        $0.types = ["string", "number", "boolean", "any", "unknown", "never", "object", "bigint", "symbol"]
        $0.typeKeywords = ["class", "extends", "interface", "type", "enum", "implements"]
    })

    static let python = Spec(.with {
        $0.keywords = [
            "and", "as", "assert", "async", "await", "break", "class", "continue", "def", "del", "elif", "else",
            "except", "finally", "for", "from", "global", "if", "import", "in", "is", "lambda", "nonlocal", "not",
            "or", "pass", "raise", "return", "try", "while", "with", "yield", "match", "case", "self", "cls",
        ]
        $0.types = [
            "int", "float", "str", "bool", "list", "dict", "set", "tuple", "bytes", "object", "type", "complex",
            "frozenset", "bytearray",
        ]
        $0.constants = ["True", "False", "None"]
        $0.lineComments = ["#"]
        $0.blockComment = nil
        $0.tripleQuotes = "\"'"
        $0.atKind = .attribute
        $0.fnKeywords = ["def"]
        $0.typeKeywords = ["class"]
    })

    static let go = Spec(.with {
        $0.keywords = [
            "break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "for", "func",
            "go", "goto", "if", "import", "interface", "map", "package", "range", "return", "select", "struct",
            "switch", "type", "var",
        ]
        $0.types = [
            "bool", "byte", "complex64", "complex128", "error", "float32", "float64", "int", "int8", "int16",
            "int32", "int64", "rune", "string", "uint", "uint8", "uint16", "uint32", "uint64", "uintptr", "any",
        ]
        $0.constants = ["true", "false", "nil", "iota"]
        $0.quotes = "\"'`"
        $0.multilineBacktick = true
        $0.capTypes = false
        $0.fnKeywords = ["func"]
        $0.typeKeywords = ["type"]
    })

    private static let cConfig = SpecConfig.with {
        $0.keywords = [
            "auto", "break", "case", "const", "continue", "default", "do", "else", "enum", "extern", "for", "goto",
            "if", "inline", "register", "restrict", "return", "sizeof", "static", "struct", "switch", "typedef",
            "union", "volatile", "while",
        ]
        $0.types = [
            "char", "double", "float", "int", "long", "short", "signed", "unsigned", "void", "bool", "_Bool",
            "size_t", "ssize_t", "int8_t", "int16_t", "int32_t", "int64_t", "uint8_t", "uint16_t", "uint32_t",
            "uint64_t", "uintptr_t", "intptr_t", "ptrdiff_t", "wchar_t",
        ]
        $0.constants = ["NULL", "true", "false"]
        $0.preprocessor = true
        $0.atKind = .keyword
        $0.typeKeywords = ["struct", "enum", "union"]
    }

    static let c = Spec(cConfig)

    static let cpp = Spec(.with(cConfig) {
        $0.keywords = [
            "auto", "break", "case", "const", "continue", "default", "do", "else", "enum", "extern", "for", "goto",
            "if", "inline", "register", "return", "sizeof", "static", "struct", "switch", "typedef", "union",
            "volatile", "while", "alignas", "alignof", "asm", "catch", "class", "constexpr", "consteval",
            "const_cast", "decltype", "delete", "dynamic_cast", "explicit", "export", "friend", "mutable",
            "namespace", "new", "noexcept", "operator", "private", "protected", "public", "reinterpret_cast",
            "static_assert", "static_cast", "template", "this", "thread_local", "throw", "try", "typeid",
            "typename", "using", "virtual", "override", "final", "co_await", "co_return", "co_yield", "concept",
            "requires",
        ]
        $0.constants = ["NULL", "true", "false", "nullptr"]
        $0.typeKeywords = ["struct", "enum", "union", "class", "namespace"]
    })

    static let java = Spec(.with {
        $0.keywords = [
            "abstract", "assert", "break", "case", "catch", "class", "const", "continue", "default", "do", "else",
            "enum", "extends", "final", "finally", "for", "goto", "if", "implements", "import", "instanceof",
            "interface", "native", "new", "package", "private", "protected", "public", "return", "static",
            "strictfp", "super", "switch", "synchronized", "this", "throw", "throws", "transient", "try",
            "volatile", "while", "var", "record", "sealed", "permits", "yield",
        ]
        $0.types = ["boolean", "byte", "char", "double", "float", "int", "long", "short", "void"]
        $0.constants = ["true", "false", "null"]
        $0.tripleQuotes = "\""
        $0.atKind = .attribute
        $0.typeKeywords = ["class", "interface", "enum", "record", "extends", "implements"]
    })

    static let kotlin = Spec(.with {
        $0.keywords = [
            "as", "break", "class", "continue", "do", "else", "for", "fun", "if", "in", "interface", "is",
            "object", "package", "return", "super", "this", "throw", "try", "typealias", "typeof", "val", "var",
            "when", "while", "by", "catch", "constructor", "delegate", "dynamic", "field", "file", "finally", "get",
            "import", "init", "param", "property", "receiver", "set", "setparam", "where", "actual", "abstract",
            "annotation", "companion", "const", "crossinline", "data", "enum", "expect", "external", "final",
            "infix", "inline", "inner", "internal", "lateinit", "noinline", "open", "operator", "out", "override",
            "private", "protected", "public", "reified", "sealed", "suspend", "tailrec", "vararg",
        ]
        $0.constants = ["true", "false", "null"]
        $0.tripleQuotes = "\""
        $0.atKind = .attribute
        $0.fnKeywords = ["fun"]
        $0.typeKeywords = ["class", "interface", "object", "typealias"]
    })

    static let ruby = Spec(.with {
        $0.keywords = [
            "BEGIN", "END", "alias", "and", "begin", "break", "case", "class", "def", "defined?", "do", "else",
            "elsif", "end", "ensure", "for", "if", "in", "module", "next", "not", "or", "redo", "rescue", "retry",
            "return", "self", "super", "then", "undef", "unless", "until", "when", "while", "yield", "require",
            "require_relative", "include", "extend", "attr_accessor", "attr_reader", "attr_writer", "private",
            "protected", "public", "raise", "lambda", "proc", "loop",
        ]
        $0.constants = ["true", "false", "nil"]
        $0.lineComments = ["#"]
        $0.blockComment = nil
        $0.atKind = .property
        $0.dollarVars = true
        $0.rubySymbols = true
        $0.fnKeywords = ["def"]
        $0.typeKeywords = ["class", "module"]
    })

    static let php = Spec(.with {
        $0.keywords = [
            "abstract", "and", "array", "as", "break", "callable", "case", "catch", "class", "clone", "const",
            "continue", "declare", "default", "do", "echo", "else", "elseif", "empty", "enddeclare", "endfor",
            "endforeach", "endif", "endswitch", "endwhile", "extends", "final", "finally", "fn", "for", "foreach",
            "function", "global", "goto", "if", "implements", "include", "include_once", "instanceof",
            "insteadof", "interface", "isset", "list", "match", "namespace", "new", "or", "print", "private",
            "protected", "public", "readonly", "require", "require_once", "return", "static", "switch", "throw",
            "trait", "try", "unset", "use", "var", "while", "xor", "yield", "php",
        ]
        $0.types = ["int", "float", "string", "bool", "void", "mixed", "object", "iterable", "never"]
        $0.constants = ["true", "false", "null", "TRUE", "FALSE", "NULL"]
        $0.lineComments = ["//", "#"]
        $0.dollarVars = true
        $0.fnKeywords = ["function", "fn"]
        $0.typeKeywords = ["class", "interface", "trait", "extends", "implements", "new"]
    })

    static let csharp = Spec(.with {
        $0.keywords = [
            "abstract", "as", "base", "break", "case", "catch", "checked", "class", "const", "continue",
            "default", "delegate", "do", "else", "enum", "event", "explicit", "extern", "finally", "fixed", "for",
            "foreach", "goto", "if", "implicit", "in", "interface", "internal", "is", "lock", "namespace", "new",
            "operator", "out", "override", "params", "private", "protected", "public", "readonly", "ref",
            "return", "sealed", "sizeof", "stackalloc", "static", "struct", "switch", "this", "throw", "try",
            "typeof", "unchecked", "unsafe", "using", "virtual", "volatile", "while", "async", "await", "var",
            "dynamic", "get", "set", "init", "record", "yield", "where", "when", "nameof",
        ]
        $0.types = [
            "bool", "byte", "char", "decimal", "double", "float", "int", "long", "object", "sbyte", "short",
            "string", "uint", "ulong", "ushort", "void",
        ]
        $0.constants = ["true", "false", "null"]
        $0.tripleQuotes = "\""
        $0.preprocessor = true
        $0.typeKeywords = ["class", "struct", "interface", "enum", "record"]
    })

    static let shell = Spec(.with {
        $0.keywords = [
            "if", "then", "else", "elif", "fi", "for", "while", "until", "do", "done", "case", "esac", "function",
            "return", "in", "select", "time", "export", "local", "declare", "readonly", "typeset", "unset", "set",
            "shift", "break", "continue", "trap", "eval", "exec", "source", "alias",
        ]
        $0.constants = ["true", "false"]
        $0.lineComments = ["#"]
        $0.blockComment = nil
        $0.hashNeedsSpace = true
        $0.capTypes = false
        $0.dollarVars = true
        $0.shell = true
    })

    static let sql = Spec(.with {
        $0.keywords = [
            "select", "from", "where", "and", "or", "not", "insert", "into", "values", "update", "set", "delete",
            "create", "table", "drop", "alter", "add", "column", "join", "left", "right", "inner", "outer", "full",
            "cross", "on", "group", "by", "order", "having", "limit", "offset", "as", "distinct", "union", "all",
            "is", "in", "like", "ilike", "between", "exists", "case", "when", "then", "else", "end", "primary",
            "key", "foreign", "references", "index", "view", "unique", "default", "check", "constraint", "if",
            "begin", "commit", "rollback", "transaction", "with", "recursive", "returning", "asc", "desc",
            "database", "schema", "grant", "revoke", "cascade", "natural", "using", "over", "partition", "window",
            "replace", "trigger", "function", "procedure", "returns", "declare", "language", "explain", "analyze",
        ]
        $0.types = [
            "int", "integer", "bigint", "smallint", "tinyint", "serial", "bigserial", "decimal", "numeric", "real",
            "float", "double", "precision", "varchar", "char", "text", "boolean", "bool", "date", "time",
            "timestamp", "timestamptz", "interval", "uuid", "json", "jsonb", "blob", "bytea",
        ]
        $0.constants = ["null", "true", "false"]
        $0.lineComments = ["--"]
        $0.caseInsensitive = true
        $0.capTypes = false
    })
}
