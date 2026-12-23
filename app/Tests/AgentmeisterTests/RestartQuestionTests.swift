import AppKit
import Testing
@testable import Agentmeister

private let ru = L("ru")

/// Без согласия ни перезапуск, ни смена маршрута ничего не делают. Ответ подставной и общий, поэтому по порядку.
@Suite(.serialized) @MainActor struct RestartQuestionTests {
    private func tab(direct: Bool = false, agent: LaunchSpec.Agent = .codex) -> TerminalTab {
        // demoScreen: во вкладке теста не должен запуститься настоящий агент
        var spec = LaunchSpec(projectName: "p", projectPath: NSTemporaryDirectory(), agent: agent, demoScreen: "/dev/null")
        spec.direct = direct
        return TerminalTab(spec: spec)
    }

    /// Вопрос открывается после нынешнего события: ждем, пока его зададут.
    private func wait(_ done: () -> Bool) async throws {
        let end = Date().addingTimeInterval(10)
        while !done(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
    }

    @Test func nothingChangesWithoutConsent() async throws {
        let real = TerminalTab.confirm
        defer { TerminalTab.confirm = real }
        var asked: [String] = []
        TerminalTab.confirm = { asked.append($0.title); return false }
        let tab = tab(direct: true)
        let (before, running) = (tab.spec, tab.running)
        tab.askRestart()
        tab.askProxy()
        tab.askSubscription("backup")
        tab.askStrict()
        tab.askDirect()
        tab.askRemoteControl()
        tab.askSlim()
        tab.askFresh()
        tab.askForget()
        try await wait { asked.count == 9 }
        #expect(asked.count == 9 && tab.spec == before && tab.running == running && tab.pendingRestart == nil)
    }

    /// Пока вопрос был на экране, во вкладке начали другую сессию: согласие было не о ней.
    @Test func forgettingKeepsASessionNobodyAskedAbout() async throws {
        let real = TerminalTab.confirm
        defer { TerminalTab.confirm = real }
        let tab = tab(agent: .claude)
        defer { tab.terminate() }
        tab.sessionId = "asked"
        tab.runCommand = { _ in (false, "удаляла бы") }
        var answered = false
        TerminalTab.confirm = { _ in tab.sessionId = "other"; answered = true; return true }
        tab.askForget()
        try await wait { answered }
        try await Task.sleep(for: .milliseconds(200))
        #expect(tab.sessionId == "other" && tab.running && tab.commandFailed == nil)
    }

    @Test func aTabWaitingForTheUpdateIsNotAskedAgain() async throws {
        let real = TerminalTab.confirm
        defer { TerminalTab.confirm = real }
        var asked: [String] = []
        TerminalTab.confirm = { asked.append($0.title); return false }
        let tab = tab(agent: .claude)
        tab.pendingRestart = PendingRestart()
        tab.askRestart()
        tab.askStrict()
        try await wait { !asked.isEmpty }
        #expect(asked.count == 1 && asked[0].contains("p") && !asked[0].contains("Перезапустить") && !asked[0].contains("Restart"))
    }

    /// Вопрос из меню открывался внутри блока главной очереди, и до ответа она стояла: терминалы не рисовались, а
    /// запросы с телефона ждали.
    @Test func mainQueueRunsWhileTheQuestionIsOpen() async throws {
        let real = TerminalTab.confirm
        defer { TerminalTab.confirm = real }
        var alive: Bool?
        TerminalTab.confirm = { _ in
            var ran = false
            DispatchQueue.main.async { ran = true }
            let end = Date().addingTimeInterval(2)
            while !ran, Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.05)) }
            alive = ran
            return false
        }
        let tab = tab(direct: true)
        DispatchQueue.main.async { tab.askProxy() }
        try await wait { alive != nil }
        #expect(alive == true)
    }

    /// Вопрос обещал, что ничего не прервется, а агента тем временем попросили с телефона: спрашиваем еще раз.
    @Test func workStartedDuringTheQuestionIsNamed() {
        let server = RunningWork(commands: ["npm run dev"]), busy = RunningWork(answering: true, commands: ["npm run dev"])
        var asked: [RunningWork] = []
        #expect(RunningWork.agreed(to: server, now: { busy }) { asked.append($0); return true } && asked == [server, busy])
        // отказаться можно и во второй раз
        #expect(!RunningWork.agreed(to: server, now: { busy }) { $0 == server })
        // то, что успело закончиться, не мешает
        asked = []
        #expect(RunningWork.agreed(to: busy, now: { RunningWork() }) { asked.append($0); return true } && asked == [busy])
        // цикл в терминале, где команда каждый раз другая: двух согласий хватает, вкладку можно закрыть
        var step = 0
        asked = []
        #expect(RunningWork.agreed(to: server, now: { step += 1; return RunningWork(commands: ["sleep \(step)"]) }) { asked.append($0); return true })
        #expect(asked.count == 2)
    }

    /// Агент открыл несколько ссылок подряд, и вопросы легли бы друг на друга: следующий ждет ответа на прежний.
    @Test func questionsOpenOneAtATime() async throws {
        var (order, open, most) = ([Int](), 0, 0)
        func ask(_ n: Int) {
            Question.later {
                open += 1
                most = max(most, open)
                // следующий задают, пока этот на экране
                if n < 2 { ask(n + 1) }
                let end = Date().addingTimeInterval(0.1)
                while Date() < end { RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.02)) }
                open -= 1
                order.append(n)
            }
        }
        ask(0)
        try await wait { order.count == 3 }
        #expect(order == [0, 1, 2] && most == 1)
    }

    /// Вкладка подзадачи, где главный агент свободен, а сервер идет: крестик спрашивает и называет его.
    @Test func closingATabNamesItsServer() async throws {
        let real = TerminalTab.confirm
        defer { TerminalTab.confirm = real }
        var asked: [String] = [], agree = false
        TerminalTab.confirm = { asked.append($0.text); return agree }
        let workspace = Workspace()
        let tabs = (0..<2).map { _ in TerminalTab(spec: LaunchSpec(projectName: "p", projectPath: "/tmp", demoScreen: "/dev/null")) }
        defer { tabs.forEach { $0.terminate() } }
        tabs[1].spec.parent = tabs[0].id
        workspace.tabs = tabs
        let server = BackgroundShell(id: "s", description: "", command: "npm run dev", output: nil, started: Date(), status: nil, exitCode: nil, finishedAt: nil)
        for tab in tabs { tab.status = "idle" }
        tabs[1].shells = [server]
        workspace.closeAsking(tabs[1].id)
        try await wait { !asked.isEmpty }
        #expect(asked.count == 1 && asked[0].contains("npm run dev") && workspace.tabs.count == 2)
        // ⌘W дважды: закрытую вкладку второй раз не спрашивают
        agree = true
        workspace.closeAsking(tabs[1].id)
        workspace.closeAsking(tabs[1].id)
        try await wait { workspace.tabs.count == 1 }
        try await Task.sleep(for: .milliseconds(50))
        #expect(asked.count == 2 && workspace.tabs.map(\.id) == [tabs[0].id])
        // останавливать нечего: закрывается сразу
        workspace.closeAsking(tabs[0].id)
        #expect(asked.count == 2 && workspace.tabs.isEmpty)
    }

    @Test func questionSaysWhatStopsAndWhereTheTrafficGoes() {
        let work = RunningWork(answering: true, commands: ["npm run dev"])
        let restart = Question(.restart, tab: tab(), proxy: nil, work: work, l: ru)
        #expect(restart.text.contains("npm run dev") && restart.text.contains("остановится"))
        let quiet = Question(.restart, tab: tab(), proxy: nil, work: RunningWork(), l: ru)
        #expect(!quiet.text.contains("остановится") && quiet.text.contains("с того же места"))
        let slim = Question(.slim(compact: true), tab: tab(agent: .claude), proxy: nil, work: work, l: ru)
        #expect(slim.text.contains("npm run dev") && slim.text.contains("/compact") && slim.text.contains("с того же места"))
        let fresh = Question(.fresh, tab: tab(agent: .claude), proxy: nil, work: work, l: ru)
        #expect(fresh.text.contains("посреди ответа") && fresh.text.contains("останется в списке") && !fresh.text.contains("с того же места"))
        let named = tab(agent: .claude)
        named.title = "Повторы вебхуков"
        let forget = Question(.forget, tab: named, proxy: nil, work: work, l: ru)
        #expect(forget.title.contains("Повторы вебхуков") && forget.destructive && forget.text.contains("npm run dev"))
        #expect(forget.text.contains("Проект p.") && forget.text.contains("вернуть их нельзя") && forget.text.contains("чистая сессия"))
        let route = Question(.subscription("backup"), tab: tab(direct: true), proxy: nil, work: RunningWork(), l: ru)
        #expect(route.text.contains("Сейчас напрямую, станет proxy backup"))
    }

    /// «Перезапустить N» после обновления молчал про серверы и останавливал агента, который начал работать, пока лист или
    /// вопрос были на экране.
    @Test func severalTabsNameWhatStopsAndBusyOnesWait() async throws {
        let real = TerminalTab.confirm
        defer { TerminalTab.confirm = real }
        // экран свободного Claude Code: пустая строка ввода и курсор в ней
        let screen = NSTemporaryDirectory() + "agentmeister-idle-\(UUID().uuidString)"
        try "\u{1b}[H❯ \r\n────\u{1b}[1;3H".write(toFile: screen, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(atPath: screen) }
        let tabs = (0..<2).map { _ in TerminalTab(spec: LaunchSpec(projectName: "p", projectPath: "/tmp", demoScreen: screen)) }
        defer { tabs.forEach { $0.terminate() } }
        let started = tabs.map(\.startedAt)
        for tab in tabs { tab.status = "idle" }
        tabs[1].shells = [BackgroundShell(id: "s", description: "", command: "npm run dev", output: nil, started: Date(), status: nil, exitCode: nil, finishedAt: nil)]
        var text = ""
        TerminalTab.confirm = { text = $0.text; tabs[1].status = "busy"; return true }
        TerminalTab.askRestart(tabs)
        try await wait { tabs[0].startedAt != started[0] && tabs[1].pendingRestart?.hold == .answering }
        #expect(text.contains("npm run dev"))
        #expect(tabs[0].running && tabs[0].startedAt != started[0] && tabs[0].pendingRestart == nil)
        #expect(tabs[1].startedAt == started[1] && tabs[1].pendingRestart?.phase == .ready)
        // освободилась и перезапускается сама
        tabs[1].status = "idle"
        try await wait { tabs[1].startedAt != started[1] }
        #expect(tabs[1].startedAt != started[1] && tabs[1].pendingRestart == nil)
        // пока ждала, ее перезапустили по другой причине: второй раз не нужно
        tabs[0].status = "busy"
        tabs[0].restartOnceFree()
        #expect(tabs[0].pendingRestart != nil)
        let before = tabs[0].startedAt
        tabs[0].switchStrict(to: true)
        try await wait { tabs[0].startedAt != before }
        #expect(tabs[0].spec.strict && tabs[0].running && tabs[0].pendingRestart == nil)
    }

    /// Enter, набранный в терминал, ничего не перезапустит, Esc отменяет.
    @Test func enterDoesNotAgree() throws {
        _ = NSApplication.shared
        let panel = QuestionPanel(Question(title: "t", text: "x", button: "Да", destructive: true))
        func press(_ code: UInt16, _ text: String) throws {
            panel.keyDown(with: try #require(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                                                               context: nil, characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)))
        }
        try press(36, "\r")
        #expect(panel.answer == nil)
        try press(53, "\u{1b}")
        #expect(panel.answer == false)
    }

    /// У терминала без команды вопрос обещал «Команда запустится заново».
    @Test func terminalQuestionTellsACommandFromAShell() {
        for direct in [true, false] {
            let shell = LaunchSpec.terminal(name: "p", path: "/tmp", direct: direct, subscription: "main")
            let command = LaunchSpec.terminal(name: "p", path: "/tmp", direct: direct, command: "npm run dev", subscription: "main")
            #expect(!shell.runsCommand && command.runsCommand)
        }
        #expect(LaunchSpec(projectName: "p", projectPath: "/tmp", utility: ["proxy", "setup"]).runsCommand)
        let tab = tab()
        tab.spec = .terminal(name: "p", path: "/tmp", direct: true)
        let text = Question(.restart, tab: tab, proxy: nil, work: RunningWork(), l: ru).text
        #expect(text.contains("Терминал откроется заново") && !text.contains("Команда"))
        tab.spec = .terminal(name: "p", path: "/tmp", direct: true, command: "npm run dev")
        #expect(Question(.restart, tab: tab, proxy: nil, work: RunningWork(), l: ru).text.contains("Команда запустится заново"))
    }

    /// Без настроенного proxy меню вкладки не предлагает на него перейти: новый запуск вышел бы с ошибкой.
    @Test func routeChangesOnlyWhenThereIsAProxy() throws {
        func proxy(_ on: Bool) throws -> AppState.Proxy { try JSONDecoder().decode(AppState.Proxy.self, from: Data(#"{"configured": \#(on)}"#.utf8)) }
        #expect(!TabRouteMenu.available(tab(direct: true), proxy: nil))
        #expect(try !TabRouteMenu.available(tab(direct: true), proxy: proxy(false)))
        #expect(try TabRouteMenu.available(tab(direct: true), proxy: proxy(true)))
        // с proxy на прямой маршрут уйти можно всегда
        #expect(try TabRouteMenu.available(tab(), proxy: proxy(false)))
    }

    @Test func leavingTheProxyIsRed() {
        let q = Question(.direct, tab: tab(), proxy: nil, work: RunningWork(), l: ru)
        #expect(q.destructive && q.text.contains("настоящий IP") && !q.text.contains("\n"))
    }
}

/// Диалог открывают и из действия кнопки SwiftUI. Пока оно ждет ответа, другие кнопки SwiftUI молчат, поэтому кнопки и
/// галочка диалога должны быть из AppKit.
@MainActor
@Test func questionButtonsAreAppKitAndAnswer() throws {
    func controls(_ view: NSView?) -> [NSButton] { (view?.subviews ?? []).flatMap { ($0 as? NSButton).map { [$0] } ?? controls($0) } }
    let question = Question(title: "T", text: "t", button: "Go", cancel: "No", option: "Too")
    for (title, agreed) in [("Go", true), ("No", false)] {
        let panel = QuestionPanel(question)
        panel.layoutIfNeeded()
        let all = controls(panel.contentView)
        #expect(Set(all.map(\.title)) == ["Go", "No", "Too"])
        try #require(all.first { $0.title == "Too" }).performClick(nil)
        try #require(all.first { $0.title == title }).performClick(nil)
        #expect(panel.answer == agreed && panel.option)
    }
}
