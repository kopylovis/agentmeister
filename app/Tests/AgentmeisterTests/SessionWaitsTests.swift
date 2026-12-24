import AppKit
import Testing
@testable import Agentmeister

private let ru = L("ru"), en = L("en")

/// Полдень этого дня на часах теста.
private func noon() throws -> Date { try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())) }

private func waits(_ o: Any, now: Date) throws -> SessionSignals.Waits? {
    SessionSignals.parse(try JSONSerialization.data(withJSONObject: ["waits": o]), now: now).waits
}

@MainActor private func tab() -> TerminalTab {
    _ = NSApplication.shared
    var spec = LaunchSpec(projectName: "test", projectPath: "/tmp", demoScreen: "/dev/null")
    spec.resumeId = "5f0c7a52-3b1e-4c4e-9b5a-2d9f1c0e7a11"
    let tab = TerminalTab(spec: spec)
    tab.status = "idle"
    return tab
}

struct SessionWaitsTests {
    @Test func theNearestRunIsShown() throws {
        let now = try noon(), at = now.timeIntervalSince1970, hour = 3600.0
        let found = try #require(try waits(["at": at - 600, "tasks": [["type": "shell", "name": "make"]], "crons": [
            ["name": "почта", "times": [at - 60, at + 3 * hour], "recurring": true],
            // время разового вышло минуту назад: Claude Code мог быть занят
            ["name": "сборка", "times": [at - 60], "recurring": false],
        ]], now: now))
        #expect(found.tasks == [.init(kind: .shell, name: "make")])
        #expect(found.wakeups == [.init(name: "сборка", next: now.addingTimeInterval(-60)),
                                  .init(name: "почта", next: now.addingTimeInterval(3 * hour), recurring: true)])
        #expect(found.wakeups[1].title(ru, now: now) == "проснется около 15:00: почта" && found.wakeups[1].phrase(en, now: now).hasPrefix("about "))
        // все сроки прошли
        #expect(try waits(["at": at - 9999, "crons": [["times": [at - 9000], "recurring": true], ["times": [at - 301], "recurring": false]]], now: now) == nil)
    }

    @Test func wordsAreTheSameAsInTheTerminal() throws {
        let now = try noon()
        var found = SessionSignals.Waits(at: now, tasks: [.init(kind: .shell)])
        #expect(found.words(ru, now: now) == "ждет 1 команду" && found.words(en, now: now) == "waits for 1 command")
        found.tasks += [.init(kind: .shell), .init(kind: .subagent), .init(kind: .teammate), .init(kind: .monitor)]
        found.wakeups = [.init(next: now.addingTimeInterval(2.5 * 3600))]
        #expect(found.words(ru, now: now) == "ждет 2 команды, 2 агентов и 1 наблюдение, проснется в 14:30")
        found.tasks = []
        #expect(found.words(ru, now: now) == "проснется в 14:30")
    }

    /// Записи нет, она от старой версии или ее положил кто-то другой: вкладка как раньше, текст остается текстом.
    @Test func aRecordIsOnlyShown() throws {
        let now = try noon(), at = now.timeIntervalSince1970
        for bad in [5, [], ["at": "x"], ["at": at + 9999, "tasks": [["type": "shell"]]], ["at": at], ["at": at, "tasks": 5, "crons": [5, ["times": 5], ["times": ["x", 1e300, -1]]]],
                    ["at": at, "tasks": [["type": "rm"], ["type": 5]]]] as [Any] {
            #expect(try waits(bad, now: now) == nil, "\(bad)")
        }
        let many = try #require(try waits(["at": at, "tasks": Array(repeating: ["type": "task", "name": "a\u{202E}b\n" + String(repeating: "x", count: 500)], count: 200)], now: now))
        #expect(many.tasks.count == 50 && many.tasks[0].name.count == 80 && many.tasks[0].name.hasPrefix("a b x"))
    }
}

@MainActor @Test func aFreeTabShowsWhatItWaitsFor() {
    let tab = tab(), at = Date().addingTimeInterval(1)
    defer { tab.terminate() }
    let waits = SessionSignals.Waits(at: at, wakeups: [.init(name: "check", next: at.addingTimeInterval(600))])
    // запись прежнего процесса этой сессии
    tab.apply(SessionSignals(waits: .init(at: tab.startedAt.addingTimeInterval(-1), wakeups: waits.wakeups)))
    #expect(tab.waits == nil && !SubtaskRow.waits(tab))
    #expect(!tab.apply(SessionSignals(waits: waits)))
    #expect(tab.pendingWaits == waits && SubtaskRow.waits(tab) && !tab.needsYou)
    // агент снова работает: вкладка показывает это, а расписание живо
    tab.status = "busy"
    #expect(tab.pendingWaits == nil && SubtaskRow.waits(tab))
    tab.status = "idle"
    // ход оборвался: это важнее
    tab.apply(SessionSignals(failure: .init(at: at, kind: .server, code: "server_error"), waits: waits))
    #expect(tab.pendingWaits == nil && tab.shownStatus == "failed")
    tab.apply(SessionSignals())
    #expect(tab.waits == nil && tab.pendingWaits == nil)
    // новый процесс начинает без расписаний прежнего
    tab.waits = waits
    tab.start()
    #expect(tab.waits == nil)
    tab.status = "idle"
    // команды и агенты есть в ряду и так: второй раз их не показываем
    tab.waits = .init(at: at, tasks: [.init(kind: .shell, name: "make"), .init(kind: .subagent)])
    #expect(!SubtaskRow.waits(tab) && RunningWork(tab).isEmpty && tab.pendingWaits != nil)
}

@MainActor @Test func theQuestionNamesSchedules() throws {
    let tab = tab(), now = Date(), noon = try noon()
    defer { tab.terminate() }
    tab.waits = .init(at: now, tasks: [.init(kind: .monitor, name: "server logs")], wakeups: [.init(name: "check the build", next: noon.addingTimeInterval(2.5 * 3600))])
    let work = RunningWork(tab)
    #expect(!work.isEmpty)
    let time = SessionSignals.clock(noon.addingTimeInterval(2.5 * 3600), ru)
    #expect(work.text(ru) == "Ждет в фоне: server logs. По расписанию: в \(time) (check the build).")
    var asked: [Question] = []
    let was = TerminalTab.confirm
    defer { TerminalTab.confirm = was }
    TerminalTab.confirm = { asked.append($0); return false }
    #expect(!AppDelegate.confirmClose(tab, work))
    #expect(asked.first?.text.contains("check the build") == true)
    let restart = Question(.restart, tab: tab, proxy: nil, work: work, l: ru).text
    #expect(restart.contains("check the build") && restart.contains("разовые могут пропасть"))
    // новая сессия начинается без них
    #expect(!Question(.fresh, tab: tab, proxy: nil, work: work, l: ru).text.contains("могут пропасть"))
    #expect(!Question(.restart, tab: tab, proxy: nil, work: RunningWork(), l: ru).text.contains("расписания"))
    #expect(Question.several([("A", work), ("B", RunningWork())], ru).text.contains("разовые могут пропасть"))
}

@Test func aMovedScheduleIsNotAskedAboutTwice() {
    let at = Date()
    let work = RunningWork(wakeups: [.init(name: "check", next: at, recurring: true)])
    var asked = 0
    #expect(RunningWork.agreed(to: work, now: { RunningWork(wakeups: [.init(name: "check", next: at.addingTimeInterval(300), recurring: true)]) }) { _ in asked += 1; return true })
    #expect(asked == 1)
    #expect(RunningWork.agreed(to: work, now: { RunningWork(wakeups: work.wakeups + [.init(name: "mail", next: at)]) }) { _ in asked += 1; return true })
    #expect(asked == 3)
    #expect(RunningWork(all: [work, RunningWork(answering: true, commands: ["make"])]) == RunningWork(answering: true, commands: ["make"], wakeups: work.wakeups))
}

// MARK: телефон и другой Mac

@Test func thePhoneSeesAFreeTabThatWaits() throws {
    var tab = RemoteTab(id: "5F0C7A52-3B1E-4C4E-9B5A-2D9F1C0E7A11", title: "Вебхуки", project: "ledger", agent: "claude", status: "idle", direct: false, strict: true, readOnly: false)
    #expect(tab.json["waits"] == nil)
    tab.waits = .init(text: "ждет 1 команду, проснется в 14:30", next: 200)
    #expect(tab.json["status"] as? String == "idle" && RemoteTab(wire: tab.json)?.waits == tab.waits)
    #expect(RemoteTab(wire: tab.json.merging(["waits": 5]) { $1 })?.waits == nil)

    var turns = RemoteTurns(), now = Date(timeIntervalSince1970: 1000), events: [RemotePushEvent] = []
    for status in ["busy", "idle", "idle"] {
        tab.status = status
        events = turns.step([tab], asked: [], now: now, l: ru) { _ in "ответ" }
        now += 30
    }
    let event = try #require(events.first)
    // телефон показывает свой заголовок, поэтому об ожидании говорит текст
    #expect(event.kind == "done" && event.json["text"] as? String == "Ход закончен, ждет 1 команду, проснется в 14:30. ответ" && event.json["waits"] == nil)
    // другой Mac пишет заголовок сам, а старый не знает waits и видит обычный ответ
    #expect(event.alert["text"] as? String == "ответ" && event.alert["waits"] as? String == tab.waits?.text)
    let alert = try #require(RemoteMacAlert(event.alert))
    #expect(alert.waits == tab.waits?.text && alert.took == 30)
    var plain = event.alert
    plain["waits"] = nil
    #expect(RemoteMacAlert(plain)?.waits == nil)
}
