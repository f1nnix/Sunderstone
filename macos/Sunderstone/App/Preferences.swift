// What the app remembers itself; the core has its own settings.

import SunderstoneBlockEditor
import SunderstoneBlocks
import UIKit

enum SortOrder: String, Codable, CaseIterable {
    case modified, created, name
    var title: String {
        switch self {
        case .modified: tr("По изменению")
        case .created: tr("По созданию")
        case .name: tr("По имени")
        }
    }
}

/// What the list shows.
enum Source: Codable, Hashable {
    /// A folder's path; "" is the whole of it.
    case folder(String)
    case tag(String)
}

@MainActor final class Preferences {
    /// Of one folder of notes.
    struct Local: Codable {
        var source = Source.folder("")
        /// Folders whose notes below aren't shown (they are by default at
        /// the top), or are.
        var nested: [String: Bool] = [:]
        var order = SortOrder.modified
        var pinned: [String] = []
        var closed: Set<String> = []
        var opened: Set<String> = []
        var tagsOpen = false
        /// Where each note was left, the latest last.
        var places: [String: EditorPosition] = [:]
        var visited: [String] = []
        /// The view each base was left on.
        var baseViews: [String: String]?
    }

    var local = Local() { didSet { later() } }
    var showsFolders: Bool { didSet { defaults.set(showsFolders, forKey: "showsFolders") } }
    var showsList: Bool { didSet { defaults.set(showsList, forKey: "showsList") } }
    var showsInspector: Bool { didSet { defaults.set(showsInspector, forKey: "showsInspector") } }
    /// The note's properties over its text, too; they are always in the
    /// panel on the right.
    var showsProperties: Bool { didSet { defaults.set(showsProperties, forKey: "showsProperties") } }
    /// The size of the text is that of the whole interface. Of this device: the
    /// theme with the size itself is in the folder, for all of them.
    var linksSizes: Bool { didSet { defaults.set(linksSizes, forKey: "linksSizes") } }
    /// Notes the user never folded are opened folded.
    var foldsNotes: Bool { didSet { defaults.set(foldsNotes, forKey: "foldsNotes") } }
    /// How notes are locked, when the user doesn't want to be asked each time.
    var lockWay: LockWay? { didSet { defaults.set(lockWay?.rawValue, forKey: "lockWay") } }
    var inspectorTab: Int { didSet { defaults.set(inspectorTab, forKey: "inspectorTab") } }
    var foldersWidth: CGFloat { didSet { defaults.set(foldersWidth, forKey: "foldersWidth") } }
    var listWidth: CGFloat { didSet { defaults.set(listWidth, forKey: "listWidth") } }
    var motion: Motion.Mode {
        didSet {
            defaults.set(motion.rawValue, forKey: "motion")
            Motion.mode = motion
        }
    }
    /// The theme of folders that have no file of their own.
    var theme: Theme { didSet { defaults.set(try? JSONEncoder().encode(theme), forKey: "theme") } }
    /// How PDFs and recordings are looked at.
    var files: FileOptions { didSet { defaults.set(try? JSONEncoder().encode(files), forKey: "files") } }
    /// Keys the user chose, by command; an empty one: no key.
    var keys: [String: String] { didSet { defaults.set(keys, forKey: "keys") } }

    private let defaults = Keeps.defaults
    private var root: String?
    private var saving: Task<Void, Never>?

    init() {
        defaults.register(defaults: ["showsFolders": true, "showsList": true, "foldersWidth": 212.0, "listWidth": 252.0])
        showsFolders = defaults.bool(forKey: "showsFolders")
        showsList = defaults.bool(forKey: "showsList")
        showsInspector = defaults.bool(forKey: "showsInspector")
        showsProperties = defaults.bool(forKey: "showsProperties")
        linksSizes = defaults.bool(forKey: "linksSizes")
        foldsNotes = defaults.bool(forKey: "foldsNotes")
        lockWay = defaults.string(forKey: "lockWay").flatMap(LockWay.init)
        inspectorTab = defaults.integer(forKey: "inspectorTab")
        foldersWidth = defaults.double(forKey: "foldersWidth")
        listWidth = defaults.double(forKey: "listWidth")
        motion = defaults.string(forKey: "motion").flatMap(Motion.Mode.init) ?? .always
        theme = defaults.data(forKey: "theme").flatMap { try? JSONDecoder().decode(Theme.self, from: $0) } ?? .standard
        files = defaults.data(forKey: "files").flatMap { try? JSONDecoder().decode(FileOptions.self, from: $0) } ?? FileOptions()
        keys = defaults.dictionary(forKey: "keys") as? [String: String] ?? [:]
        Motion.mode = motion
    }

    // MARK: Per folder

    /// Beside the app's other files, not in the folder: it's of this device.
    private func file(_ root: String) -> URL {
        let name = root.unicodeScalars.reduce(UInt64(5381)) { $0 &* 33 &+ UInt64($1.value) }
        return Keeps.support.appending(path: "folders/\(String(name, radix: 16)).json")
    }

    func folder(root: String?) {
        guard root != self.root else { return }
        save()
        self.root = root
        local = root.flatMap { try? Data(contentsOf: file($0)) }.flatMap { try? JSONDecoder().decode(Local.self, from: $0) } ?? Local()
        saving?.cancel()
    }

    private func later() {
        saving?.cancel()
        saving = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { self?.save() }
        }
    }

    func save() {
        saving?.cancel()
        guard let root, let data = try? JSONEncoder().encode(local) else { return }
        let u = file(root)
        try? FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: u, options: .atomic)
    }

    func isNested(_ path: String) -> Bool { local.nested[path] ?? path.isEmpty }

    func leave(_ note: String, at p: EditorPosition) {
        guard local.places[note] != p else { return }
        local.places[note] = p
        local.visited.removeAll { $0 == note }
        local.visited.append(note)
        if local.visited.count > 600 {
            local.places[local.visited[0]] = nil
            local.visited.removeFirst()
        }
    }

    /// A note or folder is somewhere else now.
    func moved(_ from: String, to: String) {
        func new(_ p: String) -> String { p == from ? to : p.hasPrefix(from + "/") ? to + p.dropFirst(from.count) : p }
        local.pinned = local.pinned.map(new)
        local.places = Dictionary(local.places.map { (new($0), $1) }, uniquingKeysWith: { a, _ in a })
        local.visited = local.visited.map(new)
        local.nested = Dictionary(local.nested.map { (new($0), $1) }, uniquingKeysWith: { a, _ in a })
        local.closed = Set(local.closed.map(new))
        local.opened = Set(local.opened.map(new))
        if case .folder(let p) = local.source { local.source = .folder(new(p)) }
    }
}

/// The look of the open folder, `.sunderstone/theme.json` in it: the same on every
/// device, changed by hand or in the settings, followed as it changes.
@MainActor final class ThemeFile {
    private unowned let store: Store
    private(set) var theme: Theme?
    private var stamp: Date?
    private var timer: Timer?
    private var url: URL? { store.root.map { URL(filePath: $0).appending(path: ".sunderstone/theme.json") } }

    init(_ store: Store) {
        self.store = store
        timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in MainActor.assumeIsolated { self?.look() } }
        timer?.tolerance = 0.5
    }

    func moved() {
        stamp = nil
        theme = nil
        read()
        store.themeMoved()
    }

    func look() {
        guard let url, UIApplication.shared.applicationState != .background else { return }
        let now = (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.modificationDate] as? Date
        guard now != stamp else { return }
        read()
        store.themeMoved()
    }

    private func read() {
        guard let url else { return }
        stamp = (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.modificationDate] as? Date
        guard let data = try? Data(contentsOf: url) else {
            theme = nil
            return
        }
        // A file with a mistake in it changes nothing until it's right.
        if let t = try? JSONDecoder().decode(Theme.self, from: data) { theme = t }
    }

    func save(_ t: Theme) {
        store.prefs.theme = t
        theme = t
        store.themeMoved()
        guard let url else { return }
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? e.encode(t) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
        stamp = (try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false)))?[.modificationDate] as? Date
    }
}

/// Where the app keeps its own things. A test run (SUNDERSTONE_SUPPORT) has its
/// own place and touches nothing of the user's.
enum Keeps {
    private static let test = path("SUNDERSTONE_SUPPORT")
    static var isTest: Bool { test != nil }

    /// A path given to a test run. On a phone only "~" is known from outside.
    static func path(_ name: String) -> String? {
        ProcessInfo.processInfo.environment[name].map { ($0 as NSString).expandingTildeInPath }
    }

    static let support = test.map { URL(filePath: $0, directoryHint: .isDirectory) } ?? URL.applicationSupportDirectory.appending(path: "Sunderstone", directoryHint: .isDirectory)
    private static let domain = test == nil ? Bundle.main.bundleIdentifier ?? "" : "com.sunderstone.app.test"
    nonisolated(unsafe) static let defaults: UserDefaults = {
        guard let test else { return .standard }
        let own = UserDefaults(suiteName: domain)!
        // An empty place is a new test: what the one before it chose is no
        // concern of it.
        if (try? FileManager.default.contentsOfDirectory(atPath: test))?.isEmpty ?? true { own.removePersistentDomain(forName: domain) }
        return own
    }()

    // MARK: The language

    /// The system's own key: a language chosen for the app in the system's
    /// settings and one chosen in the app are the same thing.
    private static let languages = "AppleLanguages"

    /// The one the user chose; none: as the system has it.
    static var language: Language? {
        get { (defaults.persistentDomain(forName: domain)?[languages] as? [String])?.first.flatMap { Language(rawValue: String($0.prefix(2))) } }
        set { if let newValue { defaults.set([newValue.rawValue], forKey: languages) } else { defaults.removeObject(forKey: languages) } }
    }

    /// The one the app started in: the menus the system makes keep it.
    @MainActor static var begun = Language.ru

    /// The first of the system's languages the app has, or English.
    static var systemLanguage: Language {
        if test != nil { return ProcessInfo.processInfo.environment["SUNDERSTONE_LANGUAGE"].flatMap(Language.init) ?? .ru }
        let wanted = defaults.persistentDomain(forName: UserDefaults.globalDomain)?[languages] as? [String] ?? Locale.preferredLanguages
        return wanted.lazy.compactMap { Language(rawValue: String($0.prefix(2))) }.first ?? .en
    }
}
