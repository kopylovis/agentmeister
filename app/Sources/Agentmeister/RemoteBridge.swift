import AppKit
import Combine

/// Мост к ретранслятору удаленного доступа (remote/PROTOCOL.md). Подключается сам, исходящим WebSocket: у
/// приложения нет слушающего порта, до которого дотянулась бы сессия из песочницы. Настройки берет из
/// ~/.config/agentmeister/remote и раз в 2 секунды смотрит, не поменял ли их agentmeister remote.
@MainActor
final class RemoteBridge: ObservableObject {
    static let shared = RemoteBridge()

    enum Status: Equatable {
        case off
        /// Включен, но не хватает адресов или токена.
        case incomplete
        case connecting
        case online
        /// Ретранслятор недоступен или не принял Mac. code: код закрытия WebSocket, если он был.
        case offline(code: Int?)
        /// Ключ Mac не открывается (например, папку перенесли на другой Mac).
        case keyError
    }

    @Published private(set) var status = Status.off
    @Published private(set) var pairing = RemotePairing.idle
    @Published private(set) var live = 0
    /// id устройств на связи.
    @Published private(set) var livePhones: Set<String> = []
    /// Когда устройства последний раз что-то сделали: открытый журнал в настройках перечитывается.
    @Published private(set) var journalChanged = Date.distantPast
    @Published private(set) var phones: [RemoteStore.Phone] = []
    @Published private(set) var keyKind: String?
    /// Отпечаток ключа Mac, как его показывает телефон в настройках: первые 6 байт SHA-256 публичного ключа.
    @Published private(set) var keyFingerprint: String?
    /// Push идет через ретранслятор (у него ключ Firebase), свой ключ на Mac не нужен.
    @Published private(set) var relayPush = false
    /// Вкладки, скрытые с телефона (окно у кнопки телефона). id вкладок переживают перезапуск приложения.
    @Published private var hiding = RemoteHidden(tabs: Set(UserDefaults.standard.stringArray(forKey: "remoteHiddenTabs") ?? []),
                                                 sessions: UserDefaults.standard.dictionary(forKey: "remoteHiddenSessions") as? [String: String] ?? [:])
    var hiddenTabs: Set<String> { hiding.tabs }
    /// Переписки скрытых вкладок, и уже закрытых тоже.
    var hiddenSessions: Set<String> {
        syncHidden()
        return Set(hiding.sessions.keys)
    }

    func hidden(_ id: UUID) -> Bool { hiddenTabs.contains(id.uuidString) }

    func setHidden(_ id: UUID, _ on: Bool) {
        var next = hiding
        next.set(id.uuidString, on, open: Self.openTabs)
        save(next)
        host?.refreshTabs()
    }

    /// Сессия вкладки меняется после /clear и появляется не сразу, поэтому сверяемся на каждом опросе и перед ответом.
    func syncHidden() {
        var next = hiding
        next.sync(Self.openTabs)
        save(next)
    }

    private static var openTabs: [RemoteHidden.Tab] {
        (Workspace.main?.tabs ?? []).map { .init(id: $0.id.uuidString, session: $0.sessionId) }
    }

    private func save(_ next: RemoteHidden) {
        guard next != hiding else { return }
        hiding = next
        if Demo.active { return }
        UserDefaults.standard.set(next.tabs.sorted(), forKey: "remoteHiddenTabs")
        UserDefaults.standard.set(next.sessions, forKey: "remoteHiddenSessions")
    }

    private var config: RemoteStore.Relay?
    /// Чем Mac входит в ящик. Сменили ключ или токен, подключаемся заново.
    private var login: [String: String]?
    /// Mac входит токеном или ключом администратора.
    var managesKeys: Bool { login?["admin"] != nil }
    let approvals = RemoteApprovals()
    let push = RemotePush()
    var dialogs = RemoteDialogWait()
    /// Статусы вкладок с прошлого опроса: переходы будят телефон push без содержимого.
    private var lastStatus: [String: String] = [:]
    /// Когда начался ход, который идет сейчас.
    private var busySince: [String: Date] = [:]
    /// Когда push через ретранслятор уходил телефону по ключу события (RemotePushEvent.quietKey).
    private var relayPushed: [String: Date] = [:]
    private var host: RemoteHost?
    private var task: URLSessionWebSocketTask?
    private var unsent = 0
    private var holding = false
    private let session = URLSession(configuration: .ephemeral)
    private var timer: Timer?
    private var watch: Set<AnyCancellable> = []
    private var stamps: [String: Date?] = [:]
    private var retry: TimeInterval = 2
    private var retryAt: Date?
    /// Когда последний раз проверяли связь и ждем ли ответа.
    private var probedAt = Date.distantPast
    private var probing = false
    /// Номер подключения: ответы старого WebSocket после переподключения не трогают новое.
    private var generation = 0
    /// Запрет App Nap, пока включен удаленный доступ. Под заставкой или с выключенным экраном окна приложения не видны,
    /// и macOS душит его: таймеры, проверка связи и ответы телефонам и другому Mac откладываются, и они видят этот Mac
    /// отключенным, пока к нему не вернешься. Сон системы это не запрещает: его держит кнопка «Не спать».
    private var activity: NSObjectProtocol?

    private func keepResponsive(_ on: Bool) {
        if on, activity == nil {
            activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
                                                              reason: "Agentmeister remote access")
        } else if !on, let activity {
            ProcessInfo.processInfo.endActivity(activity)
            self.activity = nil
        }
    }

    func start() {
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        NetworkWatch.shared.changed.merge(with: NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification).map { _ in })
            .receive(on: DispatchQueue.main)
            .sink { [weak self] in MainActor.assumeIsolated { self?.networkChanged() } }.store(in: &watch)
        // блокировка экрана делает QR сопряжения недействительным (PROTOCOL.md, раздел 3): код с экрана мог
        // увидеть кто-то, пока Mac без хозяина
        DistributedNotificationCenter.default().publisher(for: Notification.Name("com.apple.screenIsLocked"))
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.host?.cancelPairing() } }.store(in: &watch)
        poll()
    }

    /// Сеть сменилась или Mac проснулся: на связи проверить, жива ли она, иначе подключаться сейчас, а не после паузы.
    private func networkChanged() {
        guard host != nil else { return }
        if status == .online { return probe(timeout: 5) }
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        retry = 2
        connect()
    }

    private func changed(_ name: String) -> Bool {
        let now = RemoteStore.modified(name)
        defer { stamps[name] = now }
        return stamps[name] == nil || stamps[name]! != now
    }

    private func refreshPhones() {
        guard changed("phones.json") else { return }
        phones = RemoteStore.phones()
        host?.update(phones: phones)
    }

    /// Таймер зовет раз в 2 секунды; живой тест зовет сам.
    func poll() {
        if changed("relay.json") || changed("admin-token") || changed("access-key") || changed("mailboxes.json") || changed("mailbox-secret") { reconfigure() }
        refreshPhones()
        host?.tick()
        syncHidden()
        host?.refreshTabs()
        if !Demo.active {
            let on = config?.enabled == true && host != nil
            relayPush = host?.relayCanPush ?? false
            let pushed = on && (push.configured || relayPush) ? phones.filter { !($0.fcm ?? "").isEmpty }.count : 0
            approvals.writeState(on: on, phones: on ? phones.count : 0, push: pushed)
            checkApprovals()
        }
        if Date().timeIntervalSince(probedAt) >= 30 { probe() }
        if task == nil, host != nil, let at = retryAt, Date() >= at { connect() }
    }

    private func checkApprovals() {
        let changes = approvals.scan()
        host?.approvalsChanged(added: changes.added, gone: changes.gone)
        if config?.enabled == true, host != nil { wake(added: changes.added) }
    }

    /// На экране вкладки появился диалог: запрос от хука вот-вот ляжет в папку, раз в 2 секунды его ждать долго.
    /// Не пришел за RemoteDialogWait.limit, значит, хук тут ни при чем, и вкладка покажет диалог кнопками.
    func expectApproval(_ tab: String) {
        for after in [0, 0.2, 0.5, 0.9, RemoteDialogWait.limit] {
            DispatchQueue.main.asyncAfter(deadline: .now() + after) { [weak self] in
                MainActor.assumeIsolated { self?.checkApprovals() }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + RemoteDialogWait.limit + 0.05) { [weak self] in
            MainActor.assumeIsolated { self?.host?.screenChanged(tab) }
        }
    }

    /// Адреса, ящик или включатель поменялись: старое подключение закрыть, новое по новым настройкам.
    private func reconfigure() {
        let next = RemoteStore.relay()
        let login = Self.login()
        guard next != config || host == nil || login == nil || login != self.login else { return }
        config = next
        self.login = login
        disconnect()
        host = nil
        keepResponsive(false)
        pairing = .idle
        guard let c = next, c.enabled == true else { status = .off; return }
        guard c.ready, login != nil, let mailbox = c.mailbox, let url = c.url, let page = c.page else {
            status = .incomplete
            return
        }
        let key: NoiseKey
        do {
            let k = try RemoteStore.macKey()
            key = k.key
            keyKind = k.kind
            keyFingerprint = RemoteHost.fingerprint(k.key.publicKey)
        } catch {
            status = .keyError
            return
        }
        let host = RemoteHost(macKey: key, mailbox: mailbox, relayURL: url, pageURL: page, phones: phones) { [weak self] frame in
            self?.send(frame)
        }
        host.onUnheard = { [weak self] phone, events in
            guard let self, let p = self.phones.first(where: { $0.id == phone }) else { return }
            self.pushAway(events, to: [p])
        }
        host.onPairing = { [weak self] in self?.pairing = $0 }
        host.onPhonesChanged = { [weak self] list in
            try? RemoteStore.savePhones(list)
            self?.phones = list
            self?.stamps["phones.json"] = RemoteStore.modified("phones.json")
        }
        host.onAction = { [weak self] in
            RemoteJournal().add($0)
            self?.journalChanged = Date()
        }
        host.refreshPhones = { [weak self] in self?.refreshPhones() }
        host.onLiveChanged = { [weak self, weak host] in
            self?.live = $0
            self?.livePhones = host?.livePhones ?? []
        }
        host.source = Workspace.main
        host.approvals = approvals
        host.web = RemoteWeb.shared
        self.host = host
        keepResponsive(true)
        connect()
    }

    /// Вход в ящик: токен администратора своего ретранслятора или, без него, секрет ящика (открытый ретранслятор)
    /// и ключ доступа, если хозяин ретранслятора его выдал. Секрет идет и с токеном администратора: по нему ретранслятор
    /// помнит, чей это ящик, пока Mac не в сети.
    static func auth(admin: String?, claim: String?, key: String?) -> [String: String]? {
        if let admin { return claim.map { ["admin": admin, "claim": $0] } ?? ["admin": admin] }
        guard let claim else { return nil }
        return key.map { ["claim": claim, "key": $0] } ?? ["claim": claim]
    }

    private static func login() -> [String: String]? {
        let relay = RemoteStore.relay()
        return login(relay, admin: RemoteStore.adminToken(), claim: RemoteStore.claimSecret(for: relay), key: RemoteStore.accessKey())
    }

    /// Токен администратора и ключ доступа идут только тому ретранслятору, для которого их вставили
    /// (relay.json key_for): после смены адреса новый получает лишь секрет ящика, ящик на нем работает и так.
    static func login(_ relay: RemoteStore.Relay?, admin: String?, claim: String?, key: String?) -> [String: String]? {
        let own = relay?.keyMatches ?? false
        return auth(admin: own ? admin : nil, claim: claim, key: own ? key : nil)
    }

    private static func hostURL(_ relay: String, _ mailbox: String) -> URL? {
        guard relay.hasPrefix("https://") else { return nil }
        return URL(string: "wss://" + relay.dropFirst("https://".count) + "/v1/mailbox/" + mailbox + "/host")
    }

    private func connect() {
        retryAt = nil
        guard let c = config, let mailbox = c.mailbox, let relay = c.url, let url = Self.hostURL(relay, mailbox),
              let fields = login,
              let auth = try? JSONSerialization.data(withJSONObject: fields) else { return }
        generation += 1
        unsent = 0
        holding = false
        let gen = generation
        let task = session.webSocketTask(with: url)
        self.task = task
        probing = false
        status = .connecting
        task.resume()
        // токен первым сообщением, как у телефона: так ретранслятор одинаково принимает обе стороны
        task.send(.string(String(decoding: auth, as: UTF8.self))) { _ in }
        receive(task, gen)
    }

    /// Сколько байт ждет в сокете. Телефонный интернет Mac или занятый канал медленнее, чем mihomo отдает страницу,
    /// а URLSession складывает неотправленное в память без предела.
    private func send(_ frame: Data) {
        guard let task else { return }
        let gen = generation
        unsent += frame.count
        if unsent > Self.unsentHigh, !holding {
            holding = true
            host?.holdWeb(true)
        }
        task.send(.data(frame)) { [weak self] _ in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    self.unsent -= frame.count
                    guard self.holding, self.unsent < Self.unsentLow else { return }
                    self.holding = false
                    self.host?.holdWeb(false)
                }
            }
        }
    }

    private static let unsentHigh = 2 << 20, unsentLow = 512 * 1024

    private func receive(_ task: URLSessionWebSocketTask, _ gen: Int) {
        task.receive { [weak self] result in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation else { return }
                    switch result {
                    case .success(.data(let frame)):
                        if frame.first == RelayFrame.ready {
                            self.status = .online
                            self.retry = 2
                        }
                        self.host?.receive(frame)
                        self.receive(task, gen)
                    case .success:
                        self.receive(task, gen)
                    case .failure:
                        self.lost(task)
                    }
                }
            }
        }
    }

    /// Соединение может умереть молча (сон, смена сети): Mac тогда считает себя в сети, а ретранслятор его уже забыл.
    /// Ping раз в 30 секунд и перед выдачей QR; нет ответа за 10 секунд (перед QR за 5), подключаемся заново. QR это переживает:
    /// после READY его токен уходит ретранслятору снова.
    private func probe(timeout: TimeInterval = 10) {
        guard status == .online, !probing, let task else { return }
        let gen = generation
        probing = true
        probedAt = Date()
        task.sendPing { [weak self] error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, gen == self.generation, error == nil else { return }
                    self.probing = false
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, gen == self.generation, self.probing, self.task === task else { return }
                task.cancel(with: .goingAway, reason: nil)
                self.lost(task)
                self.connect()
            }
        }
    }

    /// Связь пропала: через 2, 4, 8… до 30 секунд попробовать снова.
    private func lost(_ task: URLSessionWebSocketTask) {
        let code = task.closeCode.rawValue
        self.task = nil
        generation += 1
        host?.disconnected()
        status = .offline(code: code == 0 ? nil : code)
        retryAt = Date().addingTimeInterval(retry)
        retry = min(retry * 2, 30)
    }

    private func disconnect() {
        generation += 1
        task?.cancel(with: .goingAway, reason: nil)
        task = nil
        host?.disconnected()
        retryAt = nil
        retry = 2
    }

    /// Последние 100 отправок push в ~/.cache/agentmeister/remote/push-trace.log: вид, путь и у каких телефонов есть
    /// ключ push (тогда в push текст). Без текста и токенов: по журналу видно, почему push пришел без подробностей.
    static func tracePush(_ e: RemotePushEvent, phones: [RemoteStore.Phone], via: String) {
        let path = (AppDirs.cache as NSString).appendingPathComponent("remote/push-trace.log")
        let obj: [String: Any] = ["at": ISO8601DateFormatter().string(from: Date()), "kind": e.kind, "ask": e.ask ?? "",
                                  "tab": e.tab != nil, "via": via,
                                  "phones": phones.map { ["id": String($0.id.prefix(6)), "key": $0.pushKey != nil] }]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]),
              let line = String(data: data, encoding: .utf8) else { return }
        let old = (try? String(contentsOfFile: path, encoding: .utf8))?.split(separator: "\n").suffix(99).map(String.init) ?? []
        try? FileManager.default.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try? (old + [line]).joined(separator: "\n").appending("\n").write(toFile: path, atomically: true, encoding: .utf8)
    }

    /// Push телефонам, которые сейчас не на связи: новый запрос разрешения, агент ждет ответа или закончил ход.
    /// В push вкладка и что там хотят, зашифрованные ключом телефона.
    private func wake(added: [RemoteApproval]) {
        let tabs = Workspace.main?.remoteTabs() ?? []
        let byId = Dictionary(tabs.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let t = Date()
        for (id, tab) in byId where tab.status == "busy" && lastStatus[id] != "busy" {
            // запрос разрешения ход не прерывает, отсчет идет дальше
            if lastStatus[id] != "waiting" || busySince[id] == nil { busySince[id] = t }
        }
        busySince = busySince.filter { byId[$0.key] != nil }
        var events = added.map { a in RemotePushEvent.approval(a, tab: a.tab.flatMap { byId[$0] }) }
        let now = Dictionary(tabs.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        for (id, status) in now where lastStatus[id] == "busy" {
            guard let tab = byId[id] else { continue }
            // ждет из-за запроса разрешения: о нем уже есть свой push
            if status == "waiting", !added.contains(where: { $0.tab == id }) {
                events.append(.status("waiting", tab: tab, reply: Workspace.main?.remoteLastReply(id)))
            }
            if status == "idle" {
                events.append(.status("done", tab: tab, reply: Workspace.main?.remoteLastReply(id),
                                      took: busySince[id].map { Int(t.timeIntervalSince($0)) }))
            }
        }
        lastStatus = now
        guard !events.isEmpty, let host else { return }
        events.forEach(host.alert)
        let watching = host.watchingPhones
        let (here, away) = (phones.filter { watching.contains($0.id) && $0.fcm != nil }, phones.filter { !watching.contains($0.id) })
        if !here.isEmpty { host.expect(events, from: Set(here.map(\.id))) }
        pushAway(events, to: away)
    }

    private func pushAway(_ events: [RemotePushEvent], to away: [RemoteStore.Phone]) {
        guard let host, push.configured || host.relayCanPush, !away.isEmpty else { return }
        let t = Date()
        if !push.configured {
            // ключа Firebase на Mac нет: отправляет ретранслятор. Паузу по вкладке держит Mac, предел в час ретранслятор
            for e in events {
                let fresh = away.filter { p in relayPushed["\(p.id)/\(e.quietKey)"].map { t.timeIntervalSince($0) >= RemotePush.quiet } ?? true }
                for p in fresh { relayPushed["\(p.id)/\(e.quietKey)"] = t }
                host.pushViaRelay(e, to: fresh)
                if !fresh.isEmpty { Self.tracePush(e, phones: fresh, via: host.relayCanPushBox ? "relay+box" : "relay") }
            }
            if relayPushed.count > 500 { relayPushed = relayPushed.filter { t.timeIntervalSince($0.value) < RemotePush.quiet } }
            return
        }
        let push = self.push
        Task { @MainActor in
            for e in events {
                let sent = await push.notify(e, phones: away)
                Self.tracePush(e, phones: away.filter { sent.contains($0.id) }, via: "direct")
            }
        }
    }

    // MARK: для окна настроек

    /// Демо для скриншотов: мост не подключается, состояние подставляется сценой.
    func demo(status: Status, pairing: RemotePairing, live: Set<String>, keyKind: String) {
        guard Demo.active else { return }
        self.status = status
        self.pairing = pairing
        self.live = live.count
        livePhones = live
        self.keyKind = keyKind
        keyFingerprint = "0AE6 · F278 · F648"
    }

    func startPairing() {
        if Demo.active { return }
        _ = host?.startPairing()
        probe(timeout: 5)
    }
    func cancelPairing() { host?.cancelPairing() }
    func confirm(code: String, name: String = "") { host?.confirm(code: code, name: name) }
}
