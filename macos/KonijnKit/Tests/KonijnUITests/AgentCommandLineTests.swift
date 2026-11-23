#if os(macOS)
import Testing
@testable import KonijnUI

@Test func anAgentCommandIsOneLine() {
    let command = ["claude", "-p", "{prompt}", "--append-system-prompt", "{system}", "--mcp-config", "{mcp_config}"]
    let line = AgentCommandLine.join(command)
    #expect(line == "claude -p {prompt} --append-system-prompt {system} --mcp-config {mcp_config}")
    #expect(AgentCommandLine.split(line) == command)
    // Arguments with spaces, quotes or nothing in them come back as they were.
    let odd = ["/Applications/My Agent/run", "say \"hi\"", "", #"a\b"#, "it's"]
    #expect(AgentCommandLine.join(odd) == #""/Applications/My Agent/run" "say \"hi\"" "" "a\\b" "it's""#)
    #expect(AgentCommandLine.split(AgentCommandLine.join(odd)) == odd)
    // Typed by hand: runs of spaces, single quotes, a backslash before a space.
    #expect(AgentCommandLine.split("  codex   exec 'two words' a\\ b ") == ["codex", "exec", "two words", "a b"])
    #expect(AgentCommandLine.split("   ").isEmpty)
}

@Test func theSetupForClaudeCode() {
    #expect(AgentCommandLine.claudeSetup(helper: "/Applications/Konijn.app/Contents/Helpers/konijn")
        == #"claude mcp add --scope user --transport stdio konijn -- "/Applications/Konijn.app/Contents/Helpers/konijn" mcp"#)
    #expect(AgentCommandLine.claudeSetup(helper: #"/tmp/a "b" $c/konijn"#)
        == #"claude mcp add --scope user --transport stdio konijn -- "/tmp/a \"b\" \$c/konijn" mcp"#)
}
#endif
