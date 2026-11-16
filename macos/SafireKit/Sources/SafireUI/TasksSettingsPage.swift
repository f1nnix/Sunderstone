// Settings ▸ Tasks: Reminders sync and the planner (docs/spec-app.md §4.4).

import AppKit
import SwiftUI
import SafireCore
import SafireSync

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
            Section("Reminders") {
                Toggle("Sync with Reminders", isOn: store.binding(\.remindersSync))
                Text("Tasks with a day (⏳ scheduled or 📅 due) appear in Reminders, and changes go both ways. A task deleted in Reminders is marked cancelled in its note.")
                    .font(.caption).foregroundStyle(.secondary)
                if store.settings.remindersSync, !status.state.writableLists.isEmpty {
                    Picker("List", selection: Binding(
                        get: { status.state.defaultList ?? "" },
                        set: { AppServices.shared.sync.setDefaultList($0) })) {
                        ForEach(status.state.writableLists) { l in
                            Text(label(l)).tag(l.id)
                        }
                    }
                    Text("Where new reminders go. The ones already in the previous list move here too.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                statusRow
            }
            Section("Planner") {
                Toggle("Calendar events", isOn: store.binding(\.plannerCalendar))
                Text("Show each day's events from Calendar in the planner (View ▸ Planner, ⌘T).")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// A list's title, with its account when two lists share it.
    func label(_ l: ReminderList) -> String {
        let shared = status.state.writableLists.filter { $0.title == l.title }.count > 1
        return shared ? "\(l.title) (\(l.source))" : l.title
    }

    @ViewBuilder var statusRow: some View {
        let s = status.state
        HStack {
            if !store.settings.remindersSync {
                Text("Off")
            } else {
                switch s.access {
                case nil:
                    Text("Starting…")
                case .notDetermined?:
                    Text("Safire needs access to Reminders.")
                    Spacer()
                    Button("Allow Access…") { AppServices.shared.sync.requestAccess() }
                case .full?:
                    if s.syncing && s.lastSync == nil {
                        Text("Syncing…")
                    } else {
                        VStack(alignment: .leading) {
                            Text(summary(s))
                            if let e = s.error { Text("Last problem: \(e)").foregroundStyle(.red) }
                        }
                    }
                default:
                    Text("Access to Reminders is off in System Settings ▸ Privacy & Security.")
                    Spacer()
                    Button("Open Privacy Settings…") { NSWorkspace.shared.open(SafireTasks.remindersPrivacySettingsURL) }
                }
            }
        }
        .font(.callout)
        .foregroundStyle(.secondary)
    }

    func summary(_ s: SyncState) -> String {
        let count = s.linked == 1 ? "1 task" : "\(s.linked) tasks"
        let list = s.list ?? SyncEngine.listTitle
        let when = s.lastSync.map { d -> String in
            let f = DateFormatter()
            f.dateFormat = "HH:mm"
            return " · synced at \(f.string(from: d))"
        } ?? ""
        return "\(count) in the “\(list)” list\(when)"
    }
}
