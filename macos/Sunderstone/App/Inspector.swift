// The panel on the right: the note's headings, who links here, properties.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import SwiftUI

@MainActor @Observable final class InspectorModel {
    var tab = Commands.Inspector.outline { didSet { Store.shared.prefs.inspectorTab = tab.rawValue; refresh() } }
    var style = Store.shared.style
    fileprivate(set) var headings: [EditorHeading] = []
    fileprivate(set) var current: NoteBlock.ID?
    fileprivate(set) var links: [Backlink] = []
    fileprivate(set) var looked = false
    fileprivate(set) var properties: [NoteProperty] = []
    @ObservationIgnored weak var note: NoteViewController?
    @ObservationIgnored var isShown = false { didSet { if isShown, !oldValue { refresh() } } }
    @ObservationIgnored private var waiting: Task<Void, Never>?
    @ObservationIgnored private var linking: Task<Void, Never>?
    @ObservationIgnored var onGo: () -> Void = {}

    init() { tab = Commands.Inspector(rawValue: Store.shared.prefs.inspectorTab) ?? .outline }

    /// After typing, in a moment.
    func later() {
        guard isShown, waiting == nil else { return }
        waiting = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            self?.waiting = nil
            self?.refresh()
        }
    }

    func moved() {
        guard isShown, tab == .outline, let e = note?.editor else { return }
        let c = e.currentHeading
        if c != current { current = c }
    }

    func refresh() {
        guard isShown, let note else { return }
        let e = note.editor
        switch tab {
        case .outline:
            let h = note.shown == nil ? [] : e.headings
            if h != headings { headings = h }
            moved()
        case .properties:
            let p = note.shown == nil ? [] : e.properties
            if p != properties { properties = p }
        case .links:
            guard let path = note.shown?.path else {
                links = []
                return
            }
            linking?.cancel()
            let core = Store.shared.core
            linking = Task { [weak self] in
                let found = await Task.detached(priority: .userInitiated) { core.backlinks(path: path) }.value
                guard let self, !Task.isCancelled else { return }
                if found != links { links = found }
                looked = true
            }
        }
    }
}

/// What stands in an empty field.
@MainActor func placeholder(_ text: String, _ style: EditorStyle) -> Text { Text(text).foregroundStyle(Color(style.faint)) }

struct InspectorView: View {
    /// The width of the panel's buttons, from its edge.
    static let tabs: CGFloat = 10 + 3 * 30 + 2 * 2 + 4
    @Bindable var model: InspectorModel
    private var s: EditorStyle { model.style }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 2) {
                tab(.outline, "list.bullet.indent", tr("Содержание"))
                tab(.links, "link", tr("Ссылки сюда"))
                tab(.properties, "tag", tr("Свойства"))
                Spacer()
            }
            .padding(.horizontal, 10)
            .frame(height: Kit.phone ? 54 : 2 * Kit.barTop + 26)
            .padding(.bottom, Kit.phone ? 0 : 12 - 2 * Kit.barTop)
            ZStack(alignment: .top) {
                ScrollView {
                    switch model.tab {
                    case .outline: outline
                    case .links: links
                    case .properties: PropertiesView(model: model)
                    }
                }
                .scrollIndicators(.never)
                .id(model.tab)
                .transition(.opacity)
            }
            .animation(Kit.fading(), value: model.tab)
            // They are looked for, and come a moment after their page.
            .animation(Kit.fading(), value: model.links)
            .animation(Kit.fading(), value: model.looked)
        }
        .foregroundStyle(Color(s.text))
        .tint(Color(s.accent))
        .font(Font(UIFont.row))
    }

    private func tab(_ t: Commands.Inspector, _ icon: String, _ name: String) -> some View {
        Button { model.tab = t } label: {
            Image(systemName: icon)
                .font(.system(size: Kit.barIcon))
                .foregroundStyle(Color(model.tab == t ? s.accent : s.dim))
                .frame(width: Kit.phone ? 44 : 30, height: Kit.button.height)
                .contentShape(.rect)
                .animation(Kit.fading(Motion.shade), value: model.tab)
        }
        .buttonStyle(RowButtonStyle(style: s, isOn: model.tab == t, isInBar: true))
        .help(name)
        .accessibilityLabel(name)
    }

    private func nothing(_ text: String) -> some View {
        Text(text).foregroundStyle(Color(s.faint)).frame(maxWidth: .infinity).padding(.top, 40).padding(.horizontal, 16).multilineTextAlignment(.center)
    }

    @ViewBuilder private var outline: some View {
        if model.headings.isEmpty {
            nothing(tr("Заголовков нет"))
        } else {
            let low = model.headings.map(\.level).min() ?? 1
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(model.headings) { h in
                    Button {
                        model.onGo()
                        model.note?.editor.bring(h.id)
                        model.moved()
                    } label: {
                        Text(h.title.isEmpty ? tr("Без названия") : h.title)
                            .lineLimit(1)
                            .foregroundStyle(Color(model.current == h.id ? s.accent : h.level == low ? s.text : s.dim))
                            .padding(.leading, CGFloat(h.level - low) * 14 + 10)
                            .padding(.trailing, 8)
                            .frame(maxWidth: .infinity, minHeight: Kit.touched(Kit.phone ? 40 : 26), alignment: .leading)
                            .contentShape(.rect)
                    }
                    .buttonStyle(RowButtonStyle(style: s))
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder private var links: some View {
        if model.links.isEmpty {
            if model.looked { nothing(tr("На эту заметку никто не ссылается")) }
        } else {
            LazyVStack(alignment: .leading, spacing: 0) {
                ForEach(Array(model.links.enumerated()), id: \.offset) { n, l in
                    Button {
                        model.onGo()
                        Store.shared.open(l.path, newTab: Keys.held.contains(.command), at: .line(Int(l.line) - 1))
                    } label: {
                        VStack(alignment: .leading, spacing: 2) {
                            if n == 0 || model.links[n - 1].path != l.path { Text(l.name).fontWeight(.semibold).lineLimit(1) }
                            Text(l.text).foregroundStyle(Color(s.dim)).lineLimit(3).font(Font(UIFont.rowSmall))
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .contentShape(.rect)
                    }
                    .buttonStyle(RowButtonStyle(style: s))
                }
            }
            .padding(.horizontal, 8)
            .padding(.bottom, 12)
        }
    }
}

/// What a row or a bar has under a button: a shade when it's on or pressed,
/// and under the pointer, in a row a fainter one.
struct RowButtonStyle: ButtonStyle {
    var style: EditorStyle
    var isOn = false
    var isInBar = false
    @State private var over = false
    func makeBody(configuration: Configuration) -> some View {
        let shade = configuration.isPressed || isOn || (over && isInBar) ? style.row : over ? style.over : .clear
        configuration.label
            .background(Color(shade), in: .rect(cornerRadius: Corner.control))
            .animation(Kit.fading(Motion.shade), value: shade)
            .onHover { over = $0 }
    }
}

// MARK: - Properties

private struct PropertiesView: View {
    @Bindable var model: InspectorModel
    @State private var adding = ""
    private var s: EditorStyle { model.style }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(model.properties) { p in
                PropertyRow(property: p, style: s) { model.note?.editor.setProperty(p.key, $0); model.refresh() } rename: { model.note?.editor.renameProperty(p.key, to: $0); model.refresh() }
                    .id(p.key)
            }
            HStack(spacing: 6) {
                Image(systemName: "plus").foregroundStyle(Color(s.faint)).font(.system(size: Kit.rowIcon))
                TextField(tr("Новое свойство"), text: $adding, prompt: placeholder(tr("Новое свойство"), s))
                    .textFieldStyle(.plain)
                    .onSubmit(add)
                if !adding.isEmpty { Button(tr("Добавить"), action: add).buttonStyle(.plain).foregroundStyle(Color(s.accent)) }
            }
            .padding(.top, 2)
        }
        .padding(.horizontal, 18)
        .padding(.top, 6)
        .padding(.bottom, 20)
    }

    private func add() {
        let name = adding.trimmingCharacters(in: .whitespaces)
        guard !name.isEmpty, !model.properties.contains(where: { $0.key == name }) else { return }
        // Tags are a list from the start.
        model.note?.editor.setProperty(name, ["tags", "теги", "aliases"].contains(name.lowercased()) ? .list([]) : .empty)
        adding = ""
        model.refresh()
    }
}

private struct PropertyRow: View {
    var property: NoteProperty
    var style: EditorStyle
    var set: (NoteProperty.Value?) -> Void
    var rename: (String) -> Void
    @State private var text = ""
    @State private var item = ""
    @FocusState private var writing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Menu {
                Section(tr("Тип")) {
                    ForEach(PropertyKind.allCases, id: \.self) { k in
                        Button { set(k.convert(property.value)) } label: { Label(k.title, systemImage: PropertyKind(property.value) == k ? "checkmark" : k.icon) }
                    }
                }
                Button(tr("Удалить свойство"), systemImage: "trash", role: .destructive) { set(nil) }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: PropertyKind(property.value).icon).font(.system(size: Kit.sized(Kit.phone ? 12 : 10))).frame(width: Kit.sized(14))
                    Text(property.key).lineLimit(1)
                }
                .foregroundStyle(Color(style.dim))
                .font(Font(UIFont.rowSmall))
                .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            value
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var value: some View {
        switch property.value {
        case .check(let on):
            Toggle(isOn: Binding(get: { on }, set: { set(.check($0)) })) { Text(on ? tr("Да") : tr("Нет")) }
                .toggleStyle(CheckStyle(accent: Color(style.accent), dim: Color(style.dim)))
        case .date(let s):
            HStack(spacing: 6) {
                DatePicker("", selection: Binding(get: { Self.date(s) ?? Date() }, set: { set(.date(Self.write($0, like: s))) }), displayedComponents: s.count > 10 ? [.date, .hourAndMinute] : [.date]).labelsHidden()
                Spacer()
            }
        case .list(let all):
            Chips(spacing: 5) {
                ForEach(Array(all.enumerated()), id: \.offset) { n, x in
                    HStack(spacing: 4) {
                        Text(x).lineLimit(1)
                        Button { set(.list(all.enumerated().filter { $0.offset != n }.map(\.element))) } label: { Image(systemName: "xmark").font(.system(size: Kit.smallIcon, weight: .semibold)) }
                            .buttonStyle(.plain)
                            .foregroundStyle(Color(style.dim))
                            .accessibilityLabel(tr("Убрать \(x)"))
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color(style.picked), in: .capsule)
                }
                TextField(tr("Добавить"), text: $item, prompt: placeholder(tr("Добавить"), style))
                    .textFieldStyle(.plain)
                    .frame(width: Kit.sized(80))
                    .onSubmit {
                        let new = item.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                        if !new.isEmpty { set(.list(all + new)) }
                        item = ""
                    }
            }
        case .text, .number, .empty:
            TextField(tr("Пусто"), text: $text, prompt: placeholder(tr("Пусто"), style), axis: .vertical)
                .textFieldStyle(.plain)
                .lineLimit(1...6)
                .focused($writing)
                .onAppear { text = Self.text(property.value) }
                .onChange(of: property.value) { if !writing { text = Self.text(property.value) } }
                .onChange(of: writing) { if !writing { done() } }
                .onSubmit(done)
                .onChange(of: text) {
                    // Return in a field of several lines; a property may have
                    // several itself.
                    if text.contains("\n"), !Self.text(property.value).contains("\n") {
                        text = text.replacing("\n", with: "")
                        done()
                        writing = false
                    }
                }
        }
    }

    private func done() {
        let t = text.trimmingCharacters(in: .whitespaces)
        guard t != Self.text(property.value) else { return }
        if t.isEmpty { return set(.empty) }
        if case .number = property.value, Double(t.replacing(",", with: ".")) != nil { return set(.number(t.replacing(",", with: "."))) }
        if case .empty = property.value, Double(t) != nil { return set(.number(t)) }
        set(.text(t))
    }

    private static func text(_ v: NoteProperty.Value) -> String {
        switch v {
        case .text(let s), .number(let s), .date(let s): s
        default: ""
        }
    }

    private static func formatter(_ f: String) -> DateFormatter {
        let d = DateFormatter()
        d.locale = Locale(identifier: "en_US_POSIX")
        d.dateFormat = f
        return d
    }

    static func date(_ s: String) -> Date? {
        for f in ["yyyy-MM-dd'T'HH:mm:ss", "yyyy-MM-dd'T'HH:mm", "yyyy-MM-dd HH:mm:ss", "yyyy-MM-dd HH:mm", "yyyy-MM-dd"] { if let d = formatter(f).date(from: s) { return d } }
        return formatter("yyyy-MM-dd").date(from: String(s.prefix(10)))
    }

    /// The same form as it was written in.
    static func write(_ d: Date, like s: String) -> String {
        guard s.count > 10 else { return formatter("yyyy-MM-dd").string(from: d) }
        let t = s.contains("T") ? "'T'" : " "
        return formatter("yyyy-MM-dd\(t)HH:mm" + (s.count > 16 ? ":ss" : "")).string(from: d)
    }
}

private enum PropertyKind: CaseIterable {
    case text, number, check, date, list

    init(_ v: NoteProperty.Value) {
        self = switch v {
        case .text, .empty: .text
        case .number: .number
        case .check: .check
        case .date: .date
        case .list: .list
        }
    }

    var title: String {
        switch self {
        case .text: tr("Текст")
        case .number: tr("Число")
        case .check: tr("Флажок")
        case .date: tr("Дата")
        case .list: tr("Список")
        }
    }

    var icon: String {
        switch self {
        case .text: "text.alignleft"
        case .number: "number"
        case .check: "checkmark.square"
        case .date: "calendar"
        case .list: "list.bullet"
        }
    }

    func convert(_ v: NoteProperty.Value) -> NoteProperty.Value {
        let text: String = switch v {
        case .text(let s), .number(let s), .date(let s): s
        case .check(let b): b ? "true" : "false"
        case .list(let l): l.joined(separator: ", ")
        case .empty: ""
        }
        switch self {
        case .text: return text.isEmpty ? .empty : .text(text)
        case .number: return .number(Double(text.replacing(",", with: ".")) != nil ? text.replacing(",", with: ".") : "0")
        case .check: return .check(["true", "да", "yes", "1", tr("да")].contains(text.lowercased()))
        case .date: return .date(PropertyRow.date(text).map { PropertyRow.write($0, like: text) } ?? PropertyRow.write(Date(), like: ""))
        case .list: return .list(text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty })
        }
    }
}

private struct CheckStyle: ToggleStyle {
    var accent: Color, dim: Color
    func makeBody(configuration: Configuration) -> some View {
        Button { configuration.isOn.toggle() } label: {
            HStack(spacing: 6) {
                Image(systemName: configuration.isOn ? "checkmark.square.fill" : "square").font(.system(size: Kit.rowIcon)).foregroundStyle(configuration.isOn ? accent : dim)
                configuration.label
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
    }
}

/// Small things in rows, as many as fit.
private struct Chips: Layout {
    var spacing: CGFloat

    private func place(_ width: CGFloat, _ views: Subviews) -> ([CGRect], CGSize) {
        var out: [CGRect] = [], x: CGFloat = 0, y: CGFloat = 0, line: CGFloat = 0
        for v in views {
            var s = v.sizeThatFits(.unspecified)
            s.width = min(s.width, width)
            if x > 0, x + s.width > width {
                x = 0
                y += line + spacing
                line = 0
            }
            out.append(CGRect(origin: CGPoint(x: x, y: y), size: s))
            x += s.width + spacing
            line = max(line, s.height)
        }
        return (out, CGSize(width: width, height: y + line))
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize { place(proposal.width ?? 200, subviews).1 }
    func placeSubviews(in b: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for (v, r) in zip(subviews, place(b.width, subviews).0) { v.place(at: CGPoint(x: b.minX + r.minX, y: b.minY + r.minY), proposal: ProposedViewSize(r.size)) }
    }
}
