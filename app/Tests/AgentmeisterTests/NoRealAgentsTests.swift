import Foundation
import Testing
@testable import Agentmeister

/// Вкладка агента в тестах не доходит до agentmeister: иначе прогон открывал бы настоящие сессии на этом Mac.
@MainActor
@Test func agentTabsInTestsStartAStandIn() async throws {
    #expect(TerminalTab.underTests)
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", agent: .claude))
    defer { tab.terminate() }
    tab.start()
    let pid = tab.view.process.shellPid
    try #require(pid > 0)
    // сразу после fork у процесса еще путь самих тестов
    var program = ""
    let deadline = Date().addingTimeInterval(20)
    while program != "/bin/sleep", Date() < deadline {
        var path = [CChar](repeating: 0, count: 4096)
        proc_pidpath(pid, &path, 4096)
        program = String(cString: path)
        try await Task.sleep(for: .milliseconds(20))
    }
    #expect(program == "/bin/sleep")
}
