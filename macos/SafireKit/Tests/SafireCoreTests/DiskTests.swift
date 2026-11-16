import Foundation
import Testing
@testable import SafireCore

private func tempDir(_ name: String) -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "safire-disk-\(name)-\(getpid())")
    try? FileManager.default.removeItem(at: dir)
    try! FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

@Test func formatRoundTrips() {
    let cases: [[UInt8]] = [
        Array("plain\ntext\n".utf8),
        [0xEF, 0xBB, 0xBF] + Array("bom\n".utf8),
        Array("crlf\r\nline\r\n".utf8),
        [0xEF, 0xBB, 0xBF] + Array("both\r\n".utf8),
    ]
    for bytes in cases {
        let (text, format, lossy) = Disk.decode(Data(bytes))
        #expect(!lossy)
        #expect(!text.contains("\r"))
        #expect(!text.hasPrefix("\u{feff}"))
        #expect(Array(Disk.encode(text, format)) == bytes)
    }
}

@Test func invalidUTF8IsFlagged() {
    let (_, _, lossy) = Disk.decode(Data([0x63, 0x61, 0x66, 0xE9]))
    #expect(lossy)
}

@Test func writeKeepsFormatAndReplacesAtomically() throws {
    let dir = tempDir("write")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "note.md")
    try Data([0xEF, 0xBB, 0xBF] + Array("old\r\n".utf8)).write(to: url)
    let file = try Disk.readNote(url)
    #expect(file.text == "old\n")
    let stamp = try Disk.writeNote(url, text: "new\ntext\n", format: file.format)
    #expect(Array(try Data(contentsOf: url)) == [0xEF, 0xBB, 0xBF] + Array("new\r\ntext\r\n".utf8))
    #expect(try Stamp.of(url) == stamp)
    // No temporary files are left behind.
    #expect(try FileManager.default.contentsOfDirectory(atPath: dir.path).count == 1)
}

@Test func writeCreatesMissingFile() throws {
    let dir = tempDir("create")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "fresh.md")
    try Disk.writeNote(url, text: "hi\n", format: TextFormat())
    #expect(try String(contentsOf: url, encoding: .utf8) == "hi\n")
}

@Test func writeKeepsExtendedAttributes() throws {
    let dir = tempDir("xattr")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "tagged.md")
    try Data("x\n".utf8).write(to: url)
    let value = Array("tag".utf8)
    #expect(setxattr(url.path, "app.safire.test", value, value.count, 0, 0) == 0)
    try Disk.writeNote(url, text: "y\n", format: TextFormat())
    var buffer = [UInt8](repeating: 0, count: 16)
    let n = getxattr(url.path, "app.safire.test", &buffer, buffer.count, 0, 0)
    #expect(n == 3)
}

@Test func stampChangesOnWrite() throws {
    let dir = tempDir("stamp")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "a.md")
    try Data("one".utf8).write(to: url)
    let a = try Stamp.of(url)
    usleep(5_000)
    try Data("two".utf8).write(to: url)
    #expect(a != (try Stamp.of(url)))
}

@Test func conflictCopiesGetUniqueNames() throws {
    let dir = tempDir("conflict")
    defer { try? FileManager.default.removeItem(at: dir) }
    let url = dir.appending(path: "Note.md")
    let first = Disk.conflictCopy(of: url)
    try Data("x".utf8).write(to: first)
    let second = Disk.conflictCopy(of: url)
    #expect(first != second)
    #expect(first.lastPathComponent.hasPrefix("Note (conflict "))
}

@Test func timestampShape() {
    #expect(Disk.localTimestamp().count == 19)
}

@Test func fileIDEncodesAsPair() throws {
    let data = try JSONEncoder().encode(FileID(dev: 1, ino: 2))
    #expect(String(decoding: data, as: UTF8.self) == "[1,2]")
}
