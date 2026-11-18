#if os(macOS)
import CoreServices
import Foundation
import Testing
@testable import KonijnCore

@Test func classifiesEvents() {
    let root = "/vault"
    let modified = FSEventStreamEventFlags(kFSEventStreamEventFlagItemModified | kFSEventStreamEventFlagItemIsFile)
    let created = FSEventStreamEventFlags(kFSEventStreamEventFlagItemCreated | kFSEventStreamEventFlagItemIsFile)
    #expect(VaultWatcher.classify(path: "/vault/a.md", flags: modified, root: root) == .changed(structure: false))
    #expect(VaultWatcher.classify(path: "/vault/b.md", flags: created, root: root) == .changed(structure: true))
    #expect(VaultWatcher.classify(path: "/vault/.git/index", flags: created, root: root) == nil)
    #expect(VaultWatcher.classify(path: "/vault/x/.a.app.konijn-1-2.tmp", flags: created, root: root) == nil)
    #expect(VaultWatcher.classify(path: "/vault", flags: FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs), root: root) == .resync)
}

@MainActor
@Test func seesChangesOnDisk() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "konijn-watch-\(getpid())", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: dir)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let real = dir.resolvingSymlinksInPath()
    let got = Box()
    let watcher = try #require(VaultWatcher(root: real) { signals in got.signals += signals })
    try await Task.sleep(for: .milliseconds(200))
    try Data("x".utf8).write(to: real.appending(path: "n.md"))
    for _ in 0..<40 where got.signals.isEmpty {
        try await Task.sleep(for: .milliseconds(50))
    }
    withExtendedLifetime(watcher) {}
    #expect(got.signals.contains(.changed(structure: true)))
}

@MainActor
private final class Box {
    var signals: [VaultSignal] = []
}
#endif
