import ApplicationServices
import ServiceManagement
import SwiftUI

extension SettingsData.Agent {
    var signedInValue: Bool { signedIn ?? false }
}

/// Мастер первого запуска по макету Onboarding.dc.html: язык и вид, агенты, proxy, вход, режимы, разрешения.
/// Сам почти ничего не делает: показывает состояние из app-state settings и запускает те же команды, что в CLI,
/// в своем терминале под шагом. Вход в агентов идет через agentmeister proxy run, так что токены агенты получают
/// через proxy, а страница входа открывается во встроенном браузере через тот же mihomo.
struct OnboardingView: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.dismiss) private var dismiss
    @AppStorage("onboardingDone") private var done = false
    @AppStorage(Appearance.key) private var appearance = Appearance.system.rawValue
    @State private var step = 0
    @State private var data: SettingsData?
    @State private var doctor: DoctorData?
    /// Почему состояние не прочиталось в последний раз. То, что прочитали раньше, остается на экране.
    @State private var problem: SetupProblem?
    @State private var subscription = ""
    /// Адрес своего прокси для proxy setup --upstream -: уходит через stdin, на экране скрыт.
    @State private var upstream = ""
    /// Открыт лист смены подписки; true, если сразу на "Свой прокси".
    @State private var changingProxy: Bool?
    @State private var country = ""
    /// Источник серверов в шаге proxy: ссылка на подписку или свой прокси (proxy setup --upstream)
    @State private var ownProxy = false
    @State private var screenAllowed = !Demo.active && CGPreflightScreenCaptureAccess()
    @State private var loginItem = !Demo.active && SMAppService.mainApp.status == .enabled
    /// Почему Agentmeister не добавился в объекты входа.
    @State private var loginProblem: String?
    /// Агент, в которого сейчас входят через диалог входа.
    @State private var signingIn: LaunchSpec.Agent?

    var l: L { L(backend.state.lang) }

    private enum Step: Int, CaseIterable {
        case look, projects, agents, proxy, signIn, modes, permissions

        /// Шаг показывает то, что отвечает agentmeister app-state.
        var readsState: Bool { [.agents, .proxy, .signIn, .modes].contains(self) }
    }

    private func name(_ s: Step) -> String {
        switch s {
        case .look: return l.t("Язык и вид", "Language and look")
        case .projects: return l.projects
        case .agents: return l.t("Агенты", "Agents")
        case .proxy: return "Proxy"
        case .signIn: return l.t("Вход", "Sign in")
        case .modes: return l.modes
        case .permissions: return l.t("Разрешения", "Permissions")
        }
    }

    var body: some View {
        let current = Step(rawValue: step) ?? .look
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Agentmeister").font(.system(size: 15, weight: .semibold))
                Text(l.t("Первый запуск", "First run")).font(.system(size: 11)).foregroundStyle(Ink.muted).padding(.bottom, 14)
                ForEach(Step.allCases, id: \.self) { item in
                    Button {
                        step = item.rawValue
                    } label: {
                        HStack(spacing: 10) {
                            StepMark(index: item.rawValue, state: item.rawValue < step ? .done : item == current ? .current : .todo)
                            Text(name(item)).foregroundStyle(item == current ? Ink.strong : Ink.text2)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Spacer()
                        }
                        .padding(.horizontal, 10)
                        .frame(height: 34)
                        .background(RoundedRectangle(cornerRadius: 10).fill(item == current ? Ink.selection : .clear))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.hover(10))
                    .accessibilityAddTraits(item == current ? .isSelected : [])
                }
                Spacer()
            }
            .padding(16)
            .frame(width: 210)
            .glassEffect(.regular, in: .windowCard)
            .padding(10)
            .accessibilityLabel(l.t("Шаги настройки", "Setup steps"))

            VStack(alignment: .leading, spacing: 14) {
                Text(l.t("Шаг \(step + 1) из \(Step.allCases.count)", "Step \(step + 1) of \(Step.allCases.count)"))
                    .font(.system(size: 11)).foregroundStyle(Ink.muted)
                // лист не выше главного окна: пока открыт терминал, пояснение шага прячется, а сам шаг
                // при нехватке места прокручивается
                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        Text(title(current)).font(.system(size: 22, weight: .semibold))
                        lead(lead(current))
                        // без инструментов не работает ни один шаг, даже язык и папки: о них сразу
                        if let problem, current.readsState || problem == .noTools { problemCard(problem) }
                        // без состояния строки агентов и proxy были бы пустыми. Режимы переключаются и без него
                        if problem == nil || data != nil || !current.readsState || current == .modes && problem != .noTools {
                            switch current {
                            case .look: lookStep
                            case .projects: projectsStep
                            case .agents: agentsStep
                            case .proxy: proxyStep
                            case .signIn: signInStep
                            case .modes:
                                // первой: под карточками режимов ее не видно без прокрутки
                                if let missing = DoctorFix.missingCommand(doctor?.rows ?? []) { pathCard(missing.row, missing.args) }
                                modesStep
                            case .permissions: permissionsStep
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .topLeading)
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: .infinity)
                HStack {
                    if current == .proxy && data?.proxy?.configured != true {
                        Button(l.t("Пропустить, работать без proxy", "Skip, work without the proxy")) { skipProxy() }
                            .buttonStyle(PillStyle(small: true))
                    }
                    Spacer()
                    // настоящий первый запуск Esc не закрывает: мастер проходят до конца, закрыть можно только открытый из меню
                    Button("") { finish() }.keyboardShortcut(done ? .cancelAction : nil).hidden().frame(width: 0)
                    if step > 0 {
                        PillButton(title: l.t("Назад", "Back")) { step -= 1 }
                    }
                    PillButton(title: current == .permissions ? l.t("Открыть Agentmeister", "Open Agentmeister") : l.t("Далее", "Continue"),
                               prominent: true) {
                        if current == .permissions { finish() } else { step += 1 }
                    }
                    .keyboardShortcut(.defaultAction)
                }
            }
            .padding(22)
        }
        .frame(width: 820, height: 540)
        .commandSheets(.onboarding)
        .sheet(isPresented: Binding(get: { changingProxy != nil }, set: { if !$0 { changingProxy = nil } })) {
            ProxySourceSheet(title: l.t("Сменить подписку", "Change subscription"), own: changingProxy == true,
                             onFinish: { await reload() })
        }
        .task { await reload() }
        // инструменты Xcode ставит сама macOS: как только они появятся, мастер продолжит
        .task(id: problem == .noTools) {
            while problem == .noTools, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3))
                guard !Task.isCancelled, await SetupProblem.toolsInstalled() else { continue }
                backend.refresh()
                // отдельной задачей: эта закончится, как только причина сменится
                Task { await reload() }
                return
            }
        }
        // вернулись из Системных настроек: разрешение уже могло появиться
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in checkPermissions() }
        .interactiveDismissDisabled(!done)
        .onAppear {
            // шаг из ссылки agentmeister://onboarding или тот, на котором мастер перезапустил приложение
            let resume = UserDefaults.standard.object(forKey: "onboardingResumeStep") as? Int
            UserDefaults.standard.removeObject(forKey: "onboardingResumeStep")
            step = min(resume ?? ui.onboardingStep, Step.allCases.count - 1)
        }
        .onChange(of: ui.onboardingStep) { step = min(ui.onboardingStep, Step.allCases.count - 1) }
        .onChange(of: step) { Task { await reload() } }
        .sheet(item: $signingIn, onDismiss: { Task { await reload() } }) { agent in
            AuthDialog(agent: agent)
        }
    }

    private func title(_ s: Step) -> String {
        switch s {
        case .look: return l.t("Язык и вид", "Language and look")
        case .projects: return l.t("Папки с проектами", "Folders with your projects")
        case .agents: return l.t("Какие агенты есть на этом Mac", "Agents on this Mac")
        case .proxy: return l.t("Proxy для сессий", "Session proxy")
        case .signIn: return l.t("Вход в агентов", "Sign in to the agents")
        case .modes: return l.t("Режимы и интеграции", "Modes and integrations")
        case .permissions: return l.t("Разрешения macOS", "macOS permissions")
        }
    }

    private func lead(_ s: Step) -> String {
        switch s {
        case .look: return l.t("По умолчанию как в macOS. Поменять можно потом в настройках.", "Follows macOS by default. You can change both later in Settings.")
        // \u{2060} не дает перенести путь после "~/"
        case .projects: return l.t("Не папка проекта, а папка уровнем выше, где проекты лежат рядом. По умолчанию это ~/\u{2060}Developer.",
                                   "Not a project folder but the one above it, where your projects sit side by side. It is ~/\u{2060}Developer by default.")
        case .agents: return l.t("Agentmeister запускает Claude Code, Codex, Antigravity и Ori Code в своих вкладках. Нужен хотя бы один из них.",
                                 "Agentmeister runs Claude Code, Codex, Antigravity and Ori Code in its own tabs. You need at least one of them.")
        case .proxy: return l.t("Сессии через proxy работают в sandbox-exec и ходят в сеть только через mihomo. Вход в агентов на следующем шаге тоже пойдет через него.",
                                "Proxied sessions run in sandbox-exec and reach the network only through mihomo. Signing in to the agents on the next step goes through it too.")
        case .signIn: return l.t("Каждый агент хранит свой вход. Agentmeister только открывает страницу входа и проверяет, что он прошел.",
                                 "Each agent keeps its own sign-in. Agentmeister opens the sign-in page and checks that it worked.")
        case .modes: return l.t("Все это переключается потом на боковой панели и в настройках.", "You can switch all of these later in the sidebar and in Settings.")
        case .permissions: return l.t("macOS спросит их один раз. Без них Agentmeister работает, но без этих функций.",
                                      "macOS asks for these once. Agentmeister works without them, minus these features.")
        }
    }

    /// Ссылка на подписку или адрес своего прокси, что выбрано в шаге proxy.
    private var proxySecret: String { (ownProxy ? upstream : subscription).trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Первая настройка proxy из шага мастера: ссылка или адрес уходят через stdin, вывод в листе команды.
    private func setUpProxy() {
        var args = ["proxy", "setup"] + (ownProxy ? ["--upstream", "-"] : ["-"])
        if !country.isEmpty { args += ["--country", country] }
        let secret = proxySecret
        CommandRuns.shared.start(args, title: l.t("Настроить proxy", "Set up proxy"), icon: "arrow.triangle.2.circlepath",
                                 host: .onboarding, sheet: true, input: secret) {
            // установка агентов берет маршрут из общего состояния
            backend.refresh()
            await reload()
        }
    }

    private func reload() async {
        checkPermissions()
        // без инструментов agentmeister не запустится, а сама попытка открыла бы окно macOS. Раз он уже отвечал, они есть
        if data == nil, await !tools() {
            problem = .noTools
            return
        }
        var failed: SetupProblem?
        if let fresh = await backend.settings() { data = fresh } else { failed = await SetupProblem.reason(["app-state", "settings"]) }
        if Step(rawValue: step) == .modes {
            if let fresh = await backend.doctor() { doctor = fresh } else if failed == nil { failed = await SetupProblem.reason(["app-state", "doctor"]) }
        }
        guard !Task.isCancelled else { return }
        problem = failed
    }

    private func tools() async -> Bool {
        if Demo.active { return true }
        return await SetupProblem.toolsInstalled()
    }

    /// Состояние не прочиталось: причина и что с ней сделать, вместо индикатора без конца.
    private func problemCard(_ problem: SetupProblem) -> some View {
        card {
            switch problem {
            case .noTools:
                Text(l.t("Нужны Xcode Command Line Tools", "Xcode Command Line Tools are missing")).font(.system(size: 14, weight: .semibold))
                Note(text: l.t("На них работает agentmeister. Установка идет в окне macOS и занимает несколько минут. Мастер продолжит сам, когда они появятся.",
                               "agentmeister runs on them. macOS installs them in its own window, it takes a few minutes. Setup continues by itself once they are there."))
                HStack(spacing: 12) {
                    PillButton(title: l.t("Установить", "Install"), prominent: true, small: true) { SetupProblem.installTools() }
                    ProgressView().controlSize(.small)
                    Text(l.t("Жду, пока они появятся", "Waiting for them")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
            case .failed(let text):
                Text(l.t("Состояние не прочиталось", "Couldn't read the state")).font(.system(size: 14, weight: .semibold))
                if text.isEmpty {
                    Note(text: l.t("agentmeister app-state ответил не то, чего ждет приложение. Скорее всего, команда agentmeister старее приложения.",
                                   "agentmeister app-state answered with something the app doesn't expect. The agentmeister command is probably older than the app."))
                } else {
                    Text(text).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.text2)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                }
                PillButton(title: l.t("Повторить", "Try again"), small: true) { Task { await reload() } }
            }
        }
    }

    private func checkPermissions() {
        guard !Demo.active else { return }
        screenAllowed = CGPreflightScreenCaptureAccess()
        loginItem = SMAppService.mainApp.status == .enabled
        if loginItem { loginProblem = nil }
    }

    /// macOS спрашивает о записи экрана один раз, потом запрос молча возвращает отказ. Тогда открываем настройки.
    private func askScreen() {
        let asked = UserDefaults.standard.bool(forKey: "screenAccessAsked")
        UserDefaults.standard.set(true, forKey: "screenAccessAsked")
        screenAllowed = CGRequestScreenCaptureAccess()
        if !screenAllowed, asked { Self.openSettings(Self.screenSettings) }
    }

    /// Объект, который в настройках выключили, приложение само не включит: нужен переключатель в «Объектах входа».
    private func addLoginItem() {
        loginProblem = nil
        var failure: String?
        do { try SMAppService.mainApp.register() } catch { failure = error.localizedDescription }
        let status = SMAppService.mainApp.status
        loginItem = status == .enabled
        if status == .requiresApproval {
            loginProblem = l.t("Включи Agentmeister в открывшихся настройках", "Turn Agentmeister on in the settings that just opened")
            SMAppService.openSystemSettingsLoginItems()
        } else if !loginItem {
            loginProblem = failure ?? l.t("macOS не добавила Agentmeister", "macOS didn't add Agentmeister")
        }
    }

    private static let screenSettings = "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture"

    private static func openSettings(_ address: String) {
        if let url = URL(string: address) { NSWorkspace.shared.open(url) }
    }

    private func finish() {
        done = true
        dismiss()
    }

    private func skipProxy() {
        Task {
            _ = await backend.perform(["proxy", "remember", "direct"])
            step += 1
        }
    }

    /// Пояснение под заголовком шага.
    private func lead(_ text: String) -> some View {
        Text(text).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func card<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 16))
    }

    private func statusLine(_ ok: Bool, _ text: String, muted: Bool = false) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(ok ? Ink.teal : muted ? Ink.muted : Ink.amber)
    }

    // MARK: Шаги

    private var lookStep: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 8) {
                Text(l.t("Язык", "Language")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.muted)
                SegmentedCapsule(selection: Binding(
                    get: { backend.state.langSetting ?? "auto" },
                    set: { value in Task { _ = await backend.perform(["lang", value]) } }
                ), options: [("auto", l.t("Как в системе", "System"), nil), ("ru", "Русский", nil), ("en", "English", nil)])
                .frame(maxWidth: 440)
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(l.t("Оформление", "Appearance")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.muted)
                AppearancePicker(selection: $appearance, l: l)
            }
        }
    }

    private var projectsStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            card { ProjectsFolderPicker(l: l) }
            Note(text: l.t("Укажи папки, в которых лежат проекты, а не сами проекты. Каждая подпапка станет проектом в боковой панели. Папок может быть несколько, например ~/Developer и ~/Work. Список меняется и потом, в Настройках > Основные.",
                           "Add the folders that hold your projects, not the projects themselves. Each subfolder becomes a project in the sidebar. You can add several, like ~/Developer and ~/Work, and change them later in Settings > General."))
        }
    }

    private var agentsStep: some View {
        VStack(alignment: .leading, spacing: 10) {
            agentCard(.claude, data?.claude)
            agentCard(.codex, data?.codex)
            agentCard(.agy, data?.agy)
            agentCard(.ori, data?.ori)
            // в одну строку: ниже кнопка уходила бы под край листа
            HStack(spacing: 12) {
                Note(text: backend.state.proxy?.configured == true
                     ? l.t("Агенты ставятся в обычные места, как без Agentmeister. Их можно запускать и из терминала.",
                           "Agents install to their usual places, as they would without Agentmeister. You can still run them from a terminal.")
                     : l.t("Proxy не настроен, агенты ставятся напрямую. Если не скачивается, сначала настрой его.",
                           "The proxy isn't set up, so agents install directly. If a download fails, set it up first."))
                Spacer(minLength: 0)
                Button { Task { await reload() } } label: { Label(l.t("Проверить снова", "Check again"), systemImage: "arrow.clockwise") }
                    .buttonStyle(PillStyle(small: true)).fixedSize()
            }
        }
    }

    /// Агент одной строкой: значок, имя и состояние, справа кнопка установки. Так все агенты помещаются в шаг.
    private func agentCard(_ agent: LaunchSpec.Agent, _ info: SettingsData.Agent?) -> some View {
        card {
            HStack(spacing: 12) {
                AgentBadge(agent: agent, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.name).font(.system(size: 14, weight: .semibold))
                        ExperimentalMark(agent: agent, l: l)
                    }
                    if data == nil {
                        ProgressView().controlSize(.small)
                    } else if let info, info.installed {
                        statusLine(true, l.t("Установлен · ", "Installed · ") + tilde(info.path ?? "") + (info.version.map { " · " + $0 } ?? ""))
                    } else {
                        statusLine(false, l.t("Не найден", "Not found"))
                    }
                }
                Spacer(minLength: 8)
                if data != nil, info?.installed != true {
                    UtilityButton(title: agent == .claude || agent == .ori ? l.t("Установить", "Install") : l.t("Установить через Homebrew", "Install with Homebrew"),
                                  args: TerminalTab.installArguments(agent, route: BrowserRoute.updates(backend.state.proxy)),
                                  prominent: true, small: true, symbol: "arrow.down.circle",
                                  sheetTitle: l.t("Установить ", "Install ") + agent.name,
                                  onFinish: { await reload() })
                        .fixedSize()
                }
            }
        }
    }

    private var proxyStep: some View {
        let p = data?.proxy
        return VStack(alignment: .leading, spacing: 12) {
            if let p {
                if p.configured {
                    HStack(spacing: 10) {
                        // выход известен, только когда mihomo запущен и проверил его
                        let known = p.running == true && p.exit?.isEmpty == false
                        GlowDot(color: known ? Ink.tealDot : Ink.amberDot)
                        Text(known ? l.t("Выход \(p.exit ?? "") работает", "Exit \(p.exit ?? "") works")
                                   : l.t("Proxy настроен, выход еще не проверен", "The proxy is set up, its exit isn't checked yet"))
                            .fontWeight(.medium).foregroundStyle(known ? Ink.teal : Ink.amber)
                        Text([p.protocol, p.ip].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted)
                    }
                    .padding(.horizontal, 14)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .glassEffect(.regular.tint(Ink.tealDot.opacity(0.18)), in: .rect(cornerRadius: 14))
                    HStack {
                        UtilityButton(title: l.t("Проверить выход", "Check the exit"), args: ["proxy", "test"],
                                      small: true, symbol: "checkmark.shield", onFinish: { await reload() })
                        Button { changingProxy = false } label: {
                            Label(l.t("Сменить подписку", "Change subscription"), systemImage: "arrow.triangle.2.circlepath")
                        }
                        .buttonStyle(PillStyle(small: true))
                        Button { changingProxy = true } label: {
                            Label(l.t("Свой прокси", "Your own proxy"), systemImage: "point.3.connected.trianglepath.dotted")
                        }
                        .buttonStyle(PillStyle(small: true))
                    }
                } else {
                    SegmentedCapsule(selection: Binding(get: { ownProxy ? "own" : "sub" }, set: { ownProxy = $0 == "own" }),
                                     options: [("sub", l.t("Подписка", "Subscription"), nil), ("own", l.t("Свой прокси", "Your own proxy"), nil)],
                                     compact: true)
                    card {
                        if ownProxy {
                            Text(l.t("Корпоративный HTTP-прокси, клиент Clash на этом Mac или свой сервер по ssh",
                                     "A corporate HTTP proxy, a Clash client on this Mac or your own server over ssh"))
                                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                                .fixedSize(horizontal: false, vertical: true)
                            SecureField("socks5://127.0.0.1:1080", text: $upstream)
                                .textFieldStyle(.roundedBorder)
                        } else {
                            // в одну строку: ниже кнопка выталкивала бы заметку под край листа
                            HStack(spacing: 8) {
                                Text(l.t("Ссылка на подписку", "Subscription link")).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize()
                                Spacer(minLength: 8)
                                SubscriptionSourcePicker(secret: $subscription)
                            }
                            SecureField("https://example.com/sub/…", text: $subscription)
                                .textFieldStyle(.roundedBorder)
                        }
                        ProxySourceNote(clean: proxySecret, own: ownProxy, l: l)
                        HStack(spacing: 10) {
                            Text(l.t("Страна выхода", "Exit country")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                            Picker("", selection: $country) {
                                Text(l.t("Любая рабочая", "Any working")).tag("")
                                ForEach(ProxySourceSheet.countries, id: \.self) { Text($0).tag($0) }
                            }
                            .labelsHidden()
                            .frame(width: 150)
                        }
                    }
                    Button(l.t("Проверить", "Check"), action: setUpProxy)
                        .buttonStyle(PillStyle(prominent: true))
                        .disabled(proxySecret.isEmpty || ProxySourceSheet.problem(proxySecret, own: ownProxy, l) != nil)
                }
                Toggle(l.t("Новые сессии по умолчанию через proxy", "New sessions use the proxy by default"), isOn: Binding(
                    get: { p.defaultRoute != "direct" },
                    set: { on in Task { _ = await backend.perform(["proxy", "remember", on ? "vps" : "direct"]); await reload() } }
                ))
                .disabled(!p.configured)
                Note(text: l.t("Ссылка и подписка лежат в ~/.config/agentmeister/proxy/, читать их можешь только ты. Сессиям они не видны.",
                               "The link and subscription live in ~/.config/agentmeister/proxy/, readable only by you. Sessions can't see them."))
            } else {
                ProgressView()
            }
        }
    }

    private var signInStep: some View {
        let p = data?.proxy
        let ready = p?.configured == true
        return VStack(alignment: .leading, spacing: 12) {
            if ready {
                HStack(spacing: 7) {
                    Image(systemName: "shield").font(.system(size: 11, weight: .semibold))
                    Text(l.t("Вход идет через proxy", "Signing in through proxy") + (p?.exit.map { " " + $0 } ?? ""))
                }
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Ink.teal)
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(Capsule().fill(Ink.tealChip))
            } else {
                Text(l.t("Сначала настрой proxy на прошлом шаге: вход идет через него. Напрямую можно войти, только выбрав это в окне входа.",
                         "Set up the proxy on the previous step first: sign-in goes through it. Signing in directly needs picking Direct in the sign-in window."))
                    .font(.system(size: 12)).foregroundStyle(Ink.amber)
            }
            signInCard(.claude, data?.claude, ready: ready)
            signInCard(.codex, data?.codex, ready: ready)
            signInCard(.agy, data?.agy, ready: ready)
            signInCard(.ori, data?.ori, ready: ready)
            Note(text: l.t("Claude Code и Antigravity хранят вход в связке ключей macOS, Codex в ~/.codex/auth.json, Ori Code в ~/.ori. Сессии через proxy продлевают его через тот же proxy. Antigravity входит в своем окне: кнопка откроет вкладку, она останется за мастером. Ori входит через браузер: кнопка откроет ori login во вкладке терминала. Поставь лимит трат на ключ OpenRouter.",
                           "Claude Code and Antigravity keep their sign-in in the macOS keychain, Codex in ~/.codex/auth.json, Ori Code in ~/.ori. Proxied sessions refresh it through the same proxy. Antigravity signs in inside its own window: the button opens a tab, it stays behind this setup. Ori signs in through the browser: the button opens ori login in a terminal tab. Set a spending limit on the OpenRouter key."))
        }
    }

    /// Вход одной строкой, кнопка справа. У agy нет команды входа и выхода снаружи: "Войти" открывает его во вкладке,
    /// а выходят в нем самом через /logout.
    private func signInCard(_ agent: LaunchSpec.Agent, _ info: SettingsData.Agent?, ready: Bool) -> some View {
        // ori logout не через песочницу proxy: файлы входа ori закрыты для сессий
        let logout = agent == .ori ? ["--harness", "ori", "logout"]
            : ["proxy", "run", "--claude", "--"] + (agent == .claude ? ["claude", "auth", "logout"] : ["codex", "logout"])
        return card {
            HStack(spacing: 12) {
                AgentBadge(agent: agent, size: 36)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(agent.name).font(.system(size: 14, weight: .semibold))
                        ExperimentalMark(agent: agent, l: l)
                    }
                    if data == nil {
                        ProgressView().controlSize(.small)
                    } else if let info, info.installed {
                        if info.signedInValue {
                            let plan = agent == .agy ? (info.plan == "Google" ? l.t("аккаунт Google", "Google account") : info.plan)
                                : agent == .ori ? (info.plan == "OpenRouter" ? l.t("аккаунт OpenRouter", "OpenRouter account") : info.plan)
                                : info.plan.map { l.t("подписка ", "") + $0 + l.t("", " plan") }
                            let who = info.email.map { l.t(" как ", " as ") + $0 } ?? ""
                            statusLine(true, l.t("Вошли", "Signed in") + who + (plan.map { " · " + $0 } ?? ""))
                        } else {
                            statusLine(false, l.t("Не выполнен вход", "Not signed in"), muted: true)
                        }
                    } else {
                        statusLine(false, l.t("не установлен", "not installed"), muted: true)
                    }
                }
                Spacer(minLength: 8)
                if let info, info.installed {
                    if info.signedInValue && agent != .agy {
                        UtilityButton(title: l.t("Выйти", "Sign out"), args: logout,
                                      small: true, symbol: "rectangle.portrait.and.arrow.right", mode: .inline,
                                      busyTitle: l.t("Выхожу", "Signing out"), onFinish: { await reload() })
                            .disabled(!ready)
                            .fixedSize()
                    } else if agent == .agy, !info.signedInValue, workspace.tabs.contains(where: { $0.running && Self.isAgySignIn($0.spec) }) {
                        Text(l.t("Вкладка открыта, войди в ней после мастера", "The tab is open, sign in there after setup"))
                            .font(.system(size: 12)).foregroundStyle(Ink.teal)
                            .multilineTextAlignment(.trailing)
                    } else if !info.signedInValue {
                        // способ, маршрут и где открыть вход выбираются в диалоге, по умолчанию через proxy
                        Button { if agent == .agy { signInAgy() } else if agent == .ori { signInOri() } else { signingIn = agent } } label: {
                            Label(l.t("Войти", "Sign in"), systemImage: "person.crop.circle")
                        }
                        .buttonStyle(PillStyle(prominent: true, small: true))
                        .fixedSize()
                    }
                }
            }
        }
    }

    /// Вход в Ori: ori login во вкладке терминала напрямую, он ждет ответа браузера на 127.0.0.1.
    private func signInOri() {
        let home = NSHomeDirectory()
        workspace.open(LaunchSpec.terminal(name: (home as NSString).lastPathComponent, path: home, direct: true,
                                           command: "ORI_TELEMETRY=0 ori login"))
    }

    /// Вкладка для входа в agy из signInAgy. Она открывается за мастером, поэтому вторую рядом не заводим.
    nonisolated static func isAgySignIn(_ spec: LaunchSpec) -> Bool {
        spec.agent == .agy && !spec.terminal && spec.utility == nil && spec.projectPath == NSHomeDirectory()
    }

    /// Вход в agy есть только в нем самом: вкладка agy в домашней папке маршрутом по умолчанию.
    private func signInAgy() {
        let state = backend.state
        let home = NSHomeDirectory()
        workspace.open(LaunchSpec(projectName: (home as NSString).lastPathComponent, projectPath: home, agent: .agy,
                                  direct: state.routeDirect(.agy), subscription: state.defaultSubscription(.agy)))
    }

    private var modesStep: some View {
        let rows = doctor?.rows ?? []
        let promptsill = rows.contains { $0.text.contains("promptsill") && $0.level == "ok" }
        let commands = rows.contains { $0.check == "commands" && $0.level == "ok" } && rows.contains { $0.check == "mcp" && $0.level == "ok" }
        return LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
            modeCard("humanize", l.t("Правила письма без примет нейросети для всех агентов", "Writing rules without AI tells, for every agent"))
            modeCard("guard", l.t("Спрашивать перед секретами и необратимыми командами", "Ask before secrets and irreversible commands"))
            modeCard("notify", l.t("Сказать, когда агент ждет ответа, в том числе в Telegram", "Tell you when an agent is waiting, Telegram included"))
            modeCard("buildlog", l.t("Длинный вывод сборки агент получает выжимкой", "The agent gets a digest of long build output"))
            setupCard(l.t("Строка promptsill", "promptsill status line"), l.t("Контекст, лимиты и proxy под полем ввода", "Context, limits and proxy under the prompt"), ok: promptsill)
            setupCard(l.t("MCP и слэш-команды", "MCP and slash commands"), l.t("/restart, /slim, /todo, /parallel и инструменты agentmeister", "/restart, /slim, /todo, /parallel and agentmeister tools"), ok: commands)
        }
    }

    /// Приложение находит agentmeister само, а новое окно терминала нет: строку для .zshrc дописываем только после вопроса.
    private func pathCard(_ row: DoctorData.Row, _ args: [String]) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(l.t("Команда agentmeister", "The agentmeister command")).fontWeight(.semibold)
                Text(l.t("Терминал ее пока не находит, нужна строка в его настройках", "Your terminal can't find it yet, its settings need one line"))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            PillButton(title: l.t("Дописать", "Add"), small: true) {
                guard DoctorFix.run(args).question(row, l)?.ask() == true else { return }
                CommandRuns.shared.start(args, title: l.t("Команда agentmeister", "The agentmeister command"), icon: "terminal",
                                         host: .onboarding, sheet: true) { await reload() }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Ink.card))
    }

    private func modeCard(_ key: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(key).fontWeight(.semibold)
                Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Toggle(key, isOn: Binding(get: { backend.state.modes[key] ?? false }, set: { backend.setMode(key, on: $0) }))
                .toggleStyle(.switch)
                .labelsHidden()
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Ink.card))
    }

    private func setupCard(_ title: String, _ text: String, ok: Bool) -> some View {
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold)
                Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if doctor == nil {
                if problem == nil { ProgressView().controlSize(.small) }
            } else if ok {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(Ink.tealDot)
            } else if data?.claude?.installed == false {
                // setup ставит это в Claude Code и без него сразу выходит
                Text(l.t("Нужен Claude Code", "Needs Claude Code")).font(.system(size: 12)).foregroundStyle(Ink.faint).fixedSize()
            } else {
                UtilityButton(title: l.t("Поставить", "Install"), args: ["setup", "--yes"], small: true, symbol: "arrow.down.circle",
                              sheetTitle: l.t("Поставить для Claude Code", "Install for Claude Code"), onFinish: { await reload() })
                    .fixedSize()
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(RoundedRectangle(cornerRadius: 14).fill(Ink.card))
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            permission(l.t("Уведомления", "Notifications"), l.t("Для \"Claude ждет ответа\" и подтверждений guard", "For \"Claude is waiting\" and guard prompts"),
                       allowed: nil, open: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                CommandButton(title: l.t("Прислать тест", "Send test"), args: ["notify", "test"], reload: { await reload() },
                              small: true, symbol: "bell")
            }
            permission(l.t("Запись экрана", "Screen Recording"),
                       l.t("Для снимков окон, /shot. После разрешения macOS требует перезапустить Agentmeister, до этого запись не работает. Вкладки вернутся сами.",
                           "For window screenshots, /shot. Once you allow it, macOS needs Agentmeister restarted, until then recording stays off. Tabs come back by themselves."),
                       allowed: screenAllowed, open: Self.screenSettings) {
                if !screenAllowed {
                    Button(action: askScreen) { Label(l.t("Попросить доступ", "Ask for access"), systemImage: "hand.raised") }
                    Button {
                        // после перезапуска мастер откроется снова на этом шаге
                        UserDefaults.standard.set(Step.permissions.rawValue, forKey: "onboardingResumeStep")
                        AppDelegate.relaunch(resumeKey: "onboardingResumeStep")
                    } label: { Label(l.t("Перезапустить", "Restart"), systemImage: "arrow.clockwise") }
                }
            }
            permission(l.t("Объекты входа", "Login Items"),
                       // причина отказа встает на место пояснения: под кнопками она ушла бы за край листа
                       loginProblem ?? l.t("Agentmeister открывается при входе и возвращает вкладки, с ними поднимаются host-run и mihomo",
                           "Agentmeister opens at login and brings back its tabs, host-run and mihomo start with them"),
                       allowed: loginItem, open: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension") {
                if !loginItem {
                    Button(action: addLoginItem) { Label(l.t("Добавить", "Add"), systemImage: "plus") }
                }
            }
        }
    }

    /// Карточка разрешения: состояние в карточке, кнопки под ней. allowed nil значит, что macOS не дает его узнать.
    private func permission<Extra: View>(_ title: String, _ text: String, allowed: Bool?, open: String,
                                         @ViewBuilder extra: () -> Extra) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            card {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(title).font(.system(size: 14, weight: .semibold))
                        Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    if allowed == true {
                        Text(l.t("Разрешено", "Allowed")).font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.teal)
                    }
                }
            }
            if allowed != true {
                HStack {
                    Button {
                        Self.openSettings(open)
                    } label: { Label(l.t("Открыть настройки", "Open Settings"), systemImage: "gearshape") }
                    extra()
                }
                .buttonStyle(PillStyle(small: true))
            }
        }
    }
}

/// Кружок шага в боковой панели мастера: номер, текущий залит акцентом, пройденный с бирюзовой галочкой.
struct StepMark: View {
    enum State { case done, current, todo }
    let index: Int
    let state: State

    var body: some View {
        ZStack {
            Circle().fill(state == .current ? Color.accentColor : state == .done ? Ink.tealChip : Ink.chip)
            if state == .done {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Ink.teal)
            } else {
                Text("\(index + 1)").font(.system(size: 11, weight: .semibold)).foregroundStyle(state == .current ? .white : Ink.muted)
            }
        }
        .frame(width: 22, height: 22)
    }
}

/// Терминал команды внутри мастера: заголовок с командой и состоянием, кнопка закрыть.
struct ConsolePanel: View {
    @ObservedObject var tab: TerminalTab
    let l: L
    let close: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "terminal")
                Text(tab.title).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                Spacer()
                if tab.running {
                    ProgressView().controlSize(.small)
                } else {
                    Text(tab.exitCode == 0 ? l.t("готово", "done") : l.t("код \(tab.exitCode.map(String.init) ?? "?")", "exit \(tab.exitCode.map(String.init) ?? "?")"))
                        .font(.caption)
                        .foregroundStyle(tab.exitCode == 0 ? Ink.teal : Ink.amber)
                }
                Button(action: close) { Image(systemName: "xmark").frame(width: 22, height: 22) }
                    .buttonStyle(.hoverCircle())
                    .help(tab.running ? l.t("Остановить и закрыть", "Stop and close") : l.t("Закрыть", "Close"))
                    .accessibilityLabel(tab.running ? l.t("Остановить и закрыть", "Stop and close") : l.t("Закрыть", "Close"))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            TerminalHost(tab: tab)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.1)))
    }
}
