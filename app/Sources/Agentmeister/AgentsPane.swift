import AppKit
import SwiftUI

/// Проверки новых версий для раздела Агенты: по одной за раз, выбранный агент первым. Ответ живет 10 минут
/// (UpdateCheck.cache, общий с листом при запуске), ошибку не повторяем минуту: без сети каждый вход в раздел
/// иначе запускал бы три проверки через proxy.
@MainActor
final class AgentChecks: ObservableObject {
    static let shared = AgentChecks()

    @Published private(set) var results: [LaunchSpec.Agent: UpdateCheck] = [:]
    @Published private(set) var checking: Set<LaunchSpec.Agent> = []
    private var failedAt: [LaunchSpec.Agent: Date] = [:]
    private var queue: [(agent: LaunchSpec.Agent, route: BrowserRoute)] = []
    private var busy = false

    func result(_ agent: LaunchSpec.Agent) -> UpdateCheck? { results[agent] ?? UpdateCheck.cache[agent.rawValue]?.result }

    func request(_ agents: [LaunchSpec.Agent], route: BrowserRoute, force: Bool = false) {
        for agent in agents {
            if !force {
                if let cached = UpdateCheck.cache[agent.rawValue], Date().timeIntervalSince(cached.at) < 600 {
                    if results[agent] == nil { results[agent] = cached.result }
                    continue
                }
                if let failed = failedAt[agent], Date().timeIntervalSince(failed) < 60 { continue }
            }
            guard !checking.contains(agent), !queue.contains(where: { $0.agent == agent }) else { continue }
            queue.append((agent, route))
        }
        pump()
    }

    private func pump() {
        guard !busy, !queue.isEmpty else { return }
        let (agent, route) = queue.removeFirst()
        busy = true
        checking.insert(agent)
        let command = TerminalTab.checkCommand(route: route, agent: agent)
        let demo = Demo.active
        Task.detached {
            // демо в сеть не ходит: агенты в нем последней версии, а не "не удалось проверить"
            let out = demo ? #"{"update": false}"# : TerminalTab.shell(command).1
            let line = out.split(separator: "\n").last { $0.hasPrefix("{") }.map(String.init) ?? ""
            let result = (try? JSONDecoder().decode(UpdateCheck.self, from: Data(line.utf8)))
                ?? UpdateCheck(current: nil, latest: nil, update: false, error: out.isEmpty ? "no answer" : String(out.suffix(300)))
            await MainActor.run {
                self.busy = false
                self.checking.remove(agent)
                self.results[agent] = result
                if result.error == nil {
                    UpdateCheck.cache[agent.rawValue] = (Date(), result)
                    self.failedAt[agent] = nil
                } else {
                    self.failedAt[agent] = Date()
                }
                self.pump()
            }
        }
    }
}

/// Агент по умолчанию и флаги запуска для новых сессий.
enum AgentPrefs {
    static let defaultKey = "agent.default"
    static func flagsKey(_ agent: LaunchSpec.Agent) -> String { "agent.flags." + agent.rawValue }

    static var defaultAgent: String { UserDefaults.standard.string(forKey: defaultKey) ?? "claude" }

    static var preferredAgent: LaunchSpec.Agent { LaunchSpec.Agent(rawValue: defaultAgent) ?? .claude }

    static func flags(_ agent: LaunchSpec.Agent) -> [String] {
        shellWords(UserDefaults.standard.string(forKey: flagsKey(agent)) ?? "")
    }
}

/// Раздел Агенты по макету Agents settings redesign: наверху общее для всех агентов, ниже слева список агентов
/// с версией и состоянием, справа панель выбранного. Как в разделе Режимы, выбор помнится в agents.selected.
/// Настройки, которые работают только с Claude Code (Heads up, Remote Control, /restart, /ask), живут в его панели.
struct AgentsPane: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    let data: SettingsData?
    let reload: () async -> Void
    @AppStorage(AgentPrefs.defaultKey) private var defaultAgent = "claude"
    @AppStorage("agents.selected") private var selected = "claude"
    @ObservedObject private var checks = AgentChecks.shared
    @ObservedObject private var runner = AgentUpdateRunner.shared

    var l: L { L(settings.state.lang) }

    /// В демо панель берется из сцены, а не из настроек пользователя.
    private var current: LaunchSpec.Agent {
        if Demo.active { return ["settings-agents-codex": .codex, "settings-agents-agy": .agy][Demo.scene] ?? .claude }
        return LaunchSpec.Agent(rawValue: selected) ?? .claude
    }

    private func info(_ agent: LaunchSpec.Agent) -> SettingsData.Agent? {
        switch agent {
        case .claude: return data?.claude
        case .codex: return data?.codex
        case .agy: return data?.agy
        case .ori: return data?.ori
        }
    }

    var body: some View {
        PaneTitle(l.t("Агенты", "Agents"))
        GlassSection(spacing: 0) {
            SettingsRow(l.t("Агент для новых сессий", "Agent for new sessions")) {
                // неустановленный агент в выборе не нужен, кроме уже выбранного: его выбор виден, пока его не сменят
                SegmentedCapsule(selection: $defaultAgent,
                                 options: [("claude", "Claude Code", nil), ("codex", "Codex", nil), ("agy", "Antigravity", nil),
                                           ("ori", "Ori Code", nil)]
                                    .filter { id, _, _ in
                                        id == defaultAgent || LaunchSpec.Agent(rawValue: id).map { info($0)?.installed != false } != false
                                    } + [("ask", l.t("Спрашивать", "Ask each time"), nil)],
                                 compact: true)
            }
            if let d = settings.state.sessionDefaults {
                Divider().padding(.vertical, 10)
                SettingsRow(l.t("Сессии, которые открывает agentmeister", "Sessions agentmeister opens"),
                            l.t("open_claude, open_codex, /parallel и меню в терминале. caffeinate не дает Mac уснуть, пока идет сессия.",
                                "open_claude, open_codex, /parallel and the terminal menu. caffeinate keeps the Mac awake while the session runs.")) {
                    SegmentedCapsule(selection: Binding(get: { d.mode }, set: { value in Task { _ = await backend.perform(["defaults", "mode", value]) } }),
                                     options: [("caffeinate", "caffeinate", nil), ("normal", l.t("Обычный", "Normal"), nil)], compact: true)
                }
            }
        }
        if data != nil {
            let agent = current
            HStack(alignment: .top, spacing: 14) {
                list(agent).frame(width: 236)
                AgentDetail(agent: agent, info: info(agent), l: l, reload: reload)
                    .id(agent)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
            .onAppear { requestChecks(first: agent) }
            .onChange(of: selected) { requestChecks(first: current) }
        } else {
            ProgressView()
        }
    }

    /// Выбранный агент первым, остальные установленные за ним, по одному.
    private func requestChecks(first: LaunchSpec.Agent) {
        let order = [first] + LaunchSpec.Agent.allCases.filter { $0 != first }
        checks.request(order.filter { info($0)?.installed == true }, route: BrowserRoute.updates(settings.state.proxy))
    }

    // MARK: Список

    private func list(_ current: LaunchSpec.Agent) -> some View {
        VStack(spacing: 2) {
            ForEach(LaunchSpec.Agent.allCases, id: \.self) { agent in
                let picked = agent == current
                Button { selected = agent.rawValue } label: {
                    HStack(spacing: 10) {
                        AgentBadge(agent: agent, size: 28)
                        VStack(alignment: .leading, spacing: 1) {
                            HStack(spacing: 6) {
                                Text(agent.name).font(.system(size: 13, weight: .semibold))
                                    .foregroundStyle(picked ? Color.white : Ink.text)
                                    .lineLimit(1)
                                // слово сюда не помещается, оно стоит в шапке справа
                                if agent.experimental {
                                    Image(systemName: "flask").font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(picked ? Color.white.opacity(0.85) : Ink.amber)
                                        .help(ExperimentalMark.note(agent, l))
                                }
                            }
                            Text(subtitle(agent))
                                .font(.system(size: 11))
                                .foregroundStyle(picked ? Color.white.opacity(0.85) : Ink.muted)
                                .lineLimit(1)
                        }
                        Spacer(minLength: 4)
                        if !picked, let dot = dot(agent) {
                            Circle().fill(dot).frame(width: 7, height: 7)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(picked ? Color.accentColor : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.hover(10))
                .accessibilityLabel(agent.name + (agent.experimental ? ", experimental, " : ", ") + subtitle(agent))
                .accessibilityAddTraits(picked ? .isSelected : [])
            }
        }
        .padding(6)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l.t("Агенты", "Agents"))
    }

    /// Версия и короткое состояние под именем агента в списке.
    private func subtitle(_ agent: LaunchSpec.Agent) -> String {
        guard let info = info(agent), info.installed else { return l.t("не установлен", "not installed") }
        let version = info.version ?? "?"
        switch runner.state(agent) {
        case .running:
            if let fraction = runner.progress[agent]?.fraction, runner.progress[agent]?.phase == .downloading {
                return version + l.t(" · скачивается \(Int(fraction * 100))%", " · downloading \(Int(fraction * 100))%")
            }
            return version + l.t(" · обновляется", " · updating")
        case .queued:
            return version + l.t(" · в очереди", " · queued")
        default:
            break
        }
        if checks.checking.contains(agent) && checks.result(agent) == nil { return version + l.t(" · проверяю", " · checking") }
        if let check = checks.result(agent), check.update, let latest = check.latest { return version + l.t(" · вышла \(latest)", " · \(latest) out") }
        if info.signedIn != true { return version + l.t(" · вход не выполнен", " · not signed in") }
        if let check = checks.result(agent), check.error == nil { return version + l.t(" · последняя", " · up to date") }
        return version
    }

    private func dot(_ agent: LaunchSpec.Agent) -> Color? {
        guard let info = info(agent), info.installed else { return Ink.dotOff }
        if runner.state(agent)?.active == true || checks.result(agent)?.update == true { return Ink.link }
        if info.signedIn != true { return Ink.amberDot }
        if let check = checks.result(agent), check.error == nil { return Ink.tealDot }
        return nil
    }
}

/// "Убрать" у агента: agentmeister уходит из его настроек. Нужно до удаления приложения, иначе хуки агента при каждом
/// событии зовут команду, которой уже нет, а снять их нечем.
enum AgentRemoval {
    static func args(_ agent: LaunchSpec.Agent) -> [String] {
        agent == .claude ? ["setup", "--remove"] : ["--harness", agent.rawValue, "setup", "--remove"]
    }

    static func question(_ agent: LaunchSpec.Agent, _ l: L) -> Question {
        let what: String
        switch agent {
        case .claude: what = l.t("Уйдут хуки, слэш-команды, MCP-сервер, строка состояния и строка в ~/.zshrc.",
                                 "This removes the hooks, slash commands, MCP server, status line and the line in ~/.zshrc.")
        case .codex: what = l.t("Уйдут хуки, навык и MCP-сервер.", "This removes the hooks, the skill and the MCP server.")
        case .agy: what = l.t("Уйдут хуки, MCP-сервер и строка состояния.", "This removes the hooks, MCP server and status line.")
        case .ori: what = l.t("Уйдет MCP-сервер.", "This removes the MCP server.")
        }
        return Question(title: l.t("Убрать agentmeister из \(agent.name)?", "Remove agentmeister from \(agent.name)?"),
                        text: what + l.t(" Сам \(agent.name), вход, переписки и твои настройки останутся. Вернуть все можно кнопкой \"Настроить\".",
                                         " \(agent.name) itself, its sign-in, transcripts and your own settings stay. \"Set up\" brings everything back."),
                        button: l.t("Убрать", "Remove"), destructive: true)
    }
}

/// Панель выбранного агента: шапка с версией и обновлением, строки аккаунта, установки, модели, флагов и хуков.
/// У Claude Code еще заметки Heads up и настройки сессий, которые открывает agentmeister.
struct AgentDetail: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @EnvironmentObject var workspace: Workspace
    let agent: LaunchSpec.Agent
    let info: SettingsData.Agent?
    let l: L
    let reload: () async -> Void
    @ObservedObject private var runner = AgentUpdateRunner.shared
    @ObservedObject private var checks = AgentChecks.shared
    @ObservedObject private var notes = HeadsUpStore.shared
    @State private var flags = ""
    @State private var signingIn: LaunchSpec.Agent?
    @State private var choosingSteps = false
    @Environment(\.commandHost) private var host
    /// Модель Ori Code по умолчанию: ее берут новые вкладки Ori без своей, лист New session ставит ее первой.
    @AppStorage(OriModels.defaultKey) private var oriModel = ""
    /// Расход ключа OpenRouter с сервера Ori (agentmeister --harness ori usage). Nil, пока не загружен.
    @State private var oriUsage: OriUsage?

    private var proxied: Bool { settings.state.proxy?.configured == true }
    private var check: UpdateCheck? { checks.result(agent) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            header
            if agent.experimental { Note(text: ExperimentalMark.note(agent, l)) }
            if runner.state(agent) == .running {
                AgentUpdateBar(progress: runner.progress[agent]).padding(.top, -6)
            }
            if let info, info.installed {
                rows(info)
                if agent == .claude {
                    if !notes.entries.isEmpty {
                        group(l.t("Заметки Claude Code", "Claude Code notes")) { HeadsUpCardChips(l: l) }
                    }
                    if let d = settings.state.sessionDefaults { sessions(d) }
                }
            } else {
                let route = BrowserRoute.updates(settings.state.proxy)
                Text(l.t("\(agent.name) не найден в PATH. ", "\(agent.name) isn't in PATH. ") + (route != .direct
                    ? l.t("Установка пойдет через proxy, маршрутом обновлений.", "It installs through the proxy, on the update route.")
                    : proxied ? l.t("Установка пойдет напрямую, как и обновления.", "It installs directly, like updates.")
                    : l.t("Proxy не настроен, установка пойдет напрямую.", "The proxy isn't set up, so it installs directly.")))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
                UtilityButton(title: l.t("Установить", "Install"), args: TerminalTab.installArguments(agent, route: route),
                              sheetTitle: l.t("Установить ", "Install ") + agent.name,
                              onFinish: { await reload() })
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .onAppear {
            flags = UserDefaults.standard.string(forKey: AgentPrefs.flagsKey(agent)) ?? ""
            HeadsUpStore.shared.start()
            // демо-сцена settings-setup-steps сразу открывает лист шагов setup
            if Demo.active && Demo.scene == "settings-setup-steps" && agent == .claude { choosingSteps = true }
        }
        // обновление закончилось: версия и проверка заново
        .onChange(of: runner.state(agent)) { _, now in
            if let now, !now.active {
                checks.request([agent], route: BrowserRoute.updates(settings.state.proxy), force: true)
                Task { await reload() }
            }
        }
        // итог обновления прочитали: в следующий раз карточка снова показывает версию
        .onDisappear { runner.forget(agent) }
        .sheet(item: $signingIn, onDismiss: { Task { await reload() } }) { agent in
            AuthDialog(agent: agent)
        }
        .sheet(isPresented: $choosingSteps, onDismiss: { Task { await reload() } }) {
            SetupStepsSheet()
        }
    }

    // MARK: Шапка

    private var header: some View {
        HStack(spacing: 12) {
            AgentBadge(agent: agent, size: 40)
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    Text(agent.name).font(.system(size: 17, weight: .semibold))
                    if let version = info?.version {
                        Text(version).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted)
                    }
                    ExperimentalMark(agent: agent, l: l)
                }
                .lineLimit(1)
                status.font(.system(size: 12)).lineLimit(1).truncationMode(.tail)
            }
            Spacer(minLength: 8)
            button
        }
    }

    @ViewBuilder
    private var status: some View {
        if info?.installed != true {
            Text(l.t("Не найден", "Not found")).foregroundStyle(Ink.amber)
        } else if runner.state(agent) == .running {
            Text(runner.progress[agent].map { AgentUpdateRunner.describe($0, l: l) } ?? l.t("Обновляется…", "Updating…"))
                .foregroundStyle(Ink.text2)
        } else if runner.state(agent) == .queued {
            Text(runner.running.map { l.t("Ждет, пока обновится \($0.name)", "Waits for \($0.name) to finish") }
                 ?? l.t("В очереди", "Queued")).foregroundStyle(Ink.muted)
        } else if let state = runner.state(agent), let text = AgentUpdateRunner.outcome(state, l: l) {
            let ok = { if case .done = state { return true }; return false }()
            Text(text).foregroundStyle(ok ? Ink.teal : Ink.amber).help(text)
        } else if checks.checking.contains(agent) && check == nil {
            Text(l.t("Проверяю обновления…", "Checking for updates…")).foregroundStyle(Ink.muted)
        } else if let check, check.update, let latest = check.latest {
            Text(l.t("Вышла \(latest)", "\(latest) available")).foregroundStyle(Ink.amber)
        } else if let check, check.error == nil {
            Text(l.t("Последняя версия", "Up to date")).foregroundStyle(Ink.teal)
        } else if let check, let error = check.error {
            Text(l.t("Не удалось проверить", "Couldn't check")).foregroundStyle(Ink.muted).help(error)
        }
    }

    @ViewBuilder
    private var button: some View {
        if info?.installed == true {
            switch runner.state(agent) {
            case .running:
                // когда Homebrew уже ставит новую версию, обрыв может сломать агента: кнопки нет
                if runner.canStop(agent) {
                    PillButton(title: l.t("Остановить", "Stop"), small: true) { runner.cancel(agent) }
                        .help(l.t("Остановить скачивание. Скачанное Homebrew докачает в следующий раз", "Stop the download. Homebrew resumes it next time"))
                }
            case .queued:
                PillButton(title: l.t("Убрать", "Remove"), small: true) { runner.cancel(agent) }
                    .help(l.t("Убрать из очереди обновлений", "Remove from the update queue"))
            case .done:
                EmptyView()
            default:
                if check?.update == true {
                    PillButton(title: l.t("Обновить", "Update"), prominent: true, small: true) { runner.enqueue(agent, route: BrowserRoute.updates(settings.state.proxy)) }
                        .help(info?.installedVia == "homebrew"
                              ? l.t("brew upgrade, агент стоит из Homebrew", "brew upgrade, the agent is from Homebrew")
                              : "\(agent.rawValue) update")
                } else if !checks.checking.contains(agent) {
                    PillButton(title: l.t("Проверить", "Check"), small: true) { checks.request([agent], route: BrowserRoute.updates(settings.state.proxy), force: true) }
                        .help(l.t("Проверить новую версию сейчас", "Check for a new version now"))
                }
            }
        }
    }

    // MARK: Строки

    /// Почта аккаунта. Без нее то, как выполнен вход: аккаунт Google у agy, ключ API или аккаунт ChatGPT.
    private func account(_ info: SettingsData.Agent) -> String {
        if let email = info.email, !email.isEmpty { return email }
        switch info.plan {
        case "Google": return l.t("аккаунт Google", "Google account")
        case "OpenRouter": return l.t("аккаунт OpenRouter", "OpenRouter account")
        case "API key": return l.t("ключ API", "API key")
        default: return agent == .codex ? l.t("аккаунт ChatGPT", "ChatGPT account") : ""
        }
    }

    /// Тариф: Max 5x, Pro, Plus. У agy и при старом входе Codex без id_token его нет, тогда nil.
    private func plan(_ info: SettingsData.Agent) -> String? {
        guard info.signedIn == true, let plan = info.plan, !["Google", "ChatGPT", "API key", "OpenRouter"].contains(plan) else { return nil }
        return plan
    }

    private func rows(_ info: SettingsData.Agent) -> some View {
        VStack(spacing: 0) {
            row(l.t("Аккаунт", "Account")) {
                value(info.signedIn != true ? l.t("вход не выполнен", "not signed in") : account(info),
                      color: info.signedIn != true ? Ink.amber : Ink.text)
                PillButton(title: info.signedIn == true ? l.t("Сменить", "Switch") : l.t("Войти", "Sign in"), small: true) {
                    if agent == .agy { signInAgy() } else if agent == .ori { signInOri() } else { signingIn = agent }
                }
                .help(agent == .agy ? l.t("Откроет agy во вкладке: вход в нем самом, сменить аккаунт можно через /logout и /login",
                                          "Opens agy in a tab: sign in there, switch accounts with /logout and /login")
                      : agent == .ori ? l.t("Откроет ori login во вкладке терминала: вход через браузер в аккаунт OpenRouter",
                                            "Opens ori login in a terminal tab: sign in to OpenRouter in the browser") : "")
            }
            Divider()
            row(l.t("Установлен", "Installed with")) {
                Text(via(info)).font(.system(size: 12.5)).foregroundStyle(Ink.text).fixedSize()
                Text(tilde(info.path ?? ""))
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.text2)
                    .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                Spacer(minLength: 0)
            }
            if agent == .claude, let channel = info.channel {
                Divider()
                row(l.t("Канал", "Channel")) {
                    // пояснение под переключателем: в одну строку с ним оно не влезало и обрывалось
                    VStack(alignment: .leading, spacing: 5) {
                        SegmentedCapsule(selection: Binding(get: { channel }, set: { switchChannel(to: $0, from: channel, info: info) }),
                                         options: [("stable", "Stable", nil), ("latest", "Latest", nil)], compact: true)
                            .fixedSize()
                            .disabled(runner.state(.claude)?.active == true)
                        Text(channel == "stable" ? l.t("на неделю позже, проверенные", "a week later, vetted")
                                                 : l.t("сразу после выхода", "as soon as they ship"))
                            .font(.system(size: 12)).foregroundStyle(Ink.muted)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.vertical, 8)
                    Spacer(minLength: 0)
                }
                .help(l.t("Stable выходит примерно на неделю позже и пропускает выпуски, в которых нашли серьезные ошибки. Latest получает новые версии сразу. ",
                          "Stable ships about a week later and skips releases with serious bugs. Latest gets new versions right away. ")
                      + (info.installedVia == "homebrew"
                         ? l.t("У Homebrew канал задает пакет: claude-code это Stable, claude-code@latest это Latest.",
                               "With Homebrew the package is the channel: claude-code is Stable, claude-code@latest is Latest.")
                         : l.t("Хранится в autoUpdatesChannel в ~/.claude/settings.json.", "Kept in autoUpdatesChannel in ~/.claude/settings.json.")))
            }
            if settings.state.proxy?.configured == true {
                Divider()
                row(l.t("Обновления", "Updates")) {
                    UpdateRouteMenu(proxy: settings.state.proxy, l: l)
                    Text(l.t("маршрут общий для всех агентов", "one route for all agents"))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    Spacer(minLength: 0)
                }
            }
            Divider()
            row(l.t("Тариф", "Plan")) {
                if let plan = plan(info) {
                    value(plan)
                } else {
                    value(info.signedIn == true && info.plan != "API key" ? l.t("неизвестен", "unknown") : "—", color: Ink.text2)
                        .help(agent == .agy && info.signedIn == true
                              ? l.t("agy не хранит тариф у себя, он есть только на сервере Google", "agy doesn't keep the plan locally, only Google's server has it") : "")
                }
            }
            Divider()
            row(l.t("Флаги запуска", "Launch flags")) {
                TextField(agent == .claude ? "--model opus" : agent == .agy ? "--mode accept-edits"
                          : agent == .ori ? "--model openrouter/auto" : "--model gpt-5", text: $flags)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12, design: .monospaced))
                    .onSubmit { UserDefaults.standard.set(flags, forKey: AgentPrefs.flagsKey(agent)) }
                    .onChange(of: flags) { UserDefaults.standard.set(flags, forKey: AgentPrefs.flagsKey(agent)) }
                    .accessibilityLabel(l.t("Флаги запуска по умолчанию", "Default launch flags"))
            }
            if agent == .ori {
                Divider()
                row(l.t("Модель", "Model")) {
                    if let flag = OriModels.flagModel(AgentPrefs.flags(.ori)) {
                        value(flag + l.t(" · из флагов запуска", " · from launch flags"), color: Ink.text2)
                    } else {
                        OriModelField(model: $oriModel, l: l, proxied: proxied)
                    }
                    Spacer(minLength: 0)
                }
                .help(l.t("Модель новых вкладок Ori Code. Без нее приложение не откроет вкладку на openrouter/auto, а спросит модель.",
                          "The model of new Ori Code tabs. Without one the app asks for a model instead of opening a tab on openrouter/auto."))
                Divider()
                row(l.t("Расход", "Spend")) {
                    if let u = oriUsage, u.available {
                        value(u.summary(l))
                    } else {
                        value(oriUsage == nil ? "…" : l.t("появится с первой вкладкой Ori Code", "shows up with the first Ori Code tab"),
                              color: Ink.text2)
                    }
                }
                .help(l.t("Сколько потрачено кредитов OpenRouter по ключу Ori. Отдает сам сервер Ori, ключ приложению не нужен.",
                          "OpenRouter credits spent on Ori's key. Ori's own server reports it, the app doesn't need the key."))
                .task { oriUsage = await OriUsage.load() }
            }
            Divider()
            row(l.t("Хуки и MCP", "Hooks and MCP")) {
                value("agentmeister setup", color: Ink.text2)
                if agent == .claude {
                    PillButton(title: l.t("Настроить", "Set up"), small: true) { choosingSteps = true }
                        .help("agentmeister setup --steps …")
                } else {
                    UtilityButton(title: l.t("Настроить", "Set up"), args: ["--harness", agent.rawValue, "setup"],
                                  small: true, mode: .inline, busyTitle: l.t("Ставлю хуки", "Installing hooks"),
                                  onFinish: { await reload() })
                }
                PillButton(title: l.t("Убрать", "Remove"), small: true) {
                    guard AgentRemoval.question(agent, l).ask() else { return }
                    CommandRuns.shared.start(AgentRemoval.args(agent), title: l.t("Убрать из \(agent.name)", "Remove from \(agent.name)"),
                                             icon: "minus.circle", host: host, sheet: true) { await reload() }
                }
                .help("agentmeister " + AgentRemoval.args(agent).joined(separator: " "))
            }
            .settingsAnchor(l.t("Хуки и MCP", "Hooks and MCP"))
        }
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Ink.card))
    }

    /// Смена канала Claude Code после вопроса: у Homebrew это замена пакета, у установщика и npm настройка и
    /// claude update. Идет в общей очереди обновлений, ход виден в шапке карточки.
    private func switchChannel(to value: String, from current: String, info: SettingsData.Agent) {
        guard value != current, runner.state(.claude)?.active != true else { return }
        let name = value == "latest" ? "Latest" : "Stable"
        let title = l.t("Перевести Claude Code на канал \(name)?", "Switch Claude Code to the \(name) channel?")
        let text: String
        if info.installedVia == "homebrew" {
            let from = value == "latest" ? "claude-code" : "claude-code@latest"
            let to = value == "latest" ? "claude-code@latest" : "claude-code"
            text = l.t(
                "Homebrew заменит пакет \(from) на \(to): сначала скачает новый, потом снимет старый и поставит новый. Настройки, вход, MCP и история останутся. Открытые вкладки работают на прежней версии до перезапуска (⌘R).",
                "Homebrew replaces the \(from) package with \(to): it downloads the new one first, then removes the old one and installs the new one. Settings, sign-in, MCP servers and history stay. Open tabs keep the old version until they restart (⌘R).")
        } else {
            text = l.t(
                "В ~/.claude/settings.json запишется autoUpdatesChannel: \(value), и Claude Code обновится по новому каналу. Если Stable старше установленной версии, она сменится со следующим выпуском Stable.",
                "~/.claude/settings.json gets autoUpdatesChannel: \(value), and Claude Code updates on the new channel. If Stable is older than the installed version, it changes with the next Stable release.")
        }
        guard Question(title: title, text: text, button: l.t("Сменить", "Switch")).ask() else { return }
        runner.enqueue(.claude, route: BrowserRoute.updates(settings.state.proxy), channel: value)
    }

    private func via(_ info: SettingsData.Agent) -> String {
        switch info.installedVia {
        case "homebrew": return "Homebrew ·"
        case "installer":
            return (agent == .agy ? l.t("установщик Google", "Google installer")
                    : agent == .ori ? l.t("установщик OpenRouter", "OpenRouter installer")
                    : l.t("установщик Anthropic", "Anthropic installer")) + " ·"
        case "npm": return "npm ·"
        default: return l.t("свой путь ·", "custom path ·")
        }
    }

    private func row<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 12)).foregroundStyle(Ink.faint).frame(width: 110, alignment: .leading)
            content()
        }
        .padding(.horizontal, 12)
        .frame(minHeight: 38)
    }

    private func value(_ text: String, color: Color = Ink.text) -> some View {
        Text(text).font(.system(size: 12.5)).foregroundStyle(color)
            .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func group<Content: View>(_ title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11)).foregroundStyle(Ink.faint)
            content()
        }
    }

    /// Умолчания для сессий, которые agentmeister открывает сам: open_claude, /parallel, меню в терминале.
    /// Все три работают только с Claude Code. Remote Control отсюда берут и новые вкладки приложения.
    private func sessions(_ d: AppState.SessionDefaults) -> some View {
        let set: (String, String) -> Void = { key, value in Task { _ = await backend.perform(["defaults", key, value]) } }
        return group(l.t("Сессии, которые открывает agentmeister", "Sessions agentmeister opens")) {
            VStack(spacing: 0) {
                sessionRow("Remote Control", l.t("Сессию можно вести с телефона и на claude.ai. Касается и новых вкладок приложения",
                                                  "The session can be driven from a phone and on claude.ai. Applies to new app tabs too")) {
                    HeaderSwitch(label: "Remote Control", on: d.remoteControl) { set("remote-control", $0 ? "on" : "off") }
                }
                Divider()
                sessionRow(l.t("/restart сначала обновляет Claude Code", "/restart updates Claude Code first"),
                           l.t("Перед перезапуском выполняется claude update", "claude update runs before the restart")) {
                    HeaderSwitch(label: l.t("/restart обновляет Claude Code", "/restart updates Claude Code"), on: d.restartUpdate) {
                        set("restart-update", $0 ? "on" : "off")
                    }
                }
                Divider()
                sessionRow(l.t("Модель для /ask", "Model for /ask"),
                           l.t("Отдельный Claude, который отвечает про другой проект", "The separate Claude that answers about another project")) {
                    SegmentedCapsule(selection: Binding(get: { d.askModel }, set: { set("ask-model", $0) }),
                                     options: [("sonnet", "Sonnet", nil), ("opus", "Opus", nil), ("haiku", "Haiku", nil)], compact: true)
                        .fixedSize()
                }
            }
            .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Ink.card))
        }
    }

    /// Строка группы сессий: заголовок и пояснение слева во всю оставшуюся ширину, переключатель справа по центру.
    /// Отступы те же, что у строк аккаунта и установки выше: 12 по бокам, 10 сверху и снизу.
    private func sessionRow<Control: View>(_ title: String, _ detail: String, @ViewBuilder control: () -> Control) -> some View {
        HStack(alignment: .center, spacing: 16) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 12.5)).foregroundStyle(Ink.text)
                Text(detail).font(.system(size: 11)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }

    /// Вход в Ori: ori login во вкладке терминала напрямую. Вход ждет ответа браузера на 127.0.0.1, а строгая
    /// песочница proxy слушать порт не дает.
    private func signInOri() {
        let home = NSHomeDirectory()
        workspace.open(LaunchSpec.terminal(name: (home as NSString).lastPathComponent, path: home, direct: true,
                                           command: "ORI_TELEMETRY=0 ori login"))
        Workspace.bringMainWindowForward()
    }

    /// Вход в agy есть только в его собственном окне: вкладка agy в домашней папке маршрутом по умолчанию.
    /// Проверку входа настройки покажут после возврата, по записи agy в связке ключей.
    private func signInAgy() {
        let state = backend.state
        let home = NSHomeDirectory()
        workspace.open(LaunchSpec(projectName: (home as NSString).lastPathComponent, projectPath: home, agent: .agy,
                                  direct: state.routeDirect(.agy), subscription: state.defaultSubscription(.agy)))
        Workspace.bringMainWindowForward()
    }
}
