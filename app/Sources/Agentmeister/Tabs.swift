import AppKit
import Darwin
import notify
import Quartz
import SwiftTerm
import UniformTypeIdentifiers

/// Ссылка на сессию Remote Control, как ее строит Claude Code: claude.ai/code/<id>, где cse_ в начале id
/// заменяется на session_.
enum RemoteControlLink {
    static func url(_ bridgeSessionId: String) -> URL? {
        guard bridgeSessionId.range(of: #"^(session|cse)_[A-Za-z0-9_-]{1,184}\z"#, options: .regularExpression) != nil
        else { return nil }
        let id = bridgeSessionId.hasPrefix("cse_") ? "session_" + bridgeSessionId.dropFirst(4) : bridgeSessionId
        return URL(string: "https://claude.ai/code/" + id)
    }
}

/// Что запустить во вкладке. agentmeister сам поднимает proxy, sandbox-exec и агента, как во вкладке iTerm2.
struct LaunchSpec: Hashable {
    /// Цель маршрута по умолчанию: терминал или агент вкладки.
    var routeTarget: RouteTarget { terminal ? .terminal : RouteTarget(agent) }

    /// Маршрут по умолчанию цели этой вкладки: напрямую или через подписку из настроек.
    mutating func applyDefaultRoute(_ state: AppState) {
        direct = state.routeDirect(routeTarget)
        subscription = direct ? nil : state.defaultSubscription(routeTarget)
        strict = state.proxy?.strict == true
    }

    /// Маршрут вкладки, которую попросил открыть агент из вкладки requester. С настроенным proxy такая вкладка
    /// всегда идет через него: запрос файлом может подделать и сессия из песочницы, и напрямую она бы из нее вышла.
    /// Вкладка только через одну подписку открывает новую через нее же. Иначе inherit (как у requester) идет по
    /// очереди по всем подпискам, а без него через подписку Claude по умолчанию. Без proxy песочницы нет, и
    /// вкладка идет напрямую.
    mutating func route(for requester: LaunchSpec, inherit: Bool, state: AppState) {
        guard state.proxy?.configured == true else {
            direct = true
            subscription = nil
            return
        }
        direct = false
        // строгая сессия открывает строгие вкладки, как open_claude в терминале
        strict = requester.strict || state.proxy?.strict == true
        if requester.proxied, let only = requester.subscription {
            subscription = only
        } else {
            subscription = inherit ? nil : state.defaultSubscription(routeTarget)
        }
    }

    enum Agent: String, CaseIterable {
        case claude, codex, agy, ori

        var name: String {
            switch self {
            case .claude: return "Claude Code"
            case .codex: return "Codex"
            case .agy: return "Antigravity"
            case .ori: return "Ori Code"
            }
        }

        /// Работает, но еще не проверен как следует: у выбора и настроек такого агента стоит пометка.
        var experimental: Bool { self == .agy || self == .ori }

        /// Имя в переключателях, где мало места: Ori без Code.
        var shortName: String { self == .ori ? "Ori" : name }
    }

    var projectName: String
    var projectPath: String
    var agent: Agent = .claude
    var direct = false
    /// Подписка proxy, только через которую идет вкладка (agentmeister -x <имя>). Nil значит каскад по всем.
    var subscription: String? = nil
    /// Строгий режим proxy (-x --strict): у Claude Code нет прямой сети и DNS, кроме localhost. Только у Claude.
    /// Новая вкладка строгая, если строгий режим включен для всех сессий: аргументы вкладки всегда несут --strict или
    /// --no-strict, и без этого вкладки из экрана проекта, листа новой вкладки, возобновления и с телефона шли с
    /// --no-strict мимо настройки. Восстановленные и переключенные в меню вкладки ставят свое значение сами.
    var strict = LaunchSpec.strictForNewTabs

    /// Строгий режим для всех сессий из настроек proxy; Backend обновляет при каждой загрузке состояния.
    nonisolated(unsafe) static var strictForNewTabs = false
    /// Строгая ли эта вкладка на деле: строгим бывает только Claude Code через proxy.
    var strictSandbox: Bool { strict && !direct && agent == .claude && utility == nil && !terminal }
    /// id сессии Claude Code или треда Codex, который продолжить. nil значит новая сессия.
    var resumeId: String?
    /// Маршрут взят из записи об этой сессии (SessionRoutes), а не из настроек.
    var routeRemembered = false
    /// id новой сессии Ori Code. Его задает сама вкладка (ori code --session создает сессию с этим id), поэтому
    /// вкладка знает свою сессию сразу и перезапуск продолжает ее.
    var oriSession: String?
    /// Модель новой сессии Ori Code из листа New session. Nil: модель по умолчанию (OriModels.defaultModel).
    var oriModel: String?
    var firstPrompt = ""
    /// Картинки к первому запросу новой сессии, пути к файлам. Claude Code получает их в тексте запроса,
    /// Codex флагом --image. Нужны один раз, как и firstPrompt.
    var images: [String] = []
    /// Служебная вкладка: agentmeister с этими аргументами вместо агента (proxy setup, lid setup и т. п.).
    /// Такие вкладки не восстанавливаются после перезапуска.
    var utility: [String]?
    /// Claude Code с --remote-control: вопросы сессии приходят в приложение Claude на телефоне.
    var remoteControl = false
    /// Не давать Mac уснуть, пока идет сессия. Держит caffeinate, который запускает само приложение.
    var awake = false
    /// Дополнительные флаги агента после --, например --resume <id> --fork-session для форка разговора.
    var extraFlags: [String] = []
    /// Служебная команда запускается как есть, без agentmeister впереди: вход напрямую из диалога входа.
    var bare = false
    /// Вход из диалога входа: страницу, которую агент открывает сам, BROWSER всегда отдает приложению,
    /// а диалог открывает ее там, где выбрано. Маршрут при этом любой.
    var signInDialog = false
    /// Вкладка агента, чьей подзадачей открыта эта: параллельная задача в своем worktree. Подзадачи показываются
    /// рядом под вкладкой агента, а не в общей полосе.
    var parent: UUID?
    /// Вкладка терминала без агента: shell входа в папке проекта. Через proxy это agentmeister proxy run в строгой
    /// песочнице, как у Codex: сеть только через mihomo и сокет ssh-agent, напрямую не уходит ничего. git по ssh
    /// идет через mihomo (GIT_SSH_COMMAND). Напрямую это сам shell. Собирает ее LaunchSpec.terminal.
    var terminal = false
    /// Только демо для скриншотов: вместо агента вкладка печатает этот файл.
    var demoScreen: String?

    var codexSession: Bool { agent == .codex && utility == nil && !terminal }

    /// Codex сам сообщает терминалу, что ждет решения: вопрос, одобрение или вопрос плана. Других уведомлений нет,
    /// поэтому звонок BEL во вкладке Codex значит вопрос, и вкладка играет звук вопроса (AppTerminalView.bell).
    /// Codex звонит, только когда терминал не в фокусе. OSC 777 SwiftTerm приложению не отдает.
    static let codexQuestionFlags = ["-c", #"tui.notifications=["approval-requested","plan-mode-prompt","async-question"]"#,
                                     "-c", #"tui.notification_method="bel""#]
    var claudeSession: Bool { agent == .claude && utility == nil && !terminal }
    var oriCode: Bool { agent == .ori && utility == nil && !terminal }
    /// ⌘⇧T переводит строку ввода через внешний редактор: Claude Code, Codex и Ori Code открывают его по Ctrl+G.
    var translatesInput: Bool { claudeSession || codexSession || oriCode }

    /// Идет ли вкладка через proxy: обычная сессия без -d или служебная agentmeister proxy run.
    var proxied: Bool {
        if let utility { return utility.starts(with: ["proxy", "run"]) }
        return !direct
    }

    /// Служебная вкладка входа в агента (claude auth login, codex login).
    var signIn: Bool { utility?.contains("login") ?? false }

    /// Запрос последним словом после "--": без него список с дефиса агент не примет, а текст вида
    /// --dangerously-skip-permissions (запрос может прийти и с телефона) станет флагом.
    private static func promptArguments(_ prompt: String) -> [String] { prompt.isEmpty ? [] : ["--", prompt] }

    /// Аргументы agentmeister, как их собирает open_flow.command: -n обычный режим без caffeinate, -x или -d маршрут.
    var arguments: [String] {
        if let utility { return utility }
        var args = agent == .claude ? [] : ["--harness", agent.rawValue]
        args += [projectPath, "-n", direct ? "-d" : subscription.map { "--proxy=" + $0 } ?? "-x"]
        // строгость вкладки передается явно и в обе стороны: без --no-strict включенный в настройках proxy strict
        // сделал бы строгой вкладку, у которой его сняли в меню
        if strictSandbox {
            args.append("--strict")
        } else if !direct && claudeSession {
            args.append("--no-strict")
        }
        // флаги после -- agentmeister передает самому агенту
        var agentArgs: [String] = resumeId == nil ? extraFlags : []
        if remoteControl && agent == .claude { agentArgs += ["--remote-control", projectName] }
        // флаги запуска по умолчанию из настроек агента
        agentArgs = AgentPrefs.flags(agent) + agentArgs
        if codexSession && TerminalPrefs.codexHistory && !agentArgs.contains("--no-alt-screen") {
            agentArgs.insert("--no-alt-screen", at: 0)
        }
        if codexSession { agentArgs = Self.codexQuestionFlags + agentArgs }
        if agent == .ori {
            // --session и --prompt разбирает agentmeister --harness ori, остальное уходит в ori code
            if resumeId == nil { args.append("--new") }
            // продолжение без --model: у сессии своя модель, и Ori ее помнит. Флаг из настроек сильнее выбора
            if resumeId == nil, OriModels.flagModel(agentArgs) == nil, let model = oriModel ?? OriModels.defaultModel {
                agentArgs = ["--model", model] + agentArgs
            }
            if let id = resumeId ?? oriSession { agentArgs += ["--session", id] }
            var prompt = firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            if resumeId == nil && !images.isEmpty {
                let list = (["Attached image paths:"] + images).joined(separator: "\n")
                prompt = prompt.isEmpty ? list : prompt + "\n\n" + list
            }
            if !prompt.isEmpty { agentArgs += ["--prompt", prompt] }
            if !agentArgs.isEmpty { args += ["--"] + agentArgs }
        } else if let id = resumeId, agent == .claude {
            // запрос после продолжения: перезапуск после /slim так сразу выполняет /compact
            let prompt = firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            args += ["--", "--resume", id] + agentArgs + Self.promptArguments(prompt)
        } else if let id = resumeId, agent == .agy {
            args += ["--", "--conversation", id] + agentArgs
        } else if let id = resumeId {
            // как agentmeister --harness codex restart: codex resume -C <папка> <id>, флаги перед id
            args += ["--", "resume", "-C", projectPath] + agentArgs + [id]
        } else {
            args.append("--new")
            var prompt = firstPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
            // путь в запросе из командной строки Claude Code не превращает в [Image #N], картинку Claude открывает
            // сам, поэтому строка прямо говорит, что это вложения
            if agent != .codex && !images.isEmpty {
                let instruction = agent == .claude ? "Attached images, open them with Read:" : "Attached image paths:"
                let list = ([instruction] + images).joined(separator: "\n")
                prompt = prompt.isEmpty ? list : prompt + "\n\n" + list
            }
            // у codex --image берет все значения до следующего флага, а за картинками идет "--"
            if agent == .codex && !images.isEmpty { agentArgs += ["--image"] + images }
            if agent == .agy { agentArgs += prompt.isEmpty ? [] : ["--prompt-interactive", prompt] }
            else { agentArgs += Self.promptArguments(prompt) }
            if !agentArgs.isEmpty { args += ["--"] + agentArgs }
        }
        return args
    }
}

extension LaunchSpec {
    /// Новая вкладка Ori Code, у которой нет модели: ни своей, ни по умолчанию, ни --model во флагах. Такую не
    /// открываем, иначе Ori возьмет openrouter/auto, а вместо нее открываем лист New session с выбором модели.
    var needsOriModel: Bool {
        agent == .ori && utility == nil && !terminal && resumeId == nil && oriModel == nil && OriModels.defaultModel == nil
            && OriModels.flagModel(AgentPrefs.flags(.ori) + extraFlags) == nil
    }

    /// Та же вкладка, но с новым разговором: без прежней сессии, запроса, картинок и флагов, которые продолжают или
    /// копируют сессию (их приносит open_claude). Ori без своего id получит новый, когда вкладка откроется.
    mutating func startOver() {
        resumeId = nil
        oriSession = nil
        firstPrompt = ""
        images = []
        extraFlags = Self.withoutResume(extraFlags)
    }

    static func withoutResume(_ flags: [String]) -> [String] {
        var out: [String] = []
        var i = 0
        while i < flags.count {
            let flag = flags[i]
            i += 1
            switch flag {
            case "--continue", "-c", "--fork-session": continue
            case "--resume", "-r", "--session-id":
                if i < flags.count, !flags[i].hasPrefix("-") { i += 1 }
            default:
                if !flag.hasPrefix("--resume=") && !flag.hasPrefix("--session-id=") { out.append(flag) }
            }
        }
        return out
    }

    /// id новой сессии Ori Code: ses_am и 20 шестнадцатеричных знаков, как у agentmeister --harness ori.
    static func newOriSession() -> String {
        "ses_am" + UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(20)
    }

    /// Модель из флагов запуска (--model opus, у Codex еще -m). Флаг сильнее настроек агента.
    var modelFlag: String? {
        let flags = AgentPrefs.flags(agent) + extraFlags
        for (i, flag) in flags.enumerated() {
            if flag.hasPrefix("--model=") { return String(flag.dropFirst(8)) }
            if (flag == "--model" || (agent == .codex && flag == "-m")), i + 1 < flags.count { return flags[i + 1] }
        }
        return nil
    }

    /// Продолжить сессию в ее собственной папке: claude --resume ищет сессию по cwd, а сессия могла начаться
    /// в подпапке проекта.
    /// state: маршрут берется тот, с которым сессия шла в последний раз, а если он неизвестен, маршрут агента по
    /// умолчанию из Настроек. Без state маршрут не выбирается.
    @MainActor
    static func resume(_ id: String, cwd: String?, project: AppState.Project, agent: Agent = .claude,
                       state: AppState? = nil) -> LaunchSpec {
        var isDir: ObjCBool = false
        let path = cwd.flatMap { FileManager.default.fileExists(atPath: $0, isDirectory: &isDir) && isDir.boolValue ? $0 : nil } ?? project.path
        var spec = LaunchSpec(projectName: project.name, projectPath: path, agent: agent, resumeId: id)
        if let state { spec.applySessionRoute(state) }
        return spec
    }

    /// Продолжить сохраненную сессию любого агента.
    @MainActor
    static func resume(_ session: AppState.Session, project: AppState.Project, state: AppState? = nil) -> LaunchSpec {
        resume(session.id, cwd: session.cwd, project: project, agent: session.kind, state: state)
    }

    /// Новая сессия в один клик: агент и маршрут по умолчанию из настроек.
    @MainActor
    /// Вкладка терминала в папке path. Без настроенного proxy только напрямую. command выполняется первым в
    /// интерактивном shell (с алиасами из .zshrc), потом вкладка остается в обычном shell входа.
    static func terminal(name: String, path: String, direct: Bool, command: String = "",
                         subscription: String? = nil) -> LaunchSpec {
        var spec = LaunchSpec(projectName: name, projectPath: path, direct: direct, subscription: direct ? nil : subscription)
        spec.terminal = true
        let command = command.trimmingCharacters(in: .whitespacesAndNewlines)
        var shell = [loginShell, "-l"]
        if !command.isEmpty { shell += ["-i", "-c", command + "\nexec " + loginShell + " -l"] }
        if direct {
            spec.utility = shell
            spec.bare = true
        } else {
            spec.utility = ["proxy", "run"] + (spec.subscription.map { ["--via", $0] } ?? []) + ["--"] + shell
        }
        return spec
    }

    /// Shell входа пользователя из его записи в системе, как у Terminal. Приложение из Finder может не знать SHELL.
    static var loginShell: String {
        if let pw = getpwuid(getuid()), let raw = pw.pointee.pw_shell {
            let shell = String(cString: raw)
            if shell.hasPrefix("/") && FileManager.default.isExecutableFile(atPath: shell) { return shell }
        }
        return "/bin/zsh"
    }

    static func quick(_ project: AppState.Project, state: AppState) -> LaunchSpec {
        var spec = LaunchSpec(projectName: project.name, projectPath: project.path, agent: state.preferredAgent)
        spec.applyDefaultRoute(state)
        return spec
    }

    /// Маршрут для подписи: через что вкладка выходит сейчас. Только через одну подписку это "proxy home SE",
    /// по очереди "proxy main KZ" (подписка, на которой каскад сейчас, и ее страна), с одной подпиской "proxy GE".
    /// Напрямую это "напрямую".
    func routeLabel(_ l: L, proxy: AppState.Proxy? = nil) -> String {
        guard proxied else { return l.direct }
        let subs = proxy?.subscriptions ?? []
        if proxy?.isBlocked(subscription) == true {
            return ([l.proxy, subscription, l.t("закрыто", "closed")].compactMap { $0 }).joined(separator: " ")
        }
        let name = subscription ?? (subs.count > 1 ? proxy?.current : nil)
        let exit = name.flatMap { n in subs.first { $0.name == n }?.exit } ?? (subscription == nil ? proxy?.exit : nil)
        return ([l.proxy, name, exit].compactMap { $0 }).joined(separator: " ")
    }
}

/// Одна вкладка: терминал SwiftTerm и процесс в нем.
@MainActor
final class TerminalTab: NSObject, ObservableObject, Identifiable, FindTarget, LocalProcessTerminalViewDelegate {
    /// Id вкладки переживает перезапуск приложения (tabs.json): по нему клик по старому уведомлению находит
    /// вкладку, и AGENTMEISTER_TAB у идущего агента остается верным.
    let id: UUID
    @Published var spec: LaunchSpec
    /// Фоновые агенты внутри сессии вкладки, идущие и недавно законченные. Обновляет ряд подзадач.
    @Published var agents: [SubAgent] = []
    /// Фоновые команды сессии (Bash в фоне), идущие и недавно законченные. Тоже в ряду подзадач.
    @Published var shells: [BackgroundShell] = []
    /// Закрепленный запрос над терминалом и список запросов (Prompts.swift). Отдельный объект: он меняется с каждой
    /// строкой вывода, и за ним следят только полоса запроса и метки, а не все виды вкладки.
    let prompts = PromptModel()
    @Published var title: String
    @Published var running = true
    @Published var exitCode: Int32?
    /// Когда во вкладке набрали /exit или /quit (в терминале exit): если процесс вскоре завершится, вкладка
    /// закроется сама. Перезапуск через /quit (задание restart_job) процесс вкладки не завершает, его это не задевает.
    var exitAskedAt: Date?
    static let exitWindow: TimeInterval = 15
    /// Сессия Claude Code (или тред Codex) в этой вкладке и ее статус из реестра Claude Code (waiting, busy, idle).
    /// У Codex статуса нет, а id треда находит Workspace.trackCodexThreads. id сессии Ori Code задает сама вкладка,
    /// а статус берет Workspace.trackOri с сервера Ori.
    @Published var sessionId: String?
    /// Сокет сервера Ori Code, где сессия вкладки нашлась в прошлый раз (OriStatus.lookup).
    var oriSocket: String?
    /// Модель и стоимость сессии Ori Code с ее сервера, для чипа в панели вкладки.
    @Published var oriSession: OriStatus.Session?
    /// Вопрос, которого ждет сессия Ori (ask_user), и ответы на его части, уже данные с телефона.
    var oriWait: OriStatus.Wait?
    var oriAnswers: [String: String] = [:]
    /// Последний ответ Ori после хода: текст push о готовом ходе на телефон.
    var oriLastReply: String?
    /// Часть вопроса Ori, на которую еще не ответили: ее телефон показывает выбором с кнопками.
    var oriPendingQuestion: OriStatus.Wait.Question? { oriWait?.questions.first { oriAnswers[$0.id] == nil } }
    @Published var status: String?
    /// Агент свободен. Claude Code пишет shell вместо idle, если ход кончился, а фоновая команда еще идет.
    var idle: Bool { status == "idle" || status == "shell" }
    /// Сессия сейчас подключена к Remote Control: в реестре Claude Code у нее есть bridgeSessionId.
    /// spec.remoteControl это настройка запуска, а это то, что идет на самом деле.
    @Published var remoteConnected = false
    /// Ссылка на эту сессию в Remote Control (claude.ai/code), пока она подключена. Для QR-кода на телефон.
    @Published var remoteURL: URL?
    /// В терминале прозвенел звонок, пока вкладка не была выбрана. Сбрасывается при выборе.
    @Published var rang = false
    private var completionToken: Int32 = -1

    /// Агент закончил, пока вкладка в фоне: звонок на вкладке, если в настройках звонок подсвечивает вкладку.
    func markCompletion() {
        if (Workspace.main?.selected != id || RemoteMacMode.shared.active) && TerminalPrefs.bell == "tab" { rang = true }
    }

    deinit {
        if completionToken >= 0 { notify_cancel(completionToken) }
    }

    /// Вызывается, когда процесс вкладки завершился. Мастер по нему перечитывает состояние.
    var onExit: (() -> Void)?
    /// Подсказка ⌘R после выхода. В мастере ее нет: там перезапуск этой клавишей не работает.
    var exitHint = true
    /// Когда запущен процесс вкладки. Панель сессии показывает, сколько она активна.
    @Published var startedAt = Date()
    /// caffeinate -w для режима "не спать". Живет, пока жив процесс вкладки.
    private var caffeinate: Process?
    /// Вкладку закрыли. Отложенный перезапуск (после claude update, slim или выхода процесса) ее уже не поднимает:
    /// иначе агент пошел бы в терминале, которого нет ни в одном окне.
    private var closed = false
    /// Перезапуск уже идет: ждем выхода агента, claude update или команду sessions. Повторный запрос до нового
    /// старта ничего не делает, иначе второй claude update убил бы сессию, которую открыл первый.
    private var restarting = false
    @Published var downloadedImage: URL?
    let view: AppTerminalView

    init(spec: LaunchSpec, id: UUID? = nil) {
        var spec = spec
        if spec.agent == .ori && spec.utility == nil && !spec.terminal && spec.resumeId == nil && spec.oriSession == nil {
            spec.oriSession = LaunchSpec.newOriSession()
        }
        self.id = id ?? UUID()
        self.spec = spec
        self.title = spec.terminal ? (LaunchSpec.loginShell as NSString).lastPathComponent
            : spec.utility.map { (spec.bare ? "" : "agentmeister ") + $0.joined(separator: " ") } ?? spec.projectName
        self.sessionId = spec.resumeId ?? spec.oriSession
        view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        super.init()
        let event = "com.agentmeister.tab.complete." + self.id.uuidString.lowercased()
        var token: Int32 = -1
        if notify_register_dispatch(event, &token, .main, { [weak self] _ in
            MainActor.assumeIsolated { self?.markCompletion() }
        }) == NOTIFY_STATUS_OK {
            completionToken = token
        }
        view.tab = self
        view.processDelegate = self
        view.registerForDraggedTypes([.fileURL])
        TerminalPrefs.apply(to: view)
        view.changeScrollback(TerminalPrefs.scrollback)
        start()
    }

    /// Окружение вкладки. TERM_PROGRAM=Agentmeister, FORCE_HYPERLINK оставляет ссылки OSC 8 в строке promptsill
    /// (Claude Code иначе вырезает их для незнакомого терминала). Картинки OSC 1337 в меню agentmeister
    /// SwiftTerm стирает, как только в строку пишется текст, поэтому меню показывает emoji.
    static func environment(tab: UUID, spec: LaunchSpec) -> [String] {
        var env = LoginEnvironment.shared
        let drop = ["TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID", "ITERM_SESSION_ID", "ITERM_PROFILE",
                    "LC_TERMINAL", "LC_TERMINAL_VERSION", "COLORFGBG", "TMUX", "TMUX_PANE", "STY",
                    "ZELLIJ", "ZELLIJ_SESSION_NAME", "ZELLIJ_VERSION",
                    "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy", "NO_PROXY", "no_proxy",
                    "MNRH_PROXY", "MNRH_PROXY_SUB", "PROMPTSILL_PROXY_LABEL", "PROMPTSILL_PROXY_DETAIL", "PROMPTSILL_PROXY_URL", "PROMPTSILL_PROXY_FILE"]
        for key in drop { env.removeValue(forKey: key) }
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE_") || key.hasPrefix("CODEX_") {
            env.removeValue(forKey: key)
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        // Codex 0.172 selects inline graphics by a substring in TERM_PROGRAM. SwiftTerm renders Kitty placements.
        env["TERM_PROGRAM"] = spec.codexSession ? "Agentmeister (Kitty graphics)" : "Agentmeister"
        env["MNRH_ICONS"] = "emoji"
        env["FORCE_HYPERLINK"] = "1"
        // хук уведомлений узнает по нему вкладку: клик открывает ее, а если она впереди, уведомления нет
        env["AGENTMEISTER_TAB"] = tab.uuidString.lowercased()
        env["AGENTMEISTER_METER_AGENT"] = spec.utility == nil && !spec.terminal ? "1" : nil
        // классический режим Claude Code: переписка в прокрутке терминала, ⌘F по ней ищет (Settings > Terminal)
        if spec.agent == .claude && TerminalPrefs.classicRenderer { env["CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN"] = "1" }
        // ⌘⇧T: Ctrl+G открывает строку ввода в EDITOR (у Claude Code, Codex и Ori Code), а он переводит ее и сразу
        // выходит. Свой редактор пользователя остается в AGENTMEISTER_EDITOR, обычный Ctrl+G открывает его
        if spec.translatesInput, let editor = LoginEnvironment.translateEditor, !editor.contains(" ") {
            env["AGENTMEISTER_EDITOR"] = env["VISUAL"] ?? env["EDITOR"] ?? "vi"
            env["VISUAL"] = editor
            env["EDITOR"] = editor
        }
        if let job = LoginEnvironment.restartJob {
            // тот же признак, что ставит restart.zsh: claude_restart пишет задание для хука, а не ищет вкладку iTerm2
            env["MNRH_RESTART_HOOK"] = "2"
            env["MNRH_RESTART_JOB"] = job
        }
        // терминал через proxy: в строгой песочнице прямой ssh закрыт, git ходит по ssh через CONNECT mihomo.
        // MNRH_PROXY с портом ставит proxy run, git раскрывает переменную, когда запускает команду через sh
        // Свой GIT_SSH_COMMAND пользователя (ssh -i ключ, -F конфиг) остается, к нему добавляется только ProxyCommand.
        // Обертку не на ssh так не дополнить, тогда работает только наш вариант.
        if spec.terminal && spec.proxied {
            let viaProxy = "ssh -o ProxyCommand='/usr/bin/nc -X connect -x 127.0.0.1:$MNRH_PROXY %h %p'"
            let own = env["GIT_SSH_COMMAND"]?.trimmingCharacters(in: .whitespaces) ?? ""
            if own == "ssh" || own.hasPrefix("ssh ") {
                env["GIT_SSH_COMMAND"] = viaProxy + own.dropFirst(3)
            } else {
                env["GIT_SSH_COMMAND"] = viaProxy
            }
        }
        // страницы, которые агент открывает сам (вход, OAuth для MCP), идут во встроенный браузер через тот же proxy
        env.removeValue(forKey: "BROWSER")
        if (spec.proxied && BrowserSettings.forAgent) || spec.signInDialog, let helper = ProxyBrowser.helper {
            env["BROWSER"] = helper
        }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        return env.map { "\($0.key)=\($0.value)" }.sorted()
    }

    /// После agentmeister вкладка выполняет задания перезапуска, как хук share/agentmeister/restart.zsh в iTerm2.
    /// /restart, /forget, /fresh и /slim кладут задание в ~/.cache/agentmeister/restart/<tty>, restart_job.py take
    /// проверяет его поля, run строит argv сам. Без этого цикла вкладке после выхода Claude некуда вернуться.
    static let shellScript = """
    export MNRH_TTY=${TTY:-$(tty)}
    "$0" "$@"
    r=$?
    j=${MNRH_RESTART_JOB:-}
    [[ -n $j && -f $j ]] || exit $r
    t=${TTY:-$(tty)}
    c=${XDG_CONFIG_HOME:-$HOME/.config} d=$HOME/.cache/agentmeister
    if [[ ! -d $c/agentmeister ]]; then
      for m in claude-setup.json proxy host-run todo remote remote-answers; do [[ -e $c/mnrh/$m || -L $c/mnrh/$m ]] && { d=$HOME/.cache/mnrh; break; }; done
    fi
    f=$d/restart/${t:t}
    while [[ -e $f || -L $f ]]; do
      out=$(/usr/bin/python3 -I -B $j take $f) || break
      job=( "${(@0)out}" )
      (( $#job == 3 )) || break
      cd -- $job[1] || break
      /usr/bin/python3 -I -B $j run $job[3]
      r=$?
    done
    exit $r
    """

    func start() {
        restarting = false
        guard !closed else { return }
        exitCode = nil
        commandFailed = nil
        running = true
        status = nil
        startedAt = Date()
        if let screen = spec.demoScreen {
            // без эха: нажатия в демо-вкладке не мусорят на экране, а тесты видят тот же экран после отправки стрелок
            view.startProcess(executable: "/bin/sh", args: ["-c", "stty -echo 2>/dev/null; cat \"$0\"; exec sleep 86400", screen],
                              environment: ["TERM=xterm-256color", "LANG=en_US.UTF-8"], execName: "sh",
                              currentDirectory: NSHomeDirectory())
            return
        }
        // "$0" в shellScript: agentmeister или, у вкладки bare, сама команда
        let program = spec.bare ? spec.arguments.first ?? "true" : LoginEnvironment.agentmeister
        let script = spec.agent == .agy && spec.utility == nil ? #"exec "$0" "$@""# : Self.shellScript
        let args = ["-l", "-c", script, program] + (spec.bare ? Array(spec.arguments.dropFirst()) : spec.arguments)
        view.startProcess(executable: "/bin/zsh", args: args, environment: Self.environment(tab: id, spec: spec), execName: "-zsh",
                          currentDirectory: FileManager.default.fileExists(atPath: spec.projectPath) ? spec.projectPath : NSHomeDirectory())
        updateAwake()
        if spec.proxied { Backend.main?.proxiedTabStarted() }
    }

    /// Включить или выключить "не спать" прямо в идущей сессии, без перезапуска.
    // MARK: Поиск по выводу

    /// Своя панель поиска над терминалом (у SwiftTerm панель закрытая и без счетчика): открыта ли, что ищем,
    /// параметры и место текущего совпадения среди всех.
    @Published var finding = false
    @Published var findTerm = ""
    @Published var findOptions = SearchOptions()
    @Published var findPosition: (index: Int, total: Int) = (0, 0)
    /// Растет, когда полю поиска нужно снова взять фокус (⌘F при уже открытой панели).
    @Published var findFocus = 0

    /// Действия меню Правка: ⌘F, ⌘G, ⇧⌘G, ⌘E.
    func find(_ action: NSTextFinder.Action) {
        switch action {
        case .showFindInterface:
            // при открытой панели выделено само совпадение: ⌘F только возвращает фокус полю и не трогает поиск
            if finding {
                findFocus += 1
                return
            }
            if let selected = view.getSelection(), !selected.isEmpty, !selected.contains("\n") {
                findTerm = selected
            } else if findTerm.isEmpty, let last = NSPasteboard(name: .find).string(forType: .string) {
                findTerm = last
            }
            finding = true
            findFocus += 1
            restartSearch()
        case .nextMatch:
            step(forward: true)
        case .previousMatch:
            step(forward: false)
        case .setSearchString:
            guard let selected = view.getSelection(), !selected.isEmpty else { return }
            findTerm = selected
            remember(selected)
            restartSearch()
        case .hideFindInterface:
            closeFind()
        default:
            break
        }
    }

    /// Искать заново с начала: поменялся текст или параметры.
    func restartSearch() {
        view.clearSearch()
        guard !findTerm.isEmpty else {
            findPosition = (0, 0)
            return
        }
        // с конца: ближе всего к свежему выводу, а не к началу прокрутки на тысячи строк вверх
        view.findPrevious(findTerm, options: findOptions)
        findPosition = view.searchMatchSummary(findTerm, options: findOptions)
    }

    /// К следующему или предыдущему совпадению. Без текста в панели берет последний искомый, как ⌘G в macOS.
    func step(forward: Bool) {
        if findTerm.isEmpty, let last = NSPasteboard(name: .find).string(forType: .string) { findTerm = last }
        guard !findTerm.isEmpty else { return }
        if forward { view.findNext(findTerm, options: findOptions) } else { view.findPrevious(findTerm, options: findOptions) }
        findPosition = view.searchMatchSummary(findTerm, options: findOptions)
        remember(findTerm)
    }

    func closeFind() {
        if !findTerm.isEmpty { remember(findTerm) }
        finding = false
        view.clearSearch()
        findPosition = (0, 0)
        view.window?.makeFirstResponder(view)
    }

    /// Общий для приложений буфер поиска macOS: ⌘G в другом окне найдет то же.
    private func remember(_ term: String) {
        let board = NSPasteboard(name: .find)
        board.clearContents()
        board.setString(term, forType: .string)
    }

    func setAwake(_ on: Bool) {
        spec.awake = on
        updateAwake()
        // tabs.json пишется по изменению списка вкладок, а это изменение внутри вкладки
        Workspace.main?.save()
    }

    /// Включить или выключить Remote Control. Настройка сохраняется для следующих запусков, а идущую сессию
    /// Claude Code вкладка подключает или отключает командой /remote-control, если ее можно вписать, ничего не
    /// испортив (promptReady). При выключении Claude Code открывает свою панель Remote Control, где фокус стоит
    /// на Continue: отключает в ней сам человек, и настройка меняется, только когда сессия правда отключилась
    /// (Workspace.sync). Нажал Continue или Esc, и она остается включенной, как и сессия. false значит, что
    /// вписать команду нельзя и идущая сессия осталась как была: тогда спросить, перезапустить ли ее сейчас.
    @discardableResult
    func setRemoteControl(_ on: Bool) -> Bool {
        let live = running && spec.agent == .claude && spec.utility == nil && remoteConnected != on
        if live && promptReady {
            // включение видно сразу, пока сессия подключается
            if on { saveRemoteControl(true) }
            // имя то же, что у --remote-control при запуске
            submit(on ? "/remote-control " + spec.projectName : "/remote-control")
            view.window?.makeFirstResponder(view)
            return true
        }
        saveRemoteControl(on)
        return !live
    }

    /// Настройка Remote Control для следующих запусков.
    func saveRemoteControl(_ on: Bool) {
        guard spec.remoteControl != on else { return }
        spec.remoteControl = on
        // tabs.json пишется по изменению списка вкладок, а это изменение внутри вкладки
        Workspace.main?.save()
    }

    /// Кнопка Remote Control горит, пока он включен для запусков или идущая сессия подключена на самом деле.
    var remoteControlOn: Bool { spec.remoteControl || (running && remoteConnected) }

    /// Можно ли вписать /remote-control в идущий Claude Code и нажать Enter. Claude Code не ждет ответа в
    /// диалоге: статус idle или busy (эта команда выполняется и посреди ответа, не прерывая и не дожидаясь его).
    /// И строка ввода пуста, иначе команда дописалась бы к черновику и Enter отправил бы его.
    var promptReady: Bool {
        guard running, idle || status == "busy",
              let screen = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1)) else { return false }
        return Self.promptEmpty(screen)
    }

    /// Пуста ли строка ввода Claude Code на живом экране. Это последняя строка, которая начинается с "❯" без
    /// подложки (запросы в прокрутке на подложке). После "❯" может стоять только серая подсказка (Try "..."),
    /// курсор терминала стоит сразу за "❯ ", а до черты под полем ввода нет строк с текстом. "❯" у пункта
    /// списка в диалоге стоит перед обычным текстом, такой экран пустым не считается.
    nonisolated static func promptEmpty(_ screen: TerminalContentSnapshot) -> Bool {
        func blank(_ cell: TerminalCellSnapshot) -> Bool { cell.isBlank || cell.text.allSatisfy(\.isWhitespace) }
        let rows = screen.rows
        for index in rows.indices.reversed() {
            let row = rows[index]
            guard let first = row.cells.firstIndex(where: { !blank($0) }), row.cells[first].text == "❯" else { continue }
            let bg = row.cells[first].attribute.bg
            guard bg == .defaultColor || bg == .defaultInvertedColor,
                  screen.cursorRow == row.absoluteRow, screen.cursorColumn == first + 2,
                  row.cells[(first + 1)...].allSatisfy({ blank($0) || $0.attribute.style.contains(.dim) }) else { return false }
            for below in rows[(index + 1)...] {
                guard let start = below.cells.firstIndex(where: { !blank($0) }) else { continue }
                return below.cells[start].text == "─"
            }
            return true
        }
        return false
    }

    private func updateAwake() {
        caffeinate?.terminate()
        caffeinate = nil
        guard spec.awake, running, shellPid > 0 else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        // -is, как у agentmeister -k: Mac не спит и от простоя, и от сети. Сторож lid узнает такой caffeinate
        // по родителю-приложению и держит Mac и с закрытой крышкой, если режим lid включен
        task.arguments = ["-is", "-w", String(shellPid)]
        if (try? task.run()) != nil {
            caffeinate = task
            Task.detached(priority: .utility) { _ = Backend.run(["lid", "keep"]) }
        }
    }

    /// Команда оболочки для обновления агента. agentmeister agent-update берет brew upgrade для установки из Homebrew
    /// и claude update или codex update для остальных, последней строкой печатает итог. Через proxy
    /// (agentmeister proxy run), если маршрут обновлений не прямой (BrowserRoute.updates).
    /// tail: false отдает весь вывод, а код выхода остается кодом обновления, а не tail.
    nonisolated static func updateCommand(route: BrowserRoute, agent: LaunchSpec.Agent = .claude, tail: Bool = true) -> String {
        let am = "'" + LoginEnvironment.agentmeister.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return updateProxy(route, am) + "\(am) agent-update \(agent.rawValue) 2>&1" + (tail ? " | tail -3" : "")
    }

    /// Через mihomo, но без песочницы: brew upgrade распаковывает в своей песочнице macOS, а вложенную macOS не дает.
    /// Имя подписки проверено при выборе: строчные латинские буквы, цифры и дефис, кавычки не нужны.
    nonisolated private static func updateProxy(_ route: BrowserRoute, _ am: String) -> String {
        if route == .direct { return "" }
        let via = route.via.flatMap { $0.range(of: "^[a-z][a-z0-9-]{0,19}$", options: .regularExpression) != nil ? "--via \($0) " : nil } ?? ""
        return "\(am) proxy run --no-sandbox \(via)-- "
    }

    /// Смена канала обновлений Claude Code (agentmeister agent-update --channel claude stable|latest). У Homebrew она
    /// заменяет пакет claude-code на claude-code@latest или обратно, поэтому тоже без песочницы, как обновление.
    nonisolated static func channelCommand(route: BrowserRoute, channel: String) -> String {
        let am = "'" + LoginEnvironment.agentmeister.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let value = channel == "stable" ? "stable" : "latest"
        return updateProxy(route, am) + "\(am) agent-update --channel claude \(value) 2>&1"
    }

    /// Команда оболочки для проверки новой версии агента (agentmeister agent-update --check), JSON в stdout.
    nonisolated static func checkCommand(route: BrowserRoute, agent: LaunchSpec.Agent) -> String {
        let am = "'" + LoginEnvironment.agentmeister.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return updateProxy(route, am) + "\(am) agent-update --check \(agent.rawValue) 2>/dev/null"
    }

    /// Чем кончился последний claude update перед перезапуском, если он не прошел. Баннер вкладки
    /// показывает его, сессия при этом открыта на прежней версии.
    struct UpdateFailure {
        let at: Date
        let code: Int32
        let version: String?
        let log: String
    }

    @Published var updateFailed: UpdateFailure?

    /// Баннеры, которые закрыли в этой вкладке (TabAlert.Item.id). Живут во вкладке, а не в баннере: он создается
    /// заново при каждой смене вкладки.
    @Published var dismissedAlerts: Set<String> = []

    /// Перезапуск так, как выбрано галочкой "Перезапускать с обновлением агента": одна настройка для меню,
    /// ⌘R, палитры и панели сессии.
    static var restartUpdates: Bool { UserDefaults.standard.object(forKey: "restartWithUpdate") as? Bool ?? true }

    /// Агент посреди ответа не останавливается молча: с обновлением вкладка ждет сама (restartWithUpdate), без него
    /// сначала вопрос.
    func restartPreferred() {
        if Self.restartUpdates && spec.agent == .claude && spec.utility == nil {
            restartWithUpdate()
        } else if Demo.active || !AppDelegate.isBusy(self) || AppDelegate.confirmRestart(self) {
            restart()
        }
    }

    /// Перезапуск, который ждет обновления агента (PendingRestart.swift). Nil: вкладка ничего не ждет.
    @Published var pendingRestart: PendingRestart?

    /// Команда zsh с окружением входа: код выхода и весь вывод вместе с ошибками.
    nonisolated static func shell(_ command: String) -> (Int32, String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", command]
        task.environment = LoginEnvironment.shared
        return Subprocess.run(task, merge: true).map { ($0.status, $0.text) } ?? (127, "")
    }

    /// Вписать текст в строку ввода агента, не отправляя. Палитра так подставляет /ask, /shot и другие команды.
    func type(_ text: String) {
        view.send(txt: text)
    }

    /// Вставить заметку Heads up в строку ввода, как вставку из буфера: Claude Code включает bracketed paste,
    /// и переводы строк внутри не отправляют сообщение. Вкладка выходит вперед, фокус в терминале. Заметка, которая уже
    /// стоит в поле, второй раз не вставляется.
    func insertNote(_ note: HeadsUpData.Entry, workspace: Workspace) {
        workspace.selected = id
        Workspace.bringMainWindowForward()
        view.window?.makeFirstResponder(view)
        guard !RemoteInput.holds(workspace.remoteScreen(id.uuidString, from: nil, to: nil)?.draft, note: note.headline) else { return }
        view.pasteText(note.offerText)
    }

    // MARK: Перевод строки ввода (⌘⇧T)

    /// Идет перевод строки ввода. Claude Code на это время уходит в редактор и стирает экран, поэтому внутри
    /// терминала лежит его снимок, сделанный до Ctrl+G (AppTerminalView.freeze), а поверх карточка перевода.
    struct InputTranslation {
        enum Issue: Equatable {
            case notOpened, timeout, cancelled
            case failed(String)
        }
        let started = Date()
        var model: String?
        var provider: String?
        /// Текст строки ввода и перевод: карточка показывает, как один складывается в другой.
        var original: String?
        var english: String?
        var issue: Issue?
        var done = false
        var doneAt: Date?
    }
    @Published var inputTranslation: InputTranslation?
    /// ⌘⇧T без ключа переводчика: во вкладке карточка с полем для ключа (TranslateKeyCard).
    @Published var askingKey = false

    var canTranslateInput: Bool {
        spec.translatesInput && running && LoginEnvironment.translateEditor != nil && editorKey != nil
    }

    /// Чем агент открывает строку ввода во внешнем редакторе. Claude Code всегда Ctrl+G. Codex тоже, если клавишу
    /// не переназначили в ~/.codex/config.toml (open_external_editor), а переназначенную понимаем только ctrl-<буква>.
    var editorKey: String? {
        guard spec.codexSession else { return "\u{07}" }
        return Self.codexConfigEditorKey()
    }

    /// Клавиша из ~/.codex/config.toml и дата файла, по которой она прочитана. Меню спрашивает ее при каждой
    /// перерисовке, а файл меняется редко: перечитываем, только когда сменилась дата.
    private static var codexKeyCache: (modified: Date?, key: String?)?

    private static func codexConfigEditorKey() -> String? {
        let path = (LoginEnvironment.codexHome as NSString).appendingPathComponent("config.toml")
        let modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
        if let cache = codexKeyCache, cache.modified == modified { return cache.key }
        let key = codexEditorKey((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
        codexKeyCache = (modified, key)
        return key
    }

    nonisolated static func codexEditorKey(_ config: String) -> String? {
        guard let match = config.firstMatch(of: #/(?m)^\s*open_external_editor\s*=\s*"([^"]*)"/#) else { return "\u{07}" }
        guard let letter = String(match.output.1).lowercased().wholeMatch(of: #/ctrl-([a-z])/#)?.output.1.unicodeScalars.first
        else { return nil }
        return String(UnicodeScalar(UInt8(letter.value - 96)))
    }

    private func editFile(_ suffix: String) -> String {
        (Workspace.translateDir as NSString).appendingPathComponent("edit-" + id.uuidString.lowercased() + suffix)
    }

    /// Запрос для редактора editor/agentmeister, снимок терминала и Ctrl+G. Редактор переводит файл со строкой ввода
    /// и пишет ход работы в edit-<вкладка>.status.json.
    func translateInput() {
        guard canTranslateInput, !inputBusy else {
            NSSound.beep()
            return
        }
        guard TranslateKey.saved else {
            askingKey = true
            return
        }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: Workspace.translateDir, withIntermediateDirectories: true)
        for suffix in [".status.json", ".cancel"] { try? fm.removeItem(atPath: editFile(suffix)) }
        guard fm.createFile(atPath: editFile(".json"), contents: Data("{}".utf8)) else {
            NSSound.beep()
            return
        }
        view.freeze()
        inputTranslation = InputTranslation()
        view.send(txt: editorKey ?? "\u{07}")
        watchInputTranslation(since: Date(), cancelSent: false)
    }

    /// Esc во время перевода: редактор выйдет, не трогая текст.
    func cancelInputTranslation() {
        guard inputTranslation?.done == false else { return }
        FileManager.default.createFile(atPath: editFile(".cancel"), contents: nil)
    }

    private func watchInputTranslation(since start: Date, cancelSent: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, var current = self.inputTranslation, !current.done else { return }
            let fm = FileManager.default
            let elapsed = Date().timeIntervalSince(start)
            // запрос так и лежит: Ctrl+G не открыл редактор, например на экране диалог или меню
            if elapsed > 1.5, fm.fileExists(atPath: self.editFile(".json")) {
                try? fm.removeItem(atPath: self.editFile(".json"))
                self.finishInputTranslation(.notOpened, redraw: false)
                return
            }
            if let data = fm.contents(atPath: self.editFile(".status.json")),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if o["state"] as? String == "done" {
                    let issue: InputTranslation.Issue? = o["ok"] as? Bool == true ? nil
                        : o["cancelled"] as? Bool == true ? .cancelled : .failed(o["error"] as? String ?? "")
                    self.inputTranslation?.english = o["english"] as? String
                    self.finishInputTranslation(issue, redraw: true)
                    return
                }
                if current.model == nil, let model = o["model"] as? String {
                    current.model = model
                    current.provider = o["provider"] as? String
                    current.original = o["text"] as? String
                    self.inputTranslation = current
                }
            }
            var cancelSent = cancelSent
            if elapsed > 20, !cancelSent {
                self.cancelInputTranslation()
                cancelSent = true
            }
            if elapsed > 25 {
                self.finishInputTranslation(.timeout, redraw: true)
                return
            }
            self.watchInputTranslation(since: start, cancelSent: cancelSent)
        }
    }

    /// Снимок снимается, когда Claude Code вернулся из редактора и перерисовал экран, а карточка дописала
    /// перевод. Ошибку карточка показывает еще немного.
    private func finishInputTranslation(_ issue: InputTranslation.Issue?, redraw: Bool) {
        guard var current = inputTranslation else { return }
        current.done = true
        current.doneAt = Date()
        current.issue = issue
        inputTranslation = current
        for suffix in [".status.json", ".cancel"] { try? FileManager.default.removeItem(atPath: editFile(suffix)) }
        let wait = issue == nil ? (current.english == nil ? 0.3 : InputTranslationOverlay.reveal + 0.15)
            : issue == .cancelled ? (redraw ? 0.3 : 0) : (redraw ? 0.3 : 0) + 1.6
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            // снимок уходит сразу, без растворения: под ним уже тот же экран, только с переводом
            self?.view.unfreeze()
            self?.inputTranslation = nil
        }
    }

    // MARK: Правка строки ввода в окне (⌘E)

    /// Идет короткий заход в редактор агента (Ctrl+G) за текстом ввода или с новым текстом. Claude Code ждет внешний
    /// редактор, ничего больше не делая (spawnSync): не стримит ответ и не запускает инструменты. Поэтому окно правки
    /// (InputEditorWindow) агента не держит: текст забираем и отдаем двумя заходами по доле секунды, а в окне его
    /// правят сколько угодно, пока агент работает. На время захода в терминале снимок экрана, как при переводе.
    @Published var inputEditorCall = false

    /// Строка ввода сейчас у редактора (перевод или заход окна правки): клавиши и вставка во вкладку не идут.
    var inputBusy: Bool { inputTranslation != nil || inputEditorCall }

    var canEditInput: Bool { canTranslateInput }

    /// ⌘E: окно правки этой вкладки, а если его нет, текст ввода из агента и новое окно с ним. Claude Code раскрывает
    /// в файле редактора вставки [Pasted text #N], поэтому в окне виден их полный текст.
    func editInput() {
        if InputEditorWindow.raise(self) { return }
        callInputEditor(["mode": "read"]) { [weak self] status in
            guard let self, status?["ok"] as? Bool == true, let text = status?["text"] as? String else {
                NSSound.beep()
                return
            }
            InputEditorWindow.open(self, text: text)
        }
    }

    /// Заход в редактор агента с запросом для editor/agentmeister (edit_window). Ответ это его статус, nil, когда
    /// Ctrl+G редактор не открыл: на экране диалог или меню, идет перевод или агент не запущен.
    func callInputEditor(_ request: [String: Any], done: @escaping ([String: Any]?) -> Void) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: Workspace.translateDir, withIntermediateDirectories: true)
        try? fm.removeItem(atPath: editFile(".status.json"))
        guard canEditInput, !inputBusy, let data = try? JSONSerialization.data(withJSONObject: request),
              fm.createFile(atPath: editFile(".json"), contents: data) else {
            done(nil)
            return
        }
        view.freeze()
        inputEditorCall = true
        view.send(txt: editorKey ?? "\u{07}")
        pollInputEditor(since: Date(), done: done)
    }

    private func pollInputEditor(since start: Date, done: @escaping ([String: Any]?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            let elapsed = Date().timeIntervalSince(start)
            var finished = false
            var status: [String: Any]?
            if elapsed > 1.5, fm.fileExists(atPath: self.editFile(".json")) {
                // запрос так и лежит: Ctrl+G не открыл редактор
                try? fm.removeItem(atPath: self.editFile(".json"))
                finished = true
            } else if let data = fm.contents(atPath: self.editFile(".status.json")),
                      let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["state"] as? String == "done" {
                status = o
                finished = true
            } else if elapsed > 5 || !self.running {
                finished = true
            }
            guard finished else {
                self.pollInputEditor(since: start, done: done)
                return
            }
            try? fm.removeItem(atPath: self.editFile(".status.json"))
            // агенту нужно мгновение вернуться из редактора и перерисовать экран, потом снимок убираем
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.view.unfreeze()
                self.inputEditorCall = false
                done(status)
            }
        }
    }

    /// Та же сессия через proxy, но через другую подписку: nil значит по очереди по всем.
    func switchSubscription(_ name: String?) {
        afterStop {
            self.spec.direct = false
            self.spec.subscription = name
            Workspace.main?.save()
            self.relaunch()
        }
    }

    /// Та же сессия через proxy, со строгим режимом или без. Строгость вкладки запоминается при открытии,
    /// и переключатель в настройках ее не меняет: снять или включить ее у открытой вкладки можно только здесь.
    func switchStrict() {
        afterStop {
            self.spec.strict.toggle()
            Workspace.main?.save()
            self.relaunch()
        }
    }

    /// Та же сессия, другой маршрут: через proxy или напрямую.
    func switchRoute() {
        afterStop {
            self.spec.direct.toggle()
            Workspace.main?.save()
            self.relaunch()
        }
    }

    /// Команда agentmeister над сессией этой вкладки, когда агент уже остановлен, потом продолжение.
    /// Пока команда идет, во вкладке видно, что происходит.
    private func whileStopped(_ note: String, _ args: [String], then: @escaping @MainActor ((ok: Bool, text: String)) -> Void) {
        // команда идет только после выхода агента: иначе Claude Code еще дописывает переписку
        afterStop {
            self.commandFailed = nil
            self.view.feed(text: "\r\n\u{1b}[2m" + note + "\u{1b}[0m\r\n")
            let command = self.runCommand
            Task.detached(priority: .userInitiated) {
                let result = command(args)
                await MainActor.run {
                    // вкладку закрыли, пока шла команда: продолжать некуда
                    if self.closed { self.restarting = false } else { then(result) }
                }
            }
        }
    }

    /// Команда над сессией вкладки не прошла: сессию не удалили или не сжали. Вкладка говорит об этом баннером.
    struct CommandFailure {
        enum Kind { case forget, slim }
        let kind: Kind
        let at = Date()
        let text: String
    }

    @Published var commandFailed: CommandFailure?

    /// Команда agentmeister и список живых сессий Claude Code. Тесты подставляют свои.
    var runCommand: @Sendable ([String]) -> (ok: Bool, text: String) = { Backend.runForText($0) }
    var liveSessions: @Sendable () -> Set<String> = { Set(Backend.readLive().compactMap(\.sessionId)) }

    /// Сколько ждать, пока Claude Code закончит с сессией после выхода оболочки вкладки.
    nonisolated static let releaseTimeout: Double = 10

    /// Выполнить action, когда сессию вкладки больше никто не держит. Оболочка вкладки выходит сразу, а сам Claude Code
    /// закрывается еще несколько секунд и дописывает переписку: удалить или сжать ее в это время agentmeister
    /// откажется, а второй Claude на той же переписке перемешал бы ответы. Дольше releaseTimeout не ждем.
    private func whenReleased(_ action: @escaping @MainActor () -> Void) {
        guard spec.agent == .claude, spec.utility == nil, let sid = sessionId else { return action() }
        let live = liveSessions
        Task.detached(priority: .userInitiated) {
            let start = Date()
            while live().contains(sid), Date().timeIntervalSince(start) < Self.releaseTimeout {
                try? await Task.sleep(for: .milliseconds(200))
            }
            await MainActor.run {
                if self.closed { self.restarting = false } else { action() }
            }
        }
    }

    /// Что сделать, когда процесс вкладки завершится. SwiftTerm молча не запускает новый процесс, пока старый
    /// не завершился до конца, поэтому перезапуск ждет его выхода, а не стартует сразу после terminate().
    private var pendingAfterExit: (@MainActor () -> Void)?

    /// False: вкладка закрыта или уже перезапускается, и action не выполнится.
    /// keepsSession: action работает с той же сессией, поэтому ждет, пока прежний процесс ее отпустит.
    @discardableResult
    private func afterStop(keepsSession: Bool = true, _ action: @escaping @MainActor () -> Void) -> Bool {
        guard !closed else { return false }
        if restarting {
            // агент еще не вышел: повторяем сигнал, а действие остается первым
            if running, pendingAfterExit != nil { view.terminate() }
            return false
        }
        restarting = true
        let step: @MainActor () -> Void = { keepsSession ? self.whenReleased(action) : action() }
        if running {
            pendingAfterExit = step
            view.terminate()
        } else {
            step()
        }
        return true
    }

    /// Сжать сессию (старые скриншоты и длинные выводы) и продолжить ее, как /slim.
    /// then: первый запрос сессии после сжатия, например /compact, чтобы сжать и сам разговор.
    func slim(note: String, then prompt: String = "") {
        guard let sid = sessionId, spec.agent == .claude else { return }
        whileStopped(note, ["sessions", "slim", sid, "-y"]) { result in
            // не сжалась: сессия все равно открывается, но без запроса, который рассчитывал на сжатую
            self.relaunch(prompt: result.ok ? prompt : "")
            if !result.ok { self.commandFailed = CommandFailure(kind: .slim, text: result.text) }
        }
    }

    /// Вписать команду агенту и отправить ее, как будто ее набрали и нажали Enter.
    func submit(_ text: String) {
        view.send(txt: text + "\r")
    }

    /// Удалить сессию без следа и открыть чистую в той же папке, как /forget.
    func forget(note: String) {
        guard let sid = sessionId, spec.agent == .claude else { fresh(); return }
        whileStopped(note, ["sessions", "rm", sid, "-y"]) { result in
            if result.ok { return self.startFresh() }
            // переписка осталась на диске: чистая сессия сделала бы вид, что она удалена. Вкладка стоит с прежней
            self.restarting = false
            self.commandFailed = CommandFailure(kind: .forget, text: result.text)
        }
    }

    /// Переименовать сессию, как /rename. Работает и на ходу: Claude Code дописывает название в конец переписки.
    /// Вкладка показывает новое название сразу, а если записать его не вышло, возвращает прежнее.
    func rename(_ title: String, backend: Backend) {
        guard let sid = sessionId else { return }
        let before = Self.splitTitle(self.title).name
        showRenamed(title, session: sid)
        Task {
            guard await !backend.perform(["sessions", "rename", sid, title]) else { return }
            guard let r = renamed, r.session == sid, r.name == title else { return }
            renamed = nil
            self.title = Self.splitTitle(self.title).mark + before
        }
    }

    /// Название, которое дали из приложения, пока агент шлет в заголовке терминала прежнее (stale).
    private var renamed: (session: String, name: String, stale: Set<String>)?

    func showRenamed(_ name: String, session: String) {
        let now = Self.splitTitle(title)
        var stale = renamed?.session == session ? renamed!.stale : []
        stale.insert(now.name)
        stale.remove(name)
        renamed = (session, name, stale)
        title = now.mark + name
    }

    /// Заголовок для вкладки: прежнее название меняем на новое, а любое другое значит, что агент уже обновил свое.
    func titleAfterRename(_ next: String) -> String {
        guard let r = renamed else { return next }
        let (mark, name) = Self.splitTitle(next)
        if r.session == sessionId, r.stale.contains(name) { return mark + r.name }
        renamed = nil
        return next
    }

    /// Claude Code ставит перед названием значок состояния с пробелом ("✳ Название").
    nonisolated static func splitTitle(_ title: String) -> (mark: String, name: String) {
        guard let first = title.first, !first.isLetter, !first.isNumber, title.dropFirst().first == " " else { return ("", title) }
        return (String(title.prefix(2)), String(title.dropFirst(2)))
    }

    /// Новая сессия в той же вкладке. Нынешняя остается в списке сессий.
    func fresh() {
        afterStop(keepsSession: false) { self.startFresh() }
    }

    private func startFresh() {
        spec.startOver()
        if spec.oriCode { spec.oriSession = LaunchSpec.newOriSession() }
        sessionId = spec.oriSession
        start()
    }

    /// Перезапуск продолжает ту же сессию, если ее id уже известен. У Codex так же, по id треда.
    func restart() {
        afterStop { self.relaunch() }
    }

    /// Запуск той же сессии, когда агент уже остановлен. Последний шаг любого перезапуска.
    private func relaunch(prompt: String = "") {
        if let sid = sessionId, spec.utility == nil {
            spec.resumeId = sid
            spec.firstPrompt = prompt
            spec.images = []
        }
        if spec.agent == .agy && sessionId == nil {
            spec.firstPrompt = ""
            spec.images = []
        }
        start()
        // запрос нужен один раз: иначе восстановленная после перезапуска приложения вкладка повторила бы его
        if !prompt.isEmpty { spec.firstPrompt = "" }
    }

    func terminate() {
        closed = true
        if pendingRestart != nil {
            pendingRestart = nil
            AgentUpdateRunner.shared.stopWaiting(id)
        }
        pendingAfterExit = nil
        caffeinate?.terminate()
        caffeinate = nil
        if running { view.terminate() }
    }

    var shellPid: pid_t { view.process?.shellPid ?? 0 }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        // программа может прислать заголовок любой длины, а он уходит в список вкладок телефона
        let trimmed = String(title.trimmingCharacters(in: .whitespaces).prefix(300))
        // агент может обновлять заголовок с каждым кадром спиннера: одинаковый не публикуем, иначе вкладка
        // перерисовывается впустую
        let next = titleAfterRename(trimmed.isEmpty ? spec.projectName : trimmed)
        if self.title != next { self.title = next }
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        running = false
        caffeinate?.terminate()
        caffeinate = nil
        self.exitCode = exitCode
        status = nil
        if let action = pendingAfterExit {
            // перезапуск, о котором попросили: даем SwiftTerm вернуть сессию в покой и продолжаем
            pendingAfterExit = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { action() }
            return
        }
        if let asked = exitAskedAt, Date().timeIntervalSince(asked) < Self.exitWindow {
            exitAskedAt = nil
            onExit?()
            let id = self.id
            DispatchQueue.main.async { Workspace.main?.close(id) }
            return
        }
        let code = exitCode.map(String.init) ?? "?"
        let key = ShortcutStore.shared.label(.restart)
        view.feed(text: "\r\n\u{1b}[2m[exit \(code)" + (exitHint && !key.isEmpty ? ". " + key : "") + "]\u{1b}[0m\r\n")
        onExit?()
    }
}

/// Родитель процесса по sysctl. Нужен, чтобы понять, какая сессия из реестра Claude Code живет в нашей вкладке.
func parentPid(of pid: pid_t) -> pid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info.kp_eproc.e_ppid
}

func isDescendant(_ pid: pid_t, of root: pid_t) -> Bool {
    guard root > 1 else { return false }
    var current = pid
    for _ in 0..<32 {
        if current == root { return true }
        guard let parent = parentPid(of: current), parent > 1 else { return false }
        current = parent
    }
    return false
}

/// Вкладки окна. Терминалы живут здесь, а не во view, чтобы переключение вкладок не убивало процессы.
@MainActor
final class Workspace: ObservableObject {
    /// Единственное окно с вкладками: делегат приложения спрашивает у него, есть ли работающие агенты.
    static weak var main: Workspace?

    init() {
        Workspace.main = self
        startTrackingSubtasks()
    }

    @Published var tabs: [TerminalTab] = [] { didSet { save() } }
    @Published var selected: UUID? {
        didSet {
            if current?.rang == true { current?.rang = false }
            save()
        }
    }
    private var restored = false
    /// Вкладки прошлого запуска уже открыты (или их не было). До этого запрос фокуса ждет.
    var restoredTabs: Bool { restored }

    var current: TerminalTab? { tabs.first { $0.id == selected } }

    // MARK: Вкладки между запусками

    /// Что нужно, чтобы открыть вкладку снова: проект, агент, маршрут и сессия Claude Code.
    struct SavedTab: Codable, Equatable {
        var projectName: String
        var projectPath: String
        var agent: String
        var direct: Bool
        /// Подписка proxy вкладки. Nil у каскада и в tabs.json старых версий.
        var subscription: String?
        var sessionId: String?
        var selected: Bool
        var awake: Bool?
        var remoteControl: Bool?
        /// Id вкладки. Nil в tabs.json старых версий.
        var id: String?
        /// Id вкладки агента, если это его подзадача.
        var parent: String?
        /// Строгий режим proxy. Nil в tabs.json старых версий.
        var strict: Bool?
        /// Вкладка терминала: возвращается чистой оболочкой в той же папке и с тем же маршрутом.
        var terminal: Bool?
    }

    static var savedTabsURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Agentmeister/tabs.json")
    }

    /// Записывается при каждом изменении вкладок, поэтому падение приложения тоже не теряет их.
    /// Вкладки прошлого запуска, чья папка на внешнем диске, который сейчас не подключен. Их не открываем, но и из
    /// tabs.json не теряем: с подключенным диском они вернутся при следующем запуске.
    private var offline: [SavedTab] = []

    /// Папка на томе в /Volumes, которого сейчас нет: диск не подключен, а не проект удален.
    static func onMissingVolume(_ path: String, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> Bool {
        let parts = (path as NSString).pathComponents
        guard parts.count > 2, parts[0] == "/", parts[1] == "Volumes" else { return false }
        return !exists("/Volumes/" + parts[2])
    }

    func save() {
        guard restored else { return }
        SessionRoutes.shared.remember(tabs.filter { $0.spec.utility == nil && !$0.spec.terminal }.compactMap { tab in
            tab.sessionId.map { ($0, tab.spec) }
        })
        let saved = offline + held.map { SavedTab($0.spec, sessionId: $0.spec.resumeId, selected: $0.selected, id: $0.id) }
            + tabs.filter { $0.spec.utility == nil || $0.spec.terminal }.map {
                SavedTab($0.spec, sessionId: $0.sessionId, selected: $0.id == selected, id: $0.id)
            }
        // зовут и тогда, когда ничего не сменилось: опрос Codex присваивает вкладкам те же значения раз в 5 секунд
        guard saved != lastSaved else { return }
        lastSaved = saved
        SavedTab.write(saved, to: Self.savedTabsURL)
    }

    /// Причина баннера прошла: если она вернется, баннер покажется снова, хотя прошлый закрыли.
    func forgetDismissed(_ alert: String) {
        for tab in tabs where tab.dismissedAlerts.contains(alert) { tab.dismissedAlerts.remove(alert) }
    }

    /// Что лежит в tabs.json после последней записи.
    private var lastSaved: [SavedTab]?

    /// Вкладки, чью сессию еще держит Claude прошлого запуска (reopenWhenFree). Из tabs.json они не выпадают: если
    /// приложение закроют раньше, чем он выйдет, вкладки вернутся в следующий раз.
    private var held: [TabToRestore] = []

    typealias TabToRestore = (spec: LaunchSpec, selected: Bool, id: UUID?)

    /// Прошлый набор вкладок, который не стали открывать. Его можно вернуть из пустого окна, меню и ⌘K.
    @Published private(set) var previousTabs: [SavedTab] = []

    private func keepPrevious(_ skipped: [TabToRestore]) {
        guard !skipped.isEmpty else { return }
        previousTabs = skipped.map { SavedTab($0.spec, sessionId: $0.spec.resumeId, selected: $0.selected, id: $0.id) }
        SavedTab.write(previousTabs, to: SavedTab.previousURL)
    }

    /// Открыть прошлый набор рядом с тем, что уже открыто.
    func reopenPrevious() {
        let specs: [TabToRestore] = previousTabs.compactMap { item in
            guard FileManager.default.fileExists(atPath: item.projectPath) else { return nil }
            let agent = LaunchSpec.Agent(rawValue: item.agent) ?? .claude
            let sid = item.sessionId.flatMap { Self.resumable($0, agent, listed: [], unlisted: Set(LaunchSpec.Agent.allCases)) ? $0 : nil }
            // сессию уже открыли сами
            if let sid, tabs.contains(where: { $0.sessionId == sid && $0.running }) { return nil }
            return (item.spec(resume: sid), item.selected, item.id.flatMap(UUID.init(uuidString:)))
        }
        previousTabs = []
        try? FileManager.default.removeItem(at: SavedTab.previousURL)
        finishRestore(specs)
    }

    /// Почему вкладки не закрылись как обычно: приложение упало или Mac перезагрузился. Тогда перед
    /// открытием спрашиваем, как в макете Restore.dc.html.
    enum RestoreReason { case crash, reboot }

    struct PendingRestore {
        let reason: RestoreReason
        let specs: [TabToRestore]
    }

    @Published var pendingRestore: PendingRestore?

    static let cleanExitKey = "cleanExit"
    static let reopenSilentlyKey = "restore.reopenSilently"

    /// Время загрузки macOS. Если tabs.json старше, вкладки остались от прошлой загрузки.
    static var bootTime: Date? {
        var tv = timeval()
        var size = MemoryLayout<timeval>.stride
        var mib: [Int32] = [CTL_KERN, KERN_BOOTTIME]
        guard sysctl(&mib, 2, &tv, &size, nil, 0) == 0 else { return nil }
        return Date(timeIntervalSince1970: TimeInterval(tv.tv_sec))
    }

    /// Открыть вкладки прошлого запуска. Сессию, которая сейчас открыта в другом окне (iTerm2 или второй
    /// Agentmeister), не трогаем: второй Claude на той же переписке испортил бы ее. Сессию, в которой Claude
    /// так и не ответил, Claude Code не сохраняет, и --resume ее не найдет, поэтому такая вкладка начнется заново.
    /// После обычного выхода вкладки открываются сразу, после сбоя или перезагрузки сначала лист с вопросом.
    /// unlisted: агенты, чей список сессий не пришел. Их сессию ищем на диске сами, иначе вкладка открылась бы пустой,
    /// а save() стер бы id сессии из tabs.json.
    func restore(live: [AppState.Live], projects: [AppState.Project], sessions: [AppState.Session],
                 unlisted: Set<LaunchSpec.Agent> = []) {
        guard !restored else { return }
        if Demo.active {
            guard tabs.isEmpty else { return }
            // вкладки демо из tabs.json папки демо; restored не ставится, поэтому save() ничего не пишет
            for item in Demo.tabs() {
                var spec = LaunchSpec(projectName: item.project, projectPath: item.path,
                                      agent: LaunchSpec.Agent(rawValue: item.agent ?? "") ?? .claude,
                                      direct: item.direct ?? false, subscription: item.subscription)
                spec.terminal = item.terminal ?? false
                spec.remoteControl = item.remoteControl ?? false
                spec.strict = item.strict ?? false
                if spec.terminal { spec.utility = ["proxy", "run", "--", "zsh"] }
                spec.demoScreen = Demo.screenPath(item.screen)
                spec.resumeId = item.session
                open(spec, select: item.selected ?? false)
            }
            // сцена waiting-list: одна вкладка ждет ответа, другая закончила
            if Demo.scene == "waiting-list" {
                tabs.first { $0.spec.agent == .codex }?.status = "waiting"
                tabs.last { $0.spec.agent == .claude && !$0.spec.terminal }?.rang = true
            }
            return
        }
        let defaults = UserDefaults.standard
        let clean = defaults.object(forKey: Self.cleanExitKey) as? Bool ?? true
        defaults.set(false, forKey: Self.cleanExitKey)
        previousTabs = SavedTab.read(SavedTab.previousURL)
        guard let data = try? Data(contentsOf: Self.savedTabsURL),
              let saved = try? JSONDecoder().decode([SavedTab].self, from: data) else {
            restored = true
            return
        }
        let busy = Set(live.compactMap(\.sessionId))
        let known = Set(projects.map(\.path))
        let listed = Set(sessions.map(\.id))
        var specs: [TabToRestore] = []
        for item in saved {
            guard known.contains(item.projectPath) || FileManager.default.fileExists(atPath: item.projectPath) else {
                if Self.onMissingVolume(item.projectPath) {
                    var kept = item
                    kept.selected = false
                    offline.append(kept)
                }
                continue
            }
            // живую сессию, которую можно продолжить, finishRestore подождет: это может быть Claude прошлого
            // запуска, который еще завершается после выхода или обновления приложения
            let agent = LaunchSpec.Agent(rawValue: item.agent) ?? .claude
            let resumeId = item.sessionId.flatMap { Self.resumable($0, agent, listed: listed, unlisted: unlisted) ? $0 : nil }
            if let sid = item.sessionId, busy.contains(sid), resumeId == nil { continue }
            specs.append((item.spec(resume: resumeId), item.selected, item.id.flatMap(UUID.init(uuidString:))))
        }
        let modified = (try? FileManager.default.attributesOfItem(atPath: Self.savedTabsURL.path)[.modificationDate]) as? Date
        let reason: RestoreReason? = {
            if clean { return nil }
            if let boot = Self.bootTime, let modified, modified < boot { return .reboot }
            return .crash
        }()
        if let reason, !specs.isEmpty, !defaults.bool(forKey: Self.reopenSilentlyKey) {
            // вкладки пока не трогаем: tabs.json остается, пока не ответили на вопрос
            pendingRestore = PendingRestore(reason: reason, specs: specs)
            return
        }
        finishRestore(specs)
    }

    /// Можно ли продолжить сессию вкладки прошлого запуска. Сессию Ori Code ori code --session продолжит сам, если она
    /// есть, и создаст, если ее нет.
    static func resumable(_ sid: String, _ agent: LaunchSpec.Agent, listed: Set<String>, unlisted: Set<LaunchSpec.Agent>,
                          onDisk: (LaunchSpec.Agent, String) -> Bool = { agent, sid in
                              (agent == .codex ? SessionContext.codexFile(sid) : SessionContext.file(sid)) != nil
                          }) -> Bool {
        listed.contains(sid) || agent == .ori || (unlisted.contains(agent) && onDisk(agent, sid))
    }

    /// Открыть выбранные вкладки после листа восстановления или сразу.
    /// skipped: вкладки, которые решили не открывать. Они остаются прошлым набором.
    func finishRestore(_ specs: [TabToRestore], skipped: [TabToRestore] = []) {
        pendingRestore = nil
        keepPrevious(skipped)
        defer { restored = true; save() }
        let live = Set(Backend.readLive().compactMap(\.sessionId))
        var select: UUID?
        var waiting: [TabToRestore] = []
        for item in specs {
            if let sid = item.spec.resumeId, live.contains(sid) {
                waiting.append(item)
                continue
            }
            let tab = restoredTab(item)
            tabs.append(tab)
            if item.selected { select = tab.id }
        }
        selected = select ?? selected ?? tabs.first?.id
        held += waiting
        if !waiting.isEmpty { reopenWhenFree(waiting, selectedNow: selected) }
    }

    /// id второй раз не берем: две вкладки с одним id перепутали бы уведомления.
    private func restoredTab(_ item: TabToRestore) -> TerminalTab {
        TerminalTab(spec: item.spec, id: item.id.flatMap { id in tabs.contains { $0.id == id } ? nil : id })
    }

    /// Сессии, чей Claude еще жив. После выхода или обновления приложения Claude прошлого запуска завершается
    /// несколько секунд, а новое приложение уже стартовало. Ждем до 15 секунд и открываем вкладку, как только
    /// процесс вышел. Если он жив и дальше, сессия правда открыта в другом окне: ее не трогаем, говорим об этом и
    /// оставляем вкладку в прошлом наборе.
    private func reopenWhenFree(_ waiting: [TabToRestore], selectedNow: UUID?) {
        Task { @MainActor [weak self] in
            var left = waiting
            for _ in 0..<30 where !left.isEmpty {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self else { return }
                let live = Set(Backend.readLive().compactMap(\.sessionId))
                for item in left where !live.contains(item.spec.resumeId ?? "") {
                    // во вкладке ее мог открыть сам пользователь, пока ждали
                    guard !self.tabs.contains(where: { $0.sessionId == item.spec.resumeId && $0.running }) else { continue }
                    let tab = self.restoredTab(item)
                    self.held.removeAll { $0.spec.resumeId == item.spec.resumeId }
                    self.tabs.append(tab)
                    // выбор переводим, только если пользователь не переключился сам
                    if item.selected, self.selected == selectedNow { self.selected = tab.id }
                }
                left.removeAll { !live.contains($0.spec.resumeId ?? "") }
            }
            guard let self else { return }
            let ids = Set(waiting.compactMap(\.spec.resumeId))
            self.held.removeAll { ids.contains($0.spec.resumeId ?? "") }
            // пока ждали, набор могли вернуть или заменить: эти вкладки добавляются к нему
            if !left.isEmpty {
                let kept = self.previousTabs.map { ($0.spec(resume: $0.sessionId), $0.selected, $0.id.flatMap(UUID.init(uuidString:))) as TabToRestore }
                self.keepPrevious(kept + left)
                self.notice = left[0].spec.resumeId
            }
            self.save()
        }
    }

    /// Сессии Claude Code, открытые не во вкладках этого окна: в iTerm2, Terminal или втором Agentmeister.
    @Published private(set) var liveElsewhere: Set<String> = []
    /// Почему последнее открытие не удалось. Окно показывает это предупреждением.
    @Published var notice: String?

    /// select: false оставляет выбранной нынешнюю вкладку. Так открываются вкладки, которые попросил агент.
    func open(_ spec: LaunchSpec, select: Bool = true) {
        // вкладку открыл человек: показать ее, а не оставить за окном другого Mac. Запросы агентов идут с select: false
        if select { RemoteMacMode.shared.leave() }
        // Сессия уже открыта во вкладке: переходим к ней, а не запускаем второй Claude на той же переписке
        if let sid = spec.resumeId, let tab = tabs.first(where: { $0.sessionId == sid && $0.running }) {
            selected = tab.id
            return
        }
        // Открыта в другом окне: второй Claude на той же переписке перемешал бы ответы обоих
        if let sid = spec.resumeId, liveElsewhere.contains(sid) {
            notice = sid
            return
        }
        var spec = spec
        // у подзадачи подзадач нет: новая встает к тому же агенту
        spec.parent = spec.parent.flatMap { id in tabs.first { $0.id == id } }.map { root(of: $0).id }
        let tab = TerminalTab(spec: spec)
        // подзадача встает за последней подзадачей своего агента, так соседние вкладки по ⌃Tab идут подряд
        if let parent = spec.parent, let last = tabs.lastIndex(where: { $0.id == parent || $0.spec.parent == parent }) {
            tabs.insert(tab, at: last + 1)
        } else {
            tabs.append(tab)
        }
        if select || selected == nil { selected = tab.id }
        // продолжение скрытой переписки не успевает показаться другим устройствам
        RemoteBridge.shared.syncHidden()
    }

    /// Вкладка терминала. Маршрут через proxy, только если proxy настроен.
    func openTerminal(name: String, path: String, direct: Bool, state: AppState, command: String = "",
                      subscription: String? = nil) {
        open(.terminal(name: name, path: path, direct: direct || state.proxy?.configured != true, command: command,
                       subscription: subscription))
    }

    /// Терминал в папке текущей вкладки и с ее маршрутом. Без вкладок в домашней папке с маршрутом по умолчанию.
    func openTerminalHere(state: AppState) {
        if let spec = current?.spec {
            openTerminal(name: spec.projectName, path: spec.projectPath, direct: !spec.proxied, state: state,
                         subscription: spec.subscription)
        } else {
            let home = NSHomeDirectory()
            openTerminal(name: (home as NSString).lastPathComponent, path: home,
                         direct: state.routeDirect(.terminal), state: state, subscription: state.defaultSubscription(.terminal))
        }
    }

    // MARK: Подзадачи

    /// Агент вкладки: та, чьей подзадачей она открыта, если она еще открыта, иначе сама вкладка.
    func root(of tab: TerminalTab) -> TerminalTab {
        guard let id = tab.spec.parent, let parent = tabs.first(where: { $0.id == id }) else { return tab }
        return parent
    }

    /// Вкладки общей полосы: агенты без подзадач.
    var roots: [TerminalTab] { tabs.filter { root(of: $0) === $0 } }

    func subtasks(of tab: TerminalTab) -> [TerminalTab] { tabs.filter { $0.spec.parent == tab.id } }

    /// Открытые сессии: идущие вкладки этого окна и записи реестра Claude Code, которых среди них нет
    /// (iTerm2, второй Agentmeister). Реестр знает и наши вкладки, поэтому вкладка с известной сессией
    /// считается один раз, а вкладка Codex, которой нет в реестре, тоже считается.
    func openSessions() -> (tabs: [TerminalTab], others: [AppState.Live]) {
        let open = tabs.filter { $0.running && $0.spec.utility == nil }
        let mine = Set(open.compactMap(\.sessionId))
        return (open, LiveSessions.shared.list.filter { $0.sessionId.map { !mine.contains($0) } ?? true })
    }

    /// Открытые сессии проекта. Вкладка и запись реестра относятся к самому глубокому проекту, в чьей папке
    /// лежат: продолжение открывается в папке сессии, а это бывает подпапка проекта.
    func openSessions(in project: AppState.Project, state: AppState) -> (tabs: [TerminalTab], others: [AppState.Live]) {
        let (open, others) = openSessions()
        let here = { (path: String?) in path.flatMap { state.project(containing: $0)?.path } == project.path }
        return (open.filter { here($0.spec.projectPath) }, others.filter { here($0.cwd) })
    }

    /// Проекты для боковой панели и рельсы: сверху проекты с вкладками в порядке вкладок, за ними проекты,
    /// открытые в других окнах, затем остальные. Смена статуса (работает, ждет ответа) проекты не
    /// переставляет, двигают открытие, закрытие и перетаскивание вкладок.
    func sidebarProjects(_ state: AppState) -> [AppState.Project] {
        let (open, others) = openSessions()
        var order: [String] = []
        let add = { (path: String?) in
            if let p = path.flatMap({ state.project(containing: $0)?.path }), !order.contains(p) { order.append(p) }
        }
        // сначала агенты общей полосы, потом подзадачи: проект встает туда, где его вкладка в полосе
        let openRoots = roots.filter { tab in open.contains { $0 === tab } }
        for tab in openRoots { add(tab.spec.projectPath) }
        for tab in open { add(tab.spec.projectPath) }
        let elsewhere = Set(others.compactMap { $0.cwd.flatMap { state.project(containing: $0)?.path } })
        for p in state.projects where elsewhere.contains(p.path) { add(p.path) }
        if order.isEmpty { return state.projects }
        let byPath = Dictionary(state.projects.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
        return order.compactMap { byPath[$0] } + state.projects.filter { !order.contains($0.path) }
    }

    /// Есть ли у проекта вкладки в этом окне: только такие проекты можно переставлять.
    func hasTabs(in project: AppState.Project, state: AppState) -> Bool {
        roots.contains { state.project(containing: $0.spec.projectPath)?.path == project.path }
    }

    /// Переставить вкладку общей полосы на место другой: правее цели при движении вправо, левее при движении
    /// влево. Подзадачи остаются в своем ряду под агентом.
    func move(_ id: UUID, to target: UUID) {
        guard id != target, let from = tabs.firstIndex(where: { $0.id == id }),
              let to = tabs.firstIndex(where: { $0.id == target }) else { return }
        var next = tabs
        let tab = next.remove(at: from)
        next.insert(tab, at: min(to, next.count))
        tabs = next
    }

    /// Переставить проект в рельсе и боковой панели. Их порядок повторяет порядок вкладок, поэтому
    /// двигаются сами вкладки: все вкладки проекта встают вместе на место вкладок проекта-цели.
    /// Проект без вкладок в этом окне не двигается.
    func moveProject(_ path: String, to target: String, state: AppState) {
        guard path != target else { return }
        let key = { (tab: TerminalTab) in state.project(containing: tab.spec.projectPath)?.path ?? tab.spec.projectPath }
        let rootTabs = roots
        var groups: [(path: String, tabs: [TerminalTab])] = []
        for tab in rootTabs {
            let k = key(tab)
            if let i = groups.firstIndex(where: { $0.path == k }) { groups[i].tabs.append(tab) } else { groups.append((k, [tab])) }
        }
        guard let from = groups.firstIndex(where: { $0.path == path }),
              let to = groups.firstIndex(where: { $0.path == target }) else { return }
        let group = groups.remove(at: from)
        groups.insert(group, at: min(to, groups.count))
        let rest = tabs.filter { tab in !rootTabs.contains { $0 === tab } }
        tabs = groups.flatMap(\.tabs) + rest
    }

    /// Текущая вкладка с идущим Claude Code: в нее меню и палитра вписывают /ask, /shot и другие команды.
    var hasClaudeTab: Bool {
        guard let tab = current else { return false }
        return tab.spec.utility == nil && tab.spec.agent == .claude && tab.running
    }

    func typeInClaude(_ text: String) {
        if hasClaudeTab { current?.type(text) }
    }

    /// Закрыть вкладку руками (⌘W, крестик, палитра). Если агент в ней может быть посреди ответа, сначала вопрос,
    /// как при выходе (AppDelegate.confirmQuit). Закрытие с телефона и /exit идут в close без вопроса.
    func closeAsking(_ id: UUID?) {
        guard let id, let tab = tabs.first(where: { $0.id == id }) else { return }
        let work = RunningWork(tab)
        if !Demo.active, !work.isEmpty, !AppDelegate.confirmClose(tab, work) { return }
        close(id)
    }

    func close(_ id: UUID?) {
        guard let id, let index = tabs.firstIndex(where: { $0.id == id }) else { return }
        // подзадачи закрытого агента остаются и встают в общую полосу
        for child in tabs where child.spec.parent == id { child.spec.parent = nil }
        let parent = tabs[index].spec.parent.flatMap { p in tabs.first { $0.id == p } }
        tabs[index].terminate()
        tabs.remove(at: index)
        // закрыли фоновую вкладку (крестиком, с телефона, /exit в ней): та, в которой работают, остается выбранной
        guard selected == id else { return }
        // после закрытой подзадачи выбран ее агент
        selected = parent?.id ?? (tabs.isEmpty ? nil : tabs[min(index, tabs.count - 1)].id)
    }

    /// Соседняя вкладка по кругу: 1 следующая, -1 предыдущая.
    func selectNeighbor(_ step: Int) {
        guard !tabs.isEmpty else { return }
        let index = tabs.firstIndex { $0.id == selected } ?? 0
        selected = tabs[(index + step + tabs.count) % tabs.count].id
        current?.rang = false
    }

    /// ⌘1…9 считает вкладки общей полосы, подзадачи в счет не идут.
    func select(number: Int) {
        let roots = roots
        guard number >= 1, number <= roots.count else { return }
        selected = roots[number - 1].id
    }

    private var syncedLive: [AppState.Live]?
    private var syncedTabs: [String] = []

    /// Сопоставить открытые сессии Claude Code с вкладками по дереву процессов и обновить статусы.
    func sync(with live: [AppState.Live]) {
        // зовется на каждую публикацию Backend, а реестр и вкладки меняются куда реже
        let signature = tabs.map { "\($0.id)\($0.running)\($0.shellPid)\($0.sessionId ?? "")" }
        guard live != syncedLive || signature != syncedTabs else { return }
        syncedLive = live
        syncedTabs = signature
        defer {
            let mine = Set(tabs.filter(\.running).compactMap(\.sessionId))
            let elsewhere = Set(live.compactMap(\.sessionId)).subtracting(mine)
            if elsewhere != liveElsewhere { liveElsewhere = elsewhere }
        }
        // реестр знает только Claude Code: Codex во вкладке мог запустить claude, и тот не сессия вкладки
        for tab in tabs where tab.running && tab.spec.agent == .claude {
            let root = tab.shellPid
            // сначала по id сессии: обход дерева процессов это до 32 sysctl на каждую запись
            let match = tab.sessionId.flatMap { sid in live.first { $0.pid != nil && $0.sessionId == sid } }
                ?? live.first { record in record.pid.map { isDescendant($0, of: root) } ?? false }
            if let match {
                if tab.sessionId != match.sessionId {
                    tab.sessionId = match.sessionId
                    save()
                }
                if tab.status != match.status {
                    // Claude ждет выбора: вопрос, разрешение или план. Статус, найденный при первом опросе после
                    // запуска приложения, не звучит: этот вопрос висит давно
                    if match.status == "waiting", let old = tab.status, old != "waiting" { QuestionSound.asked(by: tab) }
                    tab.status = match.status
                }
                let connected = match.bridgeSessionId != nil
                let url = match.bridgeSessionId.flatMap(RemoteControlLink.url)
                if tab.remoteURL != url { tab.remoteURL = url }
                if tab.remoteConnected != connected {
                    tab.remoteConnected = connected
                    // Remote Control подключили или отключили в самой сессии (/remote-control, Disconnect в его
                    // панели): кнопка и следующий запуск идут за ней. Пропавшая запись (сессия вышла) сюда не попадает
                    tab.saveRemoteControl(connected)
                }
            } else {
                if tab.status != nil { tab.status = nil }
                if tab.remoteConnected { tab.remoteConnected = false }
                if tab.remoteURL != nil { tab.remoteURL = nil }
            }
        }
        DockAttention.update(waiting: tabs.filter { $0.running && $0.status == "waiting" }.count)
    }

    func moveToClaude(_ tab: TerminalTab, state: AppState,
                      present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }) {
        let source = tab.spec
        guard source.codexSession, let sid = tab.sessionId, tabs.contains(where: { $0 === tab }) else { return }
        guard let spec = CodexTransfer.tab.confirmed(CodexTransfer.destination(source), sessionID: sid, state: state, present: present),
              tab.sessionId == sid, tab.spec == source, tabs.contains(where: { $0 === tab }) else { return }
        open(spec)
    }

    private var codexScanAt = Date.distantPast
    private var codexScanning = false
    private var oriPollAt = Date.distantPast
    private var oriPolling = false

    /// Статус вкладок Ori Code с их серверов маршрутов: идет ход, ждет ответа или свободна. Зовется раз
    /// в секунду, а сокеты спрашивает раз в 2 секунды и только пока такие вкладки есть. Вопрос агента
    /// (requires_action) играет звук вопроса и попадает в счетчик Dock, как у Claude Code.
    func trackOri() {
        let tabs = tabs.filter { $0.running && $0.spec.agent == .ori && $0.spec.utility == nil && $0.sessionId != nil }
        guard !tabs.isEmpty, !oriPolling, Date().timeIntervalSince(oriPollAt) >= 2 else { return }
        oriPollAt = Date()
        oriPolling = true
        let asks = tabs.map { (id: $0.id, sid: $0.sessionId ?? "", socket: $0.oriSocket, was: $0.status) }
        Task.detached(priority: .utility) {
            let found = asks.map { OriStatus.lookup($0.sid, known: $0.socket) }
            // вопрос агента есть только в снимке потока событий: берем его, пока сессия ждет ответа
            let waits = zip(asks, found).map { ask, result in
                result.flatMap { $0.status == "requires_action" ? OriStatus.wait($0.socket, ask.sid) : nil }
            }
            // ход кончился: последний ответ для push берем один раз, на переходе в idle
            let replies = zip(asks, found).map { ask, result -> String? in
                guard let result, result.status == "idle", ask.was != "idle", let thread = result.session.thread else { return nil }
                return OriStatus.lastReply(result.socket, sid: ask.sid, thread: thread)
            }
            await MainActor.run {
                self.oriPolling = false
                for (((ask, result), wait), reply) in zip(zip(zip(asks, found), waits), replies) {
                    guard let tab = self.tabs.first(where: { $0.id == ask.id }), tab.running,
                          tab.sessionId == ask.sid else { continue }
                    if let result {
                        tab.oriSocket = result.socket
                        if tab.oriSession != result.session { tab.oriSession = result.session }
                    }
                    if wait?.token != tab.oriWait?.token {
                        tab.oriWait = wait
                        tab.oriAnswers = [:]
                    }
                    if let reply { tab.oriLastReply = reply }
                    // сервер еще не поднялся или сессия только создается: статус пока неизвестен
                    let status = OriStatus.tabStatus(result?.status)
                    guard tab.status != status else { continue }
                    if status == "waiting", let old = tab.status, old != "waiting" { QuestionSound.asked(by: tab) }
                    tab.status = status
                }
                DockAttention.update(waiting: self.tabs.filter { $0.running && $0.status == "waiting" }.count)
            }
        }
    }

    private var subtaskTimer: Timer?
    private var tickTimer: Timer?
    private var subtaskPolling = false
    /// Агенты, остановить которых их сессию уже попросили с телефона или другого Mac: второй раз не пишем.
    var agentStopsAsked: [String: Date] = [:]

    /// Раз в секунду: запросы фокуса и открытия вкладок от агентов, уведомлений и телефона, треды Codex и сессии Ori.
    /// Таймер живет здесь, а не во view: с закрытым окном агенты работают дальше, и их запросы ждать не должны.
    /// Заводит его приложение (AppRoot): Workspace в тестах чужие запросы разбирать не должен.
    func startTicking(_ backend: Backend) {
        guard tickTimer == nil else { return }
        let t = Timer(timeInterval: 1, repeats: true) { [weak self, weak backend] _ in
            MainActor.assumeIsolated {
                guard let self, let backend else { return }
                self.takeFocusRequest(state: backend.state)
                self.takeOpenRequests(state: backend.state)
                self.trackCodexThreads()
                self.trackOri()
            }
        }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        tickTimer = t
    }

    /// Следить за фоновыми агентами и командами сессий раз в 3 секунды. Свой таймер, а не .task вида: телефон и другой
    /// Mac смотрят на подзадачи и тогда, когда полосы вкладок на экране нет, окно показывает другой Mac или закрыто.
    func startTrackingSubtasks() {
        guard subtaskTimer == nil, !Demo.active else { return }
        let t = Timer(timeInterval: 3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { _ = self?.trackSubtasks() }
        }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)
        subtaskTimer = t
        trackSubtasks()
    }

    /// Сначала команды: вместе с ними из переписки читается, каких агентов остановили.
    nonisolated static func subtasks(of session: String) -> ([SubAgent], [BackgroundShell]) {
        let shells = BackgroundShells.list(session)
        return (SubAgents.list(session, stopped: BackgroundShells.stoppedAgents(session)), shells)
    }

    /// Один опрос: прочитать переписки сессий вне главного потока и разложить найденное по вкладкам.
    @discardableResult
    func trackSubtasks(_ list: @escaping @Sendable (String) -> ([SubAgent], [BackgroundShell]) = Workspace.subtasks(of:)) -> Task<Void, Never>? {
        var asks: [(id: UUID, sid: String)] = []
        for tab in roots {
            if let sid = tab.sessionId, tab.spec.agent == .claude, tab.spec.utility == nil {
                asks.append((tab.id, sid))
            } else {
                if !tab.agents.isEmpty { tab.agents = [] }
                if !tab.shells.isEmpty { tab.shells = [] }
            }
        }
        guard !asks.isEmpty, !subtaskPolling else { return nil }
        subtaskPolling = true
        let sessions = asks
        return Task {
            let found = await Task.detached(priority: .utility) { sessions.map { list($0.sid) } }.value
            subtaskPolling = false
            for (ask, (agents, shells)) in zip(sessions, found) {
                // пока читали, вкладку закрыли или она перешла на другую сессию
                guard let tab = tabs.first(where: { $0.id == ask.id }), tab.sessionId == ask.sid else { continue }
                // первый опрос сессии сравнивать не с чем: то, что закончилось до него, не звучит
                if SubtaskSound.ended(oldAgents: tab.agents, newAgents: agents, oldShells: tab.shells, newShells: shells) {
                    // пока главный агент работает, его вкладка не закончила: звонок будет, когда закончит он
                    if tab.idle { tab.markCompletion() }
                    SubtaskSound.play()
                }
                if tab.agents != agents { tab.agents = agents }
                if tab.shells != shells { tab.shells = shells }
            }
        }
    }

    /// Узнать тред Codex у вкладок, где его id еще нет: самый ранний новый тред в папке вкладки, начатый после
    /// ее запуска, не занятый другой вкладкой и принадлежащий процессу этой вкладки. Свой значит, что rollout
    /// держит открытым потомок shell вкладки, а если файл сейчас закрыт, что id треда есть в argv потомка codex.
    /// Иначе тред мог начать Codex в iTerm2 в той же папке: не берем и смотрим снова через 5 секунд.
    /// Codex заводит rollout с первым запросом, до него продолжать нечего.
    /// Вкладка, где id уже есть, могла начать другой тред командой /new или /resume: его rollout тоже открыт у нее.
    /// Зовется раз в секунду, а файлы смотрит не чаще раза в 5 секунд и только пока вкладки Codex есть.
    func trackCodexThreads() {
        let codex = tabs.filter { $0.running && $0.spec.agent == .codex && $0.spec.utility == nil }
        guard !codex.isEmpty, !codexScanning, Date().timeIntervalSince(codexScanAt) > 5 else { return }
        let waiting = codex.filter { $0.sessionId == nil }, known = codex.filter { $0.sessionId != nil }
        codexScanAt = Date()
        codexScanning = true
        let since = waiting.map(\.startedAt).min() ?? Date()
        let roots = waiting.map(\.shellPid), knownRoots = known.map(\.shellPid)
        Task.detached(priority: .utility) {
            let threads = roots.isEmpty ? [] : CodexThreads.recent(since: since)
            let open = knownRoots.map { CodexThreads.at(ProcessTree.Snapshot(root: $0).openFiles) }
            // процессы вкладок смотрим, только если есть что сопоставлять
            let trees = threads.isEmpty ? [] : roots.map { ProcessTree.Snapshot(root: $0) }
            await MainActor.run {
                self.codexScanning = false
                var claimed = Set(self.tabs.filter { $0.spec.agent == .codex }.compactMap(\.sessionId))
                let order = waiting.indices.sorted { waiting[$0].startedAt < waiting[$1].startedAt }
                for index in order where index < trees.count {
                    let tab = waiting[index], tree = trees[index]
                    // shell вкладки сменился (перезапуск): дерево снято с прошлого процесса
                    guard tab.running, tab.sessionId == nil, tab.shellPid == tree.root else { continue }
                    let path = (tab.spec.projectPath as NSString).resolvingSymlinksInPath
                    guard let thread = threads.first(where: { thread in
                        !claimed.contains(thread.id) && thread.created >= tab.startedAt.addingTimeInterval(-2)
                            && (thread.cwd as NSString).resolvingSymlinksInPath == path
                            && tree.owns(thread)
                    }) else { continue }
                    claimed.insert(thread.id)
                    tab.sessionId = thread.id
                }
                for (index, tab) in known.enumerated() {
                    guard tab.running, tab.shellPid == knownRoots[index], let current = tab.sessionId,
                          let next = CodexThreads.moved(from: current, open: open[index], claimed: claimed) else { continue }
                    claimed.insert(next)
                    tab.sessionId = next
                }
                self.save()
            }
        }
    }

    // MARK: Уведомления

    /// В демо своя папка: front.json, focus.json и запросы настоящего приложения демо не трогает.
    static let appDir = Demo.active ? (NSTemporaryDirectory() as NSString).appendingPathComponent("agentmeister-demo-app")
        : (AppDirs.cache as NSString).appendingPathComponent("app")
    static let frontFile = (appDir as NSString).appendingPathComponent("front.json")
    static let focusFile = (appDir as NSString).appendingPathComponent("focus.json")
    /// Обмен с редактором editor/agentmeister при переводе строки ввода: edit-<вкладка>.json, .status.json и .cancel.
    static let translateDir = (appDir as NSString).appendingPathComponent("translate")

    /// Вкладка перед глазами. Окно управляет другим Mac: ни одна, и о своих агентах хук уведомит как обычно.
    func frontTab(remote: Bool) -> String { remote ? "" : current?.id.uuidString.lowercased() ?? "" }

    /// Записать, какая вкладка выбрана и активно ли окно. Хук уведомлений не шлет уведомление о вкладке,
    /// на которую ты и так смотришь.
    func writeFront(active: Bool) {
        let front: [String: Any] = ["tab": frontTab(remote: RemoteMacMode.shared.active), "active": active,
                                    "at": Date().timeIntervalSince1970]
        try? FileManager.default.createDirectory(atPath: Self.appDir, withIntermediateDirectories: true)
        if let data = try? JSONSerialization.data(withJSONObject: front) {
            try? data.write(to: URL(fileURLWithPath: Self.frontFile), options: .atomic)
        }
    }

    /// Открыть вкладку из клика по уведомлению: по id вкладки, иначе вкладку с той же сессией, иначе продолжить
    /// сохраненную сессию в новой вкладке, если она не открыта в другом окне. Продолжение только с allowResume:
    /// его дает запрос из focus.json, который пишет хук уведомлений. Ссылка agentmeister:// сама по себе может
    /// прийти от любой программы и только выбирает уже открытую вкладку. true, если что-то открыли.
    @discardableResult
    func focus(tab: String, session: String? = nil, state: AppState? = nil, allowResume: Bool = false) -> Bool {
        let tabId = UUID(uuidString: tab)
        let sid = session.flatMap { $0.range(of: Self.sessionPattern, options: .regularExpression) != nil ? $0.lowercased() : nil }
        if let tabId, let target = tabs.first(where: { $0.id == tabId }) {
            selected = target.id
        } else if let sid, let target = tabs.first(where: { $0.sessionId == sid }) {
            selected = target.id
        } else if allowResume, let sid, !liveElsewhere.contains(sid), let state,
                  let saved = state.sessions.first(where: { $0.id == sid }),
                  let project = state.project(containing: saved.cwd) {
            // агент из сохраненной сессии: id треда Codex иначе ушел бы в claude --resume
            open(LaunchSpec.resume(saved, project: project, state: state))
        } else {
            return false
        }
        current?.rang = false
        RemoteMacMode.shared.leave()
        Self.bringMainWindowForward()
        return true
    }

    /// id сессии Claude Code: UUID в нижнем регистре. Что-то другое в ссылку не пускаем.
    static let sessionPattern = "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"

    /// Открыть сцену главного окна (openWindow(id: "main")). Ставят вьюхи с окружением SwiftUI: главное окно и значок
    /// в строке меню. Горячая клавиша и ссылки зовут bringMainWindowForward без него, а закрытое окно
    /// makeKeyAndOrderFront не вернет.
    static var openMainWindow: (() -> Void)?

    /// Главное окно вперед, и свернутое тоже. Закрытое открывается заново, значок в Dock возвращает
    /// AppDelegate.guardCloseButtons.
    static func bringMainWindowForward() {
        NSApp.activate()
        guard let window = NSApp.windows.first(where: { ($0.identifier?.rawValue.hasPrefix("main") == true || $0.title == "Agentmeister")
                                                        && ($0.isVisible || $0.isMiniaturized) })
        else {
            openMainWindow?()
            return
        }
        if window.isMiniaturized { window.deminiaturize(nil) }
        window.makeKeyAndOrderFront(nil)
    }

    /// Забрать запрос фокуса, который оставил клик по уведомлению. До восстановления вкладок запрос не трогаем:
    /// после запуска приложения нужная вкладка появится только тогда. Старше двух минут запрос уже не нужен.
    func takeFocusRequest(state: AppState) {
        guard restored, pendingRestore == nil, let request = Self.takeFocusFile() else { return }
        focus(tab: request.tab, session: request.session, state: state, allowResume: true)
    }

    /// Прочитать и сразу удалить focus.json, чтобы один запрос не сработал дважды. nil, если файла нет,
    /// он испорчен или старше двух минут.
    static func takeFocusFile() -> (tab: String, session: String?)? {
        guard let data = FileManager.default.contents(atPath: focusFile) else { return nil }
        try? FileManager.default.removeItem(atPath: focusFile)
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tab = obj["tab"] as? String else { return nil }
        if let at = obj["at"] as? Double, Date().timeIntervalSince1970 - at > 120 { return nil }
        return (tab, obj["session"] as? String)
    }

    /// Ссылка agentmeister://focus: выбрать открытую вкладку. Продолжить сохраненную сессию можно, только если
    /// хук уведомлений оставил в focus.json запрос с той же вкладкой и сессией. Запрос забираем в любом случае.
    func focusFromURL(tab: String, session: String?, state: AppState) {
        let request = Self.takeFocusFile()
        let same = { (a: String?, b: String?) in a.map { $0.lowercased() } == b.map { $0.lowercased() } }
        let allow = session != nil && request.map { same($0.session, session) && same($0.tab, tab) } == true
        focus(tab: tab, session: session, state: state, allowResume: allow)
    }

    // MARK: Вкладки по просьбе агента

    static let openDir = (appDir as NSString).appendingPathComponent("open")
    /// Флаги claude, которые можно передать в запросе: форк разговора, продолжение, модель, effort и режим
    /// разрешений без обхода проверок. Остальное отклоняем, запрос может прийти от любой программы этого пользователя.
    private static let permissionModes: Set<String> = ["default", "acceptEdits", "auto", "plan"]
    private static let efforts: Set<String> = ["low", "medium", "high", "xhigh", "max"]
    private static let modelPattern = #"^[A-Za-z0-9][A-Za-z0-9._\[\]-]{0,63}$"#

    /// Забрать запросы agentmeister open_claude и parallel из вкладок этого окна: open/<id>.json. На каждый
    /// пишем ответ <id>.reply.json, CLI ждет его несколько секунд, а без ответа открывает терминал как раньше.
    func takeOpenRequests(state: AppState) {
        guard restored, pendingRestore == nil else { return }
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: Self.openDir) else { return }
        for name in names where name.hasSuffix(".json") && !name.hasSuffix(".reply.json") {
            let id = String(name.dropLast(5))
            let path = (Self.openDir as NSString).appendingPathComponent(name)
            guard id.range(of: Self.sessionPattern, options: .regularExpression) != nil,
                  let data = fm.contents(atPath: path) else { continue }
            try? fm.removeItem(atPath: path)
            if let reply = browserRequest(data, state: state) {
                Self.writeOpenReply(id, reply)
                continue
            }
            // nil: ответ придет позже, после вопроса пользователю
            if let result = openRequest(data, state: state, later: { Self.writeOpenReply(id, $0) }) {
                Self.writeOpenReply(id, result)
            }
        }
    }

    /// Запрос открыть страницу (agent browser) из строгой сессии: agentmeister browse, open_browser и помощник BROWSER.
    /// Поля те же, что у agentmeister://browse, и проверяются так же: только http и https, мимо proxy никак. Nil: это
    /// запрос вкладки.
    private func browserRequest(_ data: Data, state: AppState) -> [String: Any]? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["agent"] as? String == "browser" else { return nil }
        if let at = o["at"] as? Double, Date().timeIntervalSince1970 - at > 30 { return ["ok": false, "error": "stale request"] }
        guard let request = BrowseRequest.parse(file: o) else { return ["ok": false, "error": "not an http(s) address or a bad subscription name"] }
        let opened = request.open(tab: tabs.first { $0.id == request.tab }?.spec, proxy: state.proxy)
        return opened ? ["ok": true] : ["ok": false, "error": "there's no such subscription"]
    }

    private static func writeOpenReply(_ id: String, _ result: Result<TerminalTab, OpenRefusal>) {
        var reply: [String: Any] = ["ok": false]
        switch result {
        case .success(let tab):
            reply = ["ok": true, "tab": tab.id.uuidString.lowercased(),
                     "agent": tab.spec.terminal ? "terminal" : tab.spec.agent.rawValue,
                     "route": AskRoute.key(direct: tab.spec.direct, subscription: tab.spec.subscription)]
        case .failure(let error): reply["error"] = error.text
        }
        writeOpenReply(id, reply)
    }

    private static func writeOpenReply(_ id: String, _ reply: [String: Any]) {
        if let out = try? JSONSerialization.data(withJSONObject: reply) {
            try? out.write(to: URL(fileURLWithPath: (openDir as NSString).appendingPathComponent(id + ".reply.json")), options: .atomic)
        }
    }

    struct OpenRefusal: Error { let text: String }

    /// Запрос открыть вкладку. Он должен прийти из открытой вкладки этого окна (id в AGENTMEISTER_TAB), папка
    /// должна лежать в папке проектов, а маршрут агента с настроенным proxy всегда через него (LaunchSpec.route):
    /// иначе сессия из песочницы открыла бы себе сессию без нее. Claude Code и Codex (agent) идут по маршруту по
    /// умолчанию. Терминал (agent terminal) открывается по маршруту из route и без команды, а напрямую только
    /// после подтверждения пользователя: тогда ответ nil, а итог приходит в later. Папку Codex и терминала запрос
    /// несет в cwd, а не в path: приложение, которое еще не знает agent, такой запрос отклонит, а не откроет вместо
    /// них Claude.
    private func openRequest(_ data: Data, state: AppState,
                             later: @escaping (Result<TerminalTab, OpenRefusal>) -> Void) -> Result<TerminalTab, OpenRefusal>? {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return .failure(OpenRefusal(text: "bad request"))
        }
        let kind = (o["agent"] as? String) ?? "claude"
        guard ["claude", "codex", "terminal"].contains(kind),
              let path = (kind == "claude" ? o["path"] : o["cwd"]) as? String, !path.isEmpty else {
            return .failure(OpenRefusal(text: "bad request"))
        }
        if let at = o["at"] as? Double, Date().timeIntervalSince1970 - at > 30 { return .failure(OpenRefusal(text: "stale request")) }
        guard let from = (o["from"] as? String).flatMap(UUID.init(uuidString:)),
              let requester = tabs.first(where: { $0.id == from && $0.running }) else {
            return .failure(OpenRefusal(text: "the requesting tab isn't open in Agentmeister"))
        }
        let folder = (path as NSString).standardizingPath
        var isDir: ObjCBool = false
        let roots = (state.projectsDirs ?? [state.projectsDir]).filter { !$0.isEmpty }.map { ($0 as NSString).standardizingPath }
        guard FileManager.default.fileExists(atPath: folder, isDirectory: &isDir), isDir.boolValue,
              roots.contains(where: { folder.hasPrefix($0 + "/") }) else {
            return .failure(OpenRefusal(text: "the folder isn't inside the projects folder"))
        }
        let flags = (o["flags"] as? [String]) ?? []
        let name = (o["name"] as? String).flatMap { $0.isEmpty ? nil : String($0.prefix(80)) } ?? (folder as NSString).lastPathComponent
        if kind != "claude" {
            guard flags.isEmpty, o["subtask"] as? Bool != true, o["inherit"] as? Bool != true else {
                return .failure(OpenRefusal(text: "flags, subtask and inherit are only for Claude Code"))
            }
        }
        if kind == "terminal" {
            return openTerminalRequest(o, name: name, folder: folder, requester: requester, state: state, later: later)
        }
        var i = 0
        while i < flags.count {
            switch flags[i] {
            case "--fork-session", "--continue": i += 1
            case "--resume" where i + 1 < flags.count && flags[i + 1].range(of: Self.sessionPattern, options: .regularExpression) != nil: i += 2
            case "--permission-mode" where i + 1 < flags.count && Self.permissionModes.contains(flags[i + 1]): i += 2
            case "--effort" where i + 1 < flags.count && Self.efforts.contains(flags[i + 1]): i += 2
            case "--model" where i + 1 < flags.count && flags[i + 1].range(of: Self.modelPattern, options: .regularExpression) != nil: i += 2
            default: return .failure(OpenRefusal(text: "flag \(flags[i]) isn't allowed"))
            }
        }
        let inherit = o["inherit"] as? Bool == true
        let subtask = o["subtask"] as? Bool == true
        var spec = LaunchSpec(projectName: name, projectPath: folder, agent: kind == "codex" ? .codex : .claude)
        spec.route(for: requester.spec, inherit: inherit || subtask, state: state)
        spec.firstPrompt = (o["prompt"] as? String) ?? ""
        spec.extraFlags = flags
        // current: caffeinate и Remote Control как у вкладки, которая просит, если их не задали явно
        spec.awake = (o["awake"] as? Bool) ?? (inherit && requester.spec.awake)
        spec.remoteControl = spec.agent == .claude && ((o["remote_control"] as? Bool) ?? (inherit && requester.remoteControlOn))
        if subtask { spec.parent = requester.id }
        open(spec, select: false)
        if let tab = tabs.last(where: { $0.spec.projectPath == folder }) { return .success(tab) }
        return .failure(OpenRefusal(text: "the tab didn't open"))
    }

    /// Сколько ждет вопрос о прямом терминале. CLI ждет ответа чуть дольше (tab_open.CONFIRM_WAIT).
    static let directTerminalConfirmWait: TimeInterval = 120

    /// Терминал по просьбе агента: маршрут из route (direct, vps, vps:<подписка>), без него маршрут терминала
    /// из настроек. Команды нет. Напрямую терминал идет мимо песочницы и proxy, поэтому его открывает только
    /// пользователь кнопкой в окне с предупреждением, итог уходит в later.
    private func openTerminalRequest(_ o: [String: Any], name: String, folder: String, requester: TerminalTab,
                                     state: AppState,
                                     later: @escaping (Result<TerminalTab, OpenRefusal>) -> Void) -> Result<TerminalTab, OpenRefusal>? {
        if let prompt = o["prompt"] as? String, !prompt.isEmpty {
            return .failure(OpenRefusal(text: "a terminal takes no command"))
        }
        let configured = state.proxy?.configured == true
        var direct = state.routeDirect(.terminal)
        var subscription = direct ? nil : state.defaultSubscription(.terminal)
        if let route = o["route"] as? String {
            if route == "direct" {
                direct = true
                subscription = nil
            } else if route == "vps" || route.hasPrefix("vps:") {
                guard configured else { return .failure(OpenRefusal(text: "the proxy isn't set up")) }
                direct = false
                subscription = AskRoute.subscription(route)
                if let only = subscription, !(state.proxy?.choices ?? []).contains(where: { $0.name == only }) {
                    return .failure(OpenRefusal(text: "there's no subscription \(only)"))
                }
            } else {
                return .failure(OpenRefusal(text: "unknown route \(route)"))
            }
        }
        direct = direct || !configured
        let openIt: () -> Result<TerminalTab, OpenRefusal> = { [weak self] in
            guard let self else { return .failure(OpenRefusal(text: "the window closed")) }
            self.openTerminal(name: name, path: folder, direct: direct, state: state, subscription: subscription)
            if let tab = self.tabs.last(where: { $0.spec.projectPath == folder && $0.spec.terminal }) { return .success(tab) }
            return .failure(OpenRefusal(text: "the tab didn't open"))
        }
        guard direct else { return openIt() }
        guard let window = requester.view.window ?? NSApp.mainWindow ?? NSApp.keyWindow else {
            return .failure(OpenRefusal(text: "no Agentmeister window to ask the user"))
        }
        let l = L(state.lang)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l.t("Открыть терминал напрямую?", "Open a direct terminal?")
        alert.informativeText = l.t(
            "Агент во вкладке «\(requester.spec.projectName)» просит открыть терминал в \(tilde(folder)) напрямую: без "
                + "песочницы и без proxy. Команду в нем агент не запустит, но все, что ты наберешь там сам, пойдет мимо "
                + "песочницы. Открывай, только если сам об этом просил.",
            "The agent in the \(requester.spec.projectName) tab asks to open a terminal in \(tilde(folder)) directly: "
                + "without the sandbox and without the proxy. The agent can't run a command there, but everything you "
                + "type there yourself bypasses the sandbox. Open it only if you asked for it.")
        // Return отказывает, открыть можно только кнопкой
        alert.addButton(withTitle: l.t("Не открывать", "Don't open"))
        alert.addButton(withTitle: l.t("Открыть напрямую", "Open directly"))
        alert.buttons[0].keyEquivalent = "\r"
        alert.buttons[1].keyEquivalent = ""
        alert.buttons[1].hasDestructiveAction = true
        alert.beginSheetModal(for: window) { response in
            guard response == .alertSecondButtonReturn else {
                later(.failure(OpenRefusal(text: response == .abort ? "the user didn't answer in time"
                                                                    : "the user declined a direct terminal")))
                return
            }
            later(openIt())
        }
        NSApp.requestUserAttention(.informationalRequest)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.directTerminalConfirmWait) { [weak alert, weak window] in
            if let sheet = alert?.window, sheet.sheetParent != nil { window?.endSheet(sheet, returnCode: .abort) }
        }
        return nil
    }

    func terminateAll() {
        tabs.forEach { $0.terminate() }
    }
}

/// Треды Codex, начатые недавно, прямо из ~/.codex/sessions. Codex не пишет реестр открытых сессий, как Claude
/// Code, поэтому вкладка узнает свой тред так: новый rollout в ее папке, начатый после запуска вкладки.
enum CodexThreads {
    struct Thread {
        let id: String
        let cwd: String
        let created: Date
        /// Файл rollout: по нему видно, какой процесс пишет тред.
        var path = ""
    }

    static var home: String {
        LoginEnvironment.codexHome
    }

    /// Треды с первой строкой session_meta, файлы которых менялись после since. Смотрим только папки дней
    /// от since до сегодня: Codex раскладывает rollout по sessions/ГГГГ/ММ/ДД.
    nonisolated static func recent(since: Date) -> [Thread] {
        let fm = FileManager.default
        let root = (home as NSString).appendingPathComponent("sessions")
        let calendar = Calendar.current
        var day = calendar.startOfDay(for: since.addingTimeInterval(-86400))
        var out: [Thread] = []
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        while day <= Date() {
            let c = calendar.dateComponents([.year, .month, .day], from: day)
            let dir = String(format: "%@/%04d/%02d/%02d", root, c.year ?? 0, c.month ?? 0, c.day ?? 0)
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
                let path = (dir as NSString).appendingPathComponent(name)
                guard let modified = (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date,
                      modified >= since.addingTimeInterval(-5),
                      var thread = firstLine(path, iso: iso) else { continue }
                thread.path = path
                out.append(thread)
            }
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? Date.distantFuture
        }
        return out.sorted { $0.created < $1.created }
    }

    /// Треды открытых rollout-файлов.
    nonisolated static func at(_ paths: Set<String>) -> [Thread] {
        guard !paths.isEmpty else { return [] }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return paths.compactMap { firstLine($0, iso: iso) }
    }

    /// На какой тред перешла вкладка с тредом current. Codex может держать открытым и прежний rollout: тогда новый
    /// тот, что начат позже. Прежний закрыт, а открыт один другой: его продолжили через /resume. nil: остались в том же.
    nonisolated static func moved(from current: String, open: [Thread], claimed: Set<String>) -> String? {
        let others = open.filter { $0.id != current && !claimed.contains($0.id) }
        guard let next = others.max(by: { $0.created < $1.created }) else { return nil }
        if let mine = open.first(where: { $0.id == current }) { return next.created > mine.created ? next.id : nil }
        return others.count == 1 ? next.id : nil
    }

    private nonisolated static func firstLine(_ path: String, iso: ISO8601DateFormatter) -> Thread? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        // в первой строке лежат и инструкции модели, она бывает в десятки килобайт
        guard let data = try? handle.read(upToCount: 1 << 20),
              let end = data.firstIndex(of: UInt8(ascii: "\n")) ?? (data.isEmpty ? nil : data.endIndex),
              let row = try? JSONSerialization.jsonObject(with: data[..<end]) as? [String: Any],
              row["type"] as? String == "session_meta",
              let meta = row["payload"] as? [String: Any],
              let id = meta["id"] as? String, let cwd = meta["cwd"] as? String,
              let stamp = meta["timestamp"] as? String, let created = iso.date(from: stamp) else { return nil }
        // треды субагентов Codex заводит сам, это не разговор вкладки
        if meta["source"] is [String: Any] || meta["thread_source"] as? String == "subagent" { return nil }
        // codex exec и codex mcp-server внутри вкладки тоже не ее разговор
        if let source = meta["source"] as? String, ["exec", "mcp"].contains(source) { return nil }
        return Thread(id: id.lowercased(), cwd: cwd, created: created)
    }
}

/// Процессы вкладки через libproc: потомки shell, их открытые файлы и argv. Нужно, чтобы вкладка Codex взяла
/// свой тред, а не тред Codex из iTerm2 в той же папке. Приложение идет вне песочницы и видит процессы своего
/// пользователя, как lsof.
enum ProcessTree {
    /// Потомки root, открытые ими файлы и argv тех, кто похож на codex. Снимок делается вне главного потока.
    struct Snapshot {
        let root: pid_t
        /// Открытые потомками rollout-файлы, пути приведены через samePath.
        var openFiles: Set<String> = []
        /// argv потомков, у которых в пути программы или в argv есть codex.
        var codexArgv: [[String]] = []

        nonisolated init(root: pid_t) {
            self.root = root
            for pid in ProcessTree.descendants(of: root) {
                // нужны только rollout, остальные файлы node и codex не приводим
                for file in ProcessTree.openFiles(of: pid) where (file as NSString).lastPathComponent.hasPrefix("rollout-") {
                    openFiles.insert(ProcessTree.samePath(file))
                }
                if let argv = ProcessTree.arguments(of: pid), argv.contains(where: ProcessTree.isCodex) {
                    codexArgv.append(argv)
                }
            }
        }

        /// Тред принадлежит вкладке: его rollout открыт у потомка, а если закрыт между записями, id треда
        /// стоит в argv потомка codex (codex resume <id>).
        nonisolated func owns(_ thread: CodexThreads.Thread) -> Bool {
            if !thread.path.isEmpty, openFiles.contains(ProcessTree.samePath(thread.path)) { return true }
            return codexArgv.contains { argv in argv.contains { $0.lowercased().contains(thread.id) } }
        }
    }

    /// Один путь в одном виде: без симлинков и без /private, который macOS дописывает к /var и /tmp.
    nonisolated static func samePath(_ path: String) -> String {
        (path as NSString).resolvingSymlinksInPath
    }

    nonisolated static func isCodex(_ arg: String) -> Bool {
        (arg as NSString).lastPathComponent.lowercased().contains("codex")
    }

    /// Все потомки root обходом в ширину по PROC_PPID_ONLY. Предел на случай дерева, которое растет под нами.
    nonisolated static func descendants(of root: pid_t) -> [pid_t] {
        guard root > 1 else { return [] }
        var out: [pid_t] = []
        var queue = [root]
        var seen: Set<pid_t> = [root]
        while !queue.isEmpty, out.count < 1024 {
            let pid = queue.removeFirst()
            for child in children(of: pid) where seen.insert(child).inserted {
                out.append(child)
                queue.append(child)
            }
        }
        return out
    }

    nonisolated static func children(of pid: pid_t) -> [pid_t] {
        let estimate = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), nil, 0)
        guard estimate > 0 else { return [] }
        // запас: между двумя вызовами могли появиться новые дети
        var pids = [pid_t](repeating: 0, count: Int(estimate) / MemoryLayout<pid_t>.stride + 16)
        let bytes = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), buffer.baseAddress, Int32(buffer.count))
        }
        guard bytes > 0 else { return [] }
        return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    /// Пути файлов, открытых процессом: PROC_PIDLISTFDS, затем PROC_PIDFDVNODEPATHINFO по каждому vnode.
    nonisolated static func openFiles(of pid: pid_t) -> [String] {
        let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimate > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimate) / stride + 16)
        let bytes = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard bytes > 0 else { return [] }
        var out: [String] = []
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for fd in fds.prefix(Int(bytes) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if !path.isEmpty { out.append(path) }
        }
        return out
    }

    /// argv процесса из KERN_PROCARGS2: argc, путь программы, нули выравнивания, затем argc строк.
    /// Первым элементом идет путь программы, чтобы узнать codex и тогда, когда argv[0] у него node.
    nonisolated static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let data = buffer.prefix(size)
        let argc = data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var index = data.startIndex + 4
        func next() -> String? {
            while index < data.endIndex, data[index] == 0 { index += 1 }
            guard index < data.endIndex else { return nil }
            let end = data[index...].firstIndex(of: 0) ?? data.endIndex
            defer { index = end }
            return String(decoding: data[index..<end], as: UTF8.self)
        }
        guard let exec = next() else { return nil }
        var out = [exec]
        for _ in 0..<max(0, Int(argc)) {
            guard let arg = next() else { break }
            out.append(arg)
        }
        return out
    }
}

/// Настройки встроенного браузера. Хранятся в UserDefaults, переключаются в Настройки → Proxy.
enum BrowserSettings {
    static let forAgentKey = "browserForAgent"
    static let linkPlaceKey = "browserLinkPlace"
    /// Страницы, которые открывает агент во вкладке через proxy. По умолчанию включено.
    static var forAgent: Bool { UserDefaults.standard.object(forKey: forAgentKey) as? Bool ?? true }
    /// Где открыть ссылку, по которой кликнули во вкладке через proxy. По умолчанию спросить. До выбора места
    /// был переключатель browserForLinks, включенный значил встроенный браузер.
    static var linkPlace: LinkPlace {
        if let raw = UserDefaults.standard.string(forKey: linkPlaceKey), let place = LinkPlace(rawValue: raw) { return place }
        return UserDefaults.standard.bool(forKey: "browserForLinks") ? .builtin : .ask
    }
}

/// Ключ переводчика для ⌘⇧T: файл в ~/.config/agentmeister, как его сохраняет agentmeister translate key, или переменная
/// окружения. Без ключа перевод не начнется, вместо этого во вкладке карточка с полем для ключа.
@MainActor
enum TranslateKey {
    static var saved: Bool {
        let env = LoginEnvironment.shared
        let config = AppDirs.config
        let files = ["openrouter-key", "gemini-key"].map { (config as NSString).appendingPathComponent($0) }
        let inFile = files.contains { path in
            (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        return inFile || ["OPENROUTER_API_KEY", "GEMINI_API_KEY"].contains { env[$0]?.isEmpty == false }
    }

    /// Чей ключ по виду, как key_provider в translate.py: nil, если не похож ни на один.
    nonisolated static func provider(_ key: String) -> String? {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.wholeMatch(of: #/sk-or-[A-Za-z0-9_-]{16,200}/#) != nil { return "OpenRouter" }
        if key.wholeMatch(of: #/(?:AIza[0-9A-Za-z_-]{30,60}|AQ\.[0-9A-Za-z_.-]{30,100})/#) != nil { return "Google AI Studio" }
        return nil
    }
}

/// Терминал вкладки. Отличается от SwiftTerm одним: ссылки http и https из вкладки через proxy может открыть
/// во встроенном браузере. Во вкладке входа так всегда, пока включен браузер для агента. В остальных вкладках
/// место берется из настройки, по умолчанию приложение спрашивает (LinkPlaceSheet).
final class AppTerminalView: LocalProcessTerminalView {
    weak var tab: TerminalTab?
    /// Терминал этого вида: из него телефон и другой Mac получают адреса именованных ссылок.
    let core = TerminalCore()

    override init(frame: NSRect) {
        super.init(frame: frame)
        // оба обработчика ниже сработают сразу, еще до запуска процесса
        feed(text: "\u{1b}[?25l\u{1b}[?25h")
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    nonisolated override func hideCursor(source: Terminal) {
        core.keep(source)
        super.hideCursor(source: source)
    }

    nonisolated override func showCursor(source: Terminal) {
        core.keep(source)
        super.showCursor(source: source)
    }

    /// Что набрано с последнего Enter. Байты, уходящие агенту, SwiftTerm мимо вида шлет прямо процессу, поэтому
    /// строка собирается из нажатий.
    private var line = TypedLine()

    /// Enter после /exit, а в терминале после exit: вкладка закроется, когда процесс завершится. Строку видно и по
    /// нажатиям, и на экране: нажатия не знают о вставке и истории, а экран отстает от быстрого набора.
    private func noteExitAsked(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) {
        guard let tab, tab.running, !modifiers.contains(.command) else { return }
        let enter = modifiers.isEmpty && (event.keyCode == 36 || event.keyCode == 76)
        // стрелки и прочие клавиши без текста приходят знаками из области F700
        let special = event.characters?.unicodeScalars.contains { (0xF700...0xF8FF).contains($0.value) } ?? true
        let bytes: [UInt8] = enter ? [0x0d] : special || event.keyCode == 36 ? [0x1b] : Array((event.characters ?? "").utf8)
        var asked = line.feed(bytes[...]).contains { TypedLine.asksToExit($0, terminal: tab.spec.terminal) }
        if enter, !asked, let screen = terminalContentSnapshot(region: .viewport),
           let row = screen.rows.first(where: { $0.absoluteRow == screen.cursorRow }) {
            let text = row.cells.prefix(screen.cursorColumn).map { $0.isBlank ? " " : $0.text }.joined()
            asked = TypedLine.asksToExit(prompt: text, terminal: tab.spec.terminal)
        }
        if asked { tab.exitAskedAt = Date() }
    }

    /// Ключ темы, которую TerminalThemes.apply уже поставила этому терминалу. nil, пока не ставила.
    var themeKey: String?

    /// Звонок: по настройке подсветить вкладку, проиграть звук или ничего.
    nonisolated override func bell(source: Terminal) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                // во вкладке Codex звонок значит вопрос (LaunchSpec.codexQuestionFlags)
                if let tab = self?.tab, tab.spec.codexSession {
                    QuestionSound.asked(by: tab)
                    return
                }
                switch TerminalPrefs.bell {
                case "sound": NSSound.beep()
                case "tab": self?.tab?.rang = true
                default: break
                }
            }
        }
    }

    override func paste(_ sender: Any) {
        if tab?.inputBusy == true { return }
        if !pasteImage() { super.paste(sender) }
    }

    private var frozen: NSView?

    /// Положить снимок терминала поверх него самого, в те же границы, чтобы он совпадал с экраном до пикселя.
    /// Пока Claude Code переводит строку ввода в редакторе, видна вкладка, а не пустой экран редактора.
    func freeze() {
        guard frozen == nil, bounds.width > 0, bounds.height > 0,
              let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return }
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        let view = NSImageView(frame: bounds)
        view.image = image
        // окно могут растянуть, пока идет перевод: снимок не тянется, а стоит в своем размере у верхнего левого
        // угла, остальное фон терминала. Через секунду-две Claude Code перерисует экран под новый размер
        view.imageScaling = .scaleNone
        view.imageAlignment = .alignTopLeft
        view.autoresizingMask = [.width, .height]
        view.wantsLayer = true
        // фон терминала рисует контейнер, а не сам SwiftTerm, и снимок вне букв прозрачен. Без своего фона
        // сквозь него видно живой экран, когда Claude Code уже вернулся из редактора
        view.layer?.backgroundColor = nativeBackgroundColor.cgColor
        // чуть притушить, чтобы карточка читалась
        let dim = CALayer()
        dim.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        dim.frame = view.bounds
        dim.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(dim)
        addSubview(view)
        frozen = view
    }

    func unfreeze() {
        frozen?.removeFromSuperview()
        frozen = nil
    }

    static func handleTerminalKey(_ event: NSEvent) -> NSEvent? {
        // во время перевода строки ввода клавиши во вкладку не идут, Esc отменяет перевод; сочетания с ⌘ работают
        if let view = event.window?.firstResponder as? AppTerminalView, let tab = view.tab, tab.inputBusy,
           !event.modifierFlags.contains(.command) {
            if event.keyCode == 53 { tab.cancelInputTranslation() }  // Esc
            return nil
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if let view = event.window?.firstResponder as? AppTerminalView {
            view.noteExitAsked(event, modifiers: modifiers)
            if view.handlePromptDelete(event, modifiers: modifiers) { return nil }
            if modifiers == .command, event.shortcutLetter == "x", view.cutPromptText() { return nil }
            if modifiers == .shift, [123, 124].contains(event.keyCode), view.tab?.spec.codexSession == true,
               let rows = view.terminalContentSnapshot(region: .viewport)?.rows,
               let interaction = CodexInteraction.read(rows.map(\.text)),
               let sequence = interaction.choice.shiftArrow(event.keyCode).flatMap({ CodexInteraction.keys[$0] }) {
                view.endPromptKeys()
                view.press(sequence)
                return nil
            }
            // ⇧← ⇧→ по символу, ⌥⇧ и ⌃⇧ по слову, ⌘⇧ до края строки, ⌘⇧↑ ⌘⇧↓ до края ввода
            let arrows: [UInt16: Bool] = [123: false, 124: true, 126: false, 125: true]
            let vertical = event.keyCode == 126 || event.keyCode == 125
            let unit: PromptMouseLine.StepUnit? = switch modifiers.subtracting(.shift) {
            case [] where !vertical: .character
            case .option where !vertical, .control where !vertical: .word
            case .command: vertical ? .all : .line
            default: nil
            }
            if let forward = arrows[event.keyCode], modifiers.contains(.shift), let unit,
               view.tab?.spec.claudeSession == true || view.tab?.spec.codexSession == true,
               view.extendPromptSelection(forward: forward, unit: unit) {
                return nil
            }
            if event.type == .keyDown, !event.modifierFlags.contains(.command) || arrows[event.keyCode] != nil {
                view.endPromptKeys()
            }
        }
        if modifiers == .command, event.shortcutLetter == "a",
           let view = event.window?.firstResponder as? AppTerminalView, view.selectPromptText() { return nil }
        // картинка в поле первого запроса, там вставка только по ⌘V
        if modifiers == .command, event.shortcutLetter == "v", PromptPaste.handle(event) {
            return nil
        }
        guard modifiers == .control || modifiers == .command,
              event.characters == "\u{16}" || event.shortcutLetter == "v",
              let view = event.window?.firstResponder as? AppTerminalView,
              view.pasteImage() else { return event }
        return nil
    }

    /// Картинка из буфера или файлы изображений из Finder. Codex получает file URL, Claude Code путь,
    /// и оба превращают его в [Image #N]. Форматы, которых агент не знает, приходят уже в PNG (ImageFiles).
    private func pasteImage() -> Bool {
        guard let tab, tab.running, tab.spec.codexSession || tab.spec.claudeSession,
              let pasted = ImageFiles.read(.general),
              // среди файлов не только картинки: обычная вставка, как раньше
              pasted.others.isEmpty else { return false }
        if tab.spec.claudeSession, !pasted.images.isEmpty {
            pasteClaudeImages(pasted.images, text: pasted.images.map { Self.escaped($0.path) }.joined(separator: " "))
        } else if let url = pasted.images.first, pasted.images.count == 1 {
            pasteText(url.absoluteString)
        } else if !pasted.images.isEmpty {
            return false
        }
        ImageFiles.showError(pasted, window: window)
        return true
    }

    // Картинка в строке ввода Claude Code видна только как [Image #N], а файл Claude Code сохраняет лишь при
    // отправке. Поэтому номер N приложение узнает само: после вставки ищет на экране новый [Image #N] и
    // запоминает, какой файл вставило. Клик по [Image #N] показывает этот файл в Quick Look.
    private var pastedImages: [Int: URL] = [:]
    private var pastedImagesSession: String?
    private var imagePressTaken = false
    private var previewURL: URL?

    private func pasteClaudeImages(_ images: [URL], text: String) {
        let before = images.isEmpty ? [:] : imageTokenCounts()
        pasteText(text)
        if !images.isEmpty { claimImages(images, before: before, attempt: 0) }
    }

    /// Claude Code заменяет путь на [Image #N] не сразу. Новые номера ищем несколько раз, пока они не появятся.
    private func claimImages(_ images: [URL], before: [Int: Int], attempt: Int) {
        let delays = [0.1, 0.2, 0.4, 0.8, 1.6]
        guard attempt < delays.count else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
            guard let self else { return }
            let added = self.imageTokenCounts().filter { $0.value > before[$0.key, default: 0] }.keys.sorted()
            if added.count < images.count, attempt + 1 < delays.count {
                self.claimImages(images, before: before, attempt: attempt + 1)
                return
            }
            self.syncImageSession()
            // номера у Claude Code только растут, новые картинки получают старшие
            for (number, url) in zip(added.suffix(images.count), images) { self.pastedImages[number] = url }
        }
    }

    /// /clear и перезапуск начинают нумерацию заново, старые номера к новой сессии не относятся.
    private func syncImageSession() {
        let session = tab?.sessionId
        if pastedImagesSession == nil {
            pastedImagesSession = session
        } else if let session, session != pastedImagesSession {
            pastedImages = [:]
            pastedImagesSession = session
        }
    }

    private func liveRows() -> [TerminalContentRowSnapshot] {
        guard let viewport = terminalContentSnapshot(region: .viewport) else { return [] }
        let top = viewport.liveTopRow
        return terminalContentSnapshot(region: .rows(top..<(top + viewport.dimensions.rows)))?.rows ?? []
    }

    private func imageTokenCounts() -> [Int: Int] {
        var counts: [Int: Int] = [:]
        for row in liveRows() {
            for token in Self.imageTokens(row.cells.map(\.text)) { counts[token.number, default: 0] += 1 }
        }
        return counts
    }

    /// [Image #N] в строке экрана: столбцы и номер. Одна ячейка это один столбец, поэтому ищем по ячейкам.
    static func imageTokens(_ cells: [String]) -> [(columns: ClosedRange<Int>, number: Int)] {
        let prefix = "[Image #".map(String.init)
        var found: [(columns: ClosedRange<Int>, number: Int)] = []
        var i = 0
        while i + prefix.count < cells.count {
            guard Array(cells[i..<(i + prefix.count)]) == prefix else {
                i += 1
                continue
            }
            var j = i + prefix.count
            var digits = ""
            while j < cells.count, let c = cells[j].first, cells[j].count == 1, c.isASCII, c.isNumber {
                digits.append(c)
                j += 1
            }
            if !digits.isEmpty, j < cells.count, cells[j] == "]", let number = Int(digits) {
                found.append((i...j, number))
                i = j + 1
            } else {
                i += 1
            }
        }
        return found
    }

    /// Файл картинки [Image #N], которую вставили во вкладку через приложение (⌘V или перетаскивание). nil, если
    /// номер не наш или файла уже нет. Окно правки ввода (⌘E) показывает по нему миниатюру.
    func pastedImageFile(_ number: Int) -> URL? {
        guard tab?.spec.claudeSession == true, !pastedImages.isEmpty else { return nil }
        syncImageSession()
        guard let url = pastedImages[number] else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else {
            pastedImages[number] = nil
            return nil
        }
        return url
    }

    private func imageUnderPointer(_ event: NSEvent) -> URL? {
        guard tab?.spec.claudeSession == true, !pastedImages.isEmpty,
              let viewport = terminalContentSnapshot(region: .viewport) else { return nil }
        syncImageSession()
        let index = characterIndex(for: event.locationInWindow)
        let cols = viewport.dimensions.cols
        guard cols > 0, index >= 0 else { return nil }
        let line = index / cols, col = index % cols
        guard viewport.rows.indices.contains(line) else { return nil }
        let token = Self.imageTokens(viewport.rows[line].cells.map(\.text)).first { $0.columns.contains(col) }
        guard let number = token?.number, let url = pastedImages[number] else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else {
            pastedImages[number] = nil
            return nil
        }
        return url
    }

    private func showPreview(_ url: URL) {
        previewURL = url
        window?.makeFirstResponder(self)
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible, panel.dataSource === self {
            panel.reloadData()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        previewURL != nil
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.reloadData()
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        previewURL = nil
    }

    // Файлы из Finder и скриншоты: путь вставляется в строку ввода, как в Terminal и iTerm2. Claude Code
    // по пути к картинке прикладывает ее к сообщению.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.files(sender).isEmpty || tab?.running != true ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        // картинки в форматах, которых Claude Code не знает, уходят копией в PNG, остальные файлы как есть
        let files = Self.files(sender).map { ImageFiles.isNative($0) ? $0 : Self.converted($0) }
        guard !files.isEmpty, tab?.running == true else { return false }
        window?.makeFirstResponder(self)
        let text = files.map { Self.escaped($0.path) }.joined(separator: " ") + " "
        if tab?.spec.claudeSession == true {
            pasteClaudeImages(files.filter(ImageFiles.isNative), text: text)
        } else {
            pasteText(text)
        }
        return true
    }

    private static func converted(_ url: URL) -> URL {
        guard (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.conforms(to: .image) == true else { return url }
        return ImageFiles.attachable(url) ?? url
    }

    private static func files(_ sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// Путь для строки ввода: пробелы, кавычки и скобки через обратную косую черту, как при перетаскивании в Terminal.
    static func escaped(_ path: String) -> String {
        let special = Set(" \t\\'\"()[]{}&;|<>$`!*?#~")
        return path.map { special.contains($0) ? "\\" + String($0) : String($0) }.joined()
    }

    private var downloadPress: (point: NSPoint, label: String?, save: Bool)?

    /// `inRow` says the press was on an input row, a drag may also start above or below the input.
    private var promptPress: (line: PromptMouseLine, offset: Int, clicks: Int, inRow: Bool)?
    private var lastPromptDrag: NSEvent?
    private var promptSelection: (line: PromptMouseLine, range: Range<Int>, text: String)?
    /// Выделение стрелками с Shift: неподвижный конец и куда ушел курсор агента. Экран за быстрыми нажатиями
    /// отстает, поэтому положение курсора помним сами.
    private var promptKeys: (line: PromptMouseLine, anchor: Int, head: Int)?
    /// The last drag started or ended in the prompt: on its rows or under them, not in the output above.
    private var promptTouched = false

    private func promptLine(tokens: Bool = false) -> (line: PromptMouseLine, top: Int, cell: CGSize)? {
        guard let tab, tab.running, !tab.inputBusy, !hasMarkedText(),
              tab.spec.claudeSession || tab.spec.codexSession,
              let screen = terminalContentSnapshot(region: .viewport),
              let line = PromptMouseLine(screen, agent: tab.spec.agent, tokens: tokens) else { return nil }
        // the caret covers the character under it, two columns wide over a wide one
        let cells = screen.rows.first { $0.absoluteRow == screen.cursorRow }?.cells ?? []
        let span = screen.cursorColumn < cells.count ? max(1, cells[screen.cursorColumn].width) : 1
        let cell = CGSize(width: caretFrame.width / CGFloat(span), height: caretFrame.height)
        return (line, screen.capturedRange.lowerBound, cell)
    }

    /// Where the pointer is in the input. `offset` is before the character under the pointer, as SwiftTerm starts and
    /// ends a highlight, `caret` is the character boundary nearest to it, where a click puts the cursor. A drag may
    /// start or end above or below the input, or out of the view: then it counts from the input start or the input
    /// end, and `inRow` is false. `inComposer` says the pointer is on the prompt rows or under them.
    private func promptHit(_ event: NSEvent, drag: Bool = false)
        -> (line: PromptMouseLine, offset: Int, caret: Int, inRow: Bool, inComposer: Bool)? {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let (line, top, cell) = promptLine(), line.columns > 0 else { return nil }
        var point = convert(event.locationInWindow, from: nil)
        // SwiftTerm counts the strip right of the last column as the next row
        let width = cell.width
        if width > 0 { point.x = min(max(point.x, 0), CGFloat(line.columns) * width - width / 2) }
        let index = bounds.contains(point) ? characterIndex(for: convert(point, to: nil)) : -1
        // out of the view: just above its top or below its bottom
        let row = index >= 0 ? top + index / line.columns : point.y > bounds.maxY ? top - 1 : Int.max
        if index >= 0, let offset = line.offset(row: row, column: index % line.columns) {
            let column = width > 0 ? Double(point.x / width) : Double(index % line.columns)
            return (line, offset, line.caretOffset(row: row, column: column) ?? offset, true, true)
        }
        guard drag else { return nil }
        let end = row < line.top ? 0 : line.length
        return (line, end, end, false, row >= line.top)
    }

    /// ⌘A in the agent's input highlights its text, as in a text field, and Delete then erases it. The highlight is
    /// SwiftTerm's own, made by a drag from the input start to its end, so ⌘C copies it too. False when the cursor is
    /// not in the input or the input is empty: then ⌘A selects the whole terminal as before.
    func selectPromptText() -> Bool {
        guard let (line, top, cell) = promptLine(tokens: true), line.length > 0 else { return false }
        promptKeys = nil
        guard highlightPrompt(line, 0..<line.length, top: top, cell: cell), let text = getSelection(),
              let range = line.selection(from: 0, to: line.length, word: false, selected: text) else {
            selectNone()
            return false
        }
        promptSelection = (line, range, text)
        promptTouched = true
        return true
    }

    /// ⇧← и ⇧→ выделяют по символу, с ⌥, ⌘ или Ctrl по слову: так же, как без Shift прыгает курсор агента (⌘← SwiftTerm
    /// шлет как Esc b). Курсор агента едет за подвижным концом, Delete стирает выделенное.
    func extendPromptSelection(forward: Bool, unit: PromptMouseLine.StepUnit) -> Bool {
        guard let (line, top, cell) = promptLine() else { return false }
        var keys: (line: PromptMouseLine, anchor: Int, head: Int) =
            promptKeys.flatMap { $0.line.sameInput(as: line) ? $0 : nil } ?? (line, line.caret, line.caret)
        let head = line.step(from: keys.head, forward: forward, unit: unit)
        let range = min(keys.anchor, head)..<max(keys.anchor, head)
        let move = line.movement(from: keys.head, to: head)
        keys.head = head
        promptKeys = keys
        promptSelection = nil
        if !move.isEmpty { send(txt: move) }
        if range.isEmpty {
            selectNone()
            return true
        }
        if highlightPrompt(line, range, top: top, cell: cell), let text = getSelection() {
            promptSelection = (line, range, text)
            promptTouched = true
        }
        return true
    }

    /// Любая другая клавиша заканчивает выделение стрелками: следующее начнется от курсора. Выделение мышью SwiftTerm
    /// по этой клавише снимет сам, и возвращать его уже не нужно.
    func endPromptKeys() {
        promptSelection = nil
        guard promptKeys != nil else { return }
        promptKeys = nil
        if selectionActive { selectNone() }
    }

    nonisolated override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.restorePromptSelection() }
        }
    }

    /// Пока агент работает, его вывод двигает поле ввода, и SwiftTerm снимает подсветку: под ней уже другой текст.
    /// Ввод при этом тот же, поэтому подсветка возвращается на него на новом месте. Кадр мог попасть на середину
    /// перерисовки, тогда поля на экране еще нет, и попытка повторяется.
    private func restorePromptSelection(attempt: Int = 0) {
        guard let edit = promptSelection, !selectionActive, promptPress == nil else { return }
        guard window?.firstResponder === self, NSEvent.pressedMouseButtons == 0 else {
            promptSelection = nil
            promptKeys = nil
            return
        }
        if let (line, top, cell) = promptLine(tokens: edit.line.hasTokens) {
            if line.sameInput(as: edit.line), highlightPrompt(line, edit.range, top: top, cell: cell),
               let text = getSelection() {
                promptSelection = (line, edit.range, text)
                return
            }
        } else if attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                // за это время выделить могли другое
                guard let self, let now = self.promptSelection, now.line == edit.line, now.range == edit.range else { return }
                self.restorePromptSelection(attempt: attempt + 1)
            }
            return
        }
        promptSelection = nil
        promptKeys = nil
    }

    /// Подсветка SwiftTerm над частью ввода: его же выделение, протянутое мышью, поэтому ⌘C его копирует.
    private func highlightPrompt(_ line: PromptMouseLine, _ range: Range<Int>, top: Int, cell: CGSize) -> Bool {
        guard cell.width > 0, cell.height > 0, let window, let first = line.position(of: range.lowerBound),
              var last = line.position(of: range.upperBound) else { return false }
        // a full last row: the highlight ends at the start of the row under it
        if last.column >= line.columns { last = (last.row + 1, 0) }
        func event(_ type: NSEvent.EventType, _ at: (row: Int, column: Int)) -> NSEvent? {
            let point = NSPoint(x: (CGFloat(at.column) + 0.5) * cell.width,
                                y: frame.height - (CGFloat(at.row - top) + 0.5) * cell.height)
            return NSEvent.mouseEvent(with: type, location: convert(point, to: nil), modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                      clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
        }
        guard let down = event(.leftMouseDown, first), let drag = event(.leftMouseDragged, last),
              let up = event(.leftMouseUp, last) else { return false }
        promptPress = nil
        lastPromptDrag = nil
        super.mouseDown(with: down)
        super.mouseDragged(with: drag)
        super.mouseUp(with: up)
        return selectionActive
    }

    private func finishPromptGesture(_ event: NSEvent) {
        defer {
            promptPress = nil
            lastPromptDrag = nil
        }
        // SwiftTerm keeps the last drag endpoint when the button is released.
        let end = promptHit(lastPromptDrag ?? event, drag: true)
        if end?.inComposer == true { promptTouched = true }
        guard let press = promptPress, let hit = end, hit.line.sameInput(as: press.line) else { return }
        // вывод агента сдвинул поле, пока кнопка была нажата: подсветка началась не на том тексте или пропала
        if hit.line.top != press.line.top, press.clicks == 1, press.offset != hit.offset {
            let range = min(press.offset, hit.offset)..<max(press.offset, hit.offset)
            if let (line, top, cell) = promptLine(), line.sameInput(as: hit.line),
               highlightPrompt(line, range, top: top, cell: cell), let text = getSelection() {
                promptSelection = (line, range, text)
                promptTouched = true
            }
            return
        }
        if let text = getSelection(), !text.isEmpty {
            if let range = hit.line.selection(from: press.offset, to: hit.offset, word: press.clicks == 2, selected: text) {
                promptSelection = (hit.line, range, text)
            }
        } else if press.clicks == 1, press.inRow, hit.inRow, press.offset == hit.offset {
            // the hand shook a little during the click: SwiftTerm may keep an empty selection
            if selectionActive { selectNone() }
            let keys = hit.line.movement(to: hit.caret)
            if !keys.isEmpty { send(txt: keys) }
        }
    }

    private func handlePromptDelete(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.isEmpty, event.keyCode == 51 || event.keyCode == 117,
              tab?.spec.claudeSession == true || tab?.spec.codexSession == true,
              !hasMarkedText(), selectionActive || promptSelection != nil else { return false }
        // Delete would erase a character before the cursor and leave the highlight in place, for example on a
        // highlight across two rows of a long prompt. A highlight in the output lets Delete through.
        guard promptSelection != nil else { return promptTouched }
        erasePromptSelection()
        return true
    }

    /// ⌘X: выделенное во вводе уходит в буфер обмена и стирается. false, когда во вводе ничего не выделено.
    func cutPromptText() -> Bool {
        guard promptSelection != nil, !hasMarkedText() else { return false }
        erasePromptSelection(cut: true)
        return true
    }

    /// Пункт меню «Вырезать».
    @objc func cut(_ sender: Any?) {
        if !cutPromptText() { NSSound.beep() }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(cut(_:)) ? promptSelection != nil : super.validateUserInterfaceItem(item)
    }

    private func erasePromptSelection(cut: Bool = false) {
        guard let edit = promptSelection else { return }
        let keys = promptKeys
        promptSelection = nil
        promptKeys = nil
        // выделено уже что-то другое, например весь терминал
        if selectionActive, getSelection() != edit.text { return }
        erasePrompt(edit.line, edit.range, head: keys?.head, cut: cut)
    }

    private func erasePrompt(_ line: PromptMouseLine, _ range: Range<Int>, head: Int?, cut: Bool, attempt: Int = 0) {
        let whole = range == 0..<line.length
        guard let current = promptLine(tokens: whole)?.line else {
            // агент посреди перерисовки: поля на экране сейчас нет
            guard attempt < 20, tab?.running == true else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                self?.erasePrompt(line, range, head: head, cut: cut, attempt: attempt + 1)
            }
            return
        }
        // the text changed since the drag: the range is not what was highlighted
        guard current.sameInput(as: line) else { return }
        // на экране вместо вставки только ее метка. Полный текст отдает редактор Claude Code, без него вырезать
        // значило бы потерять вставку
        if cut, current.hasTokens, tab?.spec.claudeSession != true || tab?.canEditInput != true {
            NSSound.beep()
            return
        }
        if selectionActive { selectNone() }
        if cut, !current.hasTokens { putOnPasteboard(current.text(in: range)) }
        if whole {
            clearPromptInput(current, head: head, cut: cut)
            return
        }
        // after Shift+arrows the screen may not show the cursor where the last arrows took it yet
        let move = current.movement(from: head, to: range.lowerBound)
        let erase = String(repeating: "\u{1b}[3~", count: range.count)
        guard !move.isEmpty, let start = current.place(of: range.lowerBound) else {
            press(move + erase)
            return
        }
        // Several blanks at a wrap point show as one, so the count of arrows across rows can fall short. Erase only
        // once the cursor stands where the highlight begins, or text outside the highlight would go. The input itself
        // may move on the screen meanwhile.
        press(move)
        Task { @MainActor [weak self] in
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(25))
                guard let self, self.tab?.running == true else { return }
                if let now = self.promptLine()?.line, let at = now.place(of: now.caret), at == start {
                    self.press(erase)
                    return
                }
            }
        }
    }

    /// Для тестов: клавиши, которые правка ввода отправила агенту.
    var onPress: ((String) -> Void)?

    private func press(_ keys: String) {
        onPress?(keys)
        send(txt: keys)
    }

    /// Куда кладет ⌘X. У тестов свой буфер, чтобы не трогать настоящий.
    var pasteboard = NSPasteboard.general

    private func putOnPasteboard(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Стереть весь ввод. У Claude Code одним заходом в его редактор с пустым текстом: стрелки через переносы строк
    /// Claude Code считает не так, как видно на экране, и курсор не доходил до начала. У Codex, или если заход не
    /// вышел, стрелками в начало и Delete с запасом: лишние упрутся в края ввода. При вырезании редактор отдает
    /// и прежний текст, с раскрытыми вставками и без переносов экрана.
    private func clearPromptInput(_ line: PromptMouseLine, head: Int?, cut: Bool) {
        let keys = { [weak self] in
            let spare = line.length * 2 + 16
            self?.press(line.movement(from: spare, to: 0) + String(repeating: "\u{1b}[3~", count: spare))
        }
        guard let tab, tab.spec.claudeSession, tab.canEditInput, !tab.inputBusy else {
            keys()
            return
        }
        tab.callInputEditor(["mode": "write", "text": "", "force": true]) { [weak self] status in
            if status?["ok"] as? Bool == true {
                if cut { self?.putOnPasteboard(status?["was"] as? String ?? line.text(in: 0..<line.length)) }
            } else if cut, line.hasTokens {
                NSSound.beep()
            } else {
                keys()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        promptPress = nil
        lastPromptDrag = nil
        promptSelection = nil
        promptKeys = nil
        promptTouched = false
        downloadPress = nil
        imagePressTaken = false
        if event.clickCount == 1, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           let url = imageUnderPointer(event) {
            imagePressTaken = true
            showPreview(url)
            return
        }
        if tab?.spec.codexSession == true, event.clickCount == 1,
           event.modifierFlags.contains(.command), event.modifierFlags.intersection([.control, .shift]).isEmpty,
           let snapshot = terminalContentSnapshot(region: .viewport) {
            let index = characterIndex(for: event.locationInWindow)
            let cols = snapshot.dimensions.cols
            if cols > 0, index >= 0, snapshot.rows.indices.contains(index / cols) {
                let row = snapshot.rows[index / cols]
                let label = CodexFiles.clicked(row, at: index % cols) ?? CodexImageDownload.label(in: row, at: index % cols)
                downloadPress = (event.locationInWindow, label, event.modifierFlags.contains(.option))
            }
        }
        if let hit = promptHit(event, drag: true) {
            promptTouched = hit.inComposer
            // a drag may start in the output above, on the rule over the input or under it and take the input too
            if event.clickCount == 1 || hit.inRow && event.clickCount == 2 {
                promptPress = (hit.line, hit.offset, event.clickCount, hit.inRow)
            }
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        downloadPress = nil
        if !imagePressTaken {
            super.mouseDragged(with: event)
            if selectionActive { lastPromptDrag = event }
        }
    }

    override func mouseUp(with event: NSEvent) {
        if imagePressTaken {
            imagePressTaken = false
            return
        }
        if let press = downloadPress,
           !event.modifierFlags.contains(.command) || hypot(event.locationInWindow.x - press.point.x,
                                                            event.locationInWindow.y - press.point.y) > 4 {
            downloadPress = nil
        }
        super.mouseUp(with: event)
        finishPromptGesture(event)
        if let click = downloadPress, let label = click.label, let tab {
            let project = URL(fileURLWithPath: tab.spec.projectPath, isDirectory: true)
            if let file = CodexFiles(project: project).resolve(label), openCodexFile(file, save: click.save, project: project) {
                downloadPress = nil
                return
            }
            if let session = tab.sessionId {
                Task {
                    let url = await Task.detached(priority: .userInitiated) {
                        CodexImageDownload.source(label: label, session: session, project: project)
                    }.value
                    if let url { _ = openCodexFile(url, save: click.save, project: project) }
                }
            }
        }
        downloadPress = nil
    }

    private func openCodexFile(_ file: URL, save: Bool, project: URL) -> Bool {
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        if save {
            saveClickedImage { CodexImageDownload.localImage(file, project: project) }
        } else {
            showPreview(file)
        }
        return true
    }

    private func saveClickedImage(_ source: @escaping @Sendable () -> URL?) {
        Task {
            do {
                let saved = try await Task.detached(priority: .userInitiated) { () throws -> URL? in
                    guard let url = source() else { return nil }
                    let folder = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                             appropriateFor: nil, create: true)
                    return try CodexImageDownload.save(url, in: folder)
                }.value
                if let saved { tab?.downloadedImage = saved }
            } catch {
                NSApp.presentError(error)
            }
        }
    }

    override func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        promptPress = nil
        if let click = downloadPress, let tab {
            downloadPress = nil
            let project = URL(fileURLWithPath: tab.spec.projectPath, isDirectory: true)
            if let link = URL(string: request.link), link.isFileURL || link.scheme == nil, link.host?.isEmpty != false,
               let url = CodexFiles(project: project).resolve(link.path), openCodexFile(url, save: click.save, project: project) { return }
        }
        // ссылку из терминала диалога входа диалог открывает сам, там же, где страницу от BROWSER
        if tab?.spec.signInDialog == true, let url = URL(string: request.link), ProxyBrowser.shared.offer(url) {
            return
        }
        if let spec = tab?.spec, spec.proxied,
           let url = URL(string: request.link), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            // через подписку этой вкладки; подписки больше нет, и ссылка не откроется через другую
            let proxy = Backend.main?.state.proxy
            guard let port = proxy?.port(for: spec.subscription) ?? (proxy == nil ? ProxyBrowser.shared.port : nil) else { return }
            if spec.signIn {
                if BrowserSettings.forAgent {
                    ProxyBrowser.shared.open(url, port: port, via: spec.subscription)
                    return
                }
            } else {
                LinkOpener.open(url, place: BrowserSettings.linkPlace, window: window, port: port, via: spec.subscription)
                return
            }
        }
        super.requestOpenLink(source: source, request: request)
    }
}

/// Значок в Dock: число вкладок, которые ждут ответа, и один отскок, когда их стало больше, а окно не в фокусе.
@MainActor
enum DockAttention {
    static let key = "dock.attention"
    private static var last = 0

    static func update(waiting: Int) {
        defer { last = waiting }
        guard UserDefaults.standard.object(forKey: key) as? Bool ?? true else { return }
        let label = waiting > 0 ? String(waiting) : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
        if waiting > last, !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }
}

extension AppTerminalView: QLPreviewPanelDataSource {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewURL as NSURL?
    }
}

/// Строка, которую набирают во вкладке, по нажатым клавишам. Стрелки, Tab и прочие управляющие клавиши
/// делают ее неизвестной до Enter: где курсор и что дописал агент, уже не понять. Ctrl+U и Ctrl+C очищают поле.
struct TypedLine {
    private var bytes: [UInt8] = []
    private var unknown = false

    /// Законченные Enter строки.
    mutating func feed(_ data: ArraySlice<UInt8>) -> [String] {
        var done: [String] = []
        for b in data {
            switch b {
            case 0x0d, 0x0a:
                if !unknown, let text = String(bytes: bytes, encoding: .utf8) { done.append(text) }
                bytes = []
                unknown = false
            case 0x7f, 0x08:
                // знак UTF-8 целиком: продолжения и первый байт
                while let last = bytes.popLast(), last & 0xC0 == 0x80 {}
            case 0x03, 0x15:
                bytes = []
                unknown = false
            case 0..<0x20:
                unknown = true
            default:
                bytes.append(b)
            }
        }
        return done
    }

    /// Команда выхода агента (/exit, /quit, у Ori Code еще /q) или shell во вкладке терминала (exit, logout).
    static func asksToExit(_ line: String, terminal: Bool) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces).lowercased()
        return terminal ? ["exit", "logout"].contains(t) : ["/exit", "/quit", "/q"].contains(t)
    }

    /// То же по строке экрана до курсора, вместе с приглашением ("❯ /exit", "~/app % exit"): важно последнее слово.
    /// Лишнее срабатывание ("echo exit") ничего не закроет, вкладка ждет еще и завершения процесса. Команду агента
    /// можно не дописать: Enter выберет ее из списка.
    static func asksToExit(prompt: String, terminal: Bool) -> Bool {
        guard let word = prompt.split(whereSeparator: { $0 == " " || $0 == "\u{a0}" }).last.map(String.init) else { return false }
        if asksToExit(word, terminal: terminal) { return true }
        return !terminal && word.count > 2 && ["/exit", "/quit"].contains { $0.hasPrefix(word.lowercased()) }
    }
}
