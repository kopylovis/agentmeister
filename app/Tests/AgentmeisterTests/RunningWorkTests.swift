import Foundation
import Testing
@testable import Agentmeister

struct RunningWorkTests {
    /// Дерево процессов: pid, родитель, путь программы, argv.
    private func jobs(_ tree: [(pid_t, pid_t, [String])]) -> [String] {
        RunningWork.jobs(under: 1, shell: "zsh", children: { pid in tree.filter { $0.1 == pid }.map(\.0) },
                         arguments: { pid in tree.first { $0.0 == pid }.flatMap { $0.2.count > 1 ? $0.2 : nil } },
                         path: { pid in tree.first { $0.0 == pid }?.2.first })
    }

    /// Программе от root macOS аргументы не отдает, и вкладка с идущим sudo закрывалась без вопроса.
    @Test func programsOfRootAreNamedByTheirPath() {
        #expect(jobs([(2, 1, ["/bin/zsh", "zsh", "-l"]), (3, 2, ["/usr/bin/sudo"]), (4, 3, ["/usr/bin/tail"]), (5, 2, ["/bin/sh"])]) == ["sudo"])
        #expect(ProcessTree.arguments(of: 1) == nil && ProcessTree.path(of: 1) == "/sbin/launchd")
        // завершившийся процесс, который еще не убрали, работой не считается
        let ended = Process()
        ended.executableURL = URL(fileURLWithPath: "/usr/bin/true")
        #expect((try? ended.run()) != nil)
        ended.waitUntilExit()
        #expect(ProcessTree.path(of: ended.processIdentifier) == nil)
    }

    @Test func idleTerminalHasNothingToLose() {
        #expect(jobs([(2, 1, ["/bin/zsh", "/bin/zsh", "-l"]), (3, 2, ["/opt/gitstatusd-darwin-arm64", "gitstatusd", "-s"]),
                      (4, 2, ["/bin/zsh", "-zsh"])]).isEmpty)
        #expect(jobs([]).isEmpty)
    }

    /// У вкладки, чей процесс не создался, pid 0, а под ним все программы Mac.
    @Test func tabWithoutAProcessNamesNothing() {
        let tree: [(pid_t, pid_t, String)] = [(1, 0, "launchd"), (2, 1, "zsh"), (3, 2, "vim")]
        #expect(RunningWork.jobs(under: 0, shell: "zsh", children: { pid in tree.filter { $0.1 == pid }.map(\.0) },
                                 arguments: { pid in tree.first { $0.0 == pid }.map { [$0.2, $0.2] } }).isEmpty)
    }

    @Test func serverBehindTheProxyLauncherIsNamedOnce() {
        // оболочка под agentmeister proxy run, npm и его node: называем только npm
        #expect(jobs([(2, 1, ["/usr/bin/python3", "python3", "proxy.py"]), (3, 2, ["/bin/zsh", "/bin/zsh", "-l"]),
                      (4, 3, ["/opt/homebrew/bin/node", "npm run dev"]), (5, 4, ["/opt/homebrew/bin/node", "node", "server.js"])])
            == ["npm run dev"])
    }

    @Test func jobsStartedFromAScriptAreFound() {
        #expect(jobs([(2, 1, ["/bin/zsh", "zsh", "-l"]), (3, 2, ["/bin/bash", "bash", "run.sh"]),
                      (4, 3, ["/usr/bin/tail", "tail", "-f", "log"]), (5, 2, ["/usr/bin/vim", "vim", "a.txt"])])
            == ["vim a.txt", "tail -f log"])
    }

    @Test func questionNamesWhatStops() {
        let l = L("ru"), work = RunningWork(answering: true, agents: ["Проверка тестов"], commands: ["a", "b", "c", "d"])
        #expect(work.text(l) == "Агент может быть посреди ответа. Фоновые агенты: Проверка тестов. Запущено: a, b, c и еще 1.")
        #expect(RunningWork().isEmpty && RunningWork().text(l).isEmpty && !work.isEmpty)
        #expect(RunningWork.short(String(repeating: "x", count: 60)).count == 48)
    }

    /// Главный агент свободен, пока идет workflow, и вкладка закрывалась без вопроса вместе с десятком его агентов.
    @Test func questionNamesRunningWorkflows() {
        let ru = L("ru"), en = L("en")
        let review = RunningWork.Flow(id: "wf_1", name: "webhook-fixes", agents: 4), build = RunningWork.Flow(id: "wf_2", name: "api-review", agents: 3)
        let work = RunningWork(flows: [review, build], commands: ["npm run dev"])
        #expect(!work.isEmpty)
        #expect(work.text(ru) == "Остановятся workflow: webhook-fixes (работают 4 агента), api-review (работают 3 агента). Запущено: npm run dev.")
        #expect(work.text(en) == "These workflows stop: webhook-fixes (4 agents working), api-review (3 agents working). Running: npm run dev.")
        func one(_ n: Int, _ l: L) -> String { RunningWork(flows: [.init(id: "w", name: "a", agents: n)]).text(l) }
        #expect(one(1, ru) == "Остановится workflow: a (работает 1 агент)." && one(21, ru).contains("(работает 21 агент)"))
        #expect(one(11, ru).contains("(работают 11 агентов)") && one(0, ru) == "Остановится workflow: a.")
        #expect(one(1, en) == "This workflow stops: a (1 agent working).")
        // пока вопрос был на экране, начался еще один: спрашиваем снова. Другое число агентов в том же workflow не новость
        var asked = 0
        #expect(RunningWork.agreed(to: RunningWork(flows: [review]), now: { RunningWork(flows: [review, build]) }) { _ in asked += 1; return true } && asked == 2)
        asked = 0
        let later = RunningWork(flows: [.init(id: "wf_1", name: "webhook-fixes", agents: 5)])
        #expect(RunningWork.agreed(to: RunningWork(flows: [review]), now: { later }) { _ in asked += 1; return true } && asked == 1)
    }
}
