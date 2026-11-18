import Foundation
import Testing
@testable import KonijnEditor
import KonijnCore

/// The editor's text as the sync sees it.
@MainActor
final class FakeHost: NoteTextHost {
    var noteText: String
    var saved: String
    var external: [String] = []

    init(_ text: String) {
        noteText = text
        saved = text
    }

    func applyExternal(_ text: String) {
        external.append(text)
        noteText = text
    }

    var isDirty: Bool { noteText != saved }
    func markSaved() { saved = noteText }
}

@MainActor
struct SyncFixture {
    let dir: URL
    let url: URL
    let host: FakeHost
    let sync: NoteSync

    init(_ name: String, _ text: String) throws {
        dir = FileManager.default.temporaryDirectory.appending(path: "konijn-notesync-\(name)-\(getpid())", directoryHint: .isDirectory)
        try? FileManager.default.removeItem(at: dir)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        url = dir.appending(path: "Note.md")
        try Data(text.utf8).write(to: url)
        host = FakeHost(text)
        sync = NoteSync(url: url, file: try Disk.readNote(url))
        sync.host = host
    }

    /// Another program writes the file (a new stamp even within a second).
    func writeOnDisk(_ text: String) throws {
        usleep(20_000)
        try Data(text.utf8).write(to: url)
    }

    func disk() throws -> String { try String(contentsOf: url, encoding: .utf8) }
    func cleanup() { try? FileManager.default.removeItem(at: dir) }
}

@MainActor @Test func unchangedFileIsCheap() throws {
    let f = try SyncFixture("same", "a\n")
    defer { f.cleanup() }
    #expect(f.sync.check() == .unchanged)
    #expect(f.host.external.isEmpty)
}

@MainActor @Test func diskChangeIsTakenWithoutLocalEdits() throws {
    let f = try SyncFixture("theirs", "a\nb\n")
    defer { f.cleanup() }
    try f.writeOnDisk("a\nB\n")
    #expect(f.sync.check() == .updated)
    #expect(f.host.noteText == "a\nB\n")
    #expect(!f.host.isDirty)
}

@MainActor @Test func separateEditsMergeAndSave() throws {
    let f = try SyncFixture("merge", "one\ntwo\nthree\nfour\n")
    defer { f.cleanup() }
    f.host.noteText = "ONE\ntwo\nthree\nfour\n"
    try f.writeOnDisk("one\ntwo\nthree\nFOUR\n")
    #expect(f.sync.syncWithDisk() == .merged)
    #expect(f.host.noteText == "ONE\ntwo\nthree\nFOUR\n")
    // The merge is written back at once.
    #expect(try f.disk() == "ONE\ntwo\nthree\nFOUR\n")
    #expect(!f.host.isDirty)
}

@MainActor @Test func sameLineConflictKeepsOursAndCopiesTheirs() throws {
    let f = try SyncFixture("conflict", "x\n")
    defer { f.cleanup() }
    f.host.noteText = "mine\n"
    try f.writeOnDisk("theirs\n")
    #expect(f.sync.syncWithDisk() == .conflict)
    #expect(f.host.noteText == "mine\n")
    #expect(try f.disk() == "mine\n")
    guard case let .conflict(copy) = f.sync.issue else { Issue.record("no conflict issue"); return }
    #expect(try String(contentsOf: copy, encoding: .utf8) == "theirs\n")
    #expect(copy.lastPathComponent.hasPrefix("Note (conflict "))
    // Use other: their text comes in, is saved, and the copy goes to the Trash.
    f.sync.useOtherVersion(copy)
    #expect(f.host.noteText == "theirs\n")
    #expect(try f.disk() == "theirs\n")
    #expect(f.sync.issue == nil)
}

@MainActor @Test func deletedFileWithUnsavedTextIsNotRecreatedSilently() throws {
    let f = try SyncFixture("deleted", "a\n")
    defer { f.cleanup() }
    f.host.noteText = "a\nmore\n"
    try FileManager.default.removeItem(at: f.url)
    #expect(f.sync.save() == .missing)
    #expect(f.sync.issue == .deleted)
    #expect(!FileManager.default.fileExists(atPath: f.url.path))
    // Saving again is a choice (the banner's Save Again).
    #expect(f.sync.save() == nil)
    f.sync.restoreDeleted()
    #expect(try f.disk() == "a\nmore\n")
    #expect(f.sync.issue == nil)
}

@MainActor @Test func saveMergesFirst() throws {
    let f = try SyncFixture("cas", "1\n2\n3\n4\n")
    defer { f.cleanup() }
    try f.writeOnDisk("1\n2\n3\n4\n5\n")
    f.host.noteText = "one\n2\n3\n4\n"
    f.sync.save()
    // Their appended line survives our save.
    #expect(try f.disk() == "one\n2\n3\n4\n5\n")
}

@MainActor @Test func formatIsKept() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "konijn-notesync-crlf-\(getpid())", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: dir)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "N.md")
    try Data([0xEF, 0xBB, 0xBF] + Array("a\r\nb\r\n".utf8)).write(to: url)
    let file = try Disk.readNote(url)
    let host = FakeHost(file.text)
    let sync = NoteSync(url: url, file: file)
    sync.host = host
    host.noteText = "a\nB\n"
    sync.save()
    #expect(Array(try Data(contentsOf: url)) == [0xEF, 0xBB, 0xBF] + Array("a\r\nB\r\n".utf8))
}

@MainActor @Test func lossyFilesAreReadOnly() throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "konijn-notesync-lossy-\(getpid())", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: dir)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "L.md")
    let bytes: [UInt8] = [0x63, 0x61, 0x66, 0xE9, 0x0A]
    try Data(bytes).write(to: url)
    let file = try Disk.readNote(url)
    let host = FakeHost(file.text)
    let sync = NoteSync(url: url, file: file)
    sync.host = host
    #expect(sync.issue == .readOnly)
    host.noteText = "changed\n"
    sync.save()
    #expect(Array(try Data(contentsOf: url)) == bytes)
}
