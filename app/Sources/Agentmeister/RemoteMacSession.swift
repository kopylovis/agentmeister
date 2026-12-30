import Foundation

/// Связь с другим Mac, пока окно им управляет: подключается, держит вкладки и запросы разрешения, переподключается с
/// паузой 1, 2, 4… 30 секунд. Запросы к вкладкам идут через нее же.
@MainActor
final class RemoteMacSession: ObservableObject {
    enum Connection: Equatable {
        /// Окно этим Mac сейчас не управляет.
        case paused
        case connecting
        case online
        /// noAccess: тот Mac выключен, спит, без сети или отозвал этот. Ретранслятор причину не говорит.
        case offline(retryIn: Int, noAccess: Bool)
        /// Touch ID или пароль отменили, или экран блокировали. Дальше только start().
        case locked
        /// Ключ не открывается на этом компьютере: сопрячь заново.
        case keyLost
        /// Тот Mac оставил этому только уведомления. Сам права не вернет, поэтому дальше только start().
        case alertsOnly
    }

    /// Что идет сейчас, пока связь connecting: ключ, ретранслятор, ответ того Mac, его вкладки.
    enum Step { case key, relay, mac, tabs }

    struct Timing {
        var request: TimeInterval = RemoteMacLink.requestTimeout
        /// Сколько запрос ждет связи, если ее сейчас нет.
        var online: TimeInterval = 15
        /// Тишина дольше этого, и связь проверяется: после сна Mac соединение может выглядеть живым и не работать.
        var heartbeat: TimeInterval = 20
        /// Сеанс живет не дольше суток, потом новое рукопожатие (PROTOCOL.md, раздел 6).
        var lifetime: TimeInterval = 24 * 3600
        /// Секунда обратного отсчета до переподключения. В тестах короче.
        var second: TimeInterval = 1
    }

    @Published private(set) var connection = Connection.paused
    @Published private(set) var step = Step.key
    /// Вкладки того Mac. Без связи остается последний список: окно показывает, что было.
    @Published private(set) var tabs: [RemoteTab] = []
    /// Запросы разрешения. Без связи пусто: ответить на них нельзя.
    @Published private(set) var approvals: [RemoteApproval] = []
    /// Заметки Claude Code с того Mac, новые первыми. Без связи остаются последние.
    @Published private(set) var notes: [RemoteNote] = []
    /// Режимы и обновление. nil: тот Mac старой версии или еще не ответил.
    @Published var status: RemoteStatus?
    @Published private(set) var hello = RemoteMacHello()

    /// Меняется только имя, его можно поправить в настройках посреди сеанса.
    @Published private(set) var mac: RemoteMac
    /// Событие того Mac для уведомления.
    var onAlert: ([String: Any]) -> Void = { _ in }
    /// Экран этой вкладки на том Mac изменился.
    var onScreen: (String) -> Void = { _ in }
    /// Тот Mac оставил этому только уведомления: пока канал открыт, отдать ему их ключ.
    var onAlertsOnly: () async -> Void = {}
    /// Потоки браузера: кто слушает, и что пришло до того, как начали слушать.
    private var web: [Int: (RemoteWebEvent) -> Void] = [:]
    private var webEarly: [Int: [RemoteWebEvent]] = [:]
    /// Отправленное в поток, которое тот Mac еще не подтвердил, и кто ждет места. Только у Mac, который подтверждает.
    private var webOut: [Int: (window: Int, unacked: Int, next: (() -> Void)?)] = [:]
    /// Просьбы без ответа: что просили -> номер и когда. Дольше десяти минут не помним: это уже новая просьба.
    /// Окно ушло от этого Mac и вернулось: следующий сеанс получает их от прежнего.
    var unanswered: [String: Unanswered] = [:]
    struct Unanswered {
        var req: String
        var at: Date
        /// Вкладка, запрос которой ушел из ее черновика.
        var draft: String?
    }
    static let unansweredFor: TimeInterval = 600
    /// Последний полученный экран и его метка.
    private var lastScreen: (tab: String, hash: String, screen: RemoteScreen)?
    /// Канал и вкладка, о которой просили сообщать. У нового канала просить надо заново.
    private var watching: (link: ObjectIdentifier, tab: String)?
    private let keys: RemoteMacKeys
    private let dial: RelayDialer
    private let now: () -> Date
    private let timing: Timing
    private var job: Task<Void, Never>?
    private var link: RemoteMacLink?
    /// Номер запуска: задача, которую остановили, состояние нового запуска не трогает.
    private var generation = 0

    func renamed(_ fresh: RemoteMac) {
        if fresh.id == mac.id { mac.name = fresh.name }
    }

    init(_ mac: RemoteMac, keys: RemoteMacKeys, dial: @escaping RelayDialer = { URLRelaySocket($0) },
         now: @escaping () -> Date = Date.init, timing: Timing = Timing()) {
        self.mac = mac
        self.keys = keys
        self.dial = dial
        self.now = now
        self.timing = timing
    }

    // MARK: связь

    func start() {
        guard job == nil else { return }
        generation += 1
        let gen = generation
        connection = .connecting
        job = Task { [weak self] in await self?.run(gen) }
    }

    func stop() { halt(.paused) }

    /// Экран заблокировали: закрыть канал и снова спросить Touch ID при следующем start().
    func lock() {
        keys.lock()
        // окно не управляло этим Mac, спрашивать не о чем
        if job != nil { halt(.locked) }
    }

    /// Не ждать паузы: сеть вернулась или нажали «Повторить».
    func retryNow() {
        guard job != nil else { return }
        stop()
        start()
    }

    /// Сеть этого Mac появилась или сменилась.
    func networkChanged() {
        if connection == .online { link?.check() } else { retryNow() }
    }

    private func halt(_ state: Connection) {
        generation += 1
        job?.cancel()
        job = nil
        link?.close()
        link = nil
        watching = nil
        dropWeb()
        approvals = []
        connection = state
    }

    private func run(_ gen: Int) async {
        var failures = 0
        while gen == generation {
            step = .key
            connection = .connecting
            var noAccess = false
            do {
                try await keys.unlock()
                guard gen == generation else { return }
                let key = try keys.open(mac.key)
                let l = try await RemoteMacLink.connect(mac, key: key, dial: dial, now: now, timeout: timing.request, onStep: { [weak self] in
                    if let self, gen == self.generation { self.step = $0 }
                }) { [weak self] message in
                    guard let self, gen == self.generation else { return }
                    self.apply(message)
                }
                guard gen == generation else { return l.close() }
                noAccess = Self.noAccess(await serve(l, gen))
                guard gen == generation else { return }
                // пауза сбрасывается, только если связь правда работала
                if connection == .online { failures = 0 }
            } catch {
                guard gen == generation else { return }
                switch error as? RemoteMacError {
                case .locked: return halt(.locked)
                case .keyLost: return halt(.keyLost)
                default: break
                }
                noAccess = Self.noAccess(error)
            }
            failures += 1
            for left in stride(from: Self.backoff(failures), to: 0, by: -1) {
                guard gen == generation else { return }
                connection = .offline(retryIn: left, noAccess: noAccess)
                try? await Task.sleep(for: .seconds(timing.second))
            }
        }
    }

    static func backoff(_ failures: Int) -> Int { min(30, 1 << min(5, max(0, failures - 1))) }

    private static func noAccess(_ error: Error) -> Bool { error as? RemoteMacError == .closed(RemoteMacError.noAccess) }

    /// Канал открыт: взять вкладки и запросы, дальше Mac присылает их сам. Возвращает, почему канал закрылся.
    private func serve(_ l: RemoteMacLink, _ gen: Int) async -> Error {
        link = l
        hello = l.hello
        step = .tabs
        do {
            try await l.request("tabs", timeout: timing.request)
            // ответы разбирает apply, по порядку прихода вместе с событиями
            for type in ["approvals", "notes"] + (l.hello.canStatus ? ["status"] : []) {
                do { try await l.request(type, timeout: timing.request) } catch RemoteMacError.refused {}
            }
            if gen == generation { connection = .online }
        } catch RemoteMacError.refused("not-allowed") where gen == generation {
            await onAlertsOnly()
            if gen == generation { halt(.alertsOnly) }
        } catch {
            l.silent()
        }
        let watch = Task { [timing] in
            while l.closed == nil {
                try await Task.sleep(for: .seconds(timing.heartbeat))
                if Date().timeIntervalSince(l.openedAt) > timing.lifetime { return l.close() }
                guard Date().timeIntervalSince(l.lastHeard) >= timing.heartbeat else { continue }
                do { try await l.request("hello", timeout: timing.request) } catch { return l.silent() }
            }
        }
        let reason = await l.untilClosed()
        watch.cancel()
        if gen == generation {
            link = nil
            dropWeb()
            watching = nil
            approvals = []
        }
        return reason
    }

    private func apply(_ message: [String: Any]) {
        switch message["t"] as? String {
        case "tabs":
            let next = RemoteMacWire.tabs(message)
            if next != tabs { tabs = next }
        case "approvals":
            approvals = RemoteMacWire.approvals(message)
        case "notes":
            let next = RemoteMacWire.notes(message)
            if next != notes { notes = next }
        case "status":
            let next = RemoteStatus(wire: message)
            if next != status { status = next }
        case "approval-needed":
            guard let a = (message["approval"] as? [String: Any]).flatMap(RemoteApproval.init(wire:)) else { return }
            approvals = approvals.filter { $0.rid != a.rid } + [a]
        case "alert":
            onAlert(message)
        case "screen-changed":
            if let tab = message["tab"] as? String { onScreen(tab) }
        case "web":
            // байты могут прийти раньше, чем поток начнут слушать
            if let sid = message["sid"] as? Int, web[sid] == nil { webEarly[sid] = [] }
        case "web-data":
            if let sid = message["sid"] as? Int, let data = message["data"] as? Data { webEvent(sid, .data(data)) }
        case "web-ack":
            guard let sid = message["sid"] as? Int, let bytes = message["bytes"] as? Int, var out = webOut[sid] else { break }
            out.unacked = max(0, out.unacked - bytes)
            let next = out.unacked < out.window ? out.next : nil
            if next != nil { out.next = nil }
            webOut[sid] = out
            next?()
        case "web-closed":
            if let sid = message["sid"] as? Int {
                webEvent(sid, .closed)
                web[sid] = nil
                webOut[sid] = nil
            }
        case "approval-gone":
            approvals.removeAll { $0.rid == message["rid"] as? String }
        default:
            break
        }
    }

    /// Для снимков экрана в демо: состояние без сети.
    func demo(connection: Connection, hello: RemoteMacHello, tabs: [RemoteTab], approvals: [RemoteApproval], projects: [RemoteProject],
              notes: [RemoteNote], step: Step = .mac) {
        self.hello = hello
        self.step = step
        self.tabs = tabs
        self.approvals = approvals
        self.connection = connection
        self.notes = notes
        demoProjects = projects
    }

    private var demoProjects: [RemoteProject]?
    var demoSubtask: RemoteSubtaskDetail?
    var demoProject: RemoteProjectInfo?
    var demoRuns: [RemoteParallelRun]?
    var demoFound: RemoteSearchResults?
    var demoCommands: [RemoteCommand]?
    var demoTranscript: RemoteTranscript?
    var demoChanges: RemoteChanges?
    var demoDiff: RemoteDiff?

    // MARK: запросы

    private func online() async throws -> RemoteMacLink {
        let end = Date().addingTimeInterval(timing.online)
        while true {
            if let link, link.closed == nil { return link }
            guard job != nil, Date() < end else { throw RemoteMacError.closed(0) }
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    private func ask(_ type: String, _ fields: [String: Any] = [:], extra: TimeInterval = 0) async throws -> [String: Any] {
        try await online().request(type, fields, timeout: timing.request + extra)
    }

    /// Запрос с номером req: связь оборвалась посередине, он уходит еще раз, и тот Mac узнает повтор.
    private func repeating(_ type: String, _ fields: [String: Any], tries: Int, extra: TimeInterval = 0) async throws -> [String: Any] {
        for _ in 1..<tries {
            do {
                return try await ask(type, fields, extra: extra)
            } catch RemoteMacError.closed, RemoteMacError.timeout {}
        }
        return try await ask(type, fields, extra: extra)
    }

    /// То, что второй раз делать нельзя: запрос агенту, новая вкладка. Ответа не было, и человек нажимает еще раз:
    /// просьба уходит с прежним req, и тот Mac узнает повтор, даже если связь за это время пересоздали.
    private func once(_ type: String, _ fields: [String: Any], tries: Int = 1, extra: TimeInterval = 0, draft: String? = nil) async throws -> [String: Any] {
        let same = Self.requestKey(type, fields)
        unanswered = unanswered.filter { now().timeIntervalSince($0.value.at) < Self.unansweredFor }
        let req = unanswered[same]?.req ?? UUID().uuidString
        unanswered[same] = .init(req: req, at: now(), draft: draft)
        do {
            let reply = try await repeating(type, fields.merging(["req": req]) { a, _ in a }, tries: tries, extra: extra)
            unanswered[same] = nil
            return reply
        } catch {
            // отказ это тоже ответ: следующая такая же просьба уже новая
            if case .refused = error as? RemoteMacError { unanswered[same] = nil }
            throw error
        }
    }

    /// Черновик вкладки изменили или стерли: набранное дальше это новый запрос, даже слово в слово прежний. С прежним
    /// номером тот Mac счел бы его повтором и агенту не отдал.
    func draftEdited(_ tab: String) {
        if !unanswered.isEmpty { unanswered = unanswered.filter { $0.value.draft != tab } }
    }

    private static func requestKey(_ type: String, _ fields: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: fields, options: .sortedKeys)) ?? Data()
        return type + " " + String(decoding: data, as: UTF8.self)
    }

    /// Просить тот Mac сообщать об изменениях экрана. false: не умеет или такой вкладки нет, остается опрос.
    func watchScreen(_ tab: String) async throws -> Bool {
        guard hello.canWatch, let link else { return false }
        let id = ObjectIdentifier(link)
        if let watching, watching == (id, tab) { return true }
        do {
            _ = try await ask("screen-watch", ["tab": tab])
            watching = (id, tab)
            return true
        } catch RemoteMacError.refused {
            // прежнюю подписку тот Mac при этом снял
            watching = nil
            return false
        }
    }

    /// Видимый экран вкладки. Не изменился с прошлого раза, и тот Mac присылает только метку.
    func screen(_ tab: String) async throws -> RemoteScreen {
        let had = lastScreen?.tab == tab ? lastScreen : nil
        let reply = try await ask("screen", had.map { ["tab": tab, "have": $0.hash] } ?? ["tab": tab])
        let hash = reply["hash"] as? String
        if reply["same"] as? Bool == true, let had, had.hash == hash { return had.screen }
        let screen = RemoteScreen(wire: reply)
        lastScreen = hash.map { (tab, $0, screen) }
        return screen
    }

    /// Строки истории [from, to) над экраном, в счете терминала того Mac.
    func history(_ tab: String, from: Int, to: Int) async throws -> RemoteScreen {
        RemoteScreen(wire: try await ask("screen", ["tab": tab, "from": from, "to": to]))
    }

    /// Запрос агенту. now: отправить сразу, а не в очередь. Связь оборвалась посередине, запрос уходит еще раз с тем же
    /// номером: тот Mac узнает повтор и второй раз агенту его не отправит.
    func send(_ tab: String, text: String, now: Bool = false, answerMark: String? = nil) async throws {
        var fields: [String: Any] = ["tab": tab, "text": text]
        if now { fields["now"] = true }
        if let answerMark { fields["answerMark"] = answerMark }
        _ = try await once("send", fields, tries: 2, draft: tab)
    }

    /// Столько частей файла уходит, не дожидаясь подтверждения. По одной 100 МБ это 3200 ожиданий: больше пяти минут
    /// при задержке 100 мс на любой скорости.
    static let partsAhead = 8

    /// Файл для агента частями по порядку. Возвращает путь на том Mac, он встает в запрос.
    func upload(_ place: RemoteAttachments.Place, name: String, data: Data, progress: (Double) -> Void = { _ in }) async throws -> String {
        let target = switch place { case .tab(let id): ["tab": id]; case .project(let id): ["project": id] }
        let size = RemoteUploads.partSize, parts = (data.count + size - 1) / size, req = UUID().uuidString
        // сколько частей тот Mac уже подтвердил. После обрыва отправка идет с этого места: лишнее он просто подтвердит еще раз.
        var accepted = 0, tries = 4
        while true {
            let before = accepted
            do {
                let link = try await online()
                var next = accepted, flying: [RemoteMacLink.Reply] = []
                while accepted < parts {
                    while next < parts, flying.count < Self.partsAhead {
                        let from = data.startIndex + next * size
                        let chunk = data[from..<min(from + size, data.endIndex)]
                        let fields: [String: Any] = ["req": req, "name": name, "size": data.count, "part": next, "parts": parts, "data": chunk.base64EncodedString()]
                        // на медленной сети часть ждет и тех, что ушли перед ней
                        flying.append(try link.begin("file", fields.merging(target) { $1 }, timeout: timing.request * Double(flying.count + 1)))
                        next += 1
                    }
                    let reply = try await link.answer(flying.removeFirst())
                    accepted += 1
                    progress(Double(accepted) / Double(parts))
                    if accepted == parts, let path = reply["path"] as? String, !path.isEmpty { return path }
                }
                throw RemoteMacError.broken("no path")
            } catch let error as RemoteMacError {
                switch error {
                case .closed, .timeout: tries = accepted > before ? 4 : tries - 1
                default: throw error
                }
                if tries <= 0 { throw error }
            }
        }
    }

    /// Перевод запроса на английский ключом того Mac. Без text в reason причина для человека.
    func translate(_ text: String) async throws -> (text: String?, reason: String?) {
        // у провайдера до 14 секунд, а обычный запрос ждет 15
        let reply = try await ask("translate", ["text": text], extra: 10)
        return (reply["text"] as? String, reply["reason"] as? String)
    }

    /// Забрать сообщения из очереди Claude Code на правку: там они исчезают. Очереди уже нет, отказ gone. Ответ потерялся,
    /// и просьба уходит еще раз: старый Mac повтора не узнал бы и ответил, что очереди нет.
    func queueEdit(_ tab: String) async throws -> String {
        guard let text = try await once("queue-edit", ["tab": tab], tries: hello.canRepeatQueue ? 2 : 1)["text"] as? String else { throw RemoteMacError.broken("no text") }
        return text
    }

    /// Модели, на которые можно перевести вкладку.
    func models(_ tab: String) async throws -> RemoteModelList { RemoteModelList(wire: try await ask("models", ["tab": tab])) }

    func setModel(_ tab: String, _ model: String) async throws { _ = try await ask("model-set", ["tab": tab, "model": model]) }

    func setEffort(_ tab: String, _ effort: String) async throws { _ = try await ask("effort-set", ["tab": tab, "effort": effort]) }

    /// Эти заметки прочли здесь.
    func notesRead(_ ids: [String]) async throws { _ = try await ask("notes-read", ["ids": ids]) }

    /// Тот Mac убирает этот из своего списка. false: не умеет или не ответил.
    func unpair() async -> Bool {
        guard hello.canUnpair else { return false }
        return (try? await ask("unpair")) != nil
    }

    /// Открытый ключ, с которым этот Mac будет слушать уведомления. nil: больше не будет, тот Mac ключ забывает.
    func registerAlerts(_ pub: Data?) async throws { _ = try await ask("alerts", ["pub": pub?.b64u ?? ""]) }

    /// Картинка или начало текста по ссылке из ответа Codex.
    func preview(_ tab: String, link: String) async throws -> CodexPreview {
        var data = Data()
        var size: Int?
        while true {
            try Task.checkCancellation()
            let part = try await ask("preview", ["tab": tab, "link": link, "offset": data.count])
            guard part["t"] as? String == "preview", let name = part["name"] as? String,
                  let count = part["size"] as? Int, (1...CodexPreview.maxBytes).contains(count), size == nil || size == count,
                  part["offset"] as? Int == data.count, let encoded = part["data"] as? String,
                  let block = Data(base64Encoded: encoded), block.count == min(CodexPreview.partSize, count - data.count)
            else { throw RemoteMacError.refused("bad-request") }
            data.append(block)
            if data.count == count { return CodexPreview(name: name, data: data) }
            size = count
        }
    }

    /// Клавиша из списка RemoteInput.keys. mark: вопрос, который здесь видно. Там уже другой, отказ waiting.
    func key(_ tab: String, _ key: String, mark: String? = nil) async throws {
        var fields = ["tab": tab, "key": key]
        if let mark { fields["mark"] = mark }
        _ = try await ask("key", fields)
    }

    /// Ответ на вопрос с экрана. Вопроса там уже нет, отказ gone.
    func choose(_ tab: String, _ choice: RemoteChoice, key: String) async throws {
        _ = try await ask("choice-key", ["tab": tab, "key": key, "question": choice.question, "mark": choice.mark])
    }

    /// Кнопка карточки заметки. Карточки уже нет, отказ gone.
    func press(_ tab: String, _ card: RemoteCard, key: String) async throws {
        _ = try await ask("card-key", ["tab": tab, "key": key, "headline": card.headline])
    }

    /// Ответ на запрос разрешения. Уже ответили в другом месте, отказ gone; из списка запрос уходит в обоих случаях.
    func answer(_ rid: String, allow: Bool, answers: [String: String]? = nil, message: String? = nil) async throws {
        var fields: [String: Any] = ["rid": rid, "decision": allow ? "allow" : "deny"]
        if let answers { fields["answers"] = answers }
        if let message, !message.isEmpty { fields["message"] = message }
        do {
            _ = try await ask("approval", fields)
        } catch RemoteMacError.refused("gone") {
            approvals.removeAll { $0.rid == rid }
            throw RemoteMacError.refused("gone")
        }
        approvals.removeAll { $0.rid == rid }
    }

    /// Проекты для новой сессии и маршруты на выбор (nil, если proxy там не настроен).
    func projects() async throws -> (projects: [RemoteProject], routes: RemoteRoutes?) {
        if let demoProjects { return (demoProjects, RemoteRoutes(subs: [], cascadeExit: "KZ", defaults: [:])) }
        let reply = try await ask("projects")
        return (RemoteMacWire.projects(reply), RemoteMacWire.routes(reply))
    }

    func sessions(project: String) async throws -> [RemoteSession] {
        RemoteMacWire.sessions(try await ask("sessions", ["project": project]))
    }

    /// Новая вкладка агента, возвращает ее id.
    func open(project: String, agent: String, text: String? = nil, route: RemoteRoute = .standard, model: String? = nil) async throws -> String {
        var fields = try wire(route)
        fields["project"] = project
        fields["agent"] = agent
        if let text, !text.isEmpty { fields["text"] = text }
        if let model { fields["model"] = model }
        return try await opened(fields)
    }

    /// Продолжить сохраненную сессию. Уже открытая отвечает своей вкладкой.
    func resume(project: String, session: RemoteSession, route: RemoteRoute = .standard) async throws -> String {
        var fields = try wire(route)
        fields["project"] = project
        fields["agent"] = session.agent
        fields["resume"] = session.id
        return try await opened(fields)
    }

    /// Старая версия поля direct не знает и молча открыла бы сессию маршрутом по умолчанию.
    private func wire(_ route: RemoteRoute) throws -> [String: Any] {
        if route == .direct, !hello.canDirect { throw RemoteMacError.refused("unsupported") }
        return route.wire
    }

    /// Контекст вкладки Codex в новый Claude Code на том Mac, возвращает id его вкладки. direct: маршрут, который
    /// человек видел в вопросе.
    func moveToClaude(_ tab: String, direct: Bool) async throws -> String {
        guard let opened = try await once("move-to-claude", ["tab": tab, "direct": direct], tries: openTries)["tab"] as? String else { throw RemoteMacError.broken("no tab") }
        return opened
    }

    private func opened(_ fields: [String: Any]) async throws -> String {
        guard let tab = try await once("new", fields, tries: openTries)["tab"] as? String else { throw RemoteMacError.broken("no tab") }
        return tab
    }

    /// Сам повторяет только с тем Mac, который узнает повтор: прежний открыл бы вторую вкладку.
    private var openTries: Int { hello.canRepeatOpen ? 2 : 1 }

    /// «Не спать» и строгий режим вкладки. Строгий перезапускает ту же сессию.
    func set(_ tab: String, awake: Bool? = nil, strict: Bool? = nil) async throws {
        var fields: [String: Any] = ["tab": tab]
        if let awake { fields["awake"] = awake }
        if let strict { fields["strict"] = strict }
        _ = try await ask("tab-set", fields)
    }

    /// Подробности фонового агента или команды. Ее там уже нет, отказ gone.
    func subtask(_ tab: String, kind: String, item: String) async throws -> RemoteSubtaskDetail {
        if let demoSubtask { return demoSubtask }
        guard let detail = RemoteSubtaskDetail(wire: try await ask("subtask", ["tab": tab, "kind": kind, "item": item])) else {
            throw RemoteMacError.broken("no detail")
        }
        return detail
    }

    /// Остановить подзадачу. true: это агент, его сессию попросили, и он закончится, когда она дойдет до просьбы.
    func stopSubtask(_ tab: String, kind: String, item: String) async throws -> Bool {
        try await ask("subtask-stop", ["tab": tab, "kind": kind, "item": item])["asked"] as? Bool ?? false
    }

    /// Экран проекта: git, бэклог и параллельные задачи. agentmeister на том Mac собирает его секунды.
    func project(_ id: String) async throws -> RemoteProjectInfo {
        if let demoProject { return demoProject }
        guard let info = RemoteProjectInfo(wire: try await ask("project", ["project": id], extra: 15)) else { throw RemoteMacError.broken("no project") }
        return info
    }

    /// Начать параллельную задачу. worktree большого репозитория создается не сразу.
    func parallel(_ task: RemoteParallelTask) async throws -> RemoteOpened {
        var fields: [String: Any] = ["project": task.project, "text": task.text]
        if let via = task.via { fields["via"] = via }
        if let from = task.from { fields["tab"] = from }
        if task.fork { fields["fork"] = true }
        return try Self.openedOrWhy(await once("parallel-new", fields, tries: openTries, extra: 90))
    }

    /// Агент в ветке параллельной задачи.
    func openParallel(project: String, branch: String, agent: String, text: String? = nil, route: RemoteRoute = .standard, model: String? = nil) async throws -> RemoteOpened {
        var fields = try wire(route)
        fields["project"] = project
        fields["branch"] = branch
        fields["agent"] = agent
        if let text, !text.isEmpty { fields["text"] = text }
        if let model { fields["model"] = model }
        return try Self.openedOrWhy(await once("parallel-open", fields, tries: openTries, extra: 15))
    }

    private static func openedOrWhy(_ reply: [String: Any]) throws -> RemoteOpened {
        if let tab = reply["tab"] as? String { return .tab(tab) }
        guard let reason = reply["reason"] as? String else { throw RemoteMacError.broken("no tab") }
        return .reason(reason)
    }

    /// Завершить задачу: pr, merge или drop. Ответ приходит сразу, ход дела в parallelRuns.
    func finishParallel(project: String, branch: String, action: String, force: Bool = false) async throws {
        var fields: [String: Any] = ["project": project, "branch": branch, "action": action]
        if force { fields["force"] = true }
        _ = try await ask("parallel-finish", fields)
    }

    func parallelRuns(project: String) async throws -> [RemoteParallelRun] {
        if let demoRuns { return demoRuns }
        return (try await ask("parallel-runs", ["project": project])["items"] as? [[String: Any]] ?? []).compactMap(RemoteParallelRun.init(wire:))
    }

    /// Поиск по всем перепискам того Mac. Первый после перерыва обновляет там индекс и идет дольше.
    func search(_ text: String) async throws -> RemoteSearchResults {
        if let demoFound { return demoFound }
        return RemoteSearchResults(wire: try await ask("search", ["text": text], extra: 45))
    }

    /// Последние сообщения сессии.
    func read(_ session: String) async throws -> RemoteTranscript {
        if let demoTranscript { return demoTranscript }
        return RemoteTranscript(wire: try await ask("read", ["session": session], extra: 45))
    }

    /// Незакоммиченные изменения.
    func changes(_ place: RemotePlace) async throws -> RemoteChanges {
        if let demoChanges { return demoChanges }
        return RemoteChanges(wire: try await ask("changes", place.fields, extra: 15))
    }

    /// Строки диффа файла с from. Дальше с next, если он есть.
    func diff(_ place: RemotePlace, path: String, from: Int = 0) async throws -> RemoteDiff {
        if let demoDiff { return demoDiff }
        let fields = place.fields.merging(["path": path, "from": from]) { a, _ in a }
        guard let part = RemoteDiff(wire: try await ask("diff", fields, extra: 15)) else { throw RemoteMacError.broken("no diff") }
        return part
    }

    /// PNG иконки проекта.
    func icon(_ id: String) async throws -> Data {
        guard let png = (try await ask("icon", ["icon": id])["png"] as? String).flatMap({ Data(base64Encoded: $0) }) else {
            throw RemoteMacError.broken("no png")
        }
        return png
    }

    /// Перезапустить Agentmeister на том Mac. Связь после ответа рвется, и сеанс подключается заново сам.
    func restart() async throws { _ = try await ask("app-restart") }

    /// Переключить режим на том Mac. Новое состояние он присылает сам.
    func setMode(_ name: String, on: Bool) async throws { _ = try await ask("mode-set", ["mode": name, "on": on]) }

    /// Проверить там обновления или поставить скачанное, тогда Agentmeister перезапустится и связь вернется сама.
    func update(install: Bool) async throws { _ = try await ask("update", ["install": install]) }

    /// Продолжить сессию вкладки, в которой агент вышел.
    func resume(_ tab: String) async throws { _ = try await ask("tab-resume", ["tab": tab]) }

    /// Закрыть вкладку: агент на том Mac завершится.
    func close(_ tab: String) async throws { _ = try await ask("close", ["tab": tab]) }

    /// Прошлые запросы вкладки для ↑ и ↓, новые первыми.
    func prompts(_ tab: String) async throws -> [String] { RemoteMacWire.history(try await ask("history", ["tab": tab])) }

    func commands(_ tab: String) async throws -> [RemoteCommand] {
        if let demoCommands { return demoCommands }
        return RemoteMacWire.commands(try await ask("commands", ["tab": tab]))
    }
}

// MARK: браузер

extension RemoteMacSession {
    /// Новый поток до mihomo того Mac. [via]: подписка, "" каскад.
    func webOpen(via: String) async throws -> RemoteWebOpened {
        let o = try await ask("web-open", ["via": via, "window": RemoteHost.webWindow])
        guard let sid = o["sid"] as? Int else { throw RemoteMacError.broken("web") }
        func text(_ key: String) -> String? { (o[key] as? String).flatMap { $0.isEmpty || $0.count > 64 ? nil : $0 } }
        let window = (o["window"] as? Int).flatMap { $0 > 0 ? $0 : nil }
        if let window { webOut[sid] = (window, 0, nil) }
        return RemoteWebOpened(sid: sid, zone: text("zone"), language: text("language"), exit: text("exit"), window: window)
    }

    /// Слушать поток. Канал закрылся: придет closed.
    func webListen(_ sid: Int, _ handler: @escaping (RemoteWebEvent) -> Void) {
        // канал, в котором поток открыли, уже закрылся
        guard let early = webEarly.removeValue(forKey: sid) else { return handler(.closed) }
        early.forEach(handler)
        if early.last != .closed { web[sid] = handler }
    }

    /// next: можно слать дальше. Сразу, если окно не заполнено, иначе после подтверждения. Поток закрыли: не зовется.
    func webSend(_ sid: Int, _ data: Data, next: @escaping () -> Void = {}) {
        guard web[sid] != nil else { return }
        link?.post("web-data", ["sid": sid, "data": data.base64EncodedString()])
        guard var out = webOut[sid] else { return next() }
        out.unacked += data.count
        let full = out.unacked >= out.window
        if full { out.next = next }
        webOut[sid] = out
        if !full { next() }
    }

    /// Байты потока дошли до окна браузера.
    func webAck(_ sid: Int, _ bytes: Int) {
        guard web[sid] != nil else { return }
        link?.post("web-ack", ["sid": sid, "bytes": bytes])
    }

    func webClose(_ sid: Int) {
        // поток закрыли с той стороны или вместе с каналом: в новом канале этот номер уже чужой
        webOut[sid] = nil
        guard web.removeValue(forKey: sid) != nil || webEarly.removeValue(forKey: sid) != nil else { return }
        link?.post("web-close", ["sid": sid])
    }

    private func webEvent(_ sid: Int, _ event: RemoteWebEvent) {
        if let handler = web[sid] { handler(event) } else { webEarly[sid]?.append(event) }
    }

    private func dropWeb() {
        let open = web.values
        web = [:]
        webEarly = [:]
        webOut = [:]
        open.forEach { $0(.closed) }
    }
}
