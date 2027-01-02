import Foundation
import Testing
@testable import Agentmeister

private let started = Date(timeIntervalSince1970: 1_798_000_000)
private let prompt = ["• Done", "", "› Ask Codex to do anything", "  gpt-6.3 high · 80% left"]

private func event(_ kind: String, _ after: TimeInterval = 10) -> String {
    let stamp = started.addingTimeInterval(after).formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
    return #"{"timestamp":"\#(stamp)","ordinal":1,"type":"event_msg","payload":{"type":"\#(kind)","turn_id":"t"}}"# + "\n"
}

private func status(_ turn: CodexTurn?, _ screen: [String] = prompt) -> String? {
    CodexTurn.status(turn, screen: screen, startedAt: started)
}

@Test func codexTurnFollowsTheRollout() throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("rollout-\(UUID().uuidString).jsonl")
    defer { try? FileManager.default.removeItem(at: file) }
    func add(_ text: String) throws {
        let old = (try? Data(contentsOf: file)) ?? Data()
        try (old + Data(text.utf8)).write(to: file)
    }
    var turn = CodexTurn(path: file.path)
    try add(#"{"type":"session_meta","payload":{"id":"x"}}"# + "\n")
    turn = turn.next()
    #expect(status(turn) == "idle")
    try add(event("task_started"))
    turn = turn.next()
    #expect(status(turn) == "busy")
    // недописанная строка дочитывается в следующий раз
    let end = event("task_complete", 20)
    try add(String(end.prefix(60)))
    turn = turn.next()
    #expect(status(turn) == "busy")
    try add(String(end.dropFirst(60)))
    turn = turn.next()
    #expect(status(turn) == "idle")
    try add(event("task_started", 30) + event("turn_aborted", 40))
    turn = turn.next()
    #expect(status(turn) == "idle")
    // слова о ходе в самой переписке ход не начинают
    try add(#"{"type":"response_item","payload":{"type":"message","text":"\"task_started\""}}"# + "\n")
    turn = turn.next()
    #expect(status(turn) == "idle")
    // файл заменили на более короткий
    try Data(event("task_started").utf8).write(to: file)
    turn = turn.next()
    #expect(status(turn) == "busy")
}

@Test func codexStatusComesFromTheTurnAndTheScreen() {
    var turn = CodexTurn(path: "x")
    turn.take(Data(event("task_started", -100).utf8))
    // ход прежнего процесса: конца у него нет, но он уже не идет
    #expect(status(turn) == "idle")
    turn.take(Data(event("task_started").utf8))
    #expect(status(turn) == "busy")
    let approval = ["Would you like to run the following command?", "$ git push", "› 1. Yes, proceed", "  2. No", "Press enter to confirm or esc to cancel"]
    #expect(status(turn, approval) == "waiting")
    // вопрос свернут над полем, агент работает дальше
    let queued = ["• Queued follow-up inputs", "? 1 question", "⇧← to answer", "› draft"]
    #expect(status(turn, queued) == "waiting")
    #expect(!RemoteInput.dialogOpen(queued, agent: "codex", waiting: true))
    #expect(RemoteInput.dialogOpen(approval, agent: "codex", waiting: true))
    // тред вкладки еще не узнан
    #expect(status(nil) == "idle")
    #expect(status(nil, ["• Working (12s • esc to interrupt)"] + prompt) == "busy")
    #expect(status(nil, [""]) == nil)
}

@Test func codexReplyOfTheNewFormat() {
    let reply = Data(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage","content":[{"type":"Text","text":"Done, tests pass"}]}}}"#.utf8)
    #expect(SessionContext.codexReply(reply) == "Done, tests pass")
    let person = Data(#"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"UserMessage","content":[{"type":"text","text":"about \"AgentMessage\""}]}}}"#.utf8)
    #expect(SessionContext.codexReply(person) == nil)
}

@Test func aQuestionRightAfterTheTurnIsTold() {
    var turns = RemoteTurns()
    func step(_ status: String) -> [String] {
        let tab = RemoteTab(id: "t1", title: "Plan", project: "app", agent: "codex", status: status, direct: false, subscription: nil,
                            exit: nil, strict: false, readOnly: false)
        return turns.step([tab], asked: [], now: started, l: L("en")) { _ in "Implement this plan?" }.map(\.kind)
    }
    #expect(step("busy").isEmpty)
    #expect(step("idle").isEmpty)
    #expect(step("waiting") == ["waiting"])
    #expect(step("waiting").isEmpty)
    #expect(step("idle").isEmpty)
}
