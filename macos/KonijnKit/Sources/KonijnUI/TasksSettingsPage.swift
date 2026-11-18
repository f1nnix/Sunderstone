#if os(macOS)
// Settings ▸ Tasks: Reminders sync and the planner (docs/spec-app.md §4.4).

import AppKit
import SwiftUI
import KonijnCore
import KonijnSync

@MainActor @Observable
final class SyncStatus {
    var state = AppServices.shared.syncState

    init() {
        AppServices.shared.onSyncState.append { [weak self] s in self?.state = s }
    }
}

struct TasksPage: View {
    @Bindable var store: SettingsStore
    @State var status = SyncStatus()

    var body: some View {
        Form {
            Section {
                Toggle(isOn: store.binding(\.remindersSync)) {
                    Text("Sync with Reminders")
                    Text("Tasks with a day (⏳ scheduled or 📅 due) appear in Reminders, and changes go both ways. A task deleted in Reminders is marked cancelled in its note.")
                }
                if store.settings.remindersSync {
                    if !status.state.writableLists.isEmpty {
                        Picker(selection: Binding(
                            get: { status.state.defaultList ?? "" },
                            set: { AppServices.shared.sync.setDefaultList($0) })) {
                            ForEach(status.state.writableLists) { l in
                                Text(label(l)).tag(l.id)
                            }
                        } label: {
                            Text("List")
                            Text("Where new reminders go. The ones already in the previous list move here too.")
                        }
                    }
                    statusRow
                }
            } header: {
                Text("Reminders")
            }
            Section {
                Toggle(isOn: store.binding(\.plannerCalendar)) {
                    Text("Calendar events")
                    Text("Show each day’s events from Calendar in the planner (View ▸ Planner, ⌘T).")
                }
                Toggle(isOn: store.binding(\.plannerReminders)) {
                    Text("Other reminders")
                    Text("Also show reminders that weren’t made from notes, at the top of each day, so the planner shows the whole day. You can check them off and move them to another day.")
                }
                Toggle(isOn: store.binding(\.plannerShowDone)) {
                    Text("Completed tasks")
                    Text("Keep tasks and reminders that are done in their day, below the open ones. When off, a task you check off fades out a moment later.")
                }
            } header: {
                Text("Planner")
            }
        }
        .formStyle(.grouped)
    }

    /// A list's title, with its account when two lists share it.
    func label(_ l: ReminderList) -> String {
        let shared = status.state.writableLists.filter { $0.title == l.title }.count > 1
        return shared ? "\(l.title) (\(l.source))" : l.title
    }

    /// Where the sync stands, and what to do when it can't run.
    @ViewBuilder var statusRow: some View {
        let s = status.state
        switch s.access {
        case nil:
            LabeledContent("Status", value: "Starting…")
        case .notDetermined?:
            LabeledContent {
                Button("Allow Access…") { AppServices.shared.sync.requestAccess() }
            } label: {
                Text("Status")
                Text("Konijn needs access to Reminders.")
            }
        case .full?:
            if s.syncing && s.lastSync == nil {
                LabeledContent("Status", value: "Syncing…")
            } else {
                LabeledContent {
                    Text(summary(s))
                } label: {
                    Text("Status")
                    if let e = s.error { Text("Last problem: \(e)").foregroundStyle(.red) }
                }
            }
        default:
            LabeledContent {
                Button("Open Privacy Settings…") { NSWorkspace.shared.open(KonijnTasks.remindersPrivacySettingsURL) }
            } label: {
                Text("Status")
                Text("Access to Reminders is off in System Settings ▸ Privacy & Security.")
            }
        }
    }

    func summary(_ s: SyncState) -> String {
        let count = s.linked == 1 ? "1 task" : "\(s.linked) tasks"
        let list = s.list ?? SyncEngine.listTitle
        let when = s.lastSync.map { " · synced at \($0.formatted(date: .omitted, time: .shortened))" } ?? ""
        return "\(count) in the “\(list)” list\(when)"
    }
}
#endif
