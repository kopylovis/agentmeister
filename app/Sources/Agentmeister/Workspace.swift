import AppKit
import Darwin
import SwiftTerm

/// Вкладки окна. Терминалы живут здесь, а не во view, чтобы переключение вкладок не убивало процессы.
@MainActor
final class Workspace: ObservableObject {
    /// Единственное окно с вкладками: делегат приложения спрашивает у него, есть ли работающие агенты.
    static weak var main: Workspace?

    /// files и routes свои только у тестов: настоящие вкладки и маршруты этого Mac они не трогают.
    init(files: TabFiles? = nil, routes: SessionRoutes? = nil) {
        ownFiles = files
        ownRoutes = routes
        Workspace.main = self
        startTrackingSubtasks()
    }

    @Published var tabs: [TerminalTab] = [] {
        didSet {
            save()
            saveAsleep()
        }
    }
    @Published var selected: UUID? {
        didSet {
            if let tab = watchedTab, tab.rang { tab.rang = false }
            for tab in tabs where tab.id == selected || tab.id == oldValue { tab.lastUsed = Date() }
            save()
        }
    }
    private var restored = false
    /// Вкладки прошлого запуска уже открыты (или их не было). До этого запрос фокуса ждет.
    var restoredTabs: Bool { restored }

    var current: TerminalTab? { tabs.first { $0.id == selected } }

    /// Экран проекта и превью сессии открываются поверх вкладок, знает о них UIState. Связывает их AppRoot.
    weak var ui: UIState?

    /// Вкладка перед глазами. Nil, когда выбранную (current) закрыл экран проекта или превью сессии либо окно управляет
    /// другим Mac. Что относится к вкладке, на которую смотрят (панель справа, действия меню и палитры), спрашивает ее, а
    /// не current.
    var visibleTab: TerminalTab? { visibleTab(remote: RemoteMacMode.shared.active) }

    func visibleTab(remote: Bool) -> TerminalTab? { remote || ui?.screenOpen == true ? nil : current }

    /// Она же, если и само окно на экране: по ней решают, говорить ли о вкладке (уведомления, звонок, звук вопроса). Вид
    /// окна спрашивает visibleTab: свернутое окно вернется тем же, каким было.
    var watchedTab: TerminalTab? { windowShown ? visibleTab : nil }

    /// Главное окно на экране: не закрыто, не свернуто в Dock и не скрыто. Следит за ним AppDelegate.
    var windowShown = true {
        didSet {
            // прозвенела, пока окна не было: теперь ее видно
            if let tab = watchedTab, tab.rang { tab.rang = false }
        }
    }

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
        /// Задача бэклога, с которой начата вкладка.
        var todo: TodoLink?
        /// «Не спать» до этого времени. Nil у обычного «не спать» и в tabs.json старых версий.
        var awakeUntil: Double?
    }

    private let ownFiles: TabFiles?
    private let ownRoutes: SessionRoutes?
    private lazy var files = ownFiles ?? .standard
    private var routes: SessionRoutes { ownRoutes ?? .shared }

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
        // завершившаяся вкладка не перебивает маршрут той же сессии, которая идет в другой
        let running = Set(tabs.filter(\.running).compactMap(\.sessionId))
        routes.remember(tabs.filter { $0.spec.utility == nil && !$0.spec.terminal }.compactMap { tab in
            tab.sessionId.flatMap { tab.running || !running.contains($0) ? ($0, tab.spec) : nil }
        })
        let saved = offline + held.map { SavedTab($0.spec, sessionId: $0.spec.resumeId, selected: $0.selected, id: $0.id) }
            + tabs.filter { $0.spec.utility == nil || $0.spec.terminal }.map {
                SavedTab($0.spec, sessionId: $0.sessionId, selected: $0.id == selected, id: $0.id)
            }
        // зовут и тогда, когда ничего не сменилось: опрос Codex присваивает вкладкам те же значения раз в 5 секунд
        guard saved != lastSaved else { return }
        lastSaved = saved
        SavedTab.write(saved, to: files.current)
    }

    /// Причина баннера прошла: если она вернется, баннер покажется снова, хотя прошлый закрыли.
    func forgetDismissed(_ alert: String) {
        for tab in tabs where tab.dismissedAlerts.contains(alert) { tab.dismissedAlerts.remove(alert) }
    }

    /// Что лежит в tabs.json после последней записи.
    private var lastSaved: [SavedTab]?
    private var lastAsleep: [AsleepTab]?

    /// Спящие вкладки для agentmeister ps: процесса у них нет, и в реестре Claude Code их не видно.
    func saveAsleep() {
        guard restored else { return }
        let list = tabs.compactMap(AsleepTab.init)
        guard list != lastAsleep else { return }
        lastAsleep = list
        AsleepTab.write(list, to: files.asleep)
    }

    /// Когда последний раз смотрели, кому пора спать.
    var sleepCheckedAt = Date.distantPast

    /// Вкладки, чью сессию еще держит Claude прошлого запуска (reopenWhenFree). Из tabs.json они не выпадают: если
    /// приложение закроют раньше, чем он выйдет, вкладки вернутся в следующий раз.
    private var held: [TabToRestore] = []

    typealias TabToRestore = (spec: LaunchSpec, selected: Bool, id: UUID?)

    /// Прошлый набор вкладок, который не стали открывать. Его можно вернуть из пустого окна, меню и ⌘K.
    @Published private(set) var previousTabs: [SavedTab] = []

    private func keepPrevious(_ skipped: [TabToRestore]) {
        guard !skipped.isEmpty else { return }
        previousTabs = skipped.map { SavedTab($0.spec, sessionId: $0.spec.resumeId, selected: $0.selected, id: $0.id) }
        SavedTab.write(previousTabs, to: files.previous)
    }

    /// Открыть прошлый набор рядом с тем, что уже открыто. Вкладки с неподключенного диска вернутся, как и при обычном
    /// восстановлении, при следующем запуске с этим диском.
    func reopenPrevious() {
        let specs: [TabToRestore] = previousTabs.compactMap { item in
            guard FileManager.default.fileExists(atPath: item.projectPath) else {
                keepIfOffline(item)
                return nil
            }
            let agent = LaunchSpec.Agent(rawValue: item.agent) ?? .claude
            let sid = item.sessionId.flatMap { Self.resumable($0, agent, listed: []) ? $0 : nil }
            // сессию уже открыли сами
            if let sid, tabs.contains(where: { $0.sessionId == sid && $0.open }) { return nil }
            return (item.spec(resume: sid, routes: routes), item.selected, item.id.flatMap(UUID.init(uuidString:)))
        }
        previousTabs = []
        try? FileManager.default.removeItem(at: files.previous)
        finishRestore(specs)
    }

    /// Папки вкладки нет, потому что не подключен ее диск: запись остается в tabs.json.
    private func keepIfOffline(_ item: SavedTab) {
        guard Self.onMissingVolume(item.projectPath) else { return }
        var kept = item
        kept.selected = false
        offline.append(kept)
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
    func restore(live: [AppState.Live], state: AppState) {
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
                spec.demoScreen = Demo.screenPath(Demo.pinnedScreen(item) ?? item.screen)
                spec.resumeId = item.session
                open(spec, select: item.selected ?? false)
            }
            // сцена waiting-rule: Claude Code просит разрешения и предлагает правило
            if Demo.scene.hasPrefix("waiting-rule") {
                tabs.last { $0.spec.agent == .claude && !$0.spec.terminal }?.status = "waiting"
            }
            // сцена waiting-list: одна вкладка ждет ответа, другая закончила
            if Demo.scene == "waiting-list" {
                tabs.first { $0.spec.agent == .codex }?.status = "waiting"
                tabs.last { $0.spec.agent == .claude && !$0.spec.terminal }?.rang = true
            }
            Demo.fillSignals(self)
            // сцены pinned-*: вкладка прокручена вверх, поле ввода или вопрос закреплены внизу
            if Demo.scene.hasPrefix("pinned-"), let view = current?.view {
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { view.scroll(toPosition: 0.45) }
            }
            return
        }
        let defaults = UserDefaults.standard
        let clean = defaults.object(forKey: Self.cleanExitKey) as? Bool ?? true
        defaults.set(false, forKey: Self.cleanExitKey)
        let stored = files.load { $0.moved(state: state, routes: self.routes) }
        previousTabs = stored.previous
        let busy = Set(live.compactMap(\.sessionId))
        let known = Set(state.projects.map(\.path))
        let listed = Set(state.sessions.map(\.id))
        var specs: [TabToRestore] = []
        for item in stored.tabs {
            guard known.contains(item.projectPath) || FileManager.default.fileExists(atPath: item.projectPath) else {
                keepIfOffline(item)
                continue
            }
            // живую сессию, которую можно продолжить, finishRestore подождет: это может быть Claude прошлого
            // запуска, который еще завершается после выхода или обновления приложения
            let agent = LaunchSpec.Agent(rawValue: item.agent) ?? .claude
            let resumeId = item.sessionId.flatMap { Self.resumable($0, agent, listed: listed) ? $0 : nil }
            if let sid = item.sessionId, busy.contains(sid), resumeId == nil { continue }
            specs.append((item.spec(resume: resumeId, routes: routes), item.selected, item.id.flatMap(UUID.init(uuidString:))))
        }
        let reason: RestoreReason? = {
            if clean { return nil }
            if let boot = Self.bootTime, let at = stored.at, at < boot { return .reboot }
            return .crash
        }()
        if let reason, !specs.isEmpty, !defaults.bool(forKey: Self.reopenSilentlyKey) {
            // вкладки пока не трогаем: tabs.json остается, пока не ответили на вопрос
            pendingRestore = PendingRestore(reason: reason, specs: specs)
            return
        }
        finishRestore(specs)
    }

    /// Можно ли продолжить сессию вкладки прошлого запуска. В списке app-state только 300 свежих сессий, а если он
    /// сломался, то ни одной: сессию, которой в нем нет, ищем на диске сами. Иначе вкладка открылась бы пустой, а save()
    /// стер бы id сессии из tabs.json. Сессию Ori Code ori code --session продолжит сам, если она есть, и создаст, если
    /// ее нет.
    static func resumable(_ sid: String, _ agent: LaunchSpec.Agent, listed: Set<String>,
                          answered: (LaunchSpec.Agent, String) -> Bool = { SessionContext.answered($1, codex: $0 == .codex) }) -> Bool {
        listed.contains(sid) || agent == .ori || answered(agent, sid)
    }

    /// Открыть выбранные вкладки после листа восстановления или сразу.
    /// skipped: вкладки, которые решили не открывать. Они остаются прошлым набором.
    func finishRestore(_ specs: [TabToRestore], skipped: [TabToRestore] = []) {
        pendingRestore = nil
        keepPrevious(skipped)
        defer {
            restored = true
            save()
            saveAsleep()
        }
        let live = Set(Backend.readLive().compactMap(\.sessionId))
        var select: UUID?
        var waiting: [TabToRestore] = []
        for item in specs {
            if let sid = item.spec.resumeId, live.contains(sid), !tabs.contains(where: { $0.sessionId == sid && $0.open }) {
                if let i = waiting.firstIndex(where: { $0.spec.resumeId == sid }) {
                    waiting[i].selected = waiting[i].selected || item.selected
                } else {
                    waiting.append(item)
                }
                continue
            }
            let tab = reopened(item)
            if item.selected { select = tab.id }
        }
        selected = select ?? selected ?? tabs.first?.id
        held += waiting
        if !waiting.isEmpty { reopenWhenFree(waiting, selectedNow: selected) }
    }

    /// Вкладка записи. Сессия, у которой вкладка уже есть, вторую не получает: два агента на одной переписке
    /// перемешали бы ответы. id второй раз тоже не берем: две вкладки с одним id перепутали бы уведомления. Спящая вкладка
    /// спит дальше: маршрут из записи не заменяет ее собственный.
    private func reopened(_ item: TabToRestore) -> TerminalTab {
        if let sid = item.spec.resumeId, let tab = tabs.first(where: { $0.sessionId == sid && $0.open }) { return tab }
        if let tab = stopped(with: item.spec) {
            tab.reopen(item.spec)
            return tab
        }
        let tab = TerminalTab(spec: item.spec, id: item.id.flatMap { id in tabs.contains { $0.id == id } ? nil : id })
        tabs.append(tab)
        return tab
    }

    /// Завершившаяся вкладка сессии, которую открывают. Терминал, где этот claude запускали руками, не она: его перезапуск
    /// поднял бы оболочку, а не сессию.
    private func stopped(with spec: LaunchSpec) -> TerminalTab? {
        spec.resumeId.flatMap { sid in tabs.first { $0.sessionId == sid && !$0.running && $0.spec.utility == nil } }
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
                    guard !self.tabs.contains(where: { $0.sessionId == item.spec.resumeId && $0.open }) else { continue }
                    self.held.removeAll { $0.spec.resumeId == item.spec.resumeId }
                    let tab = self.reopened(item)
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
                let kept = self.previousTabs.map { ($0.spec(resume: $0.sessionId, routes: self.routes), $0.selected, $0.id.flatMap(UUID.init(uuidString:))) as TabToRestore }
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

    /// Показать вкладку: выбрать и убрать то, что ее закрывает, экран проекта, превью сессии или другой Mac. Одного
    /// selected мало: нужная вкладка могла быть выбрана и под ними.
    func show(_ tab: TerminalTab) {
        RemoteMacMode.shared.leave()
        if ui?.screenOpen == true { ui?.projectScreen = nil }
        selected = tab.id
        if tab.rang { tab.rang = false }
    }

    /// select: false оставляет выбранной нынешнюю вкладку. Так открываются вкладки, которые попросил агент.
    /// remoteControl: выбор из листа новой сессии. Без него завершившаяся вкладка этой сессии оставляет свою настройку.
    func open(_ spec: LaunchSpec, select: Bool = true, remoteControl: Bool? = nil) {
        // вкладку открыл человек: показать ее, а не оставить за окном другого Mac. Запросы агентов идут с select: false
        if select { RemoteMacMode.shared.leave() }
        // Сессия уже открыта во вкладке: переходим к ней, а не запускаем второй Claude на той же переписке
        if let sid = spec.resumeId, let tab = tabs.first(where: { $0.sessionId == sid && $0.running }) {
            return show(tab)
        }
        // Открыта в другом окне: второй Claude на той же переписке перемешал бы ответы обоих
        if let sid = spec.resumeId, liveElsewhere.contains(sid), !tabs.contains(where: { $0.sessionId == sid && $0.releasing }) {
            notice = sid
            return
        }
        // Агент в ее вкладке вышел: продолжаем там же. Со второй вкладкой ⌘R в старой запустил бы второго агента
        if let tab = stopped(with: spec) {
            tab.reopen(spec, remoteControl: remoteControl)
            if select || selected == nil { selected = tab.id }
            RemoteBridge.shared.syncHidden()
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
        if select { show(tab) } else if selected == nil { selected = tab.id }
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
    /// считается один раз, а вкладка Codex, которой нет в реестре, тоже считается. Спящая вкладка тоже открыта.
    func openSessions() -> (tabs: [TerminalTab], others: [AppState.Live]) {
        let open = tabs.filter { $0.open && $0.spec.utility == nil }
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

    /// Поставить вкладку рядом с другой: телефон называет соседа, а не номер места.
    func place(_ id: UUID, near: UUID, after: Bool) {
        guard id != near, let from = tabs.firstIndex(where: { $0.id == id }), tabs.contains(where: { $0.id == near }) else { return }
        var next = tabs
        let tab = next.remove(at: from)
        guard let at = next.firstIndex(where: { $0.id == near }) else { return }
        next.insert(tab, at: after ? at + 1 : at)
        if next.map(\.id) != tabs.map(\.id) { tabs = next }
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

    /// Вкладка с идущим Claude Code, в которую меню и палитра вписывают /ask, /shot и другие команды: выбранная, а на
    /// экране проекта вкладка этого проекта.
    var claudeTab: TerminalTab? {
        let path = ui?.projectScreen
        return ((current.map { [$0] } ?? []) + (path == nil ? [] : tabs))
            .first { $0.running && $0.spec.claudeSession && (path == nil || $0.spec.projectPath == path) }
    }

    /// Вкладка сначала выходит вперед: под экраном проекта или превью набранного не видно.
    func typeInClaude(_ text: String) {
        guard let tab = claudeTab else { return }
        show(tab)
        Self.bringMainWindowForward()
        tab.type(text)
    }

    /// Проект, с которым открываются листы новой сессии и терминал: тот, чей экран перед глазами, проект сессии в превью,
    /// иначе проект выбранной вкладки.
    var projectInFront: String? { projectInFront(Backend.main?.state) }

    func projectInFront(_ state: AppState?) -> String? {
        ui?.projectScreen ?? ui?.sessionPreview.flatMap { state?.project(ofSession: $0)?.path } ?? current?.spec.projectPath
    }

    /// Закрыть вкладку руками (⌘W, крестик, палитра). Если агент в ней может быть посреди ответа, сначала вопрос,
    /// как при выходе (AppDelegate.confirmQuit). Закрытие с телефона и /exit идут в close без вопроса.
    func closeAsking(_ id: UUID?) {
        guard let id, let tab = tabs.first(where: { $0.id == id }) else { return }
        guard !Demo.active, !RunningWork(tab).isEmpty else { return close(id) }
        Question.later {
            // вопрос мог ждать ответа на прежний, а вкладку за это время закрыли или работа в ней кончилась
            guard !tab.closed else { return }
            let work = RunningWork(tab)
            if work.isEmpty || RunningWork.agreed(to: work, now: { RunningWork(tab) }, ask: { AppDelegate.confirmClose(tab, $0) }) { self.close(id) }
        }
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
            // сначала по id сессии: обход дерева процессов это до 32 sysctl на каждую запись. В терминале сессия своя, только
            // пока claude идет в нем же: ее могли уже продолжить в другом окне
            let match = tab.sessionId.flatMap { sid in live.first { $0.pid != nil && $0.sessionId == sid } }
                .flatMap { tab.spec.utility == nil || isDescendant($0.pid ?? 0, of: root) ? $0 : nil }
                ?? live.first { record in record.pid.map { isDescendant($0, of: root) } ?? false }
            if let match {
                tab.agentPid = match.pid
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
                // claude в терминале вышел, а оболочка осталась: сессии здесь больше нет, и продолжать ее надо в своей вкладке
                if tab.spec.utility != nil, tab.sessionId != nil {
                    tab.sessionId = nil
                    save()
                }
                if tab.status != nil { tab.status = nil }
                if tab.remoteConnected { tab.remoteConnected = false }
                if tab.remoteURL != nil { tab.remoteURL = nil }
            }
        }
        updateDockAttention()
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
                self.updateDockAttention()
            }
        }
    }

    var codexTurnsAt = Date.distantPast
    var codexTurnsReading = false
    var signalsAt = Date.distantPast
    var signalsReading = false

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
                self.trackCodexTurns()
                self.trackOri()
                self.trackSignals()
                self.sleepIdle()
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
    nonisolated static func subtasks(of session: String, since: Date) -> SessionSubtasks {
        let shells = BackgroundShells.list(session)
        return SessionSubtasks(agents: SubAgents.list(session, stopped: BackgroundShells.stoppedAgents(session)),
                               flows: SubFlows.list(session, since: since), shells: shells)
    }

    /// Один опрос: прочитать переписки сессий вне главного потока и разложить найденное по вкладкам.
    @discardableResult
    func trackSubtasks(_ list: @escaping @Sendable (String, Date) -> SessionSubtasks = Workspace.subtasks(of:since:)) -> Task<Void, Never>? {
        var asks: [(id: UUID, sid: String, since: Date)] = []
        // и вкладки подзадач: кольца у них нет, но вопрос перед закрытием называет, что в них идет (RunningWork)
        for tab in tabs {
            if let sid = tab.sessionId, tab.spec.agent == .claude, tab.spec.utility == nil {
                asks.append((tab.id, sid, tab.sessionSince))
            } else {
                if !tab.agents.isEmpty { tab.agents = [] }
                if !tab.flows.isEmpty { tab.flows = [] }
                if !tab.shells.isEmpty { tab.shells = [] }
            }
        }
        guard !asks.isEmpty, !subtaskPolling else { return nil }
        subtaskPolling = true
        let sessions = asks
        return Task {
            let found = await Task.detached(priority: .utility) { sessions.map { list($0.sid, $0.since) } }.value
            subtaskPolling = false
            for (ask, now) in zip(sessions, found) {
                // пока читали, вкладку закрыли или она перешла на другую сессию
                guard let tab = tabs.first(where: { $0.id == ask.id }), tab.sessionId == ask.sid else { continue }
                // первый опрос сессии сравнивать не с чем: то, что закончилось до него, не звучит
                if SubtaskSound.ended(oldAgents: tab.agents, newAgents: now.agents, oldShells: tab.shells, newShells: now.shells,
                                      oldFlows: tab.flows, newFlows: now.flows) {
                    // пока главный агент работает, его вкладка не закончила: звонок будет, когда закончит он
                    if tab.idle { tab.markCompletion() }
                    SubtaskSound.play()
                }
                if tab.agents != now.agents { tab.agents = now.agents }
                if tab.flows != now.flows { tab.flows = now.flows }
                if tab.shells != now.shells { tab.shells = now.shells }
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

    /// Записать, какая вкладка перед глазами и активно ли окно. Хук уведомлений не шлет уведомление о вкладке,
    /// на которую ты и так смотришь. Не видно ни одной: он уведомит обо всех.
    func writeFront(active: Bool) {
        let front: [String: Any] = ["tab": watchedTab?.id.uuidString.lowercased() ?? "", "active": active,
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
        if let target = tabs.first(where: { $0.id == tabId }) ?? sid.flatMap({ sid in tabs.first { $0.sessionId == sid } }) {
            show(target)
        } else if allowResume, let sid, !liveElsewhere.contains(sid), let state,
                  let saved = state.sessions.first(where: { $0.id == sid }),
                  let project = state.project(containing: saved.cwd) {
            // агент из сохраненной сессии: id треда Codex иначе ушел бы в claude --resume
            open(LaunchSpec.resume(saved, project: project, state: state))
        } else {
            return false
        }
        Self.bringMainWindowForward()
        return true
    }

    /// id сессии Claude Code: UUID в нижнем регистре. Что-то другое в ссылку не пускаем.
    static let sessionPattern = "^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$"

    /// Открыть сцену главного окна (openWindow(id: "main")). Ставят вьюхи с окружением SwiftUI: главное окно и значок
    /// в строке меню. Горячая клавиша и ссылки зовут bringMainWindowForward без него, а закрытое окно
    /// makeKeyAndOrderFront не вернет.
    static var openMainWindow: (() -> Void)?

    /// Выполнить команду, которая открывает лист главного окна. Если там уже открыт лист, она только выводит его вперед:
    /// второй поверх первого SwiftUI не показывает, а запоминает, и он выскочил бы сам, когда первый закроют. Зовут меню,
    /// панель значка и другие окна. В UIState такой проверке не место: палитра просит следующий лист, пока ее собственный
    /// закрывается.
    static func openSheet(over window: NSWindow? = NSApp.windows.first { $0.identifier?.rawValue.hasPrefix("main") == true },
                          _ open: () -> Void) {
        guard let sheet = window?.attachedSheet else { return open() }
        if !sheet.isKeyWindow { bringMainWindowForward() }
    }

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
    /// Просьбы, которые передал исполнитель host-run (host_run.APP_OPEN). Сессии в песочнице писать сюда не могут,
    /// поэтому полю asker в них можно верить.
    static var vouchedOpenDir: String { AppDirs.state + "/host-run/app-open" }

    /// Забрать запросы agentmeister open_claude и parallel из вкладок этого окна: open/<id>.json. На каждый
    /// пишем ответ <id>.reply.json, CLI ждет его несколько секунд, а без ответа открывает терминал как раньше.
    func takeOpenRequests(state: AppState) {
        guard restored, pendingRestore == nil else { return }
        takeOpenRequests(in: Self.vouchedOpenDir, vouched: true, state: state)
        takeOpenRequests(in: Self.openDir, vouched: false, state: state)
    }

    private func takeOpenRequests(in folder: String, vouched: Bool, state: AppState) {
        let fm = FileManager.default
        guard let names = try? fm.contentsOfDirectory(atPath: folder) else { return }
        for name in names where name.hasSuffix(".json") && !name.hasSuffix(".reply.json") {
            let id = String(name.dropLast(5))
            let path = (folder as NSString).appendingPathComponent(name)
            guard id.range(of: Self.sessionPattern, options: .regularExpression) != nil,
                  let data = fm.contents(atPath: path) else { continue }
            try? fm.removeItem(atPath: path)
            if let reply = browserRequest(data, state: state) {
                Self.writeOpenReply(id, reply, in: folder)
                continue
            }
            // nil: ответ придет позже, после вопроса пользователю
            if let result = openRequest(data, vouched: vouched, state: state, later: { Self.writeOpenReply(id, $0, in: folder) }) {
                Self.writeOpenReply(id, result, in: folder)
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

    private static func writeOpenReply(_ id: String, _ result: Result<TerminalTab, OpenRefusal>, in folder: String) {
        var reply: [String: Any] = ["ok": false]
        switch result {
        case .success(let tab):
            reply = ["ok": true, "tab": tab.id.uuidString.lowercased(),
                     "agent": tab.spec.terminal ? "terminal" : tab.spec.agent.rawValue,
                     "route": AskRoute.key(direct: tab.spec.direct, subscription: tab.spec.subscription)]
        case .failure(let error): reply["error"] = error.text
        }
        writeOpenReply(id, reply, in: folder)
    }

    private static func writeOpenReply(_ id: String, _ reply: [String: Any], in folder: String) {
        if let out = try? JSONSerialization.data(withJSONObject: reply) {
            try? out.write(to: URL(fileURLWithPath: (folder as NSString).appendingPathComponent(id + ".reply.json")), options: .atomic)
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
    /// vouched: запрос передал исполнитель host-run и назвал в asker процесс, который просит, и строгая ли его сессия.
    /// Без него id вкладки сессия могла взять чужой, поэтому при открытой строгой вкладке Claude Code новая строгая.
    func openRequest(_ data: Data, vouched: Bool, state: AppState,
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
        let asker = vouched ? o["asker"] as? [String: Any] : nil
        let from = (o["from"] as? String).flatMap(UUID.init(uuidString:))
        // отвязанный от вкладки процесс по pid не находится: тогда вкладка по id, а строгость все равно из asker
        guard let requester = (asker?["pid"] as? Int).flatMap({ pid in tabs.first { $0.running && isDescendant(pid_t(clamping: pid), of: $0.shellPid) } })
                ?? tabs.first(where: { $0.id == from && $0.running }) else {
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
        if let flag = OpenFlags.refused(flags) { return .failure(OpenRefusal(text: "flag \(flag) isn't allowed")) }
        let inherit = o["inherit"] as? Bool == true
        let subtask = o["subtask"] as? Bool == true
        var spec = LaunchSpec(projectName: name, projectPath: folder, agent: kind == "codex" ? .codex : .claude)
        spec.route(for: requester.spec, inherit: inherit || subtask, state: state)
        if asker.map({ $0["strict"] as? Bool != false }) ?? tabs.contains(where: { $0.running && $0.spec.strictSandbox }) { spec.strict = true }
        spec.firstPrompt = (o["prompt"] as? String) ?? ""
        spec.extraFlags = flags
        // current: caffeinate и Remote Control как у вкладки, которая просит, если их не задали явно
        spec.awake = (o["awake"] as? Bool) ?? (inherit && requester.spec.awake)
        // «не спать до» у нее, значит, и здесь только до этого времени
        if o["awake"] as? Bool == nil, spec.awake { spec.awakeUntil = requester.spec.awakeUntil }
        spec.remoteControl = spec.agent == .claude && ((o["remote_control"] as? Bool) ?? (inherit && requester.remoteControlOn))
        if subtask { spec.parent = requester.id }
        // agentmeister todo start: только метка у задачи бэклога
        if let todo = o["todo"] as? String, !todo.isEmpty { spec.todo = TodoLink(project: state.backlogOwner(folder), text: todo) }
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
