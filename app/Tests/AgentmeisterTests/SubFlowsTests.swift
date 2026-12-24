import Foundation
import Testing
@testable import Agentmeister

/// Папка сессии с workflow, как ее пишет Claude Code. Настоящую сессию тесты не трогают.
final class FakeSession {
    let folder: String
    private let fm = FileManager.default
    let now = Date()

    init() throws {
        folder = NSTemporaryDirectory() + "flows-" + UUID().uuidString
        try fm.createDirectory(atPath: folder + "/subagents/workflows", withIntermediateDirectories: true)
    }

    deinit { try? fm.removeItem(atPath: folder) }

    func dir(_ run: String) -> String { folder + "/subagents/workflows/" + run }
    func journal(_ run: String) -> String { dir(run) + "/journal.jsonl" }

    static func line(_ o: [String: Any]) -> String {
        String(decoding: try! JSONSerialization.data(withJSONObject: o, options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self) + "\n"
    }

    static func started(_ id: String, _ label: String, _ phase: String?) -> String {
        var o: [String: Any] = ["type": "started", "key": "v2:" + id, "agentId": id, "label": label]
        if let phase { o["phase"] = phase }
        return line(o)
    }

    /// Порядок ключей как у Claude Code: тип и id в начале строки, ответ любой длины после них.
    static func result(_ id: String, size: Int = 10) -> String {
        #"{"type":"result","key":"v2:\#(id)","agentId":"\#(id)","result":{"text":"\#(String(repeating: "x", count: size))"}}"# + "\n"
    }

    static func failed(_ id: String) -> String { #"{"type":"failed","key":"v2:\#(id)","agentId":"\#(id)"}"# + "\n" }

    func touch(_ path: String, created: Double? = nil, _ ago: Double) throws {
        if let created { try fm.setAttributes([.creationDate: now.addingTimeInterval(-created)], ofItemAtPath: path) }
        try fm.setAttributes([.modificationDate: now.addingTimeInterval(-ago)], ofItemAtPath: path)
    }

    /// agents: id, сколько секунд назад начал и когда писал последний раз.
    func run(_ id: String, name: String, _ journal: String, agents: [(id: String, began: Double, wrote: Double)], quiet: Double = 0) throws {
        try fm.createDirectory(atPath: dir(id), withIntermediateDirectories: true)
        try fm.createDirectory(atPath: folder + "/workflows/scripts", withIntermediateDirectories: true)
        try Data().write(to: URL(fileURLWithPath: folder + "/workflows/scripts/\(name)-\(id).js"))
        try Data(journal.utf8).write(to: URL(fileURLWithPath: self.journal(id)))
        for a in agents {
            let file = dir(id) + "/agent-\(a.id).jsonl"
            try Data(#"{"type":"user","message":{"role":"user","content":"do it"}}"#.utf8).write(to: URL(fileURLWithPath: file))
            try touch(file, created: a.began, a.wrote)
        }
        try touch(self.journal(id), created: agents.map(\.began).max(), quiet)
        try touch(dir(id), quiet)
    }

    func end(_ id: String, name: String, _ status: String, ago: Double, began: Double? = nil) throws {
        let file = folder + "/workflows/\(id).json"
        var o: [String: Any] = ["runId": id, "workflowName": name, "status": status, "result": ["ok": true]]
        if let began { o["startTime"] = Int((now.timeIntervalSince1970 - began) * 1000) }
        try Data(Self.line(o).utf8).write(to: URL(fileURLWithPath: file))
        try touch(file, ago)
        try touch(dir(id), ago + 1)
    }

    func append(_ run: String, _ text: String) throws {
        let handle = try #require(FileHandle(forWritingAtPath: journal(run)))
        try handle.seekToEnd()
        try handle.write(contentsOf: Data(text.utf8))
        try handle.close()
    }

    func truncate(_ run: String) throws {
        let handle = try #require(FileHandle(forWritingAtPath: journal(run)))
        try handle.truncate(atOffset: 0)
        try handle.close()
    }

    func list(since: Date = .distantPast, now: Date? = nil) -> [SubFlow] { SubFlows.list(folder: folder, since: since, now: now ?? Date()) }
}

struct SubFlowsTests {
    @Test func runningWorkflowKeepsItsFinishedAgents() throws {
        let s = try FakeSession()
        try s.run("wf_1a-2b", name: "webhook-fixes",
                  FakeSession.line(["type": "launched"]) + FakeSession.started("a1", "build:retry", "Build") + FakeSession.started("a2", "build:docs", "Build")
                      + FakeSession.result("a2", size: 200_000) + FakeSession.started("a3", "check:docs", "Check") + FakeSession.started("a4", "check:x", "Check")
                      + FakeSession.failed("a4") + FakeSession.started("a5", "build:late", "Build"),
                  agents: [("a1", 3320, 5), ("a2", 3320, 830), ("a3", 840, 3), ("a4", 800, 700), ("a5", 80, 1)])
        let flow = try #require(s.list().first)
        #expect(flow.id == "wf_1a-2b" && flow.name == "webhook-fixes" && flow.state == .running)
        #expect(flow.agents.map(\.id) == ["a1", "a2", "a3", "a4", "a5"] && flow.agents.allSatisfy { $0.type == "webhook-fixes" && $0.flow == "wf_1a-2b" })
        // ответ агента длиннее, чем читается от строки, а упавший тоже закончил
        #expect(flow.done == 2 && flow.working == 3 && flow.agents[3].failed && !flow.agents[3].stopped)
        #expect(abs(flow.started.timeIntervalSinceNow + 3320) < 30)

        let card = FlowCard(flow, l: L("ru"))
        #expect(card.groups.map(\.phase) == ["Build", "Check"] && card.groups[0].rows.map(\.title) == ["build:retry", "build:docs", "build:late"])
        #expect(card.groups[0].rows.map(\.note) == ["55 мин", "готов за 41 мин", "1 мин"] && card.groups[1].rows.map(\.note)[1] == "не закончил")
        #expect(card.time == "идет 55 мин" && card.count(L("ru")) == "2 из 5" && card.count(L("en")) == "2 of 5" && card.share == 0.4)
    }

    /// Журнал растет на мегабайты, а опрос идет раз в три секунды: прочитанное не перечитывается.
    @Test func journalIsReadFromWhereItStopped() throws {
        let s = try FakeSession(), run = "wf_offset"
        try s.run(run, name: "n", FakeSession.started("a1", "first", "Build"), agents: [("a1", 10, 0)])
        #expect(s.list().first?.agents.map(\.description) == ["first"])
        // начало файла изменили на месте: новое чтение этого не видит, значит оно идет с конца прошлого
        let handle = try #require(FileHandle(forUpdatingAtPath: s.journal(run)))
        try handle.write(contentsOf: Data(FakeSession.started("a1", "FIRST", "Build").utf8))
        try handle.close()
        // строка дописана не до конца
        let next = FakeSession.started("a2", "second", "Build")
        try s.append(run, String(next.prefix(40)))
        #expect(s.list().first?.agents.map(\.description) == ["first"])
        try s.append(run, String(next.dropFirst(40)) + FakeSession.result("a1"))
        let flow = try #require(s.list().first)
        #expect(flow.agents.map(\.description) == ["first", "second"] && flow.done == 1)
        // файл стал короче: это другой журнал, читаем с начала
        try s.truncate(run)
        #expect(s.list().first?.agents.isEmpty == true)
        try s.append(run, FakeSession.started("b1", "again", nil))
        #expect(s.list().first?.agents.map(\.description) == ["again"])
    }

    @Test func finishedWorkflowLeavesByTheSetting() throws {
        let s = try FakeSession()
        let journal = FakeSession.started("a1", "one", "A") + FakeSession.result("a1") + FakeSession.started("a2", "two", "A")
        for (run, status, state) in [("wf_ok", "completed", SubFlow.State.done), ("wf_kill", "killed", .stopped), ("wf_err", "error", .failed)] {
            try s.run(run, name: "script", status == "completed" ? journal + FakeSession.result("a2") : journal, agents: [("a1", 900, 700), ("a2", 700, 100)], quiet: 100)
            try s.end(run, name: "named", status, ago: 90)
            let flow = try #require(s.list().first { $0.id == run })
            #expect(flow.state == state && flow.name == "named" && flow.working == 0 && flow.agents.count == 2)
            // недоделанный агент остановлен вместе с workflow, а не идет вечно
            #expect(flow.agents[1].stopped == (state != .done))
        }
        let minutes = Double(SubAgentPrefs.keepMinutes)
        #expect(s.list(now: Date().addingTimeInterval(minutes * 60 - 120)).count == 3)
        #expect(s.list(now: Date().addingTimeInterval(minutes * 60)).isEmpty)
        SubAgents.hide("wf_ok")
        #expect(Set(s.list().map(\.id)) == ["wf_kill", "wf_err"])
    }

    /// Итог пишет только живая сессия. Без него workflow остановлен, если процесс сессии с тех пор сменился.
    @Test func workflowOfAnEndedSessionIsStopped() throws {
        let s = try FakeSession()
        try s.run("wf_1", name: "n", FakeSession.started("a1", "one", "A"), agents: [("a1", 600, 300)], quiet: 300)
        #expect(s.list(since: s.now.addingTimeInterval(-1000)).first?.state == .running)
        let ended = try #require(s.list(since: s.now.addingTimeInterval(-60)).first)
        #expect(ended.state == .stopped && ended.working == 0 && ended.agents[0].stopped)
        // вкладка закрыла сессию
        #expect(s.list(since: .distantFuture).first?.state == .stopped)
        // агент ждет сброса лимита или разрешения часами: это еще работа. Больше суток тишины уже нет
        #expect(s.list(now: s.now.addingTimeInterval(10 * 3600)).first?.state == .running)
        #expect(s.list(now: s.now.addingTimeInterval(30 * 3600)).isEmpty)
    }

    /// resumeFromRunId пишет в ту же папку, где уже лежит итог прошлого раза.
    @Test func resumedWorkflowRunsAgain() throws {
        let s = try FakeSession()
        try s.run("wf_1", name: "n", FakeSession.started("a1", "one", "A") + FakeSession.result("a1") + FakeSession.started("a2", "two", "A")
                    + FakeSession.line(["type": "launched"]) + FakeSession.started("a3", "two", "A"),
                  agents: [("a1", 900, 700), ("a2", 700, 200), ("a3", 50, 1)])
        try s.end("wf_1", name: "n", "killed", ago: 190)
        try s.touch(s.dir("wf_1"), 1)
        let flow = try #require(s.list().first)
        #expect(flow.state == .running && flow.agents.map(\.id) == ["a1", "a3"] && flow.done == 1)
        #expect(abs(flow.started.timeIntervalSinceNow + 50) < 30)
    }

    /// Упавший запуск убрали крестиком и продолжили: его новый конец снова виден, а время считается от продолжения.
    @Test func resumedWorkflowEndsInTheRowAgain() throws {
        let s = try FakeSession(), run = "wf_hidden-then-resumed"
        try s.run(run, name: "n", FakeSession.started("a1", "one", "A"), agents: [("a1", 9000, 8000)], quiet: 200)
        try s.end(run, name: "n", "killed", ago: 200, began: 9000)
        #expect(s.list().first?.state == .stopped)
        SubAgents.hide(run)
        #expect(s.list().isEmpty)
        try s.append(run, FakeSession.line(["type": "launched"]) + FakeSession.started("a2", "one", "A"))
        let file = s.dir(run) + "/agent-a2.jsonl"
        try Data("{}".utf8).write(to: URL(fileURLWithPath: file))
        try s.touch(file, created: 120, 5)
        #expect(s.list().first?.state == .running)
        try s.append(run, FakeSession.result("a2"))
        try s.end(run, name: "n", "completed", ago: 0, began: 120)
        let ended = try #require(s.list().first)
        #expect(ended.state == .done && FlowCard(ended, l: L("ru")).time == "закончен за 2 мин")
        // начало позже конца не показываем
        try s.end(run, name: "n", "completed", ago: 1, began: -5000)
        #expect(abs(try #require(s.list().first).started.timeIntervalSinceNow + 9000) < 30)
    }

    /// Пауза из-за лимита: агенты ждут его сброса, и из списка они не пропадают.
    @Test func pausedWorkflowKeepsItsAgents() throws {
        let s = try FakeSession()
        try s.run("wf_1", name: "n", FakeSession.started("a1", "one", "A") + FakeSession.result("a1") + FakeSession.started("a2", "two", "A"),
                  agents: [("a1", 900, 700), ("a2", 700, 200)], quiet: 200)
        try s.end("wf_1", name: "n", "paused", ago: 190)
        let flow = try #require(s.list().first)
        #expect(flow.state == .running && flow.agents.map(\.id) == ["a1", "a2"] && flow.working == 1)
    }

    /// Папку сессии пишет сама сессия в песочнице: ссылка в ней могла бы показать файл, который песочница закрыла.
    @Test func linksInsideTheSessionAreNotFollowed() throws {
        let s = try FakeSession(), fm = FileManager.default
        try s.run("wf_1", name: "n", FakeSession.started("a1", "one", "A"), agents: [("a1", 10, 0)])
        try fm.moveItem(atPath: s.dir("wf_1"), toPath: s.folder + "/real")
        try fm.createSymbolicLink(atPath: s.dir("wf_1"), withDestinationPath: s.folder + "/real")
        #expect(s.list().isEmpty)
        #expect(SubAgents.transcript(s.dir("wf_1") + "/agent-a1.jsonl").prompt.isEmpty)

        try s.run("wf_2", name: "n", FakeSession.started("a1", "one", "A"), agents: [("a1", 10, 0)])
        #expect(SubAgents.transcript(s.dir("wf_2") + "/agent-a1.jsonl").prompt == "do it")
        try fm.moveItem(atPath: s.journal("wf_2"), toPath: s.folder + "/journal")
        try fm.createSymbolicLink(atPath: s.journal("wf_2"), withDestinationPath: s.folder + "/journal")
        #expect(s.list().first?.agents.isEmpty == true)
        // канал вместо файла не должен повесить опрос
        #expect(mkfifo(s.folder + "/subagents/agent-pipe.jsonl", 0o600) == 0)
        #expect(SessionFiles.open(s.folder + "/subagents/agent-pipe.jsonl") == nil)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: s.folder + "/subagents/agent-odd.jsonl"))
        #expect(mkfifo(s.folder + "/subagents/agent-odd.meta.json", 0o600) == 0)
        #expect(SubAgents.list(folder: s.folder).contains { $0.description == "odd" })
        // сама папка ~/.claude за ссылкой бывает, это выбор человека
        let link = s.folder + "-link"
        try fm.createSymbolicLink(atPath: link, withDestinationPath: s.folder)
        defer { try? fm.removeItem(atPath: link) }
        #expect(SubAgents.transcript(link + "/subagents/workflows/wf_2/agent-a1.jsonl").prompt.isEmpty)
        try fm.createDirectory(atPath: s.folder + "/in/sid/subagents", withIntermediateDirectories: true)
        try Data(#"{"type":"user","message":{"role":"user","content":"hi"}}"#.utf8).write(to: URL(fileURLWithPath: s.folder + "/in/sid/subagents/agent-x.jsonl"))
        #expect(SubAgents.transcript(link + "/in/sid/subagents/agent-x.jsonl").prompt == "hi")
    }

    @Test func textAndCountsAreBounded() throws {
        let s = try FakeSession()
        let long = "a\nb\u{1b}[31m" + String(repeating: "z", count: 5000)
        var journal = FakeSession.started("ok", long, long) + FakeSession.started("../../../x", "bad", nil) + "not json\n[1]\n" + #"{"type":"started"}"# + "\n"
        journal += (0..<1200).map { FakeSession.started("n\($0)", "x", nil) }.joined()
        try s.run("wf_1", name: "n", journal, agents: [])
        let flow = try #require(s.list().first)
        #expect(flow.agents.count == SubFlows.maxAgents && !flow.agents.contains { $0.description == "bad" })
        let label = flow.agents[0].description
        #expect(label.count == 160 && label.hasPrefix("a b[31mz") && flow.agents[0].phase?.count == 80)
        try FileManager.default.createDirectory(atPath: s.dir("wf_a b"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: s.dir("other"), withIntermediateDirectories: true)
        #expect(s.list().count == 1)
    }

    /// Больше восьми идущих агентов ряд обрезал, и счет с вопросом перед закрытием врали.
    @Test func runningAgentsAreNeverCutOff() throws {
        let s = try FakeSession()
        for i in 0..<14 {
            let file = s.folder + "/subagents/agent-r\(i)"
            try Data("{}".utf8).write(to: URL(fileURLWithPath: file + ".jsonl"))
            try Data(#"{"description":"d\#(i)","finished":\#(i >= 11)}"#.utf8).write(to: URL(fileURLWithPath: file + ".meta.json"))
        }
        let agents = SubAgents.list(folder: s.folder)
        #expect(agents.count == 11 && agents.allSatisfy { !$0.finished })
        #expect(SubAgents.fit(Array(1...12), limit: 5) { $0 > 9 } == [1, 2, 10, 11, 12])
    }
}

/// Запуск с агентами: done сначала закончивших, потом working идущих.
private func flow(_ id: String, _ name: String, _ state: SubFlow.State = .running, done: Int, working: Int, now: Date = Date()) -> SubFlow {
    let agents = (0..<(done + working)).map { i in
        SubAgent(id: "\(id)-\(i)", description: "build:\(i)", type: name, file: "", modified: now.addingTimeInterval(i < done ? Double(i - done) * 60 : 0),
                 finished: i < done, flow: id, phase: i % 2 == 0 ? "Build" : "Check", started: now.addingTimeInterval(-7200))
    }
    return SubFlow(id: id, name: name, state: state, started: now.addingTimeInterval(-7200), at: now, agents: agents)
}

struct RemoteFlowsTests {
    @Test func agentsAreCutButTheCountsAreTrue() throws {
        let now = Date()
        let plain = [SubAgent(id: "p1", description: "Explore", type: "Explore", file: "", modified: now, finished: false)]
        let sent = RemoteSubtasks.of(children: [], agents: plain, flows: [flow("wf_1", "big", done: 300, working: 6, now: now), flow("wf_2", "old", .failed, done: 2, working: 0, now: now)], shells: [])
        #expect(sent.agents.count == RemoteSubtasks.maxAgents && sent.size < 16_000)
        #expect(sent.agents.filter { !$0.done }.count == 7 && sent.agents[0].id == "p1" && sent.agents.suffix(2).allSatisfy { $0.flow == "wf_2" })
        // из закончивших остались последние
        #expect(sent.agents.contains { $0.id == "wf_1-299" } && !sent.agents.contains { $0.id == "wf_1-0" })
        #expect(sent.flows.map(\.id) == ["wf_1", "wf_2"] && sent.flows[0].done == 300 && sent.flows[0].total == 306 && sent.flows[0].state == .running)
        #expect(sent.flows[0].at == Int(now.timeIntervalSince1970 - 7200) && sent.flows[1].at == Int(now.timeIntervalSince1970))
        let json = try #require((sent.json["agents"] as? [[String: Any]])?.first { $0["id"] as? String == "wf_1-299" })
        #expect(json["type"] as? String == "big" && json["flow"] as? String == "wf_1" && json["phase"] is String && json["text"] is String)
        #expect(try JSONSerialization.data(withJSONObject: sent.json).count < 20_000)
        #expect(RemoteSubtasks(wire: sent.json) == sent)
    }

    /// Окно другого Mac: агенты workflow стоят в его списке, а не отдельными чипами.
    @Test func remoteWindowGroupsThem() throws {
        let sent = RemoteSubtasks.of(children: [], agents: [], flows: [flow("wf_1", "big", done: 3, working: 2), flow("wf_2", "old", .stopped, done: 1, working: 0)], shells: [])
        #expect(RemoteSubtask.all(sent).map(\.id) == ["wf_2"] && RemoteSubtask.all(sent)[0].state == "failed")
        let card = FlowCard(sent.flows[0], agents: sent.agents, l: L("ru"))
        #expect(card.time == "идет 2 ч 0 мин" && card.count(L("ru")) == "3 из 5" && card.rows.count == 5 && Set(card.groups.map(\.phase)) == ["Build", "Check"])
        // закончившийся назван тем же словом, что на телефоне
        #expect(FlowCard(.init(id: "w", name: "n", done: 1, total: 1, at: 1, state: .done), agents: [], l: L("ru")).time == "закончен")
        // агент без самого workflow остается обычным
        #expect(RemoteSubtask.all(RemoteSubtasks(agents: sent.agents.filter { $0.flow == "wf_1" })).count == 5)
        let detail = RemoteSubtasks.agentDetail(flow("wf_1", "big", done: 0, working: 1).agents[0], transcript: .init())
        #expect(detail["flow"] as? String == "wf_1" && detail["phase"] as? String == "Build" && RemoteSubtaskDetail(wire: detail)?.flow == "wf_1")
    }

    /// Телефон и другой Mac показывают присланный порядок как есть и опрашивают каждые две секунды: ни запись в переписке, ни
    /// конец агента не должны переставлять строки и сами workflow.
    @Test func sentOrderIsTheOrderOfTheWindow() {
        let now = Date()
        func agent(_ id: String, _ phase: String?, finished: Bool, wrote: Double) -> SubAgent {
            SubAgent(id: id, description: id, type: "n", file: "", modified: now.addingTimeInterval(-wrote), finished: finished, flow: "wf_b", phase: phase, started: now)
        }
        func run(_ id: String, _ state: SubFlow.State = .running, began: Double, wrote: Double, _ agents: [SubAgent] = []) -> SubFlow {
            SubFlow(id: id, name: id, state: state, started: now.addingTimeInterval(-began), at: now.addingTimeInterval(-wrote), agents: agents)
        }
        // каждый файл сразу после сборки проверяется, поэтому фазы идут вперемешку
        func sent(quick: Double, slow: Double, ended: Bool) -> RemoteSubtasks {
            let own = [agent("build-1", "Build", finished: true, wrote: 90), agent("check-1", "Check", finished: ended, wrote: slow), agent("build-2", "Build", finished: false, wrote: quick), agent("plan", nil, finished: true, wrote: 99)]
            let plain = [SubAgent(id: "old", description: "", type: "Explore", file: "", modified: now, finished: true), SubAgent(id: "live", description: "", type: "Explore", file: "", modified: now, finished: false)]
            return .of(children: [], agents: plain, flows: [run("wf_old", .done, began: 9000, wrote: 800), run("wf_b", began: 500, wrote: quick, own), run("wf_new", .failed, began: 8000, wrote: 100), run("wf_a", began: 900, wrote: slow)], shells: [])
        }
        let before = sent(quick: 1, slow: 40, ended: false), after = sent(quick: 60, slow: 2, ended: true)
        #expect(before.flows.map(\.id) == ["wf_a", "wf_b", "wf_new", "wf_old"] && after.flows.map(\.id) == before.flows.map(\.id))
        #expect(before.agents.map(\.id) == ["live", "old", "plan", "build-1", "build-2", "check-1"] && after.agents.map(\.id) == before.agents.map(\.id))
        let card = FlowCard(before.flows[1], agents: before.agents, l: L("en"))
        #expect(card.groups.map(\.phase) == ["", "Build", "Check"] && card.rows.map(\.id) == ["plan", "build-1", "build-2", "check-1"])
    }

    /// Состояние, которого эта версия не знает: телефон считает такой workflow идущим, окно тоже.
    @Test func unknownStateCountsAsRunning() throws {
        let got = try #require(RemoteSubtasks(wire: ["flows": [["id": "wf_1", "name": "n", "done": 1, "total": 2, "at": 5, "state": "paused"], ["id": "wf_2", "name": "n", "done": 1, "total": 2, "at": 5]]]))
        #expect(got.flows.map(\.state) == [.running, .running])
    }

    /// Вопрос в окне другого Mac: главный агент свободен, а с сессией остановится workflow. Параллельная задача идет дальше.
    @Test func questionForTheOtherMacCountsWhatStops() {
        var tab = RemoteTab(id: "1", title: "t", project: "p", agent: "claude", status: "idle", direct: false, strict: false, readOnly: false)
        #expect(tab.stops(L("ru")).isEmpty && !Question.remoteStrict(tab, L("ru")).text.contains("остановятся"))
        tab.ring = [.init(id: "agent-a", state: "running"), .init(id: "agent-b", state: "done"), .init(id: "shell-c", state: "running"), .init(id: UUID().uuidString, state: "running")]
        #expect(Question.remoteStrict(tab, L("ru")).text.hasPrefix("Фоновые агенты и команды остановятся: 2. "))
    }

    @Test func ringKeepsRunningAgents() {
        let ring = (0..<50).map { RemoteTab.RingItem(id: "\($0)", state: $0 < 45 ? "done" : "running") }
        let cut = RemoteTab.fit(ring, 40)
        #expect(cut.count == 40 && cut.suffix(5).allSatisfy { $0.state == "running" })
    }

    /// Агента workflow отдельно не остановить, и просьба не должна уйти в сессию.
    @MainActor
    @Test func workflowAgentIsWatchedNotStopped() async {
        let workspace = Workspace()
        let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null"))
        defer { tab.terminate() }
        workspace.tabs = [tab]
        tab.status = "idle"
        #expect(tab.free)
        tab.flows = [flow("wf_1", "review", done: 1, working: 2)]
        let shown = workspace.remoteTabs().first
        #expect(shown?.working == 2 && shown?.ring.map(\.state) == ["done", "running", "running"])
        #expect(await workspace.remoteSubtaskStop(tab.id.uuidString, kind: "agent", item: "wf_1-1") == .failure(.readOnly))
        #expect(await workspace.remoteSubtaskStop(tab.id.uuidString, kind: "agent", item: "wf_1-0") == .failure(.gone))
        // вкладка с workflow не свободна: сама не перезапустится и закроется только после вопроса
        #expect(!tab.free && tab.flowing && RunningWork(tab) == RunningWork(flows: [.init(id: "wf_1", name: "review", agents: 2)]))
        tab.flows = [flow("wf_1", "review", .done, done: 3, working: 0)]
        #expect(tab.free && RunningWork(tab).isEmpty)
    }
}
