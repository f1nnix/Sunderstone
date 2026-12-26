import Foundation
import Synchronization
import Testing
@testable import SunderstoneCore

/// What a presenter reports, as it comes.
final class ChangeBox: Sendable {
    let changes = Mutex<[VaultChange]>([])

    func add(_ c: VaultChange) { changes.withLock { $0.append(c) } }
    var all: [VaultChange] { changes.withLock { $0 } }
    var paths: [String] { all.flatMap(\.paths) }
}

/// A coordinated write (how iCloud Drive, File Provider extensions and the
/// Files app change files) reaches the presenter with its path; hidden
/// ones too (the core sorts them out: panes are hidden but wanted).
@Test func thePresenterHearsCoordinatedWrites() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "sunderstone-presenter-\(getpid())", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: dir)
    try FileManager.default.createDirectory(at: dir.appending(path: ".sunderstone/panes"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = dir.resolvingSymlinksInPath()
    let got = ChangeBox()
    let monitor = PresenterVaultMonitor(root: root) { got.add($0) }

    func coordinatedWrite(_ name: String) throws {
        var failure: NSError?
        var thrown: (any Error)?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: root.appending(path: name), options: [], error: &failure) { url in
            do { try Data("x".utf8).write(to: url) } catch { thrown = error }
        }
        if let failure { throw failure }
        if let thrown { throw thrown }
    }

    try coordinatedWrite("n.md")
    try coordinatedWrite(".sunderstone/panes/Today.md")
    for _ in 0..<40 where got.paths.count < 2 {
        try await Task.sleep(for: .milliseconds(50))
    }
    withExtendedLifetime(monitor) {}
    let paths = Set(got.paths.map { URL(filePath: $0).resolvingSymlinksInPath().path(percentEncoded: false) })
    #expect(paths.contains(root.appending(path: "n.md").path(percentEncoded: false)))
    #expect(paths.contains(root.appending(path: ".sunderstone/panes/Today.md").path(percentEncoded: false)))
    #expect(got.all.allSatisfy { !$0.resync })
}
