import AppKit
import Combine
import SwiftTerm
import SwiftUI

struct MainView: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @ObservedObject private var agentUpdates = AgentUpdates.shared
    @ObservedObject private var remoteMac = RemoteMacMode.shared

    var l: L { L(backend.state.lang) }

    /// Демо для скриншотов: открыть экран из --scene, когда вкладки уже на месте.
    private func showDemoScene() {
        Task { @MainActor in
            // окно демо отличается от настоящего заголовком, и снимки одного размера
            if let window = NSApp.windows.first(where: { $0.identifier?.rawValue.hasPrefix("main") == true || $0.title == "Agentmeister" }) {
                window.title = "Agentmeister Demo"
                // в сцене tabs-list окно узкое, чтобы вкладки не поместились в полосу, в bar-narrow чтобы панель
                // сессии прокручивалась. В inspector-scroll окно низкое, чтобы прокручивалась правая панель
                window.setFrame(NSRect(x: 40, y: 40, width: Demo.scene == "bar-narrow" ? 760 : Demo.scene == "remote-mac-narrow" ? 900 : Demo.scene == "tabs-list" ? 1000 : 1440,
                                       height: Demo.scene == "inspector-scroll" ? 560 : 880),
                                display: true)
                // снимок с активным окном: цветные кнопки, даже если фокус был у другого приложения
                NSApp.activate(ignoringOtherApps: true)
                window.makeKeyAndOrderFront(nil)
            }
            try? await Task.sleep(for: .seconds(1))
            switch Demo.scene {
            case "new-session", "new-session-ori", "new-session-files", "new-session-resume", "new-session-parallel", "new-session-terminal":
                if Demo.scene == "new-session-ori" { ui.newSessionAgent = .ori }
                ui.newSessionProject = workspace.current?.spec.projectPath
                ui.showNewSession = true
            case "new-tab":
                ui.showNewTab = true
            case "resume-route":
                // продолжение сессии, которая шла напрямую: лист маршрута с уже выбранным прежним
                if var spec = workspace.current?.spec {
                    spec.resumeId = "demo"
                    spec.direct = true
                    spec.subscription = nil
                    spec.routeRemembered = true
                    ui.choosingRoute = true
                    ui.pendingLaunch = spec
                    ui.showNewTab = true
                }
            case "restart-update":
                AgentUpdateRunner.shared.demo()
                workspace.current?.pendingRestart = PendingRestart()
            case "restart-ready":
                workspace.current?.pendingRestart = PendingRestart(phase: .ready, hold: .answering)
            case "forget-failed":
                workspace.current?.commandFailed = .init(kind: .forget, text: l.t("Сессия открыта в другом окне. Сначала закрой ее.",
                                                                                  "The session is open in another window. Close it first."))
            case "remote-choice":
                RemoteBridge.shared.demo(status: .online, pairing: .idle, live: ["a1b2c3d4"], keyKind: "enclave")
            case "remote-qr":
                // вкладка подключена к Remote Control: у нее кнопка QR-кода, окно открыто
                workspace.current?.remoteConnected = true
                workspace.current?.remoteURL = RemoteControlLink.url("session_01HqDemoRemoteCtl7wX")
            case let scene where scene.hasPrefix("remote-mac"):
                RemoteMacMode.shared.demo(scene: scene, l: l)
                if scene == "remote-mac-rail" { ui.sidebarCollapsed = true }
            case "palette":
                ui.showPalette = true
            case "sign-in":
                ui.signingIn = .claude
            case "new-browser":
                ui.showBrowser = true
            case "browser-start":
                // окно браузера без ссылки на каскаде: стартовая страница выхода и бейдж маршрута
                ProxyBrowser.shared.open(nil)
            case "browser-tabs":
                ProxyBrowser.shared.open(nil)
                ProxyBrowser.shared.demoTabs()
            case "onboarding-proxy", "onboarding-agents", "onboarding-signin", "onboarding-permissions":
                // мастер первого запуска на шаге агентов, proxy или входа (с нуля 2, 3 и 4)
                ui.onboardingStep = ["onboarding-agents": 2, "onboarding-signin": 4, "onboarding-permissions": 6][Demo.scene] ?? 3
                ui.showOnboarding = true
            case "agent-updates", "agent-updates-progress":
                AgentUpdates.shared.demo(updating: Demo.scene == "agent-updates-progress")
            case "about":
                openWindow(id: "about")
            case "sessions-clean":
                // окно библиотеки, лист уборки открывает оно само
                openWindow(id: "library")
            case "rail":
                ui.sidebarCollapsed = true
            case "menubar", "menubar-remote", "menubar-remote-offline", "menubar-remote-locked":
                if Demo.scene != "menubar" {
                    RemoteMacMode.shared.demo(scene: Demo.scene.replacingOccurrences(of: "menubar-remote", with: "remote-mac"), l: L(backend.state.lang))
                }
                // панель строки меню в обычном окне: в демо значка в строке меню нет
                let panel = NSHostingView(rootView: MenuBarPanel().environmentObject(backend).environmentObject(workspace)
                    .environmentObject(ui).frame(width: 340))
                let window = NSWindow(contentRect: NSRect(origin: .zero, size: panel.fittingSize),
                                      styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
                window.title = "Menu bar"
                window.titlebarAppearsTransparent = true
                window.contentView = panel
                window.center()
                window.makeKeyAndOrderFront(nil)
            case "modes-toggle":
                ui.sidebarCollapsed = false
            case "project":
                ui.projectScreen = workspace.current.flatMap { backend.state.project(containing: $0.spec.projectPath)?.path }
            case "settings", "settings-modes", "settings-notify", "settings-remote", "settings-remote-keys", "settings-remote-key-new", "settings-remote-key-issued", "settings-remote-key-limits", "settings-remote-details", "settings-remote-rename", "remote-pair", "remote-pair-mac", "remote-pair-confirm", "settings-notify-phone", "settings-notify-add", "settings-general", "settings-buildlog", "settings-lid", "settings-humanize", "settings-guard", "settings-setup-steps", "settings-agents", "settings-search", "settings-skills", "settings-agents-progress", "settings-agents-codex", "settings-agents-agy", "settings-terminal", "settings-terminal-lower", "settings-theme-editor", "settings-doctor", "settings-doctor-toggle", "settings-doctor-fixing", "settings-doctor-failed", "settings-doctor-fixed", "settings-usage", "settings-usage-lower", "settings-proxy-lower", "headsup", "command-running", "command-done", "command-failed", "proxy-change", "proxy-add", "proxy-edit", "telegram-token", "telegram-wait", "telegram-shared":
                // settings-modes: раздел режимов; settings-notify: уведомления; headsup: раздел агентов с историей заметок Heads up под карточками
                let section = ["settings-remote": "remote", "settings-remote-keys": "remote", "settings-remote-key-new": "remote", "settings-remote-key-issued": "remote", "settings-remote-key-limits": "remote", "settings-remote-details": "remote", "settings-remote-rename": "remote", "remote-pair": "remote", "remote-pair-mac": "remote", "remote-pair-confirm": "remote", "settings-modes": "modes", "settings-notify": "notify", "settings-notify-phone": "notify", "settings-notify-add": "notify", "settings-general": "general", "settings-buildlog": "modes", "settings-lid": "modes", "settings-humanize": "modes", "settings-guard": "modes", "settings-setup-steps": "agents", "settings-agents": "agents", "settings-skills": "skills", "settings-agents-progress": "agents", "settings-agents-codex": "agents", "settings-agents-agy": "agents", "settings-terminal": "terminal", "settings-terminal-lower": "terminal", "settings-theme-editor": "terminal", "settings-doctor": "doctor", "settings-doctor-toggle": "doctor", "settings-doctor-fixing": "doctor", "settings-doctor-failed": "doctor", "settings-doctor-fixed": "doctor", "settings-usage": "usage", "settings-usage-lower": "usage", "headsup": "agents", "command-failed": "agents", "telegram-token": "notify", "telegram-wait": "notify", "telegram-shared": "notify"][Demo.scene] ?? "proxy"
                UserDefaults.standard.set(section, forKey: "settingsSection")
                if Demo.scene == "settings-agents-progress" { AgentUpdateRunner.shared.demo() }
                // удаленный доступ: мост на связи с одним телефоном; QR сопряжения или ввод кода с телефона
                if ["settings-remote", "settings-remote-keys", "settings-remote-key-new", "settings-remote-key-issued", "settings-remote-key-limits", "settings-remote-details", "settings-remote-rename", "remote-pair", "remote-pair-mac", "remote-pair-confirm"].contains(Demo.scene) {
                    let expires = Date().addingTimeInterval(97)
                    let pairing: RemotePairing = ["remote-pair", "remote-pair-mac"].contains(Demo.scene)
                        ? .waiting(link: "https://phone.example/#amr1:eyJ2IjoxLCJyIjoiaHR0cHM6Ly9yZWxheS5leGFtcGxlIiwibSI6ImRlbW8iLCJrIjoiQkRlbW8iLCJwIjoiZGVtbyIsInQiOiJkZW1vIiwieCI6MH0", expires: expires)
                        : Demo.scene == "remote-pair-confirm" ? .confirm(device: "Pixel 10 Pro", attemptsLeft: 3, expires: expires) : .idle
                    RemoteBridge.shared.demo(status: .online, pairing: pairing, live: ["a1b2c3d4"], keyKind: "enclave")
                    if Demo.scene == "settings-remote" { RemoteMacMode.shared.demo(scene: "remote-mac-alert", l: l) }
                }
                // settings-buildlog и settings-lid открывают режимы с выбранной карточкой
                if let mode = ["settings-buildlog": "buildlog", "settings-lid": "lid", "settings-humanize": "humanize", "settings-guard": "guard"][Demo.scene] {
                    UserDefaults.standard.set(mode, forKey: "modes.selected")
                }
                openSettings()
                // окно настроек высокое, чтобы раздел proxy с подписками поместился целиком
                try? await Task.sleep(for: .seconds(1))
                if let screen = NSScreen.main?.visibleFrame,
                   let settings = NSApp.windows.first(where: { $0.isVisible && $0.title != "Agentmeister Demo" && $0.frame.width > 300 }) {
                    // высота по разделу proxy: ниже уже начинается следующий раздел
                    let height = min(screen.height, 800)
                    settings.setFrame(NSRect(x: screen.minX + 60, y: screen.maxY - height, width: 1040, height: height), display: true)
                }
                // command-running, -done, -failed: лист команды в трех состояниях, вывод из Demo.commandOutput
                if Demo.scene.hasPrefix("command-") {
                    let l = L(backend.state.lang)
                    if Demo.scene == "command-failed" {
                        CommandRuns.shared.start(["--harness", "codex", "install"], title: l.t("Установить Codex", "Install Codex"),
                                                 icon: "arrow.down.circle", host: .settings, sheet: true)
                    } else {
                        CommandRuns.shared.start(["proxy", "test"], title: l.t("Проверить выход", "Check exit"),
                                                 icon: "checkmark.shield", host: .settings, sheet: true)
                    }
                }
            default:
                break
            }
            // у окна настроек нет свертывания и масштаба, и их кнопки серые. На скриншоте они цветные, как у
            // обычного окна. Кнопку закрытия под листом macOS гасит в любом случае, ее перекрашивает shoot.py
            if Demo.scene.hasPrefix("settings") || Demo.scene.hasPrefix("command-") || Demo.scene.hasPrefix("proxy-") || Demo.scene.hasPrefix("telegram-") || Demo.scene == "headsup",
               let settings = NSApp.windows.first(where: { $0.isVisible && $0.title != "Agentmeister Demo" && $0.frame.width > 300 }) {
                settings.styleMask.formUnion([.miniaturizable, .resizable])
            }
        }
    }

    var body: some View {
        Group {
            if let session = remoteMac.session {
                // терминал этого Mac из окна уходит совсем, а не прячется: иначе клавиши доставались бы ему
                RemoteMacLayout(session: session).id(session.mac.phoneId)
            } else {
                CardsLayout {
                    VStack(spacing: 10) {
                        MainHeader()
                        DetailView()
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    .padding(.horizontal, 4)
                    .frame(maxHeight: .infinity, alignment: .top)
                }
            }
        }
        .ignoresSafeArea()
        .modifier(RemoteMacSheets())
        .background(TrafficLightsInset())
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { note in
            // окно становится ключевым часто (поповеры, листы), а смена mainKey перестраивает меню
            let main = (note.object as? NSWindow)?.identifier?.rawValue.hasPrefix("main") == true
            if ui.mainKey != main { ui.mainKey = main }
        }
        .onChange(of: backend.state.lang) { UserDefaults.standard.set(backend.state.lang, forKey: "lastLang") }
        .commandSheets(.main)
        .sheet(isPresented: $ui.showNewSession) {
            NewSessionSheet(initialProject: ui.newSessionProject)
        }
        .sheet(isPresented: $ui.showParallel) {
            ParallelSheet(initialProject: ui.newSessionProject)
        }
        .sheet(isPresented: $ui.showNewTab) {
            NewTabSheet()
        }
        .sheet(isPresented: $ui.showBrowser) {
            NewBrowserSheet()
        }
        .sheet(isPresented: $ui.showPalette) {
            PaletteView()
        }
        .sheet(isPresented: $ui.showOnboarding) {
            OnboardingView()
        }
        // лист обновлений агентов ждет, пока закроются восстановление вкладок, мастер первого запуска и другие листы:
        // поверх открытого листа SwiftUI второй не показывает, и проверка по расписанию думала бы, что он открыт
        .sheet(isPresented: Binding(get: { agentUpdates.showing && workspace.pendingRestore == nil && !ui.showOnboarding
                                        && !ui.showNewSession && !ui.showParallel && !ui.showNewTab && !ui.showBrowser
                                        && !ui.showPalette && ui.renaming == nil && ui.signingIn == nil && !remoteMac.sheetOpen },
                                    set: { if !$0 { agentUpdates.showing = false } })) {
            AgentUpdatesSheet()
        }
        .alert(l.t("Перезапустить без proxy?", "Restart without the proxy?"),
               isPresented: Binding(get: { ui.confirmingDirect != nil }, set: { if !$0 { ui.confirmingDirect = nil } }),
               presenting: ui.confirmingDirect) { tab in
            Button(l.t("Перезапустить без proxy", "Restart without proxy"), role: .destructive) {
                tab.switchRoute()
                ui.confirmingDirect = nil
            }
            Button(l.cancel, role: .cancel) { ui.confirmingDirect = nil }
        } message: { _ in
            Text(l.t("""
                Сессия продолжится вне песочницы, и ее трафик пойдет напрямую с этого Mac, мимо mihomo.

                Anthropic, OpenAI и другие сервисы увидят настоящий IP и страну. Если аккаунт обычно работает \
                из другой страны, внезапная смена может закончиться проверкой или блокировкой.

                Агент и его команды смогут ходить в сеть напрямую, а правила mihomo на них перестанут действовать.

                Запрет на правку списка host-run и настроек proxy тоже снимается.

                Вернуть proxy можно кнопкой "Перезапустить через proxy".
                """, """
                The session continues outside the sandbox, and its traffic goes straight from this Mac, past mihomo.

                Anthropic, OpenAI and other services see your real IP and country. If the account usually works \
                from another country, the sudden change can lead to a check or a block.

                The agent and its commands can reach the network directly, and the mihomo rules stop applying to them.

                The lock on the host-run list and the proxy settings is lifted too.

                Restart via proxy brings the proxy back.
                """))
        }
        .alert(ui.confirmingRemote?.spec.remoteControl == false ? l.t("Отключить Remote Control сейчас?", "Disconnect Remote Control now?")
                                                                : l.t("Подключить Remote Control сейчас?", "Connect Remote Control now?"),
               isPresented: Binding(get: { ui.confirmingRemote != nil }, set: { if !$0 { ui.confirmingRemote = nil } }),
               presenting: ui.confirmingRemote) { tab in
            Button(tab.spec.remoteControl ? l.t("Перезапустить с Remote Control", "Restart with Remote Control")
                                          : l.t("Перезапустить без Remote Control", "Restart without Remote Control")) {
                tab.restart()
                ui.confirmingRemote = nil
            }
            Button(l.t("При следующем запуске", "On next start"), role: .cancel) { ui.confirmingRemote = nil }
        } message: { tab in
            Text(l.t("Claude Code ждет ответа в диалоге или в строке ввода есть текст, поэтому приложение не стало вписывать /remote-control. ",
                     "Claude Code is waiting for an answer in a dialog or the prompt has text, so the app did not type /remote-control. ")
                 + (tab.spec.remoteControl
                    ? l.t("Можно перезапустить ту же сессию с Remote Control или подождать до следующего запуска.",
                          "You can restart the same session with Remote Control or wait for the next start.")
                    : l.t("Пока сессию не перезапустят, она остается подключенной. Можно перезапустить ее без Remote Control сейчас.",
                          "The session stays connected until it restarts. You can restart it without Remote Control now."))
                 + (tab.status == "busy" ? l.t(" Ответ, который агент пишет сейчас, прервется.", " The answer the agent is writing now will stop.") : ""))
        }
        .sheet(item: $ui.renaming) { tab in
            RenameSheet(tab: tab)
        }
        .sheet(item: $ui.signingIn, onDismiss: { backend.refresh() }) { agent in
            AuthDialog(agent: agent)
        }
        .confirmationDialog(l.t("Забыть сессию?", "Forget this session?"),
                            isPresented: Binding(get: { ui.forgetting != nil }, set: { if !$0 { ui.forgetting = nil } })) {
            Button(l.forget, role: .destructive) {
                ui.forgetting?.forget(note: l.forgetting)
                ui.forgetting = nil
            }
        } message: {
            Text(l.t("Агент остановится, переписка, история правок и строки в history.jsonl удалятся. Вернуть нельзя. Во вкладке откроется чистая сессия.",
                     "The agent stops, and the transcript, its file history and its lines in history.jsonl are deleted. This can't be undone. A clean session opens in the tab."))
        }
        .sheet(isPresented: Binding(get: { workspace.pendingRestore != nil },
                                    set: { if !$0, let pending = workspace.pendingRestore { workspace.finishRestore([], skipped: pending.specs) } })) {
            if let pending = workspace.pendingRestore { RestoreSheet(pending: pending) }
        }
        .alert(l.t("Сессия уже открыта в другом окне", "The session is already open in another window"),
               isPresented: Binding(get: { workspace.notice != nil }, set: { if !$0 { workspace.notice = nil } })) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(l.t("Она идет в iTerm2, Terminal или другом окне Agentmeister. Второй Claude на той же переписке перемешал бы ответы. Закрой ее там и открой здесь.",
                     "It runs in iTerm2, Terminal or another Agentmeister window. A second Claude on the same transcript would mix up the replies. Close it there and open it here."))
        }
        .onReceive(LiveSessions.shared.$list) { live in workspace.sync(with: live) }
        .onReceive(backend.$state) { state in
            if state.hostRun?.running == true { workspace.forgetDismissed("hostrun") }
        }
        // демо: состояние из файла приходит раньше, чем окно начинает следить за ready
        .onAppear {
            Workspace.openMainWindow = { [openWindow] in openWindow(id: "main") }
            // заметки Heads up берет команда agentmeister, ей состояние окна не нужно
            HeadsUpStore.shared.start()
            guard Demo.active, backend.ready else { return }
            workspace.restore(live: [], projects: backend.state.projects, sessions: backend.state.sessions)
            showDemoScene()
        }
        .onChange(of: backend.ready) {
            guard backend.ready else { return }
            // app-state не ответил совсем: состояние пустое, и списка сессий нет ни у кого
            workspace.restore(live: LiveSessions.shared.list, projects: backend.state.projects, sessions: backend.state.sessions,
                              unlisted: backend.lastError == nil ? backend.state.unlistedAgents : [.claude, .codex])
            if Demo.active {
                showDemoScene()
                return
            }
            // клик по уведомлению мог и запустить приложение: запрос ждет в focus.json
            workspace.takeFocusRequest(state: backend.state)
            // мастер один раз, при первом запуске, и снова, если он сам перезапустил приложение ради разрешений
            if !UserDefaults.standard.bool(forKey: "onboardingDone") || UserDefaults.standard.object(forKey: "onboardingResumeStep") != nil {
                ui.showOnboarding = true
            }
            // при первом запуске агенты ставит мастер, проверять их рано
            if !ui.showOnboarding {
                AgentUpdates.shared.start()
            }
        }
        // мастер закрылся: теперь часы проверки обновлений нужны, иначе первая сессия жила бы без них до перезапуска
        .onChange(of: ui.showOnboarding) { _, showing in
            if !showing { AgentUpdates.shared.start() }
        }
        .frame(minWidth: 900, minHeight: 560)
        .modifier(ReopenWindows())
        .onOpenURL { url in
            // agentmeister://browse от помощника BROWSER, agentmeister browse и open_browser. Без via маршрут вкладки,
            // из которой запрос. Подписки этой вкладки больше нет: не открывать
            if url.host() == "browse" {
                guard let request = BrowseRequest.parse(url) else { return }
                _ = request.open(tab: workspace.tabs.first { $0.id == request.tab }?.spec, proxy: backend.state.proxy)
                return
            }
            // agentmeister://onboarding?step=N открывает мастер первого запуска на шаге N (с нуля)
            if url.host() == "onboarding" {
                // открытый мастер ссылка только выводит вперед: шаг с идущей в нем командой она не переключает
                if !ui.showOnboarding {
                    let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "step" }?.value
                    ui.onboardingStep = max(0, Int(raw ?? "") ?? 0)
                    ui.showOnboarding = true
                }
                Workspace.bringMainWindowForward()
                return
            }
            // agentmeister://project?path=<папка> открывает экран проекта, в котором лежит эта папка
            if url.host() == "project" {
                if let raw = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "path" })?.value,
                   let project = backend.state.project(containing: (raw as NSString).expandingTildeInPath) {
                    ui.sessionPreview = nil
                    ui.projectScreen = project.path
                }
                Workspace.bringMainWindowForward()
                return
            }
            // agentmeister://mac?id=<id>&tab=<id> из клика по уведомлению другого Mac: окно переходит к нему
            if url.host() == "mac" {
                let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
                if let id = items?.first(where: { $0.name == "id" })?.value {
                    RemoteMacMode.shared.open(phoneId: id, tab: items?.first { $0.name == "tab" }?.value)
                }
                Workspace.bringMainWindowForward()
                return
            }
            // agentmeister://focus?tab=<id>&session=<id> из клика по уведомлению
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            guard url.host() == "focus", let tab = query?.first(where: { $0.name == "tab" })?.value else { return }
            if !workspace.restoredTabs || workspace.pendingRestore != nil {
                // приложение только что запустилось по ссылке: вкладок еще нет, запрос заберем из focus.json
                Workspace.bringMainWindowForward()
                return
            }
            workspace.focusFromURL(tab: tab, session: query?.first(where: { $0.name == "session" })?.value, state: backend.state)
        }
        .onChange(of: remoteMac.active) { _, remote in
            workspace.writeFront(active: NSApp.isActive)
            if !remote { workspace.current?.rang = false }
        }
        // экран или лист этого Mac открыли из строки меню, библиотеки или по ссылке
        .onChange(of: [ui.projectScreen, ui.sessionPreview, ui.showNewSession ? "new" : nil, ui.showParallel ? "parallel" : nil,
                       ui.showNewTab ? "tab" : nil]) { _, local in
            if local.contains(where: { $0 != nil }) { remoteMac.leave() }
        }
        .onChange(of: workspace.selected) {
            workspace.writeFront(active: NSApp.isActive)
            ui.projectScreen = nil
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            workspace.writeFront(active: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didResignActiveNotification)) { _ in
            workspace.writeFront(active: false)
        }
    }

}

/// Поле "Поиск ⌘K" в тулбаре. Открывает палитру команд, где ищутся вкладки, сессии и действия.
struct SearchCapsule: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var ui: UIState
    @ObservedObject private var shortcuts = ShortcutStore.shared
    /// Только сочетание клавиш: место в заголовке занято названием вкладки.
    var compact = false
    var l: L { L(lang) }

    var body: some View {
        let key = shortcuts.label(.palette)
        Button {
            ui.showPalette = true
        } label: {
            HStack(spacing: compact ? 6 : 8) {
                Image(systemName: "magnifyingglass").font(.system(size: 13))
                if compact {
                    if !key.isEmpty { Text(key).fixedSize() }
                } else {
                    Text(key.isEmpty ? l.t("Поиск", "Search") : l.t("Поиск", "Search") + "   " + key)
                    Spacer(minLength: 0)
                }
            }
            .foregroundStyle(Ink.muted)
            .padding(.horizontal, compact ? 11 : 14)
            .frame(minWidth: compact ? nil : 120, idealWidth: compact ? nil : 240, maxWidth: compact ? nil : 240, minHeight: 34, maxHeight: 34)
            .contentShape(Capsule())
        }
        .buttonStyle(.hoverCapsule())
        .glassEffect(.regular.interactive(), in: .capsule)
        .accessibilityLabel(l.t("Поиск по сессиям", "Search sessions"))
        .shortcutHelp(l.t("Палитра команд", "Command palette"), .palette)
    }
}

/// Значок proxy в тулбаре: бирюзовая стеклянная капсула со страной и протоколом выхода, "KZ · vless".
struct ProxyBadge: View {
    @EnvironmentObject var backend: Backend
    @State private var showDetails = false
    var l: L { L(backend.state.lang) }

    var body: some View {
        let proxy = backend.state.proxy
        let text: String
        let live: Bool
        if proxy == nil && backend.lastError != nil {
            text = l.t("нет данных", "no data")
            live = false
        } else if proxy?.configured != true {
            text = l.proxyOff
            live = false
        } else if proxy?.running == true {
            text = [proxy?.exit, proxy?.protocol].compactMap { $0 }.joined(separator: " · ")
            live = true
        } else {
            text = l.proxyIdle
            live = false
        }
        return Button {
            showDetails.toggle()
        } label: {
            HStack(spacing: 7) {
                Image(systemName: "shield").font(.system(size: 12, weight: .medium))
                Text(text.isEmpty ? "proxy" : text).fontWeight(.medium)
            }
            .foregroundStyle(live ? Ink.teal : Ink.muted)
            .padding(.horizontal, 14)
            .frame(height: 34)
            .contentShape(Capsule())
        }
        .buttonStyle(.hoverCapsule())
        .glassEffect(live ? .regular.tint(Ink.tealDot.opacity(0.22)).interactive() : .regular.interactive(), in: .capsule)
        .help(backend.lastError ?? [proxy?.node, proxy?.ip].compactMap { $0 }.joined(separator: " · "))
        .popover(isPresented: $showDetails, arrowEdge: .bottom) {
            ProxyPopover()
        }
    }
}

/// Всплывающее окно у значка proxy: выход, сервер, сколько сессий идет через proxy, действия и ссылка на настройки.
struct ProxyPopover: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState

    var l: L { L(backend.state.lang) }

    var body: some View {
        let p = backend.state.proxy
        let agents = workspace.tabs.filter { $0.spec.utility == nil }
        let proxied = agents.filter(\.spec.proxied).count
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                Text(p?.exit ?? "—").font(.system(size: 26, weight: .semibold))
                VStack(alignment: .leading, spacing: 2) {
                    Text(p?.running == true ? l.t("mihomo работает", "mihomo running")
                         : p?.configured == true ? l.t("mihomo ждет сессию", "mihomo waits for a session") : l.proxyOff)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(p?.running == true ? Ink.teal : Ink.muted)
                    Text([p?.protocol, p?.ip].compactMap { $0 }.joined(separator: " · "))
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.muted)
                }
                Spacer()
            }
            if let node = p?.node, !node.isEmpty {
                Text(node).font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(1).truncationMode(.middle)
            }
            Text(l.t("Через proxy \(proxied) из \(agents.count) вкладок, новые сессии ",
                     "\(proxied) of \(agents.count) tabs via proxy, new sessions ")
                 + ((p?.defaultRoute ?? "proxy") == "direct" ? l.t("напрямую", "go direct") : l.t("через proxy", "via proxy")))
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
            if p?.configured == true {
                ProxyActions(columns: 1) { backend.refresh() }
            }
            HStack {
                // браузер через proxy и без сессий: окно само поднимет mihomo и подержит его, пока открыто
                if p?.configured == true {
                    Button(l.t("Браузер через proxy…", "Proxy browser…")) { ui.showBrowser = true }
                        .buttonStyle(.textLink)
                }
                Spacer()
                SettingsLink {
                    Text(l.t("Настройки proxy", "Proxy settings"))
                }
                .buttonStyle(.textLink)
                .simultaneousGesture(TapGesture().onEnded { UserDefaults.standard.set("proxy", forKey: "settingsSection") })
            }
        }
        .padding(16)
        .frame(width: 320)
    }
}

// MARK: - Боковая панель
