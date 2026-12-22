import AppKit
import Combine
import SwiftTerm
import SwiftUI
import UniformTypeIdentifiers

/// В SwiftTerm тоже есть тип Color, а в интерфейсе нужен цвет SwiftUI
typealias Color = SwiftUI.Color

/// Что открыто в окне помимо вкладок: лист новой сессии и панель сессии. Меню приложения тоже меняет это.
@MainActor
final class UIState: ObservableObject {
    @Published var showNewSession = false
    @Published var showPalette = false
    @Published var showOnboarding = false
    /// С какого шага открыть мастер первого запуска (agentmeister://onboarding?step=N, перезапуск ради разрешений).
    @Published var onboardingStep = 0
    @Published var showInspector = UserDefaults.standard.object(forKey: "layout.showInspector") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showInspector, forKey: "layout.showInspector") }
    }
    /// Проекты свернуты в рельсу.
    @Published var sidebarCollapsed = UserDefaults.standard.bool(forKey: "layout.sidebarCollapsed") {
        didSet { UserDefaults.standard.set(sidebarCollapsed, forKey: "layout.sidebarCollapsed") }
    }
    @Published var newSessionProject: String?
    /// Агент, с которым откроется лист New session, вместо агента по умолчанию: Ori Code, когда запуск в один
    /// клик пришел без модели. Лист сбрасывает его, когда открылся.
    @Published var newSessionAgent: LaunchSpec.Agent?
    /// Набранное в листах New session и параллельной задачи, пока вкладка с ним не открылась: Esc закрывает лист, а
    /// запрос и картинки ждут следующего открытия.
    var newSessionDraft = SheetDraft()
    var parallelDraft = SheetDraft()
    /// Лист ⌘T: агент и маршрут новой вкладки в проекте текущей.
    @Published var showNewTab = false
    /// Запуск в один клик, для которого лист ⌘T спрашивает маршрут (режим "спрашивать каждый раз").
    /// Пока он задан, лист открывает его, а не вкладку в проекте текущей.
    @Published var pendingLaunch: LaunchSpec?
    /// Для pendingLaunch просили выбрать маршрут явно: лист покажет все маршруты, а не только «спрашивать каждый раз».
    var choosingRoute = false
    /// Лист ⌘⇧B: новое окно браузера через proxy без ссылки.
    @Published var showBrowser = false
    /// Лист параллельной задачи: Claude Code в своей ветке и worktree, проект из newSessionProject.
    @Published var showParallel = false
    /// ⌘⇧T, пока открыт экран проекта или лист с полем запроса: поля с кнопкой перевода переводят свой текст.
    @Published var translateComposer = 0
    var composerShown: Bool { projectScreen != nil || showNewSession || showParallel }
    /// Путь проекта, чей экран открыт вместо терминала. Nil, когда видны вкладки.
    /// Экран проекта и превью сессии взаимоисключающие, а projectScreen = nil везде значит "вернуться к вкладкам",
    /// поэтому это убирает и превью.
    @Published var projectScreen: String? {
        didSet {
            guard !switching, sessionPreview != nil else { return }
            switching = true
            sessionPreview = nil
            switching = false
        }
    }
    /// Сессия, чье превью открыто вместо терминала: клик по закрытой сессии в боковом меню.
    @Published var sessionPreview: String? {
        didSet {
            guard !switching, sessionPreview != nil, projectScreen != nil else { return }
            switching = true
            projectScreen = nil
            switching = false
        }
    }
    private var switching = false
    /// Вместо вкладок открыт экран проекта или превью сессии.
    var screenOpen: Bool { projectScreen != nil || sessionPreview != nil }
    /// Главное окно сейчас впереди. Команды вкладок (⌘W, ⌘R) работают только тогда.
    @Published var mainKey = true
    /// Вкладка, сессию которой просят забыть. Пока не nil, окно спрашивает подтверждение.
    @Published var forgetting: TerminalTab?
    /// Вкладка, сессию которой переименовывают.
    @Published var renaming: TerminalTab?
    /// Вкладка, которую просят перезапустить без proxy. Пока не nil, окно перечисляет риски и ждет подтверждения.
    @Published var confirmingDirect: TerminalTab?
    /// Вкладка, где Remote Control переключили, а вписать /remote-control в идущую сессию было нельзя. Пока не nil,
    /// окно спрашивает, перезапустить ли сессию сейчас. Включить или выключить, видно по spec.remoteControl.
    @Published var confirmingRemote: TerminalTab?
    /// Агент, в которого входят через диалог входа из баннера вкладки. Лист висит на окне, а не на баннере:
    /// баннер пропадает, как только вход прошел, а диалог должен показать "Вход выполнен".
    @Published var signingIn: LaunchSpec.Agent?
}

/// Черновик листа: текст и картинки к нему.
struct SheetDraft: Equatable {
    var text = ""
    var images: [URL] = []

    /// Картинки, которых на диске уже нет (временные из буфера), в лист не возвращаются.
    func existing(_ exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> SheetDraft {
        SheetDraft(text: text, images: images.filter { exists($0.path) })
    }
}

func tilde(_ path: String) -> String {
    let home = NSHomeDirectory()
    return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
}


// MARK: - Окно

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
                let spec = workspace.tabs.first { $0.id == request.tab }?.spec
                let proxy = backend.state.proxy
                guard let route = request.resolve(tabProxied: spec?.proxied == true, tabVia: spec?.subscription, proxy: proxy) else { return }
                // открытый диалог входа забирает страницу себе, где бы ни открывались остальные
                if request.auto, let page = request.url, ProxyBrowser.shared.offer(page) { return }
                let chrome = request.inChrome(linkPlace: BrowserSettings.linkPlace, signIn: spec?.signIn == true || spec?.signInDialog == true)
                BrowserLauncher.open(request.url, chrome: chrome, route: route, proxy: proxy)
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

struct Sidebar: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var liveSessions = LiveSessions.shared
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @State private var expanded: Set<String> = []
    /// Проект, который сейчас тащат. Тащить можно только проект с вкладками.
    @State private var dragging: String?
    @AppStorage("layout.projectsOpen") private var projectsOpen = true

    var l: L { L(backend.state.lang) }

    var body: some View {
        // список проектов во всю высоту карточки, шапка и режимы лежат поверх него барами: строки уходят под них
        // и размываются краевым эффектом, а у режимов свой стеклянный фон
        Group {
            if projectsOpen {
                projectList
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else {
                Color.clear
            }
        }
        // без .clipped(): обрезка по краю шапки убирала строки из-под нее, и размывать там было нечего
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // флаг хранится в UserDefaults, и withAnimation у заголовка до него не доходит: анимация по значению
        .animation(.snappy(duration: 0.28), value: projectsOpen)
        .safeAreaBar(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                // место под светофор, кнопка свертывания теперь в шапке средней карточки
                Color.clear
                    .frame(height: 40)
                    .frame(maxWidth: .infinity)
                    .background(WindowDragArea())
                MacSwitcher().padding(.horizontal, 10).padding(.bottom, 8)
                HStack(spacing: 6) {
                    CollapsibleHeader(title: l.projects, open: $projectsOpen, summary: openSummary, alwaysShowSummary: true)
                    Button(action: backend.refreshProjects) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Ink.muted)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.hover(6))
                    .help(l.t("Обновить проекты", "Refresh projects"))
                    .accessibilityLabel(l.t("Обновить проекты", "Refresh projects"))
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 4)
            }
            // строки под светофором и заголовком размыты
            .blurBar(edge: .top)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { SidebarFooter() }
        .onAppear { expandOpenProjects() }
        .onChange(of: workspace.selected) { expandOpenProjects() }
    }

    /// "3 open, 1 waiting": вкладки этого окна и сессии из реестра Claude Code, открытые где угодно, в iTerm2
    /// тоже. Реестр знает и наши вкладки, поэтому вкладка с известной сессией считается один раз.
    /// В раскрытой группе ноль не показываем.
    private var openSummary: String {
        let (tabs, others) = workspace.openSessions()
        let open = tabs.count + others.count
        let waiting = tabs.filter { $0.status == "waiting" }.count + others.filter { $0.status == "waiting" }.count
        if open == 0 && projectsOpen { return "" }
        var text = l.t("открыто \(open)", "\(open) open")
        if waiting > 0 { text += l.t(waiting == 1 ? ", ждет 1" : ", ждут \(waiting)", ", \(waiting) waiting") }
        return text
    }

    /// Список проектов на ScrollView, а не на List: List на Mac построен на NSTableView, и на macOS 26.6 его строки
    /// уходили в бесконечный пересчет ограничений (NSTableCellView setFrameSize -> NSHostingView setNeedsUpdate),
    /// AppKit бросал исключение и приложение падало при запуске. Рельса на ScrollView при этом работала.
    private var projectList: some View {
        // порядок проектов считается один раз за перерисовку: он нужен и списку, и анимации перестановки
        let projects = workspace.sidebarProjects(backend.state)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(projects) { project in
                    let sessions = backend.state.sessions(in: project).prefix(6)
                    VStack(alignment: .leading, spacing: 2) {
                        ProjectRow(project: project, disclosure: sessions.isEmpty ? nil : binding(for: project))
                        if !sessions.isEmpty && expanded.contains(project.path) {
                            ForEach(sessions) { session in
                                // точка статуса сессии под иконкой проекта, как было в List
                                SessionRow(session: session, project: project)
                                    .padding(.leading, 26)
                            }
                        }
                    }
                    // двигаются только проекты с вкладками: порядок повторяет полосу вкладок
                    .onDrag {
                        ReorderDrop.began = Date()
                        dragging = workspace.hasTabs(in: project, state: backend.state) ? project.path : nil
                        return NSItemProvider(object: project.path as NSString)
                    }
                    .onDrop(of: [.text], delegate: ReorderDrop(target: project.path, dragging: $dragging) { from, to in
                        workspace.moveProject(from, to: to, state: backend.state)
                    })
                }
                if let error = backend.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Ink.amber)
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.top, 8)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .animation(.snappy, value: projects.map(\.path))
        }
        .scrollIndicators(.automatic)
    }

    private func binding(for project: AppState.Project) -> Binding<Bool> {
        Binding(get: { expanded.contains(project.path) },
                set: { if $0 { expanded.insert(project.path) } else { expanded.remove(project.path) } })
    }

    private func expandOpenProjects() {
        // продолжение открывается в папке сессии, это бывает подпапка проекта
        if let path = workspace.current?.spec.projectPath { expanded.insert(backend.state.project(containing: path)?.path ?? path) }
    }
}

/// Режимы в боковой панели сеткой в две колонки: переключают их редко, а место нужно проектам.
struct ModeGrid<Tile: View>: View {
    let keys: [String]
    @ViewBuilder let tile: (String) -> Tile

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 2), spacing: 4) {
            ForEach(keys, id: \.self) { tile($0) }
        }
    }
}

/// Режим в сетке: точка состояния и имя, описание в подсказке. Нажимается вся плитка.
struct ModeTile: View {
    let name: String
    let on: Bool
    let hint: String
    let l: L
    /// Включен, но работать не может: переводу не дали ключ.
    var warning = false
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 7) {
                Circle()
                    .fill(dot)
                    .frame(width: 7, height: 7)
                Text(name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(on ? Ink.modeOn : Ink.text2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 9).fill(on ? Ink.modeOnBg : Ink.modeOffBg))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(on ? Ink.modeOnBorder : Ink.modeOffBorder))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(9, .overlay))
        .help(tooltip)
        .accessibilityLabel("\(name), \(hint)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var dot: Color {
        guard on else { return Ink.dotOff }
        return warning ? Ink.amberDot : Color.accentColor
    }

    private var tooltip: String {
        let state = on ? l.t("Включен, клик выключает", "On, click to turn off") : l.t("Выключен, клик включает", "Off, click to turn on")
        return [l.modeTitle(name), hint, state].joined(separator: "\n")
    }
}

/// Строка под режимами: значок, текст и стрелка, нажимается целиком.
struct FooterRow<Content: View>: View {
    var arrow = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 8) {
            content()
            Spacer(minLength: 4)
            if arrow { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.faint) }
        }
        .font(.system(size: 12))
        .foregroundStyle(Ink.muted)
        .lineLimit(1)
        .padding(.horizontal, 6)
        .frame(height: 28)
        .contentShape(Rectangle())
    }
}

/// Низ боковой панели: режимы капсулами и состояние host-run.
struct SidebarFooter: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var updates = Updates.shared
    /// Список режимов проявляется после того, как встал на место.
    @State private var listShown = false
    @AppStorage("layout.modesOpen") private var modesOpen = true

    var l: L { L(backend.state.lang) }

    private func footerRow<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> some View { FooterRow(content: content) }

    /// То же описание для узкой панели проектов (RailStatusButton).
    /// translateKey: есть ли ключ перевода на том Mac, чьи это режимы.
    static func hint(_ key: String, _ l: L, translateKey: Bool? = nil) -> String {
        switch key {
        case "humanize": return l.t("текст без примет ИИ", "writing without AI tells")
        case "translate":
            let key = ShortcutStore.shared.label(.translateInput)
            return translateKey ?? TranslateKey.saved ? l.t("\(key) переводит ввод", "\(key) translates the input") : l.t("\(key), нет ключа", "\(key), no key")
        case "guard": return l.t("спросит об опасном", "asks if it looks risky")
        case "notify": return l.t("скажет, что агент ждет", "pings when an agent waits")
        case "buildlog": return l.t("выжимка длинных сборок", "digest of long builds")
        case "lid": return l.t("не уснет под крышкой", "awake with the lid closed")
        default: return ""
        }
    }

    /// Порядок из макета. Режимы, которых нет в ответе app-state, не показываются.
    static let order = ["humanize", "translate", "guard", "notify", "buildlog", "lid"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CollapsibleHeader(title: l.modes, open: $modesOpen,
                              summary: Self.order.filter { backend.state.modes[$0] == true }.joined(separator: " · "),
                              animated: false)
            if modesOpen {
            ModeGrid(keys: Self.order.filter { backend.state.modes[$0] != nil }) { key in
                let on = backend.state.modes[key] ?? false
                ModeTile(name: key, on: on, hint: Self.hint(key, l), l: l, warning: key == "translate" && !TranslateKey.saved) { backend.setMode(key, on: !on) }
            }
            // проявляется сам, раскладка вокруг меняется сразу (см. transaction ниже)
            .opacity(listShown ? 1 : 0)
            .onAppear { withAnimation(.easeOut(duration: 0.18)) { listShown = true } }
            .onDisappear { listShown = false }
            }
            VStack(spacing: 0) {
                if let h = backend.state.hostRun {
                    // вся строка ведет в настройки host-run со списком команд
                    SettingsLink {
                        footerRow {
                            GlowDot(color: h.dot)
                            Text(h.running ? h.status(l) + " · " + l.commands(h.commands) : h.status(l))
                        }
                    }
                    .buttonStyle(.hover(8, .overlay))
                    .simultaneousGesture(TapGesture().onEnded { UserDefaults.standard.set("proxy", forKey: "settingsSection") })
                    .help(l.t("Настройки host-run и список команд", "host-run settings and its command list"))
                }
                // в демо Sparkle не запущен, строка обновлений там все равно видна для снимка
                if updates.available || Demo.active {
                    if let version = updates.ready {
                        Button { updates.installNow() } label: {
                            footerRow {
                                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                                Text(l.t("Перезапустить и обновить до \(version)", "Restart to update to \(version)"))
                            }
                        }
                        .buttonStyle(.hover(8, .overlay))
                    } else {
                        Button { updates.check() } label: {
                            footerRow {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text(l.t("Проверить обновления…", "Check for Updates…"))
                            }
                        }
                        .buttonStyle(.hover(8, .overlay))
                    }
                }
            }
            .padding(.top, 2)
            .padding(.horizontal, -6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // блок живет в нижней полосе боковой панели: ее высота меняется сразу, без анимации. Если анимировать
        // раскладку внутри, строки host-run и обновлений сначала налезали на режимы, а в конце прыгали
        .transaction(value: modesOpen) { $0.animation = nil }
        .task {
            // демо modes-toggle: режимы сами сворачиваются и разворачиваются, чтобы записать анимацию
            guard Demo.active && Demo.scene == "modes-toggle" else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                modesOpen.toggle()
            }
        }
        .padding(12)
        // жидкое стекло: проекты, уехавшие под режимы, просвечивают размытыми
        .glassEffect(.regular, in: .windowCard)
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }
}

/// Заголовок группы в боковой панели: имя, стрелка, справа сводка, пока группа свернута. Клик сворачивает.
struct CollapsibleHeader: View {
    let title: String
    @Binding var open: Bool
    var summary = ""
    /// Сводка и в раскрытой группе: у проектов она говорит то, чего не видно в списке, сколько сессий открыто.
    var alwaysShowSummary = false
    /// false для групп в нижней полосе панели: ее высота меняется без анимации, и анимация внутри дергалась.
    var animated = true

    var body: some View {
        Button {
            if animated {
                withAnimation(.snappy(duration: 0.2)) { open.toggle() }
            } else {
                open.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                SectionCaption(text: title)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Ink.faint)
                    .rotationEffect(.degrees(open ? 90 : 0))
                Spacer()
                if (!open || alwaysShowSummary) && !summary.isEmpty {
                    Text(summary).font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(1)
                }
            }
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(open ? "expanded" : "collapsed")
    }
}

/// Раскладка в строку с переносом, как flex-wrap в макете.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(width: bounds.width, subviews: subviews)
        for row in rows {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row { var items: [Int] = []; var y: CGFloat = 0; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (index, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            if !row.items.isEmpty && row.width + spacing + size.width > width {
                rows.append(row)
                row = Row(y: row.y + row.height + spacing)
            }
            row.width += (row.items.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.items.append(index)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

struct ProjectRow: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var liveSessions = LiveSessions.shared
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let project: AppState.Project
    /// Раскрыты ли сессии проекта. Nil у проекта без сессий: стрелки нет, но место под нее остается.
    var disclosure: Binding<Bool>? = nil
    @State private var hover = false

    var l: L { L(backend.state.lang) }

    var body: some View {
        // вкладки этого окна и сессии в других окнах, без двойного счета
        let (tabs, others) = workspace.openSessions(in: project, state: backend.state)
        let count = tabs.count + others.count
        let statuses = tabs.map(\.status) + others.map(\.status)
        let waiting = statuses.contains("waiting")
        // как на свернутой рельсе: ждет ответа важнее, чем работает
        let status = waiting ? "waiting" : statuses.contains("busy") ? "busy" : nil
        HStack(spacing: 8) {
            // клик открывает экран проекта, повторный клик закрывает его. Жест висит на всем, кроме "+":
            // simultaneousGesture на всей строке срабатывал и вместе с кнопкой новой сессии
            HStack(spacing: 6) {
                Group {
                    if let disclosure {
                        Button { withAnimation(.snappy(duration: 0.2)) { disclosure.wrappedValue.toggle() } } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Ink.faint)
                                .rotationEffect(.degrees(disclosure.wrappedValue ? 90 : 0))
                                .frame(width: 12, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        // VoiceOver слышит этот шеврон у каждого проекта: имя проекта и состояние в подписи
                        .accessibilityLabel(l.t("Сессии \(project.name)", "\(project.name) sessions"))
                        .accessibilityValue(disclosure.wrappedValue ? l.t("развернуто", "expanded") : l.t("свернуто", "collapsed"))
                        .accessibilityHint(disclosure.wrappedValue ? l.t("Свернуть сессии", "Collapse sessions")
                                                                   : l.t("Показать сессии", "Show sessions"))
                    } else {
                        Color.clear.frame(width: 12, height: 22)
                    }
                }
                ProjectIconView(path: project.path, size: 18)
                    .overlay(alignment: .bottomTrailing) {
                        if count > 0 {
                            SessionDot(status: status, size: 7)
                                .padding(1.5)
                                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                                .offset(x: 3, y: 3)
                        }
                    }
                Text(project.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Spacer()
                if !hover && count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11))
                        .foregroundStyle(waiting ? Ink.amber : Ink.faint)
                }
            }
            .frame(minHeight: 28)
            .padding(.leading, 4)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { ui.projectScreen = ui.projectScreen == project.path ? nil : project.path })
            if hover {
                Menu {
                    ProjectLaunchActions(project: project)
                } label: {
                    Image(systemName: "plus").frame(width: 22, height: 22)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.hover(6))
                .help(l.newSession)
                .accessibilityLabel(l.newSession)
            }
        }
        .frame(minHeight: 28)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        // выбранный проект на подложке, под курсором легкая подсветка; развернутый проект без своей подложки
        .background {
            if ui.projectScreen == project.path {
                RoundedRectangle(cornerRadius: 10).fill(Ink.selection)
            } else if hover {
                RoundedRectangle(cornerRadius: 10).fill(Ink.hover)
            }
        }
        .contextMenu {
            Button(l.newSession) {
                workspace.launch(LaunchSpec.quick(project, state: backend.state), state: backend.state, ui: ui)
            }
            Button(l.t("Новая сессия…", "New session…")) {
                ui.newSessionProject = project.path
                ui.showNewSession = true
            }
            if let last = backend.state.sessions(in: project).first {
                Button(l.resumeLast) {
                    workspace.launch(LaunchSpec.resume(last, project: project, state: backend.state), state: backend.state, ui: ui)
                }
            }
            Button(l.t("Обзор проекта", "Project overview")) { ui.projectScreen = project.path }
            Button(l.openTerminalHere) {
                workspace.launchTerminal(name: project.name, path: project.path, state: backend.state, ui: ui)
            }
            Divider()
            Button(l.t("Показать в Finder", "Show in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.path)])
            }
        }
    }
}

struct SessionRow: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var liveSessions = LiveSessions.shared
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let session: AppState.Session
    let project: AppState.Project
    @State private var hover = false

    var l: L { L(backend.state.lang) }

    var body: some View {
        let tab = workspace.tabs.first { $0.sessionId == session.id && $0.running }
        let live = liveSessions.list.first { $0.sessionId == session.id }
        let status = tab?.status ?? live?.status
        // пока открыт экран проекта, выделен он, а не вкладка
        let current = ui.sessionPreview == session.id
            || (tab != nil && tab?.id == workspace.selected && !ui.screenOpen)
        Button {
            // открытая во вкладке сессия сразу переключает на вкладку, закрытая сначала показывает превью
            if tab != nil {
                ui.projectScreen = nil
                workspace.launch(LaunchSpec.resume(session, project: project, state: backend.state), state: backend.state, ui: ui)
            } else {
                ui.sessionPreview = ui.sessionPreview == session.id ? nil : session.id
            }
        } label: {
            HStack(spacing: 8) {
                SessionDot(status: status, open: status != nil || tab != nil, size: 7)
                AgentBadge(agent: session.kind == .codex ? .codex : .claude, size: 14)
                Text(session.title.isEmpty ? l.untitled : session.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(current ? Ink.strong : Ink.text2)
                Spacer(minLength: 4)
                if live != nil && tab == nil {
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.caption)
                        .foregroundStyle(Ink.faint)
                }
                Text(status.map { l.shortStatus($0) } ?? l.ago(session.mtime))
                    .font(.system(size: 11))
                    .foregroundStyle(status == "waiting" ? Ink.amber : Ink.faint)
            }
            .frame(minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .onHover { hover = $0 }
        .background {
            if current {
                RoundedRectangle(cornerRadius: 10).fill(Ink.selection)
            } else if hover {
                RoundedRectangle(cornerRadius: 10).fill(Ink.hover)
            }
        }
        .contextMenu {
            Button(l.resume) {
                ui.projectScreen = nil
                workspace.launch(LaunchSpec.resume(session, project: project, state: backend.state), state: backend.state, ui: ui)
            }
            if backend.state.proxy?.configured == true, tab == nil {
                Button(l.t("Продолжить с другим маршрутом…", "Resume on another route…")) {
                    ui.projectScreen = nil
                    workspace.launch(LaunchSpec.resume(session, project: project, state: backend.state), state: backend.state,
                                     ui: ui, choose: true)
                }
            }
            Button(l.t("Показать переписку", "Show the conversation")) { ui.sessionPreview = session.id }
        }
        .help(live != nil && tab == nil
              ? l.t("Открыта в другом окне", "Open in another window")
              : tab != nil ? l.t("Перейти к вкладке", "Go to the tab")
              : l.t("Показать переписку, продолжить оттуда", "Show the conversation and resume from there"))
    }
}

// MARK: - Вкладки и терминал

struct DetailView: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var workspace: Workspace

    var l: L { L(lang) }

    @EnvironmentObject var ui: UIState

    var body: some View {
        if let path = ui.projectScreen {
            ProjectView(path: path)
        } else if let id = ui.sessionPreview {
            SessionPreviewScreen(id: id)
        } else if workspace.tabs.isEmpty {
            ContentUnavailableView {
                Label(l.noTabs, systemImage: "terminal")
            } description: {
                Text(l.noTabsHint(ShortcutStore.shared.label(.newSession)))
            } actions: {
                if !workspace.previousTabs.isEmpty { PreviousTabsRow() }
            }
        } else {
            VStack(spacing: 10) {
                TabStrip()
                if let tab = workspace.current {
                    let root = workspace.root(of: tab)
                    let subtasks = workspace.subtasks(of: root)
                    SubtaskRowHost(root: root, subtasks: subtasks)
                    TabAlert(tab: tab)
                        .id(tab.id)
                }
                TerminalHost(tab: workspace.current)
                    .clipShape(.windowCard)
                    .overlay {
                        if let tab = workspace.current, tab.spec.claudeSession || tab.spec.codexSession {
                            StickyPromptBar(tab: tab).clipShape(.windowCard)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let tab = workspace.current { TerminalFindOverlay(tab: tab) }
                    }
                    .overlay {
                    }
                    .overlay {
                        if let tab = workspace.current { InputTranslationOverlay(tab: tab).clipShape(.windowCard) }
                    }

                    .overlay {
                        if let tab = workspace.current { TranslateKeyCard(tab: tab).clipShape(.windowCard) }
                    }
            }
        }
    }
}

/// Превью закрытой сессии вместо терминала. Продолжить открывает ее во вкладке, Esc и ⌘W возвращают к вкладкам.
struct SessionPreviewScreen: View {
    @EnvironmentObject var ui: UIState
    let id: String

    var body: some View {
        SessionDetail(id: id, onOpened: { ui.sessionPreview = nil }, onDeleted: { ui.sessionPreview = nil })
            .id(id)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.regularMaterial))
            .clipShape(.windowCard)
            .background {
                Button("") { ui.sessionPreview = nil }
                    .keyboardShortcut(.cancelAction)
                    .hidden()
                    .accessibilityHidden(true)
            }
    }
}

/// Меню "+" в полосе вкладок и у проекта в боковой панели: Claude Code, Codex и терминал по маршруту по умолчанию
/// из настроек proxy. Пока зажат ⌥, те же пункты открывают другим маршрутом. Без настроенного proxy только напрямую.
private struct ProjectLaunchActions: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    let project: AppState.Project?

    var body: some View {
        let l = L(backend.state.lang)
        let state = backend.state
        let proxyReady = state.proxy?.configured == true
        // у каждого агента и терминала свой маршрут по умолчанию: он написан после названия
        let routes = AskRoute.options(state, l)
        Section(l.t("Новая вкладка", "New tab")) {
            ForEach(state.availableAgents.map { Optional($0) } + [nil], id: \.self) { agent in
                let target = agent.map(RouteTarget.init) ?? .terminal
                let title = agent?.name ?? l.t("Терминал", "Terminal")
                let direct = state.routeDirect(target)
                if !proxyReady {
                    Button { openNew(agent, direct: true) } label: { label(title, agent) }
                } else if state.askRoute(target) {
                    // "спрашивать каждый раз": подменю с маршрутами, по очереди, подписки, напрямую
                    Menu {
                        ForEach(Array(routes.enumerated()), id: \.offset) { i, route in
                            if i == routes.count - 1 || i == 1 && routes.count > 2 { Divider() }
                            Button(route.1) { openNew(agent, route: route.0) }
                        }
                    } label: { label(title, agent) }
                } else {
                    let via = direct ? l.t("напрямую", "direct")
                        : state.defaultSubscription(target) ?? l.t("через proxy", "via proxy")
                    Button { openNew(agent, direct: direct) } label: { label(title + " · " + via, agent) }
                        .modifierKeyAlternate(.option) {
                            Button { openNew(agent, direct: !direct) } label: {
                                label(title + " · " + (direct ? l.t("через proxy", "via proxy") : l.t("напрямую", "direct")), agent)
                            }
                        }
                }
            }
        }
        if proxyReady {
            Divider()
            // Подсказка без запасной версии и длиннее любого пункта с ⌥: NSMenu расширяется под пункт, который
            // появился при зажатом ⌥, и после отпускания уже не сужается. Так ширина известна с открытия
            Button(l.t("Удерживайте ⌥, чтобы открыть другим маршрутом: через proxy или напрямую",
                       "Hold ⌥ to open with the other route: through the proxy or direct")) {}
                .disabled(true)
        }
    }

    private func label(_ title: String, _ agent: LaunchSpec.Agent?) -> some View {
        Label {
            Text(title)
        } icon: {
            if let icon = AgentIcons.menuIcon(agent) {
                Image(nsImage: icon)
            } else {
                Image(systemName: agent == nil ? "terminal" : agent == .codex ? "hexagon" : agent == .agy ? "airplane" : agent == .ori ? "circle.hexagongrid" : "sparkle")
            }
        }
    }

    /// Маршрут из подменю режима "спрашивать": vps, vps:<имя> или direct.
    private func openNew(_ agent: LaunchSpec.Agent?, route: String?) {
        openNew(agent, direct: AskRoute.direct(route), subscription: AskRoute.subscription(route))
    }

    private func openNew(_ agent: LaunchSpec.Agent?, direct: Bool) {
        let target = agent.map(RouteTarget.init) ?? .terminal
        openNew(agent, direct: direct, subscription: direct ? nil : backend.state.defaultSubscription(target))
    }

    private func openNew(_ agent: LaunchSpec.Agent?, direct: Bool, subscription: String?) {
        guard let project else {
            ui.showNewSession = true
            return
        }
        let state = backend.state
        if let agent {
            var spec = LaunchSpec(projectName: project.name, projectPath: project.path, agent: agent,
                                  direct: direct, subscription: subscription)
            // Remote Control как в настройке на карточке Claude Code, так же, как в листе новой сессии и на экране проекта
            spec.remoteControl = agent == .claude && state.remoteControlDefault
            if spec.needsOriModel { return workspace.askOriModel(project: spec.projectPath, ui: ui) }
            workspace.open(spec)
        } else {
            workspace.openTerminal(name: project.name, path: project.path, direct: direct,
                                   state: state, subscription: subscription)
        }
    }
}

/// Полоса вкладок: одна стеклянная капсула, выбранная вкладка светлее, в конце "+". Когда вкладки не помещаются,
/// края ленты затухают, а по бокам стоят счетчики вкладок за краем. Счетчик открывает их список, желтая точка на
/// нем значит, что за краем вкладка ждет ответа.
struct TabStrip: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    /// Вкладка, которую сейчас тащат, и ее сдвиг от своего места в ряду. Вкладка едет под курсором сама, без
    /// системной копии: системный drag and drop отставал от курсора, после отпускания доигрывал анимацию и
    /// зависал, если вкладку бросали мимо полосы.
    @State private var dragged: UUID?
    /// Поднятая вкладка: стекло и тень. Снимается сразу при отпускании, а не вместе с возвратом на место,
    /// иначе тень отставала от вкладки.
    @State private var lifted: UUID?
    @State private var dragOffset: CGFloat = 0
    /// Сколько ряд уже сдвинул вкладку под курсором перестановками: вычитается из пути курсора.
    @State private var dragShift: CGFloat = 0
    /// Рамки вкладок в координатах полосы, без сдвига перетаскивания.
    @State private var frames: [UUID: CGRect] = [:]
    /// Левый край перетаскиваемой вкладки до последней перестановки. Пока рамка его не сменила, рамки старые,
    /// и новая перестановка по ним вернула бы вкладку назад.
    @State private var staleX: CGFloat?
    @State private var position = ScrollPosition(idType: UUID.self)
    @State private var scroll = StripScroll()
    /// Край, у которого открыт список скрытых вкладок.
    @State private var hiddenList: HorizontalEdge? = Demo.active && Demo.scene == "tabs-list" ? .trailing : nil

    var l: L { L(backend.state.lang) }

    private static let spacing: CGFloat = 2

    struct StripScroll: Equatable {
        var offset: CGFloat = 0
        var content: CGFloat = 0
        var width: CGFloat = 0
        var overflows: Bool { content > width + 1 }
        var left: Bool { offset > 1 }
        var right: Bool { offset + width < content - 1 }
        /// Вкладка видна целиком. Без рамки она только что открыта, ее место еще неизвестно.
        func shows(_ frame: CGRect?) -> Bool {
            guard let frame else { return false }
            return frame.minX >= offset - 1 && frame.maxX <= offset + width + 1
        }
    }

    /// Вкладки за краем ленты: больше половины вкладки не видно.
    private func hidden(_ edge: HorizontalEdge) -> [TerminalTab] {
        workspace.roots.filter { tab in
            guard let frame = frames[tab.id] else { return false }
            return edge == .leading ? frame.midX < scroll.offset : frame.midX > scroll.offset + scroll.width
        }
    }

    var body: some View {
        HStack(spacing: 2) {
            if scroll.overflows { hiddenCounter(.leading) }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Self.spacing) {
                    // подзадачи живут в своем ряду под агентом, здесь только агенты
                    let current = workspace.current.map { workspace.root(of: $0).id }
                    ForEach(workspace.roots) { tab in
                        let isDragged = tab.id == dragged
                        TabChip(tab: tab, selected: tab.id == current, lifted: tab.id == lifted)
                            .background(GeometryReader { proxy in
                                Color.clear.preference(key: TabFramesKey.self, value: [tab.id: proxy.frame(in: .named("tabstrip"))])
                            })
                            .background { DemoSubtasks(root: tab, selected: tab.id == current) }
                            .offset(x: isDragged ? dragOffset : 0)
                            .zIndex(isDragged ? 1 : 0)
                            // место под курсором вкладка меняет без анимации, иначе она уезжала бы из-под него
                            .transaction { if isDragged { $0.animation = nil } }
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 5, coordinateSpace: .named("tabstrip"))
                                    .onChanged { drag(tab.id, by: $0.translation.width) }
                                    .onEnded { _ in endDrag() }
                            )
                    }
                }
                .scrollTargetLayout()
                .coordinateSpace(name: "tabstrip")
                .onPreferenceChange(TabFramesKey.self) { frames = $0 }
            }
            .scrollPosition($position)
            // вкладку выбрали с клавиатуры, из палитры или по уведомлению, а она за краем: показать ее
            .onChange(of: workspace.selected) {
                guard dragged == nil, let root = workspace.current.map({ workspace.root(of: $0).id }), !scroll.shows(frames[root]) else { return }
                withAnimation(.easeOut(duration: 0.25)) { position.scrollTo(id: root, anchor: .center) }
            }
            .onScrollGeometryChange(for: StripScroll.self) { geo in
                StripScroll(offset: geo.contentOffset.x, content: geo.contentSize.width, width: geo.containerSize.width)
            } action: { _, now in
                scroll = now
            }
            // край затухает, только когда за ним есть вкладки
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                        .frame(width: scroll.left ? 40 : 0)
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: scroll.right ? 40 : 0)
                }
            }
            .animation(.easeOut(duration: 0.15), value: scroll.left)
            .animation(.easeOut(duration: 0.15), value: scroll.right)
            if scroll.overflows {
                hiddenCounter(.trailing)
                Rectangle().fill(Ink.hairline).frame(width: 1, height: 22).padding(.horizontal, 3)
            }
            // "+" спрашивает, что открыть в проекте текущей вкладки и как: через proxy (подписка по умолчанию) или
            // напрямую. Первым идет маршрут по умолчанию из настроек proxy. Без настроенного proxy только напрямую
            Menu {
                ProjectLaunchActions(project: currentProject)
                Divider()
                Button(l.t("Браузер через proxy…", "Proxy browser…")) { ui.showBrowser = true }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Ink.text2)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.hoverCircle())
            .fixedSize()
            .help(l.newTab)
            .accessibilityLabel(l.newTab)
        }
        .padding(4)
        // капсула вокруг капсул вкладок: радиус 22 + отступ 4, углы идут параллельно
        .glassEffect(.regular, in: Capsule())
    }

    /// Число вкладок за краем со стрелкой в его сторону. Клик открывает их список. Без скрытых вкладок у этого края
    /// счетчик остается бледной стрелкой, чтобы лента не меняла ширину при прокрутке.
    private func hiddenCounter(_ edge: HorizontalEdge) -> some View {
        let tabs = hidden(edge)
        let shown = Binding(get: { hiddenList == edge }, set: { if !$0 && hiddenList == edge { hiddenList = nil } })
        return Button { hiddenList = hiddenList == edge ? nil : edge } label: {
            // точка ожидания: статус вкладок меняется без перерисовки полосы, поэтому раз в 2 секунды
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                let waiting = tabs.contains { $0.status == "waiting" || $0.rang }
                HStack(spacing: 4) {
                    if edge == .leading { Image(systemName: "chevron.left").font(.system(size: 8, weight: .bold)) }
                    if waiting { Circle().fill(Ink.amberDot).frame(width: 6, height: 6) }
                    if !tabs.isEmpty { Text("\(tabs.count)").font(.system(size: 11, weight: .semibold).monospacedDigit()) }
                    if edge == .trailing { Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)) }
                }
                .foregroundStyle(Ink.text2)
                .padding(.horizontal, 8)
                .frame(minWidth: 30, minHeight: 26)
                .background(Capsule().fill(Ink.chip))
                .contentShape(Capsule())
            }
        }
        .buttonStyle(.hoverCapsule())
        .disabled(tabs.isEmpty)
        .opacity(tabs.isEmpty ? 0.35 : 1)
        .help(edge == .leading ? l.t("Вкладки слева за краем", "Tabs hidden on the left") : l.t("Вкладки справа за краем", "Tabs hidden on the right"))
        .accessibilityLabel(edge == .leading ? l.t("Вкладки слева за краем", "Tabs hidden on the left") : l.t("Вкладки справа за краем", "Tabs hidden on the right"))
        .popover(isPresented: shown, arrowEdge: .bottom) {
            HiddenTabsList(tabs: tabs) { tab in
                hiddenList = nil
                workspace.selected = tab.id
                tab.rang = false
                withAnimation(.easeOut(duration: 0.25)) { position.scrollTo(id: tab.id, anchor: .center) }
            }
        }
    }

    /// Вкладка идет за курсором. Когда ее середина заходит за середину соседа, они меняются местами, а сдвиг
    /// уменьшается на ширину соседа, чтобы вкладка осталась под курсором.
    private func drag(_ id: UUID, by translation: CGFloat) {
        if dragged != id {
            dragged = id
            lifted = id
            dragShift = 0
            staleX = nil
        }
        dragOffset = translation - dragShift
        let order = workspace.roots.map(\.id)
        guard let i = order.firstIndex(of: id), let frame = frames[id], frame.minX != staleX else { return }
        staleX = nil
        let center = frame.midX + dragOffset
        if dragOffset > 0, i + 1 < order.count, let next = frames[order[i + 1]], center > next.midX {
            staleX = frame.minX
            withAnimation(.snappy(duration: 0.18)) { workspace.move(id, to: order[i + 1]) }
            dragShift += next.width + Self.spacing
        } else if dragOffset < 0, i > 0, let prev = frames[order[i - 1]], center < prev.midX {
            staleX = frame.minX
            withAnimation(.snappy(duration: 0.18)) { workspace.move(id, to: order[i - 1]) }
            dragShift -= prev.width + Self.spacing
        }
        dragOffset = translation - dragShift
    }

    private var currentProject: AppState.Project? {
        guard let tab = workspace.current else { return nil }
        let spec = workspace.root(of: tab).spec
        return backend.state.project(containing: spec.projectPath)
            ?? AppState.Project(name: spec.projectName, path: spec.projectPath)
    }

    /// Отпустили: вкладка сразу встает на свое место в ряду.
    private func endDrag() {
        lifted = nil
        withAnimation(.snappy(duration: 0.15)) {
            dragOffset = 0
            dragged = nil
        }
        dragShift = 0
        staleX = nil
    }
}

private struct TabFramesKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Список вкладок за краем полосы: состояние, имя и проект, клик переключает на вкладку.
private struct HiddenTabsList: View {
    let tabs: [TerminalTab]
    let pick: (TerminalTab) -> Void

    var body: some View {
        let list = VStack(alignment: .leading, spacing: 2) {
            ForEach(tabs) { tab in
                HiddenTabRow(tab: tab) { pick(tab) }
            }
        }
        .padding(8)
        // много скрытых вкладок: поповер прокручивается, как список в строке меню, а не уходит за экран
        if tabs.count > 10 {
            ScrollView { list }.frame(width: 360, height: 10 * 42 + 16)
        } else {
            list.frame(width: 360)
        }
    }
}

private struct HiddenTabRow: View {
    @ObservedObject var tab: TerminalTab
    let pick: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 10) {
                SessionDot(status: tab.rang ? "waiting" : tab.status, size: 7).frame(width: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tab.title).font(.system(size: 13)).foregroundStyle(Ink.text).lineLimit(1)
                    Text(tab.spec.projectName).font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 8).fill(hover ? Ink.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct TabChip: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    @ObservedObject var tab: TerminalTab
    let selected: Bool
    /// Вкладку тащат: она идет поверх соседей на стекле, как в Finder, и их текст под ней размыт.
    var lifted = false
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    /// Подзадачи, которые сейчас на кольце вокруг точки.
    @State private var batch = SubtaskBatch()
    /// Статус дочерней вкладки меняется в ней самой, а не в Workspace: по ее objectWillChange вкладка
    /// пересчитывает кольцо.
    @State private var childTick = 0

    var l: L { L(backend.state.lang) }

    /// Подзадачи агента для кольца, те же, что в ряду под полосой: дочерние вкладки, фоновые агенты и фоновые
    /// команды сессии. Дочерняя вкладка идет, пока процесс жив и агент в ней не свободен.
    private func live(_ children: [TerminalTab]) -> [SubtaskBatch.Item] {
        children.map { .init(id: $0.id.uuidString, running: $0.running && $0.status != "idle") }
            + tab.agents.map { .init(id: "agent-" + $0.id, running: !$0.finished) }
            + tab.shells.map { .init(id: "shell-" + $0.id, running: $0.status == nil, failed: $0.failed) }
    }

    /// Точка в центре кольца: состояние самого агента, звонок или ничего.
    @ViewBuilder private var ringCenter: some View {
        // агент снова работает или ждет ответа: это важнее звонка о прошлом ходе
        if tab.running && (tab.status == "waiting" || tab.status == "busy") {
            SessionDot(status: tab.status, size: 6)
        } else if tab.rang && !selected {
            Image(systemName: "bell.fill").font(.system(size: 7)).foregroundStyle(Ink.amber)
        } else if tab.running && tab.idle {
            SessionDot(status: "idle", size: 6)
        }
    }

    /// Полное имя сессии, если в вкладку оно не влезло, под ним проект и маршрут.
    private var tooltip: String {
        var lines = [tab.title, tab.spec.projectName]
        if tab.spec.utility == nil || tab.spec.terminal || tab.spec.proxied {
            lines.append(tab.spec.routeLabel(l, proxy: backend.state.proxy))
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        // смена статуса дочерней вкладки пересчитывает кольцо
        let _ = childTick
        let children = workspace.subtasks(of: tab)
        let subtasks = children.count
        let live = live(children)
        let ring = batch.segments(live)
        Button {
            workspace.selected = tab.id
            tab.rang = false
        } label: {
            HStack(spacing: 9) {
                // крестик при наведении встает на место значка агента того же размера, как в Safari: ширина
                // вкладки не меняется, и соседние вкладки не прыгают. Значок и крестик плавно сменяют друг друга,
                // как в Finder
                ZStack {
                    AgentBadge(agent: tab.spec.utility == nil ? tab.spec.agent : nil, size: 20)
                        .opacity(hover ? 0 : 1)
                        .scaleEffect(hover ? 0.8 : 1)
                    Button {
                        workspace.closeAsking(tab.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Ink.chip))
                    }
                    .buttonStyle(.hoverCircle(.overlay))
                    .shortcutHelp(l.closeTab, .closeTab)
                    .accessibilityLabel(l.closeTab)
                    .opacity(hover ? 1 : 0)
                    .scaleEffect(hover ? 1 : 0.8)
                    .allowsHitTesting(hover)
                    .accessibilityHidden(!hover)
                }
                .frame(width: 20, height: 20)
                // название сессии, под ним мелко проект с иконкой и маршрут, как в варианте B макета вкладок
                VStack(alignment: .leading, spacing: 2) {
                    Text(tab.title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 5) {
                        ProjectIconView(path: backend.state.project(containing: tab.spec.projectPath)?.path ?? tab.spec.projectPath, size: 12)
                        Text(tab.spec.projectName)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(-1)
                        // маршрут через proxy виден в заголовке окна и в подсказке, а прямой остается на глазах у всех вкладок
                        if !tab.spec.proxied && (tab.spec.utility == nil || tab.spec.terminal) {
                            Text("·").foregroundStyle(Ink.faint)
                            Text(l.direct).foregroundStyle(Ink.direct).fixedSize()
                        }
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(selected ? Ink.label : Ink.faint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if ring.isEmpty && subtasks > 0 {
                    Text("\(subtasks)")
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Ink.text2)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Capsule().fill(Ink.chip))
                        .help(l.t("Подзадач у агента: \(subtasks)", "Agent's subtasks: \(subtasks)"))
                }
                // место под кольцо есть всегда: когда оно появляется вокруг точки, название не сдвигается
                ZStack {
                    if !ring.isEmpty {
                        let done = ring.filter { $0 != .running }.count
                        ZStack {
                            SubtaskRing(segments: ring, scheme: scheme)
                            ringCenter
                        }
                        .help(l.t("Подзадачи агента: готово \(done) из \(ring.count)", "Agent's subtasks: \(done) of \(ring.count) done"))
                        .accessibilityElement()
                        .accessibilityLabel(l.t("подзадачи, готово \(done) из \(ring.count)", "subtasks, \(done) of \(ring.count) done"))
                    } else if tab.running && (tab.status == "waiting" || tab.status == "busy") {
                        SessionDot(status: tab.status)
                    } else if tab.rang && !selected {
                        Image(systemName: "bell.fill").font(.system(size: 9)).foregroundStyle(Ink.amber)
                    } else if !tab.running {
                        Image(systemName: "stop.circle").font(.system(size: 11)).foregroundStyle(Ink.faint)
                    } else if tab.idle {
                        // свободный агент тоже с точкой, зеленой, как в боковой панели
                        SessionDot(status: "idle")
                    }
                }
                .frame(width: 20, height: 20)
            }
            .font(.system(size: 12))
            .foregroundStyle(selected ? Ink.strong : Ink.muted)
            .padding(.leading, 12)
            .padding(.trailing, 14)
            .frame(minWidth: 160, maxWidth: 240, minHeight: 44, maxHeight: 44)
            // невыбранная вкладка под курсором получает светлую подложку, как в Finder
            // выбранная без тени: полоса вкладок обрезала ее снизу, в светлой теме это было видно. Вместо тени
            // тонкая обводка, чтобы белая капсула не сливалась со светлым фоном. Тень только у поднятой вкладки
            .background {
                Capsule().fill(selected || lifted ? Ink.thumb : hover ? Ink.chip : .clear)
                    .overlay { if selected && !lifted { Capsule().strokeBorder(Ink.hairline) } }
                    .shadow(color: .black.opacity(lifted ? 0.35 : 0), radius: 8, y: 2)
            }
            // идет перевод строки ввода: по ярлыку вкладки проходит блик, видно и с другой вкладки
            .overlay {
                if tab.inputTranslation?.done == false {
                    TimelineView(.animation) { context in
                        let p = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4 * 1.6 - 0.3
                        LinearGradient(stops: [.init(color: .clear, location: min(1, max(0, p - 0.25))),
                                               .init(color: Ink.teal.opacity(0.22), location: min(1, max(0, p))),
                                               .init(color: .clear, location: min(1, max(0, p + 0.25)))],
                                       startPoint: .leading, endPoint: .trailing)
                            .clipShape(Capsule())
                    }
                    .allowsHitTesting(false)
                }
            }
            // поднятая вкладка на стекле, как в Finder: соседняя под ней видна размытой, а не просвечивает
            .glassEffect(lifted ? .regular : .identity, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hover = inside } }
        .help(tooltip)
        .contextMenu { TabMenu(tab: tab) }
        .onChange(of: live, initial: true) { _, now in batch.update(now) }
        .onReceive(Publishers.MergeMany(children.map(\.objectWillChange))) { _ in childTick &+= 1 }
        // все подзадачи пачки закончились: кольцо стоит залитым и гаснет
        .task(id: batch.hideAt) {
            guard let at = batch.hideAt else { return }
            guard (try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))) != nil else { return }
            batch.expire()
        }
    }
}

/// Ряд подзадач, пока у агента есть подзадачи-вкладки или фоновые агенты в сессии.
struct SubtaskRowHost: View {
    @ObservedObject var root: TerminalTab
    let subtasks: [TerminalTab]

    var body: some View {
        if !subtasks.isEmpty || !root.agents.isEmpty || !root.shells.isEmpty { SubtaskRow(root: root, subtasks: subtasks) }
    }
}

/// Выдуманные фоновые агенты и команды для снимков, только у выбранной вкладки. Настоящие ведет
/// Workspace.trackSubtasks: они нужны и без полосы вкладок на экране.
struct DemoSubtasks: View {
    @ObservedObject var root: TerminalTab
    let selected: Bool

    var body: some View {
        Color.clear.task(id: root.sessionId) {
            guard Demo.subtasks else { return }
            root.agents = selected ? Demo.subAgents() : []
            root.shells = selected ? Demo.shells() : []
        }
    }
}

/// Подзадача в ряду: состояние, имя и ветка worktree.
struct SubtaskChip: View {
    @EnvironmentObject var workspace: Workspace
    @Environment(\.appLang) private var lang
    @ObservedObject var tab: TerminalTab
    let selected: Bool
    @State private var hover = false

    var l: L { L(lang) }

    /// Ветка из имени вкладки параллельной задачи: "agentmeister · par/drop-files".
    private var branch: String? {
        let parts = tab.spec.projectName.components(separatedBy: " · ")
        return parts.count > 1 ? parts.last : nil
    }

    var body: some View {
        Button {
            workspace.selected = tab.id
            tab.rang = false
        } label: {
            HStack(spacing: 6) {
                Group {
                    if !tab.running {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Ink.teal)
                    } else {
                        SessionDot(status: tab.status, size: 7)
                    }
                }
                .frame(width: 10)
                Text(tab.title).lineLimit(1).foregroundStyle(selected ? Ink.strong : Ink.text2)
                if let branch {
                    Text(branch).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint).lineLimit(1)
                }
                if hover {
                    Button { workspace.closeAsking(tab.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14)
                    }
                    .buttonStyle(.hoverCircle(.overlay))
                    .accessibilityLabel(l.closeTab)
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(maxWidth: 280, minHeight: 26, maxHeight: 26)
            .background(Capsule().fill(selected ? Ink.thumb : hover ? Ink.hover : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(tab.title + (branch.map { "\n" + $0 } ?? ""))
        .contextMenu { TabMenu(tab: tab) }
    }
}

/// Действия вкладки из макета: в меню по правому клику и в палитре.
struct TabMenu: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    @ObservedObject var tab: TerminalTab

    var l: L { L(backend.state.lang) }

    var body: some View {
        let claude = tab.spec.utility == nil && tab.spec.agent == .claude
        Button(l.restart) { tab.restartPreferred() }
        if claude && tab.sessionId != nil {
            Button(l.slim) { tab.slim(note: l.slimming) }
            Button(l.rename + "…") { ui.renaming = tab }
        }
        if tab.spec.utility == nil {
            Button {
                // напрямую только после вопроса: proxy снимается с той же сессии
                if tab.spec.proxied { ui.confirmingDirect = tab } else { tab.switchRoute() }
            } label: {
                Text(tab.spec.proxied ? l.t("Перейти напрямую", "Switch to direct") : l.t("Перейти на proxy", "Switch to proxy"))
                Text(tab.spec.agent == .agy ? l.t("новая сессия Antigravity", "new Antigravity session")
                     : l.t("перезапуск той же сессии", "restarts the same session"))
            }
            SubscriptionSwitchMenu(tab: tab)
            if tab.spec.proxied && tab.spec.agent == .claude && !tab.spec.terminal {
                Toggle(isOn: Binding(get: { tab.spec.strict }, set: { _ in tab.switchStrict() })) {
                    Text(l.t("Строгий режим", "Strict mode"))
                    Text(l.t("перезапуск той же сессии", "restarts the same session"))
                }
            }
        }
        if tab.spec.agent == .codex && tab.spec.utility == nil {
            Button {
                workspace.moveToClaude(tab, state: backend.state)
            } label: {
                Text(l.moveToClaude)
                Text(tab.sessionId == nil ? l.t("тред Codex еще не сохранен", "the Codex thread isn't saved yet")
                                          : l.moveToClaudeHint)
            }
            .disabled(tab.sessionId == nil)
        }
        if let sid = tab.sessionId {
            Button(l.t("Скопировать id сессии", "Copy session id")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sid, forType: .string)
            }
        }
        if claude {
            Divider()
            Button(role: .destructive) {
                ui.forgetting = tab
            } label: {
                Text(l.forget)
                Text(l.t("удалить без следа", "delete without a trace"))
            }
        }
        Button(l.openTerminalHere) {
            workspace.openTerminal(name: tab.spec.projectName, path: tab.spec.projectPath, direct: !tab.spec.proxied, state: backend.state,
                                   subscription: tab.spec.subscription)
        }
        Divider()
        Button(l.closeTab) { workspace.closeAsking(tab.id) }
            .shortcut(.closeTab)
    }
}

/// Переименование сессии вкладки, как /rename.
struct RenameSheet: View {
    @EnvironmentObject var backend: Backend
    @Environment(\.dismiss) private var dismiss
    let tab: TerminalTab
    @State private var title = ""

    var l: L { L(backend.state.lang) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Переименовать сессию", "Rename the session")).font(.title3.weight(.semibold))
            TextField(l.t("Название", "Title"), text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Spacer()
                PillButton(title: l.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.rename, prominent: true, action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 420)
        .onAppear {
            title = backend.state.session(id: tab.sessionId)?.title ?? tab.title
        }
    }

    private func save() {
        let clean = title.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        tab.rename(clean, backend: backend)
        dismiss()
    }
}

/// Строка над терминалом: папка, ветка, песочница, Remote Control, "не спать" и смена маршрута.
/// Подменю смены подписки у открытой вкладки: перезапуск той же сессии через выбранную подписку.
/// inline рисует пункты без своего подменю, для меню, которое уже открыто кнопкой.
struct SubscriptionSwitchMenu: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var tab: TerminalTab
    var inline = false

    var body: some View {
        let l = L(backend.state.lang)
        if tab.spec.utility == nil, !Self.options(tab: tab, proxy: backend.state.proxy).isEmpty {
            if inline {
                items(l)
            } else {
                Menu(l.t("Подписка proxy", "Proxy subscription")) { items(l) }
            }
        }
    }

    /// Из чего выбирать: подписки, когда их больше одной, и все оставшиеся, если подписку вкладки удалили.
    /// Иначе вкладка с удаленной подпиской не запустилась бы, а сменить подписку было бы негде.
    static func options(tab: TerminalTab, proxy: AppState.Proxy?) -> [AppState.Proxy.Subscription] {
        let all = proxy?.subscriptions ?? []
        if all.count > 1 { return all }
        if let mine = tab.spec.subscription, !all.contains(where: { $0.name == mine }) { return all }
        return []
    }

    @ViewBuilder private func items(_ l: L) -> some View {
        let subs = Self.options(tab: tab, proxy: backend.state.proxy)
        let cascade = subs.filter { $0.inCascade != false }.map(\.name)
        // напрямую не отмечен ни один пункт
        let current: String?? = tab.spec.proxied ? .some(tab.spec.subscription) : .none
        Toggle(l.t("По очереди: ", "In order: ") + cascade.joined(separator: ", "), isOn: Binding(
            get: { current == .some(nil) }, set: { if $0 && current != .some(nil) { tab.switchSubscription(nil) } }))
        ForEach(subs, id: \.name) { s in
            Toggle(l.t("Только ", "Only ") + s.name + ((s.exit ?? s.country).map { " " + $0 } ?? ""), isOn: Binding(
                get: { current == .some(s.name) }, set: { if $0 && current != .some(s.name) { tab.switchSubscription(s.name) } }))
        }
        Divider()
        Text(tab.spec.agent == .agy ? l.t("новая сессия Antigravity", "new Antigravity session")
                     : l.t("перезапуск той же сессии", "restarts the same session"))
    }
}

/// QR-код и ссылка на сессию Remote Control: открыть ее на телефоне, не ища в списке сессий.
/// proxied: вкладка идет через proxy. Тогда окно предупреждает, что телефон откроет claude.ai со своего адреса.
struct RemoteControlQR: View {
    let url: URL
    let l: L
    var proxied = false
    @State private var copied = false

    /// Сессия на Mac идет к Anthropic через выход proxy, а телефон откроет claude.ai напрямую, со своего адреса
    /// и под тем же аккаунтом. Тогда Anthropic видит у аккаунта и выход proxy, и настоящий регион.
    static func regionWarning(_ l: L) -> String {
        l.t("Телефон откроет claude.ai со своего адреса, а эта сессия идет через proxy. Anthropic увидит у аккаунта и выход proxy, и твой настоящий регион. Открывай, когда на телефоне VPN с тем же выходом.",
            "The phone opens claude.ai from its own address, while this session goes through the proxy. Anthropic will see both the proxy exit and your real region on the account. Open it while the phone is on a VPN with the same exit.")
    }

    var body: some View {
        VStack(spacing: 12) {
            Text(l.t("Открыть на телефоне", "Open on the phone")).font(.system(size: 13, weight: .semibold))
            QRCode(text: url.absoluteString)
                .frame(width: 200, height: 200)
            Text(url.absoluteString)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Ink.muted)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 240)
            if proxied {
                Label(Self.regionWarning(l), systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 240, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button(copied ? l.t("Скопировано", "Copied") : l.t("Скопировать ссылку", "Copy link")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    copied = true
                }
                .buttonStyle(PillStyle(small: true))
                Button(l.t("Открыть", "Open")) { NSWorkspace.shared.open(url) }
                    .buttonStyle(PillStyle(small: true))
            }
        }
        .padding(16)
    }
}

/// Значок и текст в мелкой строке под названием вкладки.
private struct HeaderLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.font(.system(size: 9, weight: .medium))
            configuration.title.lineLimit(1)
        }
    }
}

/// Активная вкладка в заголовке окна: название, папка, ветка и маршрут, справа ее кнопки. Раньше это был отдельный ряд
/// чипов под вкладками.
struct InfoBar: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @ObservedObject var tab: TerminalTab
    @Environment(\.openSettings) private var openSettings
    /// Ветку только что скопировали: чип полторы секунды показывает "Скопировано".
    @State private var copied = false
    /// Ветка папки сейчас, из .git/HEAD. Читается вне главного потока раз в 5 секунд, пока строка видна,
    /// а не в body при каждой перерисовке.
    @State private var head: String?
    /// Токены в контексте сессии Claude Code, из ее переписки. Читается раз в 10 секунд, как и ветка.
    @State private var context: SessionContext.Usage?
    @State private var contextOpen = false
    /// Для какой папки снят head и для какой сессии context.
    @State private var headPath = ""
    @State private var contextSession: String?
    @Environment(\.appearsActive) private var appearsActive
    @State private var qrOpen = Demo.active && Demo.scene == "remote-qr"
    @State private var phoneOpen = Demo.active && Demo.scene == "remote-choice"
    @State private var proxyOpen = false
    @ObservedObject private var remote = RemoteBridge.shared

    private func revealFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: tab.spec.projectPath, isDirectory: true))
    }

    /// Кнопка телефона горит, когда вкладку видит телефон: через свой ретранслятор (он включен, вкладка не
    /// скрыта) или через Claude Remote Control.
    private var phoneOn: Bool {
        if tab.remoteControlOn { return true }
        switch remote.status {
        case .online, .connecting, .offline: return !remote.hidden(tab.id)
        default: return false
        }
    }

    /// Подсказка кнопки Remote Control: что включено для запусков и что идет в сессии сейчас.
    private var remoteControlHelp: String {
        switch (tab.spec.remoteControl, tab.running && tab.remoteConnected) {
        case (true, false) where tab.running:
            return l.t("Remote Control включен, но эта сессия пока не подключена. Подключится после /remote-control или перезапуска",
                       "Remote Control is on, but this session is not connected yet. It connects after /remote-control or a restart")
        case (true, _):
            return l.t("Вопросы сессии приходят в приложение Claude на телефоне. Нажмите, чтобы выключить",
                       "Session questions go to the Claude app on your phone. Click to turn it off")
        case (false, true):
            return l.t("Remote Control выключен для следующих запусков. Эта сессия подключена, пока ее не отключат в панели /remote-control или не перезапустят",
                       "Remote Control is off for the next starts. This session stays connected until you disconnect it in the /remote-control panel or restart it")
        case (false, false):
            return l.t("Подключить сессию к Remote Control и отвечать из приложения Claude на телефоне",
                       "Connect the session to Remote Control and answer from the Claude app on your phone")
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func copyBranch(_ branch: String) {
        copy(branch)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    var l: L { L(backend.state.lang) }

    /// Маршрут вкладки словами: чем закрыта и через какой порт и сервер выходит. В заголовке только короткая подпись.
    private var routeHelp: String {
        // порт этой вкладки: у вкладки только через одну подписку он свой
        let port = backend.state.proxy?.port(for: tab.spec.subscription) ?? backend.state.proxy?.port ?? 17890
        // куда вкладка выходит в конце маршрута: " → GE, vless 185.163.203.91", пусто, если выход неизвестен
        let exitHop = backend.state.proxy?.exitHop(for: tab.spec.subscription)
        let exit = exitHop.map { " → " + ([$0.title, $0.ip].compactMap { $0 }.joined(separator: " ")) } ?? ""
        if tab.spec.utility != nil {
            return tab.spec.proxied ? l.t("proxy run, сеть через 127.0.0.1:\(port)", "proxy run, network via 127.0.0.1:\(port)") + exit
                : l.t("команда agentmeister", "agentmeister command")
        }
        guard tab.spec.proxied else { return l.t("напрямую, без sandbox-exec", "direct, no sandbox-exec") }
        if tab.spec.agent == .agy {
            return l.t("песочница agy, proxy 127.0.0.1:\(port)", "agy sandbox, proxy 127.0.0.1:\(port)") + exit
        }
        if tab.spec.agent != .claude {
            return l.t("строгий профиль, сеть только через mihomo", "strict profile, network only through mihomo") + exit
        }
        return (tab.spec.strictSandbox
            ? l.t("строгий режим: без прямой сети и DNS, кроме localhost, сеть через 127.0.0.1:\(port)",
                  "strict mode: no direct network or DNS except localhost, network via 127.0.0.1:\(port)")
            : l.t("sandbox-exec, сеть через 127.0.0.1:\(port)", "sandbox-exec, network via 127.0.0.1:\(port)")) + exit
    }

    /// Маршрут под названием: "proxy KZ", у строгой вкладки с замком. Клик открывает состояние proxy.
    private var route: some View {
        let strict = tab.spec.proxied && tab.spec.utility == nil && (tab.spec.agent != .claude || tab.spec.strictSandbox)
        let command = tab.spec.utility != nil && !tab.spec.proxied
        return Button { proxyOpen.toggle() } label: {
            if command {
                Text(l.t("команда", "command"))
            } else {
                Label(tab.spec.routeLabel(l, proxy: backend.state.proxy), systemImage: !tab.spec.proxied ? "shield.slash" : strict ? "lock.shield" : "shield")
                    .labelStyle(HeaderLabelStyle())
            }
        }
        .buttonStyle(.textLink(command ? Ink.muted : tab.spec.proxied ? Ink.teal : Ink.direct))
        .fixedSize()
        .help(routeHelp)
        .accessibilityValue(routeHelp)
        .popover(isPresented: $proxyOpen, arrowEdge: .bottom) { ProxyPopover() }
    }

    var body: some View {
        // ветка из истории сессии осталась бы той, на которой она началась, поэтому сначала .git/HEAD
        let branch = head ?? backend.state.session(id: tab.sessionId)?.branch ?? ""
        // слева название вкладки и под ним мелко папка, ветка и маршрут, справа кнопки одной группой значков. В узком
        // окне сокращается текст, а кнопки стоят на своих местах
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(tab.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                HStack(spacing: 5) {
                    if let parent = tab.spec.parent, workspace.tabs.contains(where: { $0.id == parent }) {
                        Button { workspace.selected = parent } label: {
                            Label(l.t("к агенту", "to the agent"), systemImage: "arrow.up").labelStyle(HeaderLabelStyle())
                        }
                        .buttonStyle(.textLink(Ink.text2))
                        .help(l.t("Вернуться к вкладке агента", "Back to the agent's tab"))
                        .fixedSize()
                        Text("·").foregroundStyle(Ink.faint)
                    }
                    // имя проекта уже стоит на самой вкладке: папка здесь, только если она называется иначе (worktree)
                    let folder = (tab.spec.projectPath as NSString).lastPathComponent
                    if folder != tab.spec.projectName || branch.isEmpty {
                        Button { revealFolder() } label: {
                            Text(folder).lineLimit(1).truncationMode(.middle)
                        }
                        .buttonStyle(.textLink(Ink.muted))
                        .help(tilde(tab.spec.projectPath) + "\n" + l.t("Открыть папку в Finder", "Open the folder in Finder"))
                        if !branch.isEmpty { Text("·").foregroundStyle(Ink.faint) }
                    }
                    if !branch.isEmpty {
                        Button { copyBranch(branch) } label: {
                            Label(copied ? l.t("скопировано", "copied") : branch, systemImage: "arrow.triangle.branch")
                                .labelStyle(HeaderLabelStyle())
                                .truncationMode(.middle)
                        }
                        .buttonStyle(.textLink(Ink.muted))
                        .help(l.t("Ветка \(branch). Клик копирует имя", "Branch \(branch). Click to copy the name"))
                    }
                    Text("·").foregroundStyle(Ink.faint)
                    route
                    if !tab.running {
                        Text("·").foregroundStyle(Ink.faint)
                        Text(l.exited + (tab.exitCode.map { ", \($0)" } ?? "")).foregroundStyle(Ink.faint).fixedSize()
                    }
                }
                .font(.system(size: 11))
            }
            .padding(.horizontal, 6)
            .contextMenu {
                Button(l.t("Открыть папку в Finder", "Open the folder in Finder")) { revealFolder() }
                Button(l.t("Скопировать путь", "Copy path")) { copy(tab.spec.projectPath) }
            }
            .layoutPriority(1)
            Spacer(minLength: 0)
            SessionHeadsUpChip(tab: tab)
                .fixedSize()
            controls
                .fixedSize()
        }
        .task(id: "\(tab.sessionId ?? "")|\(appearsActive)") {
            if contextSession != tab.sessionId {
                context = nil
                contextSession = tab.sessionId
            }
            // демо без файлов сессии: контекст как в его строке состояния (62k из 200k)
            if Demo.active, tab.spec.utility == nil, !tab.spec.terminal {
                context = SessionContext.Usage(used: 62_000, size: 200_000)
                return
            }
            // у Ori контекста в файлах нет: модель и стоимость приходят с его сервера (Workspace.trackOri)
            guard let sid = tab.sessionId, tab.spec.utility == nil, tab.spec.agent != .ori else { return }
            let codex = tab.spec.agent == .codex
            while !Task.isCancelled {
                let now = await Task.detached(priority: .utility) { codex ? SessionContext.codex(sid) : SessionContext.claude(sid) }.value
                if context != now { context = now }
                if !appearsActive { return }
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .task(id: "\(tab.spec.projectPath)|\(appearsActive)") {
            let path = tab.spec.projectPath
            if headPath != path {
                head = nil
                headPath = path
            }
            while !Task.isCancelled {
                let now = await Task.detached(priority: .utility) { GitHead.branch(at: path) }.value
                if head != now { head = now }
                if !appearsActive { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }
}

extension InfoBar {
    /// Кнопки справа, только значки. Подписи в подсказках и для VoiceOver.
    @ViewBuilder
    var controls: some View {
        HStack(spacing: 8) {
            if tab.spec.agent == .codex && tab.spec.utility == nil {
                Button { workspace.moveToClaude(tab, state: backend.state) } label: { Label(l.moveToClaude, systemImage: "arrow.right.circle") }
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .accessibilityLabel(l.moveToClaude)
                    .disabled(tab.sessionId == nil)
                    .help(l.moveToClaude + " " + (tab.sessionId == nil
                          ? l.t("Тред Codex появится после первого запроса", "The Codex thread appears after the first request")
                          : l.moveToClaudeHint))
            }
            if tab.spec.utility == nil {
                Button { phoneOpen.toggle() } label: {
                    Label(l.t("Телефон", "Phone"), systemImage: "iphone")
                }
                .buttonStyle(ChipStyle(on: phoneOn, iconOnly: true))
                .accessibilityLabel(l.t("Телефон", "Phone"))
                .help(l.t("Телефон или другой Mac для этой вкладки: Agentmeister или Claude Remote Control", "Phone or another Mac for this tab: Agentmeister or Claude Remote Control")
                      + (tab.spec.agent == .claude && !tab.spec.terminal ? ". Remote Control. " + remoteControlHelp : ""))
                .accessibilityAddTraits(phoneOn ? .isSelected : [])
                .popover(isPresented: $phoneOpen, arrowEdge: .bottom) {
                    RemoteTabPopover(tab: tab, l: l, openRemoteSettings: {
                        phoneOpen = false
                        UserDefaults.standard.set("remote", forKey: "settingsSection")
                        openSettings()
                        NSApp.activate()
                    }, confirmRestart: { ui.confirmingRemote = $0 })
                }
            }
            if tab.spec.utility == nil && tab.spec.agent == .claude && !tab.spec.terminal {
                if let url = tab.remoteURL {
                    Button { qrOpen.toggle() } label: {
                        Label(l.t("QR-код для телефона", "QR code for the phone"), systemImage: "qrcode")
                    }
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .accessibilityLabel(l.t("QR-код для телефона", "QR code for the phone"))
                    .help(l.t("QR-код этой сессии в Remote Control: наведите камеру телефона, и сессия откроется в Claude",
                              "QR code of this session in Remote Control: point the phone camera at it to open the session in Claude"))
                    .popover(isPresented: $qrOpen, arrowEdge: .bottom) {
                        RemoteControlQR(url: url, l: l, proxied: tab.spec.proxied)
                    }
                }
            }
            if tab.spec.utility == nil {
                Button {
                    tab.setAwake(!tab.spec.awake)
                } label: {
                    Label(l.t("Не спать", "Stay awake"), systemImage: "timer")
                }
                .buttonStyle(ChipStyle(on: tab.spec.awake, iconOnly: true))
                .accessibilityLabel(l.t("Не спать", "Stay awake"))
                .help(l.t("Не спать. Mac не уснет, пока идет эта сессия", "Stay awake. The Mac stays awake while this session runs"))
                .accessibilityAddTraits(tab.spec.awake ? .isSelected : [])
            }
            if tab.spec.utility == nil, let usage = context {
                contextChip(usage)
            }
            if tab.spec.agent == .ori, tab.spec.utility == nil, let session = tab.oriSession {
                oriChip(session)
            }
            // перезапуск той же сессии тем же маршрутом. Напрямую уходят только из меню вкладки, с вопросом:
            // кнопка рядом с перезапуском снимала бы proxy одним случайным нажатием
            Button { tab.restartPreferred() } label: { Label(l.restart, systemImage: "arrow.clockwise") }
                .buttonStyle(ChipStyle(iconOnly: true))
                .accessibilityLabel(l.restart)
                .help(restartHelp)
            if tab.spec.utility == nil {
                // обратно на proxy можно одной кнопкой: это безопасная сторона
                if !tab.spec.proxied {
                    let title = l.t("Перезапустить через proxy", "Restart via proxy")
                    Button { tab.switchRoute() } label: { Label(title, systemImage: "shield") }
                        .buttonStyle(ChipStyle(iconOnly: true))
                        .accessibilityLabel(title)
                        .help(tab.spec.agent == .agy ? l.t("Открыть новую сессию Antigravity", "Open a new Antigravity session")
                              : title + ". " + l.t("Та же сессия в песочнице, сеть через mihomo", "The same session in the sandbox, network through mihomo"))
                }
                if !SubscriptionSwitchMenu.options(tab: tab, proxy: backend.state.proxy).isEmpty {
                    let route = tab.spec.proxied ? tab.spec.routeLabel(l, proxy: backend.state.proxy) : l.t("Подписка", "Subscription")
                    Menu {
                        SubscriptionSwitchMenu(tab: tab, inline: true)
                    } label: {
                        Label(route, systemImage: "point.3.connected.trianglepath.dotted")
                    }
                    .menuStyle(.button)
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(route)
                    .help(route + ". " + l.t("Перезапустить вкладку через другую подписку proxy", "Restart the tab through another proxy subscription"))
                }
            }
        }
    }

    /// Полоска заполнения окна модели, цифры в подсказке. Если окно неизвестно, вместо полоски число токенов.
    /// С 200 тыс. (или 80% окна поменьше) желтая. Клик открывает выбор, чем сжать.
    /// Подсказка кнопки перезапуска: что именно произойдет у этой вкладки.
    private var restartHelp: String {
        guard tab.spec.utility == nil else { return l.restart }
        // у Antigravity без id сессии перезапуск открывает новую
        let what = tab.spec.agent == .agy && tab.sessionId == nil
            ? l.t("Новая сессия Antigravity", "A new Antigravity session")
            : l.t("Та же сессия", "The same session")
        let route = tab.spec.proxied ? l.t(", снова через proxy", ", again through the proxy") : l.t(", снова напрямую", ", again without the proxy")
        let update = TerminalTab.restartUpdates && tab.spec.agent == .claude
            ? l.t(". Сначала claude update", ". Runs claude update first") : ""
        return l.restart + ". " + what + route + update
    }

    /// Модель сессии Ori и сколько она уже стоила: Ori платит кредитами OpenRouter, а не подпиской.
    func oriChip(_ session: OriStatus.Session) -> some View {
        let model = session.model.map { $0.split(separator: "/").last.map(String.init) ?? $0 }
        let cost = session.cost.map { $0 == 0 ? l.t("бесплатно", "free") : $0 < 0.01 ? String(format: "$%.4f", $0) : String(format: "$%.2f", $0) }
        return Chip(foreground: Ink.text2, mono: true) {
            Text([model, cost].compactMap { $0 }.joined(separator: " · ")).monospacedDigit().lineLimit(1)
        }
        .help(l.t("Модель сессии Ori Code и сколько сессия уже стоила в кредитах OpenRouter",
                  "The Ori Code session's model and what the session has cost so far in OpenRouter credits")
              + (session.model.map { ": " + $0 } ?? ""))
        .accessibilityLabel(l.t("Ori Code: ", "Ori Code: ") + [session.model, cost].compactMap { $0 }.joined(separator: ", "))
    }

    func contextChip(_ usage: SessionContext.Usage) -> some View {
        let over = usage.over
        let numbers = SessionContext.short(usage.used) + (usage.size.map { " / " + SessionContext.short($0) } ?? "")
        return Chip(foreground: over ? Ink.amber : Ink.text2, action: tab.running && tab.sessionId != nil ? { contextOpen = true } : nil) {
            if let size = usage.size {
                Capsule().fill(Ink.hairline)
                    .frame(width: 36, height: 4)
                    .overlay(alignment: .leading) {
                        Capsule().fill(over ? Ink.amberDot : Ink.text2.opacity(0.6))
                            .frame(width: 36 * min(1, Double(usage.used) / Double(size)), height: 4)
                    }
            } else {
                Text(numbers).monospacedDigit()
            }
        }
        .help(l.t("Контекст \(numbers). Токенов в контексте сессии" + (usage.size == nil ? "" : " из окна модели") + ". Клик предлагает сжать разговор.",
                  "Context \(numbers). Tokens in this session's context" + (usage.size == nil ? "" : " out of the model's window") + ". Click to condense the conversation."))
        .accessibilityLabel(l.t("Контекст \(numbers)", "Context \(numbers)"))
        .popover(isPresented: $contextOpen, arrowEdge: .bottom) { CompactPopover(tab: tab, usage: usage, l: l) { contextOpen = false } }
    }
}

/// Выбор под чипом контекста. /compact пересказывает разговор и уменьшает контекст, /slim убирает из переписки
/// скриншоты и длинные выводы и уменьшает файл. "Оба" сначала сжимает файл, затем открывает сессию с /compact.
struct CompactPopover: View {
    @ObservedObject var tab: TerminalTab
    let usage: SessionContext.Usage
    let l: L
    let close: () -> Void

    var body: some View {
        let used = SessionContext.short(usage.used)
        let window = usage.size.map { SessionContext.short($0) }
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(window.map { l.t("В контексте \(used) из \($0)", "\(used) of \($0) in context") }
                     ?? l.t("В контексте \(used) токенов", "\(used) tokens in context"))
                    .font(.system(size: 13, weight: .semibold))
                if usage.over {
                    Text(l.t("Разговор пора сжать: длинный контекст дороже и хуже держит детали.",
                             "Time to condense: a long context costs more and keeps details worse."))
                        .foregroundStyle(Ink.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            option(l.t("Сжать разговор", "Condense the conversation"), "/compact",
                   l.t("Claude перескажет разговор, контекст станет меньше. Ранние подробности останутся только в пересказе.",
                       "Claude summarizes the conversation and the context shrinks. Early details survive only in the summary.")) {
                tab.submit("/compact")
            }
            if tab.spec.agent == .claude {
                option(l.t("Сжать переписку", "Slim the transcript"), "/slim",
                       l.t("Убирает старые скриншоты и длинные выводы из файла сессии, разговор не меняется. Сессия перезапустится.",
                           "Removes old screenshots and long outputs from the session file, the conversation stays. The session restarts.")) {
                    tab.slim(note: l.slimming)
                }
                option(l.t("Все вместе", "Both"), "/slim + /compact",
                       l.t("Сначала /slim, потом сессия откроется и сразу выполнит /compact.",
                           "First /slim, then the session reopens and runs /compact right away.")) {
                    tab.slim(note: l.slimming, then: "/compact")
                }
            }
        }
        .font(.system(size: 12))
        .padding(14)
        .frame(width: 340)
    }

    private func option(_ title: String, _ command: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button {
            close()
            action()
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title).fontWeight(.medium).foregroundStyle(Ink.text)
                    Text(command).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint)
                }
                Text(detail).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(8))
    }
}

/// Показывает терминал выбранной вкладки. NSView терминала не пересоздается, только меняется местами.
struct TerminalHost: NSViewRepresentable {
    let tab: TerminalTab?
    /// Выбранная тема. SwiftUI зовет updateNSView, только когда меняется вход вида, поэтому тема входит в него:
    /// иначе открытая вкладка брала новую тему лишь при следующей перерисовке по другому поводу.
    var theme = TerminalPrefs.themeSelection

    /// Терминал занимает все, что ему дали, и не диктует высоту сам: иначе баннер над ним выталкивал бы
    /// полосу вкладок за верх окна.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 400, height: 200))
    }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        // Без обрезки SwiftTerm дорисовывает символ за левым краем
        container.layer?.masksToBounds = true
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        let colors = TerminalThemes.resolve(TerminalPrefs.colors, windowDark: context.environment.colorScheme == .dark)
        container.layer?.backgroundColor = colors.background.cgColor
        guard let term = tab?.view else {
            container.subviews.forEach { $0.removeFromSuperview() }
            return
        }
        TerminalThemes.apply(colors, to: term)
        if term.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            term.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(term)
            NSLayoutConstraint.activate([
                term.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: 14),
                term.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
                term.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
                term.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -6),
            ])
        }
        // пока открыта панель поиска, фокус у ее поля, а не у терминала
        if tab?.finding != true {
            // updateNSView идет на каждую перерисовку родителя: фокус ставим, только если его у терминала нет
            DispatchQueue.main.async { if term.window?.firstResponder !== term { term.window?.makeFirstResponder(term) } }
        }
    }
}

/// Перевод строки ввода по ⌘⇧T: карточка над снимком терминала (под снимком Claude Code или Codex в редакторе стер экран). Пока ждем, по тексту строки пробегают случайные буквы, когда перевод пришел, текст слева
/// направо складывается в английский. Ввод в это время не идет, Esc отменяет.
struct InputTranslationOverlay: View {
    @Environment(\.appLang) private var lang
    @ObservedObject var tab: TerminalTab
    /// Сколько секунд перевод складывается из букв, прежде чем снимок уберут.
    static let reveal = 0.7

    var body: some View {
        if let t = tab.inputTranslation {
            let l = L(lang)
            // снимок терминала лежит в нем самом (AppTerminalView.freeze), здесь только карточка и защита от кликов
            ZStack {
                Color.clear.contentShape(Rectangle()).onTapGesture {}
                card(t, l)
            }
        }
    }

    private func card(_ t: TerminalTab.InputTranslation, _ l: L) -> some View {
        TimelineView(.periodic(from: t.started, by: 0.06)) { context in
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    if t.issue == nil || t.issue == .cancelled {
                        Circle().fill(Ink.teal).frame(width: 7, height: 7)
                            .shadow(color: Ink.teal.opacity(0.8), radius: 4)
                            .opacity(t.done ? 1 : 0.45 + 0.55 * abs(sin(context.date.timeIntervalSince(t.started) * 3)))
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Ink.amber)
                    }
                    Text(title(t, l)).font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.strong)
                    if let model = t.model, t.issue == nil {
                        Text(model).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted).lineLimit(1)
                    }
                }
                if let text = shownText(t, at: context.date) {
                    Text(text)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(Ink.teal)
                        .lineLimit(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let detail = detail(t, l) {
                    Text(detail).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                }
                if t.issue == nil, !t.done {
                    let secs = String(format: "%.1f", locale: l.locale, context.date.timeIntervalSince(t.started))
                    Text((l.en ? secs : secs.replacingOccurrences(of: ".", with: ",")) + l.t(" с · Esc отменит", " s · Esc cancels"))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Ink.faint)
                }
            }
        }
        .frame(width: 360, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    /// Текст в карточке: оригинал с мерцающими буквами, пока ждем, потом раскрытие перевода. Ошибку показывает
    /// подпись, а не текст.
    private func shownText(_ t: TerminalTab.InputTranslation, at date: Date) -> String? {
        guard let original = t.original, !original.isEmpty else { return nil }
        let tick = Int(date.timeIntervalSinceReferenceDate * 16)
        if let english = t.english, let doneAt = t.doneAt {
            let progress = min(1, date.timeIntervalSince(doneAt) / Self.reveal)
            return Self.scramble(original, into: english, progress: progress, tick: tick)
        }
        if t.done { return t.issue == .cancelled ? original : nil }
        return Self.scramble(original, into: original, progress: 0, tick: tick, noise: 0.18)
    }

    private static let glyphs = Array("абвгдежзиклмнопрстуфхцчшэюяabcdefghijklmnopqrstuvwxyz")

    /// Первые progress долей текста уже английские, остальное оригинал, где буквы с вероятностью noise
    /// (или все, когда перевод пришел) заменены случайными. Пробелы и переводы строк остаются на месте.
    static func scramble(_ from: String, into to: String, progress: Double, tick: Int, noise: Double = 1) -> String {
        let a = Array(from), b = Array(to)
        let count = max(a.count, b.count)
        // метки [Image #N] не мерцают: это вложения, их надо узнавать
        var kept = Set<Int>()
        for match in from.matches(of: #/\[Image #\d+\]/#) {
            let start = from.distance(from: from.startIndex, to: match.range.lowerBound)
            kept.formUnion(start..<(start + from[match.range].count))
        }
        let settled = Int(Double(count) * progress)
        var out = ""
        for i in 0..<count {
            if i < settled {
                if i < b.count { out.append(b[i]) }
                continue
            }
            guard i < a.count else { continue }
            let c = a[i]
            var h = UInt64(truncatingIfNeeded: i &* 2654435761 &+ tick &* 40503)
            h ^= h >> 13
            let roll = Double(h % 1000) / 1000
            out.append(c.isLetter && !kept.contains(i) && roll < noise ? glyphs[Int(h % UInt64(glyphs.count))] : c)
        }
        return out
    }

    private func title(_ t: TerminalTab.InputTranslation, _ l: L) -> String {
        switch t.issue {
        case nil: return t.done ? l.t("Перевел", "Translated") : l.t("Перевожу", "Translating")
        case .cancelled: return l.t("Перевод отменен", "Translation cancelled")
        default: return l.t("Не перевел", "Not translated")
        }
    }

    private func detail(_ t: TerminalTab.InputTranslation, _ l: L) -> String? {
        switch t.issue {
        case .notOpened?: return l.t("Агент не открыл строку ввода в редакторе. Закрой меню или диалог и нажми еще раз.",
                                     "The agent didn't open the input line in the editor. Close the menu or dialog and try again.")
        case .timeout?: return l.t("Переводчик не ответил за 20 секунд, текст остался как был.",
                                   "The translator didn't answer in 20 seconds, the text is unchanged.")
        case .failed(let why)?: return why.isEmpty ? nil : why
        default: return nil
        }
    }
}

/// Кнопка "Перевести" у поля первого запроса: переводит текст на месте, как ⌘⇧T во вкладке, через
/// agentmeister translate text. ⌘⇧T, пока поле на экране, нажимает ее же.
struct TranslateFieldButton: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var ui: UIState
    @Binding var text: String
    /// Другой Mac: переводит он и своим ключом.
    var remote: RemoteMacSession?
    /// Счетчик нажатий ⌘⇧T, пока окно управляет другим Mac.
    var requests: Int?
    @State private var busy = false
    @State private var failure: String?

    /// В тексте есть нелатинские буквы, иначе переводить нечего (как skip_reason в translate.py).
    static func needsTranslation(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isAlphabetic && $0.value > 0x24F && !(0x1E00...0x1EFF).contains($0.value) }
    }

    var body: some View {
        let l = L(lang)
        Button { translate(l) } label: {
            HStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: failure == nil ? "character.bubble" : "exclamationmark.triangle.fill")
                }
                Text(failure == nil ? l.t("Перевести", "Translate") : l.t("Не перевел", "Not translated"))
                Text(ShortcutStore.shared.label(.translateInput)).opacity(0.6)
            }
            .font(.system(size: 12))
            .foregroundStyle(failure == nil ? Ink.text2 : Ink.amber)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(Capsule().fill(Ink.chip))
            .contentShape(Capsule())
        }
        .buttonStyle(.hoverCapsule(.overlay))
        // не сжимается: в узком окне ряд с ней перестраивается, а не обрезает подписи
        .fixedSize()
        .disabled(busy || !Self.needsTranslation(text))
        .help(failure ?? l.t("Перевести текст на английский, проверить и отправить", "Translate the text to English, check it and send"))
        .onChange(of: requests ?? ui.translateComposer) { translate(l) }
    }

    private func translate(_ l: L) {
        let source = text
        guard !busy, Self.needsTranslation(source) else { return }
        busy = true
        failure = nil
        Task {
            let (english, reason) = await result(source, l)
            busy = false
            // пока шел перевод, текст поправили руками: перевод старого текста не ставим
            guard text == source else { return }
            if let english, !english.isEmpty {
                text = english
            } else {
                failure = reason.flatMap { $0.isEmpty ? nil : $0 } ?? l.t("Перевод не удался", "Translation failed")
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { failure = nil }
            }
        }
    }
}

private extension TranslateFieldButton {
    func result(_ source: String, _ l: L) async -> (english: String?, reason: String?) {
        guard let remote else {
            let r = await Task.detached(priority: .userInitiated) { Backend.runWithInput(["translate", "text"], input: source) }.value
            return r.ok ? (r.text, nil) : (nil, r.text)
        }
        do {
            let r = try await remote.translate(source)
            return (r.text, r.reason)
        } catch RemoteMacError.refused(let code) {
            return (nil, RemoteMacText.refusal(code, l))
        } catch {
            return (nil, l.t("Перевод не пришел: нет связи с тем Mac", "No translation: can't reach the other Mac"))
        }
    }
}

/// ⌘⇧T без ключа переводчика: карточка во вкладке с полем для ключа. Провайдер определяется по виду ключа,
/// ключ сохраняет agentmeister translate key, после этого сразу идет перевод. Esc или клик мимо закрывают.
struct TranslateKeyCard: View {
    @Environment(\.appLang) private var lang
    @ObservedObject var tab: TerminalTab
    @State private var key = ""
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        if tab.askingKey {
            let l = L(lang)
            ZStack {
                Rectangle().fill(.black.opacity(0.38))
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
                card(l)
            }
            .onExitCommand { close() }
            .onAppear { focused = true }
        }
    }

    private func card(_ l: L) -> some View {
        let provider = TranslateKey.provider(key)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Circle().fill(Ink.amber).frame(width: 7, height: 7).shadow(color: Ink.amber.opacity(0.8), radius: 4)
                Text(l.t("Ключ для перевода", "Translator key")).font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.strong)
            }
            Text(l.t("Вставь ключ OpenRouter или Google AI Studio. Он ляжет в ~/.config/agentmeister с правами 600, как через agentmeister translate key. Строка ввода осталась как была.",
                     "Paste an OpenRouter or Google AI Studio key. It goes to ~/.config/agentmeister with mode 600, as with agentmeister translate key. The input line is unchanged."))
                .font(.system(size: 12.5)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                SecureField("sk-or-v1-…  /  AQ.… / AIza…", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5, design: .monospaced))
                    .focused($focused)
                    .onSubmit { save(l) }
                    .accessibilityLabel(l.t("Ключ переводчика", "Translator key"))
                Text(error ?? (trimmed.isEmpty ? l.t("Провайдер определится по ключу", "The key tells which provider it is")
                               : provider.map { l.t("Похоже на ключ \($0), перевод пойдет через него", "Looks like a \($0) key, translation goes through it") }
                               ?? l.t("Не похоже на ключ OpenRouter или Google AI Studio", "Doesn't look like an OpenRouter or Google AI Studio key")))
                    .font(.system(size: 12))
                    .foregroundStyle(error != nil || (provider == nil && !trimmed.isEmpty) ? Ink.red : provider != nil ? Ink.teal : Ink.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                Link(l.t("Ключ OpenRouter", "OpenRouter key"), destination: URL(string: "https://openrouter.ai/settings/keys")!)
                Link(l.t("Ключ Google AI Studio", "Google AI Studio key"), destination: URL(string: "https://aistudio.google.com/apikey")!)
            }
            .font(.system(size: 12))
            HStack(spacing: 8) {
                PillButton(title: l.t("Сохранить и перевести", "Save and translate"), prominent: true, small: true, busy: saving) { save(l) }
                    .disabled(provider == nil || saving)
                PillButton(title: l.t("Отмена", "Cancel"), small: true) { close() }
                Spacer(minLength: 0)
                Text(l.t("Esc закроет", "Esc closes")).font(.system(size: 11)).foregroundStyle(Ink.faint)
            }
        }
        .frame(width: 380, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private func close() {
        key = ""
        error = nil
        tab.askingKey = false
        tab.view.window?.makeFirstResponder(tab.view)
    }

    private func save(_ l: L) {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TranslateKey.provider(value) != nil, !saving else { return }
        saving = true
        Task {
            let r = await Task.detached(priority: .userInitiated) { Backend.runWithInput(["translate", "key"], input: value) }.value
            saving = false
            guard r.ok else {
                error = r.text.isEmpty ? l.t("Ключ не сохранился", "The key wasn't saved") : r.text
                return
            }
            close()
            tab.translateInput()
        }
    }
}

/// Панель поиска над терминалом, когда она открыта у этой вкладки.
struct TerminalFindOverlay: View {
    @ObservedObject var tab: TerminalTab

    var body: some View {
        if tab.finding {
            TerminalFindBar(target: tab)
                .padding(.top, 12)
                .padding(.trailing, 16)
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

/// Поиск по выводу вкладки: поле, "номер из всего", регистр, слово целиком, регулярное выражение, стрелки и
/// закрытие. Enter ищет дальше, Shift+Enter назад, Esc закрывает.
struct TerminalFindBar<Target: FindTarget>: View {
    @Environment(\.appLang) private var lang
    @ObservedObject var target: Target
    @FocusState private var focused: Bool

    var l: L { L(lang) }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
            TextField(l.t("Найти в выводе", "Find in output"), text: $target.findTerm)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .frame(width: 190)
                .focused($focused)
                .onSubmit { target.step(forward: !NSEvent.modifierFlags.contains(.shift)) }
                .onKeyPress(.escape) {
                    target.closeFind()
                    return .handled
                }
            Text(counter)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(!target.findTerm.isEmpty && target.findPosition.total == 0 ? Ink.amber : Ink.muted)
                .frame(minWidth: 56, alignment: .trailing)
            Rectangle().fill(Ink.hairline).frame(width: 1, height: 16)
            option("Aa", on: target.findOptions.caseSensitive, help: l.t("С учетом регистра", "Match case")) {
                target.findOptions.caseSensitive.toggle()
            }
            option("W", on: target.findOptions.wholeWord, help: l.t("Слово целиком", "Whole word")) {
                target.findOptions.wholeWord.toggle()
            }
            option(".*", on: target.findOptions.regex, help: l.t("Регулярное выражение", "Regular expression")) {
                target.findOptions.regex.toggle()
            }
            Rectangle().fill(Ink.hairline).frame(width: 1, height: 16)
            icon("chevron.up", help: l.t("Предыдущее (⇧⌘G)", "Previous (⇧⌘G)")) { target.step(forward: false) }
            icon("chevron.down", help: l.t("Следующее (⌘G)", "Next (⌘G)")) { target.step(forward: true) }
            icon("xmark", help: l.t("Закрыть (Esc)", "Close (Esc)")) { target.closeFind() }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 38)
        .glassEffect(.regular, in: Capsule())
        .onAppear { focused = true }
        .onChange(of: target.findFocus) { focused = true }
        .onChange(of: target.findTerm) { target.restartSearch() }
    }

    /// "3/14", "нет совпадений" или пусто, пока ничего не введено. Больше тысячи совпадений SwiftTerm не считает.
    private var counter: String {
        guard !target.findTerm.isEmpty else { return "" }
        let (index, total) = target.findPosition
        if total == 0 { return l.t("нет", "none") }
        return "\(index)/" + (total >= 1000 ? "1000+" : "\(total)")
    }

    private func option(_ title: String, on: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            target.restartSearch()
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(on ? Ink.modeOn : Ink.muted)
                .frame(width: 26, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(on ? Ink.modeOnBg : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(6))
        .help(help)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func icon(_ name: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Ink.text2)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(6))
        .help(help)
    }
}

// MARK: - Панель сессии

struct InspectorView: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState

    var l: L { L(lang) }

    var body: some View {
        if let path = ui.projectScreen {
            ProjectPanel(path: path).id(path)
        } else if let tab = workspace.current {
            TabInspector(tab: tab)
        } else {
            ContentUnavailableView(l.noTabs, systemImage: "sidebar.right")
        }
    }
}

/// Панель сессии: заголовок со статусом, затем сворачиваемые секции. Маршрут цепочкой от агента до выхода,
/// действия плитками с подписями, изменения рабочей копии, бэклог и host-run.
struct TabInspector: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @ObservedObject var tab: TerminalTab
    @AppStorage("restartWithUpdate") private var withUpdate = true
    /// Свернутые секции через запятую: route, actions, changes, backlog, hostrun.
    @AppStorage("inspector.collapsed") private var collapsed = ""
    /// Git и бэклог проекта вкладки из app-state project. Обновляются при смене вкладки и раз в минуту.
    @State private var project: ProjectData?
    /// Папка, для которой показан project. tab в замыкании остается вкладкой, с которой его создали, а это меняется.
    @State private var projectPath = ""
    /// Изменения рабочей копии: git status раз в 5 секунд, пока окно впереди и секция развернута.
    @State private var changes: GitChanges.Snapshot?
    /// Папка, для которой снят changes.
    @State private var changesPath = ""
    @Environment(\.appearsActive) private var appearsActive

    /// От чего зависит опрос: сменилось что-то одно, и он начинается заново.
    private struct ChangesPoll: Equatable {
        let path: String
        let active: Bool
        var open = true
    }

    private func folded(_ section: String) -> Bool { collapsed.split(separator: ",").contains(Substring(section)) }

    var l: L { L(backend.state.lang) }

    var body: some View {
        let saved = backend.state.session(id: tab.sessionId)
        let claude = tab.spec.utility == nil && tab.spec.agent == .claude
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                InspectorSection(title: l.route, open: open("route")) {
                    RouteChain(nodes: routeNodes, direct: !tab.spec.proxied)
                }

                InspectorSection(title: l.t("Действия", "Actions"), open: open("actions")) {
                    actionTiles(claude: claude)
                }

                if tab.spec.utility == nil, let changes {
                    let numbers = DiffColumns(changes.files)
                    InspectorSection(title: l.t("Изменения", "Changes"), open: open("changes")) {
                        if !changes.files.isEmpty {
                            Text("\(changes.files.count)").foregroundStyle(Ink.faint)
                            Spacer(minLength: 4)
                            numbers.cells(numbers.totalAdded, numbers.totalRemoved)
                        }
                    } content: {
                        ChangesList(snapshot: changes, numbers: numbers, l: l)
                    }
                }

                let todos = (project?.todos ?? []).filter { !$0.done }
                if tab.spec.utility == nil, !todos.isEmpty {
                    InspectorSection(title: l.t("Бэклог", "Backlog"), open: open("backlog")) {
                        Text("\(todos.count)").foregroundStyle(Ink.faint)
                    } content: {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(todos.prefix(6), id: \.self) { item in
                                Button {
                                    if !item.done { markDone(item.text) }
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        Image(systemName: "square").foregroundStyle(Ink.muted)
                                        Text(item.text).foregroundStyle(Ink.text).multilineTextAlignment(.leading)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 4)
                                    .padding(.vertical, 3)
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.hover(6))
                                .help(l.t("Отметить сделанной", "Mark done"))
                            }
                        }
                        .padding(.horizontal, -4)
                    }
                }

                if let h = backend.state.hostRun {
                    InspectorSection(title: "host-run", open: open("hostrun")) {
                        Spacer(minLength: 4)
                        GlowDot(color: h.running ? Ink.tealDot : Ink.amberDot, size: 6)
                    } content: {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(h.running ? l.t("Исполнитель работает", "The runner is running") : l.t("Исполнитель не запущен", "The runner isn't running"))
                                .foregroundStyle(h.running ? Ink.teal : Ink.amber)
                            HStack(spacing: 4) {
                                Text(l.commands(h.commands) + l.t(" в белом списке.", " in the allowlist."))
                                    .foregroundStyle(Ink.muted)
                                SettingsLink {
                                    Text(l.t("Открыть", "Open")).foregroundStyle(Ink.link)
                                }
                                .buttonStyle(.textLink)
                                .simultaneousGesture(TapGesture().onEnded { UserDefaults.standard.set("proxy", forKey: "settingsSection") })
                            }
                        }
                    }
                }
                Rectangle().fill(Ink.hairline).frame(height: 1)
            }
            .font(.system(size: 12))
        }
        .scrollIndicators(.never)
        // демо inspector-scroll: панель прокручена до середины, секции видны и под шапкой, и под нижней полосой
        .defaultScrollAnchor(Demo.active && Demo.scene == "inspector-scroll" ? .center : .top)
        // шапка стоит на месте, секции уходят под нее размытыми, как строки под шапкой проектов слева
        .safeAreaBar(edge: .top, spacing: 0) {
            header(title: saved?.title.isEmpty == false ? saved!.title : tab.title,
                   branch: project?.git?.branch ?? saved?.branch)
                .frame(maxWidth: .infinity, alignment: .leading)
                .blurBar(edge: .top)
        }
        // снизу полоса размытия: строки растворяются у скругленного края карточки, а не срезаются им
        .safeAreaBar(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: 20).frame(maxWidth: .infinity).blurBar(edge: .bottom)
        }
        .task(id: ChangesPoll(path: tab.spec.projectPath, active: appearsActive, open: !folded("changes"))) {
            let path = tab.spec.projectPath
            if changesPath != path {
                changes = nil
                changesPath = path
            }
            guard tab.spec.utility == nil else { return }
            while !Task.isCancelled {
                let now = await Task.detached(priority: .utility) { GitChanges.snapshot(at: path) }.value
                if Task.isCancelled { return }
                if changes != now { changes = now }
                // окно позади: снимок есть, дальше опрос стоит до возврата окна вперед (task перезапустится)
                if !appearsActive { return }
                // секция свернута: в ее заголовке только итог, часто его считать незачем
                try? await Task.sleep(for: .seconds(folded("changes") ? 30 : 5))
            }
        }
        .task(id: ChangesPoll(path: tab.spec.projectPath, active: appearsActive)) {
            let path = tab.spec.projectPath
            // ветка и бэклог прошлого проекта не должны стоять под новой вкладкой, пока грузится ее проект
            if projectPath != path { project = nil }
            projectPath = path
            while !Task.isCancelled {
                if tab.spec.utility == nil {
                    let fresh: ProjectData? = await Backend.json(["app-state", "project", path])
                    if Task.isCancelled { return }
                    if let fresh { project = fresh }
                }
                if !appearsActive { return }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Заголовок сессии, под ним статус процесса и ветка.
    private func header(title: String, branch: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(3)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                GlowDot(color: tab.running ? Ink.tealDot : Ink.amberDot, size: 6)
                if tab.running {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(l.t("Работает ", "Running ") + l.duration(context.date.timeIntervalSince(tab.startedAt)))
                    }
                    .foregroundStyle(Ink.teal)
                } else {
                    Text(l.exited.prefix(1).uppercased() + l.exited.dropFirst() + (tab.exitCode.map { ", \($0)" } ?? ""))
                        .foregroundStyle(Ink.direct)
                }
                Spacer(minLength: 6)
                if let branch, !branch.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch").font(.system(size: 10))
                        Text(branch).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    }
                    .foregroundStyle(Ink.faint)
                    .help(branch)
                }
            }
            .font(.system(size: 11.5))
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
        .padding(.bottom, 14)
    }

    /// Узлы маршрута: агент, затем песочница, mihomo и выход для proxy или одно прямое подключение.
    private var routeNodes: [RouteChain.Node] {
        let agent = RouteChain.Node(title: agentName, detail: agentModel ?? "")
        guard tab.spec.proxied else {
            return [agent, .init(title: l.t("Напрямую", "Direct connection"), detail: l.t("без песочницы", "no sandbox"), color: Ink.direct)]
        }
        let proxy = backend.state.proxy
        let exit = proxy?.exitHop(for: tab.spec.subscription)
        let port = proxy?.port(for: tab.spec.subscription) ?? proxy?.port ?? 17890
        // цепочка: подписка вкладки выходит в сеть через серверы другой, промежуточное звено перед выходом
        let relay = tab.spec.subscription.flatMap { name in proxy?.subscriptions?.first { $0.name == name }?.via }
        let relayNode: [RouteChain.Node] = relay.map { via in
            [.init(title: l.t("через \(via)", "via \(via)"), detail: proxy?.exitHop(for: via)?.title ?? "")]
        } ?? []
        return [agent,
                tab.spec.agent == .agy && tab.spec.utility == nil
                    // agy идет без sandbox-exec agentmeister: команды держит его песочница, в mihomo его ведут переменные
                    ? .init(title: l.t("песочница agy", "agy sandbox"), detail: l.t("proxy через переменные", "proxy via env"))
                    : tab.spec.strictSandbox
                    ? .init(title: l.t("sandbox-exec, строго", "sandbox-exec, strict"), detail: l.t("без прямой сети и DNS", "no direct network or DNS"))
                    : tab.spec.agent == .claude && tab.spec.utility == nil
                    ? .init(title: "sandbox-exec", detail: l.t("80 и 443 только через mihomo", "80 and 443 only via mihomo"))
                    : .init(title: "sandbox-exec", detail: l.t("без прямой сети", "no direct network")),
                .init(title: "mihomo", detail: "127.0.0.1:\(port)", mono: true)] + relayNode +
               [.init(title: exit?.title ?? "proxy", detail: exit?.ip ?? "", color: Ink.teal, mono: true)]
    }

    private func actionTiles(claude: Bool) -> some View {
        let tiles = tileList(claude: claude)
        let rows = stride(from: 0, to: tiles.count, by: 2).map { Array(tiles[$0..<min($0 + 2, tiles.count)]) }
        return Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(rows.indices, id: \.self) { i in
                GridRow {
                    ForEach(rows[i].indices, id: \.self) { j in rows[i][j] }
                    if rows[i].count == 1 { Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]) }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Плитки по виду вкладки: Slim только у сессии Claude с id, Forget только у Claude.
    private func tileList(claude: Bool) -> [ActionTile] {
        var tiles: [ActionTile] = [
            ActionTile(icon: "arrow.clockwise", title: l.t("Перезапуск", "Restart"),
                       hint: l.t("та же сессия, с того же места", "same session, picks up where it stopped"),
                       highlighted: !tab.running,
                       toggle: claude ? $withUpdate : nil, toggleTitle: l.t("сначала обновить", "update first")) {
                tab.restartPreferred()
            }
        ]
        if claude && tab.sessionId != nil {
            tiles.append(ActionTile(icon: "arrow.down.right.and.arrow.up.left", title: l.slim,
                                    hint: l.t("убрать старые скриншоты и длинные выводы", "drop old screenshots and long outputs")) {
                tab.slim(note: l.slimming)
            })
        }
        if tab.spec.utility == nil {
            tiles.append(ActionTile(icon: "sparkles", title: l.t("С чистого листа", "Fresh start"),
                                    hint: l.t("пустой контекст, эта сессия останется в /resume", "empty context, this one stays in /resume")) {
                tab.fresh()
            })
        }
        if claude {
            tiles.append(ActionTile(icon: "trash", title: l.forget,
                                    hint: l.t("удалить без следа и открыть чистую", "delete without a trace, open a clean one"),
                                    destructive: true) {
                ui.forgetting = tab
            })
        }
        return tiles
    }

    /// Привязка к свернутости секции, хранится в inspector.collapsed.
    private func open(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !folded(id) },
            set: { isOpen in
                var set = Set(collapsed.split(separator: ",").map(String.init))
                if isOpen { set.remove(id) } else { set.insert(id) }
                collapsed = set.sorted().joined(separator: ",")
            })
    }

    private var agentName: String {
        guard tab.spec.utility == nil else { return "agentmeister" }
        return tab.spec.agent.name
    }

    /// Модель из флагов вкладки, иначе из настроек агента.
    private var agentModel: String? {
        guard tab.spec.utility == nil else { return nil }
        return tab.spec.modelFlag ?? (backend.state.models?[tab.spec.agent.rawValue] ?? nil)
    }

    /// Задача называется текстом, а не номером: список мог поменяться в другой сессии, пока он на экране.
    private func markDone(_ text: String) {
        let path = tab.spec.projectPath
        Task {
            _ = await backend.perform(["todo", "-p", path, "done", text])
            let fresh: ProjectData? = await Backend.json(["app-state", "project", path])
            // пока шла команда, панель могла перейти к вкладке другого проекта
            if let fresh, path == projectPath { project = fresh }
        }
    }
}

/// Секция инспектора: строка с шевроном сворачивает ее, справа счетчик или статус. Сверху тонкая линия.
struct InspectorSection<Trailing: View, Content: View>: View {
    let title: String
    @Binding var open: Bool
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    init(title: String, open: Binding<Bool>, @ViewBuilder trailing: @escaping () -> Trailing, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self._open = open
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(Ink.hairline).frame(height: 1)
            Button {
                withAnimation(.snappy(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Ink.faint)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 10)
                    Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.text)
                    trailing()
                }
                .font(.system(size: 11))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(0))
            if open {
                content()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

extension InspectorSection where Trailing == EmptyView {
    init(title: String, open: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, open: open, trailing: { EmptyView() }, content: content)
    }
}

/// Маршрут цепочкой: точки на линии сверху вниз, последняя залита. Прямое подключение рисуется пунктиром.
struct RouteChain: View {
    struct Node: Hashable {
        var title: String
        var detail: String
        var color: Color = Ink.text
        var mono = false
    }
    let nodes: [Node]
    var direct = false

    var body: some View {
        let accent = direct ? Ink.direct : Ink.tealDot
        VStack(alignment: .leading, spacing: 0) {
            ForEach(nodes.indices, id: \.self) { i in
                let last = i == nodes.count - 1
                HStack(alignment: .top, spacing: 8) {
                    ZStack(alignment: .top) {
                        if !last {
                            VLine()
                                .stroke(accent.opacity(direct ? 1 : 0.55), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: direct ? [3, 3] : []))
                                .frame(width: 2)
                                .padding(.top, 12)
                        }
                        Circle()
                            .strokeBorder(accent, lineWidth: 2)
                            .background(Circle().fill(last ? accent : Ink.card))
                            .frame(width: 10, height: 10)
                            .padding(.top, 2)
                    }
                    .frame(width: 14)
                    .frame(maxHeight: .infinity, alignment: .top)
                    (Text(nodes[i].title).fontWeight(.medium).foregroundColor(nodes[i].color)
                     + Text(nodes[i].detail.isEmpty ? "" : "  " + nodes[i].detail)
                        .font(nodes[i].mono ? .system(size: 11, design: .monospaced) : .system(size: 11))
                        .foregroundColor(Ink.faint))
                        .textSelection(.enabled)
                        .padding(.bottom, last ? 0 : 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Ink.card))
    }
}

/// Вертикальная линия по центру рамки.
struct VLine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.midX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
    }
}

/// Плитка действия: значок и название, под ними что действие делает. Клик по плитке запускает действие,
/// переключатель внутри (у Restart) работает отдельно.
struct ActionTile: View {
    let icon: String
    let title: String
    let hint: String
    var destructive = false
    var highlighted = false
    var toggle: Binding<Bool>? = nil
    var toggleTitle = ""
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 3) {
            // плитки в два столбца узкие: русское название переносится на вторую строку, а одно длинное слово
            // чуть сжимается, но не обрезается
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold)).frame(width: 14)
                Text(title).font(.system(size: 12, weight: .semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(destructive ? Ink.red : Ink.text)
            Text(hint)
                .font(.system(size: 11))
                .foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let toggle {
                Toggle(isOn: toggle) {
                    Text(toggleTitle).font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(shape.fill(hover ? (destructive ? Ink.redChip : Ink.hover) : Ink.card))
        .overlay(shape.strokeBorder(highlighted ? Color.accentColor : hover ? (destructive ? Ink.redBorder : Ink.buttonBorder) : .clear))
        .contentShape(shape)
        .onTapGesture(perform: action)
        .onHover { hover = $0 }
        .pointerStyle(.link)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
    }
}

// MARK: - Новая сессия

/// Чем грозит маршрут напрямую: под формой новой сессии, пока он выбран.
struct DirectWarning: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(Ink.amber)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Ink.amberDot.opacity(0.14)))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Ink.amberDot.opacity(0.35)))
    }
}

struct NewSessionSheet: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.dismiss) private var dismiss
    let initialProject: String?

    enum StartMode: Hashable { case new, resume, parallel }

    @State private var projectPath = ""
    @State private var agent: LaunchSpec.Agent = .claude
    /// Вместо агента вкладка терминала: проект и маршрут те же, остальное не нужно.
    @State private var terminal = false
    @State private var direct = false
    @State private var subscription: String?
    /// Маршрут в режиме "спрашивать каждый раз": vps, vps:<имя> или direct, nil пока не выбран.
    @State private var asked: String?
    @State private var mode: StartMode = .new
    @State private var fork = false
    @State private var remoteControl = true
    /// Модель Ori Code. Сначала модель по умолчанию (последняя выбранная), пусто, если ее еще нет.
    @State private var oriModel = OriModels.defaultModel ?? ""
    @State private var prompt = ""
    @State private var images: [URL] = []
    /// Вкладка с этим запросом открылась: черновик больше не нужен.
    @State private var opened = false
    @FocusState private var promptFocused: Bool
    @State private var busy = false
    @State private var error: String?

    var l: L { L(backend.state.lang) }

    /// Сессия текущей вкладки, если это Claude в том же проекте: ее можно скопировать во второй Claude.
    private var forkSource: String? {
        guard let tab = workspace.current, tab.spec.utility == nil, tab.spec.agent == .claude,
              tab.spec.projectPath == projectPath else { return nil }
        return tab.sessionId
    }

    private var project: AppState.Project? { backend.state.projects.first { $0.path == projectPath } }
    /// Последняя сессия выбранного агента в проекте: ее продолжает "Продолжить последнюю". У Ori свой список,
    /// и сессия с другого маршрута переедет в хранилище выбранного (agentmeister --harness ori).
    private var lastSession: AppState.Session? {
        guard let project else { return nil }
        return agent == .ori ? backend.state.lastOriSession(in: project) : backend.state.sessions(in: project, agent: agent).first
    }

    var body: some View {
        let project = self.project
        let last = lastSession
        let exit = backend.state.proxy?.exit
        // продолжение открывается без запроса, а терминалу он не нужен: набранное при этом не теряется
        let asks = !terminal && mode != .resume
        VStack(alignment: .leading, spacing: 14) {
            Text(l.newSession).font(.system(size: 17, weight: .semibold))
            SessionPromptBox {
                SessionPromptEditor(text: asks ? $prompt : .constant(""), placeholder: placeholder(last))
                    .focused($promptFocused)
                    .acceptsPastedImages($images, enabled: asks)
                    .disabled(!asks)
            } strip: {
                if asks { PromptImageStrip(images: $images, l: l) }
            } tools: {
                PromptAttachButton(images: $images, l: l).disabled(!asks).opacity(asks ? 1 : 0.45)
                Spacer(minLength: 8)
                TranslateFieldButton(text: asks ? $prompt : .constant("")).opacity(asks ? 1 : 0.45)
            }
            SessionWhereRow {
                SessionProjectMenu(selection: $projectPath, projects: backend.state.projects.map { ($0.path, $0.name) }, l: l) {
                    ProjectIconView(path: projectPath)
                }
            } agents: { wide in
                AgentCapsule(selection: Binding(get: { terminal ? "terminal" : agent.rawValue }, set: { value in
                    terminal = value == "terminal"
                    if let picked = LaunchSpec.Agent(rawValue: value) { agent = picked }
                }), agents: backend.state.availableAgents.map(\.rawValue), terminal: true, wide: wide, l: l)
            }
            if !terminal, agent.experimental { Note(text: ExperimentalMark.note(agent, l)).padding(.horizontal, 14) }
            if asks && agent == .ori && oriFlagModel == nil {
                OriModelField(model: $oriModel, l: l, proxied: backend.state.proxy?.configured == true)
            }
            SegmentedCapsule(selection: $mode, options: [
                (.new, l.startNew, nil),
                (.resume, l.t("Продолжить последнюю", "Continue last"), nil),
                (.parallel, l.t("Параллельно", "In parallel"), nil),
            ], disabled: startsOff(last))
            .help(l.t("Параллельно: Claude Code в своей ветке и worktree", "In parallel: Claude Code in its own branch and worktree"))
            if !terminal && mode == .parallel {
                Toggle(l.t("С копией открытого разговора: второй Claude знает все, что уже обсудили",
                           "With a copy of the open conversation, so the second Claude knows everything said so far"),
                       isOn: $fork)
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.text2)
                    .padding(.horizontal, 14)
                    .disabled(forkSource == nil)
                    .help(forkSource == nil ? l.t("Нужна открытая вкладка Claude в этом проекте", "Needs an open Claude tab in this project") : "")
            }
            VStack(alignment: .leading, spacing: 10) {
                if backend.state.askRoute(routeTarget) {
                    // "спрашивать каждый раз": маршрут не выбран, пока не нажмешь
                    AskRouteCapsule(route: $asked)
                } else {
                    SegmentedCapsule(selection: $direct, options: [
                        (false, l.t("Через proxy", "Via proxy") + (exit.map { " " + $0 } ?? ""), Ink.teal),
                        (true, l.directly, Ink.direct),
                    ])
                }
                // строка одной высоты, что бы в ней ни стояло: лист не прыгает, когда меняют маршрут
                if !direct, !backend.state.askRoute(routeTarget), let subs = backend.state.proxy?.choices, !subs.isEmpty {
                    HStack(spacing: 10) {
                        Text(l.t("Подписка", "Subscription")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        SubscriptionPicker(selection: $subscription, subscriptions: subs)
                    }
                    .padding(.horizontal, 14)
                    .frame(height: 35)
                } else { SessionRouteNote(direct: direct, missing: backend.state.askRoute(routeTarget) && asked == nil,
                                 agent: terminal ? nil : agent, warning: l.directWarning, l: l) }
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red)
            }
            HStack(spacing: 8) {
                if !terminal && agent == .claude {
                    Toggle(l.t("Remote Control с телефона", "Remote Control from your phone"), isOn: $remoteControl)
                        .foregroundStyle(Ink.text2)
                        .help(l.t("Включить Remote Control сразу, чтобы продолжить с телефона", "Turn Remote Control on right away, to continue from your phone"))
                }
                Spacer()
                PillButton(title: l.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Открыть вкладку  ⌘↩", "Open tab  ⌘↩"), prominent: true, busy: busy) {
                    open(project: project, last: last)
                }
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(project == nil || busy || backend.state.askRoute(routeTarget) && asked == nil || needsModel
                          || (!terminal && ((mode == .resume && last == nil)
                          || (mode == .parallel && prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty))))
            }
        }
        .padding(24)
        .frame(width: 620)
        .onAppear {
            // путь вкладки может быть worktree или подпапкой: берем проект, в котором он лежит
            let projects = backend.state.projects
            projectPath = initialProject.flatMap { p in backend.state.project(containing: p)?.path }
                ?? (projects.first { !$0.isHome } ?? projects.first)?.path ?? ""
            // агент по умолчанию удалили: первый из установленных, а без агентов терминал. Запуск Ori без модели
            // открывает лист сразу с Ori
            agent = ui.newSessionAgent.flatMap { backend.state.hasAgent($0) ? $0 : nil } ?? backend.state.preferredAgent
            ui.newSessionAgent = nil
            if !backend.state.hasAgent(agent) { terminal = true }
            defaultRoute()
            remoteControl = backend.state.remoteControlDefault
            promptFocused = !terminal
            let draft = ui.newSessionDraft.existing()
            prompt = draft.text
            images = draft.images
            if Demo.active, Demo.scene == "new-session-files" {
                prompt = l.t("Сверь экран оплаты с макетом", "Compare the checkout screen with the mockup")
                images = ["ledger-api", "atlas-web"].compactMap { Demo.dir.map { d in URL(fileURLWithPath: d + "/icons") }?.appendingPathComponent($0 + ".png") }
                direct = true
            }
            if Demo.active, Demo.scene == "new-session-resume" { mode = .resume }
            if Demo.active, Demo.scene == "new-session-parallel" { mode = .parallel }
            if Demo.active, Demo.scene == "new-session-terminal" { terminal = true }
        }
        .onDisappear { ui.newSessionDraft = opened ? SheetDraft() : SheetDraft(text: prompt, images: images) }
        // "спрашивать каждый раз": выбранный маршрут в те же direct и subscription, что открытие ниже
        .onChange(of: asked) {
            direct = AskRoute.direct(asked)
            subscription = AskRoute.subscription(asked)
        }
        // у агентов и терминала свои маршруты по умолчанию: выбор агента меняет и маршрут
        .onChange(of: routeTarget) { defaultRoute() }
        .onChange(of: agent) {
            if agent != .claude && mode == .parallel { mode = .new }
            resetResumeIfNothingToContinue()
        }
        // у продолжаемой сессии свой маршрут: берем его, когда выбрали продолжение, и отпускаем, когда передумали
        .onChange(of: mode) { old, new in if old == .resume || new == .resume { defaultRoute() } }
        .onChange(of: projectPath) {
            resetResumeIfNothingToContinue()
            if mode == .resume { defaultRoute() }
        }
    }

    private func placeholder(_ last: AppState.Session?) -> String {
        if terminal { return l.t("Терминал откроется в папке проекта, запрос ему не нужен", "The terminal opens in the project folder, no request needed") }
        if mode == .resume {
            let title = last.map { $0.title.isEmpty ? l.untitled : $0.title } ?? l.untitled
            return l.t("Продолжится сессия \"\(title)\"", "Resumes the session \"\(title)\"")
        }
        return mode == .parallel ? l.t("Задача для второго Claude", "A task for the second Claude")
            : l.t("Что сделать в этой сессии", "What this session should do")
    }

    private func startsOff(_ last: AppState.Session?) -> Set<StartMode> {
        if terminal { return [.new, .resume, .parallel] }
        return Set((last == nil ? [.resume] : []) + (agent == .claude ? [] : [.parallel]))
    }

    private var routeTarget: RouteTarget { terminal ? .terminal : RouteTarget(agent) }
    /// --model во флагах запуска Ori в настройках: он сильнее выбора, строки модели тогда нет.
    private var oriFlagModel: String? { OriModels.flagModel(AgentPrefs.flags(.ori)) }
    /// Новая сессия Ori без модели не открывается: иначе Ori взял бы openrouter/auto.
    private var needsModel: Bool { !terminal && agent == .ori && mode != .resume && oriFlagModel == nil && oriModel.isEmpty }

    private func defaultRoute() {
        if mode == .resume, let last = lastSession, let project {
            let spec = LaunchSpec.resume(last, project: project, state: backend.state)
            if spec.routeRemembered, backend.state.proxy?.configured == true {
                direct = spec.direct
                subscription = spec.subscription
                asked = backend.state.askRoute(routeTarget) ? AskRoute.key(direct: spec.direct, subscription: spec.subscription) : nil
                return
            }
        }
        direct = backend.state.routeDirect(routeTarget)
        subscription = direct ? nil : backend.state.defaultSubscription(routeTarget)
        asked = nil
    }

    /// У этого агента в этом проекте продолжать нечего: выбор возвращается к новой сессии.
    private func resetResumeIfNothingToContinue() {
        if mode == .resume && lastSession == nil { mode = .new }
    }

    private func open(project: AppState.Project?, last: AppState.Session?) {
        guard let project else { return }
        if terminal {
            workspace.openTerminal(name: project.name, path: project.path, direct: direct, state: backend.state,
                                   subscription: subscription)
            dismiss()
            return
        }
        var spec = LaunchSpec(projectName: project.name, projectPath: project.path, agent: agent, direct: direct,
                              subscription: direct ? nil : subscription)
        spec.remoteControl = remoteControl && agent == .claude
        if mode != .resume { spec.images = images.map(\.path) }
        if agent == .ori && mode != .resume && oriFlagModel == nil && !oriModel.isEmpty {
            spec.oriModel = oriModel
            OriModels.remember(oriModel)
        }
        switch mode {
        case .new:
            spec.firstPrompt = prompt
        case .resume:
            if let last {
                // в папке самой сессии: она могла начаться в подпапке проекта
                let saved = LaunchSpec.resume(last, project: project, state: backend.state)
                spec.projectPath = saved.projectPath
                spec.resumeId = last.id
                spec.strict = saved.strict
            }
        case .parallel:
            // ветку и worktree делает agentmeister parallel --prepare, а вкладку с задачей открываем сами
            busy = true
            error = nil
            let forkSid = fork ? forkSource : nil
            Task {
                error = await workspace.openParallel(spec, project: project, task: prompt, forkSid: forkSid, state: backend.state, l: l)
                busy = false
                if error == nil {
                    opened = true
                    dismiss()
                }
            }
            return
        }
        workspace.open(spec)
        // продолжение идет без запроса: набранное осталось неиспользованным
        opened = mode == .new
        dismiss()
    }
}

/// Лист параллельной задачи: только Claude Code, своя ветка и worktree, вкладка встает подзадачей агента
/// этого проекта. Агента здесь не выбрать: Codex подзадачей не бывает, а терминалу worktree не нужен.
struct ParallelSheet: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.dismiss) private var dismiss
    let initialProject: String?

    @State private var projectPath = ""
    @State private var direct = false
    @State private var subscription: String?
    /// Маршрут в режиме "спрашивать каждый раз": vps, vps:<имя> или direct, nil пока не выбран.
    @State private var asked: String?
    @State private var fork = false
    @State private var task = ""
    @State private var opened = false
    @State private var busy = false
    @State private var error: String?
    @FocusState private var taskFocused: Bool

    var l: L { L(backend.state.lang) }

    private var project: AppState.Project? { backend.state.projects.first { $0.path == projectPath } }

    /// Сессия текущей вкладки, если это Claude в этом проекте: задача может начать с копией ее разговора.
    private var forkSource: String? {
        guard let tab = workspace.current.map({ workspace.root(of: $0) }), tab.spec.utility == nil, tab.spec.agent == .claude,
              backend.state.project(containing: tab.spec.projectPath)?.path == projectPath else { return nil }
        return tab.sessionId
    }

    var body: some View {
        let exit = backend.state.proxy?.exit
        let trimmed = task.trimmingCharacters(in: .whitespacesAndNewlines)
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(l.t("Параллельная задача", "Parallel task")).font(.system(size: 17, weight: .semibold))
                Text(l.t("Claude Code в своей ветке и worktree. Вкладка встанет подзадачей агента этого проекта.",
                         "Claude Code in its own branch and worktree. The tab joins this project's agent as a subtask."))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.muted)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
                GridRow {
                    Text(l.project).foregroundStyle(Ink.muted).frame(width: 104, alignment: .leading)
                    Picker(l.project, selection: $projectPath) {
                        ForEach(backend.state.projects.filter { !$0.isHome }) { p in Text(p.name).tag(p.path) }
                    }
                    .labelsHidden()
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if backend.state.askRoute(.claude) {
                    // "спрашивать каждый раз": маршрут не выбран, пока не нажмешь
                    GridRow {
                        Text(l.route).foregroundStyle(Ink.muted)
                        AskRouteCapsule(route: $asked)
                    }
                } else {
                    GridRow {
                        Text(l.route).foregroundStyle(Ink.muted)
                        SegmentedCapsule(selection: $direct, options: [
                            (false, l.t("Через proxy", "Via proxy") + (exit.map { " " + $0 } ?? ""), Ink.teal),
                            (true, l.directly, Ink.direct),
                        ])
                    }
                    if !direct, let subs = backend.state.proxy?.choices, !subs.isEmpty {
                        GridRow {
                            Text(l.t("Подписка", "Subscription")).foregroundStyle(Ink.muted)
                            SubscriptionPicker(selection: $subscription, subscriptions: subs)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text(l.t("Задача", "Task")).foregroundStyle(Ink.muted)
                    Spacer(minLength: 8)
                    TranslateFieldButton(text: $task)
                }
                TextEditor(text: $task)
                    .font(.system(size: 12, design: .monospaced))
                    .scrollContentBackground(.hidden)
                    .focused($taskFocused)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .frame(height: 96)
                    .background(RoundedRectangle(cornerRadius: 16).fill(Ink.card))
                    .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Ink.buttonBorder))
                    .overlay(alignment: .topLeading) {
                        if task.isEmpty {
                            Text(l.t("Что сделать в своей ветке", "What to do in its own branch"))
                                .font(.system(size: 12, design: .monospaced))
                                .foregroundStyle(Ink.faint)
                                .padding(.horizontal, 15)
                                .padding(.vertical, 8)
                                .allowsHitTesting(false)
                        }
                    }
                Toggle(l.t("С копией этого разговора, второй Claude знает все, что уже обсудили",
                           "With a copy of this conversation, so the second Claude knows everything said so far"),
                       isOn: $fork)
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.muted)
                    .disabled(forkSource == nil)
                    .help(forkSource == nil ? l.t("Нужна открытая вкладка Claude в этом проекте", "Needs an open Claude tab in this project") : "")
            }
            if direct {
                DirectWarning(text: l.directWarning)
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red)
            }
            HStack(spacing: 8) {
                Spacer()
                PillButton(title: l.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Начать  ⌘↩", "Start  ⌘↩"), prominent: true, busy: busy) { start() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(project == nil || busy || backend.state.askRoute(.claude) && asked == nil || trimmed.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
        .onAppear {
            let projects = backend.state.projects.filter { !$0.isHome }
            projectPath = initialProject.flatMap { p in backend.state.project(containing: p) }.flatMap { $0.isHome ? nil : $0.path }
                ?? projects.first?.path ?? ""
            // параллельная задача идет в Claude Code
            direct = backend.state.routeDirect(.claude)
            subscription = direct ? nil : backend.state.defaultSubscription(.claude)
            taskFocused = true
            task = ui.parallelDraft.text
        }
        .onDisappear { ui.parallelDraft = opened ? SheetDraft() : SheetDraft(text: task) }
        // "спрашивать каждый раз": выбранный маршрут в те же direct и subscription, что открытие ниже
        .onChange(of: asked) {
            direct = AskRoute.direct(asked)
            subscription = AskRoute.subscription(asked)
        }
        .onChange(of: projectPath) { if forkSource == nil { fork = false } }
    }

    private func start() {
        guard let project else { return }
        var spec = LaunchSpec(projectName: project.name, projectPath: project.path, agent: .claude, direct: direct,
                              subscription: direct ? nil : subscription)
        spec.remoteControl = backend.state.remoteControlDefault
        busy = true
        error = nil
        let forkSid = fork ? forkSource : nil
        Task {
            error = await workspace.openParallel(spec, project: project, task: task, forkSid: forkSid, state: backend.state, l: l)
            busy = false
            if error == nil {
                opened = true
                dismiss()
            }
        }
    }
}

/// Ответ agentmeister parallel --prepare.
struct ParallelJob: Decodable {
    let path: String?
    let branch: String?
    let prompt: String?
    let flags: [String]?
    let error: String?
}

extension Workspace {
    /// Почему ветки и worktree нет, словами agentmeister.
    struct ParallelError: Error { let text: String }

    /// Ветка, worktree и вкладка для задачи: их делает agentmeister parallel --prepare, открывает ее тот, кто просил.
    func prepareParallel(_ spec: LaunchSpec, project: AppState.Project, task: String, forkSid: String? = nil,
                         l: L) async -> Result<LaunchSpec, ParallelError> {
        var args = ["parallel", task, "-p", project.path, "--prepare"]
        if let forkSid { args += ["--fork-sid", forkSid] }
        let job: ParallelJob? = await Backend.json(args)
        guard let job, job.error == nil, let path = job.path else {
            return .failure(.init(text: job?.error ?? l.t("Не получилось сделать worktree", "Couldn't create the worktree")))
        }
        var parallel = spec
        parallel.projectName = project.name + " · " + (job.branch ?? "")
        parallel.projectPath = path
        parallel.firstPrompt = job.prompt ?? task
        parallel.extraFlags = job.flags ?? []
        return .success(parallel)
    }

    /// Параллельная задача в новой вкладке. Задача из вкладки этого же проекта встает подзадачей ее агента.
    /// Возвращает текст ошибки.
    func openParallel(_ spec: LaunchSpec, project: AppState.Project, task: String, forkSid: String? = nil,
                      state: AppState, l: L) async -> String? {
        var parallel: LaunchSpec
        switch await prepareParallel(spec, project: project, task: task, forkSid: forkSid, l: l) {
        case .failure(let e): return e.text
        case .success(let ready): parallel = ready
        }
        if let current, current.spec.utility == nil, state.project(containing: current.spec.projectPath)?.path == project.path {
            parallel.parent = root(of: current).id
        }
        open(parallel)
        return nil
    }
}

/// Сегментный переключатель-капсула из макета: дорожка и светлый ползунок у выбранного.
/// Обычный делит доступную ширину поровну, compact берет ширину по подписям (контрол у правого края ряда).
struct SegmentedCapsule<T: Hashable>: View {
    @Binding var selection: T
    let options: [(T, String, Color?)]
    var compact = false
    /// Значки перед подписями.
    var icon: ((T) -> AgentBadge)?
    /// Сегменты, которые сейчас не выбрать.
    var disabled: Set<T> = []

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                let on = option.0 == selection
                Button {
                    selection = option.0
                } label: {
                    HStack(spacing: 6) {
                        if let icon { icon(option.0).opacity(on ? 1 : 0.75).accessibilityHidden(true) }
                        Text(option.1)
                            .fontWeight(.medium)
                            .foregroundStyle(on ? (option.2 ?? Ink.strong) : Ink.muted)
                            .lineLimit(compact ? 1 : nil)
                    }
                        .padding(.horizontal, compact ? (icon == nil ? 14 : 11) : 0)
                        .frame(maxWidth: compact ? nil : .infinity)
                        .frame(height: 30)
                        .background(Capsule().fill(on ? Ink.thumb : .clear).shadow(color: .black.opacity(on ? 0.2 : 0), radius: 3, y: 1))
                        .contentShape(Capsule())
                }
                .buttonStyle(.hoverCapsule())
                .disabled(disabled.contains(option.0))
                .opacity(disabled.contains(option.0) ? 0.45 : 1)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Ink.chip))
    }
}


extension Workspace {
    /// Запуск в один клик с маршрутом по умолчанию: палитра, меню проекта, продолжение сессии. В режиме
    /// "спрашивать каждый раз" вместо вкладки открывается лист ⌘T для этого запуска, маршрут выбирают там.
    /// Сессию, уже открытую во вкладке или в другом окне, open просто покажет, спрашивать там нечего.
    /// choose: спросить маршрут в любом режиме, прежний при этом уже выбран.
    func launch(_ spec: LaunchSpec, state: AppState, ui: UIState, choose: Bool = false) {
        if spec.needsOriModel { return askOriModel(project: spec.projectPath, ui: ui) }
        let alreadyOpen = spec.resumeId.map { sid in liveElsewhere.contains(sid) || tabs.contains { $0.sessionId == sid && $0.running } } ?? false
        guard choose || state.askRoute(spec.routeTarget) || spec.lostProxy(state), !alreadyOpen else { return open(spec) }
        ui.choosingRoute = choose
        ui.pendingLaunch = spec
        ui.showNewTab = true
    }

    /// Ori Code без модели: вместо вкладки на openrouter/auto лист New session с Ori и выбором модели.
    func askOriModel(project: String, ui: UIState) {
        ui.newSessionProject = project
        ui.newSessionAgent = .ori
        ui.showNewSession = true
    }

    /// Терминал в один клик с маршрутом по умолчанию, как launch.
    func launchTerminal(name: String, path: String, state: AppState, ui: UIState) {
        launch(.terminal(name: name, path: path, direct: state.routeDirect(.terminal),
                         subscription: state.defaultSubscription(.terminal)), state: state, ui: ui)
    }
}

/// Маршрут в режиме "спрашивать каждый раз": ключи как у agentmeister proxy remember. vps значит по очереди
/// по всем подпискам, vps:<имя> только одна, direct напрямую.
enum AskRoute {
    static func options(_ state: AppState, _ l: L) -> [(String?, String, Color?)] {
        let proxy = state.proxy
        let subs = proxy?.choices ?? []
        var out: [(String?, String, Color?)] = subs.isEmpty
            ? [("vps", l.t("Через proxy", "Via proxy") + (proxy?.exit.map { " " + $0 } ?? ""), Ink.teal)]
            : [("vps", l.t("По очереди", "In order"), Ink.teal)]
        for s in subs {
            out.append(("vps:" + s.name, s.name + ((s.exit ?? s.country).map { " " + $0 } ?? ""), Ink.teal))
        }
        out.append(("direct", l.directly, Ink.direct))
        return out
    }

    static func direct(_ route: String?) -> Bool { route == "direct" }

    static func subscription(_ route: String?) -> String? {
        guard let route, route.hasPrefix("vps:") else { return nil }
        return String(route.dropFirst(4))
    }

    /// Ключ маршрута вкладки: так лист показывает выбранным маршрут, с которым она уже шла.
    static func key(direct: Bool, subscription: String?) -> String {
        direct ? "direct" : subscription.map { "vps:" + $0 } ?? "vps"
    }

    /// Следующий маршрут по ⇥, без выбранного первый.
    static func next(after route: String?, _ state: AppState, _ l: L) -> String? {
        let keys = options(state, l).map(\.0)
        guard let route, let i = keys.firstIndex(of: route) else { return keys.first ?? nil }
        return keys[(i + 1) % keys.count]
    }
}

/// Строка маршрута без предвыбора для режима "спрашивать каждый раз": по очереди, каждая подписка, напрямую.
struct AskRouteCapsule: View {
    @EnvironmentObject var backend: Backend
    @Binding var route: String?

    var body: some View {
        let l = L(backend.state.lang)
        SegmentedCapsule(selection: $route, options: AskRoute.options(backend.state, l))
            .accessibilityLabel(l.t("Маршрут", "Route"))
    }
}

/// Через какую подписку proxy идет новая сессия: по очереди по всем (просто -x) или только одна (-x <имя>).
/// Показывается, только когда подписок больше одной.
struct SubscriptionPicker: View {
    @Environment(\.appLang) private var lang
    @Binding var selection: String?
    let subscriptions: [AppState.Proxy.Subscription]

    var body: some View {
        let l = L(lang)
        let cascade = subscriptions.filter { $0.inCascade != false }.map(\.name)
        Picker(l.t("Подписка", "Subscription"), selection: $selection) {
            Text(l.t("По очереди: ", "In order: ") + cascade.joined(separator: ", ")).tag(String?.none)
            Divider()
            ForEach(subscriptions, id: \.name) { s in
                Text(l.t("Только ", "Only ") + s.name + ((s.exit ?? s.country).map { " " + $0 } ?? "")).tag(Optional(s.name))
            }
        }
        .labelsHidden()
        .fixedSize()
        .help(l.t("По очереди: следующая подписка, когда в прошлой нет живых серверов. Только одна: без перехода на другие.",
                  "In order: the next subscription when the previous has no live servers. Only one: no switching."))
    }
}


/// Перестановка перетаскиванием: тащимый элемент встает на место того, над которым оказался, сразу, без
/// ожидания отпускания. Тащимый id живет в общем состоянии ряда, потому что onDrag его иначе не отдает.
struct ReorderDrop: DropDelegate {
    let target: String
    @Binding var dragging: String?
    let move: (String, String) -> Void

    /// Когда начали тащить проект. Перетаскивание, брошенное мимо списка, performDrop не получает, и dragging
    /// оставался бы: чужой текст, протащенный над строкой позже, переставил бы проект. Через минуту он не в счет.
    nonisolated(unsafe) static var began = Date.distantPast

    func dropEntered(info: DropInfo) {
        guard let from = dragging, from != target, Date().timeIntervalSince(Self.began) < 60 else { return }
        withAnimation(.snappy(duration: 0.2)) { move(from, target) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}
