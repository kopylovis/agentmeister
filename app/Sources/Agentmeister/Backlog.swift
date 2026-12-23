import AppKit
import SwiftUI

/// Задача бэклога, с которой начата вкладка. Связь держится на тексте: номера сдвигаются, когда другую задачу
/// отмечают сделанной. Это только метка «в работе»: из tabs.json и запроса файлом она может прийти любой, поэтому
/// ничего, кроме отметки задачи по клику, от нее не зависит.
struct TodoLink: Codable, Hashable {
    /// Папка проекта, в чьем бэклоге задача.
    var project: String
    var text: String
}

/// Где вкладка с задачей: еще не начинала ход, идет ход, ход кончился, задача еще открыта и о ней пора спросить.
enum TodoTurn: Equatable {
    case none, working, ended, asked

    /// Ход считается с перехода в busy: задачу могли вставить во вкладку посреди чужого хода, и его конец не о ней.
    func next(from old: String?, to new: String?) -> TodoTurn {
        if new == "busy" { return old == "busy" ? self : .working }
        // вкладку перезапустили посреди хода: первый idle новой сессии это не его конец
        if new == nil { return self == .working ? .none : self }
        if self == .working, new == "idle" || new == "shell" { return .ended }
        return self
    }
}

extension SheetDraft {
    /// Черновик листа с задачей бэклога. Недописанный текст пользователя остается, задача встает под ним.
    func adding(_ link: TodoLink) -> SheetDraft {
        let own = text.trimmingCharacters(in: .whitespacesAndNewlines)
        var out = self
        out.todo = link
        if own.isEmpty || own == todo?.text {
            out.text = link.text
        } else if !own.contains(link.text) {
            out.text = own + "\n\n" + link.text
        }
        return out
    }

    /// Что оставить, когда лист закрыли без запуска: нетронутая задача и так лежит в бэклоге, и следующий ⌘N ее не
    /// показывает.
    var kept: SheetDraft {
        guard let todo, images.isEmpty, text.trimmingCharacters(in: .whitespacesAndNewlines) == todo.text else { return self }
        return SheetDraft()
    }

    /// Задача, с которой пойдет вкладка: проект в листе могли сменить, а текст стереть.
    func link(in project: String) -> TodoLink? {
        todo.flatMap { $0.project == project && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? $0 : nil }
    }
}

extension RemoteInput {
    /// Встанет ли вставка в строку ввода агента. В диалоге и в переписке по Ctrl+O ее буквы стали бы клавишами, а без
    /// bracketed paste (агент еще запускается) каждый перевод строки нажал бы Enter.
    static func takesPaste(_ text: String, screen lines: [String], bracketed: Bool, agent: String, waiting: Bool) -> Bool {
        !transcript(lines) && !dialogOpen(lines, agent: agent, waiting: waiting) && (bracketed || !text.contains("\n"))
    }
}

extension AppState {
    /// Проект, в чьем бэклоге задачи этой папки.
    func backlogOwner(_ path: String) -> String { project(containing: path)?.path ?? path }
}

extension Workspace {
    /// Идущая вкладка, начатая с этой задачи.
    func tab(with todo: TodoLink) -> TerminalTab? { tabs.first { $0.running && $0.spec.todo == todo } }

    /// Во вкладке агент, и текст встанет в его строку ввода. Ждущий ответа не подходит: текст ушел бы в его вопрос.
    func takesPrompt(_ tab: TerminalTab) -> Bool {
        tab.running && tab.spec.utility == nil && !tab.spec.terminal && tab.status != "waiting"
    }

    /// Вкладка агента этого проекта, в чью строку ввода встанет текст: выбранная, а если она о другом, другая.
    func promptTarget(in path: String, state: AppState) -> TerminalTab? {
        let owner = state.backlogOwner(path)
        func fits(_ tab: TerminalTab) -> Bool { takesPrompt(tab) && state.backlogOwner(tab.spec.projectPath) == owner }
        return current.flatMap { fits($0) ? $0 : nil } ?? tabs.first(where: fits)
    }

    /// Текст в строку ввода вкладки, как вставка из буфера: отправляет его человек. Уже стоящий второй раз не встает.
    /// Окно и вкладка выходят вперед. false: сейчас вставлять некуда, почему, видно на самой вкладке.
    @discardableResult
    func paste(_ text: String, into tab: TerminalTab, ui: UIState) -> Bool {
        guard tab.running, let text = RemoteInput.clean(text) else { return false }
        ui.projectScreen = nil
        selected = tab.id
        Workspace.bringMainWindowForward()
        tab.view.window?.makeFirstResponder(tab.view)
        let screen = tab.view.terminalContentSnapshot(region: .viewport)
        guard RemoteInput.takesPaste(text, screen: screen.map { RemoteInput.screenLines($0.rows) } ?? [],
                                     bracketed: screen?.inputState.bracketedPasteMode == true,
                                     agent: RouteTarget(tab.spec.agent).rawValue, waiting: tab.status == "waiting") else {
            NSSound.beep()
            return false
        }
        if !RemoteInput.holds(remoteScreen(tab.id.uuidString, from: nil, to: nil)?.draft, note: text) { tab.view.pasteText(text) }
        return true
    }

    /// Лист новой сессии или параллельной задачи с задачей в поле запроса. Запускает его человек.
    func start(_ todo: TodoLink, parallel: Bool, ui: UIState) {
        ui.newSessionProject = todo.project
        if parallel {
            ui.parallelDraft = ui.parallelDraft.adding(todo)
            ui.showParallel = true
        } else {
            ui.newSessionDraft = ui.newSessionDraft.adding(todo)
            ui.showNewSession = true
        }
    }

    func insert(_ todo: TodoLink, into tab: TerminalTab, ui: UIState) {
        if paste(todo.text, into: tab, ui: ui) { link(todo, to: tab) }
    }

    func link(_ todo: TodoLink?, to tab: TerminalTab) {
        guard tab.spec.todo != todo else { return }
        // spec меняется внутри вкладки, а строки бэклога следят за набором вкладок
        objectWillChange.send()
        tab.spec.todo = todo
        tab.todoTurn = .none
        // задачу начали здесь снова: прошлое «Скрыть» было не о ней
        tab.dismissedAlerts.remove(tab.todoAlert)
        save()
    }
}

extension TerminalTab {
    var todoAlert: String { "todo-" + (spec.todo?.text ?? "") }

    /// Статус вкладки сменился: ход с задачей мог начаться или кончиться.
    func trackTodo(from old: String?) {
        guard let todo = spec.todo else { return }
        let next = todoTurn.next(from: old, to: status)
        guard next != todoTurn else { return }
        todoTurn = next
        if next == .ended { askAboutTodo(todo) }
    }

    /// Ход кончился: спросить о задаче, если она еще открыта. Ее могли закрыть агент или другая сессия, тогда метка не
    /// нужна. Бэклог не прочитался: вопроса нет.
    func askAboutTodo(_ todo: TodoLink) {
        guard !dismissedAlerts.contains(todoAlert) else { return }
        Task {
            let data: ProjectData? = await Backend.json(["app-state", "project", todo.project])
            guard let todos = data?.todos, spec.todo == todo else { return }
            if !todos.contains(where: { !$0.done && $0.text == todo.text }) {
                Workspace.main?.link(nil, to: self)
            } else if todoTurn == .ended {
                todoTurn = .asked
            }
        }
    }
}

/// Отметка задач из приложения. revision растет, когда бэклог поменяли отсюда: панели перечитывают его.
@MainActor
final class Backlog: ObservableObject {
    static let shared = Backlog()
    @Published private(set) var revision = 0

    /// Задача называется текстом, а не номером: список мог поменяться в другой сессии, пока он на экране.
    func markDone(_ text: String, in path: String, backend: Backend, workspace: Workspace) async {
        let done = await backend.perform(["todo", "-p", path, "done", text])
        if done {
            let link = TodoLink(project: backend.state.backlogOwner(path), text: text)
            for tab in workspace.tabs where tab.spec.todo == link { workspace.link(nil, to: tab) }
        }
        revision += 1
    }

    func add(_ text: String, in path: String, backend: Backend) async {
        _ = await backend.perform(["todo", "-p", path, "add", text])
        revision += 1
    }
}

/// Задача в правой панели и на экране проекта. Сделанной ее отмечает только квадратик, под курсором появляется «Начать».
struct BacklogRow: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let item: ProjectData.Todo
    let path: String
    var numbered = false
    @State private var hover = Demo.active && Demo.scene.hasPrefix("backlog-start")

    var l: L { L(backend.state.lang) }

    private var link: TodoLink { TodoLink(project: backend.state.backlogOwner(path), text: item.text) }

    var body: some View {
        let tab = item.done ? nil : workspace.tab(with: link)
        let lit = hover && (!Demo.active || item.n == 1)
        HStack(alignment: .top, spacing: 8) {
            Button {
                Task { await Backlog.shared.markDone(item.text, in: path, backend: backend, workspace: workspace) }
            } label: {
                Image(systemName: item.done ? "checkmark.square.fill" : "square")
                    .foregroundStyle(item.done ? Ink.faint : Ink.muted)
            }
            .buttonStyle(.hover(4))
            .disabled(item.done)
            .help(item.done ? "" : l.t("Отметить сделанной", "Mark done"))
            .accessibilityLabel(l.t("Отметить сделанной: ", "Mark done: ") + item.text)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.text)
                    .strikethrough(item.done)
                    .foregroundStyle(item.done ? Ink.faint : Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
                if let tab { TodoProgress(tab: tab, here: workspace.selected == tab.id && !ui.screenOpen, l: l) { show(tab) } }
            }
            Spacer(minLength: 0)
            if numbered, let n = item.n {
                Text("#\(n)").font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint)
            }
        }
        .mask { shade(lit && !item.done && tab == nil) }
        .font(.system(size: 12))
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(lit && !item.done ? Ink.card : .clear))
        // кнопка лежит поверх конца строки: место под нее не держим, и текст под курсором не переносится заново. Она
        // прозрачная, а не убранная: меню открыто, курсор со строки ушел, и пункты должны сработать
        .overlay(alignment: .topTrailing) {
            if !item.done && tab == nil { startMenu.opacity(lit ? 1 : 0).padding(2) }
        }
        .contentShape(Rectangle())
        .onHover { if !Demo.active { hover = $0 } }
        .contextMenu {
            if !item.done {
                if let tab {
                    Button(l.t("К вкладке", "Go to tab")) { show(tab) }
                    Button(l.t("Снять «в работе»", "Clear \"in progress\"")) { workspace.link(nil, to: tab) }
                    Divider()
                }
                startItems
            }
        }
    }

    /// Под кнопкой конец первой строки растворяется, а не торчит из-под нее обрезанным словом.
    private func shade(_ on: Bool) -> some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                Rectangle()
                if on {
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing).frame(width: 24)
                    Color.clear.frame(width: 76)
                }
            }
            .frame(height: 18)
            Rectangle()
        }
    }

    private func show(_ tab: TerminalTab) {
        ui.projectScreen = nil
        workspace.selected = tab.id
    }

    private var startMenu: some View {
        Menu { startItems } label: {
            HStack(spacing: 4) {
                Text(l.t("Начать", "Start"))
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.white)
            .padding(.horizontal, 9)
            .frame(height: 20)
            .background(Capsule().fill(Color.accentColor))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.hoverCapsule(.brighten))
        .menuIndicator(.hidden)
        .fixedSize()
        .help(l.t("Текст задачи встанет в запрос, отправишь его сам", "The task text goes to the prompt, you send it yourself"))
    }

    @ViewBuilder private var startItems: some View {
        let project = backend.state.project(containing: path)
        let target = workspace.promptTarget(in: path, state: backend.state)
        Button(l.t("В новой вкладке", "In a new tab")) { workspace.start(link, parallel: false, ui: ui) }
            .disabled(project == nil)
        Button(l.t("Параллельно, в своем worktree", "In parallel, in its own worktree")) { workspace.start(link, parallel: true, ui: ui) }
            .disabled(project?.isHome != false || !backend.state.hasAgent(.claude))
        Button(target == nil || target === workspace.current
               ? l.t("Вставить в текущую вкладку", "Insert into the current tab")
               : l.t("Вставить во вкладку «\(short(target))»", "Insert into the tab \"\(short(target))\"")) {
            if let target { workspace.insert(link, into: target, ui: ui) }
        }
        .disabled(target == nil)
    }

    private func short(_ tab: TerminalTab?) -> String {
        let title = tab?.title ?? ""
        return title.count > 40 ? title.prefix(40) + "…" : title
    }
}

/// «в работе» под задачей и переход к ее вкладке.
private struct TodoProgress: View {
    @ObservedObject var tab: TerminalTab
    /// Эта вкладка и так на экране.
    let here: Bool
    let l: L
    let show: () -> Void

    var body: some View {
        if tab.running {
            if here {
                face(l.t("в работе в этой вкладке", "in progress in this tab")).foregroundStyle(Ink.teal)
            } else {
                Button(action: show) { face(l.t("в работе: ", "in progress: ") + tab.title) }
                    .buttonStyle(.textLink(Ink.teal))
                    .help(l.t("Перейти к вкладке", "Go to the tab"))
            }
        }
    }

    private func face(_ text: String) -> some View {
        HStack(spacing: 5) {
            SessionDot(status: tab.status, size: 6)
            Text(text).lineLimit(1)
        }
        .font(.system(size: 11))
    }
}

/// Бэклог проекта на его экране: поле новой задачи и список с недавно сделанными.
struct BacklogSection: View {
    @EnvironmentObject var backend: Backend
    let path: String
    let todos: [ProjectData.Todo]
    @ObservedObject private var backlog = Backlog.shared
    @State private var newTask = ""

    var l: L { L(backend.state.lang) }

    var body: some View {
        let open = todos.filter { !$0.done }.count
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(l.t("Бэклог", "Backlog")).font(.system(size: 14, weight: .semibold))
                Spacer()
                Text(l.t("открыто \(open)", "\(open) open")).font(.system(size: 12)).foregroundStyle(Ink.faint)
            }
            .help(l.t("Тот же бэклог видят /todo и агенты через MCP.", "The same backlog is shared with /todo and with agents through MCP."))
            TextField(l.t("Добавить задачу", "Add a task"), text: $newTask)
                .textFieldStyle(.roundedBorder)
                .onSubmit(addTask)
            VStack(alignment: .leading, spacing: 4) {
                ForEach(todos, id: \.self) { BacklogRow(item: $0, path: path, numbered: true) }
            }
            .padding(.horizontal, -4)
        }
        .onChange(of: backlog.revision) { Task { await ProjectInfo.shared.reload(path) } }
    }

    private func addTask() {
        let text = newTask.trimmingCharacters(in: .whitespaces)
        guard !text.isEmpty else { return }
        newTask = ""
        Task { await backlog.add(text, in: path, backend: backend) }
    }
}

/// Строка под полем запроса в листах: вкладка начнется с задачи бэклога. Крестик оставляет текст и снимает связь.
struct TodoLinkLine: View {
    @Binding var todo: TodoLink?
    let l: L

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "checklist").font(.system(size: 11))
            Text(l.t("Задача из бэклога, будет в работе, пока открыта вкладка", "A backlog task, in progress while the tab is open"))
            Button { todo = nil } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).frame(width: 16, height: 16)
            }
            .buttonStyle(.hoverCircle())
            .help(l.t("Не связывать с задачей", "Don't link to the task"))
            .accessibilityLabel(l.t("Не связывать с задачей", "Don't link to the task"))
        }
        .font(.system(size: 12))
        .foregroundStyle(Ink.muted)
        .padding(.horizontal, 14)
    }
}

extension Backlog {
    /// Сцены backlog-…: «Начать» под курсором, задача в работе, лист с задачей и вопрос после хода.
    func demo(_ scene: String, workspace: Workspace, ui: UIState, state: AppState) async {
        guard let tab = workspace.current, let data: ProjectData = await Backend.json(["app-state", "project", tab.spec.projectPath]) else { return }
        let links = (data.todos ?? []).filter { !$0.done }.map { TodoLink(project: state.backlogOwner(tab.spec.projectPath), text: $0.text) }
        guard links.count > 1 else { return }
        switch scene {
        case "backlog-sheet": workspace.start(links[0], parallel: false, ui: ui)
        case "backlog-parallel": workspace.start(links[0], parallel: true, ui: ui)
        case "backlog-done":
            workspace.link(links[0], to: tab)
            tab.todoTurn = .asked
        default:
            if let other = workspace.tabs.last(where: { $0.spec.agent == .claude && !$0.spec.terminal }) { workspace.link(links[1], to: other) }
            if scene.contains("project") { ui.projectScreen = links[0].project }
        }
    }
}
