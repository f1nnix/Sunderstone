import Foundation
import Testing
@testable import KonijnCore

private func folder(_ name: String) throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appending(path: "konijn-location-\(name)-\(getpid())", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: dir)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir.resolvingSymlinksInPath()
}

@Test func aPathOpensItsFolder() throws {
    let dir = try folder("path")
    defer { try? FileManager.default.removeItem(at: dir) }
    let access = try VaultLocation.path(dir.path).open()
    #expect(access.folder.standardizedFileURL == dir.standardizedFileURL)
    #expect(throws: VaultLocationError.notAFolder(dir.appending(path: "gone").path)) {
        try VaultLocation.path(dir.appending(path: "gone").path).open()
    }
}

@Test func aBookmarkFollowsItsFolder() throws {
    let dir = try folder("bookmark")
    let moved = dir.deletingLastPathComponent().appending(path: dir.lastPathComponent + "-moved", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: moved)
    defer { for u in [dir, moved] { try? FileManager.default.removeItem(at: u) } }
    let location = try VaultLocation.bookmark(dir)
    guard case .bookmark = location else { Issue.record("expected a bookmark"); return }
    // Encoded and decoded as the settings keep it.
    let decoded = try JSONDecoder().decode(VaultLocation.self, from: JSONEncoder().encode(location))
    #expect(decoded == location)
    #expect(try decoded.open().folder.standardizedFileURL.path == dir.standardizedFileURL.path)
    // Renamed in Files (or Finder): the bookmark still finds it.
    try FileManager.default.moveItem(at: dir, to: moved)
    #expect(try decoded.open().folder.standardizedFileURL.path == moved.standardizedFileURL.path)
}

@Test func theICloudContainerNeedsICloud() {
    // Test runs have no iCloud entitlement, so the container is unavailable.
    #expect(throws: VaultLocationError.iCloudUnavailable) { try VaultLocation.iCloud("Notes").open() }
}

@Test func theAppsOwnVaultsAreRememberedByName() throws {
    // (The app's folder moves between installs; the name stays.)
    for location in [VaultLocation.local("Sample"), .iCloud("Notes")] {
        #expect(try JSONDecoder().decode(VaultLocation.self, from: JSONEncoder().encode(location)) == location)
    }
    #expect(throws: VaultLocationError.self) { try VaultLocation.local("konijn-no-such-vault-\(getpid())").open() }
}

/// Coordinated writes reach presenters of the folder (the Files app, a
/// provider); plain writes reach none.
@MainActor
@Test func coordinatedWritesAreHeardElsewhere() async throws {
    let dir = try folder("coordinated")
    defer { try? FileManager.default.removeItem(at: dir) }
    let other = SignalCollector()
    let otherMonitor = PresenterVaultMonitor(root: dir) { other.signals += $0 }
    let own = SignalCollector()
    let ownMonitor = PresenterVaultMonitor(root: dir) { own.signals += $0 }
    let note = dir.appending(path: "n.md")

    try Disk.writeNote(note, text: "plain", format: TextFormat(), coordinated: false, presenter: nil)
    try await Task.sleep(for: .milliseconds(300))
    #expect(other.signals.isEmpty && own.signals.isEmpty)

    try Disk.writeNote(dir.appending(path: "new.md"), text: "coordinated", format: TextFormat(), coordinated: true, presenter: ownMonitor)
    for _ in 0..<40 where other.signals.isEmpty {
        try await Task.sleep(for: .milliseconds(50))
    }
    #expect(other.signals == [.changed(structure: true)])
    #expect(try Disk.readNote(dir.appending(path: "new.md"), coordinated: true, presenter: ownMonitor).text == "coordinated")
    withExtendedLifetime((otherMonitor, ownMonitor)) {}
}

@MainActor
private final class SignalCollector {
    var signals: [VaultSignal] = []
}
