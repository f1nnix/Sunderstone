import Foundation
import Testing
@testable import KonijnCore

@Test func hiddenPaths() {
    #expect(VaultMonitors.isHiddenPath("/vault/.git/index", root: "/vault"))
    #expect(VaultMonitors.isHiddenPath("/vault/x/.a.app.konijn-1-2.tmp", root: "/vault/"))
    #expect(!VaultMonitors.isHiddenPath("/vault/x/a.md", root: "/vault"))
    #expect(!VaultMonitors.isHiddenPath("/elsewhere/.git", root: "/vault"))
}

/// A coordinated write (how iCloud Drive, File Provider extensions and the
/// Files app change files) reaches the presenter; one in a hidden folder
/// doesn't.
@MainActor
@Test func thePresenterHearsCoordinatedWrites() async throws {
    let dir = FileManager.default.temporaryDirectory.appending(path: "konijn-presenter-\(getpid())", directoryHint: .isDirectory)
    try? FileManager.default.removeItem(at: dir)
    try FileManager.default.createDirectory(at: dir.appending(path: ".git"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let root = dir.resolvingSymlinksInPath()
    let got = SignalBox()
    let monitor = PresenterVaultMonitor(root: root) { got.signals += $0 }

    func coordinatedWrite(_ name: String) throws {
        var failure: NSError?
        var thrown: (any Error)?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: root.appending(path: name), options: [], error: &failure) { url in
            do { try Data("x".utf8).write(to: url) } catch { thrown = error }
        }
        if let failure { throw failure }
        if let thrown { throw thrown }
    }

    try coordinatedWrite(".git/index")
    try await Task.sleep(for: .milliseconds(300))
    #expect(got.signals.isEmpty)

    try coordinatedWrite("n.md")
    for _ in 0..<40 where got.signals.isEmpty {
        try await Task.sleep(for: .milliseconds(50))
    }
    withExtendedLifetime(monitor) {}
    #expect(got.signals == [.changed(structure: true)])
}

@MainActor
private final class SignalBox {
    var signals: [VaultSignal] = []
}
