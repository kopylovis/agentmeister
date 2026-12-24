import AppKit
import Testing
@testable import Agentmeister

private let ru = L("ru")

struct SleepHoldTests {
    private func hold(work: RunningWork = RunningWork(), question: Bool = false, idle: Bool = true, restart: Bool = false,
                      editing: Bool = false, empty: Bool? = true, saved: Bool = true) -> SleepHold? {
        SleepHold.check(work: work, question: question, idle: idle, restart: restart, editing: editing, empty: empty) { saved }
    }

    @Test func onlyATabWithNothingToLoseFallsAsleep() {
        #expect(hold() == nil)
        let server = RunningWork(commands: ["npm run dev"])
        #expect(hold(work: server) == .work(server) && hold(work: RunningWork(answering: true)) != nil && hold(work: RunningWork(agents: ["a"])) != nil)
        #expect(hold(question: true) == .question && hold(restart: true) == .restart)
        // статуса еще нет, или ход кончился, а команда идет (shell)
        #expect(hold(idle: false) == .unknown)
        #expect(hold(empty: false) == .draft && hold(editing: true) == .draft)
        // строки ввода не видно: лучше не трогать
        #expect(hold(empty: nil) == .draft)
        #expect(hold(saved: false) == .unsaved)
        #expect(SleepHold.work(server).text(ru).contains("npm run dev"))
    }

    @Test func settingIsOffByDefault() {
        #expect(SleepPrefs.hours == [0, 2, 8])
        #expect(SleepPrefs.hours.map { SleepPrefs.title($0, ru) } == ["Никогда", "2 часа", "8 часов"])
        #expect(SleepPrefs.hours.map { SleepPrefs.title($0, L("en")) } == ["Never", "2 hours", "8 hours"])
    }
}

/// Внутри RestartQuestionTests: подставной ответ на вопрос один на всех, а соседние наборы идут вперемешку.
extension RestartQuestionTests {
    /// Вкладки с нарисованным экраном вместо агента: процесс настоящий, поэтому и остановка настоящая.
    @Suite(.serialized) @MainActor struct SleepTests {
        private let sid = "0a1b2c3d-0000-4000-8000-00000000000a"

        private func wait(_ done: () -> Bool) async throws {
            let end = Date().addingTimeInterval(15)
            while !done(), Date() < end { try await Task.sleep(for: .milliseconds(10)) }
        }

        /// Экран свободного Claude Code: пустая строка ввода и курсор в ней.
        private func tab(_ input: String = "", agent: LaunchSpec.Agent = .claude, sid: String? = nil) async throws -> TerminalTab {
            let screen = NSTemporaryDirectory() + "agentmeister-sleep-\(UUID().uuidString)"
            try "\u{1b}[HANSWER\r\n❯ \(input)\r\n────\u{1b}[2;\(3 + input.count)H".write(toFile: screen, atomically: true, encoding: .utf8)
            var spec = LaunchSpec(projectName: "p", projectPath: "/tmp", agent: agent, demoScreen: screen)
            spec.direct = false
            spec.strict = true
            let tab = TerminalTab(spec: spec)
            tab.sessionId = sid ?? self.sid
            tab.answered = { _, _ in true }
            tab.liveSessions = { [] }
            tab.status = "idle"
            try await wait { text(tab).contains("────") }
            try? FileManager.default.removeItem(atPath: screen)
            // второй запуск печатает пустой экран
            tab.spec.demoScreen = "/dev/null"
            return tab
        }

        private func text(_ tab: TerminalTab) -> String {
            tab.view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1))?.rows.map(\.text).joined(separator: "\n") ?? ""
        }

        @Test func sleepingTabKeepsItsScreenAndWakesWithTheSameRoute() async throws {
            let tab = try await tab()
            defer { tab.terminate() }
            let before = tab.spec, pid = tab.shellPid
            #expect(tab.sleepHold == nil)
            #expect(ProcessTree.memory(of: pid) > 0)
            tab.sleep()
            try await wait { !tab.running }
            #expect(tab.asleep && tab.open && !tab.running && tab.shownStatus == "asleep" && tab.freed > 0)
            #expect(kill(pid, 0) != 0)
            // последний экран на месте, и строки о выходе под ним нет
            try await Task.sleep(for: .milliseconds(400))
            #expect(text(tab).contains("ANSWER") && !text(tab).contains("exit") && tab.asleep)
            #expect(tab.sleepText(ru)?.contains("освободилось") == true && !tab.canSleep)
            tab.wake()
            #expect(tab.waking)
            try await wait { tab.running }
            #expect(tab.running && !tab.asleep && !tab.waking && tab.spec.resumeId == sid)
            #expect(tab.spec.strict == before.strict && tab.spec.direct == before.direct && tab.spec.subscription == before.subscription)
        }

        /// Codex и Ori запускаются сразу, без ожидания сессии: отметка «просыпается» не должна остаться навсегда.
        @Test func codexTabWakesEveryTime() async throws {
            let tab = try await tab(agent: .codex)
            defer { tab.terminate() }
            for _ in 0..<2 {
                tab.sleep()
                try await wait { !tab.running }
                // выход процесса еще разбирается, см. processTerminated
                try await Task.sleep(for: .milliseconds(400))
                #expect(tab.asleep && !tab.waking)
                #expect(tab.wake() && tab.running && !tab.asleep && !tab.waking)
            }
        }

        /// Вкладку попросили о другом, пока агент выходил: спать она уже не должна.
        @Test func changeDuringTheStopWakesTheTab() async throws {
            let tab = try await tab()
            defer { tab.terminate() }
            let started = tab.startedAt
            tab.sleep()
            tab.switchStrict(to: false)
            try await wait { tab.startedAt != started }
            #expect(tab.running && !tab.asleep && !tab.spec.strict)
        }

        @Test func draftQuestionAndUnsavedSessionKeepTheTabAwake() async throws {
            let draft = try await tab("почини тесты")
            defer { draft.terminate() }
            #expect(draft.sleepHold == .draft)
            let tab = try await tab()
            defer { tab.terminate() }
            tab.answered = { _, _ in false }
            #expect(tab.sleepHold == .unsaved)
            tab.answered = { _, _ in true }
            tab.status = "waiting"
            #expect(tab.sleepHold == .question)
            // ход кончился, а фоновая команда идет
            tab.status = "shell"
            #expect(tab.sleepHold == .unknown)
            tab.status = "idle"
            tab.shells = [BackgroundShell(id: "s", description: "", command: "npm run dev", output: nil, started: Date(), status: nil, exitCode: nil, finishedAt: nil)]
            #expect(tab.sleepHold == .work(RunningWork(commands: ["npm run dev"])))
            tab.shells = []
            // сессия сама проснется по расписанию: у остановленного агента расписание не сработает
            tab.waits = .init(at: Date(), wakeups: [.init(name: "проверить CI", next: Date().addingTimeInterval(3600))])
            if case .work(let work) = tab.sleepHold { #expect(work.wakeups.count == 1) } else { Issue.record("вкладка с расписанием уснула бы") }
            tab.waits = nil
            #expect(tab.sleepHold == nil)
        }

        @Test func cutOffTurnKeepsTheTabAwakeUntilItIsSeen() async throws {
            let tab = try await tab()
            defer { tab.terminate() }
            // Claude Code ждет сброса лимита и продолжит сам: сон оборвал бы это, даже если сообщение закрыли
            tab.failure = .init(at: Date(), kind: .limit, code: "rate_limit", resets: Date().addingTimeInterval(3600))
            #expect(tab.sleepHold == .cut(resumes: true) && tab.shownStatus == "failed")
            tab.dismissFailure()
            #expect(tab.sleepHold == .cut(resumes: true) && tab.shownStatus == "idle")
            tab.failure = .init(at: Date().addingTimeInterval(1), kind: .server, code: "server_error")
            #expect(tab.sleepHold == .cut(resumes: false))
            tab.dismissFailure()
            #expect(tab.sleepHold == nil)
        }

        @Test func antigravityTabNeverSleeps() async throws {
            // продолжить сессию Antigravity и терминал нельзя
            let agy = try await self.tab(agent: .agy)
            defer { agy.terminate() }
            #expect(!agy.canSleep && agy.sleepHold != nil)
        }

        @Test func onlyTabsLeftAloneFallAsleep() async throws {
            let workspace = Workspace()
            let old = Date().addingTimeInterval(-3 * 3600)
            let idle = try await tab(sid: "1"), used = try await tab(sid: "2"), busy = try await tab(sid: "3"), remote = try await tab(sid: "4")
            let awake = try await tab(sid: "5"), front = try await tab(sid: "6")
            workspace.tabs = [idle, used, busy, remote, awake, front]
            defer { workspace.tabs.forEach { $0.terminate() } }
            workspace.selected = front.id
            busy.status = "busy"
            remote.remoteConnected = true
            awake.spec.awake = true
            for tab in [idle, busy, remote, awake, front] { tab.lastUsed = old }
            // по умолчанию не засыпает никто
            workspace.sleepIdle(after: nil, here: true)
            #expect(!workspace.tabs.contains { $0.asleep })
            workspace.sleepCheckedAt = .distantPast
            workspace.sleepIdle(after: 2 * 3600, here: true)
            #expect(workspace.tabs.map(\.asleep) == [true, false, false, false, false, false])
            // отсчет у работающей идет от конца работы
            #expect(busy.lastUsed > old)
            // человек отошел: заснет и открытая вкладка
            front.lastUsed = old
            workspace.sleepCheckedAt = .distantPast
            workspace.sleepIdle(after: 2 * 3600, here: false)
            #expect(front.asleep)
        }

        @Test func menuAsksAndChecksAgain() async throws {
            let real = TerminalTab.confirm
            defer { TerminalTab.confirm = real }
            let tab = try await tab()
            defer { tab.terminate() }
            var asked: [Question] = []
            TerminalTab.confirm = { asked.append($0); return false }
            tab.askSleep()
            try await wait { asked.count == 1 }
            #expect(!tab.asleep && asked.first?.text.contains("контекст") != asked.first?.text.contains("context"))
            // пока вопрос на экране, агента попросили с телефона
            TerminalTab.confirm = { asked.append($0); tab.status = "busy"; return true }
            tab.askSleep()
            try await wait { asked.count == 2 }
            #expect(!tab.asleep && tab.running)
            tab.status = "idle"
            TerminalTab.confirm = { asked.append($0); return true }
            tab.askSleep()
            try await wait { tab.asleep }
            #expect(tab.asleep && asked.count == 3)
        }

        /// Сессию открывают из списка: вкладка просыпается со своим маршрутом, а не с тем, что у сессии по умолчанию.
        @Test func openingItsSessionWakesTheTab() async throws {
            let workspace = Workspace()
            let tab = try await tab()
            workspace.tabs = [tab]
            defer { tab.terminate() }
            tab.sleep()
            try await wait { !tab.running }
            #expect(workspace.openSessions().tabs.count == 1 && Workspace.summary([tab], []) == "asleep")
            var spec = LaunchSpec(projectName: "p", projectPath: "/tmp", resumeId: sid)
            spec.direct = true
            workspace.launch(spec, state: AppState(), ui: UIState())
            try await wait { tab.running }
            #expect(tab.running && workspace.tabs.count == 1 && tab.spec.strict && !tab.spec.direct)
            // из окна сессий и статистики так же
            tab.status = "idle"
            tab.sleep()
            try await wait { !tab.running }
            workspace.launchFromAnotherWindow(spec, state: AppState(), ui: UIState())
            try await wait { tab.running }
            #expect(tab.running && workspace.tabs.count == 1 && tab.spec.strict && !tab.spec.direct)
        }

        /// С телефона сессию спящей вкладки открывают из списка сессий: маршрут, который он прислал, вкладку не меняет.
        @Test func phoneWakesTheTabItself() async throws {
            let workspace = Workspace()
            let tab = try await tab()
            workspace.tabs = [tab]
            defer { workspace.tabs.forEach { $0.terminate() } }
            #expect(workspace.remoteWake(sid) == nil)
            tab.sleep()
            try await wait { !tab.running }
            #expect(try workspace.remoteWake(sid)?.get() == tab.id.uuidString)
            try await wait { tab.running }
            #expect(tab.running && workspace.tabs.count == 1 && tab.spec.strict && !tab.spec.direct)
        }

        /// Прошлый набор вкладок возвращают, а его сессия спит: вкладка одна, спит дальше и маршрут у нее свой.
        @Test func reopeningThePreviousSetLeavesTheSleepingTabAlone() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let workspace = Workspace(files: TabFiles(folder: folder), routes: SessionRoutes(url: nil))
            let tab = try await tab()
            workspace.tabs = [tab]
            defer { workspace.tabs.forEach { $0.terminate() } }
            tab.sleep()
            try await wait { !tab.running }
            var old = LaunchSpec(projectName: "p", projectPath: "/tmp", resumeId: sid, demoScreen: "/dev/null")
            old.strict = false
            old.subscription = "old"
            workspace.finishRestore([(spec: old, selected: true, id: nil)])
            try await Task.sleep(for: .milliseconds(300))
            #expect(workspace.tabs.count == 1 && tab.asleep && !tab.waking && tab.spec.strict && tab.spec.subscription == nil)
            #expect(workspace.selected == tab.id)
        }

        /// Стоимости у бесплатной модели нет, но ответ пришел при нас.
        @Test func oriSessionWithAnAnswerCanSleep() async throws {
            let ori = try await tab(agent: .ori)
            defer { ori.terminate() }
            #expect(ori.sleepHold == .unsaved)
            ori.oriLastReply = "done"
            #expect(ori.sleepHold == nil)
        }

        @Test func enterWakesAndOtherKeysDoNot() async throws {
            let tab = try await tab()
            defer { tab.terminate() }
            _ = NSApplication.shared
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300), styleMask: .titled, backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = tab.view
            window.makeFirstResponder(tab.view)
            func key(_ code: UInt16, _ text: String) -> NSEvent? {
                NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: window.windowNumber, context: nil,
                                 characters: text, charactersIgnoringModifiers: text, isARepeat: false, keyCode: code)
            }
            tab.sleep()
            try await wait { !tab.running }
            let letter = try #require(key(0, "a")), enter = try #require(key(36, "\r"))
            try #require(letter.window === window)
            _ = AppTerminalView.handleTerminalKey(letter)
            #expect(tab.asleep && !tab.waking)
            #expect(AppTerminalView.handleTerminalKey(enter) == nil && (tab.waking || !tab.asleep))
            try await wait { tab.running }
            #expect(tab.running && !tab.asleep)
        }

        /// Файл для agentmeister ps, см. tests/test_live.py.
        @Test func sleepingTabsAreListedForTheCommandLine() async throws {
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: folder) }
            let files = TabFiles(folder: folder)
            let workspace = Workspace(files: files, routes: SessionRoutes(url: nil))
            workspace.finishRestore([])
            let tab = try await tab()
            workspace.tabs = [tab]
            defer { workspace.tabs.forEach { $0.terminate() } }
            #expect(!FileManager.default.fileExists(atPath: files.asleep.path))
            tab.sleep()
            workspace.saveAsleep()
            let data = try Data(contentsOf: files.asleep)
            let object = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
            let item = try #require((object["tabs"] as? [[String: Any]])?.first)
            #expect(object["app"] as? Int == Int(getpid()))
            #expect(item["session"] as? String == sid && item["tab"] as? String == tab.id.uuidString.lowercased() && item["cwd"] as? String == "/tmp")
            #expect(abs((item["since"] as? Double ?? 0) - Date().timeIntervalSince1970) < 60)
            #expect((try FileManager.default.attributesOfItem(atPath: files.asleep.path)[.posixPermissions] as? Int) == 0o600)
            // после перезапуска приложения она откроется как обычная
            try await wait { !tab.running }
            workspace.save()
            #expect(files.load { $0 }.tabs.map(\.sessionId) == [sid])
            workspace.close(tab.id)
            workspace.saveAsleep()
            #expect(!FileManager.default.fileExists(atPath: files.asleep.path))
        }
    }
}
