import Foundation
import Testing
@testable import SunderstoneCore

private func folder(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "sunderstone-folders-\(name)-\(getpid())", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: dir)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.resolvingSymlinksInPath()
}

@Test func vaultsAreTheFoldersInTheAppsFolder() throws {
    let dir = try folder("list")
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(try VaultFolders.create(" Work ", in: dir) == "Work")
    #expect(try VaultFolders.create("Notes", in: dir) == "Notes")
    try FileManager.default.createDirectory(at: dir.appending(path: ".Trash"), withIntermediateDirectories: true)
    try Data("x".utf8).write(to: dir.appending(path: "loose.md"))
    #expect(VaultFolders.vaults(in: dir) == ["Notes", "Work"])
}

@Test func aNewVaultNeedsAFreeProperName() throws {
    let dir = try folder("names")
    defer { try? FileManager.default.removeItem(at: dir) }
    _ = try VaultFolders.create("Notes", in: dir)
    // A folder only in iCloud so far still takes its name.
    try Data().write(to: dir.appending(path: ".Garden.icloud"))
    #expect(throws: VaultFolderError.exists("notes")) { try VaultFolders.create("notes", in: dir) }
    #expect(throws: VaultFolderError.exists("Garden")) { try VaultFolders.create("Garden", in: dir) }
    #expect(throws: VaultFolderError.emptyName) { try VaultFolders.create("  ", in: dir) }
    #expect(throws: VaultFolderError.invalidName(".hidden")) { try VaultFolders.create(".hidden", in: dir) }
    #expect(throws: VaultFolderError.invalidName("a/b")) { try VaultFolders.create("a/b", in: dir) }
}

@Test func aVaultsPlaceReadsAsInFiles() {
    let local = "/private/var/mobile/Containers/Data/Application/ABC/Documents"
    func place(_ path: String, _ device: String = "iPhone") -> String {
        VaultFolders.place(of: path, local: local, device: device)
    }
    let cloud = "/private/var/mobile/Library/Mobile Documents"
    #expect(place("\(cloud)/iCloud~com~example~writer/Documents/Vault") == "iCloud Drive ▸ Writer")
    #expect(place("\(cloud)/iCloud~com~sunderstone~Sunderstone/Documents/Notes") == "iCloud Drive ▸ Sunderstone")
    #expect(place("\(cloud)/com~apple~CloudDocs/Vault") == "iCloud Drive")
    #expect(place("\(cloud)/com~apple~CloudDocs/Notes/Vault") == "iCloud Drive ▸ Notes")
    #expect(place("\(local)/Sample") == "On My iPhone ▸ Sunderstone")
    #expect(place("\(local)/Folder/Vault", "iPad") == "On My iPad ▸ Sunderstone ▸ Folder")
    #expect(place("/private/var/mobile/Containers/Shared/AppGroup/XYZ/File Provider Storage/Vault") == "Files")
    // Another app's folder On My iPhone, or this app's before an install
    // moved it.
    #expect(place("/private/var/mobile/Containers/Data/Application/OTHER/Documents/Vault") == "On My iPhone")
    #expect(place("/private/var/mobile/Containers/Data/Application/OTHER/Documents/Folder/Vault") == "On My iPhone")
}

@Test func aVaultRememberedInsideTheAppsFolderIsFoundByName() {
    let documents = "/private/var/mobile/Containers/Data/Application/ABC-123/Documents"
    #expect(VaultFolders.localName(ofPath: "\(documents)/Sample") == "Sample")
    #expect(VaultFolders.localName(ofPath: "\(documents)/Work/Notes/") == "Work/Notes")
    #expect(VaultFolders.localName(ofPath: documents) == nil)
    #expect(VaultFolders.localName(ofPath: "/Users/me/Notes") == nil)
    #expect(VaultFolders.localName(ofPath: "/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/Notes") == nil)
}

@Test func aFolderThatKeepsNotesPassesTheCheck() throws {
    let dir = try folder("check")
    defer { try? FileManager.default.removeItem(at: dir) }
    #expect(FolderCheck.run(dir) == nil)
    // Nothing is left behind.
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).isEmpty)
}

@Test func aFolderThatCantKeepNotesFailsTheCheck() throws {
    let dir = try folder("readonly")
    defer {
        try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: dir.path)
        try? FileManager.default.removeItem(at: dir)
    }
    try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: dir.path)
    guard case .readOnly = FolderCheck.run(dir) else { Issue.record("a read-only folder passed"); return }
    let gone = FolderCheck.run(dir.appending(path: "gone", directoryHint: .isDirectory))
    guard case .unreadable = gone else { Issue.record("a missing folder passed"); return }
    #expect(gone?.blocks == true)
    #expect(FolderCheck.Problem.readOnly("").blocks == false)
}

@Test func placeholdersStandForTheirFiles() throws {
    #expect(CloudFiles.placeholderTarget(".Note.md.icloud") == "Note.md")
    #expect(CloudFiles.placeholderTarget(".main.js.icloud") == "main.js")
    #expect(CloudFiles.placeholderTarget("Note.md") == nil)
    #expect(CloudFiles.placeholderTarget("..icloud") == nil)
    #expect(CloudFiles.placeholderTarget("Note.icloud") == nil)
    // A folder on this device only has nothing to download.
    let dir = try folder("local")
    defer { try? FileManager.default.removeItem(at: dir) }
    try Data("x".utf8).write(to: dir.appending(path: "n.md"))
    #expect(CloudFiles.downloadMissing(in: dir) == 0)
}

@Test func recentVaultsAreNewestFirstAndOnce() throws {
    var recents = RecentVaults()
    func vault(_ n: Int) -> RecentVault { RecentVault(location: .path("/v/\(n)"), name: "V\(n)", path: "/v/\(n)") }
    for n in 0..<10 { recents.opened(vault(n)) }
    #expect(recents.vaults.map(\.name) == (2..<10).reversed().map { "V\($0)" })
    recents.opened(vault(5))
    #expect(recents.vaults.first?.name == "V5")
    #expect(recents.vaults.count(where: { $0.name == "V5" }) == 1)
    // The same folder by another bookmark, or by name after a reinstall
    // moved it: one vault.
    recents.opened(RecentVault(location: .bookmark(Data([1])), name: "V7", path: "/v/7"))
    recents.opened(RecentVault(location: .local("Sample"), name: "Sample", path: "/old/Sample"))
    recents.opened(RecentVault(location: .local("Sample"), name: "Sample", path: "/new/Sample"))
    #expect(recents.vaults.count(where: { $0.path.hasSuffix("/7") }) == 1)
    #expect(recents.vaults.count(where: { $0.name == "Sample" }) == 1)
    #expect(recents.vaults.count == RecentVaults.limit)
    recents.remove("/new/Sample")
    #expect(!recents.vaults.contains { $0.name == "Sample" })
    #expect(recents.vaults.count == RecentVaults.limit - 1)
    #expect(try JSONDecoder().decode(RecentVaults.self, from: JSONEncoder().encode(recents)) == recents)
}
