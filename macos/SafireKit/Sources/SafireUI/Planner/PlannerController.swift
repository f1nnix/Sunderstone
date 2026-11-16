// The planner (View ▸ Planner, ⌘T; docs/spec-app.md §6, Rust src/planner.rs):
// every open task without a day on the left, the next two weeks on the right
// with the day's calendar events.
//
// Drag a task onto a day to plan it, onto the Unplanned column to unplan it
// (⌥-drop also picks the Reminders list). Keyboard: ↑↓ ←→ select, Space
// checks off, ↩ shows the task in its note, ⌃] / ⌃[ move it a day later /
// earlier, ⌫ unplans, Esc closes. Planning writes the task's date (⏳) into
// its note; the Reminders sync picks it up from there.
//
// The controller owns the state (anchor, selection, filter, events) and the
// task index (`AppServices.shared.taskIndex`, which `safire://task` links
// use too), refreshed in the background and coalesced. Edits run one after
// another: each finds its task in the index as it is when its turn comes,
// so quick key repeats (⌃] ⌃] ⌃]) all land.

public import AppKit
import SafireCore
import SafireEditor
import SafireMarkdown
import SafireSync

@MainActor
public final class PlannerController: NSObject {
    /// The planner of each main window (`attach(to:)`).
    private static var attached: [ObjectIdentifier: PlannerController] = [:]

    /// The window's planner, created the first time (later calls return the
    /// same one): sets `content.plannerView` and takes
    /// `content.onPlannerShown`.
    @discardableResult
    public static func attach(to window: MainWindowController) -> PlannerController {
        attached[ObjectIdentifier(window)] ?? PlannerController(window: window)
    }

    /// The window's planner, if it has one.
    public static func of(_ window: MainWindowController) -> PlannerController? {
        attached[ObjectIdentifier(window)]
    }

    public private(set) weak var window: MainWindowController?
    let view: PlannerView

    // State
    private(set) var anchor = SafireTasks.today()
    private(set) var selection: PlannerSelection?
    private(set) var snapshot: PlannerSnapshot
    var query = "" {
        didSet { if query != oldValue { rebuild() } }
    }
    var showChecklists = false {
        didSet { if showChecklists != oldValue { rebuild() } }
    }

    // Index refresh
    private var refreshing = false
    private var refreshAgain = false
    /// Notes re-read on the main thread while a background refresh runs:
    /// re-read again in its result, which may predate them.
    private var touched: [URL] = []
    private var vaultRoot: String?

    // Calendar
    private var events: [CalendarEvent] = []
    private var eventsFor: (anchor: LocalDate, at: Date)?
    private var askedCalendar = false

    // Edits, one at a time.
    private var jobs: [@MainActor () async -> Void] = []
    private var runningJobs = false

    /// The window's planner (prefer `attach(to:)`, which creates it only
    /// once). Sets `content.plannerView` and takes `content.onPlannerShown`.
    public init(window: MainWindowController) {
        self.window = window
        let today = SafireTasks.today()
        snapshot = PlannerSnapshot(today: today, anchor: today)
        view = PlannerView()
        super.init()
        view.controller = self
        Self.attached[ObjectIdentifier(window)] = self
        window.content.plannerView = view
        window.content.onPlannerShown = { [weak self] shown in self?.plannerShown(shown) }

        let services = AppServices.shared
        services.onVaultChanged.append { [weak self] in self?.refresh() }
        services.onWindowFocused.append { [weak self] in self?.refresh() }
        services.onNoteSaved.append { [weak self] url in self?.refreshFile(url) }
        services.onSyncState.append { [weak self] _ in self?.rebuild() }
        services.onSettingsChanged.append { [weak self] new, old in
            guard let self else { return }
            if new.plannerCalendar != old.plannerCalendar { eventsFor = nil }
            if new.plannerCalendar != old.plannerCalendar || new.remindersSync != old.remindersSync { rebuild() }
        }
        // Midnight: today moves on (posted on any thread).
        NotificationCenter.default.addObserver(forName: .NSCalendarDayChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.dayChanged() }
        }
        vaultRoot = window.vault.map { Self.path($0.root) }
        refresh()
    }

    /// The vault's notes changed (a rescan finished): bring the index up to
    /// date (Rust `set_notes`).
    public func notesChanged() {
        refresh()
    }

    var isShown: Bool { window?.content.isShowingPlanner ?? false }

    // MARK: - Showing

    private func plannerShown(_ shown: Bool) {
        guard shown else { return }
        // Back to today (Rust `reset`), fresh events, fresh tasks.
        anchor = SafireTasks.today()
        eventsFor = nil
        rebuild()
        view.scrollDaysToTop()
        refresh()
        focusLists()
    }

    /// Give the lists the keyboard: the selection's column, else Days.
    func focusLists() {
        guard isShown else { return }
        view.focus(selection?.column ?? .days)
    }

    func close() {
        window?.content.showPlanner(false)
    }

    private func dayChanged() {
        let today = SafireTasks.today()
        if anchor < today { anchor = today }
        eventsFor = nil
        rebuild()
    }

    // MARK: - The index

    private static func path(_ url: URL) -> String { url.standardizedFileURL.path(percentEncoded: false) }

    /// Re-read changed notes on a background thread (coalesced: one running
    /// plus one queued). A change pokes the Reminders sync.
    func refresh() {
        guard let window, let index = window.index else { return }
        checkVault()
        if refreshing {
            refreshAgain = true
            return
        }
        refreshing = true
        touched = []
        let notes = index.notes.map(\.url)
        let root = vaultRoot
        let start = AppServices.shared.taskIndex
        Task { [weak self] in
            var (fresh, changed) = await Task.detached(priority: .utility) {
                var copy = start
                let changed = copy.refresh(notes)
                return (copy, changed)
            }.value
            guard let self else { return }
            refreshing = false
            if root != vaultRoot {
                // Another vault was opened meanwhile.
                refreshAgain = true
            } else {
                for url in touched { changed = fresh.refreshFile(url) || changed }
                AppServices.shared.taskIndex = fresh
                if changed {
                    AppServices.shared.sync?.poke()
                    rebuild()
                }
            }
            touched = []
            if refreshAgain {
                refreshAgain = false
                refresh()
            }
        }
    }

    /// Re-read one note right away (after the planner or the editor wrote it).
    func refreshFile(_ url: URL?) {
        guard let url, window?.vault != nil else { return }
        if refreshing { touched.append(url) }
        if AppServices.shared.taskIndex.refreshFile(url) {
            AppServices.shared.sync?.poke()
            rebuild()
        }
    }

    /// Another vault was opened: start over.
    private func checkVault() {
        let root = window?.vault.map { Self.path($0.root) }
        guard root != vaultRoot else { return }
        vaultRoot = root
        selection = nil
        anchor = SafireTasks.today()
        events = []
        eventsFor = nil
        rebuild()
    }

    func find(_ key: PlannerKey) -> TaskItem? {
        AppServices.shared.taskIndex.fileTasks(key.url).first { $0.line == key.line }
    }

    // MARK: - Lists and status

    var lists: PlannerLists {
        #if DEBUG
            if let spec = ProcessInfo.processInfo.environment["SAFIRE_DEBUG_LISTS"] { return .debug(spec) }
        #endif
        let services = AppServices.shared
        return PlannerLists(state: services.syncState, syncOn: services.settings.remindersSync)
    }

    var status: PlannerStatus {
        let services = AppServices.shared
        guard services.sync != nil else { return .hidden }
        return PlannerStatus(state: services.syncState, syncOn: services.settings.remindersSync)
    }

    func statusButtonPressed() {
        switch status {
        case .needsAccess: AppServices.shared.sync?.requestAccess()
        case .noAccess: NSWorkspace.shared.open(SafireTasks.remindersPrivacySettingsURL)
        default: break
        }
    }

    // MARK: - Building what the view shows

    /// Recompute both columns and show them (only while the planner is
    /// shown: opening it rebuilds).
    func rebuild() {
        guard isShown else { return }
        ensureEvents()
        let index = AppServices.shared.taskIndex
        let input = PlannerInput(
            tasks: index.tasks, isChecklist: { index.isChecklist($0) }, today: SafireTasks.today(), anchor: anchor,
            query: query, showChecklists: showChecklists, events: events, lists: lists)
        snapshot = PlannerSnapshot(input)
        view.show(snapshot, selection: selection, status: status)
    }

    // MARK: - Calendar

    /// Fetch the shown days' events unless they were fetched for this
    /// anchor in the last minute (planner.rs:490-515). Access is asked for
    /// at most once per planner.
    private func ensureEvents() {
        guard AppServices.shared.settings.plannerCalendar, !SupportFolder.ephemeral, let sync = AppServices.shared.sync else {
            events = []
            return
        }
        if let e = eventsFor, e.anchor == anchor, Date().timeIntervalSince(e.at) < 60 { return }
        eventsFor = (anchor, Date())
        let from = anchor
        let to = anchor.adding(days: PlannerLayout.dayCount - 1) ?? anchor
        let ask = !askedCalendar
        askedCalendar = true
        Task { [weak self] in
            let fetched = await sync.calendarEvents(from: from, to: to, askAccess: ask)
            guard let self, anchor == from else { return }
            if fetched != events {
                events = fetched
                rebuild()
            }
        }
    }

    // MARK: - Navigation

    func shiftAnchor(_ days: Int) {
        anchor = PlannerRules.shiftedAnchor(anchor, by: days, today: SafireTasks.today())
        rebuild()
        if days == 0 { view.scrollDaysToTop() }
    }

    // MARK: - Selection

    /// A click selected a row (or cleared the selection).
    func userSelected(_ s: PlannerSelection?) {
        selection = s
        view.showSelection(selection, focus: false)
    }

    func moveSelection(_ delta: Int) {
        guard let s = PlannerKeyboard.move(selection, by: delta, in: snapshot) else { return }
        select(s)
    }

    func switchColumn(_ column: PlannerColumn) {
        guard let s = PlannerKeyboard.switchColumn(to: column, in: snapshot) else { return }
        select(s)
    }

    private func select(_ s: PlannerSelection?) {
        selection = s
        view.showSelection(s, focus: true)
    }

    /// The selected task, if it still exists.
    var selectedKey: PlannerKey? {
        selection.map(\.key).flatMap { find($0) != nil ? $0 : nil }
    }

    // MARK: - Commands (AppActions selectors on the lists)

    func toggleDoneSelected() {
        if let key = selectedKey { toggleDone(key) }
    }

    func openSelected() {
        if let key = selectedKey { openTask(key) }
    }

    func shiftSelected(later: Bool) {
        guard let key = selectedKey else { return }
        enqueue { [weak self] in
            guard let self, let item = find(key) else { return }
            guard let day = PlannerRules.shiftedDay(item.day, later: later, today: SafireTasks.today()) else { return }
            await plan(item, key: key, day: day, list: nil)
        }
    }

    func unplanSelected() {
        guard let key = selectedKey, find(key)?.day != nil else { return }
        setDay(key, nil)
    }

    // MARK: - Changing tasks

    func toggleDone(_ key: PlannerKey) {
        enqueue { [weak self] in
            guard let self, let item = find(key) else { return }
            await apply(TaskEditRequest.toggleDone(item, today: SafireTasks.today()), to: item.url)
        }
    }

    func setDay(_ key: PlannerKey, _ day: LocalDate?) {
        plan(key, day: day, list: nil)
    }

    /// Plan the task for `day` and, if given, into the Reminders list
    /// `list` (planner.rs:535-561).
    func plan(_ key: PlannerKey, day: LocalDate?, list: String?) {
        enqueue { [weak self] in
            guard let self, let item = find(key) else { return }
            await plan(item, key: key, day: day, list: list)
        }
    }

    /// Move a planned task's reminder to `list`, keeping its day.
    func moveToList(_ key: PlannerKey, _ list: String) {
        enqueue { [weak self] in
            guard let self, let item = find(key) else { return }
            await plan(item, key: key, day: item.day, list: list)
        }
    }

    private func plan(_ item: TaskItem, key: PlannerKey, day: LocalDate?, list: String?) async {
        let (request, blockID) = TaskEditRequest.plan(item, day: day, list: list, index: AppServices.shared.taskIndex)
        selection = PlannerSelection(column: PlannerRules.column(for: day), key: key)
        anchor = PlannerRules.anchor(anchor, showing: day, today: SafireTasks.today())
        if let request { await apply(request, to: item.url) }
        if let list, let blockID { AppServices.shared.sync?.setTaskList(blockID: blockID, list: list) }
        rebuild()
    }

    /// Change a task line (Rust `Workspace::edit_tasks`): save the open note
    /// first, edit the file off the main thread (compare and swap), let the
    /// open note take the change (undoable), re-read the note, poke the sync.
    private func apply(_ request: TaskEditRequest, to url: URL) async {
        guard let window else { return }
        let open = window.editor.url.map { Self.path($0) == Self.path(url) } ?? false
        if open { window.editor.saveNow() }
        let result = await Task.detached(priority: .userInitiated) { () -> Result<[Bool], any Error> in
            Result { try TaskFile.edit(url, [request]) }
        }.value
        if case .failure(let error) = result {
            FileHandle.standardError.write(Data("safire: couldn't change a task in \(url.path(percentEncoded: false)): \(error)\n".utf8))
        }
        if open { window.editor.syncWithDisk() }
        refreshFile(url)
        AppServices.shared.sync?.poke()
        rebuild()
    }

    private func enqueue(_ job: @escaping @MainActor () async -> Void) {
        jobs.append(job)
        guard !runningJobs else { return }
        runningJobs = true
        Task { [weak self] in
            while let self, !self.jobs.isEmpty {
                let next = self.jobs.removeFirst()
                await next()
            }
            self?.runningJobs = false
        }
    }

    /// Show the task in its note: the planner closes, the note opens (if it
    /// isn't open) and the caret goes to the task's line.
    func openTask(_ key: PlannerKey) {
        guard let window, let item = find(key) else { return }
        window.content.showPlanner(false)
        window.open(item.url)
        window.editor.revealLine(item.line)
    }

    // MARK: - Menus

    /// A task row's context menu (planner.rs:795-844).
    func contextMenu(_ menu: NSMenu, for key: PlannerKey) {
        guard let item = find(key) else { return }
        let today = SafireTasks.today()
        for c in PlannerMenu.quickChoices(today: today) {
            menu.addItem(ClosureMenuItem(c.title) { [weak self] in self?.setDay(key, c.day) })
        }
        menu.addItem(.separator())
        for c in PlannerMenu.nextDays(today: today) {
            menu.addItem(ClosureMenuItem(c.title) { [weak self] in self?.setDay(key, c.day) })
        }
        if item.day != nil {
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("Unplan") { [weak self] in self?.setDay(key, nil) })
        }
        let choices = lists.menu(for: item)
        if !choices.isEmpty {
            let sub = NSMenu(title: "List")
            for (list, checked) in choices {
                let i = ClosureMenuItem(list.title) { [weak self] in self?.moveToList(key, list.id) }
                i.state = checked ? .on : .off
                i.image = PlannerDot.image(list.color, diameter: 8)
                sub.addItem(i)
            }
            let listItem = NSMenuItem(title: "List", action: nil, keyEquivalent: "")
            listItem.submenu = sub
            menu.addItem(listItem)
        }
        menu.addItem(.separator())
        menu.addItem(ClosureMenuItem(item.isOpen ? "Mark as Done" : "Mark as Not Done") { [weak self] in self?.toggleDone(key) })
        menu.addItem(ClosureMenuItem("Show in Note") { [weak self] in self?.openTask(key) })
    }

    /// After a ⌥-drop on a day: which Reminders list the task goes to
    /// (planner.rs:353-481), a menu at the mouse. Choosing plans the day
    /// and the list; Esc or a click outside cancels.
    func showListPicker(_ key: PlannerKey, day: LocalDate, at point: NSPoint, in view: NSView) {
        let lists = self.lists
        guard !lists.isEmpty else { return setDay(key, day) }
        let menu = NSMenu(title: "List")
        menu.autoenablesItems = false
        menu.minimumWidth = 200
        menu.addItem(.sectionHeader(title: PlannerMenu.pickerHeader(day: day, today: SafireTasks.today())))
        var initial: NSMenuItem?
        for (i, list) in lists.lists.enumerated() {
            let item = ClosureMenuItem(list.title) { [weak self] in self?.plan(key, day: day, list: list.id) }
            item.image = PlannerDot.image(list.color, diameter: 8)
            if list.id == lists.defaultList { item.badge = NSMenuItemBadge(string: "Default") }
            menu.addItem(item)
            if i == lists.initialPickerIndex { initial = item }
        }
        _ = menu.popUp(positioning: initial, at: point, in: view)
        focusLists()
    }
}

/// A menu item that runs a closure.
@MainActor
final class ClosureMenuItem: NSMenuItem {
    private let run: @MainActor () -> Void

    init(_ title: String, _ run: @escaping @MainActor () -> Void) {
        self.run = run
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { run() }
}
