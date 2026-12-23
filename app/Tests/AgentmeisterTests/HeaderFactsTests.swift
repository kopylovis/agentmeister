import Foundation
import Testing
@testable import Agentmeister

/// Контекст и ветка остаются у вкладки, а от чужой сессии или папки не показываются.
@Test func headerFactsBelongToTheirSessionAndFolder() {
    var facts = HeaderFacts()
    #expect(facts.usage(for: nil) == nil && facts.branch(for: "/p") == nil)
    let usage = SessionContext.Usage(used: 10, size: 100)
    facts.set(usage, session: "a")
    facts.set("main", path: "/p")
    #expect(facts.usage(for: "a") == usage && facts.branch(for: "/p") == "main")
    // после /clear у вкладки новая сессия, после переезда другая папка
    #expect(facts.usage(for: "b") == nil && facts.usage(for: nil) == nil && facts.branch(for: "/q") == nil)
}

@MainActor
@Test func branchStaysWithTheTab() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("header-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    try "ref: refs/heads/feature\n".write(to: dir.appendingPathComponent(".git/HEAD"), atomically: true, encoding: .utf8)
    // demoScreen: во вкладке теста не должен запуститься настоящий агент
    let tab = TerminalTab(spec: LaunchSpec(projectName: "p", projectPath: dir.path, demoScreen: "/dev/null"))
    defer { tab.terminate() }
    await tab.readBranch()
    #expect(tab.header.branch(for: dir.path) == "feature")
}
