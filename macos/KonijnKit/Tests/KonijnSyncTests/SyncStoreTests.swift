import Foundation
import KonijnCore
import Testing

@testable import KonijnSync

// Ported from src/tasks/store.rs tests.

@Test func roundTripsAndFollowsAMovedVault() throws {
    let base = tempDir("store")
    defer { try? FileManager.default.removeItem(at: base) }
    let dir = base.appending(path: "db")
    let vault = base.appending(path: "Vault")
    try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
    var store = SyncStore.load(in: dir, vault: vault)
    #expect(store.links.isEmpty)
    store.list = "L"
    store.links["a1"] = SyncLink(
        reminder: "R", list: "L", path: "Note.md", title: "T", day: d("2026-11-14"), done: false, priority: 0)
    try store.save()
    let again = SyncStore.load(in: dir, vault: vault)
    #expect(again.links == store.links)
    // Rename the vault folder: the links come along.
    let moved = base.appending(path: "Renamed")
    try FileManager.default.moveItem(at: vault, to: moved)
    let after = SyncStore.load(in: dir, vault: moved)
    #expect(after.links == store.links)
    #expect(after.list == "L")
    try after.save()
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false)).count == 1)
}

// Branches without a Rust test.

@Test func aVaultThatStillExistsIsNotAdopted() throws {
    let base = tempDir("store-twin")
    defer { try? FileManager.default.removeItem(at: base) }
    let dir = base.appending(path: "db")
    let vault = base.appending(path: "Vault")
    try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
    var store = SyncStore.load(in: dir, vault: vault)
    store.links["a1"] = SyncLink(reminder: "R", list: "L", path: "N.md", title: "T")
    try store.save()
    // A second path to the same folder (a symlink resolves to the same file).
    let link = base.appending(path: "Alias")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: vault)
    #expect(SyncStore.load(in: dir, vault: link).links == store.links)
    // A store with this folder's identity is only taken over when its own
    // vault path is gone.
    let other = base.appending(path: "Other")
    try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
    store.vaultID = try Stamp.of(other).id
    try store.save()
    #expect(SyncStore.load(in: dir, vault: other).links.isEmpty)
    try FileManager.default.removeItem(at: link)
    try FileManager.default.removeItem(at: vault)
    let adopted = SyncStore.load(in: dir, vault: other)
    #expect(adopted.links == store.links)
    try adopted.save()
    // The old file goes once the store is saved under the new name.
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path(percentEncoded: false)) == [adopted.file!.lastPathComponent])
}

@Test func theFileNameIsTheRustOne() {
    #expect(SyncStore.fnv1a([UInt8]()) == 0xcbf2_9ce4_8422_2325)
    #expect(SyncStore.fnv1a(Array("a".utf8)) == 0xaf63_dc4c_8601_ec8c)
    #expect(SyncStore.fnv1a(Array("foobar".utf8)) == 0x8594_4171_f739_67e8)
    #expect(SyncStore.fileName(forVaultPath: "") == "cbf29ce484222325.json")
    let name = SyncStore.fileName(forVaultPath: "/Users/me/Notes")
    #expect(name.count == 21 && name.hasSuffix(".json"))
    // Leading zeros are kept (`{:016x}`).
    var zeroLed = ""
    for i in 0..<5000 where SyncStore.fnv1a(Array("v\(i)".utf8)) < 1 << 60 {
        zeroLed = "v\(i)"
        break
    }
    #expect(SyncStore.fileName(forVaultPath: zeroLed).hasPrefix("0"))
}

@Test func readsWhatTheRustAppWrites() throws {
    let json = """
        {
          "version": 1,
          "vault": "/Users/me/Notes",
          "vault_id": [16777234, 4242],
          "list": "LIST-1",
          "links": {
            "k3x9qa": {
              "reminder": "R-1",
              "external": null,
              "list": "LIST-1",
              "path": "Sub/Note.md",
              "title": "Buy milk",
              "day": "2026-11-14",
              "done": false,
              "priority": 1,
              "md_missing_since": null,
              "rem_missing_since": 1700000000
            },
            "old001": {
              "reminder": "R-2",
              "list": "LIST-1",
              "path": "Old.md",
              "title": "From an older build",
              "day": null,
              "done": true,
              "priority": 0
            }
          },
          "list_choices": { "k3x9qa": "LIST-2" }
        }
        """
    let store = try JSONDecoder().decode(SyncStore.self, from: Data(json.utf8))
    #expect(store.vault == "/Users/me/Notes")
    #expect(store.vaultID == FileID(dev: 16_777_234, ino: 4242))
    #expect(store.list == "LIST-1")
    #expect(
        store.links["k3x9qa"]
            == SyncLink(
                reminder: "R-1", list: "LIST-1", path: "Sub/Note.md", title: "Buy milk", day: d("2026-11-14"),
                done: false, priority: 1, remMissingSince: 1_700_000_000))
    #expect(store.links["old001"]?.external == nil && store.links["old001"]?.done == true)
    #expect(store.listChoices == ["k3x9qa": "LIST-2"])
    // A file without `list_choices` and `vault_id` (older builds) reads too.
    let old = try JSONDecoder().decode(
        SyncStore.self, from: Data(#"{"version":1,"vault":"/v","list":null,"links":{}}"#.utf8))
    #expect(old.vaultID == nil && old.listChoices.isEmpty && old.list == nil)
}

@Test func writesEveryKeyTheRustAppReads() throws {
    let base = tempDir("store-keys")
    defer { try? FileManager.default.removeItem(at: base) }
    var store = SyncStore.load(in: base.appending(path: "db"), vault: base)
    store.links["a1"] = SyncLink(reminder: "R", list: "L", path: "Sub/N.md", title: "T", day: d("2026-01-02"))
    try store.save()
    let file = try #require(store.file)
    let object = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    #expect(Set(object.keys) == ["version", "vault", "vault_id", "list", "links", "list_choices"])
    #expect(object["list"] is NSNull)
    #expect((object["vault_id"] as? [Any])?.count == 2)
    #expect(object["vault"] as? String == SyncStore.canonicalPath(base))
    let link = try #require((object["links"] as? [String: Any])?["a1"] as? [String: Any])
    #expect(
        Set(link.keys) == [
            "reminder", "external", "list", "path", "title", "day", "done", "priority", "md_missing_since",
            "rem_missing_since",
        ])
    #expect(link["day"] as? String == "2026-01-02")
    #expect(link["external"] is NSNull)
    // Slashes aren't escaped, like serde.
    #expect(try String(contentsOf: file, encoding: .utf8).contains("\"Sub/N.md\""))
    // No temp file is left behind.
    #expect(try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).count == 1)
    #expect(file.lastPathComponent == SyncStore.fileName(forVaultPath: SyncStore.canonicalPath(base)))
}

@Test func aStoreInMemoryIsNeverWritten() throws {
    let base = tempDir("store-memory")
    defer { try? FileManager.default.removeItem(at: base) }
    var store = SyncStore.load(in: nil, vault: base)
    #expect(store.file == nil)
    #expect(store.vaultID == (try Stamp.of(base)).id)
    store.links["a1"] = SyncLink(reminder: "R", list: "L", path: "N.md", title: "T")
    try store.save()
    #expect(try FileManager.default.contentsOfDirectory(atPath: base.path(percentEncoded: false)).isEmpty)
}

@Test func anUnreadableStoreStartsAfresh() throws {
    let base = tempDir("store-bad")
    defer { try? FileManager.default.removeItem(at: base) }
    let dir = base.appending(path: "db")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let file = dir.appending(path: SyncStore.fileName(forVaultPath: SyncStore.canonicalPath(base)))
    try Data("not json".utf8).write(to: file)
    let store = SyncStore.load(in: dir, vault: base)
    #expect(store.links.isEmpty)
    #expect(store.file == file)
}

@Test func choosingADefaultListMovesItsReminders() {
    var store = SyncStore(vault: "/v")
    // The first list isn't a move.
    store.setDefaultList("A")
    #expect(store.list == "A" && store.listChoices.isEmpty)
    store.links["one"] = SyncLink(reminder: "R1", list: "A", path: "N.md", title: "One")
    store.links["two"] = SyncLink(reminder: "R2", list: "A", path: "N.md", title: "Two")
    store.links["own"] = SyncLink(reminder: "R3", list: "Work", path: "N.md", title: "Own")
    store.listChoices["two"] = "Home"
    // The same list again changes nothing.
    store.setDefaultList("A")
    #expect(store.listChoices == ["two": "Home"])
    store.setDefaultList("B")
    #expect(store.list == "B")
    // Planned elsewhere stays put; tasks in other lists stay put.
    #expect(store.listChoices == ["one": "B", "two": "Home"])
}
