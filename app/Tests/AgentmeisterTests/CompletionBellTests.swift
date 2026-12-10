import AppKit
import notify
import Testing
@testable import Agentmeister

@MainActor @Test func completionBellReachesOnlyTheAddressedTab() async throws {
    _ = NSApplication.shared
    let spec = LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null")
    let target = TerminalTab(spec: spec)
    let other = TerminalTab(spec: spec)
    defer { target.terminate(); other.terminate() }
    let event = "com.agentmeister.tab.complete." + target.id.uuidString.lowercased()
    #expect(notify_post(event) == NOTIFY_STATUS_OK)
    let deadline = Date().addingTimeInterval(2)
    while !target.rang && Date() < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(target.rang == (TerminalPrefs.bell != "off"))
    #expect(!other.rang)
}
