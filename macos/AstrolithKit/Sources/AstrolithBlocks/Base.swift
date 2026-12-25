// Obsidian's bases, to look at: which notes a view has, in which order and
// groups, and what its columns show. Nothing here writes.

public import Foundation

/// A note as a base sees it.
public struct BaseNote: Sendable {
    public var path: String
    public var name: String
    public var folder: String
    public var modified: Date?
    public var created: Date?
    public var size: Int
    public var tags: [String]
    public var properties: [String: BaseValue]

    /// `properties`: the front matter with its `---` lines.
    public init(path: String, name: String, folder: String, modified: Date? = nil, created: Date? = nil, size: Int = 0, tags: [String] = [], properties: String) {
        self.path = path
        self.name = name
        self.folder = folder
        self.modified = modified
        self.created = created
        self.size = size
        self.tags = tags
        self.properties = [:]
        for p in NoteProperty.read(properties) where self.properties[p.key] == nil {
            self.properties[p.key] = switch p.value {
            case .empty: BaseValue.none
            case .text(let s): Self.value(s)
            case .number(let s): Double(s).map(BaseValue.number) ?? .text(s)
            case .check(let b): .check(b)
            case .date(let s): BaseDates.read(s).map { .date($0.0, time: $0.1) } ?? .text(s)
            case .list(let l): .list(l.map(Self.value))
            }
        }
    }

    /// `[[a|b]]` is a link.
    static func value(_ s: String) -> BaseValue {
        guard s.hasPrefix("[["), s.hasSuffix("]]"), s.count > 4 else { return .text(s) }
        let parts = s.dropFirst(2).dropLast(2).split(separator: "|", maxSplits: 1)
        guard let target = parts.first, !target.contains("[[") else { return .text(s) }
        return .link(String(target), String(parts.count > 1 ? parts[1] : target.split(separator: "/").last ?? target))
    }

    var ext: String { path.split(separator: "/").last.flatMap { $0.contains(".") ? $0.split(separator: ".").last : nil }.map(String.init) ?? "" }
}

public struct Base: Hashable, Sendable {
    public indirect enum Filter: Hashable, Sendable {
        case and([Filter]), or([Filter]), not([Filter]), formula(BaseFormula)
    }

    public struct Sort: Hashable, Sendable {
        public var property: String
        public var down: Bool
        public init(_ property: String, down: Bool) {
            self.property = property
            self.down = down
        }
    }

    public struct View: Hashable, Sendable {
        public enum Kind: Hashable, Sendable { case table, cards, list }
        public var kind: Kind
        public var name: String
        public var filter: Filter?
        /// The properties shown, `note.` left out.
        public var order: [String]
        public var sort: [Sort]
        public var group: Sort?
        public var limit: Int?
        public var image: String?
        /// Height to width.
        public var imageRatio: Double
        public var imageFits: Bool
        public var cardSize: Double
        public var widths: [String: Double]
        /// What in it couldn't be read.
        public var error: String?
        /// It's of a type there isn't here; a table stands in for it.
        public var isStandIn = false
    }

    public struct Row: Hashable, Sendable {
        public var path: String
        public var name: String
        public var values: [BaseValue]
        public var image: BaseValue
    }

    public struct Group: Hashable, Sendable {
        /// nil: the view has no groups.
        public var title: String?
        public var rows: [Row]
    }

    public var filter: Filter?
    public var formulas: [String: BaseFormula] = [:]
    public var names: [String: String] = [:]
    public var views: [View] = []
    public var error: String?

    public init(_ text: String) {
        let y = Yaml(text)
        var problem: String?
        func filter(_ y: Yaml?) -> Filter? {
            guard let y else { return nil }
            switch y {
            case .text(let s), .quoted(let s):
                do {
                    return .formula(try BaseFormula.read(s))
                } catch {
                    problem = problem ?? error.text
                    return nil
                }
            case .map(let m):
                let parts = m.compactMap { e -> Filter? in
                    let inside = e.value.items.compactMap(filter)
                    switch e.key {
                    case "and": return .and(inside)
                    case "or": return inside.isEmpty ? nil : .or(inside)
                    case "not": return .not(inside)
                    default:
                        problem = problem ?? tr("Непонятное условие: \(e.key)")
                        return nil
                    }
                }
                return parts.count == 1 ? parts[0] : .and(parts)
            case .list(let l): return .and(l.compactMap(filter))
            case .none: return nil
            }
        }
        func sort(_ y: Yaml?) -> Sort? {
            guard let p = (y?["property"] ?? y?["column"] ?? y)?.string else { return nil }
            return Sort(Self.plain(p), down: y?["direction"]?.string?.uppercased() == "DESC")
        }
        self.filter = filter(y["filters"])
        for f in y["formulas"]?.entries ?? [] {
            guard let s = f.value.string else { continue }
            do {
                formulas[f.key] = try BaseFormula.read(s)
            } catch {
                problem = problem ?? error.text
            }
        }
        for p in y["properties"]?.entries ?? [] { if let n = p.value["displayName"]?.string { names[Self.plain(p.key)] = n } }
        error = problem
        for v in y["views"]?.items ?? [] {
            problem = nil
            let type = v["type"]?.string ?? "table"
            let kind: View.Kind = type == "cards" ? .cards : type == "list" ? .list : .table
            let own = filter(v["filters"])
            let standIn = problem == nil && !["table", "cards", "list"].contains(type)
            if standIn { problem = tr("Вид «\(type)» показан таблицей.") }
            views.append(
                View(
                    kind: kind, name: v["name"]?.string ?? tr("Вид \(views.count + 1)"), filter: own, order: (v["order"]?.items ?? []).compactMap { $0.string.map(Self.plain) }, sort: (v["sort"]?.items ?? []).compactMap(sort), group: sort(v["groupBy"]),
                    limit: v["limit"]?.number.flatMap { $0 > 0 && $0 < 1e9 ? Int($0) : nil }, image: v["image"]?.string.map(Self.plain), imageRatio: min(max(v["imageAspectRatio"]?.number ?? 1, 0.1), 4), imageFits: v["imageFit"]?.string == "contain",
                    cardSize: min(max(v["cardSize"]?.number ?? 200, 80), 800), widths: Dictionary((v["columnSize"]?.entries ?? []).compactMap { e in e.value.number.map { (Self.plain(e.key), $0) } }, uniquingKeysWith: { a, _ in a }), error: problem, isStandIn: standIn))
        }
        if views.isEmpty { views = [View(kind: .table, name: tr("Таблица"), filter: nil, order: [], sort: [], group: nil, limit: nil, image: nil, imageRatio: 1, imageFits: false, cardSize: 200, widths: [:], error: nil)] }
        for i in views.indices where views[i].order.isEmpty { views[i].order = ["file.name"] }
    }

    /// `note.x` is `x`.
    static func plain(_ s: String) -> String { s.hasPrefix("note.") ? String(s.dropFirst(5)) : s }

    /// What a column is called.
    public func title(_ property: String) -> String {
        if let n = names[property] { return n }
        switch property {
        case "file.name", "file.basename": return tr("Название")
        case "file.folder": return tr("Папка")
        case "file.path": return tr("Путь")
        case "file.mtime": return tr("Изменена")
        case "file.ctime": return tr("Создана")
        case "file.size": return tr("Размер")
        case "file.tags": return tr("Теги")
        case "file.ext": return tr("Расширение")
        default: return property.hasPrefix("formula.") ? String(property.dropFirst(8)) : property
        }
    }

    // MARK: Asking

    /// `again`: the user's own order, before the view's.
    public func rows(_ n: Int, of notes: [BaseNote], again: Sort? = nil, now: Date = Date()) -> (groups: [Group], count: Int, error: String?) {
        guard views.indices.contains(n) else { return ([], 0, nil) }
        let v = views[n]
        var problem: String? = error ?? v.error
        // A condition that can't be read would show notes it should hide.
        if let problem, !v.isStandIn { return ([], 0, problem) }
        var kept: [Asker] = []
        for note in notes {
            let a = Asker(base: self, note: note, now: now)
            do {
                if let filter, !(try a.passes(filter)) { continue }
                if let f = v.filter, !(try a.passes(f)) { continue }
                kept.append(a)
            } catch {
                problem = problem ?? error.text
                return ([], 0, problem)
            }
        }
        let sorts = (again.map { [$0] } ?? []) + v.sort
        func ordered(_ list: [Asker]) -> [Asker] {
            let keys = list.map { a in sorts.map { a.property($0.property) } }
            return list.indices.sorted { x, y in
                for (i, s) in sorts.enumerated() {
                    if let o = Self.order(keys[x][i], keys[y][i], down: s.down) { return o }
                }
                let names = list[x].note.name.localizedStandardCompare(list[y].note.name)
                return names == .orderedSame ? list[x].note.path < list[y].note.path : names == .orderedAscending
            }.map { list[$0] }
        }
        func row(_ a: Asker) -> Row { Row(path: a.note.path, name: a.note.name, values: v.order.map(a.property), image: v.image.map(a.property) ?? .none) }
        var list = ordered(kept)
        if let limit = v.limit { list = Array(list.prefix(limit)) }
        guard let g = v.group else { return ([Group(title: nil, rows: list.map(row))], list.count, problem) }
        var groups: [(value: BaseValue, rows: [Row])] = [], place: [String: Int] = [:]
        for a in list {
            let value = a.property(g.property), key = value.shown
            if let i = place[key] {
                groups[i].rows.append(row(a))
            } else {
                place[key] = groups.count
                groups.append((value, [row(a)]))
            }
        }
        let sorted = groups.indices.sorted { Self.order(groups[$0].value, groups[$1].value, down: g.down) ?? ($0 < $1) }
        return (sorted.map { Group(title: groups[$0].value.isEmpty ? tr("Без значения") : groups[$0].value.shown, rows: groups[$0].rows) }, list.count, problem)
    }

    /// Nothing goes last either way.
    private static func order(_ a: BaseValue, _ b: BaseValue, down: Bool) -> Bool? {
        switch (a.isEmpty, b.isEmpty) {
        case (true, true): return nil
        case (true, false): return false
        case (false, true): return true
        default:
            guard let o = a.order(b), o != 0 else { return nil }
            return (o < 0) != down
        }
    }
}

/// The formulas asked about one note.
struct Asker {
    let base: Base
    let note: BaseNote
    let now: Date
    /// Formulas being asked: one that asks for itself ends.
    var asked: Set<String> = []
    /// `value` and `index` inside `filter` and `map`.
    var value: (BaseValue, Int)?

    func passes(_ f: Base.Filter) throws(BaseError) -> Bool {
        switch f {
        case .and(let l):
            for x in l where !(try passes(x)) { return false }
            return true
        case .or(let l):
            for x in l where try passes(x) { return true }
            return false
        case .not(let l):
            for x in l where try passes(x) { return false }
            return true
        case .formula(let f): return try ask(f).isTrue
        }
    }

    /// A column's value; one that can't be counted is empty.
    func property(_ p: String) -> BaseValue {
        if p.hasPrefix("file.") { return (try? file(String(p.dropFirst(5)))) ?? .none }
        if p.hasPrefix("formula.") { return (try? formula(String(p.dropFirst(8)))) ?? .none }
        return named(p)
    }

    private func named(_ n: String) -> BaseValue {
        if let v = note.properties[n] { return v }
        let low = n.lowercased()
        return note.properties.first { $0.key.lowercased() == low }?.value ?? .none
    }

    private func formula(_ n: String) throws(BaseError) -> BaseValue {
        guard let f = base.formulas[n] else { throw BaseError(tr("Нет формулы «\(n)»")) }
        guard !asked.contains(n) else { throw BaseError(tr("Формула «\(n)» ссылается на себя")) }
        var a = self
        a.asked.insert(n)
        return try a.ask(f)
    }

    private func file(_ n: String) throws(BaseError) -> BaseValue {
        switch n {
        case "name", "basename": return .text(note.name)
        case "path": return .text(note.path)
        case "folder": return .text(note.folder)
        case "ext": return .text(note.ext)
        case "size": return .number(Double(note.size))
        case "mtime": return note.modified.map { .date($0, time: true) } ?? .none
        case "ctime": return note.created.map { .date($0, time: true) } ?? .none
        case "tags": return .list(note.tags.map { .text("#" + $0) })
        case "file": return .link(note.path, note.name)
        case "links", "backlinks", "embeds": return .list(note.properties.values.flatMap(Self.links))
        case "properties": return .list(note.properties.keys.sorted().map { .text($0) })
        default: throw BaseError(tr("Неизвестное свойство file.\(n)"))
        }
    }

    private static func links(_ v: BaseValue) -> [BaseValue] {
        switch v {
        case .link: [v]
        case .list(let l): l.flatMap(links)
        default: []
        }
    }

    private static func bare(_ tag: String) -> String { (tag.hasPrefix("#") ? String(tag.dropFirst()) : tag).lowercased() }

    func ask(_ f: BaseFormula) throws(BaseError) -> BaseValue {
        switch f {
        case .value(let v): return v
        case .name(let n):
            switch n {
            case "file": return .file
            case "value" where value != nil: return value!.0
            case "index" where value != nil: return .number(Double(value!.1))
            default: return named(n)
            }
        case .member(.name("note"), let n): return named(n)
        case .member(.name("file"), let n): return try file(n)
        case .member(.name("formula"), let n): return try formula(n)
        case .member(let x, let n): return Self.member(try ask(x), n)
        case .at(.name("note"), let k): return named(try ask(k).shown)
        case .at(.name("formula"), let k): return try formula(try ask(k).shown)
        case .at(let x, let k):
            guard case .list(let l) = try ask(x), let i = try ask(k).asNumber, i >= 0, Int(i) < l.count else { return .none }
            return l[Int(i)]
        case .list(let l):
            var out: [BaseValue] = []
            for x in l { out.append(try ask(x)) }
            return .list(out)
        case .not(let x): return .check(!(try ask(x).isTrue))
        case .minus(let x): return try ask(x).asNumber.map { .number(-$0) } ?? .none
        case .two(let s, let a, let b): return try two(s, a, b)
        case .call(nil, let n, let args): return try call(n, args)
        case .call(.some(.name("file")), let n, let args): return try fileCall(n, args)
        case .call(.some(let x), let n, let args): return try method(try ask(x), n, args)
        }
    }

    private func two(_ s: String, _ a: BaseFormula, _ b: BaseFormula) throws(BaseError) -> BaseValue {
        let x = try ask(a)
        if s == "&&" { return x.isTrue ? .check(try ask(b).isTrue) : .check(false) }
        if s == "||" { return x.isTrue ? .check(true) : .check(try ask(b).isTrue) }
        let y = try ask(b)
        switch s {
        case "==": return .check(x.same(y))
        case "!=": return .check(!x.same(y))
        case "<": return .check(x.order(y).map { $0 < 0 } ?? false)
        case ">": return .check(x.order(y).map { $0 > 0 } ?? false)
        case "<=": return .check(x.order(y).map { $0 <= 0 } ?? false)
        case ">=": return .check(x.order(y).map { $0 >= 0 } ?? false)
        default: break
        }
        if case .date(let d, let time) = x {
            if case .text(let by) = y, s == "+" || s == "-" {
                return BaseDates.add(d, by, s == "+" ? 1 : -1).map { .date($0, time: time || by.last.map { "hms".contains($0) } ?? false) } ?? .none
            }
            if case .date(let e, _) = y, s == "-" { return .number(d.timeIntervalSince(e) * 1000) }
        }
        if s == "+" {
            if case .text = x { return .text(x.shown + y.shown) }
            if case .text = y { return .text(x.shown + y.shown) }
        }
        guard let m = x.asNumber, let n = y.asNumber else { return .none }
        switch s {
        case "+": return .number(m + n)
        case "-": return .number(m - n)
        case "*": return .number(m * n)
        case "/": return n == 0 ? .none : .number(m / n)
        default: return n == 0 ? .none : .number(m.truncatingRemainder(dividingBy: n))
        }
    }

    private func call(_ n: String, _ args: [BaseFormula]) throws(BaseError) -> BaseValue {
        if n == "if" {
            guard args.count >= 2 else { throw BaseError(tr("if() ждёт условие и значение")) }
            return try ask(args[0]).isTrue ? try ask(args[1]) : args.count > 2 ? try ask(args[2]) : .none
        }
        var v: [BaseValue] = []
        for a in args { v.append(try ask(a)) }
        switch n {
        case "now": return .date(now, time: true)
        case "today": return .date(BaseDates.calendar.startOfDay(for: now), time: false)
        case "date":
            if case .date = v.first { return v[0] }
            return v.first.flatMap { BaseDates.read($0.shown) }.map { .date($0.0, time: $0.1) } ?? .none
        case "number": return v.first?.asNumber.map(BaseValue.number) ?? .none
        case "min": return v.compactMap(\.asNumber).min().map(BaseValue.number) ?? .none
        case "max": return v.compactMap(\.asNumber).max().map(BaseValue.number) ?? .none
        case "list":
            if case .list = v.first { return v[0] }
            return .list(v.filter { !$0.isEmpty })
        case "link":
            guard let t = v.first?.shown, !t.isEmpty else { return .none }
            return .link(t, v.count > 1 ? v[1].shown : t.split(separator: "/").last.map(String.init) ?? t)
        case "image", "icon", "html", "duration", "escapeHTML": return v.first ?? .none
        default: throw BaseError(tr("Неизвестная функция \(n)()"))
        }
    }

    private func fileCall(_ n: String, _ args: [BaseFormula]) throws(BaseError) -> BaseValue {
        var v: [String] = []
        for a in args { v.append(try ask(a).shown) }
        switch n {
        case "inFolder":
            let f = (v.first ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            return .check(f.isEmpty || note.folder == f || note.folder.hasPrefix(f + "/"))
        case "hasTag":
            let mine = note.tags.map(Self.bare)
            return .check(v.map(Self.bare).contains { t in mine.contains { $0 == t || $0.hasPrefix(t + "/") } })
        case "hasProperty": return .check(v.first.map { k in note.properties.keys.contains { $0.lowercased() == k.lowercased() } } ?? false)
        case "hasLink":
            let want = BaseValue.link(v.first ?? "", v.first ?? "")
            return .check(note.properties.values.flatMap(Self.links).contains { $0.same(want) })
        case "asLink": return .link(note.path, v.first ?? note.name)
        default: throw BaseError(tr("Неизвестная функция file.\(n)()"))
        }
    }

    private static func member(_ v: BaseValue, _ n: String) -> BaseValue {
        switch v {
        case .text(let s) where n == "length": return .number(Double(s.count))
        case .list(let l) where n == "length": return .number(Double(l.count))
        case .date(let d, _):
            let c = BaseDates.calendar.dateComponents([.year, .month, .day, .hour, .minute, .second], from: d)
            let part: Int? = switch n {
            case "year": c.year
            case "month": c.month
            case "day": c.day
            case "hour": c.hour
            case "minute": c.minute
            case "second": c.second
            default: nil
            }
            return part.map { .number(Double($0)) } ?? .none
        default: return .none
        }
    }

    private func method(_ x: BaseValue, _ n: String, _ args: [BaseFormula]) throws(BaseError) -> BaseValue {
        if case .list(let l) = x, n == "filter" || n == "map", let f = args.first {
            var out: [BaseValue] = []
            for (i, e) in l.enumerated() {
                var a = self
                a.value = (e, i)
                let r = try a.ask(f)
                if n == "map" { out.append(r) } else if r.isTrue { out.append(e) }
            }
            return .list(out)
        }
        var v: [BaseValue] = []
        for a in args { v.append(try ask(a)) }
        func has(_ w: BaseValue) -> Bool {
            switch x {
            case .list(let l): l.contains { $0.same(w) || Self.sameTag($0, w) }
            case .none: false
            default: x.shown.localizedCaseInsensitiveContains(w.shown)
            }
        }
        switch n {
        case "contains": return .check(v.first.map(has) ?? false)
        case "containsAny": return .check(v.contains(where: has))
        case "containsAll": return .check(v.allSatisfy(has))
        case "isEmpty": return .check(x.isEmpty)
        case "isTruthy": return .check(x.isTrue)
        case "toString": return .text(x.shown)
        case "isType":
            let kind = switch x {
            case .none: "null"
            case .text: "string"
            case .number: "number"
            case .check: "boolean"
            case .date: "date"
            case .link: "link"
            case .list: "list"
            case .file: "file"
            }
            return .check(v.first?.shown == kind)
        default: break
        }
        switch x {
        case .none: return .none
        case .list(let l):
            switch n {
            case "join": return .text(l.map(\.shown).joined(separator: v.first?.shown ?? ", "))
            case "reverse": return .list(l.reversed())
            case "sort": return .list(l.sorted { ($0.order($1) ?? 0) < 0 })
            case "unique":
                var out: [BaseValue] = []
                for e in l where !out.contains(where: { $0.same(e) }) { out.append(e) }
                return .list(out)
            case "flat": return .list(l.flatMap { e -> [BaseValue] in if case .list(let i) = e { i } else { [e] } })
            case "slice": return .list(Self.slice(l, v))
            default: break
            }
        case .date(let d, _):
            switch n {
            case "format": return .text(BaseDates.format(d, v.first?.shown ?? "YYYY-MM-DD"))
            case "date": return .date(BaseDates.calendar.startOfDay(for: d), time: false)
            case "time": return .text(BaseDates.format(d, "HH:mm:ss"))
            case "relative": return .text(d.formatted(Date.RelativeFormatStyle(presentation: .named, locale: Language.locale)))
            default: break
            }
        default: break
        }
        if ["round", "floor", "ceil", "abs", "toFixed"].contains(n) {
            guard let m = x.asNumber else { return .none }
            let digits = Int(v.first?.asNumber ?? 0), by = pow(10, Double(digits))
            switch n {
            case "round": return .number((m * by).rounded() / by)
            case "floor": return .number(m.rounded(.down))
            case "ceil": return .number(m.rounded(.up))
            case "abs": return .number(abs(m))
            default: return .text(String(format: "%.\(max(0, min(digits, 12)))f", m))
            }
        }
        let s = x.shown, first = v.first?.shown ?? ""
        switch n {
        case "startsWith": return .check(s.hasPrefix(first))
        case "endsWith": return .check(s.hasSuffix(first))
        case "lower": return .text(s.lowercased())
        case "upper": return .text(s.uppercased())
        case "title": return .text(s.localizedCapitalized)
        case "trim": return .text(s.trimmingCharacters(in: .whitespacesAndNewlines))
        case "reverse": return .text(String(s.reversed()))
        case "replace": return .text(v.count > 1 && !first.isEmpty ? s.replacing(first, with: v[1].shown) : s)
        case "split": return .list(first.isEmpty ? [x] : s.components(separatedBy: first).map { .text($0) })
        case "slice": return .text(String(Self.slice(Array(s), v)))
        case "repeat": return .text(String(repeating: s, count: max(0, min(Int(v.first?.asNumber ?? 1), 1000))))
        default: throw BaseError(tr("Неизвестная функция .\(n)()"))
        }
    }

    private static func sameTag(_ a: BaseValue, _ b: BaseValue) -> Bool {
        guard case .text(let x) = a, case .text(let y) = b, x.hasPrefix("#") else { return false }
        return bare(x) == bare(y)
    }

    private static func slice<T>(_ l: [T], _ v: [BaseValue]) -> [T] {
        func at(_ i: Int, _ or: Int) -> Int {
            guard v.count > i, let n = v[i].asNumber else { return or }
            return min(max(n < 0 ? l.count + Int(n) : Int(n), 0), l.count)
        }
        let a = at(0, 0), b = at(1, l.count)
        return a < b ? Array(l[a..<b]) : []
    }
}
