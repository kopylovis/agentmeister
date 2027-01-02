import AppKit
import Combine
import SwiftUI

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var terminalKeyMonitor: Any?
    private var updateObserver: Any?
    /// Выход уже подтвердили в вопросе у крестика окна, второй раз не спрашиваем.
    private var quitConfirmed = false
    /// Перезапуск из меню уже спросил о занятых агентах: выход идет без второго вопроса.
    @MainActor static var restarting = false
    /// Выход отменили, когда окон уже не было. Закрытие самого вопроса AppKit считает закрытием последнего окна
    /// и снова начинает выход, поэтому до следующего открытия главного окна приложение само не завершается.
    private var stayWithoutWindows = false
    private var closeObserver: Any?

    @MainActor
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Пока приложение собирается как исполняемый файл без .app, macOS сама не дает ему Dock и меню
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        Appearance.apply(UserDefaults.standard.string(forKey: Appearance.key) ?? "system")
        // крестик главного окна спрашивает про работающих агентов до закрытия. Перехват ставится после каждого
        // обработанного события: крестик фонового окна жмут, не делая окно ключевым, а SwiftUI может пересоздать
        // кнопки заголовка. Проверка дешевая, окон несколько
        updateObserver = NotificationCenter.default.addObserver(forName: NSApplication.didUpdateNotification, object: nil,
                                                                queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.guardCloseButtons()
                Self.noteMainWindow()
            }
        }
        terminalKeyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .keyUp, .flagsChanged]) { event in
            event.type == .keyDown ? AppTerminalView.handleTerminalKey(event) : AppTerminalView.handleTerminalRelease(event)
        }
        // последнее окно закрыли, а приложение остается в строке меню: значок в Dock убирается
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: nil,
                                                               queue: .main) { _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    // окно закрыл код, а не щелчок: события, после которого пришел бы didUpdate, не будет
                    Self.noteMainWindow()
                    Self.hideFromDockIfNoWindows()
                }
            }
        }
        // демо для скриншотов не трогает систему: ни горячей клавиши, ни команды в PATH, ни обновлений
        if Demo.active { return }
        // ⌃⌥Space (или свое сочетание из настроек) из любого приложения показывает Agentmeister
        HotKey.shared.apply()
        // команда agentmeister в терминале из встроенного CLI, если ее еще нигде нет
        DispatchQueue.global(qos: .utility).async { LoginEnvironment.linkCommand() }
        Updates.shared.start()
        // после обновления приложения подтянуть agentmeister и promptsill из Homebrew, если они оттуда
        BrewSync.start()
        // удаленный доступ с телефона: мост подключается к ретранслятору, если он включен в настройках
        NetworkWatch.shared.start()
        RemoteBridge.shared.start()
    }

    /// Закрытое окно завершает приложение, если в Настройках не включено "Оставаться в строке меню".
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        !MenuBarPrefs.keepsRunning && !stayWithoutWindows
    }

    /// Выход останавливает всех агентов. Если кто-то из них может сейчас работать, сначала спрашиваем.
    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if Self.restarting { return .terminateNow }
        guard InputEditorWindow.mayQuit() else {
            quitConfirmed = false
            return .terminateCancel
        }
        if quitConfirmed { return .terminateNow }
        let work = Self.runningWork()
        if work.isEmpty || Self.confirmQuit(work) { return .terminateNow }
        if !NSApp.windows.contains(where: Self.isMain) { stayWithoutWindows = true }
        return .terminateCancel
    }

    /// Обычное окно приложения с заголовком: главное, настройки, сессии. Панель строки меню и листы не в счет.
    private static func isAppWindow(_ window: NSWindow) -> Bool {
        // свернутое в Dock окно тоже открыто: без значка в Dock его было бы не вернуть
        (window.isVisible || window.isMiniaturized) && window.styleMask.contains(.titled) && !(window is NSPanel)
            && window.sheetParent == nil
    }

    /// Окон не осталось, а приложение остается в строке меню: оно уходит из Dock и из переключателя ⌘⇥, агенты
    /// во вкладках работают дальше. Открытое окно вернет значок (guardCloseButtons).
    @MainActor private static func hideFromDockIfNoWindows() {
        guard !Demo.active, MenuBarPrefs.keepsRunning, NSApp.activationPolicy() == .regular,
              !NSApp.windows.contains(where: isAppWindow) else { return }
        NSApp.setActivationPolicy(.accessory)
    }

    /// Главное окно: id сцены "main", в демо заголовок "Agentmeister Demo".
    private static func isMain(_ window: NSWindow) -> Bool {
        window.isVisible && (window.identifier?.rawValue.hasPrefix("main") == true || ["Agentmeister", "Agentmeister Demo"].contains(window.title))
    }

    /// Главное окно закрыли, свернули или вернули. Без него вкладок никто не видит, и уведомлять надо обо всех, даже если
    /// само приложение впереди, например с окном настроек.
    @MainActor private static func noteMainWindow() {
        let shown = NSApp.windows.contains(where: isMain)
        guard let workspace = Workspace.main, workspace.windowShown != shown else { return }
        workspace.windowShown = shown
        workspace.writeFront(active: NSApp.isActive)
    }

    /// Вкладки, где что-то еще идет, и что именно.
    @MainActor static func runningWork() -> [(title: String, work: RunningWork)] {
        guard !Demo.active else { return [] }
        return (Workspace.main?.tabs ?? []).map { ($0.title, RunningWork($0)) }.filter { !$0.work.isEmpty }
    }

    /// Строка на вкладку: «Повторы вебхуков»: запущено npm run dev.
    @MainActor static func describe(_ work: [(title: String, work: RunningWork)], _ l: L) -> String {
        let shown = work.prefix(5).map { l.t("«\($0.title)»: ", "“\($0.title)”: ") + $0.work.text(l) }
        let more = work.count - shown.count
        return (shown + (more > 0 ? [l.t("И еще вкладок: \(more).", "And \(more) more tab(s).")] : [])).joined(separator: "\n")
    }

    /// Может ли агент во вкладке быть посреди ответа. У Claude Code это статус busy из реестра. У Codex
    /// статус waiting бывает и посреди хода, поэтому смотрим на экран: там "Working (12s • esc to interrupt)".
    /// У Ori Code статус с его сервера (Workspace.trackOri). Остальные агенты без такого признака считаются занятыми, пока жив их процесс.
    @MainActor static func isBusy(_ tab: TerminalTab) -> Bool {
        guard tab.running, tab.spec.utility == nil else { return false }
        switch tab.spec.agent {
        case .claude: return tab.status == "busy"
        case .codex: return screenShows("to interrupt)", in: tab.view)
        // статус Ori с его сервера; пока он неизвестен, вкладка считается занятой
        case .ori: return tab.status == "busy" || tab.status == nil
        default: return true
        }
    }

    /// Вопрос перед закрытием вкладки, в которой агент может быть посреди ответа: как confirmQuit при выходе.
    @MainActor static func confirmClose(_ tab: TerminalTab, _ work: RunningWork) -> Bool {
        let l = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en")
        return TerminalTab.confirm(Question(title: l.t("Закрыть вкладку «\(tab.title)»?", "Close the “\(tab.title)” tab?"),
                                            text: work.text(l) + " " + (tab.spec.terminal ? l.t("Все это остановится.", "All of it stops.")
                                                                        : l.t("Все это остановится, переписка сохранится.", "All of it stops, the transcript is kept.")),
                                            button: l.t("Закрыть", "Close"), destructive: true))
    }

    /// Есть ли текст на живом экране терминала (нижние строки, даже если вывод прокручен вверх).
    @MainActor private static func screenShows(_ text: String, in view: AppTerminalView) -> Bool {
        guard let viewport = view.terminalContentSnapshot(region: .viewport) else { return false }
        let top = viewport.liveTopRow
        let rows = view.terminalContentSnapshot(region: .rows(top..<(top + viewport.dimensions.rows)))?.rows ?? []
        return rows.contains { $0.text.contains(text) }
    }

    @MainActor private static func confirmQuit(_ work: [(title: String, work: RunningWork)]) -> Bool {
        let l = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en")
        return Question(title: l.t("Закрыть Agentmeister?", "Quit Agentmeister?"),
                        text: describe(work, l) + "\n\n"
                            + l.t("Все это остановится. Переписки сохранятся, вкладки вернутся при следующем запуске.",
                                  "All of it stops. Transcripts are kept and tabs come back next launch."),
                        button: l.t("Закрыть", "Quit"), destructive: true).ask()
    }

    /// Крестик главного окна ведет в closeMain. Раньше окно закрывалось сразу, приложение без окон шло к выходу,
    /// и Отмена в вопросе оставляла его без окна: закрытие самого вопроса снова запускало выход, и так по кругу.
    @MainActor private func guardCloseButtons() {
        // окно снова открыли из строки меню, горячей клавишей или ссылкой: вернуть значок в Dock и меню приложения
        if NSApp.activationPolicy() != .regular, NSApp.windows.contains(where: Self.isAppWindow) {
            NSApp.setActivationPolicy(.regular)
            NSApp.activate()
        }
        for window in NSApp.windows where Self.isMain(window) {
            stayWithoutWindows = false
            guard let button = window.standardWindowButton(.closeButton), button.action != #selector(closeMain(_:)) else { continue }
            button.target = self
            button.action = #selector(closeMain(_:))
        }
    }

    /// Окно закрывается сразу, если выхода не будет: приложение остается в строке меню или открыто другое окно.
    /// Иначе при работающих агентах сначала вопрос, и Отмена оставляет окно на месте.
    @MainActor @objc private func closeMain(_ sender: NSButton) {
        guard let window = sender.window else { return }
        let others = NSApp.windows.contains { $0 !== window && $0.isVisible && $0.styleMask.contains(.titled) }
        let work = MenuBarPrefs.keepsRunning || others ? [] : Self.runningWork()
        guard !work.isEmpty else { window.close(); return }
        guard Self.confirmQuit(work) else { return }
        quitConfirmed = true
        NSApp.terminate(nil)
    }

    /// Закрыть и открыть приложение заново (разрешение Записи экрана действует только после перезапуска).
    /// Помощник ждет выхода. Если выход отменили в вопросе о сессиях, terminate возвращается: помощник
    /// снимается, а resumeKey (шаг мастера после перезапуска) убирается, иначе он сработал бы через дни.
    @MainActor static func relaunch(resumeKey: String? = nil) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        // собранный бинарник без .app (разработка) запускается сам, .app открывается через open
        let start = Bundle.main.bundleURL.pathExtension == "app" ? "/usr/bin/open \"$0\"" : "\"$0\" >/dev/null 2>&1 &"
        let target = Bundle.main.bundleURL.pathExtension == "app" ? Bundle.main.bundlePath
                                                                  : (Bundle.main.executablePath ?? Bundle.main.bundlePath)
        task.arguments = ["-c", "for i in $(seq 300); do kill -0 \(getpid()) 2>/dev/null || { \(start); exit 0; }; sleep 0.2; done",
                          target]
        try? task.run()
        quit()
        task.terminate()
        if let resumeKey { UserDefaults.standard.removeObject(forKey: resumeKey) }
    }

    /// Выйти, даже если открыт лист. С листом macOS молча отменяет terminate и applicationShouldTerminate не зовет:
    /// перезапуск из мастера первого запуска, который сам лист, не делал ничего. О занятых агентах вопрос остается.
    @MainActor static func quit() {
        allowQuit(over: NSApp.windows)
        NSApp.terminate(nil)
    }

    @MainActor static func allowQuit(over windows: [NSWindow]) {
        for window in windows { window.preventsApplicationTerminationWhenModal = false }
    }

    func applicationWillTerminate(_ notification: Notification) {
        if Demo.active { return }
        if let terminalKeyMonitor { NSEvent.removeMonitor(terminalKeyMonitor) }
        // обычный выход: при следующем запуске вкладки откроются без вопроса
        UserDefaults.standard.set(true, forKey: Workspace.cleanExitKey)
        // окно закрылось: уведомления снова нужны для всех вкладок
        let front = (AppDirs.cache as NSString).appendingPathComponent("app/front.json")
        try? FileManager.default.removeItem(atPath: front)
        // спящие вкладки в следующий раз откроются как обычные
        AsleepTab.write([], to: TabFiles.standard.asleep)
    }
}

/// Объекты приложения. App держит их через этот объект, а не через @StateObject каждого: иначе любая публикация
/// Backend (статус сессии меняется раз в несколько секунд, пока агенты работают) пересобирала бы все сцены и меню.
/// Сцены зависят только от языка, поэтому App перерисовывается, только когда он сменился.
@MainActor
final class AppRoot: ObservableObject {
    let backend = Backend()
    let workspace = Workspace()
    let ui = UIState()
    private var languageWatch: AnyCancellable?

    init() {
        workspace.ui = ui
        workspace.startTicking(backend)
        languageWatch = backend.$state.map(\.lang).removeDuplicates().dropFirst().sink { [weak self] _ in
            self?.objectWillChange.send()
        }
    }
}

@main
struct AgentmeisterApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var root = AppRoot()
    /// Значок в строке меню, выключается в Настройках > Основные.
    @AppStorage(MenuBarPrefs.showKey) private var showMenuBar = true

    private var backend: Backend { root.backend }
    private var workspace: Workspace { root.workspace }
    private var ui: UIState { root.ui }

    init() {
        // до AppRoot: Backend и вкладки еще не созданы
        Demo.refuseIfUnavailable()
    }

    var body: some Scene {
        Window("Agentmeister", id: "main") {
            MainView()
                .environmentObject(backend)
                .environment(\.appLang, backend.state.lang)
                .environmentObject(SettingsState.shared)
                .environmentObject(workspace)
                .environmentObject(ui)
        }
        .windowStyle(.hiddenTitleBar)
        Window(L(backend.state.lang).t("О программе", "About Agentmeister"), id: "about") {
            AboutView()
                .environmentObject(backend)
                .environment(\.appLang, backend.state.lang)
                .environmentObject(SettingsState.shared)
                .environmentObject(ui)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        Window(L(backend.state.lang).t("Сессии", "Sessions"), id: "library") {
            LibraryView()
                .environmentObject(backend)
                .environment(\.appLang, backend.state.lang)
                .environmentObject(SettingsState.shared)
                .environmentObject(workspace)
                .environmentObject(ui)
        }
        .defaultSize(width: 1180, height: 720)
        // изменения рабочей копии: одно окно на репозиторий, клик по другому файлу того же репозитория
        // прокручивает уже открытое окно
        WindowGroup(L(backend.state.lang).t("Изменения", "Changes"), id: "changes", for: String.self) { $root in
            ChangesWindow(root: root ?? "")
                .environmentObject(backend)
                .environment(\.appLang, backend.state.lang)
                .environmentObject(SettingsState.shared)
                .environmentObject(workspace)
                .environmentObject(ui)
        }
        .defaultSize(width: 1060, height: 680)
        // привязка только для чтения: MenuBarExtra сам пишет в isInserted при каждом обновлении сцены, запись
        // в @AppStorage снова перестраивает сцену, и главный поток крутился в этом цикле без конца. Значок
        // включает и выключает только переключатель в Настройках.
        MenuBarExtra(isInserted: Binding(get: { showMenuBar && !Demo.active }, set: { _ in })) {
            MenuBarPanel()
                .environmentObject(backend)
                .environment(\.appLang, backend.state.lang)
                .environmentObject(SettingsState.shared)
                .environmentObject(workspace)
                .environmentObject(ui)
        } label: {
            MenuBarLabel(backend: backend, workspace: workspace)
        }
        .menuBarExtraStyle(.window)
        Settings {
            SettingsView()
                .environmentObject(backend)
                .environment(\.appLang, backend.state.lang)
                .environmentObject(SettingsState.shared)
                .environmentObject(workspace)
                .environmentObject(ui)
        }
        .windowStyle(.hiddenTitleBar)
        .commands {
            AppCommands(backend: backend, workspace: workspace, ui: ui, l: L(backend.state.lang))
        }
    }
}

/// Меню приложения. Следит за вкладками, окном и сочетаниями клавиш, но не за Backend: состояние сессий меню
/// читает в момент нажатия, а язык приходит от App.
struct AppCommands: Commands {
    let backend: Backend
    @ObservedObject var workspace: Workspace
    @ObservedObject var ui: UIState
    let l: L
    /// Меню перестраивается, когда в настройках поменяли сочетание
    @ObservedObject private var shortcuts = ShortcutStore.shared
    /// Окно управляет другим Mac: вкладка этого скрыта, и ни одна команда до нее дойти не должна. Каждое действие
    /// сначала идет через mode.run.
    @ObservedObject private var mode = RemoteMacMode.shared

    private func find(_ action: NSTextFinder.Action) {
        if mode.active { mode.feed?.find.find(action) } else { workspace.visibleTab?.find(action) }
    }

    /// Есть ли куда переходить ⌘↑ и ⌘↓: впереди главное окно с вкладкой агента, а не экран проекта.
    private var promptsReady: Bool {
        guard let tab = workspace.visibleTab, ui.mainKey else { return false }
        return tab.spec.claudeSession || (tab.spec.codexSession && tab.view.terminalInputStateSnapshot()?.isAlternateBuffer == false)
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            AboutCommand(l: l)
        }
        CommandGroup(after: .appInfo) {
            UpdateCommands(l: l)
            RestartCommand(l: l)
        }
        CommandGroup(replacing: .newItem) {
            Button(l.newSession + "…") {
                Workspace.openSheet {
                    if mode.run(.newSession) { return }
                    ui.newSessionProject = workspace.projectInFront
                    ui.showNewSession = true
                }
            }
            .shortcut(.newSession)
            .disabled(mode.disabled(.newSession))
            // лист с выбором агента и маршрута для проекта текущей вкладки. Без вкладок лист новой сессии
            Button(l.newTab + "…") {
                Workspace.openSheet {
                    if mode.run(.newTab) { return }
                    if workspace.visibleTab != nil {
                        ui.showNewTab = true
                    } else {
                        ui.newSessionProject = workspace.projectInFront
                        ui.showNewSession = true
                    }
                }
            }
            .shortcut(.newTab)
            .disabled(mode.disabled(.newTab))
            Button(l.newTerminal) {
                if mode.run(.newTerminal) { return }
                // терминал в проекте текущей вкладки берет ее маршрут. На экране проекта и в превью он в проекте, который
                // там открыт, без вкладок в домашней папке, и маршрут спрашиваем, если так настроено
                if ui.screenOpen || workspace.current == nil {
                    let path = workspace.projectInFront ?? NSHomeDirectory()
                    let name = backend.state.projects.first { $0.path == path }?.name ?? (path as NSString).lastPathComponent
                    Workspace.openSheet { workspace.launchTerminal(name: name, path: path, state: backend.state, ui: ui) }
                } else {
                    workspace.openTerminalHere(state: backend.state)
                }
            }
                .shortcut(.newTerminal)
                .disabled(mode.disabled(.newTerminal))
            // окно браузера без ссылки: где и через какой маршрут, сначала каскад
            Button(l.t("Браузер через proxy…", "Proxy browser…")) {
                Workspace.openSheet {
                    if mode.run(.browser) { return }
                    Workspace.bringMainWindowForward()
                    ui.showBrowser = true
                }
            }
            .shortcut(.browser)
            .disabled(mode.disabled(.browser))
            // только когда впереди главное окно: в Настройках, Сессиях и других окнах ⌘W закрывает само окно,
            // а не вкладку с агентом. Пока открыт экран проекта, выбранная вкладка скрыта под ним,
            // поэтому ⌘W закрывает сам экран и возвращает к вкладке, а ⌘R выключен, чтобы не перезапустить
            // агента, которого не видно.
            Button(mode.active ? l.closeTab + "…" : ui.projectScreen != nil ? l.t("Закрыть экран проекта", "Close project screen")
                   : ui.sessionPreview != nil ? l.t("Закрыть превью сессии", "Close session preview") : l.closeTab) {
                if mode.run(.closeTab) { return }
                if ui.screenOpen { ui.projectScreen = nil } else { workspace.closeAsking(workspace.selected) }
            }
                .shortcut(.closeTab)
                .disabled(!ui.mainKey || (mode.active ? mode.disabled(.closeTab) : !ui.screenOpen && workspace.current == nil))
            Button(l.restart) { if !mode.run(.restart) { workspace.visibleTab?.askRestart() } }
                .shortcut(.restart)
                .disabled(mode.disabled(.restart) || workspace.visibleTab == nil || !ui.mainKey)
            // переход между запросами в выводе Claude Code, как метки в Terminal и iTerm2
            Button(l.t("Предыдущий запрос", "Previous prompt")) { if !mode.run(.previousPrompt) { workspace.visibleTab?.jumpPrompt(forward: false) } }
                .shortcut(.previousPrompt)
                .disabled(!promptsReady)
            Button(l.t("Следующий запрос", "Next prompt")) { if !mode.run(.nextPrompt) { workspace.visibleTab?.jumpPrompt(forward: true) } }
                .shortcut(.nextPrompt)
                .disabled(!promptsReady)
            Divider()
            Button(l.t("Параллельная задача…", "Parallel task…")) {
                Workspace.openSheet {
                    if mode.run(.parallel) { return }
                    ui.newSessionProject = workspace.projectInFront
                    ui.showParallel = true
                }
            }
            .shortcut(.parallel)
            .disabled(mode.disabled(.parallel))
            Button(l.t("Спросить другой проект", "Ask another project")) { if !mode.run(.ask) { workspace.typeInClaude("/ask ") } }
                .shortcut(.ask)
                .disabled(mode.disabled(.ask) || workspace.claudeTab == nil)
            Button(l.t("Снимок окна", "Window screenshot")) { if !mode.run(.shot) { workspace.typeInClaude("/shot ") } }
                .shortcut(.shot)
                .disabled(mode.disabled(.shot) || workspace.claudeTab == nil)
            // на экране проекта и в листах с полем запроса переводит поле, иначе строку ввода вкладки
            Button(l.t("Перевести ввод на английский", "Translate the input to English")) {
                // впереди окно правки ввода (⌘E): переводит текст в нем
                if InputEditorWindow.translateInKeyWindow() { return }
                if mode.run(.translateInput) { return }
                if ui.composerShown { ui.translateComposer += 1 } else { workspace.visibleTab?.translateInput() }
            }
            .shortcut(.translateInput)
            .disabled(mode.active ? mode.disabled(.translateInput) : !ui.composerShown && !(workspace.visibleTab?.canTranslateInput ?? false))
            // строка ввода Claude Code или Codex в окне с обычным редактором, вставки в нем раскрыты целиком
            Button(l.t("Править ввод в окне", "Edit the input in a window")) { if !mode.run(.editInput) { workspace.visibleTab?.editInput() } }
                .shortcut(.editInput)
                .disabled(mode.disabled(.editInput) || ui.composerShown || !(workspace.visibleTab?.canEditInput ?? false))
        }
        // поиск по терминалу текущей вкладки: панель поиска SwiftTerm, ⌘G и ⇧⌘G по совпадениям
        CommandGroup(after: .textEditing) {
            let canFind = ui.mainKey && (mode.active ? mode.canFind : workspace.visibleTab != nil)
            Divider()
            Button(l.t("Найти…", "Find…")) { find(.showFindInterface) }
                .keyboardShortcut("f")
                .disabled(!canFind)
            Button(l.t("Найти следующее", "Find Next")) { find(.nextMatch) }
                .keyboardShortcut("g")
                .disabled(!canFind)
            Button(l.t("Найти предыдущее", "Find Previous")) { find(.previousMatch) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!canFind)
            Button(l.t("Искать выделенное", "Use Selection for Find")) { find(.setSearchString) }
                // ⌘E правит строку ввода в окне (Править ввод в окне)
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(!canFind)
        }
        CommandGroup(after: .windowList) {
            OpenLibraryButton(title: l.t("Сессии", "Sessions"))
            OpenUsageButton(title: l.t("Статистика", "Usage"))
        }
        CommandGroup(before: .sidebar) {
            Button(l.t("Палитра команд", "Command palette")) { Workspace.openSheet { if !mode.run(.palette) { ui.showPalette = true } } }
                .shortcut(.palette)
                .disabled(mode.disabled(.palette))
            Divider()
        }
        CommandGroup(after: .sidebar) {
            Button(l.t("Свернуть или развернуть проекты", "Collapse or expand projects")) { ui.sidebarCollapsed.toggle() }
                .shortcut(.sidebar)
            Button(l.inspector) { if !mode.run(.inspector) { ui.showInspector.toggle() } }
                .shortcut(.inspector)
                .disabled(mode.disabled(.inspector) || ui.inspectorRoom != .fits)
        }
        CommandGroup(replacing: .help) {
            Button(l.t("Что нового", "What's New")) { ui.showNews(history: false) }
                .disabled(WhatsNew.all.isEmpty)
            Button(l.t("История изменений", "Version History")) { ui.showNews(history: true) }
                .disabled(WhatsNew.all.isEmpty)
            Button(l.t("Мастер первого запуска", "First-run setup")) {
                Workspace.openSheet {
                    ui.onboardingStep = 0
                    ui.showOnboarding = true
                }
            }
        }
        CommandMenu(l.t("Вкладки", "Tabs")) {
            ForEach(1..<10) { n in
                Button(l.t("Вкладка \(n)", "Tab \(n)")) {
                    if mode.active { return mode.select(number: n) }
                    ui.projectScreen = nil
                    workspace.select(number: n)
                }
                    .keyboardShortcut(KeyEquivalent(Character(String(n))))
            }
            Divider()
            Button(l.t("Следующая вкладка", "Next tab")) { if !mode.run(.nextTab) { ui.projectScreen = nil; workspace.selectNeighbor(1) } }
                .shortcut(.nextTab)
            Button(l.t("Предыдущая вкладка", "Previous tab")) { if !mode.run(.previousTab) { ui.projectScreen = nil; workspace.selectNeighbor(-1) } }
                .shortcut(.previousTab)
            Button(l.t("К вкладке, которая ждет", "Jump to the waiting tab")) {
                if mode.run(.waitingTab) { return }
                guard let tab = workspace.nextWaiting() else { return }
                workspace.show(tab)
                Workspace.bringMainWindowForward()
            }
            .shortcut(.waitingTab)
            Divider()
            Button(l.t("Вернуть прошлые вкладки", "Reopen previous tabs")) {
                ui.projectScreen = nil
                workspace.reopenPrevious()
            }
            .disabled(mode.active || workspace.previousTabs.isEmpty)
        }
    }
}
