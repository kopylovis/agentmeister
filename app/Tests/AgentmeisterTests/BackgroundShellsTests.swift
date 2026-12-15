import Foundation
import Testing
@testable import Agentmeister

private func call(_ id: String, _ description: String, background: Bool, at time: String) -> String {
    let input: [String: Any] = background ? ["command": "sleep 9", "description": description, "run_in_background": true]
                                          : ["command": "sleep 9", "description": description]
    return line(["timestamp": time, "message": ["role": "assistant", "content": [
        ["type": "tool_use", "id": id, "name": "Bash", "input": input]]]])
}

private func result(_ id: String, _ text: String) -> String {
    line(["timestamp": "2026-12-10T19:20:32.077Z", "message": ["role": "user", "content": [
        ["type": "tool_result", "tool_use_id": id, "content": text]]]])
}

private func line(_ object: [String: Any]) -> String {
    // Claude Code не экранирует "/": иначе теги уведомлений не нашлись бы
    String(decoding: try! JSONSerialization.data(withJSONObject: object, options: .withoutEscapingSlashes), as: UTF8.self)
}

@Test func commandsMovedToTheBackgroundAreListedWithTheirCallTime() throws {
    let output = "Output is being written to: /tmp/tasks/X.output. You will be notified when it completes."
    let transcript = [
        call("a", "explicit", background: true, at: "2026-12-10T19:00:00.000Z"),
        result("a", "Command running in background with ID: b1. " + output.replacingOccurrences(of: "X", with: "b1")),
        call("b", "timed out", background: false, at: "2026-12-10T19:18:31.594Z"),
        result("b", "Command did not complete within its 120s timeout and was moved to the background (ID: b2). "
               + output.replacingOccurrences(of: "X", with: "b2")),
        call("c", "long", background: false, at: "2026-12-10T19:19:00.000Z"),
        result("c", "partial output\nCommand was moved to the background (ID: b3) after running for 180s. " + output),
        call("d", "finished", background: false, at: "2026-12-10T19:19:30.000Z"),
        result("d", "done"),
    ].joined(separator: "\n")
    let shells = BackgroundShells.parse(transcript: Data(transcript.utf8))
    #expect(shells.map(\.id) == ["b3", "b2", "b1"])
    let moved = try #require(shells.first { $0.id == "b2" })
    #expect(moved.description == "timed out")
    #expect(moved.output == "/tmp/tasks/b2.output")
    #expect(moved.status == nil)
    #expect(moved.started == ISO8601DateFormatter.withFraction.date(from: "2026-12-10T19:18:31.594Z"))
}

private extension ISO8601DateFormatter {
    static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}

/// Остановленному фоновому агенту Claude Code не ставит метку окончания: об остановке говорит только переписка.
@Test func stoppedAgentsAreKnownFromTheTranscript() throws {
    let transcript = [
        call("a", "build", background: true, at: "2026-12-10T19:00:00.000Z"),
        result("a", "Command running in background with ID: b1. Output is being written to: /tmp/tasks/b1.output."),
        result("s1", #"{"message":"Successfully stopped task: a214e7cafc822da33 (Fix findings)"}"#),
        result("s2", "Successfully stopped task: b1 (build)"),
        line(["type": "queue-operation", "timestamp": "2026-12-10T19:30:00.000Z",
              "content": "<task-notification>\n<task-id>ac6775</task-id>\n<status>killed</status>\n<summary>Agent was stopped</summary>\n</task-notification>"]),
        line(["type": "queue-operation", "timestamp": "2026-12-10T19:31:00.000Z",
              "content": "<task-notification>\n<task-id>adone1</task-id>\n<status>completed</status>\n</task-notification>"]),
    ].joined(separator: "\n")
    let data = Data(transcript.utf8)
    let stopped = BackgroundShells.stoppedAgents(transcript: data)
    #expect(Set(stopped.keys) == ["a214e7cafc822da33", "ac6775"])
    #expect(BackgroundShells.parse(transcript: data).first?.status == "killed")
    // остановленный молчит; если ему потом написали, он снова работает
    let at = try #require(stopped["ac6775"])
    #expect(SubAgents.isStopped(at: at, modified: at.addingTimeInterval(-60)) && SubAgents.isStopped(at: at, modified: at.addingTimeInterval(1)))
    #expect(!SubAgents.isStopped(at: at, modified: at.addingTimeInterval(60)) && !SubAgents.isStopped(at: nil, modified: at))
}

@MainActor
@Test func stoppedSubtasksAreToldApartFromFailedOnes() throws {
    let now = Date()
    let agents = [SubAgent(id: "a1", description: "Read\nthe docs", type: "Explore", file: "", modified: now, finished: true, stopped: true)]
    let shells = [BackgroundShell(id: "k", description: "dev", command: "npm run dev", output: nil, started: now, status: "killed", exitCode: 143, finishedAt: now),
                  BackgroundShell(id: "f", description: "lint", command: "npm run lint", output: nil, started: now, status: "failed", exitCode: 1, finishedAt: now)]
    let sent = RemoteSubtasks.of(children: [], agents: agents, shells: shells)
    let got = try #require(RemoteSubtasks(wire: sent.json))
    #expect(got == sent && got.agents[0].stopped)
    let items = RemoteSubtask.all(got)
    #expect(items.first { $0.id == "a1" }?.state == "failed")
    #expect(items.first { $0.id == "k" }?.code == nil && items.first { $0.id == "f" }?.code == 1)
    #expect(RemoteSubtaskDetail(wire: RemoteSubtasks.agentDetail(agents[0], transcript: .init()))?.state == "failed")
    #expect(RemoteSubtasks.stopRequest(agents[0]).contains("a1 (Read the docs) with TaskStop"))
}

/// Настоящая команда: останавливается целиком, а закончившуюся второй раз остановить нельзя.
@MainActor
@Test func remoteStopEndsARunningCommand() async throws {
    let file = NSTemporaryDirectory() + "stop-" + UUID().uuidString + ".output"
    FileManager.default.createFile(atPath: file, contents: nil)
    defer { try? FileManager.default.removeItem(atPath: file) }
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/sleep")
    p.arguments = ["60"]
    p.standardOutput = try FileHandle(forWritingTo: URL(fileURLWithPath: file))
    try p.run()
    defer { if p.isRunning { p.terminate() } }
    let workspace = Workspace()
    let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null"))
    workspace.tabs = [tab]
    let id = tab.id.uuidString
    tab.shells = [BackgroundShell(id: "stop-test", description: "sleep", command: "sleep 60", output: file, started: Date(), status: nil, exitCode: nil, finishedAt: nil)]
    #expect(await workspace.remoteSubtaskStop(id, kind: "shell", item: "other") == .failure(.gone))
    #expect(await workspace.remoteSubtaskStop(id, kind: "agent", item: "stop-test") == .failure(.gone))
    let stopped = await workspace.remoteSubtaskStop(id, kind: "shell", item: "stop-test")
    #expect(stopped == .success(false))
    p.waitUntilExit()
    #expect(p.terminationReason == .uncaughtSignal)
    #expect(BackgroundShells.stoppedFromApp("stop-test"))
}
