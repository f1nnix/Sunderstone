// The settings: the folder, the look, notes, keys.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import SwiftUI

/// The parts of the state the settings show, for SwiftUI.
@MainActor @Observable final class SettingsModel: StoreObserver {
    private(set) var core = Store.shared.settings
    private(set) var folder = Store.shared.root
    private(set) var recents = Store.shared.vault.recents.vaults
    private(set) var error = Store.shared.vault.error
    private(set) var style = Store.shared.style
    private(set) var count = 0
    var theme: Theme { didSet { if theme != oldValue { save() } } }
    var motion = Store.shared.prefs.motion { didSet { Store.shared.prefs.motion = motion } }
    var linksSizes = Store.shared.prefs.linksSizes {
        didSet {
            Store.shared.prefs.linksSizes = linksSizes
            Store.shared.themeMoved()
        }
    }
    var showsProperties = Store.shared.prefs.showsProperties {
        didSet {
            Store.shared.prefs.showsProperties = showsProperties
            Store.shared.tell(.settings)
        }
    }
    var foldsNotes = Store.shared.prefs.foldsNotes {
        didSet {
            Store.shared.prefs.foldsNotes = foldsNotes
            Store.shared.tell(.settings)
        }
    }
    /// None: asked each time.
    var lockWay = Store.shared.prefs.lockWay { didSet { Store.shared.prefs.lockWay = lockWay } }
    /// None: as the system has it.
    var language = Keeps.language { didSet { if language != oldValue { Commands.speak(language) } } }
    var templates = Keeps.defaults.string(forKey: "templates") ?? "" { didSet { Keeps.defaults.set(templates, forKey: "templates") } }
    @ObservationIgnored private var saving: Task<Void, Never>?

    init() {
        theme = Store.shared.style.theme
        Store.shared.observe(self)
        recount()
    }

    /// A colour being picked changes many times a second.
    private func save() {
        saving?.cancel()
        let t = theme
        saving = Task {
            try? await Task.sleep(for: .milliseconds(60))
            if !Task.isCancelled { Store.shared.themes.save(t) }
        }
    }

    private func recount() { count = folder == nil ? 0 : Store.shared.core.notesIn(folder: "", nested: true, order: .name).count }

    func storeChanged(_ what: Store.Change) {
        core = Store.shared.settings
        folder = Store.shared.root
        recents = Store.shared.vault.recents.vaults
        error = Store.shared.vault.error
        if what.contains(.look) {
            style = Store.shared.style
            if saving == nil || theme == style.theme { theme = style.theme }
        }
        if what.contains(.vault) { recount() }
    }

    func edit(_ e: SettingsEdit) { Store.shared.edit(e) }
}

struct SettingsView: View {
    enum Page: String, CaseIterable, Identifiable {
        case folder, look, notes, keys
        var id: String { rawValue }
        @MainActor var title: String {
            switch self {
            case .folder: tr("Папка")
            case .look: tr("Вид · настройки")
            case .notes: tr("Заметки")
            case .keys: tr("Клавиши")
            }
        }
        var icon: String {
            switch self {
            case .folder: "folder"
            case .look: "paintpalette"
            case .notes: "doc.text"
            case .keys: "keyboard"
            }
        }
    }
    @State private var model = SettingsModel()
    @State var page: Page = .folder
    @State var path: [Page] = []
    var close: () -> Void
    var choose: () -> Void

    var body: some View {
        // In another language, every text is another.
        let _ = model.language
        Group {
            if Kit.phone { phone } else { mac }
        }
        .foregroundStyle(Color(model.style.text))
        .tint(Color(model.style.accent))
    }

    private var phone: some View {
        NavigationStack(path: $path) {
            List(Page.allCases.filter { $0 != .keys }) { p in
                NavigationLink(value: p) { Label(p.title, systemImage: p.icon) }.listRowBackground(Color(model.style.fill))
            }
            .scrollContentBackground(.hidden)
            .background(Color(model.style.host))
            .navigationDestination(for: Page.self) { p in form(p).navigationTitle(p.title).navigationBarTitleDisplayMode(.inline).toolbar { barTitle(p.title) } }
            .navigationTitle(tr("Настройки"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                barTitle(tr("Настройки"))
                ToolbarItem(placement: .confirmationAction) { Button(tr("Готово"), action: close).font(Kit.scale == 1 ? nil : .system(size: UIFont.bar.pointSize)) }
            }
        }
        .font(Kit.scale == 1 ? nil : Kit.text(.body))
        .dynamicTypeSize(Kit.scale == 1 ? systems : Kit.nearest)
    }

    @Environment(\.dynamicTypeSize) private var systems

    /// The system's own title has one size.
    @ToolbarContentBuilder private func barTitle(_ title: String) -> some ToolbarContent {
        if Kit.scale != 1 { ToolbarItem(placement: .principal) { Text(title).font(Font(UIFont.bar)).lineLimit(1) } }
    }

    private var mac: some View {
        VStack(spacing: 0) {
            HStack(spacing: 4) {
                ForEach(Page.allCases) { p in
                    Button { page = p } label: {
                        HStack(spacing: 6) {
                            Image(systemName: p.icon).font(.system(size: Kit.barIcon))
                            Text(p.title)
                        }
                        .foregroundStyle(Color(page == p ? model.style.text : model.style.dim))
                        .padding(.horizontal, 10)
                        .frame(height: 28)
                        .contentShape(.rect)
                        .animation(Kit.fading(Motion.shade), value: page)
                    }
                    .buttonStyle(RowButtonStyle(style: model.style, isOn: page == p))
                }
                Spacer()
                Button(action: close) { Image(systemName: "xmark").font(.system(size: Kit.barIcon)).foregroundStyle(Color(model.style.dim)).frame(width: Kit.button.width, height: Kit.button.height).contentShape(.rect) }
                    .buttonStyle(RowButtonStyle(style: model.style, isInBar: true))
                    .keyboardShortcut(.cancelAction)
                    .accessibilityLabel(tr("Закрыть"))
            }
            .padding(10)
            Rectangle().fill(Color(model.style.line)).frame(height: 1)
            ZStack { form(page).id(page).transition(.opacity) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .animation(Kit.fading(), value: page)
        }
        .font(.system(size: Kit.sized(13)))
        .background(Color(model.style.host))
    }

    @ViewBuilder private func form(_ p: Page) -> some View {
        switch p {
        case .folder: FolderPage(model: model, choose: choose)
        case .look: LookPage(model: model)
        case .notes: NotesPage(model: model)
        case .keys: KeysPage(style: model.style)
        }
    }
}

/// The name over a group.
@MainActor private func name(_ title: String, _ style: EditorStyle) -> Text {
    let t = Text(title).foregroundStyle(Color(Kit.phone ? style.dim : style.text))
    return Kit.phone && Kit.scale != 1 ? t.font(Kit.text(.headline)) : t
}

@MainActor private func group<C: View>(_ title: String, _ style: EditorStyle, @ViewBuilder _ content: () -> C) -> some View {
    Section { content() } header: { name(title, style) }
}

/// Forms on the editor's own colours.
private struct PageStyle: ViewModifier {
    var style: EditorStyle
    func body(content: Content) -> some View {
        content
            .formStyle(.grouped)
            .scrollContentBackground(.hidden)
            .background(Color(style.host))
            .contentMargins(.top, Kit.phone ? 0 : 14, for: .scrollContent)
    }
}

private struct FolderPage: View {
    @Bindable var model: SettingsModel
    var choose: () -> Void

    var body: some View {
        Form {
            Group {
            Section {
                if let f = model.folder {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text((f as NSString).lastPathComponent).fontWeight(.semibold)
                            Text((f as NSString).abbreviatingWithTildeInPath).foregroundStyle(Color(model.style.dim)).font(Kit.text(.caption)).textSelection(.enabled)
                        }
                        Spacer()
                        Text(tr("\(model.count) заметок")).foregroundStyle(Color(model.style.dim))
                    }
                }
                Button(tr("Выбрать другую…"), action: choose).foregroundStyle(Color(model.style.accent))
                if let e = model.error { Text(e).foregroundStyle(Color(model.style.error)) }
            } header: {
                name(tr("Папка с заметками"), model.style)
            } footer: {
                Text(tr("Заметки — обычные файлы Markdown в этой папке. С ней одновременно могут работать и другие программы: их настройки не меняются.")).foregroundStyle(Color(Store.shared.style.dim)).font(Kit.text(.callout))
            }
            let others = model.recents.filter { $0.path != model.folder }
            if !others.isEmpty {
                group(tr("Открывались раньше"), model.style) {
                    ForEach(others) { r in
                        HStack {
                            Button { Task { await Store.shared.vault.open(r.location) } } label: {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(r.name)
                                    Text((r.path as NSString).abbreviatingWithTildeInPath).foregroundStyle(Color(model.style.dim)).font(Kit.text(.caption)).lineLimit(1).truncationMode(.middle)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .contentShape(.rect)
                            }
                            .buttonStyle(.plain)
                            Button(tr("Забыть"), systemImage: "xmark") { Store.shared.vault.forget(r) }.labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(Color(model.style.dim))
                        }
                    }
                }
            }
            }
            .listRowBackground(Color(model.style.fill))
        }
        .modifier(PageStyle(style: model.style))
    }
}

private struct LookPage: View {
    @Bindable var model: SettingsModel
    private var families: [(String, String)] { [("system", tr("Системный")), ("serif", tr("С засечками")), ("rounded", tr("Скруглённый")), ("mono", tr("Моноширинный"))] }

    var body: some View {
        Form {
            Group {
            Section {
                Picker(tr("Язык"), selection: $model.language) {
                    Text(tr("Как в системе")).tag(Language?.none)
                    ForEach(Language.allCases, id: \.self) { Text($0.name).tag(Language?.some($0)) }
                }
            } footer: {
                if !Kit.phone, Language.now != Keeps.begun {
                    Text(tr("Системные пункты меню сменят язык при следующем запуске.")).foregroundStyle(Color(Store.shared.style.dim)).font(Kit.text(.callout))
                }
            }
            group(tr("Светлый или тёмный"), model.style) {
                Picker(tr("Вид"), selection: Binding(get: { model.core.theme }, set: { model.edit(.theme(theme: $0)) })) {
                    Text(tr("Как в системе")).tag("system")
                    Text(tr("Светлый")).tag("light")
                    Text(tr("Тёмный")).tag("dark")
                }
                .pickerStyle(.segmented)
                .labelsHidden()
            }
            group(tr("Тема"), model.style) {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: Kit.sized(120)), spacing: 10)], spacing: 10) {
                    ForEach(Theme.ready, id: \.name) { t in Swatch(theme: t, isOn: model.theme.name == t.name, style: model.style) { model.theme = t } }
                }
                .padding(.vertical, 4)
            }
            group(tr("Свои цвета"), model.style) {
                colors(tr("Фон"), \.host)
                colors(tr("Текст"), \.text)
                colors(tr("Акцент"), \.accent)
                optional(tr("Окно"), \.background)
            }
            Section {
                Picker(tr("Шрифт"), selection: own(\.font)) { fonts }
                Picker(tr("Шрифт кода"), selection: own(\.codeFont)) { fonts }
                number(tr("Размер"), own(\.size), 11...26, 0.5) { $0.formatted() }
                    .background(StaysPut(ofSwitch: false, linked: model.linksSizes))
                if Kit.canLink { Toggle(tr("Связать размеры"), isOn: $model.linksSizes).background(StaysPut(ofSwitch: true, linked: model.linksSizes)) }
                number(tr("Высота строки"), own(\.lineHeight), 1.2...2.2, 0.05) { $0.formatted(.number.precision(.fractionLength(2))) }
                number(tr("Ширина колонки"), own(\.columnWidth), 400...1200, 20) { ($0 * model.style.scale).rounded().formatted() }
            } header: {
                name(tr("Текст"), model.style)
            } footer: {
                if Kit.canLink { Text(tr("Если связать размеры, вместе с текстом заметки пропорционально меняются списки, папки, панели и отступы.")).foregroundStyle(Color(Store.shared.style.dim)).font(Kit.text(.callout)) }
            }
            Section {
                Picker(tr("Анимации"), selection: $model.motion) {
                    Text(tr("Всегда")).tag(Motion.Mode.always)
                    Text(tr("Как в системе")).tag(Motion.Mode.system)
                    Text(tr("Выключены")).tag(Motion.Mode.never)
                }
            } footer: {
                Text(tr("Движения короткие. «Как в системе» выключает их вместе с «Уменьшением движения». Тема лежит в папке заметок, в .sunderstone/theme.json: её можно менять и там, вид обновится сразу.")).foregroundStyle(Color(Store.shared.style.dim)).font(Kit.text(.callout))
            }
            }
            .listRowBackground(Color(model.style.fill))
        }
        .modifier(PageStyle(style: model.style))
    }

    @ViewBuilder private var fonts: some View {
        ForEach(families, id: \.0) { Text($0.1).tag($0.0) }
        Divider()
        ForEach(UIFont.familyNames.sorted().filter { !$0.hasPrefix(".") }, id: \.self) { Text($0).tag($0) }
    }

    /// Changes the theme and calls it the user's own.
    private func own<T>(_ k: WritableKeyPath<Theme, T>) -> Binding<T> {
        Binding(get: { model.theme[keyPath: k] }, set: {
            var t = model.theme
            t[keyPath: k] = $0
            t.name = "Своя"
            model.theme = t
        })
    }

    private func number(_ title: String, _ v: Binding<Double>, _ range: ClosedRange<Double>, _ step: Double, _ show: @escaping (Double) -> String) -> some View {
        Stepper(value: v, in: range, step: step) {
            HStack {
                Text(title)
                Spacer()
                Text(show(v.wrappedValue)).foregroundStyle(Color(model.style.dim)).monospacedDigit()
            }
        }
    }

    private func color(_ k: WritableKeyPath<Theme, String>) -> Binding<Color> {
        let text = own(k)
        return Binding(get: { Color(UIColor(hex: text.wrappedValue) ?? .gray) }, set: { text.wrappedValue = UIColor($0).hex })
    }

    private func colors(_ title: String, _ k: WritableKeyPath<Theme.Colors, String>) -> some View {
        let l: WritableKeyPath<Theme, Theme.Colors> = \.light, d: WritableKeyPath<Theme, Theme.Colors> = \.dark
        return pair(title, color(l.appending(path: k)), color(d.appending(path: k)))
    }

    /// One the theme may leave to be computed.
    private func optional(_ title: String, _ k: WritableKeyPath<Theme.Colors, String?>) -> some View {
        func bind(_ c: WritableKeyPath<Theme, Theme.Colors>) -> Binding<Color> {
            let v = own(c.appending(path: k))
            return Binding(get: { Color(UIColor(hex: v.wrappedValue ?? model.theme[keyPath: c].host) ?? .gray) }, set: { v.wrappedValue = UIColor($0).hex })
        }
        return pair(title, bind(\.light), bind(\.dark))
    }

    private func pair(_ title: String, _ light: Binding<Color>, _ dark: Binding<Color>) -> some View {
        HStack {
            Text(title)
            Spacer()
            Image(systemName: "sun.max").foregroundStyle(Color(model.style.dim)).font(Kit.text(.caption))
            ColorPicker(tr("Светлый"), selection: light, supportsOpacity: false).labelsHidden()
            Image(systemName: "moon").foregroundStyle(Color(model.style.dim)).font(Kit.text(.caption)).padding(.leading, 10)
            ColorPicker(tr("Тёмный"), selection: dark, supportsOpacity: false).labelsHidden()
        }
    }
}

/// Keeps its row under the finger while the rows above change their heights
/// with the size: the next touch must find the same button.
private struct StaysPut: UIViewRepresentable {
    /// The row of the switch; otherwise that of the size itself.
    var ofSwitch: Bool
    var linked: Bool

    func makeUIView(context: Context) -> Mark { Mark(ofSwitch, linked) }
    func updateUIView(_ v: Mark, context: Context) { v.linked = linked }

    final class Mark: UIView {
        private let ofSwitch: Bool
        var linked: Bool
        private var kept: (list: UICollectionView, row: IndexPath, y: CGFloat)?
        private var watch: NSKeyValueObservation?
        private var stop: Task<Void, Never>?

        init(_ ofSwitch: Bool, _ linked: Bool) {
            (self.ofSwitch, self.linked) = (ofSwitch, linked)
            super.init(frame: .zero)
            isUserInteractionEnabled = false
            NotificationCenter.default.addObserver(self, selector: #selector(resized), name: Kit.resized, object: nil)
        }

        required init?(coder: NSCoder) { fatalError() }

        /// Told before the rows are drawn anew.
        @objc private func resized() {
            guard (Store.shared.prefs.linksSizes != linked) == ofSwitch, window != nil else { return }
            var v: UIView? = superview
            while v != nil, !(v is UICollectionViewCell) { v = v?.superview }
            guard let cell = v as? UICollectionViewCell else { return }
            while v != nil, !(v is UICollectionView) { v = v?.superview }
            guard let list = v as? UICollectionView, let row = list.indexPath(for: cell) else { return }
            kept = (list, row, cell.center.y - list.contentOffset.y)
            if Motion.enabled, let old = list.snapshotView(afterScreenUpdates: false) {
                old.isUserInteractionEnabled = false
                old.frame = list.frame
                list.superview?.insertSubview(old, aboveSubview: list)
                UIView.animate(withDuration: Motion.fade, animations: { old.alpha = 0 }, completion: { _ in old.removeFromSuperview() })
            }
            // Rows are measured as they come on the screen, so it takes a few turns.
            watch = list.observe(\.contentSize) { [weak self] _, _ in MainActor.assumeIsolated { self?.hold() } }
            stop?.cancel()
            stop = Task { [weak self] in
                for _ in 0..<20 {
                    try? await Task.sleep(for: .milliseconds(16))
                    if Task.isCancelled { return }
                    self?.hold()
                }
                self?.watch = nil
                self?.kept = nil
            }
        }

        private func hold() {
            guard let (list, row, y) = kept, !list.isTracking, let now = list.layoutAttributesForItem(at: row) else { return }
            let inset = list.adjustedContentInset, most = max(-inset.top, list.contentSize.height + inset.bottom - list.bounds.height)
            let to = min(max(now.center.y - y, -inset.top), most)
            if abs(list.contentOffset.y - to) > 0.5 { list.contentOffset.y = to }
        }
    }
}

private struct Swatch: View {
    var theme: Theme
    var isOn: Bool
    var style: EditorStyle
    var pick: () -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let c = scheme == .dark ? theme.dark : theme.light
        Button(action: pick) {
            VStack(spacing: 5) {
                ZStack(alignment: .topLeading) {
                    Color(UIColor(hex: c.background ?? c.host) ?? .gray)
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Аа").font(Font(EditorStyle(theme: theme).font(size: 15, weight: .semibold))).foregroundStyle(Color(UIColor(hex: c.text) ?? .black))
                        HStack(spacing: 2) {
                            ForEach(c.facets ?? [c.accent], id: \.self) { Capsule().fill(Color(UIColor(hex: $0) ?? .blue)) }
                        }
                        .frame(width: c.facets == nil ? 26 : 40, height: 4)
                    }
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .background(Color(UIColor(hex: c.host) ?? .white), in: .rect(cornerRadius: Corner.key))
                    .padding(.leading, 22)
                    .padding([.top, .trailing, .bottom], 5)
                }
                .frame(height: 58)
                .clipShape(.rect(cornerRadius: Corner.block))
                .overlay(RoundedRectangle(cornerRadius: Corner.block).strokeBorder(Color(isOn ? style.accent : style.line), lineWidth: isOn ? 2 : 1))
                Text(tr(named: theme.name)).font(.system(size: max(11, Kit.sized(12)))).foregroundStyle(Color(isOn ? style.text : style.dim))
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn ? .isSelected : [])
    }
}

private struct NotesPage: View {
    @Bindable var model: SettingsModel

    var body: some View {
        Form {
            Group {
            Section {
                Toggle(tr("Открывать заметки свёрнутыми"), isOn: $model.foldsNotes)
            } footer: {
                Text(tr("Сначала видны только верхние заголовки, пункты и выноски. Что вы раскроете, в этой заметке останется раскрытым.")).foregroundStyle(Color(Store.shared.style.dim)).font(Kit.text(.callout))
            }
            Section {
                Toggle(tr("Показывать свойства в заметке"), isOn: $model.showsProperties)
            } footer: {
                Text(tr("Свойства всегда есть в правой панели. Если включить, они будут и над текстом заметки, под её названием.")).foregroundStyle(Color(Store.shared.style.dim)).font(Kit.text(.callout))
            }
            group(tr("Новые заметки"), model.style) {
                Picker(tr("Создавать"), selection: Binding(get: { model.core.newNoteLocation }, set: { model.edit(.newNoteLocation(location: $0)) })) {
                    Text(tr("Рядом с открытой")).tag("current")
                    Text(tr("В самом верху")).tag("root")
                }
            }
            Section {
                Picker(tr("Складывать"), selection: Binding(get: { model.core.attachmentLocation }, set: { model.edit(.attachmentLocation(location: $0)) })) {
                    Text(tr("Рядом с заметкой")).tag("note")
                    Text(tr("В папку внутри её папки")).tag("subfolder")
                    Text(tr("В одну общую папку")).tag("folder")
                }
                if model.core.attachmentLocation != "note" { Line(tr("Папка"), model.core.attachmentsFolder) { model.edit(.attachmentsFolder(folder: $0)) } }
            } header: {
                name(tr("Картинки и вложения"), model.style)
            }
            Section {
                Line(tr("Папка"), model.core.dailyFolder) { model.edit(.dailyFolder(folder: $0)) }
                Line(tr("Название"), model.core.dailyFormat) { model.edit(.dailyFormat(format: $0)) }
                Line(tr("Шаблон"), model.core.dailyTemplate) { model.edit(.dailyTemplate(template: $0)) }
            } header: {
                name(tr("Ежедневные заметки"), model.style)
            } footer: {
                Text(tr("Название пишется по образцу YYYY-MM-DD. Шаблон — путь к заметке в этой папке.")).foregroundStyle(Color(Store.shared.style.dim)).font(Kit.text(.callout))
            }
            PrivateSection(model: model)
            Section {
                Line(tr("Папка"), model.templates, hint: Commands.templatesFolder) { model.templates = $0 }
            } header: {
                name(tr("Шаблоны"), model.style)
            } footer: {
                Text(tr("В шаблонах работают {{date}}, {{time}} и {{title}}.")).foregroundStyle(Color(Store.shared.style.dim)).font(Kit.text(.callout))
            }
            }
            .listRowBackground(Color(model.style.fill))
        }
        .modifier(PageStyle(style: model.style))
    }

    /// How notes are locked, and the code that opens them elsewhere.
    private struct PrivateSection: View {
        @Bindable var model: SettingsModel
        @State private var code: String?
        @State private var fault: String?
        private var locks: Locks { Store.shared.locks }

        var body: some View {
            Section {
                Picker(tr("Защищать"), selection: $model.lockWay) {
                    Text(tr("Каждый раз спрашивать")).tag(LockWay?.none)
                    if let r = locks.reader { Text(r.name).tag(LockWay?.some(.finger)) }
                    Text(tr("Своим паролем")).tag(LockWay?.some(.password))
                }
                if let key = locks.folderKey, locks.has(key) {
                    if let code { CodeBox(code: code, style: model.style).transition(.opacity) } else {
                        Button(tr("Показать код восстановления…")) { show(key) }.foregroundStyle(Color(model.style.accent))
                    }
                    if let fault { Text(fault).foregroundStyle(Color(model.style.error)).font(Kit.text(.callout)) }
                }
            } header: {
                name(tr("Приватные заметки"), model.style)
            } footer: {
                Text(tr("Шифруется текст заметки. Название и свойства остаются открытыми, чтобы её можно было найти.")).foregroundStyle(Color(Store.shared.style.dim)).font(Kit.text(.callout))
            }
            .animation(Kit.fading(), value: code)
        }

        private func show(_ key: String) {
            Task {
                do throws(Locks.Fault) {
                    code = try await locks.codes(tr("показать код восстановления"))[key]
                    fault = nil
                } catch { fault = error.text }
            }
        }
    }

    /// A line of text, kept when the user is done with it.
    private struct Line: View {
        var title: String, value: String, hint: String, done: (String) -> Void
        @State private var text = ""
        @FocusState private var on: Bool

        init(_ title: String, _ value: String, hint: String = "", done: @escaping (String) -> Void) { (self.title, self.value, self.hint, self.done) = (title, value, hint, done) }

        var body: some View {
            LabeledContent(title) {
                TextField(title, text: $text, prompt: placeholder(hint.isEmpty ? tr("Нет · не задано") : hint, Store.shared.style))
                    .multilineTextAlignment(.trailing)
                    .focused($on)
                    .autocorrectionDisabled()
                    .textInputAutocapitalization(.never)
                    .onSubmit(finish)
                    .onChange(of: on) { if !on { finish() } }
                    .onAppear { text = value }
                    .onDisappear(perform: finish)
                    .onChange(of: value) { if !on { text = value } }
            }
        }

        private func finish() { if text != value { done(text.trimmingCharacters(in: .whitespaces)) } }
    }
}

private struct KeysPage: View {
    var style: EditorStyle
    @State private var query = ""
    @State private var editing: String?
    @State private var changed = 0

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField(tr("Найти команду"), text: $query, prompt: placeholder(tr("Найти команду"), style)).textFieldStyle(.plain)
                Button(tr("Вернуть исходные")) {
                    Commands.resetKeys()
                    changed += 1
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color(style.accent))
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            ScrollView {
                LazyVStack(spacing: 0) {
                    let q = query.lowercased()
                    ForEach(Commands.all.filter { q.isEmpty || $0.title.lowercased().contains(q) }, id: \.id) { c in
                        HStack {
                            Image(systemName: c.icon).frame(width: 22).foregroundStyle(Color(style.dim)).font(.system(size: Kit.rowIcon))
                            Text(c.title)
                            Spacer()
                            if editing == c.id {
                                KeyCatcher { combo in
                                    if let combo {
                                        if let other = Commands.holder(of: combo, except: c.id) { Commands.setKey(other.id, nil) }
                                        Commands.setKey(c.id, combo)
                                    }
                                    editing = nil
                                    changed += 1
                                }
                                .frame(width: 150, height: 22)
                            } else {
                                Button { editing = c.id } label: {
                                    Text(Commands.key(c)?.shown ?? tr("Нет · не задано"))
                                        .foregroundStyle(Color(Commands.key(c) == nil ? style.faint : style.text))
                                        .padding(.horizontal, 8)
                                        .frame(minWidth: 44, minHeight: 22)
                                        .background(Color(style.row), in: .rect(cornerRadius: Corner.key))
                                }
                                .buttonStyle(.plain)
                                Button(tr("Без клавиши"), systemImage: "xmark") {
                                    Commands.setKey(c.id, nil)
                                    changed += 1
                                }
                                .labelStyle(.iconOnly).buttonStyle(.plain).foregroundStyle(Color(style.faint)).font(.system(size: Kit.smallIcon))
                                .opacity(Commands.key(c) == nil ? 0 : 1)
                            }
                        }
                        .frame(height: 32)
                        .padding(.horizontal, 20)
                    }
                }
                .id(changed)
                .padding(.bottom, 16)
            }
        }
    }
}

/// Waits for a key with its modifiers; Esc gives up.
private struct KeyCatcher: UIViewRepresentable {
    var done: (KeyCombo?) -> Void

    func makeUIView(context: Context) -> Catcher { Catcher(done) }
    func updateUIView(_ v: Catcher, context: Context) {}

    final class Catcher: UILabel {
        private var done: ((KeyCombo?) -> Void)?
        init(_ done: @escaping (KeyCombo?) -> Void) {
            self.done = done
            super.init(frame: .zero)
            text = tr("Нажмите клавиши")
            font = .systemFont(ofSize: 12)
            textAlignment = .center
            textColor = Store.shared.style.accent
        }
        required init?(coder: NSCoder) { fatalError() }
        override var canBecomeFirstResponder: Bool { true }
        override func didMoveToWindow() {
            guard window != nil else { return Keys.isRecording = false }
            Keys.isRecording = true
            DispatchQueue.main.async { self.becomeFirstResponder() }
        }
        override func resignFirstResponder() -> Bool {
            finish(nil)
            return super.resignFirstResponder()
        }
        private func finish(_ c: KeyCombo?) {
            let d = done
            done = nil
            Keys.isRecording = false
            d?(c)
        }

        override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
            guard let key = presses.first?.key else { return }
            let named: [UIKeyboardHIDUsage: String] = [
                .keyboardUpArrow: UIKeyCommand.inputUpArrow, .keyboardDownArrow: UIKeyCommand.inputDownArrow, .keyboardLeftArrow: UIKeyCommand.inputLeftArrow, .keyboardRightArrow: UIKeyCommand.inputRightArrow,
                .keyboardReturnOrEnter: "\r", .keyboardTab: "\t", .keyboardDeleteOrBackspace: UIKeyCommand.inputDelete, .keyboardF1: UIKeyCommand.f1, .keyboardF2: UIKeyCommand.f2, .keyboardF3: UIKeyCommand.f3, .keyboardF4: UIKeyCommand.f4, .keyboardF5: UIKeyCommand.f5, .keyboardF6: UIKeyCommand.f6,
            ]
            if key.keyCode == .keyboardEscape { return finish(nil) }
            let flags = key.modifierFlags.intersection([.command, .shift, .alternate, .control])
            // The modifiers alone aren't a key yet.
            if (UIKeyboardHIDUsage.keyboardLeftControl.rawValue...UIKeyboardHIDUsage.keyboardRightGUI.rawValue).contains(key.keyCode.rawValue) { return }
            let input = named[key.keyCode] ?? Keys.input(key)
            guard !input.isEmpty, !flags.isDisjoint(with: [.command, .control]) || input.hasPrefix("UIKeyInputF") else { return }
            finish(KeyCombo(input: input, flags: flags))
        }
    }
}
