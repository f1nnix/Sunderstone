import AppKit

/// Lightweight regex-based syntax highlighter for fenced code blocks.
enum CodeHighlighter {
    enum TokenType { case keyword, string, comment, number, type, function, attribute, property, punctuation }

    static func color(_ t: TokenType) -> NSColor {
        switch t {
        case .keyword: return NSColor.dynamic(light: NSColor(hex: 0xA626A4), dark: NSColor(hex: 0xC678DD))
        case .string: return NSColor.dynamic(light: NSColor(hex: 0x50A14F), dark: NSColor(hex: 0x98C379))
        case .comment: return NSColor.dynamic(light: NSColor(hex: 0xA0A1A7), dark: NSColor(hex: 0x7F848E))
        case .number: return NSColor.dynamic(light: NSColor(hex: 0x986801), dark: NSColor(hex: 0xD19A66))
        case .type: return NSColor.dynamic(light: NSColor(hex: 0xC18401), dark: NSColor(hex: 0xE5C07B))
        case .function: return NSColor.dynamic(light: NSColor(hex: 0x4078F2), dark: NSColor(hex: 0x61AFEF))
        case .attribute: return NSColor.dynamic(light: NSColor(hex: 0xE45649), dark: NSColor(hex: 0xE06C75))
        case .property: return NSColor.dynamic(light: NSColor(hex: 0xE45649), dark: NSColor(hex: 0xE06C75))
        case .punctuation: return NSColor.dynamic(light: NSColor(hex: 0x383A42), dark: NSColor(hex: 0xABB2BF))
        }
    }

    private struct Grammar {
        var rules: [(NSRegularExpression, TokenType, Int)]  // regex, type, capture group
    }

    private static var cache: [String: Grammar] = [:]

    private static func re(_ p: String, _ opts: NSRegularExpression.Options = []) -> NSRegularExpression {
        try! NSRegularExpression(pattern: p, options: opts)
    }

    private static func keywords(_ words: String) -> NSRegularExpression {
        let list = words.split(separator: " ").joined(separator: "|")
        return re("\\b(?:\(list))\\b")
    }

    private static let cStyleComment = re("//[^\\n]*|/\\*[\\s\\S]*?\\*/")
    private static let hashComment = re("#[^\\n]*")
    private static let dqString = re("\"(?:[^\"\\\\\\n]|\\\\.)*\"")
    private static let sqString = re("'(?:[^'\\\\\\n]|\\\\.)*'")
    private static let btString = re("`(?:[^`\\\\]|\\\\.)*`")
    private static let number = re("\\b(?:0x[0-9a-fA-F_]+|\\d[\\d_]*(?:\\.\\d+)?(?:[eE][+-]?\\d+)?)\\b")
    private static let typeName = re("\\b[A-Z][A-Za-z0-9_]*\\b")
    private static let funcCall = re("\\b([a-zA-Z_][A-Za-z0-9_]*)\\s*(?=\\()")
    private static let attribute = re("@[A-Za-z_][A-Za-z0-9_]*")

    private static func grammar(for rawLang: String) -> Grammar? {
        let lang = normalize(rawLang)
        if let g = cache[lang] { return g }
        var rules: [(NSRegularExpression, TokenType, Int)] = []
        switch lang {
        case "swift":
            rules = [(cStyleComment, .comment, 0), (dqString, .string, 0), (attribute, .attribute, 0),
                     (keywords("let var func class struct enum protocol extension import return if else guard switch case default for while repeat in where throws throw try catch do defer self Self init deinit static private fileprivate internal public open final override mutating inout as is nil true false some any async await actor typealias associatedtype subscript weak unowned lazy break continue fallthrough"), .keyword, 0),
                     (typeName, .type, 0), (funcCall, .function, 1), (number, .number, 0)]
        case "javascript", "typescript":
            rules = [(cStyleComment, .comment, 0), (dqString, .string, 0), (sqString, .string, 0), (btString, .string, 0),
                     (keywords("const let var function return if else for while do switch case default break continue new class extends import export from as async await try catch finally throw typeof instanceof in of this super null undefined true false interface type enum implements public private protected readonly static yield delete void"), .keyword, 0),
                     (typeName, .type, 0), (funcCall, .function, 1), (number, .number, 0)]
        case "python":
            rules = [(hashComment, .comment, 0), (re("\"\"\"[\\s\\S]*?\"\"\"|'''[\\s\\S]*?'''"), .string, 0), (dqString, .string, 0), (sqString, .string, 0),
                     (attribute, .attribute, 0),
                     (keywords("def class return if elif else for while in not and or is import from as with try except finally raise pass break continue lambda yield global nonlocal None True False async await assert del self"), .keyword, 0),
                     (typeName, .type, 0), (funcCall, .function, 1), (number, .number, 0)]
        case "go":
            rules = [(cStyleComment, .comment, 0), (dqString, .string, 0), (btString, .string, 0),
                     (keywords("package import func return if else for range switch case default break continue go defer chan select struct interface map type var const nil true false fallthrough goto"), .keyword, 0),
                     (keywords("int int8 int16 int32 int64 uint uint8 uint16 uint32 uint64 float32 float64 string bool byte rune error any"), .type, 0),
                     (typeName, .type, 0), (funcCall, .function, 1), (number, .number, 0)]
        case "rust":
            rules = [(cStyleComment, .comment, 0), (dqString, .string, 0),
                     (keywords("fn let mut pub use mod struct enum impl trait for while loop if else match return break continue as in ref move self Self crate super where unsafe async await dyn const static type true false"), .keyword, 0),
                     (re("#!?\\[[^\\]]*\\]"), .attribute, 0),
                     (typeName, .type, 0), (funcCall, .function, 1), (number, .number, 0)]
        case "c", "cpp", "java", "kotlin", "csharp", "objc":
            rules = [(cStyleComment, .comment, 0), (dqString, .string, 0), (sqString, .string, 0), (re("^\\s*#\\w+", [.anchorsMatchLines]), .attribute, 0), (attribute, .attribute, 0),
                     (keywords("int char float double void long short unsigned signed const static struct union enum typedef return if else for while do switch case default break continue sizeof class public private protected virtual override new delete this namespace using template typename try catch throw true false null nullptr auto bool val var fun package import interface extends implements final abstract when object data suspend in is"), .keyword, 0),
                     (typeName, .type, 0), (funcCall, .function, 1), (number, .number, 0)]
        case "ruby":
            rules = [(hashComment, .comment, 0), (dqString, .string, 0), (sqString, .string, 0),
                     (keywords("def end class module if elsif else unless while until for in do return yield begin rescue ensure raise self nil true false and or not then case when require attr_accessor"), .keyword, 0),
                     (re(":[a-zA-Z_]\\w*"), .number, 0), (typeName, .type, 0), (number, .number, 0)]
        case "shell":
            rules = [(hashComment, .comment, 0), (dqString, .string, 0), (sqString, .string, 0),
                     (keywords("if then else elif fi for while do done case esac function return in export local echo cd exit set unset source sudo"), .keyword, 0),
                     (re("\\$\\{?[A-Za-z_][A-Za-z0-9_]*\\}?"), .property, 0), (re("(?<=\\s)--?[A-Za-z][\\w-]*"), .attribute, 0), (number, .number, 0)]
        case "json":
            rules = [(re("\"(?:[^\"\\\\]|\\\\.)*\"(?=\\s*:)"), .property, 0), (dqString, .string, 0),
                     (keywords("true false null"), .keyword, 0), (number, .number, 0)]
        case "yaml":
            rules = [(hashComment, .comment, 0), (re("^\\s*-?\\s*([A-Za-z0-9_.-]+)(?=\\s*:)", [.anchorsMatchLines]), .property, 1),
                     (dqString, .string, 0), (sqString, .string, 0), (keywords("true false null yes no"), .keyword, 0), (number, .number, 0)]
        case "sql":
            rules = [(re("--[^\\n]*"), .comment, 0), (sqString, .string, 0),
                     (re("\\b(?i:select|from|where|and|or|not|insert|into|values|update|set|delete|create|table|drop|alter|join|left|right|inner|outer|on|group|by|order|having|limit|offset|as|distinct|union|all|null|is|in|like|primary|key|foreign|references|index|view|case|when|then|else|end|count|sum|avg|min|max|exists|returning)\\b"), .keyword, 0),
                     (number, .number, 0)]
        case "html", "xml":
            rules = [(re("<!--[\\s\\S]*?-->"), .comment, 0), (re("</?([A-Za-z][\\w:-]*)"), .keyword, 1),
                     (re("\\s([A-Za-z_:][\\w:.-]*)(?==)"), .attribute, 1), (dqString, .string, 0), (sqString, .string, 0)]
        case "css":
            rules = [(re("/\\*[\\s\\S]*?\\*/"), .comment, 0), (re("([a-z-]+)(?=\\s*:)"), .property, 1),
                     (re("[.#][A-Za-z_][\\w-]*"), .type, 0), (dqString, .string, 0), (re("#[0-9a-fA-F]{3,8}\\b|\\b\\d+(?:\\.\\d+)?(?:px|em|rem|%|vh|vw|s|ms)?\\b"), .number, 0)]
        case "markdown":
            rules = [(re("^#{1,6} .*$", [.anchorsMatchLines]), .keyword, 0), (re("\\*\\*[^*]+\\*\\*"), .type, 0), (re("`[^`]+`"), .string, 0), (re("\\[\\[[^\\]]+\\]\\]"), .function, 0)]
        default:
            return nil
        }
        let g = Grammar(rules: rules)
        cache[lang] = g
        return g
    }

    static func normalize(_ lang: String) -> String {
        switch lang.lowercased() {
        case "js", "jsx", "javascript", "mjs", "node": return "javascript"
        case "ts", "tsx", "typescript": return "typescript"
        case "py", "python", "python3": return "python"
        case "golang", "go": return "go"
        case "rs", "rust": return "rust"
        case "c", "h": return "c"
        case "cpp", "c++", "cc", "hpp": return "cpp"
        case "java": return "java"
        case "kt", "kotlin": return "kotlin"
        case "cs", "csharp", "c#": return "csharp"
        case "m", "objc", "objective-c": return "objc"
        case "rb", "ruby": return "ruby"
        case "sh", "bash", "zsh", "shell", "console", "fish": return "shell"
        case "json", "jsonc", "json5": return "json"
        case "yml", "yaml": return "yaml"
        case "sql", "postgres", "mysql", "sqlite": return "sql"
        case "html", "xml", "svg", "plist": return "html"
        case "css", "scss", "less": return "css"
        case "md", "markdown": return "markdown"
        case "swift": return "swift"
        default: return lang.lowercased()
        }
    }

    /// Applies colors to `range` of `storage` (already set to the base code color).
    static func highlight(_ storage: NSMutableAttributedString, range: NSRange, language: String) {
        guard range.length > 0, let g = grammar(for: language) else { return }
        let text = storage.mutableString.substring(with: range)
        let local = NSRange(location: 0, length: (text as NSString).length)
        var taken = IndexSet()
        for (regex, type, group) in g.rules {
            regex.enumerateMatches(in: text, options: [], range: local) { m, _, _ in
                guard let m else { return }
                let rr = group < m.numberOfRanges ? m.range(at: group) : m.range
                guard rr.location != NSNotFound, rr.length > 0 else { return }
                let set = IndexSet(integersIn: rr.location..<(rr.location + rr.length))
                if !taken.intersection(set).isEmpty { return }
                taken.formUnion(set)
                var attrs: [NSAttributedString.Key: Any] = [.foregroundColor: color(type)]
                if type == .comment, let f = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont {
                    attrs[.font] = f.adding(.italic)
                }
                storage.addAttributes(attrs, range: NSRange(location: range.location + rr.location, length: rr.length))
            }
        }
    }
}
