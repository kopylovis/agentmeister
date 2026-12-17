import Foundation
import Testing
@testable import Agentmeister

/// После /new вкладка Codex помнит новый разговор, а не прежний: его же она продолжит после перезапуска.
@Test func codexTabFollowsItsThread() throws {
    func thread(_ id: String, _ at: TimeInterval) -> CodexThreads.Thread { .init(id: id, cwd: "/x", created: Date(timeIntervalSince1970: at)) }
    let old = thread("old", 100), new = thread("new", 200)
    #expect(CodexThreads.moved(from: "old", open: [old, new], claimed: ["old"]) == "new")
    #expect(CodexThreads.moved(from: "new", open: [old, new], claimed: ["new"]) == nil)
    #expect(CodexThreads.moved(from: "new", open: [old], claimed: ["new"]) == "old")      // /resume
    #expect(CodexThreads.moved(from: "old", open: [old, new], claimed: ["old", "new"]) == nil)  // тред другой вкладки
    #expect(CodexThreads.moved(from: "old", open: [], claimed: ["old"]) == nil)           // файл закрыт между записями

    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("codex-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    func rollout(_ id: String, _ source: String) throws -> String {
        let path = dir.appendingPathComponent("rollout-\(id).jsonl")
        try Data(#"{"type":"session_meta","payload":{"id":"\#(id)","cwd":"/x","timestamp":"2026-12-17T10:00:00.000Z","source":"\#(source)"}}\#n"#.utf8).write(to: path)
        return path.path
    }
    // codex exec, который запустил агент, не разговор вкладки
    let own = try rollout("a", "cli"), nested = try rollout("b", "exec")
    #expect(CodexThreads.at([own, nested]).map(\.id) == ["a"])
}
