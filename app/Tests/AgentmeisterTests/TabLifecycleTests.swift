import AppKit
import Foundation
import Testing
@testable import Agentmeister

private func spec(_ agent: LaunchSpec.Agent = .claude) -> LaunchSpec {
    LaunchSpec(projectName: "test", projectPath: "/tmp", agent: agent, demoScreen: "/dev/null")
}

@MainActor
@Test func closingABackgroundTabKeepsTheSelectedOne() {
    _ = NSApplication.shared
    let workspace = Workspace()
    let tabs = (0..<4).map { _ in TerminalTab(spec: spec()) }
    defer { tabs.forEach { $0.terminate() } }
    workspace.tabs = tabs
    workspace.selected = tabs[3].id
    workspace.close(tabs[0].id)
    #expect(workspace.selected == tabs[3].id)
    workspace.close(tabs[3].id)
    #expect(workspace.selected == tabs[2].id)
}

@MainActor
@Test func aTabIsPlacedNextToItsNeighbour() {
    _ = NSApplication.shared
    let workspace = Workspace()
    let tabs = (0..<4).map { _ in TerminalTab(spec: spec()) }
    defer { tabs.forEach { $0.terminate() } }
    workspace.tabs = tabs
    func order() -> [Int] { workspace.tabs.compactMap { t in tabs.firstIndex { $0 === t } } }
    workspace.place(tabs[0].id, near: tabs[2].id, after: true)
    #expect(order() == [1, 2, 0, 3])
    // повтор с телефона ничего не сдвигает
    workspace.place(tabs[0].id, near: tabs[2].id, after: true)
    #expect(order() == [1, 2, 0, 3])
    workspace.place(tabs[3].id, near: tabs[1].id, after: false)
    #expect(order() == [3, 1, 2, 0])
    workspace.place(tabs[3].id, near: tabs[3].id, after: true)
    #expect(order() == [3, 1, 2, 0])
}

@MainActor
@Test func nextWaitingGoesRoundTheWaitingTabs() {
    _ = NSApplication.shared
    let workspace = Workspace()
    let tabs = (0..<5).map { _ in TerminalTab(spec: spec()) }
    defer { tabs.forEach { $0.terminate() } }
    workspace.tabs = tabs
    workspace.selected = tabs[0].id
    #expect(workspace.nextWaiting() == nil)
    #expect(workspace.attention.isEmpty)
    // никто не ждет: к закончившей
    tabs[2].rang = true
    #expect(workspace.nextWaiting()?.id == tabs[2].id)
    // ждущие важнее закончивших и идут по кругу
    tabs[1].status = "waiting"
    tabs[4].status = "waiting"
    #expect(workspace.attention.map(\.id) == [tabs[1].id, tabs[4].id, tabs[2].id])
    for expected in [1, 4, 1] {
        let next = workspace.nextWaiting()
        #expect(next?.id == tabs[expected].id)
        workspace.selected = next?.id
    }
    // кроме открытой никто не ждет: к закончившей, а нет и ее, идти некуда
    tabs[4].status = nil
    #expect(workspace.selected == tabs[1].id && workspace.nextWaiting()?.id == tabs[2].id)
    tabs[2].rang = false
    #expect(workspace.nextWaiting() == nil)
    // но под экраном проекта ее не видно: к ней и ведет
    let ui = UIState()
    workspace.ui = ui
    ui.projectScreen = "/tmp"
    #expect(workspace.nextWaiting() === tabs[1])
    // ждет и другая: сначала та, что под экраном, потом по кругу
    tabs[4].status = "waiting"
    for expected in [1, 4, 1] {
        let next = workspace.nextWaiting()
        #expect(next === tabs[expected])
        if let next { workspace.show(next) }
    }
    // окно закрыли: ведет к выбранной, она откроется вместе с окном
    workspace.windowShown = false
    #expect(workspace.nextWaiting() === tabs[1])
}

/// Экран проекта или превью сессии закрыли выбранную вкладку: на нее не смотрят, и об ее агенте надо сказать.
@MainActor
@Test func aTabUnderAnotherScreenIsNotInFront() {
    _ = NSApplication.shared
    let workspace = Workspace(), ui = UIState()
    workspace.ui = ui
    let tab = TerminalTab(spec: spec())
    defer { tab.terminate() }
    workspace.tabs = [tab]
    workspace.selected = tab.id
    #expect(workspace.visibleTab === tab)
    tab.markCompletion()
    #expect(!tab.rang)
    for cover in [{ ui.projectScreen = "/tmp" }, { ui.sessionPreview = "session" }] {
        cover()
        #expect(workspace.visibleTab == nil && workspace.current === tab)
        tab.markCompletion()
        #expect(tab.rang == (TerminalPrefs.bell == "tab"))
        tab.rang = false
        ui.projectScreen = nil
        #expect(workspace.visibleTab === tab)
    }
    // окно закрыли или свернули: вид его прежний, но на вкладку не смотрят
    workspace.windowShown = false
    #expect(workspace.visibleTab === tab && workspace.watchedTab == nil)
    tab.markCompletion()
    #expect(tab.rang == (TerminalPrefs.bell == "tab"))
    tab.rang = true
    workspace.selected = tab.id
    #expect(tab.rang)
    workspace.windowShown = true
    #expect(workspace.watchedTab === tab && !tab.rang)
}

/// Клик по уведомлению и «Продолжить»: нужная вкладка уже выбрана, но поверх нее открыт экран проекта.
@MainActor
@Test func showingTheSelectedTabClosesTheScreenOverIt() {
    _ = NSApplication.shared
    let workspace = Workspace(), ui = UIState()
    workspace.ui = ui
    let tab = TerminalTab(spec: spec())
    defer { workspace.tabs.forEach { $0.terminate() } }
    tab.sessionId = "sid"
    tab.rang = true
    workspace.tabs = [tab]
    workspace.selected = tab.id
    ui.projectScreen = "/tmp"
    workspace.show(tab)
    #expect(workspace.visibleTab === tab && !tab.rang)
    var resumed = spec()
    resumed.resumeId = "sid"
    ui.sessionPreview = "other"
    workspace.open(resumed)
    #expect(workspace.visibleTab === tab && workspace.tabs.count == 1)
    // вкладка, которую попросил агент, экран не трогает
    ui.projectScreen = "/tmp"
    workspace.open(spec(), select: false)
    #expect(ui.projectScreen == "/tmp" && workspace.tabs.count == 2 && workspace.current === tab)
    workspace.open(spec())
    #expect(workspace.visibleTab === workspace.tabs.last)
}

/// /ask и /shot из меню дописывались в поле вкладки, которой не видно.
@MainActor
@Test func commandsAreTypedIntoATabThatIsShownFirst() {
    _ = NSApplication.shared
    let workspace = Workspace(), ui = UIState()
    workspace.ui = ui
    let tabs = ["/tmp/a", "/tmp/b", "/tmp/b"].map {
        TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: $0, demoScreen: "/dev/null"))
    } + [TerminalTab(spec: spec(.codex))]
    defer { tabs.forEach { $0.terminate() } }
    workspace.tabs = tabs
    workspace.selected = tabs[0].id
    ui.sessionPreview = "session"
    #expect(workspace.claudeTab === tabs[0] && workspace.projectInFront == "/tmp/a")
    // в превью новая сессия и терминал идут в проект этой сессии, а не вкладки под ним
    var state = AppState()
    state.projects = [.init(name: "c", path: "/tmp/c")]
    state.sessions = [.init(id: "session", cwd: "/tmp/c/src", title: "", branch: "", mtime: 0, size: 0, running: false, cwdExists: true)]
    #expect(workspace.projectInFront(state) == "/tmp/c")
    workspace.typeInClaude("/ask ")
    #expect(workspace.visibleTab === tabs[0])
    // на экране проекта команда идет в его вкладку, а не в ту, что под экраном
    ui.projectScreen = "/tmp/b"
    #expect(workspace.projectInFront == "/tmp/b")
    workspace.typeInClaude("/ask ")
    #expect(workspace.visibleTab === tabs[1])
    // выбранная вкладка этого проекта важнее первой
    workspace.selected = tabs[2].id
    ui.projectScreen = "/tmp/b"
    #expect(workspace.claudeTab === tabs[2])
    ui.projectScreen = "/tmp/c"
    #expect(workspace.claudeTab == nil)
    workspace.selected = tabs[3].id
    ui.projectScreen = nil
    #expect(workspace.claudeTab == nil)
}

/// Ori Code в фоне задал вопрос: кнопка «Ждут» и значок в строке меню должны узнать об этом сразу, а Workspace молчать.
@MainActor
@Test func aBackgroundTabTellsWhenItStartsWaiting() {
    _ = NSApplication.shared
    let workspace = Workspace()
    let tab = TerminalTab(spec: spec())
    defer { tab.terminate() }
    workspace.tabs = [tab]
    var published = 0
    let watch = workspace.objectWillChange.sink { published += 1 }
    defer { watch.cancel() }
    for change in [{ tab.status = "waiting" }, { tab.status = nil }, { tab.rang = true }, { tab.rang = false }, { tab.running = false }] {
        let before = TabMarks.shared.changes
        change()
        #expect(TabMarks.shared.changes == before + 1)
        change()
        #expect(TabMarks.shared.changes == before + 1, "то же значение еще раз")
    }
    #expect(published == 0)
}

private final class WindowWithSheet: NSWindow {
    var opened: NSWindow?
    override var attachedSheet: NSWindow? { opened }
}

private final class KeySheet: NSWindow {
    override var isKeyWindow: Bool { true }
}

/// ⌘N при открытом листе запоминался, и новый лист выскакивал, когда первый закроют.
@MainActor
@Test func aMenuCommandDoesNotQueueASecondSheet() {
    _ = NSApplication.shared
    let window = WindowWithSheet(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
    var opened = 0
    window.opened = KeySheet(contentRect: .zero, styleMask: [], backing: .buffered, defer: true)
    Workspace.openSheet(over: window) { opened += 1 }
    #expect(opened == 0)
    window.opened = nil
    Workspace.openSheet(over: window) { opened += 1 }
    Workspace.openSheet(over: nil) { opened += 1 }
    #expect(opened == 2)
}

@Test func tabShellReturnsTheExitCodeOfTheAgent() throws {
    for (job, code) in [("", 7), ("/usr/bin/true", 7), ("", 0)] {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-f", "-c", TerminalTab.shellScript, "/bin/sh", "-c", "exit \(code)"]
        // задания перезапуска лежат в домашней папке: тесту нужна пустая
        task.environment = ["HOME": "/var/empty", "TTY": "/dev/ttys-test", "MNRH_RESTART_JOB": job]
        try task.run()
        task.waitUntilExit()
        #expect(task.terminationStatus == Int32(code))
    }
}

@Test func freshSessionDropsTheFlagsThatContinueTheOldOne() {
    var s = spec(.ori)
    s.oriSession = "ses_amold"
    s.resumeId = "old"
    s.firstPrompt = "сделай"
    s.images = ["/tmp/a.png"]
    s.extraFlags = ["--resume", "id", "--fork-session", "--model", "opus", "--resume=x", "-c", "--session-id", "y", "--verbose"]
    s.startOver()
    #expect(s.resumeId == nil && s.oriSession == nil && s.firstPrompt.isEmpty && s.images.isEmpty)
    #expect(s.extraFlags == ["--model", "opus", "--verbose"])
    #expect(LaunchSpec.withoutResume(["--resume", "--verbose"]) == ["--verbose"])
}

@Test func restartAfterAnUpdateWaitsForTheAgent() {
    #expect(PendingRestart.hold(running: true, busy: true, status: "busy", promptEmpty: true) == .answering)
    #expect(PendingRestart.hold(running: true, busy: false, status: "waiting", promptEmpty: false) == .question)
    #expect(PendingRestart.hold(running: true, busy: false, status: "idle", promptEmpty: false) == .draft)
    // главный агент свободен, но workflow еще идет
    #expect(PendingRestart.hold(running: true, busy: false, status: "idle", workflow: true, promptEmpty: true) == .workflow)
    #expect(PendingRestart.hold(running: true, busy: false, status: "idle", promptEmpty: true) == nil)
    #expect(PendingRestart.hold(running: false, busy: false, status: nil, promptEmpty: false) == nil)
}

@MainActor
@Test func tabsWaitingForAnUpdateHearHowItEnded() {
    let runner = AgentUpdateRunner()
    var heard: [String: AgentUpdateRunner.State] = [:]
    let a = UUID(), b = UUID(), c = UUID()
    runner.wait(.claude, id: a) { heard["a"] = $0 }
    runner.wait(.claude, id: b) { heard["b"] = $0 }
    runner.wait(.agy, id: c) { heard["c"] = $0 }
    runner.stopWaiting(b)
    #expect(runner.awaited(.claude))
    runner.tellWaiters(.claude, .done(""))
    #expect(heard == ["a": .done("")] && !runner.awaited(.claude) && runner.awaited(.agy))
    // второй раз не зовут
    heard = [:]
    runner.tellWaiters(.claude, .stopped)
    #expect(heard.isEmpty)
}

@MainActor
@Test func freshOriTabGetsItsOwnSession() async throws {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: spec(.ori))
    defer { tab.terminate() }
    let old = try #require(tab.sessionId)
    tab.fresh()
    // остановка и новый запуск идут через главный поток, а его занимает весь набор: на загруженном Mac это секунды
    let end = Date().addingTimeInterval(30)
    while tab.sessionId == old, Date() < end { try await Task.sleep(for: .milliseconds(20)) }
    try #require(tab.sessionId != old, "вкладка не запустилась заново")
    #expect(tab.sessionId == tab.spec.oriSession && tab.spec.resumeId == nil)
}

@MainActor
@Test func tabsOnADiskThatIsNotMountedAreKept() {
    let mounted: (String) -> Bool = { $0 == "/Volumes/Work" }
    #expect(Workspace.onMissingVolume("/Volumes/Backup/app", exists: mounted))
    #expect(!Workspace.onMissingVolume("/Volumes/Work/app", exists: mounted))  // диск на месте, папку удалили
    #expect(!Workspace.onMissingVolume("/Users/me/app", exists: mounted))
    #expect(!Workspace.onMissingVolume("/Volumes", exists: mounted))
}

@MainActor
@Test func renamedTabKeepsTheNewTitleWhileTheAgentSendsTheOldOne() {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: spec())
    defer { tab.terminate() }
    tab.sessionId = "a"
    tab.title = "✳ Old"
    tab.showRenamed("New", session: "a")
    #expect(tab.title == "✳ New")
    #expect(tab.titleAfterRename("⠂ Old") == "⠂ New")
    // второе переименование подряд: агент может прислать и первое название, и второе
    tab.showRenamed("Newer", session: "a")
    #expect(tab.titleAfterRename("✳ Old") == "✳ Newer")
    #expect(tab.titleAfterRename("✳ New") == "✳ Newer")
    // агент обновил название сам: дальше верим ему
    #expect(tab.titleAfterRename("✳ Newer") == "✳ Newer")
    #expect(tab.titleAfterRename("✳ Old") == "✳ Old")
    // в другой сессии той же вкладки замены нет
    tab.showRenamed("Mine", session: "a")
    tab.sessionId = "b"
    #expect(tab.titleAfterRename("✳ Old") == "✳ Old")
}

/// Переименовать можно только начатую сессию Claude Code: телефон покажет пункт меню по canRename.
@MainActor
@Test func onlyAStartedClaudeSessionCanBeRenamed() {
    _ = NSApplication.shared
    let claude = TerminalTab(spec: spec()), codex = TerminalTab(spec: spec(.codex))
    defer { [claude, codex].forEach { $0.terminate() } }
    claude.sessionId = nil
    #expect(!claude.canRename)
    claude.sessionId = "a"
    codex.sessionId = "b"
    #expect(claude.canRename && !codex.canRename)
}

@Test func titleMarkIsSplitFromTheName() {
    #expect(TerminalTab.splitTitle("✳ Fix login") == ("✳ ", "Fix login"))
    #expect(TerminalTab.splitTitle("A plan") == ("", "A plan"))
    #expect(TerminalTab.splitTitle("Fix") == ("", "Fix"))
}

/// Сколько раз спросили живые сессии и какие команды запустили: замыкания вкладки зовутся не с главного потока.
private final class SessionProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var asked = 0
    private var ran: [[String]] = []
    let busyFor: Int
    init(busyFor: Int) { self.busyFor = busyFor }
    func live(_ sid: String) -> Set<String> {
        lock.withLock { asked += 1; return asked <= busyFor ? [sid] : [] }
    }
    /// Ответ команды; tooEarly, если ее позвали, пока сессию еще держит прежний процесс.
    func run(_ args: [String], ok: Bool) -> (ok: Bool, text: String) {
        lock.withLock { ran.append(args); return asked <= busyFor ? (false, "too early") : (ok, ok ? "" : "отказ") }
    }
    var commands: [[String]] { lock.withLock { ran } }
}

@MainActor
private func stoppedTab(_ probe: SessionProbe, ok: Bool) -> TerminalTab {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: spec())
    tab.sessionId = "sid"
    tab.liveSessions = { probe.live("sid") }
    tab.runCommand = { probe.run($0, ok: ok) }
    return tab
}

@MainActor
private func wait(_ done: () -> Bool) async throws {
    let end = Date().addingTimeInterval(8)
    while !done(), Date() < end { try await Task.sleep(for: .milliseconds(20)) }
}

@MainActor
@Test func forgetWaitsUntilTheAgentLetsGoOfTheSession() async throws {
    let probe = SessionProbe(busyFor: 3), tab = stoppedTab(probe, ok: true)
    defer { tab.terminate() }
    tab.forget(note: "")
    try await wait { tab.sessionId != "sid" || tab.commandFailed != nil }
    #expect(probe.commands == [["sessions", "rm", "sid", "-y"]])
    #expect(tab.commandFailed == nil && tab.sessionId == nil && tab.running)
}

@MainActor
@Test func failedForgetKeepsTheSessionAndSaysSo() async throws {
    let probe = SessionProbe(busyFor: 0), tab = stoppedTab(probe, ok: false)
    defer { tab.terminate() }
    tab.forget(note: "")
    try await wait { tab.commandFailed != nil }
    #expect(tab.commandFailed?.kind == .forget && tab.commandFailed?.text == "отказ")
    #expect(tab.sessionId == "sid" && !tab.running)
    // вкладка не застряла: продолжить сессию можно
    tab.restart()
    try await wait { tab.running }
    #expect(tab.running && tab.commandFailed == nil && tab.spec.resumeId == "sid")
}

@MainActor
@Test func failedSlimOpensTheSameSessionWithoutTheNextPrompt() async throws {
    let probe = SessionProbe(busyFor: 0), tab = stoppedTab(probe, ok: false)
    defer { tab.terminate() }
    tab.slim(note: "", then: "/compact")
    try await wait { tab.commandFailed != nil }
    #expect(tab.running && tab.commandFailed?.kind == .slim && tab.spec.resumeId == "sid" && tab.spec.firstPrompt.isEmpty)
}

/// Системе не хватило процессов или терминалов: вкладка не считается идущей, и ⌘R пробует снова.
@MainActor
@Test func tabWhoseProcessWasNotCreatedCanBeRestarted() {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: spec())
    defer { tab.terminate() }
    var ended = 0
    tab.onExit = { ended += 1 }
    // перезапуск ждет выхода процесса, а вместо выхода приходит неудача
    tab.restart()
    (tab.view.processDelegate as? TerminalTab)?.processFailedToStart(source: tab.view, error: .forkFailed(EAGAIN))
    #expect(!tab.running && tab.exitCode == nil && ended == 1)
    tab.restart()
    #expect(tab.running)
}

/// Согласие на смену маршрута в первые секунды после ⌘R пропадало: вкладка поднималась с прежним.
@MainActor
@Test func routeAgreedDuringARestartIsTaken() async throws {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: spec())
    defer { tab.terminate() }
    let first = tab.startedAt
    tab.restart()
    tab.switchRoute(direct: true)
    tab.switchStrict(to: true)
    tab.switchStrict(to: false)
    tab.switchSubscription("backup")
    // до нового запуска вкладка показывает маршрут, с которым агент еще идет
    #expect(tab.spec.subscription == nil && !tab.spec.direct)
    try await wait { tab.startedAt != first }
    #expect(tab.running && !tab.spec.direct && tab.spec.subscription == "backup" && !tab.spec.strict)
}

/// Маршрут сменили, пока сессию забывали, а забыть ее не вышло: вкладка осталась стоять. Тот же выбор еще раз ее поднимает.
@MainActor
@Test func routeAgreedDuringAFailedForgetIsNotLost() async throws {
    let probe = SessionProbe(busyFor: 0), tab = stoppedTab(probe, ok: false)
    defer { tab.terminate() }
    tab.forget(note: "")
    tab.switchRoute(direct: true)
    try await wait { tab.commandFailed != nil }
    #expect(!tab.running && !tab.spec.direct)
    tab.switchRoute(direct: true)
    try await wait { tab.running }
    #expect(tab.running && tab.spec.direct && tab.spec.resumeId == "sid")
}

/// Пока вопрос был на экране, строгий режим уже включили с телефона: согласие его не снимает и не перезапускает вкладку.
@MainActor
@Test func agreedModeIsSetNotFlipped() async throws {
    _ = NSApplication.shared
    let tab = TerminalTab(spec: spec())
    defer { tab.terminate() }
    let first = tab.startedAt
    tab.switchStrict(to: true)
    try await wait { tab.startedAt != first }
    let second = tab.startedAt
    tab.switchStrict(to: true)
    try await Task.sleep(for: .milliseconds(400))
    #expect(tab.spec.strict && tab.running && tab.startedAt == second)
}

@Test func sheetDraftDropsImagesThatAreGone() {
    let draft = SheetDraft(text: "сделай", images: [URL(fileURLWithPath: "/tmp/a.png"), URL(fileURLWithPath: "/tmp/b.png")])
    #expect(draft.existing { $0 == "/tmp/b.png" } == SheetDraft(text: "сделай", images: [URL(fileURLWithPath: "/tmp/b.png")]))
}
