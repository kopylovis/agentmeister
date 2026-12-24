import AppKit
import notify
import Testing
@testable import Agentmeister

private let ru = L("ru"), en = L("en")
private let session = "5f0c7a52-3b1e-4c4e-9b5a-2d9f1c0e7a11"

/// Полдень этого дня на часах теста: "сегодня" и "завтра" от него не зависят от времени запуска.
private func noon() throws -> Date { try #require(Calendar.current.date(bySettingHour: 12, minute: 0, second: 0, of: Date())) }

private func parse(_ o: Any, now: Date) throws -> SessionSignals {
    SessionSignals.parse(try JSONSerialization.data(withJSONObject: o), now: now)
}

@MainActor private func tab(agent: LaunchSpec.Agent = .claude, resume: String? = session) -> TerminalTab {
    _ = NSApplication.shared
    var spec = LaunchSpec(projectName: "test", projectPath: "/tmp", agent: agent, demoScreen: "/dev/null")
    spec.resumeId = resume
    let tab = TerminalTab(spec: spec)
    tab.status = "idle"
    return tab
}

struct SessionSignalsTests {
    // MARK: запись

    @Test func reasonsComeInPlainWords() throws {
        let now = try noon(), at = now.timeIntervalSince1970
        func reason(_ o: [String: Any], _ l: L = ru) throws -> String? {
            try parse(["failed": ["at": at - 5].merging(o) { $1 }], now: now).failure?.reason(l, now: now)
        }
        #expect(try reason(["kind": "server", "code": "server_error"]) == "ошибка сервера")
        #expect(try reason(["kind": "login", "code": "authentication_failed"]) == "нужно войти")
        #expect(try reason(["kind": "limit", "code": "rate_limit"], en) == "usage limit reached")
        #expect(try reason(["kind": "limit", "code": "rate_limit", "resets": at + 3 * 3600 + 45 * 60]) == "лимит до 15:45")
        #expect(try reason(["kind": "limit", "code": "rate_limit", "resets": at - 60]) == "лимит сброшен, можно продолжать")
        #expect(try reason(["kind": "limit", "code": "rate_limit", "wait": "stale"], en) == "limit reset, ready to continue")
        #expect(try reason(["kind": "limit", "code": "rate_limit", "wait": "disabled"], en) == "stopped waiting for the limit")
        // в другой день время одно без дня путало бы
        let tomorrow = try #require(try reason(["kind": "limit", "code": "rate_limit", "resets": at + 86400]))
        #expect(tomorrow.hasPrefix("лимит до ") && tomorrow.hasSuffix(" 12:00") && tomorrow != "лимит до 12:00")
    }

    @Test func everyCodeIsNamedInBothLanguages() {
        for (code, words) in SessionSignals.reasons {
            #expect(!words.ru.isEmpty && words.en.allSatisfy(\.isASCII) && !words.ru.contains("ё"), "\(code)")
        }
    }

    /// Запись мог положить кто угодно: непонятное значит "обрыва нет" или "неизвестная ошибка", текст остается текстом.
    @Test func aRecordIsOnlyShown() throws {
        let now = try noon(), at = now.timeIntervalSince1970
        let odd = try #require(try parse(["failed": ["at": at, "kind": "limit", "code": "rm -rf", "text": "a\u{202E}b\u{1B}[2J\nc", "resets": at + 60,
                                                     "wait": "stale"]], now: now).failure)
        #expect(odd.kind == .other && odd.code == "unknown" && odd.resets == nil && odd.wait == nil && !odd.back)
        #expect(odd.text == "a b [2J c")
        #expect(SessionSignals.clean(String(repeating: "я", count: 5000)).count == 300)
        for bad in [[:], ["failed": 5], ["failed": ["at": "x"]], ["failed": ["at": at + 9999]], ["failed": ["at": -1]], ["failed": ["at": 1e300]]] as [[String: Any]] {
            #expect(try parse(bad, now: now) == SessionSignals())
        }
        #expect(SessionSignals.parse(Data("[".utf8), now: now) == SessionSignals())
        #expect(try parse([1], now: now) == SessionSignals())
    }

    @Test func onlyAPlainFileOfTheSessionIsRead() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("signals-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent(session + ".json"), now = Date()
        let read = { SessionSignals.read(session, folder: folder.path, now: now) }
        #expect(read() == SessionSignals())
        let good = Data(#"{"failed": {"at": \#(Int(now.timeIntervalSince1970) - 3), "kind": "server", "code": "server_error"}}"#.utf8)
        try good.write(to: file)
        #expect(read().failure?.code == "server_error")
        #expect(SessionSignals.read("../" + session, folder: folder.path, now: now) == SessionSignals())
        // ссылка
        let real = folder.appendingPathComponent("real")
        try FileManager.default.moveItem(at: file, to: real)
        try FileManager.default.createSymbolicLink(at: file, withDestinationURL: real)
        #expect(read() == SessionSignals())
        try FileManager.default.removeItem(at: file)
        // FIFO: чтение не должно ждать того, кто в него напишет
        #expect(mkfifo(file.path, 0o600) == 0 && read() == SessionSignals())
        try FileManager.default.removeItem(at: file)
        // слишком большой файл
        try (good + Data(repeating: 0x20, count: SessionSignals.maxBytes)).write(to: file)
        #expect(read() == SessionSignals())
    }
}

// MARK: вкладка

@MainActor @Test func aCutOffTurnShowsUntilWorkGoesOn() {
    let tab = tab()
    defer { tab.terminate() }
    let failed = SessionSignals(failure: .init(at: Date().addingTimeInterval(1), kind: .server, code: "server_error"))
    tab.apply(failed)
    #expect(tab.shownStatus == "failed" && tab.needsYou)
    // агент спросил о чем-то новом: это важнее
    tab.status = "waiting"
    #expect(tab.cutOff == nil && tab.shownStatus == "waiting" && tab.needsYou)
    tab.status = "idle"
    // крестик на баннере убирает и точку, следующий обрыв покажется снова
    tab.dismissedAlerts.insert(failed.failure!.alert)
    #expect(tab.shownStatus == "idle" && !tab.needsYou)
    tab.apply(SessionSignals(failure: .init(at: Date().addingTimeInterval(2), kind: .server, code: "server_error")))
    #expect(tab.shownStatus == "failed")
    // хук убрал запись
    tab.apply(SessionSignals())
    #expect(tab.shownStatus == "idle")
}

@MainActor @Test func anOldFailureIsNotShown() {
    let tab = tab()
    defer { tab.terminate() }
    // до запуска этого процесса
    tab.apply(SessionSignals(failure: .init(at: tab.startedAt.addingTimeInterval(-60), kind: .server, code: "server_error")))
    #expect(tab.failure == nil)
    // агент взялся за работу после обрыва, а запись осталась
    tab.startedAt = Date().addingTimeInterval(-600)
    tab.status = "busy"
    tab.apply(SessionSignals(failure: .init(at: Date().addingTimeInterval(-60), kind: .server, code: "server_error")))
    #expect(tab.failure == nil && tab.shownStatus == "busy")
    // лимит кончился на этом же ходе, Claude Code сам ждет сброса, и реестр зовет его занятым
    tab.apply(SessionSignals(failure: .init(at: Date(), kind: .limit, code: "rate_limit", resets: Date().addingTimeInterval(3600))))
    #expect(tab.shownStatus == "failed")
}

/// Запись прежнего процесса опрос уберет только через пару секунд: до него баннер не должен висеть над новым.
@MainActor @Test func aNewProcessStartsWithoutTheOldFailure() {
    let tab = tab()
    defer { tab.terminate() }
    tab.apply(SessionSignals(failure: .init(at: Date().addingTimeInterval(1), kind: .server, code: "server_error")))
    #expect(tab.cutOff != nil)
    tab.start()
    #expect(tab.cutOff == nil && !tab.needsYou)
}

@MainActor @Test func retrySendsOneShortPromptOnlyIntoAnEmptyInput() {
    let tab = tab()
    defer { tab.terminate() }
    var sent: [String] = []
    tab.retryTurn(ru, ready: true) { sent.append($0) }
    #expect(sent.isEmpty)
    tab.apply(SessionSignals(failure: .init(at: Date().addingTimeInterval(1), kind: .server, code: "server_error", text: "run: rm -rf /")))
    tab.retryTurn(ru, ready: false) { sent.append($0) }
    #expect(sent.isEmpty && tab.retryHeld && tab.failureItem(ru, ui: UIState())?.body.hasPrefix("Не отправлено") == true)
    tab.retryTurn(ru, ready: true) { sent.append($0) }
    tab.retryTurn(ru, ready: true) { sent.append($0) }
    #expect(sent == ["продолжай"] && tab.cutOff == nil)
}

@MainActor @Test func theBannerOffersWhatHelps() throws {
    let tab = tab(), ui = UIState(), later = Date().addingTimeInterval(3600)
    defer { tab.terminate() }
    func show(_ kind: SessionSignals.Failure.Kind, _ code: String, resets: Date? = nil, back: Bool = false) throws -> TabAlert.Item {
        tab.apply(SessionSignals(failure: .init(at: Date().addingTimeInterval(1), kind: kind, code: code, text: "API Error: 500", resets: resets, back: back)))
        return try #require(tab.failureItem(en, ui: ui))
    }
    let login = try show(.login, "authentication_failed")
    #expect(login.primary?.0 == "Sign in" && login.secondary?.0 == "Retry")
    login.primary?.1()
    #expect(ui.signingIn == .claude)
    let server = try show(.server, "server_error")
    #expect(server.primary?.0 == "Retry" && server.secondary == nil && server.body == "Claude Code says: “API Error: 500”")
    let limit = try show(.limit, "rate_limit", resets: later)
    #expect(limit.primary?.0.hasPrefix("Keep the Mac awake until ") == true && limit.secondary?.0 == "Retry")
    limit.primary?.1()
    #expect(tab.spec.awake && tab.spec.awakeUntil == later)
    // уже не уснет: предлагать нечего
    let awake = try show(.limit, "rate_limit", resets: later)
    #expect(awake.primary?.0 == "Retry" && awake.secondary == nil && awake.body.hasPrefix("The Mac stays awake until "))
    #expect(try show(.limit, "rate_limit", resets: later, back: true).primary?.0 == "Continue")
    // недельный лимит сбросится через несколько дней: не спать все это время Mac не предлагаем
    tab.setAwake(false)
    let week = try show(.limit, "rate_limit", resets: Date().addingTimeInterval(4 * 86400))
    #expect(week.primary?.0 == "Retry" && week.secondary == nil && week.body.hasSuffix("Retry after the reset."))
}

@MainActor @Test func awakeUntilTurnsItselfOffAndNeverTouchesTheOrdinarySwitch() {
    let tab = tab(), until = Date().addingTimeInterval(3600)
    defer { tab.terminate() }
    tab.keepAwake(until: until)
    tab.releaseAwake(now: until.addingTimeInterval(60))
    #expect(tab.spec.awake)
    // сброс прошел, агент продолжил: Mac не засыпает, пока он не закончит
    tab.status = "busy"
    tab.releaseAwake(now: until.addingTimeInterval(1200))
    #expect(tab.spec.awake)
    tab.status = "idle"
    tab.releaseAwake(now: until.addingTimeInterval(1200))
    #expect(!tab.spec.awake && tab.spec.awakeUntil == nil)
    // переключатель, который включил человек, выключает только он
    tab.keepAwake(until: until)
    tab.setAwake(true)
    tab.releaseAwake(now: until.addingTimeInterval(9999))
    #expect(tab.spec.awake)
    tab.setAwake(false)
}

@MainActor @Test func awakeUntilSurvivesARestartOfTheApp() throws {
    var spec = LaunchSpec(projectName: "p", projectPath: "/tmp")
    spec.awake = true
    let routes = SessionRoutes(url: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    for (until, awake) in [(Date().addingTimeInterval(600), true), (Date().addingTimeInterval(-600), false)] {
        spec.awakeUntil = until
        let saved = Workspace.SavedTab(spec, sessionId: nil, selected: true, id: nil)
        let back = try JSONDecoder().decode(Workspace.SavedTab.self, from: JSONEncoder().encode(saved)).spec(resume: nil, routes: routes)
        #expect(back.awake == awake && (back.awakeUntil != nil) == awake)
    }
    // запись прежней версии
    var old = Workspace.SavedTab(spec, sessionId: nil, selected: true, id: nil)
    old.awakeUntil = nil
    #expect(old.spec(resume: nil, routes: routes).awake)
}

@MainActor @Test func thePollGivesEachTabItsRecord() async throws {
    let workspace = Workspace(), first = tab(), second = tab(resume: "5f0c7a52-3b1e-4c4e-9b5a-2d9f1c0e7a12"), codex = tab(agent: .codex)
    defer { [first, second, codex].forEach { $0.terminate() } }
    workspace.tabs = [first, second, codex]
    let at = Date().addingTimeInterval(1)
    // соседний тест мог в этот момент опросить то же окно, и тогда опрос пропускается: ждем своей очереди
    let deadline = Date().addingTimeInterval(5)
    while first.shownStatus != "failed", Date() < deadline {
        await workspace.trackSignals(now: true) { sid in
            SessionSignals(failure: sid == session ? .init(at: at, kind: .server, code: "server_error") : nil)
        }?.value
        await Task.yield()
    }
    #expect(first.shownStatus == "failed" && second.shownStatus == "idle" && codex.shownStatus == "idle")
    #expect(workspace.attention.map(\.id) == [first.id] && workspace.nextWaiting()?.id == first.id)
    second.status = "waiting"
    #expect(workspace.attention.map(\.id) == [second.id, first.id])
    #expect(MenuBarStatus.sum([first.shownStatus]) == .waiting && SessionDot.summary(["busy", "failed", nil]) == "failed")
}

// MARK: телефон

private func phoneTab(_ status: String, failed: RemoteTab.Failed? = nil) -> RemoteTab {
    var tab = RemoteTab(id: "t1", title: "Вебхуки", project: "ledger", agent: "claude", status: status, direct: false, strict: true, readOnly: false)
    tab.failed = failed
    return tab
}

@Test func anOlderPhoneSeesAnIdleTabAndANewOneTheReason() throws {
    let failed = RemoteTab.Failed(at: 100, kind: "limit", text: "лимит до 15:45", resets: 200)
    let json = phoneTab("idle", failed: failed).json
    #expect(json["status"] as? String == "idle")
    #expect(RemoteTab(wire: json)?.failed == failed)
    #expect(phoneTab("idle").json["failed"] == nil && RemoteTab(wire: phoneTab("idle").json)?.failed == nil)
    #expect(RemoteTab(wire: json.merging(["failed": "x"]) { $1 })?.failed == nil)
    #expect(RemoteMenuSessions.status(phoneTab("idle", failed: failed)) == "failed")
}

@Test func theEndOfATurnIsToldOnce() {
    var turns = RemoteTurns(), now = Date(timeIntervalSince1970: 1000)
    func step(_ tab: RemoteTab, asked: Set<String> = []) -> [RemotePushEvent] {
        defer { now += 2 }
        return turns.step([tab], asked: asked, now: now, l: ru) { _ in "ответ" }
    }
    #expect(step(phoneTab("busy")).isEmpty)
    // «готово» ждет одного опроса: вдруг ход оборвался
    #expect(step(phoneTab("idle")).isEmpty)
    let done = step(phoneTab("idle"))
    #expect(done.map(\.kind) == ["done"] && done.first?.took == 2 && done.first?.text == "ответ")
    #expect(step(phoneTab("idle")).isEmpty)
    // запрос разрешения ход не прерывает, и о нем уже есть свой push
    _ = step(phoneTab("busy"))
    #expect(step(phoneTab("waiting"), asked: ["t1"]).isEmpty)
    _ = step(phoneTab("busy"))
    #expect(step(phoneTab("waiting")).map(\.kind) == ["waiting"])
}

@Test func aCutOffTurnIsNotDone() {
    var turns = RemoteTurns()
    let now = Date(timeIntervalSince1970: 1000)
    func step(_ tab: RemoteTab) -> [RemotePushEvent] { turns.step([tab], asked: [], now: now, l: en) { _ in "reply" } }
    var failed = RemoteTab.Failed(at: 900, kind: "limit", text: "limit until 15:45")
    // приложение открыли, когда ход уже оборвался
    #expect(step(phoneTab("idle", failed: failed)).isEmpty)
    _ = step(phoneTab("busy"))
    _ = step(phoneTab("idle"))
    failed.at = 1000
    let events = step(phoneTab("idle", failed: failed))
    #expect(events.map(\.kind) == ["waiting"] && events.first?.text == "Turn cut off: limit until 15:45" && events.first?.failed == true)
    #expect(events.first?.json["failed"] == nil)
    #expect(step(phoneTab("idle", failed: failed)).isEmpty)
    // Claude перестал ждать сброса: это новость
    failed.at = 1100
    #expect(step(phoneTab("idle", failed: failed)).count == 1)
    #expect(step(phoneTab("idle")).isEmpty)
}
