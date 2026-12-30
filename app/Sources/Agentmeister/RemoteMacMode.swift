import AppKit
import Combine
import SwiftUI

/// Каким Mac управляет главное окно: этим или другим (remote/PROTOCOL.md, роль «другой Mac»). Переключение меняет
/// только содержимое окна: агенты этого Mac работают дальше. Режим не переживает перезапуск, приложение всегда
/// открывается на этом Mac, поэтому Touch ID сам по себе при запуске не появляется.
@MainActor
final class RemoteMacMode: ObservableObject {
    static let shared = RemoteMacMode()

    /// Сопряженные Mac из macs.json.
    @Published private(set) var macs: [RemoteMac] = []
    /// Список не прочитался: файл испорчен. Новое сопряжение его не перезапишет.
    @Published private(set) var listBroken = false
    /// Сеанс с Mac, которым управляет окно. nil: окно показывает этот Mac.
    @Published private(set) var session: RemoteMacSession?
    /// Открытая вкладка того Mac.
    @Published private(set) var selected: String?
    @Published var showPairing = false
    @Published var showNewSession = false
    /// Проект, с которым откроется лист новой сессии (id на том Mac).
    @Published var newSessionProject: String?
    /// Ветка параллельной задачи, в которой откроется новая сессия.
    @Published var newSessionBranch: String?
    @Published var showParallel = false
    @Published var showSearch = false
    /// Лист "Браузер через proxy" того Mac.
    @Published var showBrowser = false
    /// С каким запросом откроется поиск по перепискам.
    private(set) var searchQuery = ""
    /// Вкладка, которую просят закрыть: агент на том Mac завершится, поэтому сначала вопрос.
    @Published var closing: RemoteTab?
    /// Вкладка Codex, контекст которой просят перенести в Claude Code.
    @Published var moving: RemoteTab?
    /// Экран проекта или изменений вкладки вместо самой вкладки.
    @Published var review: RemotePlace?
    /// Спросить, перезапускать ли Agentmeister на том Mac.
    @Published var confirmingRestart = false
    /// Версия, которую просят поставить на том Mac.
    @Published var confirmingUpdate: String?
    /// Режимы, которые тот Mac сейчас переключает.
    @Published private(set) var switching: Set<String> = []
    /// Почему тот Mac не сделал то, о чем просили из меню: код отказа или link.
    @Published var failure: String?
    @Published var showNotes = false
    @Published var showPalette = false
    /// Заметки того Mac новее этого времени (его часы, секунды Unix) еще не показывали.
    @Published private(set) var notesSeen = 0
    @Published private(set) var feed: RemoteMacFeed?
    /// Связь есть, команды пройдут. Отдельно от сеанса: его обратный отсчет каждую секунду перестраивал бы меню.
    @Published private(set) var connected = false
    /// Статус вкладок того Mac для значка в строке меню. Без связи спокойный: что там сейчас, неизвестно.
    @Published private(set) var menuStatus = MenuBarStatus.idle

    /// Неотправленные запросы, у каждой вкладки свой. Не @Published: иначе каждая буква перерисовывала бы окно.
    var drafts: [String: String] = [:]
    /// Заметки, которые вписала сюда кнопка листа.
    private var inserted: [String: HeadsUpData.Entry] = [:]
    /// Черновик поменяли не из поля: оно берет его заново.
    @Published private(set) var draftPushes = 0
    /// ⌘⇧T в меню: перевести то, что в поле запроса.
    @Published private(set) var translateRequests = 0
    /// То же для первого запроса в листе новой сессии.
    @Published private(set) var translateNewRequests = 0
    private var files: [String: RemoteAttachments] = [:]
    /// Файлы вкладок, поле которых после возвращения к этому Mac еще не открывали.
    private var heldFiles: [String: [RemoteAttachments.Item]] = [:]

    /// Неотправленное на Mac, от которого ушли. Только в памяти и по phoneId: после нового сопряжения это уже другой Mac.
    private struct Unsent {
        var drafts: [String: String]
        var inserted: [String: HeadsUpData.Entry]
        var files: [String: [RemoteAttachments.Item]]
        var unanswered: [String: RemoteMacSession.Unanswered]
    }
    private var unsent: [String: Unsent] = [:]

    private let store: RemoteMacStore
    private let dial: RelayDialer
    private let now: () -> Date
    private let defaults: UserDefaults
    private(set) var keys: RemoteMacKeys
    let alerts: RemoteMacAlerts
    private var watch: Set<AnyCancellable> = []
    private var known: [RemoteTab] = []
    /// Вкладка, которую только что открыли отсюда: список с ней приходит позже ответа.
    private var opening: String?

    var active: Bool { session != nil }
    var mac: RemoteMac? { session?.mac }
    /// Поверх открытого листа SwiftUI второй не покажет.
    var sheetOpen: Bool { showPairing || showNewSession || showParallel || showSearch || showBrowser || showNotes || showPalette }
    var canFind: Bool { feed != nil && review == nil && session?.shownTabs.isEmpty == false }
    var tab: RemoteTab? { session?.tabs.first { $0.id == selected } }

    init(store: RemoteMacStore = RemoteMacStore(), keys: RemoteMacKeys? = nil,
         dial: @escaping RelayDialer = { URLRelaySocket($0) }, now: @escaping () -> Date = Date.init,
         defaults: UserDefaults = .standard, timing: RemoteMacSession.Timing = .init()) {
        self.store = store
        self.defaults = defaults
        self.now = now
        self.dial = dial
        let keys = keys ?? EnclaveMacKeys(reason: {
            L(UserDefaults.standard.string(forKey: "lastLang") ?? "en").t("управлять другим Mac", "control another Mac")
        })
        self.keys = keys
        alerts = RemoteMacAlerts(keys: keys, dial: dial, now: now, defaults: defaults, timing: timing)
        reload()
        observeSystem()
    }

    /// Блокировка экрана закрывает канал и забывает проверку Touch ID. Сон рвет соединение без сообщения, поэтому
    /// после пробуждения не ждем паузы между попытками.
    private func observeSystem() {
        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.screenLocked() } }.store(in: &watch)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.woke() } }.store(in: &watch)
        NetworkWatch.shared.changed
            .sink { [weak self] in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.session?.networkChanged()
                    self.alerts.networkChanged(self.macs, busy: self.busy)
                }
            }.store(in: &watch)
    }

    private func woke() {
        session?.retryNow()
        alerts.retryNow(macs, busy: busy)
    }

    func screenLocked() {
        keys.lock()
        session?.lock()
    }

    // MARK: список

    func reload() {
        if Demo.active { return }
        do {
            macs = try store.load()
            listBroken = false
            unsent = unsent.filter { left in macs.contains { $0.phoneId == left.key } }
        } catch {
            macs = []
            listBroken = true
        }
        alerts.sync(macs, busy: busy)
    }

    func save(_ mac: RemoteMac) throws {
        try store.put(mac)
        reload()
    }

    /// Забыть Mac здесь и попросить его убрать этот из своего списка. Просьба идет обычным ключом, поэтому без открытой
    /// связи спросит Touch ID. false: тот Mac не на связи, старый или проверку отменили, и там запись осталась.
    func disconnect(_ mac: RemoteMac) async throws -> Bool {
        let told = await unpair(fresh(mac))
        // пока ждали Touch ID и ответа, с тем же Mac сопряглись заново: это уже другая запись
        if let now = macs.first(where: { $0.id == mac.id }), now.phoneId != mac.phoneId { return told }
        try forget(mac)
        return told
    }

    private func unpair(_ mac: RemoteMac) async -> Bool {
        if let s = session, s.mac.phoneId == mac.phoneId, connected { return await s.unpair() }
        // ключ открыли только ради этой просьбы: следующий переход снова спросит человека
        defer { if session == nil { keys.lock() } }
        do {
            try await keys.unlock()
            let link = try await RemoteMacLink.connect(mac, key: keys.open(mac.key), dial: dial, now: now, timeout: Self.unpairWait)
            defer { link.close() }
            guard link.hello.canUnpair else { return false }
            try await link.request("unpair", timeout: Self.unpairWait)
            return true
        } catch {
            return false
        }
    }

    /// Выключенный Mac не должен держать кнопку «Забыть».
    private static let unpairWait: TimeInterval = 8

    /// Забыть Mac только здесь. На нем доступ остается, пока его не отзовут там.
    func forget(_ mac: RemoteMac) throws {
        if self.mac?.id == mac.id { leave() }
        defaults.removeObject(forKey: Self.seenKey(mac))
        alerts.forget(mac)
        try store.forget(mac.id)
        reload()
    }

    /// Сопряжение с новым Mac. После него окно сразу переходит к нему без второго вопроса Touch ID.
    func pairing() -> RemoteMacPairing {
        RemoteMacPairing(keys: keys, dial: dial, save: { [weak self] in try self?.save($0) })
    }

    // MARK: режим

    func enter(_ mac: RemoteMac) {
        // тот же ящик с новым сопряжением это уже другой ключ, сеанс нужен новый
        if self.mac?.phoneId == mac.phoneId { return }
        session?.stop()
        let s = RemoteMacSession(fresh(mac), keys: keys, dial: dial, now: now)
        attach(s)
        s.start()
    }

    /// Вернуться к этому Mac. Следующий вход снова спросит Touch ID.
    func leave() {
        guard active else { return }
        session?.stop()
        keys.lock()
        detach()
    }

    private func attach(_ s: RemoteMacSession) {
        detach()
        session = s
        if let left = unsent.removeValue(forKey: s.mac.phoneId) {
            drafts = left.drafts
            inserted = left.inserted
            heldFiles = left.files
            s.unanswered = left.unanswered
        }
        s.onAlert = { [weak self, weak s] message in
            guard let self, let s else { return }
            let mac = self.fresh(s.mac)
            self.alerts.receive(message, from: mac) { self.looking(mac, $0.tab) }
        }
        s.onScreen = { [weak self] tab in
            if let feed = self?.feed, feed.tab == tab { feed.changed() }
        }
        s.onAlertsOnly = { [weak self, weak s] in
            guard let self, let s else { return }
            // вкладок окно не покажет, поэтому пропущенные события виденными не считаем: их дошлет канал уведомлений
            self.alerts.seen(s.mac, at: nil)
            self.registerAlerts(s)
            await self.registering?.value
        }
        // до сопряжения заметки копились без этого Mac, новыми они не считаются
        notesSeen = max(Int(s.mac.pairedAt), defaults.integer(forKey: Self.seenKey(s.mac)))
        s.$tabs.sink { [weak self] in self?.tabsChanged($0) }.store(in: &sessionWatch)
        s.$connection.map { $0 == .online }.removeDuplicates().sink { [weak self] in
            self?.connected = $0
            if $0 {
                self?.online()
                self?.tellNotesRead()
            }
        }.store(in: &sessionWatch)
        s.$tabs.combineLatest(s.$connection).map { tabs, connection in
            connection == .online ? MenuBarStatus.sum(tabs.map(RemoteMenuSessions.status)) : .idle
        }.removeDuplicates().sink { [weak self] in self?.menuStatus = $0 }.store(in: &sessionWatch)
        // заперто, на паузе или не пускают к вкладкам: сеанса нет, уведомления снова идут своим каналом
        s.$connection.map(Self.holds).removeDuplicates().sink { [weak self] in
            guard let self else { return }
            self.busy = $0 ? self.mac?.id : nil
            self.alerts.sync(self.macs, busy: self.busy)
        }.store(in: &sessionWatch)
    }

    // MARK: уведомления

    /// Mac, с которым держит связь сеанс окна: отдельный канал уведомлений к нему не нужен.
    private var busy: String?

    private static func holds(_ c: RemoteMacSession.Connection) -> Bool {
        switch c {
        case .connecting, .online, .offline: true
        case .paused, .locked, .keyLost, .alertsOnly: false
        }
    }

    /// Окно впереди, и в нем эта вкладка того Mac: о ней уведомлять незачем.
    private func looking(_ mac: RemoteMac, _ tab: String?) -> Bool {
        windowFront() && self.mac?.id == mac.id && connected && review == nil && tab != nil && tab?.lowercased() == selected?.lowercased()
    }

    var windowFront: () -> Bool = { NSApp?.isActive == true }

    private func online() {
        guard let s = session, !Demo.active else { return }
        alerts.seen(s.mac, at: s.hello.at)
        registerAlerts(s)
    }

    private func registerAlerts(_ s: RemoteMacSession) {
        let before = registering
        // по очереди: выключили и сразу включили, и последним на тот Mac должно уйти последнее
        registering = Task { [weak self] in
            await before?.value
            guard let self, let stored = await self.alerts.register(s, self.fresh(s.mac)) else { return }
            // пока ключ шел, уведомления выключили: следующий в очереди его отзовет
            self.update(s.mac) { if $0.alertsOn { $0.alertKey = stored } }
        }
    }

    private var registering: Task<Void, Never>?

    /// Запись из списка: после повторного сопряжения в ней прежнее имя, а не то, что прислал тот Mac.
    func fresh(_ mac: RemoteMac) -> RemoteMac { macs.first { $0.id == mac.id && $0.phoneId == mac.phoneId } ?? mac }

    /// Поменять запись Mac, если она еще от того же сопряжения.
    private func update(_ mac: RemoteMac, _ change: (inout RemoteMac) -> Void) {
        guard var fresh = (try? store.load())?.first(where: { $0.id == mac.id && $0.phoneId == mac.phoneId }) else { return }
        change(&fresh)
        try? save(fresh)
    }

    /// Имя этого Mac здесь. Сам он о нем не знает.
    func rename(_ mac: RemoteMac, to name: String) throws {
        guard let name = RemoteMacHello.clean(name), var fresh = try store.load().first(where: { $0.id == mac.id }) else { return }
        fresh.name = name
        try save(fresh)
        session?.renamed(fresh)
    }

    /// Ключ уведомлений работает без Touch ID, поэтому у выключенных его здесь нет. На том Mac он отзывается сразу, если
    /// окно им управляет, иначе при следующем переходе. Включенные начнутся тогда же: новый ключ надо передать.
    func setAlerts(_ mac: RemoteMac, on: Bool) {
        update(mac) {
            $0.alerts = on ? nil : false
            if !on { $0.alertKey = nil }
        }
        if let s = session, connected, s.mac.phoneId == mac.phoneId { registerAlerts(s) }
    }

    /// Нажали на уведомление: перейти к тому Mac и открыть вкладку. Touch ID спросит переход.
    func open(phoneId: String, tab: String?) {
        guard let mac = macs.first(where: { $0.phoneId == phoneId }) else { return }
        enter(mac)
        // экран блокировали: сеанс есть, но заперт
        session?.start()
        // тот Mac пишет id заглавными, а в ссылку они идут строчными
        if let tab { opened(UUID(uuidString: tab)?.uuidString ?? tab) }
    }

    private var sessionWatch: Set<AnyCancellable> = []

    private func detach() {
        if let session {
            let items = heldFiles.merging(files.mapValues { $0.take() }) { $1 }.filter { !$0.value.isEmpty }
            unsent[session.mac.phoneId] = Unsent(drafts: drafts, inserted: inserted, files: items, unanswered: session.unanswered)
        }
        sessionWatch = []
        session?.onAlert = { _ in }
        session?.onScreen = { _ in }
        session?.onAlertsOnly = {}
        feed?.stop()
        feed = nil
        session = nil
        connected = false
        menuStatus = .idle
        selected = nil
        known = []
        drafts = [:]
        inserted = [:]
        files = [:]
        heldFiles = [:]
        opening = nil
        closing = nil
        review = nil
        confirmingRestart = false
        confirmingUpdate = nil
        switching = []
        failure = nil
        showNewSession = false
        showParallel = false
        showSearch = false
        showBrowser = false
        searchQuery = ""
        showNotes = false
        showPalette = false
        newSessionProject = nil
        newSessionBranch = nil
        busy = nil
        alerts.sync(macs, busy: nil)
    }

    // MARK: заметки

    private static func seenKey(_ mac: RemoteMac) -> String { "remoteMac.notesSeen." + mac.phoneId }

    /// Новая: ее не читали ни здесь, ни на том Mac.
    func isNew(_ note: RemoteNote) -> Bool { !note.read && note.at > notesSeen }

    /// Лист заметок закрыли: все, что в нем было, прочитано.
    func notesShown() {
        guard let session, let last = session.notes.map(\.at).max(), last > notesSeen else { return }
        notesSeen = last
        if !Demo.active { defaults.set(last, forKey: Self.seenKey(session.mac)) }
        tellNotesRead()
    }

    /// Сказать тому Mac, что прочитано здесь, и после обрыва тоже. Заметки старше сопряжения здесь новыми не были,
    /// о них молчим.
    private func tellNotesRead() {
        guard let session, session.hello.canReadNotes else { return }
        let ids = session.notes.filter { !$0.read && $0.at <= notesSeen && $0.at > Int(session.mac.pairedAt) }.map(\.id)
        guard !ids.isEmpty else { return }
        Task { try? await session.notesRead(ids) }
    }

    /// Вкладка заметки, если в нее можно писать.
    func tab(for note: RemoteNote) -> RemoteTab? {
        note.tab.flatMap { id in known.first { $0.id == id && !$0.readOnly && $0.status != "exited" } }
    }

    // MARK: вкладки

    /// Верхний ряд: вкладки агентов. Параллельные задачи с открытым родителем стоят сразу за ним.
    static func ordered(_ tabs: [RemoteTab]) -> [RemoteTab] {
        let ids = Set(tabs.map(\.id))
        let children = Dictionary(grouping: tabs.filter { $0.parent.map(ids.contains) == true && $0.parent != $0.id }, by: { $0.parent! })
        var out: [RemoteTab] = []
        func add(_ t: RemoteTab) {
            guard !out.contains(where: { $0.id == t.id }) else { return }
            out.append(t)
            children[t.id]?.forEach(add)
        }
        tabs.filter { $0.parent.map(ids.contains) != true || $0.parent == $0.id }.forEach(add)
        // родители по кругу: такого быть не должно, но вкладку лучше показать, чем потерять
        tabs.forEach(add)
        return out
    }

    /// Какую вкладку открыть, когда список изменился: прежнюю, а если ее закрыли, соседнюю.
    static func next(selected: String?, before: [RemoteTab], now: [RemoteTab]) -> String? {
        if let selected, now.contains(where: { $0.id == selected }) { return selected }
        let i = before.firstIndex { $0.id == selected } ?? 0
        return now.isEmpty ? nil : now[min(i, now.count - 1)].id
    }

    private func tabsChanged(_ raw: [RemoteTab]) {
        let now = Self.ordered(raw)
        if let opening, now.contains(where: { $0.id == opening }) {
            self.opening = nil
            select(opening)
        } else if opening == nil || selected == nil || !now.contains(where: { $0.id == selected }) {
            show(Self.next(selected: selected, before: known, now: now))
        }
        known = now
        if case .tab(let id) = review, !now.contains(where: { $0.id == id }) { review = nil }
    }

    /// Открыть вкладку: экран проекта, если он был поверх, закрывается.
    func select(_ id: String?) {
        review = nil
        show(id)
    }

    private func show(_ id: String?) {
        guard id != selected || (id != nil && feed == nil) else { return }
        selected = id
        feed?.stop()
        guard let id, let session else { return feed = nil }
        let f = RemoteMacFeed(session: session, tab: id)
        feed = f
        f.start()
    }

    /// Вкладка открылась по нашей просьбе: показать ее, как только она придет в списке.
    func opened(_ id: String) {
        if known.contains(where: { $0.id == id }) { select(id) } else { opening = id }
    }

    func select(number n: Int) {
        // как в Safari: ⌘9 это последняя
        guard !known.isEmpty, n == 9 || n <= known.count else { return }
        select(n == 9 ? known.last?.id : known[n - 1].id)
    }

    func selectNeighbor(_ step: Int) {
        guard let i = known.firstIndex(where: { $0.id == selected }) else { return }
        select(known[(i + step + known.count) % known.count].id)
    }

    func selectWaiting() {
        // следующая после выбранной, по кругу
        let start = known.firstIndex { $0.id == selected }.map { $0 + 1 } ?? 0
        if let t = (known[start...] + known[..<start]).first(where: { ["waiting", "failed"].contains(RemoteMenuSessions.status($0)) && $0.id != selected }) { select(t.id) }
    }

    /// Вписать текст в поле запроса вкладки, не отправляя. first: перед тем, что там уже набрано. Поля в этот момент
    /// может и не быть: вкладку переключили, пока тот Mac отвечал.
    func insert(_ text: String, into tab: String, first: Bool = false, separator: String = "\n") {
        guard active, !text.isEmpty else { return }
        let old = drafts[tab] ?? ""
        drafts[tab] = old.isEmpty ? text : first ? text + separator + old : old + (old.last?.isWhitespace == true ? "" : "\n") + text
        draftPushes += 1
    }

    /// Запрос ушел или переведен. Поле вкладки за это время могло закрыться или открыться снова, поэтому меняем черновик,
    /// а поле берет его заново. Дописали еще: не трогаем.
    func replaceDraft(_ old: String, with new: String?, in tab: String) {
        guard drafts[tab] == old else { return }
        drafts[tab] = new
        draftPushes += 1
    }

    /// Заметка в запрос ее вкладки. На том Mac она уже может стоять в поле (Chat in main session на карточке), тогда
    /// второй раз не вписываем: запрос уйдет вместе с тем, что там стоит.
    func insertNote(_ note: HeadsUpData.Entry, into tab: String) async {
        select(tab)
        guard !RemoteInput.holds(drafts[tab], note: note.headline) else { return }
        // экран вкладки, на которую только что перешли, приходит не сразу
        for _ in 0..<20 where selected == tab && feed?.screen == nil { try? await Task.sleep(for: .milliseconds(100)) }
        guard selected == tab, !RemoteInput.holds(feed?.screen?.draft, note: note.headline),
              !RemoteInput.holds(drafts[tab], note: note.headline) else { return }
        insert(note.offerText, into: tab)
        inserted[tab] = note
    }

    /// Обратный порядок: заметку вписали здесь, а потом нажали кнопку на карточке, и она встала и в поле на том Mac.
    /// Нетронутую здешнюю убираем.
    func draftChanged(_ draft: String?, in tab: String) {
        guard let note = inserted[tab], RemoteInput.holds(draft, note: note.headline) else { return }
        inserted[tab] = nil
        guard drafts[tab] == note.offerText else { return }
        drafts[tab] = nil
        draftPushes += 1
    }

    /// Файлы к запросу этой вкладки.
    func attachments(_ tab: String, _ session: RemoteMacSession) -> RemoteAttachments {
        if let a = files[tab] { return a }
        // чужой сеанс: вид еще рисуется, а окно уже ушло от этого Mac
        guard session === self.session else { return RemoteAttachments(session: session, place: .tab(tab)) }
        let a = RemoteAttachments(session: session, place: .tab(tab), items: heldFiles.removeValue(forKey: tab) ?? [])
        files[tab] = a
        return a
    }

    func setMode(_ name: String, on: Bool) {
        guard !switching.contains(name) else { return }
        switching.insert(name)
        perform { [weak self] session in
            defer { if self?.session === session { self?.switching.remove(name) } }
            try await session.setMode(name, on: on)
        }
    }

    /// Действие из меню. Места под ошибку у меню нет, ее показывает окно.
    func perform(_ work: @escaping (RemoteMacSession) async throws -> Void) {
        guard let session else { return }
        Task {
            do {
                try await work(session)
            } catch {
                // от того Mac уже ушли: ответ никому не нужен
                guard self.session === session else { return }
                if case RemoteMacError.refused(let code) = error { failure = code } else { failure = "link" }
            }
        }
    }

    func askNewSession(project: String? = nil, branch: String? = nil) {
        guard connected, session?.hello.canManage == true else { return }
        newSessionProject = project
        newSessionBranch = branch
        showNewSession = true
    }

    /// Браузер через proxy того Mac, без вкладки агента.
    func askBrowser() {
        guard connected, session?.hello.canManage == true else { return }
        showBrowser = true
    }

    /// Поиск по перепискам того Mac.
    func askSearch(_ query: String = "") {
        guard connected, session?.hello.canSearch == true else { return }
        searchQuery = query
        showSearch = true
    }

    /// Новая параллельная задача. Проекта не назвали: того, что открыт на экране, или проекта вкладки.
    func askParallel(project: String? = nil) {
        guard connected, session?.hello.canParallel == true else { return }
        newSessionProject = project
        if project == nil, case .project(let id) = review { newSessionProject = id }
        showParallel = true
    }

    /// Лист сопряжения закрыли, а к тому Mac не перешли: проверка Touch ID дальше не действует.
    func pairingClosed() {
        if !active { keys.lock() }
    }

    // MARK: команды меню

    /// Что делает сочетание главного окна, пока оно управляет другим Mac.
    enum Command { case there, same, off }

    /// Перечислены все действия: новое не соберется, пока для него не решено, можно ли его на другом Mac.
    static func command(_ action: ShortcutAction) -> Command {
        switch action {
        case .newSession, .newTab, .closeTab, .nextTab, .previousTab, .waitingTab, .translateInput, .palette, .parallel,
             .previousPrompt, .nextPrompt, .browser: .there
        // боковая панель есть в обоих режимах, остальные открывают свои окна этого Mac
        case .sidebar, .library, .usage, .showApp: .same
        case .newTerminal, .restart, .ask, .shot, .editInput,
             .inspector: .off
        }
    }

    func disabled(_ action: ShortcutAction) -> Bool {
        guard active else { return false }
        switch Self.command(action) {
        case .same: return false
        case .off: return true
        case .there:
            guard connected else { return true }
            let all = session?.hello.canManage == true
            return switch action {
            // поверх вкладки экран проекта: ⌘W закрывает его, а не агента под ним
            case .closeTab: review == nil && (tab?.readOnly != false || !all)
            case .newSession, .newTab, .browser: !all
            case .translateInput where showNewSession: session?.hello.canTranslate != true
            case .translateInput: review != nil || tab?.readOnly != false || session?.hello.canTranslate != true
            case .parallel: session?.hello.canParallel != true
            case .previousPrompt, .nextPrompt: review != nil || feed?.prompts.marks.isEmpty != false
            default: false
            }
        }
    }

    /// Выполнить действие на том Mac. true: локальной вкладке оно не достается, даже если здесь делать нечего.
    /// false: окно показывает этот Mac или действие от режима не зависит.
    func run(_ action: ShortcutAction) -> Bool {
        guard active, Self.command(action) != .same else { return false }
        guard !disabled(action) else { return true }
        switch action {
        case .newSession, .newTab: askNewSession()
        case .closeTab: if review != nil { review = nil } else { closing = tab }
        case .nextTab: selectNeighbor(1)
        case .previousTab: selectNeighbor(-1)
        case .waitingTab: selectWaiting()
        case .translateInput: if showNewSession { translateNewRequests += 1 } else { translateRequests += 1 }
        case .palette: showPalette = true
        case .parallel: askParallel()
        case .browser: askBrowser()
        case .previousPrompt: feed?.prompts.jump(forward: false)
        case .nextPrompt: feed?.prompts.jump(forward: true)
        default: break
        }
        return true
    }

    // MARK: демо

    func demo(mac: RemoteMac, connection: RemoteMacSession.Connection, hello: RemoteMacHello, tabs: [RemoteTab],
              approvals: [RemoteApproval], projects: [RemoteProject], notes: [RemoteNote], screen: RemoteScreen) {
        macs = [mac]
        let s = RemoteMacSession(mac, keys: keys, dial: dial)
        attach(s)
        s.demo(connection: connection, hello: hello, tabs: tabs, approvals: approvals, projects: projects, notes: notes)
        feed?.demo(screen)
    }
}

/// Экран открытой вкладки другого Mac: снимок, подгруженная история и отправка. Новый снимок берется, когда тот Mac
/// сообщил об изменении, а с прежней версией там по опросу.
@MainActor
final class RemoteMacFeed: ObservableObject {
    /// После изменения экрана спрашиваем чаще: агент пишет. Тихий экран и окно в фоне реже.
    static let quick = 0.5, calm = 1.5, background = 4.0
    /// Об изменениях сообщают: опрос остается для того, что меняется без вывода, вроде лимитов и подзадач.
    static let watched = 3.0
    static let step = 300

    @Published private(set) var screen: RemoteScreen?
    /// История и экран одним списком.
    @Published private(set) var lines: [RemoteLine] = []
    @Published private(set) var error: String?
    @Published private(set) var sending = false
    @Published private(set) var loadingEarlier = false

    let tab: String
    let find = RemoteMacFind()
    let prompts = RemoteMacPrompts()
    private weak var session: RemoteMacSession?
    private var job: Task<Void, Never>?
    private var wake: CheckedContinuation<Void, Never>?
    private var sleepNumber = 0
    /// Разбудили, пока опрос шел: следующую паузу пропустить.
    private var poked = false
    private var scroll = RemoteMacScrollback()
    var active: () -> Bool = { NSApp?.isActive == true }
    private var activation: AnyCancellable?

    init(session: RemoteMacSession, tab: String) {
        self.session = session
        self.tab = tab
        // пока окно было в фоне, экран обновлялся редко
        activation = NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.poke() } }
        find.onOpen = { [weak self] in self?.loadAll() }
        prompts.load = { [weak self] row in self?.load(to: row) }
    }

    func start() {
        guard job == nil, !Demo.active else { return }
        job = Task { [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.poll() else { return }
                await self?.pause(delay)
            }
        }
    }

    func stop() {
        job?.cancel()
        job = nil
        poke()
    }

    /// Не ждать паузы: отправили запрос или нажали клавишу.
    func poke() {
        guard let wake else { return poked = true }
        self.wake = nil
        wake.resume()
    }

    /// Тот Mac сообщил, что экран изменился. В фоне хватит редкого опроса.
    func changed() {
        if active() { poke() }
    }

    private func pause(_ seconds: Double) async {
        guard !Task.isCancelled else { return }
        if poked { return poked = false }
        sleepNumber += 1
        let n = sleepNumber
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.sleepNumber == n else { return }
            self.poke()
        }
        await withCheckedContinuation { wake = $0 }
    }

    private func poll() async -> Double {
        guard !Task.isCancelled else { return 0 }
        guard let session, session.connection == .online else { return Self.quick }
        do {
            // до снимка: изменение между ними иначе потерялось бы
            let told = try await session.watchScreen(tab)
            guard !Task.isCancelled else { return 0 }
            let next = try await session.screen(tab)
            guard !Task.isCancelled else { return 0 }
            // строки, которые ушли с экрана с прошлого раза: без них в тексте была бы дыра
            if let gap = scroll.gap(before: next) {
                let chunk = try await session.history(tab, from: gap.lowerBound, to: gap.upperBound)
                guard !Task.isCancelled else { return 0 }
                scroll.append(chunk)
            }
            let changed = next != screen
            if changed {
                scroll.show(next)
                screen = next
                lines = scroll.lines
                prompts.show(next.prompts)
            }
            if error != nil { error = nil }
            return !active() ? Self.background : told ? Self.watched : changed ? Self.quick : Self.calm
        } catch RemoteMacError.refused(let code) {
            if error != code { error = code }
        } catch {
            // связь: о ней говорит сам сеанс
        }
        return Self.calm
    }

    var canLoadEarlier: Bool {
        guard let first = scroll.first, let oldest = screen?.oldest else { return false }
        return first > oldest
    }

    /// Долистали до верха: еще строки истории.
    func loadEarlier() { Task { await loadChunk() } }

    /// Для поиска: вся история, какую тот Mac отдает, пока панель поиска открыта.
    private func loadAll() {
        Task {
            while find.finding, canLoadEarlier {
                // кусок уже просит прокрутка
                if loadingEarlier { try? await Task.sleep(for: .milliseconds(50)) } else if await !loadChunk() { return }
            }
        }
    }

    /// Переход к запросу выше того, что уже здесь: грузить, пока его строка не придет.
    private func load(to row: Int) {
        Task {
            while prompts.goal == row, let first = scroll.first, first > row {
                if loadingEarlier { try? await Task.sleep(for: .milliseconds(50)) } else if await !loadChunk() { return prompts.giveUp() }
            }
        }
    }

    @discardableResult
    private func loadChunk() async -> Bool {
        guard !loadingEarlier, canLoadEarlier, let session, let first = scroll.first, let oldest = screen?.oldest else { return false }
        loadingEarlier = true
        defer { loadingEarlier = false }
        guard let chunk = try? await session.history(tab, from: max(oldest, first - Self.step), to: first),
              scroll.prepend(chunk, before: first) else { return false }
        lines = scroll.lines
        return true
    }

    /// Действие во вкладке и сразу свежий экран. Ошибка остается на экране до следующего удачного действия.
    @discardableResult
    func act(_ work: (RemoteMacSession) async throws -> Void) async -> Bool {
        guard let session, !sending else { return false }
        sending = true
        defer { sending = false }
        do {
            try await work(session)
            actionError = nil
            poke()
            return true
        } catch RemoteMacError.refused("gone") {
            // на вопрос уже ответили там: свежий экран это покажет
            poke()
            return false
        } catch RemoteMacError.refused(let code) {
            actionError = code
        } catch RemoteMacError.tooLong {
            actionError = "too-long"
        } catch {
            actionError = "link"
        }
        return false
    }

    private var keys: [(key: String, mark: String?)] = []
    private var pressing = false

    /// Клавиша агенту. Стрелки нажимают быстрее, чем отвечает тот Mac, поэтому они уходят по очереди и не теряются.
    func press(_ key: String) {
        guard let session, keys.count < 30 else { return }
        // вопрос, который видел человек, когда нажимал: пока клавиша ждет очереди, там может открыться другой
        keys.append((key, screen?.choice?.mark))
        guard !pressing else { return }
        pressing = true
        Task {
            defer { pressing = false }
            while !keys.isEmpty {
                // еще идет другое действие, например запрос
                if sending { try? await Task.sleep(for: .milliseconds(30)); continue }
                let key = keys.removeFirst()
                guard self.session === session, await act({ try await $0.key(self.tab, key.key, mark: key.mark) }) else { return keys = [] }
            }
        }
    }

    /// Почему последнее действие не прошло: код отказа, too-long или link.
    @Published var actionError: String?

    func demo(_ screen: RemoteScreen) {
        scroll.show(screen)
        self.screen = screen
        lines = scroll.lines
        prompts.show(screen.prompts)
    }
}
