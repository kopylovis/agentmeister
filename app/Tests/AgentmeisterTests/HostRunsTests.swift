import AppKit
import Foundation
import Testing
@testable import Agentmeister

@MainActor
@Suite struct HostRunsTests {
    private func folder(_ files: [String: String]) throws -> String {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("host-runs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for (name, text) in files { try Data(text.utf8).write(to: dir.appendingPathComponent(name)) }
        return dir.path
    }

    @Test func recordsOfTheRunnerAreRead() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let ids = (1...5).map { "180000000000\($0)-0000000a" }
        let dir = try folder([
            ids[0] + ".json": #"{"id":"\#(ids[0])","name":"build","start":1799999000,"end":1799999100,"code":65,"runner":1,"later":true}"#,
            ids[1] + ".json": #"{"id":"\#(ids[1])","name":"build","start":1799999900,"end":null,"code":null,"runner":7,"session":true,"tab":"x"}"#,
            // исполнителя уже нет, а итога он не записал
            ids[2] + ".json": #"{"id":"\#(ids[2])","name":"deploy","start":1799999900,"runner":8}"#,
            // старше трех дней, чужое имя в записи, не запись
            ids[3] + ".json": #"{"id":"\#(ids[3])","name":"old","start":1799000000,"end":1799000001,"code":0}"#,
            ids[4] + ".json": #"{"id":"../../secret","name":"x","start":1799999900}"#,
            "notes.json": "{}"])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let records = HostRuns.read(dir, now: now, alive: { $0 == 7 })
        #expect(records.map(\.id) == [ids[2], ids[1], ids[0]])
        #expect(records.map(\.running) == [false, true, false])
        #expect(records.map { HostRunShown($0).phase } == [.lost, .running, .failed])
        #expect(HostRuns.read(dir + "/none").isEmpty)
    }

    @Test func longOutputIsReadFromItsEnd() throws {
        let dir = try folder(["1800000000001-0000000a.log": (0..<100).map { "line \($0)\n" }.joined()])
        defer { try? FileManager.default.removeItem(atPath: dir) }
        let record = HostRunRecord(id: "1800000000001-0000000a", name: "build", start: 0)
        #expect(HostRuns.output(record, in: dir).hasPrefix("line 0\n"))
        #expect(HostRuns.output(record, in: dir, limit: 20) == "line 98\nline 99\n")
        #expect(HostRuns.output(HostRunRecord(id: "none", name: "build", start: 0), in: dir) == "")
    }

    @Test func recordIsTheRunOfTheWindowOnlyWhenItIsNewer() {
        let window = CommandRun(args: ["host-run", "build"], title: "build", icon: "terminal", host: .main)
        let started = window.started.timeIntervalSince1970
        let before = HostRunRecord(id: "a", name: "build", start: started - 60, end: started - 50, code: 0)
        let after = HostRunRecord(id: "b", name: "build", start: started + 1, end: started + 2, code: 0)
        // исполнитель постарше записей не ведет: показываем то, что запустило окно
        #expect(HostRunShown(record: nil, window: window)?.phase == .running)
        #expect(HostRunShown(record: before, window: window)?.record == nil)
        #expect(HostRunShown(record: after, window: window)?.record == after)
        #expect(HostRunShown(record: nil, window: nil) == nil)
    }

    @Test func stateSaysHowTheRunEnded() {
        let l = L("en"), end = Date().timeIntervalSince1970 - 300
        func line(_ code: Int32?, stopped: Bool? = nil, lost: Bool? = nil) -> String {
            HostRunShown(HostRunRecord(id: "a", name: "b", start: end - 125, end: end, code: code, stopped: stopped, lost: lost)).line(l)
        }
        #expect(line(0) == "passed in 2:05 · 5 min ago")
        #expect(line(65) == "failed, exit code 65 · 5 min ago")
        #expect(line(143, stopped: true) == "stopped · 5 min ago")
        #expect(line(nil, lost: true) == "cut off · 5 min ago")
    }

    @Test func excerptCannotPressKeys() throws {
        let raw = "start\n\u{1b}[31mred\u{1b}[0m\u{1b}]0;title\u{07}\n10%\r50%\r100%\nerror\u{1b}[201~\r\u{03}\u{04} here\n\n\n"
        let text = try #require(HostRunLog.excerpt(raw, title: "End:"))
        #expect(text.unicodeScalars.allSatisfy { $0 == "\n" || $0.value >= 0x20 })
        #expect(!text.contains("[201~") && !text.contains("title"))
        #expect(text.hasPrefix("End:\n```\nstart\nred\n100%\n"))
        #expect(text.hasSuffix("here\n```"))
        #expect(HostRunLog.excerpt("\n \n", title: "End:") == nil)
    }

    @Test func excerptIsTheEndAndFitsIntoAPrompt() throws {
        let raw = (0..<5000).map { "line \($0) " + String(repeating: "я", count: 700) }.joined(separator: "\n")
        let text = try #require(HostRunLog.excerpt(raw, title: "End:"))
        #expect(text.contains("line 4999 ") && !text.contains("line 4900 "))
        #expect(text.utf8.count < RemoteInput.maxText)
    }

    @Test func commandsBelongToTheProjectOfTheirFolder() throws {
        let json = #"{"running":true,"commands":3,"log":null,"list":[{"name":"a","cwd":"/tmp/p","run":["make"],"args":false},"#
            + #"{"name":"b","cwd":"/tmp/p/app","run":["swift","test"],"args":true},{"name":"c","cwd":"/tmp/pp","run":["ls"],"args":false}]}"#
        var state = AppState()
        state.hostRun = try JSONDecoder().decode(AppState.HostRun.self, from: Data(json.utf8))
        #expect(state.hostCommands(in: "/tmp/p").map(\.name) == ["a", "b"])
        #expect(state.hostCommands(in: "/tmp/p").last?.line == "swift test")
        // в домашней папке только ее команды, а не всех проектов под ней
        let home = NSHomeDirectory()
        state.hostRun?.list = [.init(name: "home", cwd: home, run: ["ls"]), .init(name: "app", cwd: home + "/Developer/app", run: ["make"])]
        #expect(state.hostCommands(in: home).map(\.name) == ["home"])
        // agentmeister постарше отдает только число
        state.hostRun = try JSONDecoder().decode(AppState.HostRun.self, from: Data(#"{"running":true,"commands":3}"#.utf8))
        #expect(state.hostCommands(in: "/tmp/p").isEmpty)
    }
}
