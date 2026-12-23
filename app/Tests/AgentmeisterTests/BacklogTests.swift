import AppKit
import Foundation
import Testing
@testable import Agentmeister

private let task = TodoLink(project: "/tmp/p", text: "Описать заголовок ключа")

private func spec(_ path: String = "/tmp/p", todo: TodoLink? = nil) -> LaunchSpec {
    var spec = LaunchSpec(projectName: "p", projectPath: path, agent: .claude, demoScreen: "/dev/null")
    spec.todo = todo
    return spec
}

@MainActor struct BacklogTests {
    @Test func turnIsOverOnlyAfterItBeganWithTheTask() {
        func run(_ statuses: [String?], from first: String? = nil) -> TodoTurn {
            var turn = TodoTurn.none, old = first
            for status in statuses {
                turn = turn.next(from: old, to: status)
                old = status
            }
            return turn
        }
        #expect(run(["busy", "waiting", "busy", "idle"]) == .ended)
        #expect(run(["busy", "shell"]) == .ended)
        #expect(run(["idle"]) == .none)
        // задачу вставили посреди чужого хода: его конец не о ней, следующий ход о ней
        #expect(run(["busy", "idle"], from: "busy") == .none)
        #expect(run(["idle", "busy", "idle"], from: "busy") == .ended)
        // перезапуск посреди хода: новая сессия сразу свободна, но ход не кончился
        #expect(run(["busy", nil, "idle"]) == .none)
        #expect(run(["busy", nil, "busy", "idle"]) == .ended)
        #expect(TodoTurn.asked.next(from: "idle", to: nil) == .asked)
        #expect(TodoTurn.asked.next(from: "idle", to: "busy") == .working)
        #expect(TodoTurn.asked.next(from: "idle", to: "shell") == .asked)
    }

    @Test func draftKeepsWhatTheUserWrote() {
        #expect(SheetDraft().adding(task) == SheetDraft(text: task.text, todo: task))
        let own = SheetDraft(text: "свой запрос", images: [URL(fileURLWithPath: "/tmp/a.png")]).adding(task)
        #expect(own.text == "свой запрос\n\n" + task.text && own.images.count == 1 && own.todo == task)
        // та же задача второй раз не дописывается, нетронутая уступает место другой
        #expect(own.adding(task).text == own.text)
        let other = TodoLink(project: "/tmp/p", text: "Другая")
        #expect(SheetDraft().adding(task).adding(other) == SheetDraft(text: "Другая", todo: other))
        // закрыли, ничего не дописав: в следующий ⌘N задача не лезет
        #expect(SheetDraft().adding(task).kept == SheetDraft())
        #expect(own.kept == own)
        #expect(own.existing { _ in true }.todo == task)
    }

    @Test func linkNeedsTheSameProjectAndSomeText() {
        var draft = SheetDraft().adding(task)
        #expect(draft.link(in: "/tmp/p") == task)
        #expect(draft.link(in: "/tmp/other") == nil)
        draft.text = "  "
        #expect(draft.link(in: "/tmp/p") == nil)
        #expect(SheetDraft(text: "свой запрос").link(in: "/tmp/p") == nil)
    }

    @Test func taskStaysInProgressAcrossARestart() throws {
        let saved = Workspace.SavedTab(spec(todo: task), sessionId: "a", selected: true, id: nil)
        let back = try JSONDecoder().decode(Workspace.SavedTab.self, from: JSONEncoder().encode(saved))
        #expect(back.spec(resume: "a", routes: SessionRoutes(url: nil)).todo == task)
        // tabs.json версии без задач
        let old = Data(#"{"projectName":"p","projectPath":"/tmp/p","agent":"claude","direct":false,"selected":true}"#.utf8)
        #expect(try JSONDecoder().decode(Workspace.SavedTab.self, from: old).spec(resume: nil, routes: SessionRoutes(url: nil)).todo == nil)
    }

    @Test func taskIsFoundByItsTextWhileTheTabLives() {
        _ = NSApplication.shared
        let workspace = Workspace()
        let plain = TerminalTab(spec: spec()), started = TerminalTab(spec: spec("/tmp/.worktrees/p/x", todo: task))
        defer { [plain, started].forEach { $0.terminate() } }
        workspace.tabs = [plain, started]
        #expect(workspace.tab(with: task) === started)
        #expect(workspace.tab(with: .init(project: "/tmp/other", text: task.text)) == nil)
        workspace.link(nil, to: started)
        workspace.link(task, to: plain)
        #expect(workspace.tab(with: task) === plain)
        plain.running = false
        #expect(workspace.tab(with: task) == nil)
    }

    @Test func anotherTabLikeThisOneHasNoTask() {
        let again = spec(todo: task).repeated
        #expect(again.todo == nil && again.projectPath == "/tmp/p" && again.agent == .claude)
    }

    @Test func hiddenQuestionComesBackWhenTheTaskIsStartedAgain() {
        _ = NSApplication.shared
        let workspace = Workspace(), tab = TerminalTab(spec: spec(todo: task))
        defer { tab.terminate() }
        workspace.tabs = [tab]
        tab.dismissedAlerts = [tab.todoAlert, "other"]
        workspace.link(nil, to: tab)
        workspace.link(task, to: tab)
        #expect(tab.dismissedAlerts == ["other"])
    }

    @Test func textIsNotTypedIntoADialog() {
        let field = ["⏺ Готово", "────────────", "❯ ", "────────────", "  ? for shortcuts"]
        func takes(_ text: String, _ lines: [String], bracketed: Bool = true, agent: String = "claude", waiting: Bool = false) -> Bool {
            RemoteInput.takesPaste(text, screen: lines, bracketed: bracketed, agent: agent, waiting: waiting)
        }
        #expect(takes("a\nb", field))
        // агент еще запускается: строки ушли бы ему по одной, каждая с Enter
        #expect(!takes("a\nb", [], bracketed: false))
        #expect(takes("a", [], bracketed: false))
        #expect(!takes("a", ["⏺ Готово", "  Showing detailed transcript · ctrl+o to toggle"]))
        #expect(!takes("a", ["Do you want to proceed?"], waiting: true))
        // у Codex статуса нет, вопрос видно только на экране
        #expect(!takes("a", ["• Queued follow-up inputs", "1 of 2", "Choose a color?", "› 1. Red", "2. Blue",
                             "enter submit   ⌃] skip   ⇧→ main prompt   ⇧← next question"], agent: "codex"))
    }

    @Test func taskGoesToAFreeAgentOfTheProject() {
        _ = NSApplication.shared
        let workspace = Workspace(), state = AppState()
        let other = TerminalTab(spec: spec("/tmp/other")), first = TerminalTab(spec: spec()), second = TerminalTab(spec: spec())
        let shell = TerminalTab(spec: .terminal(name: "p", path: "/tmp/p", direct: true))
        let tabs = [other, shell, first, second]
        defer { tabs.forEach { $0.terminate() } }
        workspace.tabs = tabs
        workspace.selected = second.id
        #expect(workspace.promptTarget(in: "/tmp/p", state: state) === second)
        // вопрос агента: текст ушел бы в него
        second.status = "waiting"
        #expect(workspace.promptTarget(in: "/tmp/p", state: state) === first)
        workspace.selected = other.id
        #expect(workspace.promptTarget(in: "/tmp/p", state: state) === first)
        workspace.tabs = [other, shell]
        #expect(workspace.promptTarget(in: "/tmp/p", state: state) == nil)
    }
}
