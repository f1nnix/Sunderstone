#if os(iOS)
// Choosing a vault: one opened before, one in iCloud Drive ▸ Konijn (made on
// another device, say), a new one there or On My iPhone, a folder from Files
// (an Obsidian vault in iCloud Drive, a provider such as OpenCloud: checked
// before it opens), or the sample.

import SwiftUI
import UIKit
import KonijnCore

struct VaultPicker: View {
    let model: MobileVault
    @State private var picking = false
    @State private var creating = false
    @State private var width: CGFloat = 0

    var body: some View {
        NavigationStack {
            List {
                Section {
                    VStack(spacing: 6) {
                        Text("Konijn").font(.largeTitle.weight(.semibold)).fontDesign(.serif)
                        Text("Markdown notes in a folder of your own.").foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.top, 32)
                    .listRowBackground(Color.clear)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(.isHeader)
                }
                if !model.recents.vaults.isEmpty {
                    Section("Recent") {
                        ForEach(model.recents.vaults) { recent in
                            Button {
                                Task { await model.open(recent) }
                            } label: {
                                VaultRow(name: recent.name, place: VaultFolders.place(of: recent), icon: VaultFolders.icon(of: recent))
                            }
                            .swipeActions {
                                Button("Remove", systemImage: "minus.circle", role: .destructive) { model.forget(recent) }
                            }
                            .contextMenu {
                                Button("Remove from Recent", systemImage: "minus.circle", role: .destructive) { model.forget(recent) }
                            }
                        }
                    }
                }
                let inICloud = (model.iCloud?.vaults ?? []).filter { name in
                    !model.recents.vaults.contains { $0.location == .iCloud(name) }
                }
                if !inICloud.isEmpty {
                    Section("In iCloud Drive") {
                        ForEach(inICloud, id: \.self) { name in
                            Button {
                                Task { await model.open(.iCloud(name)) }
                            } label: {
                                VaultRow(name: name, place: "iCloud Drive ▸ Konijn", icon: "icloud")
                            }
                        }
                    }
                }
                Section {
                    Button("New Vault…", systemImage: "plus") { creating = true }
                    Button("Open a Folder…", systemImage: "folder") { picking = true }
                    Button("Try the Sample Vault", systemImage: "sparkles") { Task { await model.openSample() } }
                } footer: {
                    Text("A vault is a folder of Markdown notes: a new one, or one you have, such as an Obsidian vault.")
                }
                if let error = model.error {
                    Section {
                        Text(error).foregroundStyle(.red)
                    }
                }
            }
            // No wider than 640 on an iPad, the background full width (and
            // the system's own margins where it's narrower).
            .contentMargins(.horizontal, width > 700 ? (width - 640) / 2 : nil, for: .scrollContent)
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
            .disabled(model.opening || model.checking != nil)
            .overlay {
                if let name = model.checking {
                    ProgressView("Checking “\(name)”…")
                        .padding()
                        .background(.regularMaterial, in: .rect(cornerRadius: 16))
                }
            }
            .refreshable { await model.lookInICloud() }
            .toolbar {
                // Open Another Vault… with a vault open: back to it.
                if model.folder != nil, !model.opening {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel", systemImage: "xmark") { model.stopChoosing() }
                    }
                }
            }
            .task { await model.lookInICloud() }
            .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
                if case let .success(url) = result { Task { await model.pick(url) } }
            }
            .sheet(isPresented: $creating) { NewVaultSheet(model: model) }
            .alert(model.checked.map(Self.title) ?? "", isPresented: Binding { model.checked != nil } set: { if !$0 { model.checked = nil } },
                   presenting: model.checked) { checked in
                if checked.problem.blocks {
                    Button("OK", role: .cancel) {}
                } else {
                    // (The alert clears `checked` as it goes: the URL is taken here.)
                    let url = checked.url
                    Button("Open Anyway") { Task { await model.open(folder: url) } }
                    Button("Cancel", role: .cancel) {}
                }
            } message: { checked in
                Text(Self.message(checked))
            }
        }
    }

    static func title(_ checked: MobileVault.Checked) -> String {
        switch checked.problem {
        case .unreadable: "Konijn Can’t Read “\(checked.name)”"
        case .readOnly: "Notes Can’t Be Saved in “\(checked.name)”"
        case .unfaithful: "“\(checked.name)” Changed a Test Note"
        case .undeletable: "Files Can’t Be Removed from “\(checked.name)”"
        case .slow: "“\(checked.name)” Is Slow"
        }
    }

    static func message(_ checked: MobileVault.Checked) -> String {
        switch checked.problem {
        case .unreadable(let why):
            "\(why) Choose another folder."
        // (The system's own reason names the check's temporary file: left out.)
        case .readOnly:
            "Its provider doesn’t let Konijn save there. You can open it anyway, but changes to notes won’t be kept."
        case .unfaithful:
            "A note saved there came back different. Its provider may not keep notes intact."
        case .undeletable:
            "Its provider doesn’t let Konijn remove a file, so notes can’t go to the Trash there. A small hidden file, .konijn-check, stayed behind."
        case .slow(let seconds):
            "Saving a note there took \(Int(seconds.rounded())) seconds. Its provider may be slow to keep up."
        }
    }
}

/// A vault in the picker: its name, and where it is.
struct VaultRow: View {
    let name: String
    let place: String
    let icon: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 2) {
                // (Colors, not the hierarchical styles: those follow the
                // button's tint.)
                Text(name).foregroundStyle(Color.primary)
                Text(place).font(.footnote).foregroundStyle(Color.secondary)
            }
        } icon: {
            Image(systemName: icon)
        }
    }
}

/// New Vault…: a name, and iCloud Drive ▸ Konijn or On My iPhone ▸ Konijn.
struct NewVaultSheet: View {
    let model: MobileVault
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var inICloud = true
    @State private var problem: String?
    @State private var making = false
    @FocusState private var focused: Bool

    var iCloudAvailable: Bool { model.iCloud?.available == true }
    var device: String { VaultFolders.device }
    var blank: Bool { name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .focused($focused)
                        .submitLabel(.done)
                        .onSubmit(create)
                } footer: {
                    if let problem { Text(problem).foregroundStyle(.red) }
                }
                Section {
                    if iCloudAvailable {
                        Picker("Location", selection: $inICloud) {
                            Label("iCloud Drive", systemImage: "icloud").tag(true)
                            Label("On My \(device)", systemImage: device.lowercased()).tag(false)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } else {
                        Label("On My \(device)", systemImage: device.lowercased())
                    }
                } header: {
                    Text("Location")
                } footer: {
                    Text(footer)
                }
            }
            .navigationTitle("New Vault")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel", systemImage: "xmark") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create", systemImage: "checkmark", action: create)
                        .buttonStyle(.glassProminent)
                        .disabled(blank || making)
                }
            }
        }
        .onAppear {
            inICloud = iCloudAvailable
            focused = true
        }
        .onChange(of: name) { problem = nil }
    }

    var footer: String {
        if !iCloudAvailable {
            "In On My \(device) ▸ Konijn, on this \(device) only. With iCloud Drive turned on in Settings, a vault can be in iCloud too."
        } else if inICloud {
            "In iCloud Drive ▸ Konijn: on your other devices too, and on a Mac in Finder."
        } else {
            "In On My \(device) ▸ Konijn, on this \(device) only."
        }
    }

    func create() {
        guard !making, !blank else { return }
        making = true
        Task {
            let why = await model.create(name, inICloud: iCloudAvailable && inICloud)
            making = false
            if let why { problem = why } else { dismiss() }
        }
    }
}

@MainActor
extension VaultFolders {
    /// "iPhone" or "iPad".
    static var device: String { UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone" }

    /// Where the folder at `url` is, as Files names it on this device.
    static func place(of url: URL) -> String {
        place(of: url.resolvingSymlinksInPath().path(percentEncoded: false),
              local: local.resolvingSymlinksInPath().path(percentEncoded: false), device: device)
    }

    /// Where a recent vault is (the app's own by name: their folders move
    /// between installs).
    static func place(of recent: RecentVault) -> String {
        switch recent.location {
        case .local: "On My \(device) ▸ Konijn"
        case .iCloud: "iCloud Drive ▸ Konijn"
        case .path, .bookmark: place(of: URL(filePath: recent.path, directoryHint: .isDirectory))
        }
    }

    static func icon(of recent: RecentVault) -> String {
        switch recent.location {
        case .local: device.lowercased()
        case .iCloud: "icloud"
        case .path, .bookmark: recent.path.contains("/Mobile Documents/") ? "icloud" : "folder"
        }
    }
}
#endif
