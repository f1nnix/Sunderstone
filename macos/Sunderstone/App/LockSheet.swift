// The window that asks how to lock a note: with a finger or a password. The
// first time a finger is chosen in a folder it shows the recovery code, and
// on another device it asks for that code.

import SunderstoneBlockEditor
import SunderstoneBlocks
import SunderstoneRust
import SwiftUI

@MainActor @Observable final class LockModel {
    enum Step: Equatable {
        case way
        /// A new key: its code is to be written down. `anew`: the folder had
        /// another one.
        case save(LockKeys, anew: Bool)
        /// The folder's key was made on another device.
        case code
    }

    let path: String
    let reader: Locks.Reader?
    private(set) var step = Step.way
    var way: LockWay { didSet { fault = nil } }
    var always: Bool
    var password = "" { didSet { fault = nil } }
    var again = "" { didSet { fault = nil } }
    var code = "" { didSet { fault = nil } }
    private(set) var fault: String?
    private(set) var isBusy = false
    /// How many times the field was wrong: it shakes.
    private(set) var no = 0
    @ObservationIgnored let close: () -> Void
    @ObservationIgnored var onHeight: (CGFloat) -> Void = { _ in }
    private var store: Store { Store.shared }

    init(_ path: String, close: @escaping () -> Void) {
        self.path = path
        self.close = close
        let r = Store.shared.locks.reader, chosen = Store.shared.prefs.lockWay
        reader = r
        way = r == nil ? .password : chosen ?? .finger
        always = chosen != nil
    }

    var name: String { ((path as NSString).lastPathComponent as NSString).deletingPathExtension }

    var canGo: Bool {
        guard !isBusy else { return false }
        return switch step {
        case .way: way == .finger || !password.isEmpty && !again.isEmpty
        case .save: true
        case .code: !code.isEmpty
        }
    }

    func go() {
        guard canGo else { return }
        switch step {
        case .way:
            guard way == .finger else {
                guard password == again else { return refuse(tr("Пароли не совпадают")) }
                return lock(.password(password: password))
            }
            let locks = store.locks
            guard let key = locks.folderKey else { return step = .save(newLockKeys(), anew: false) }
            if locks.has(key) { lock(.key(publicKey: key)) } else { step = .code }
        case .save(let keys, _): begin(keys)
        case .code:
            guard let keys = lockKeys(code: code) else { return refuse(tr("Это не код восстановления: он начинается с AGE-SECRET-KEY-1")) }
            guard keys.publicKey == store.locks.folderKey else { return refuse(tr("Код от другого ключа")) }
            begin(keys)
        }
    }

    /// The old code is lost: the folder gets another key.
    func anew() {
        fault = nil
        step = .save(newLockKeys(), anew: true)
    }

    private func begin(_ keys: LockKeys) {
        isBusy = true
        Task {
            do throws(Locks.Fault) {
                try await store.locks.begin(keys)
                lock(.key(publicKey: keys.publicKey))
            } catch { fault = error.text }
            isBusy = false
        }
    }

    private func lock(_ to: LockTo) {
        store.prefs.lockWay = always ? way : nil
        store.lock(.protect(path: path, to: to))
        (password, again, code) = ("", "", "")
        close()
    }

    private func refuse(_ why: String) {
        fault = why
        no += 1
    }
}

struct LockSheet: View {
    @Bindable var model: LockModel
    @FocusState private var field: Int?
    private var s: EditorStyle { Store.shared.style }

    var body: some View {
        if Kit.phone { ScrollView { content }.scrollBounceBehavior(.basedOnSize).background(Color(s.host)) } else { content }
    }

    private var content: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(title).font(.system(size: Kit.sized(Kit.phone ? 20 : 15), weight: .semibold)).lineLimit(2)
            ZStack(alignment: .topLeading) {
                switch model.step {
                case .way: way.transition(.opacity)
                case .save(let keys, let anew): save(keys, anew).transition(.opacity)
                case .code: code.transition(.opacity)
                }
            }
            buttons.padding(.top, 20)
        }
        .padding(Kit.phone ? 22 : 20)
        .frame(width: Kit.phone ? nil : 400)
        .frame(maxWidth: Kit.phone ? .infinity : nil, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { model.onHeight($0) }
        .font(Font(UIFont.row))
        .foregroundStyle(Color(s.text))
        .tint(Color(s.accent))
        .background(Color(s.host))
        .animation(Kit.fading(Motion.appear), value: model.step)
        .animation(Kit.fading(Motion.appear), value: model.way)
        .animation(Kit.fading(), value: model.fault)
        .animation(Kit.fading(Motion.appear), value: field == nil)
        .onAppear { if model.way == .password, !Kit.phone { field = 0 } }
        .onChange(of: model.way) { field = model.way == .password ? 0 : nil }
        .onChange(of: model.step) { field = model.step == .code ? 2 : nil }
    }

    private var title: String {
        switch model.step {
        case .way: tr("Защитить «\(model.name)»")
        case .save, .code: tr("Код восстановления")
        }
    }

    private func note(_ text: String, _ colour: UIColor? = nil) -> some View { Text(text).foregroundStyle(Color(colour ?? s.dim)).font(Font(UIFont.rowSmall)).fixedSize(horizontal: false, vertical: true) }

    /// What went wrong takes the place of `text`.
    private func line(_ text: String) -> some View { note(model.fault ?? text, model.fault == nil ? nil : s.error).id(model.fault).transition(.opacity) }

    // MARK: How

    private var way: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let r = model.reader {
                VStack(spacing: 2) {
                    choice(.finger, r.icon, r.name)
                    choice(.password, "key", tr("Свой пароль"))
                }
                .padding(.top, 14)
            }
            if model.way == .password {
                VStack(spacing: 8) {
                    entry(tr("Пароль"), $model.password, 0)
                    entry(tr("Ещё раз"), $model.again, 1)
                }
                .padding(.top, 14)
                line(tr("Пароль нигде не хранится. Забытый не восстановить.")).padding(.top, 8)
            } else {
                line(tr("На другом устройстве заметку откроет код восстановления, один на всю папку.")).padding(.top, 12)
            }
            Toggle(tr("Всегда так"), isOn: $model.always).toggleStyle(CheckStyle(accent: Color(s.accent), dim: Color(s.dim))).padding(.top, 16)
            // Under a keyboard there is no room for it.
            if !Kit.phone || field == nil {
                Rectangle().fill(Color(s.line)).frame(height: 1).padding(.top, 16)
                note(tr("Название, свойства и вложения не шифруются. В прежних копиях файла, например в Time Machine или истории iCloud, текст остаётся открытым.")).padding(.top, 12)
            }
        }
    }

    private func choice(_ w: LockWay, _ icon: String, _ name: String) -> some View {
        Button { model.way = w } label: {
            HStack(spacing: 10) {
                Image(systemName: icon).font(.system(size: Kit.sized(Kit.phone ? 19 : 15))).foregroundStyle(Color(model.way == w ? s.accent : s.dim)).frame(width: Kit.sized(24))
                Text(name)
                Spacer()
                if model.way == w { Image(systemName: "checkmark").font(.system(size: Kit.rowIcon, weight: .medium)).foregroundStyle(Color(s.accent)).transition(.opacity) }
            }
            .padding(.horizontal, 10)
            .frame(height: Kit.touched(Kit.phone ? 46 : 34))
            .contentShape(.rect)
        }
        .buttonStyle(RowButtonStyle(style: s, isOn: model.way == w))
        .accessibilityAddTraits(model.way == w ? .isSelected : [])
    }

    private func entry(_ name: String, _ text: Binding<String>, _ n: Int, secure: Bool = true) -> some View {
        Group {
            if secure { SecureField(name, text: text, prompt: placeholder(name, s)) } else { TextField(name, text: text, prompt: placeholder(name, s)) }
        }
        .textFieldStyle(.plain)
        .textContentType(.init(rawValue: ""))
        .autocorrectionDisabled()
        .textInputAutocapitalization(.never)
        .focused($field, equals: n)
        .submitLabel(n == 0 ? .next : .go)
        .onSubmit { if n == 0 { field = 1 } else { model.go() } }
        .padding(.horizontal, 10)
        .frame(height: max(Kit.phone ? 44 : 30, Kit.sized(30)))
        .background(Color(s.row), in: .rect(cornerRadius: Corner.control))
        .modifier(Shake(times: CGFloat(model.no)))
        .animation(Motion.enabled ? .linear(duration: 0.28) : nil, value: model.no)
    }

    // MARK: The code

    private func save(_ keys: LockKeys, _ anew: Bool) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            note(tr("Он открывает заметки этой папки на другом устройстве, и здесь тоже, если \(model.reader?.name ?? "") настроят заново. Сохраните его там же, где пароли."))
            CodeBox(code: keys.code, style: s)
            if model.fault != nil { line("") }
            if anew { note(tr("Заметки, защищённые раньше, этот код не откроет.")) }
        }
        .padding(.top, 10)
    }

    private var code: some View {
        VStack(alignment: .leading, spacing: 12) {
            note(tr("Ключ этой папки сделан на другом устройстве. Введите код один раз, дальше заметки откроет \(model.reader?.name ?? "")."))
            entry(tr("Код восстановления"), $model.code, 2, secure: false)
            if model.fault != nil { line("") }
            Button(tr("Кода нет, сделать новый ключ")) { model.anew() }.buttonStyle(.plain).foregroundStyle(Color(s.accent)).font(Font(UIFont.rowSmall))
        }
        .padding(.top, 10)
    }

    // MARK: Buttons

    private var buttons: some View {
        HStack(spacing: 18) {
            Spacer()
            if model.isBusy { ProgressView().controlSize(.small).transition(.opacity) }
            Button(tr("Отмена"), action: model.close).buttonStyle(.plain).foregroundStyle(Color(s.dim)).keyboardShortcut(.cancelAction).frame(minHeight: Kit.phone ? 44 : 30)
            Button(action: model.go) {
                Text(go)
                    .fontWeight(.medium)
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
                    .foregroundStyle(Color(model.canGo ? s.host : s.dim.withAlphaComponent(0.6)))
                    .padding(.horizontal, 16)
                    .frame(height: max(Kit.phone ? 44 : 30, Kit.sized(30)))
                    .background(Color(model.canGo ? s.accent : s.fill), in: .rect(cornerRadius: Corner.floating))
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .keyboardShortcut(.defaultAction)
            .disabled(!model.canGo)
            .animation(Kit.fading(Motion.shade), value: model.canGo)
        }
    }

    private var go: String { if case .save = model.step { tr("Код сохранён, защитить") } else { tr("Защитить") } }
}

/// The code, to be written down.
struct CodeBox: View {
    var code: String, style: EditorStyle
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Lines are full, not broken at a hyphen.
            Text(code.replacing("-", with: "\u{2060}-\u{2060}"))
                .font(.system(size: Kit.sized(Kit.phone ? 15 : 13), design: .monospaced))
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityLabel(tr("Код восстановления"))
                .accessibilityValue(code)
            Button {
                Locks.copy(code)
                copied = true
            } label: { Label(copied ? tr("Скопировано") : tr("Скопировать"), systemImage: copied ? "checkmark" : "doc.on.doc").contentShape(.rect) }
                .buttonStyle(.plain)
                .foregroundStyle(Color(style.accent))
                .font(Font(UIFont.rowSmall))
                .frame(minHeight: Kit.phone ? 30 : 20)
                .animation(Kit.fading(), value: copied)
        }
        .padding(12)
        .background(Color(style.fill), in: .rect(cornerRadius: Corner.block))
    }
}

/// A field says no.
private struct Shake: GeometryEffect {
    var times: CGFloat
    var animatableData: CGFloat {
        get { times }
        set { times = newValue }
    }
    func effectValue(size: CGSize) -> ProjectionTransform {
        let part = times - times.rounded(.down)
        return ProjectionTransform(CGAffineTransform(translationX: sin(part * .pi * 4) * 7 * (1 - part), y: 0))
    }
}
