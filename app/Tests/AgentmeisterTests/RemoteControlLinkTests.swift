import Testing
@testable import Agentmeister

@Test func remoteControlLinkMatchesClaudeCode() {
    #expect(RemoteControlLink.url("session_01AbC")?.absoluteString == "https://claude.ai/code/session_01AbC")
    // Claude Code показывает cse_ как session_
    #expect(RemoteControlLink.url("cse_01AbC")?.absoluteString == "https://claude.ai/code/session_01AbC")
    for bad in ["", "session_", "other_1", "session_1/../x", "session_1?x=1", "session_1 2"] {
        #expect(RemoteControlLink.url(bad) == nil)
    }
}
