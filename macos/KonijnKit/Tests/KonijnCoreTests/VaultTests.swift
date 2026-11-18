import Foundation
import Testing
@testable import KonijnCore

private func makeVault(_ name: String, _ files: [String: String]) -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "konijn-vault-\(name)-\(getpid())", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: dir)
    for (path, text) in files {
        let url = dir.appending(path: path)
        try! FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data(text.utf8).write(to: url)
    }
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Test func fuzzy() {
    #expect(fuzzyScore("wel", "Welcome")! > (fuzzyScore("wel", "Jewel") ?? -100))
    #expect(fuzzyScore("xyz", "Welcome") == nil)
    #expect(fuzzyScore("kr", "Konijn Roadmap") != nil)
    #expect(fuzzyScore("", "x") == 0)
}

@Test func scanBuildsTreeAndIndex() throws {
    let root = makeVault("scan", [
        "b.md": "", "A.md": "", "Folder/c.md": "", "Folder/img.png": "",
        ".hidden/x.md": "", "node_modules/y.md": "", "notes.txt": "",
    ])
    defer { try? FileManager.default.removeItem(at: root) }
    let (vault, index) = try Vault.open(root)
    #expect(vault.tree.map(\.name) == ["Folder", "A", "b"])
    #expect(vault.tree[0].children.map(\.name) == ["c"])
    #expect(index.notes.map(\.rel) == ["A", "b", "Folder/c"])
    #expect(index.resolveFile("img.png")?.lastPathComponent == "img.png")
    #expect(index.resolveNote("C")?.lastPathComponent == "c.md")
    #expect(index.resolveNote("folder/c.md")?.lastPathComponent == "c.md")
    #expect(index.resolveNote("missing") == nil)
    #expect(vault.firstNote?.lastPathComponent == "A.md")
}

@Test func duplicateNamesLinkByPath() throws {
    let root = makeVault("dupes", ["Note.md": "", "Sub/Note.md": ""])
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, index) = try Vault.open(root)
    #expect(index.resolveNote("Note")?.path(percentEncoded: false).hasSuffix("/Note.md") == true)
    #expect(index.resolveNote("Note")?.path(percentEncoded: false).contains("Sub") == false)
    #expect(Set(index.notes.map(index.linkName)) == ["Note", "Sub/Note"])
}

@Test func renameAndLinks() throws {
    let root = makeVault("rename", ["Old.md": "x", "Other.md": "See [[Old]] and [[old#Head|alias]] and ![[Old]] but not [[Older]].\n"])
    defer { try? FileManager.default.removeItem(at: root) }
    let (vault, index) = try Vault.open(root)
    let renamed = try vault.rename(root.appending(path: "Old.md"), to: "New: name")
    #expect(renamed.lastPathComponent == "New- name.md")
    let changed = vault.updateLinks(index, from: "Old", to: "New- name")
    #expect(changed.map(\.lastPathComponent) == ["Other.md"])
    let text = try String(contentsOf: root.appending(path: "Other.md"), encoding: .utf8)
    #expect(text == "See [[New- name]] and [[New- name#Head|alias]] and ![[New- name]] but not [[Older]].\n")
    #expect(throws: Vault.RenameError.exists) { try vault.rename(renamed, to: "Other") }
    #expect(throws: Vault.RenameError.emptyName) { try vault.rename(renamed, to: "  ") }
    // Case-only renames are allowed on case-insensitive volumes.
    let cased = try vault.rename(root.appending(path: "Other.md"), to: "other")
    #expect(cased.lastPathComponent == "other.md")
}

@Test func createUniqueNotes() throws {
    let root = makeVault("create", ["Untitled.md": ""])
    defer { try? FileManager.default.removeItem(at: root) }
    let (vault, _) = try Vault.open(root)
    #expect(try vault.createNote(in: root, base: "Untitled").lastPathComponent == "Untitled 1.md")
    #expect(try vault.createFolder(in: root).lastPathComponent == "Untitled folder")
}

@Test func attachmentsGoNextToTheNoteByDefault() throws {
    let root = makeVault("attach", ["Projects/a.md": "", "Elsewhere/photo.jpg": "x"])
    defer { try? FileManager.default.removeItem(at: root) }
    let (_, index) = try Vault.open(root)
    let note = root.appending(path: "Projects/a.md")
    #expect(index.attachmentLocation == "note")
    let name = try #require(index.saveAttachment(Data([1, 2, 3]), ext: "png", for: note))
    #expect(name.hasPrefix("Pasted image ") && name.hasSuffix(".png"))
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "Projects/\(name)").path))
    // A file from outside is copied next to the note under its own name…
    let outside = FileManager.default.temporaryDirectory.appending(path: "konijn-outside-\(getpid()).pdf")
    try Data([9]).write(to: outside)
    defer { try? FileManager.default.removeItem(at: outside) }
    #expect(index.importFile(outside, for: note) == outside.lastPathComponent)
    // …and again with a random suffix, the name being taken.
    let again = try #require(index.importFile(outside, for: note))
    #expect(again.wholeMatch(of: /konijn-outside-\d+-[a-z0-9]{6}\.pdf/) != nil, "\(again)")
    // A name used anywhere in the vault gets a suffix too, so a link finds one file.
    let photo = FileManager.default.temporaryDirectory.appending(path: "photo.jpg")
    try Data([7]).write(to: photo)
    defer { try? FileManager.default.removeItem(at: photo) }
    let copied = try #require(index.importFile(photo, for: note))
    #expect(copied.wholeMatch(of: /photo-[a-z0-9]{6}\.jpg/) != nil, "\(copied)")
    // A file already in the vault is linked where it is.
    let inside = root.appending(path: "Elsewhere/photo.jpg")
    #expect(index.importFile(inside, for: note) == "photo.jpg")
}

@Test func attachmentsCanGoToAFolderOrASubfolder() throws {
    let root = makeVault("attach-folders", ["Projects/a.md": ""])
    defer { try? FileManager.default.removeItem(at: root) }
    var (_, index) = try Vault.open(root)
    let note = root.appending(path: "Projects/a.md")
    index.attachmentLocation = "folder"
    index.attachmentsFolder = "Files/"
    let inFolder = try #require(index.saveAttachment(Data([1]), ext: "png", for: note))
    #expect(FileManager.default.fileExists(atPath: root.appending(path: "Files/\(inFolder)").path))
    index.attachmentLocation = "subfolder"
    index.attachmentsFolder = "attachments"
    #expect(index.attachmentsURL(for: note).path == root.appending(path: "Projects/attachments").path)
    // Without a note: the vault's root.
    index.attachmentLocation = "note"
    #expect(index.attachmentsURL(for: nil).path == root.path)
}

@Test func aVaultFromBeforeTheRenameKeepsItsFolder() throws {
    let fresh = makeVault("config-fresh", ["a.md": ""])
    #expect(Vault.configFolder(fresh).lastPathComponent == ".konijn")
    let old = makeVault("config-old", ["a.md": "", ".safire/plugins.json": "{}"])
    #expect(Vault.configFolder(old).lastPathComponent == ".safire")
    let larch = makeVault("config-larch", [".safire/plugins.json": "{}", ".larch/plugins.json": "{}"])
    #expect(Vault.configFolder(larch).lastPathComponent == ".larch")
    let both = makeVault("config-both", [".safire/plugins.json": "{}", ".larch/plugins.json": "{}", ".konijn/plugins.json": "{}"])
    #expect(Vault.configFolder(both).lastPathComponent == ".konijn")
    for v in [fresh, old, larch, both] { try? FileManager.default.removeItem(at: v) }
}

@Test func theVaultsOwnTrashTakesWhatTheSystemCant() throws {
    let root = makeVault("vaulttrash", ["Note.md": "x", "Folder/Inner.md": "y"])
    defer { try? FileManager.default.removeItem(at: root) }
    let (vault, _) = try Vault.open(root)
    let first = try vault.moveToVaultTrash(root.appending(path: "Note.md"))
    #expect(first.path(percentEncoded: false).hasSuffix("/.trash/Note.md"))
    // A second note of the same name is numbered, and folders go whole.
    try Data("z".utf8).write(to: root.appending(path: "Note.md"))
    let second = try vault.moveToVaultTrash(root.appending(path: "Note.md"))
    #expect(second.lastPathComponent != "Note.md" && second.pathExtension == "md")
    let folder = try vault.moveToVaultTrash(root.appending(path: "Folder", directoryHint: .isDirectory))
    #expect(FileManager.default.fileExists(atPath: folder.appending(path: "Inner.md").path(percentEncoded: false)))
    // `.trash` is hidden: the vault doesn't list it.
    let (tree, index) = try Vault.scan(root)
    #expect(tree.isEmpty && index.notes.isEmpty)
}

@Test func noteHistoryGoesBackAndForward() {
    let a = URL(filePath: "/v/a.md"), b = URL(filePath: "/v/b.md"), c = URL(filePath: "/v/F/c.md")
    var h = NoteHistory()
    h.record(a); h.record(b); h.record(c)
    #expect(h.step(-1, exists: { _ in true }) == b)
    #expect(h.canStep(1, exists: { _ in true }))
    // Opening another note drops what was ahead.
    h.record(a)
    #expect(h.urls == [a, b, a])
    #expect(!h.canStep(1, exists: { _ in true }))
    // Gone notes are skipped; a moved folder takes its notes along.
    #expect(h.step(-1, exists: { $0 != b }) == a && h.index == 0)
    h.record(c)
    h.remap(from: URL(filePath: "/v/F"), to: URL(filePath: "/v/G"))
    #expect(h.current == URL(filePath: "/v/G/c.md"))
    h.remove(URL(filePath: "/v/G"))
    #expect(h.current == a)
}

@Test func paletteRankingPutsRecentAndBetterMatchesFirst() {
    let items = AppCommands.all
    let none = rankCommands(items, query: "", recent: ["go.back"], id: \.id, name: \.name, title: \.title)
    #expect(none.first?.id == "go.back")
    let q = rankCommands(items, query: "new f", recent: [], id: \.id, name: \.name, title: \.title)
    #expect(q.first?.id == "file.new-folder")
}
