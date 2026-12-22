import AppKit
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

/// Команда, которая прочитала эти тесты или чужую переписку, печатает те же слова, но в фоне ее нет.
@Test func printedStartNoticeIsNotABackgroundCommand() {
    let quoted = "Command running in background with ID: b1. Output is being written to: /tmp/tasks/b1.output."
    func answer(_ id: String, _ text: String, _ result: Any) -> String {
        line(["timestamp": "2026-12-10T19:20:32.077Z", "toolUseResult": result, "message": ["role": "user", "content": [
            ["type": "tool_result", "tool_use_id": id, "content": text]]]])
    }
    let transcript = [
        call("a", "read the tests", background: false, at: "2026-12-10T19:00:00.000Z"),
        answer("a", quoted, ["stdout": quoted]),
        call("b", "failed read", background: false, at: "2026-12-10T19:01:00.000Z"),
        answer("b", quoted, "Error: " + quoted),
        call("c", "old record", background: false, at: "2026-12-10T19:02:00.000Z"),
        result("c", "    result(\"a\", \"" + quoted + "\")"),
        call("d", "real", background: false, at: "2026-12-10T19:03:00.000Z"),
        answer("d", quoted + "\nCommand was moved to the background (ID: real1) after running for 180s. Output is being written to: /tmp/tasks/real1.output.",
               ["stdout": quoted, "backgroundTaskId": "real1"]),
    ].joined(separator: "\n")
    let shells = BackgroundShells.parse(transcript: Data(transcript.utf8))
    #expect(shells.map(\.id) == ["real1"] && shells.first?.output == "/tmp/tasks/real1.output")
}

/// Процессов команды нет, и об окончании никто не сообщил: остановка убирает ее из идущих, а без файла вывода она и не идет.
@Test func lostCommandDoesNotHangAsRunning() throws {
    let dir = NSTemporaryDirectory() + "lost-" + UUID().uuidString
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let now = ISO8601DateFormatter.withFraction.string(from: Date())
    let ids = ["lost-" + UUID().uuidString, "nofile-" + UUID().uuidString]
    FileManager.default.createFile(atPath: "\(dir)/\(ids[0]).output", contents: Data("working".utf8))
    let transcript = ids.flatMap { id in
        [call(id, id, background: true, at: now),
         result(id, "Command running in background with ID: \(id). Output is being written to: \(dir)/\(id).output. You will be notified.")]
    }.joined(separator: "\n") + "\n"
    let path = dir + "/session.jsonl"
    try transcript.write(toFile: path, atomically: true, encoding: .utf8)
    let before = BackgroundShells.list(path: path)
    #expect(before.filter { $0.status == nil }.map(\.id) == [ids[0]])
    let running = try #require(before.first { $0.status == nil })
    #expect(!BackgroundShells.stop(running))
    #expect(BackgroundShells.list(path: path).first { $0.id == ids[0] }?.status == "killed")
}

/// Вывод команды без процессов держат приложение, которое его читает, и вкладка, открытая в этот момент: остановка не
/// трогает ни вкладку, ни само приложение (иначе здесь закончился бы весь прогон).
@MainActor
@Test func stoppingACommandLeavesTheTabThatInheritedItsOutputAlone() async throws {
    let file = NSTemporaryDirectory() + "inherited-" + UUID().uuidString + ".output"
    FileManager.default.createFile(atPath: file, contents: Data("working".utf8))
    defer { try? FileManager.default.removeItem(atPath: file) }
    let held = open(file, O_RDONLY)
    let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    view.startProcess(executable: "/bin/sh", args: ["-c", "exec sleep 600"])
    defer { view.terminate(); close(held) }
    let pid = try #require(view.process?.shellPid)
    #expect(try Set(holders(of: file)).isSuperset(of: [pid, getpid()]))
    let command = BackgroundShell(id: "inherited", description: "", command: "", output: file, started: Date(), status: nil, exitCode: nil, finishedAt: nil)
    #expect(!BackgroundShells.stop(command))
    #expect(kill(pid, 0) == 0)
}

/// Файлы, открытые в приложении, вкладка закрывает до запуска агента.
@MainActor
@Test func aNewTabKeepsNoFilesOfTheApp() async throws {
    let file = NSTemporaryDirectory() + "leak-" + UUID().uuidString
    FileManager.default.createFile(atPath: file, contents: Data())
    defer { try? FileManager.default.removeItem(atPath: file) }
    let held = open(file, O_RDONLY)
    defer { close(held) }
    let view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 800, height: 400))
    view.startProcess(executable: "/bin/zsh", args: ["-f", "-c", TerminalTab.closeInherited + "[[ -t 0 ]] && echo tty > \"$0\"; exec sleep 600", file + ".ready"])
    defer { view.terminate(); try? FileManager.default.removeItem(atPath: file + ".ready") }
    let pid = try #require(view.process?.shellPid), end = Date().addingTimeInterval(20)
    while !FileManager.default.fileExists(atPath: file + ".ready"), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
    #expect(FileManager.default.fileExists(atPath: file + ".ready"))
    #expect(try !holders(of: file).contains(pid))
}

private func holders(of file: String) throws -> [pid_t] {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
    task.arguments = ["-F", "p", "--", file]
    return try #require(Subprocess.run(task, timeout: 20)).text.split(separator: "\n").compactMap { $0.hasPrefix("p") ? pid_t($0.dropFirst()) : nil }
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
    // как у Claude Code: команда в своей группе процессов, запустил ее агент, а не приложение, и вывод держит только она
    let p = Process()
    p.executableURL = URL(fileURLWithPath: "/bin/bash")
    p.arguments = ["-c", #"set -m; /bin/sleep 60 > "$0" & wait $!"#, file]
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    try p.run()
    let end = Date().addingTimeInterval(20)
    while try holders(of: file).isEmpty, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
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
    #expect(p.terminationStatus == 128 + SIGTERM)
    #expect(BackgroundShells.stoppedFromApp("stop-test"))
}
