#if os(macOS)
import Foundation
import Testing
@testable import KonijnUI

@Test func theVaultAndTheKnownFlags() {
    let a = LaunchArguments(["Konijn", "/tmp/Vault/", "--open", "Home.md", "--size", "900x560", "--dark", "--script", "@s.txt", "--background-launch"])
    #expect(a.vault == "/tmp/Vault")
    #expect(a.open == "Home.md")
    #expect(a.size == NSSize(width: 900, height: 560))
    #expect(a.appearance == "dark")
    #expect(a.script == "@s.txt")
    #expect(a.backgroundLaunch)
    #expect(a.any)
    // A value may come after `=`.
    let b = LaunchArguments(["Konijn", "--open=Notes/A.md", "--size=1x2", "--light", "/v"])
    #expect(b.open == "Notes/A.md")
    #expect(b.size == NSSize(width: 1, height: 2))
    #expect(b.appearance == "light")
    #expect(b.vault == "/v")
}

@Test func otherArgumentsAreNotTheVault() {
    // Xcode's user defaults for the run come with their values; an
    // unknown `--flag` and a process serial number come alone.
    let a = LaunchArguments(["Konijn", "-NSDocumentRevisionsDebugMode", "YES", "-AppleLanguages", "(en)", "-psn_0_1234", "--verbose", "/v", "--open", "N.md"])
    #expect(a.vault == "/v")
    #expect(a.open == "N.md")
    let b = LaunchArguments(["Konijn", "-NSDocumentRevisionsDebugMode", "YES"])
    #expect(b.vault == nil)
    #expect(b.any)
    // A value flag at the end has no value; nothing given is no launch from a shell.
    #expect(LaunchArguments(["Konijn", "/v", "--open"]).open == nil)
    #expect(LaunchArguments(["Konijn", "--size", "big"]).size == nil)
    #expect(!LaunchArguments(["Konijn"]).any)
}
#endif
