import AppKit
import SwiftTerm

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
    /// Включено только до этого времени: до сброса лимита (TerminalTab.keepAwake).
    var awakeUntil: Date?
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
    /// Задача бэклога, с которой начата вкладка: пока вкладка жива, задача в работе (Backlog.swift).
    var todo: TodoLink?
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

    /// Перезапуск вкладки выполнит команду еще раз: служебная вкладка или терминал, который открыли с командой. У пустого
    /// терминала в utility только сама оболочка (LaunchSpec.terminal).
    var runsCommand: Bool { utility.map { !terminal || $0.dropLast().last == "-c" } ?? false }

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

    /// Еще одна такая же вкладка. Задача бэклога остается у первой: новая начинает другое.
    var repeated: LaunchSpec {
        var copy = self
        copy.startOver()
        copy.todo = nil
        return copy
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

    /// Маршрут для вкладки в ленте: только код страны выхода ("KZ") или "direct". Страна неизвестна: имя подписки, а
    /// без него "proxy".
    func routeCode(_ l: L, proxy: AppState.Proxy?) -> String {
        guard proxied else { return "direct" }
        let subs = proxy?.subscriptions ?? []
        let name = subscription ?? proxy?.current ?? (subs.count == 1 ? subs[0].name : nil)
        let sub = subs.first { $0.name == name }
        let known = (subscription == nil ? [proxy?.exit, sub?.exit, sub?.country] : [sub?.exit, sub?.country]).compactMap { $0 }
        let code = known.first { !$0.isEmpty } ?? name ?? l.proxy
        return proxy?.isBlocked(subscription) == true ? code + " " + l.t("закрыто", "closed") : code
    }
}
