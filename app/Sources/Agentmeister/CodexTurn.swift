import Foundation

/// Идет ли ход Codex. Реестра сессий, как у Claude Code, у него нет, но начало и конец каждого хода он пишет в rollout
/// треда: task_started, task_complete, turn_aborted. Файл читается дальше с прошлого места, а не заново.
struct CodexTurn: Equatable, Sendable {
    var path: String
    var offset: UInt64 = 0
    /// Когда начался идущий ход. nil: ход кончился или его еще не было.
    var since: Date?

    /// То же после записей, которые появились с прошлого раза.
    func next() -> CodexTurn {
        var out = self
        // файл стал короче: это уже другая запись
        if let size = TranscriptLines.size(path), size < offset { out = CodexTurn(path: path) }
        var turn = out
        turn.offset = TranscriptLines.read(path, from: out.offset) { turn.take($0) }
        return turn
    }

    mutating func take(_ line: Data) {
        // вид записи стоит в начале строки, а сами строки с картинками бывают в мегабайты
        let head = Data(line.prefix(512))
        guard TranscriptBytes.contains(head, "\"task_started\"") || TranscriptBytes.contains(head, "\"task_complete\"")
                || TranscriptBytes.contains(head, "\"turn_aborted\""),
              let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any], row["type"] as? String == "event_msg",
              let kind = (row["payload"] as? [String: Any])?["type"] as? String else { return }
        switch kind {
        case "task_started": since = (row["timestamp"] as? String).flatMap(Self.time) ?? .distantPast
        case "task_complete", "turn_aborted": since = nil
        default: break
        }
    }

    private static func time(_ stamp: String) -> Date? {
        try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(stamp)
    }

    /// Статус вкладки теми же словами, что у Claude Code. screen: живой экран, startedAt: когда запущен процесс вкладки.
    static func status(_ turn: CodexTurn?, screen: [String], startedAt: Date) -> String? {
        // вопрос, в том числе свернутый над полем ввода: агент может работать дальше, но ждет ответа
        if CodexInteraction.read(screen) != nil { return "waiting" }
        if let turn {
            // ход до запуска процесса оборвался вместе с прежним, конца у него в файле нет
            return turn.since.map { $0 > startedAt.addingTimeInterval(-2) } == true ? "busy" : "idle"
        }
        // тред вкладки узнается не сразу (trackCodexThreads), до этого о работе говорит экран
        if screen.contains(where: { $0.contains("to interrupt)") }) { return "busy" }
        return RemoteInput.composerStart(screen, agent: "codex") < screen.count ? "idle" : nil
    }
}

extension TerminalTab {
    /// Набранное сейчас ушло бы в вопрос агента, а не в поле ввода.
    var questionTakesInput: Bool { status == "waiting" && !questionQueued }

    /// Строки живого экрана, даже если его прокрутили вверх.
    var liveLines: [String] {
        guard let shown = view.terminalContentSnapshot(region: .viewport) else { return [] }
        let top = shown.liveTopRow
        return RemoteInput.screenLines(view.terminalContentSnapshot(region: .rows(top..<(top + shown.dimensions.rows)))?.rows ?? [])
    }

    func applyCodex(_ turn: CodexTurn?, screen: [String]) {
        codexTurn = turn
        questionQueued = CodexInteraction.read(screen)?.expanded == false
        // о вопросе звенит сам Codex (LaunchSpec.codexQuestionFlags), второй звук не нужен
        let now = CodexTurn.status(turn, screen: screen, startedAt: startedAt)
        if status != now { status = now }
    }
}

extension Workspace {
    /// Статус вкладок Codex: идет ход, ждет ответа или свободна. Зовется раз в секунду, смотрит раз в 2 секунды.
    func trackCodexTurns() {
        let tabs = tabs.filter { $0.running && $0.spec.codexSession }
        guard !tabs.isEmpty, !codexTurnsReading, Date().timeIntervalSince(codexTurnsAt) >= 2 else { return }
        codexTurnsAt = Date()
        codexTurnsReading = true
        let asks = tabs.map { (id: $0.id, sid: $0.sessionId, pid: $0.shellPid, turn: $0.codexTurn) }
        Task {
            let turns = await Task.detached(priority: .utility) {
                asks.map { ask -> CodexTurn? in
                    guard let path = ask.sid.flatMap(SessionContext.codexFile) else { return nil }
                    return (ask.turn.flatMap { $0.path == path ? $0 : nil } ?? CodexTurn(path: path)).next()
                }
            }.value
            codexTurnsReading = false
            for (ask, turn) in zip(asks, turns) {
                // пока читали, вкладку закрыли, перезапустили или она перешла на другой тред
                guard let tab = self.tabs.first(where: { $0.id == ask.id }), tab.running, tab.shellPid == ask.pid,
                      tab.sessionId == ask.sid else { continue }
                tab.applyCodex(turn, screen: tab.liveLines)
            }
            updateDockAttention()
        }
    }
}
