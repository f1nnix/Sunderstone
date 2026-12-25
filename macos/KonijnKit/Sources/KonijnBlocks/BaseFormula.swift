// The formulas of a base: `note.kcal * note.weight / 100`,
// `file.hasTag("x")`, `labels.contains("y")`.

public import Foundation

public indirect enum BaseValue: Hashable, Sendable {
    case none
    case text(String)
    case number(Double)
    case check(Bool)
    /// With or without a time of day.
    case date(Date, time: Bool)
    /// A note or a file by the name a link has, and what it's shown as.
    case link(String, String)
    case list([BaseValue])
    /// The row's own file.
    case file

    public var isEmpty: Bool {
        switch self {
        case .none: true
        case .text(let s): s.isEmpty
        case .list(let l): l.isEmpty
        default: false
        }
    }

    var isTrue: Bool {
        switch self {
        case .none: false
        case .check(let b): b
        case .number(let n): n != 0
        case .text(let s): !s.isEmpty
        case .list(let l): !l.isEmpty
        default: true
        }
    }

    /// As it's shown.
    public var shown: String {
        switch self {
        case .none, .file: ""
        case .text(let s): s
        case .number(let n): Self.shown(n)
        case .check(let b): b ? "true" : "false"
        case .date(let d, let time): BaseDates.shown(d, time: time)
        case .link(_, let name): name
        case .list(let l): l.map(\.shown).joined(separator: ", ")
        }
    }

    static func shown(_ n: Double) -> String {
        guard n.isFinite else { return "" }
        if n == n.rounded(), abs(n) < 1e15 { return String(Int64(n)) }
        return String(Double(String(format: "%.10g", n)) ?? n)
    }

    var asNumber: Double? {
        switch self {
        case .number(let n): n
        case .check(let b): b ? 1 : 0
        case .text(let s): Double(s.trimmingCharacters(in: .whitespaces))
        case .date(let d, _): d.timeIntervalSince1970 * 1000
        default: nil
        }
    }

    func same(_ b: BaseValue) -> Bool {
        switch (self, b) {
        case (.none, .none): true
        case (.none, _): b.isEmpty && !Self.isList(b)
        case (_, .none): isEmpty && !Self.isList(self)
        case (.link(let x, _), .link(let y, _)): Self.name(x) == Self.name(y)
        case (.link(let x, let n), .text(let y)), (.text(let y), .link(let x, let n)): x == y || n == y
        case (.date(let x, _), .date(let y, _)): x == y
        case (.date, .text(let s)): BaseDates.read(s).map { same(.date($0.0, time: $0.1)) } ?? false
        case (.text, .date): b.same(self)
        case (.number(let x), .text), (.text, .number(let x)): (Self.isNumber(self) ? b : self).asNumber == x
        case (.list(let x), .list(let y)): x.count == y.count && zip(x, y).allSatisfy { $0.same($1) }
        default: self == b
        }
    }

    private static func isList(_ v: BaseValue) -> Bool { if case .list = v { true } else { false } }
    private static func isNumber(_ v: BaseValue) -> Bool { if case .number = v { true } else { false } }
    private static func name(_ s: String) -> String {
        let n = s.split(separator: "/").last.map(String.init) ?? s
        return (n.hasSuffix(".md") ? String(n.dropLast(3)) : n).lowercased()
    }

    /// -1, 0, 1; nil: they can't be compared.
    func order(_ b: BaseValue) -> Int? {
        func c<T: Comparable>(_ x: T, _ y: T) -> Int { x < y ? -1 : x > y ? 1 : 0 }
        switch (self, b) {
        case (.none, _), (_, .none): return nil
        case (.date(let x, _), .date(let y, _)): return c(x, y)
        case (.date(let x, _), .text(let s)): return BaseDates.read(s).map { c(x, $0.0) }
        case (.text(let s), .date(let y, _)): return BaseDates.read(s).map { c($0.0, y) }
        case (.number(let x), _): return b.asNumber.map { c(x, $0) }
        case (_, .number(let y)): return asNumber.map { c($0, y) }
        case (.check(let x), .check(let y)): return c(x ? 1 : 0, y ? 1 : 0)
        default:
            return switch shown.localizedStandardCompare(b.shown) {
            case .orderedAscending: -1
            case .orderedDescending: 1
            default: 0
            }
        }
    }
}

enum BaseDates {
    static let calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = .current
        return c
    }()

    static func read(_ s: String) -> (Date, Bool)? {
        let u = Array(s.utf8)
        func n(_ a: Int, _ len: Int) -> Int? {
            guard a + len <= u.count else { return nil }
            var v = 0
            for i in a..<a + len {
                guard u[i] >= 48, u[i] <= 57 else { return nil }
                v = v * 10 + Int(u[i] - 48)
            }
            return v
        }
        guard u.count >= 10, u[4] == 45, u[7] == 45, let y = n(0, 4), let m = n(5, 2), let d = n(8, 2), (1...12).contains(m), (1...31).contains(d) else { return nil }
        var c = DateComponents(year: y, month: m, day: d), time = false
        if u.count >= 16, u[10] == 84 || u[10] == 32, u[13] == 58, let h = n(11, 2), let min = n(14, 2) {
            c.hour = h
            c.minute = min
            c.second = u.count >= 19 && u[16] == 58 ? n(17, 2) : 0
            time = true
        } else if u.count != 10 {
            return nil
        }
        return calendar.date(from: c).map { ($0, time) }
    }

    private static let day = DateFormatter.localized("dMMMyyyy"), full = DateFormatter.localized("dMMMyyyyHHmm")
    static func shown(_ d: Date, time: Bool) -> String { (time ? full : day).string(from: d) }

    /// `YYYY-MM-DD HH:mm`, as moment.js has it.
    static func format(_ d: Date, _ f: String) -> String {
        let out = DateFormatter()
        out.locale = Locale(identifier: Locale.preferredLanguages.first ?? "ru")
        var p = f
        for (a, b) in [("YYYY", "yyyy"), ("YY", "yy"), ("DD", "dd"), ("D", "d"), ("dddd", "EEEE"), ("ddd", "EEE"), ("A", "a")] { p = p.replacing(a, with: b) }
        out.dateFormat = p
        return out.string(from: d)
    }

    /// `d` later by `7d`, `2 weeks`, `1M`.
    static func add(_ d: Date, _ s: String, _ sign: Int) -> Date? {
        let t = s.trimmingCharacters(in: .whitespaces), digits = t.prefix { $0.isNumber || $0 == "-" }
        guard let n = Int(digits) else { return nil }
        let unit = t.dropFirst(digits.count).trimmingCharacters(in: .whitespaces)
        let c: Calendar.Component
        var by = n * sign
        switch unit {
        case "y", "year", "years": c = .year
        case "M", "month", "months": c = .month
        case "w", "week", "weeks":
            c = .day
            by *= 7
        case "d", "day", "days": c = .day
        case "h", "hour", "hours": c = .hour
        case "m", "minute", "minutes": c = .minute
        case "s", "second", "seconds": c = .second
        default: return nil
        }
        return calendar.date(byAdding: c, value: by, to: d)
    }
}

extension DateFormatter {
    fileprivate static func localized(_ f: String) -> DateFormatter {
        let d = DateFormatter()
        d.locale = Locale(identifier: Locale.preferredLanguages.first ?? "ru")
        d.setLocalizedDateFormatFromTemplate(f)
        return d
    }
}

public struct BaseError: Error, Hashable, Sendable {
    public var text: String
    init(_ s: String) { text = s }
}

/// A formula as it was read.
public indirect enum BaseFormula: Hashable, Sendable {
    case value(BaseValue)
    case name(String)
    case member(BaseFormula, String)
    case at(BaseFormula, BaseFormula)
    case call(BaseFormula?, String, [BaseFormula])
    case list([BaseFormula])
    case not(BaseFormula)
    case minus(BaseFormula)
    case two(String, BaseFormula, BaseFormula)

    public static func read(_ s: String) throws(BaseError) -> BaseFormula {
        var p = try Parser(s)
        let f = try p.expression(0)
        guard p.i == p.tokens.count else { throw BaseError("Непонятная формула: \(s)") }
        return f
    }

    private enum Token: Hashable { case number(Double), string(String), name(String), sign(String) }

    private struct Parser {
        var tokens: [Token] = []
        var i = 0
        let source: String

        init(_ s: String) throws(BaseError) {
            source = s
            let c = Array(s)
            var j = 0
            while j < c.count {
                let ch = c[j]
                if ch.isWhitespace {
                    j += 1
                } else if ch.isNumber {
                    var k = j
                    while k < c.count, c[k].isNumber || (c[k] == "." && k + 1 < c.count && c[k + 1].isNumber) { k += 1 }
                    guard let n = Double(String(c[j..<k])) else { throw BaseError("Непонятное число в формуле: \(s)") }
                    tokens.append(.number(n))
                    j = k
                } else if ch == "\"" || ch == "'" {
                    var out = "", k = j + 1
                    while k < c.count, c[k] != ch {
                        if c[k] == "\\", k + 1 < c.count {
                            k += 1
                            out.append(c[k] == "n" ? "\n" : c[k])
                        } else {
                            out.append(c[k])
                        }
                        k += 1
                    }
                    guard k < c.count else { throw BaseError("Не закрыта кавычка: \(s)") }
                    tokens.append(.string(out))
                    j = k + 1
                } else if ch.isLetter || ch == "_" || ch == "$" {
                    var k = j
                    while k < c.count, c[k].isLetter || c[k].isNumber || c[k] == "_" || c[k] == "$" { k += 1 }
                    tokens.append(.name(String(c[j..<k])))
                    j = k
                } else {
                    let two = j + 1 < c.count ? String(c[j...j + 1]) : ""
                    if ["==", "!=", ">=", "<=", "&&", "||"].contains(two) {
                        tokens.append(.sign(two))
                        j += 2
                    } else if "+-*/%()[],.!<>".contains(ch) {
                        tokens.append(.sign(String(ch)))
                        j += 1
                    } else {
                        throw BaseError("Лишний знак «\(ch)» в формуле: \(s)")
                    }
                }
            }
        }

        private var sign: String? { if i < tokens.count, case .sign(let s) = tokens[i] { s } else { nil } }

        private mutating func take(_ s: String) -> Bool {
            guard sign == s else { return false }
            i += 1
            return true
        }

        private static let power = ["||": 1, "&&": 2, "==": 3, "!=": 3, "<": 4, ">": 4, "<=": 4, ">=": 4, "+": 5, "-": 5, "*": 6, "/": 6, "%": 6]

        mutating func expression(_ least: Int) throws(BaseError) -> BaseFormula {
            var left = try unary()
            while let s = sign, let p = Self.power[s], p > least {
                i += 1
                left = .two(s, left, try expression(p))
            }
            return left
        }

        private mutating func unary() throws(BaseError) -> BaseFormula {
            if take("!") { return .not(try unary()) }
            if take("-") { return .minus(try unary()) }
            var f = try primary()
            while true {
                if take(".") {
                    guard i < tokens.count, case .name(let n) = tokens[i] else { throw BaseError("Непонятная формула: \(source)") }
                    i += 1
                    f = take("(") ? .call(f, n, try arguments(")")) : .member(f, n)
                } else if take("[") {
                    let inside = try arguments("]")
                    guard inside.count == 1 else { throw BaseError("Непонятная формула: \(source)") }
                    f = .at(f, inside[0])
                } else {
                    return f
                }
            }
        }

        private mutating func arguments(_ end: String) throws(BaseError) -> [BaseFormula] {
            var out: [BaseFormula] = []
            if take(end) { return out }
            while true {
                out.append(try expression(0))
                if take(end) { return out }
                guard take(",") else { throw BaseError("Не закрыта скобка: \(source)") }
            }
        }

        private mutating func primary() throws(BaseError) -> BaseFormula {
            guard i < tokens.count else { throw BaseError("Формула обрывается: \(source)") }
            let t = tokens[i]
            i += 1
            switch t {
            case .number(let n): return .value(.number(n))
            case .string(let s): return .value(.text(s))
            case .name(let n):
                switch n {
                case "true": return .value(.check(true))
                case "false": return .value(.check(false))
                case "null", "undefined": return .value(.none)
                default: return take("(") ? .call(nil, n, try arguments(")")) : .name(n)
                }
            case .sign("("):
                let f = try expression(0)
                guard take(")") else { throw BaseError("Не закрыта скобка: \(source)") }
                return f
            case .sign("["): return .list(try arguments("]"))
            case .sign: throw BaseError("Непонятная формула: \(source)")
            }
        }
    }
}
