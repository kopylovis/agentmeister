import CryptoKit
import Foundation
import SwiftTerm

/// Вкладка глазами телефона (remote/PROTOCOL.md, раздел 8). Только то, что телефону нужно для списка:
/// без путей проекта, переменных окружения и id сессий.
struct RemoteTab: Equatable {
    var id: String
    var title: String
    var project: String
    /// claude, codex, agy или terminal.
    var agent: String
    /// waiting, busy, idle, exited или unknown (у Codex и Antigravity статуса нет).
    var status: String
    var direct: Bool
    var subscription: String?
    var exit: String?
    var strict: Bool
    /// Терминал и служебные вкладки: телефон их только смотрит.
    var readOnly: Bool
    /// id иконки проекта для запроса `icon`, если она есть.
    var icon: String? = nil
    /// Вкладка параллельной задачи: id вкладки-родителя.
    var parent: String? = nil
    /// Сессия идет каскадом (в subscription тогда подписка, на которой каскад сейчас): браузер вкладки тоже
    /// идет каскадом, а не этой подпиской.
    var cascade: Bool = false
    /// «Не спать»: Mac не уснет, пока идет сессия.
    var awake: Bool = false
    /// Строгий режим можно включить: Claude Code через proxy (у остальных его нет).
    var canStrict: Bool = false
    /// Вкладку можно переименовать: сессия Claude Code, у которой уже есть id.
    var canRename: Bool = false
    /// Подзадачи в работе: фоновые агенты, которые еще не закончили, идущие фоновые команды и занятые вкладки
    /// параллельных задач. Телефон подсвечивает вкладку в списке, даже когда сама она свободна.
    var working: Int = 0
    /// Подзадачи для кольца вокруг точки, как у вкладки на Mac (SubtaskBatch): id и running, done или failed.
    /// Пачку и ее задержку после конца телефон собирает сам по тем же правилам.
    var ring: [RingItem] = []
    /// Ход оборвала ошибка или лимит. status при этом idle: старый телефон показывает вкладку свободной.
    var failed: Failed? = nil
    /// Ход закончен, но сессия проснется сама. status тоже idle.
    var waits: Waits? = nil
    /// Вкладка запускается, и экрана у нее еще нет. Поверх любого status: между двумя процессами он exited.
    var starting: TabStarting? = nil

    /// Сколько фоновых агентов и команд остановится вместе с сессией. Параллельные задачи живут в своих вкладках и идут дальше.
    var stopping: Int { ring.count { $0.state == "running" && ($0.id.hasPrefix("agent-") || $0.id.hasPrefix("shell-")) } }

    /// То же предложением для вопроса, с пробелом в конце, или пусто. Агент при этом может быть свободен: он ждет workflow.
    func stops(_ l: L) -> String {
        stopping > 0 ? l.t("Фоновые агенты и команды остановятся: \(stopping). ", "Background agents and commands will stop: \(stopping). ") : ""
    }

    /// Список вкладок для сообщения `tabs`, который влезает в одно сообщение Noise ([limit] байт JSON). Много
    /// вкладок с длинным кольцом подзадач и длинными названиями туда не влезали: ответ получал too-big, а событие
    /// рвало канал. Сначала короче кольцо, потом названия и проекты, в крайнем случае вкладки с конца не уходят.
    static func wire(_ tabs: [RemoteTab], limit: Int = NoiseCrypto.maxPlaintext - 1024) -> [[String: Any]] {
        func size(_ list: [[String: Any]]) -> Int {
            (try? JSONSerialization.data(withJSONObject: ["t": "tabs", "tabs": list]))?.count ?? .max
        }
        func cut(_ text: String, _ n: Int) -> String { text.count > n ? String(text.prefix(n - 1)) + "…" : text }
        var list = tabs.map(\.json)
        if size(list) <= limit { return list }
        for (ring, text) in [(8, 200), (0, 80), (0, 32)] {
            list = tabs.map { tab in
                var t = tab
                t.ring = fit(t.ring, ring)
                t.title = cut(t.title, text)
                t.project = cut(t.project, text)
                return t.json
            }
            if size(list) <= limit { return list }
        }
        while !list.isEmpty, size(list) > limit { list.removeLast() }
        return list
    }

    /// Подписка, через которую пойдет браузер вкладки (`via` в web-open), "" каскад.
    var browserVia: String { cascade ? "" : subscription ?? "" }

    struct Waits: Equatable {
        /// Чего ждет, на языке этого Mac: "ждет 1 команду, проснется в 14:30".
        var text: String
        /// Ближайший запуск по расписанию.
        var next: Double? = nil

        var json: [String: Any] {
            var out: [String: Any] = ["text": RemotePushEvent.clip(text, 120)]
            if let next { out["next"] = Int(next) }
            return out
        }
    }

    struct Failed: Equatable {
        var at: Double
        /// limit, login, server или other.
        var kind: String
        /// Причина простыми словами на языке этого Mac.
        var text: String
        /// Когда сбросится лимит.
        var resets: Double? = nil

        var json: [String: Any] {
            var out: [String: Any] = ["at": Int(at), "kind": kind, "text": RemotePushEvent.clip(text, 120)]
            if let resets { out["resets"] = Int(resets) }
            return out
        }
    }

    struct RingItem: Equatable {
        var id: String
        var state: String
    }

    /// Новое название с телефона одной строкой, как его запишет `sessions rename`. nil: пустое, длинное или с управляющими символами.
    static func cleanTitle(_ text: String) -> String? {
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !clean.isEmpty, clean.count <= 200, !clean.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return nil }
        return clean
    }

    /// Кольцо не длиннее limit. Лишними считаются законченные: у workflow агентов бывают десятки, и идущие могли бы не войти.
    static func fit(_ ring: [RingItem], _ limit: Int) -> [RingItem] {
        Array(SubAgents.fit(ring, limit: limit) { $0.state == "running" }.prefix(limit))
    }

    var json: [String: Any] {
        var out: [String: Any] = ["id": id, "title": title, "project": project, "agent": agent, "status": status,
                                  "direct": direct, "strict": strict, "readOnly": readOnly]
        if let subscription { out["sub"] = subscription }
        if let exit { out["exit"] = exit }
        if let icon { out["icon"] = icon }
        if let parent { out["parent"] = parent }
        if cascade { out["cascade"] = true }
        // всегда, и false тоже: по отсутствию поля телефон узнает Mac старее 1.64, который tab-set не понимает
        out["awake"] = awake
        if canStrict { out["canStrict"] = true }
        if canRename { out["canRename"] = true }
        if working > 0 { out["working"] = working }
        if !ring.isEmpty { out["ring"] = ring.map { ["id": $0.id, "state": $0.state] } }
        if let failed { out["failed"] = failed.json }
        if let waits { out["waits"] = waits.json }
        if let starting { out["starting"] = starting.json }
        return out
    }
}

/// Почему Mac не выполнил запрос телефона. Строка уходит телефону как есть.
enum RemoteRefusal: String, Error {
    case noTab = "no-tab"
    case readOnly = "read-only"
    case exited
    case badText = "bad-text"
    case badKey = "bad-key"
    case noProject = "no-project"
    case badAgent = "bad-agent"
    /// Маршрут новой сессии по умолчанию напрямую или "спрашивать": с телефона такую не запустить, маршрут
    /// телефон никогда не ослабляет.
    case route
    /// Браузер с телефона выключен в настройках Mac.
    case webOff = "web-off"
    /// Proxy на Mac не настроен: браузеру некуда идти, напрямую он не ходит.
    case noProxy = "no-proxy"
    case unsupported, badRequest = "bad-request"
    /// mihomo на Mac еще поднимается, спросить снова через секунду. И не поднялся.
    case proxyStarting = "proxy-starting", proxyDown = "proxy-down"
    /// Подзадачи, о которой спросил телефон, уже нет (агента или команду убрали из ряда). У продолжения сессии:
    /// такой сохраненной сессии в проекте нет.
    case gone
    /// Сессия, которую телефон просит продолжить, уже идет не во вкладке, видной телефону: в другом окне, в
    /// терминале или в скрытой с телефона вкладке. Второй агент на той же переписке перемешал бы ответы.
    case live
    /// Перевести запрос нечем: на Mac нет ключа OpenRouter или Google AI Studio.
    case noKey = "no-key"
    /// В поле ввода Claude Code на Mac уже есть текст: сообщение из очереди встало бы к нему, а очистка стерла бы его.
    case draft
    /// Агент ждет ответа на вопрос или разрешение: текст попал бы в этот диалог.
    case waiting
    /// Папка проекта не в git: изменений у нее нет.
    case noGit = "no-git"
    /// Mac не смог это сделать, причины у него нет.
    case failed
    /// Это уже делается.
    case busy
    /// В ветке задачи еще работает агент.
    case running
    /// Ori Code с телефона без модели: ни своей в запросе, ни модели по умолчанию на Mac. Ori взял бы
    /// openrouter/auto, где модель под каждый запрос выбирает OpenRouter.
    case noModel = "no-model"
    case noEffort = "no-effort"
}

/// Сохраненная сессия проекта для «Продолжить» в листе новой сессии на телефоне (`sessions`), как последние
/// сессии проекта в боковой панели Mac.
struct RemoteSession: Equatable {
    var id: String
    var title: String
    /// claude или codex.
    var agent: String
    /// Секунды Unix последней записи в сессию.
    var at: Int
    var branch: String?
    /// Вкладка, в которой сессия открыта, если телефон ее видит: продолжение просто откроет ее.
    var tab: String?
    /// Идет вне вкладок, видных телефону (другое окно, терминал, скрытая вкладка): продолжить нельзя, `live`.
    var elsewhere = false

    var json: [String: Any] {
        var out: [String: Any] = ["id": id, "title": title, "agent": agent, "at": at]
        if let branch { out["branch"] = branch }
        if let tab { out["tab"] = tab }
        if elsewhere { out["elsewhere"] = true }
        return out
    }

    /// Новые первыми, не больше [limit]. [tabs]: id сессии -> id вкладки, видной телефону; [elsewhere]: идут
    /// где-то еще.
    static func list(_ sessions: [AppState.Session], tabs: [String: String], elsewhere: Set<String>,
                     limit: Int = 20) -> [RemoteSession] {
        sessions.sorted { $0.mtime > $1.mtime }.prefix(limit).map { s in
            let title = s.title.split(whereSeparator: \.isNewline).joined(separator: " ").trimmingCharacters(in: .whitespaces)
            let tab = tabs[s.id]
            return RemoteSession(id: s.id, title: String(title.prefix(200)), agent: s.kind.rawValue, at: Int(untrusted: s.mtime) ?? 0,
                                 branch: s.branch.isEmpty ? nil : s.branch, tab: tab,
                                 elsewhere: tab == nil && elsewhere.contains(s.id))
        }
    }
}

/// Проект для списка «Новая сессия» на телефоне: имя и id без пути.
struct RemoteProject: Equatable {
    var id: String
    var name: String
    /// id иконки проекта, как у вкладок: картинку телефон берет запросом `icon`.
    var icon: String? = nil
    var json: [String: Any] {
        var out: [String: Any] = ["id": id, "name": name]
        if let icon { out["icon"] = icon }
        return out
    }

    /// Короткий хеш пути: телефону не нужен путь с именем пользователя.
    static func id(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }
}

/// Маршрут новой сессии, который назвал телефон или другой Mac.
enum RemoteRoute: Hashable {
    /// Не назвал: маршрут агента по умолчанию, только если он через proxy.
    case standard
    /// "" каскад, иначе подписка.
    case proxy(String)
    /// Мимо proxy и без песочницы. Только по явному выбору человека, сам сюда ни один маршрут не скатывается.
    case direct

    /// nil: поля спорят друг с другом или не того вида. Гадать нельзя: ошибка открыла бы сессию не тем маршрутом.
    init?(wire o: [String: Any]) {
        let via = o["via"] as? String
        guard o["via"] == nil || via != nil else { return nil }
        switch o["direct"] {
        case nil: self = via.map(RemoteRoute.proxy) ?? .standard
        case let direct as Bool where direct && via == nil: self = .direct
        default: return nil
        }
    }

    var wire: [String: Any] {
        switch self {
        case .standard: [:]
        case .proxy(let via): ["via": via]
        case .direct: ["direct": true]
        }
    }
}

/// Маршруты новой сессии и браузера для телефона: подписки proxy на выбор и что на Mac стоит по умолчанию у
/// каждого агента и у браузера. Телефон показывает выбор с этим умолчанием и может его сменить.
struct RemoteRoutes: Equatable {
    struct Sub: Equatable {
        var name: String
        var exit: String?
    }

    /// Маршрут по умолчанию: mode proxy (via подписка, nil каскад), direct или ask (выбирать при запуске).
    struct Default: Equatable {
        var mode: String
        var via: String?
    }

    /// Подписки на выбор; пусто, если подписка одна (тогда есть только каскад).
    var subs: [Sub]
    /// Страна выхода каскада.
    var cascadeExit: String?
    /// claude, codex, agy и browser.
    var defaults: [String: Default]

    var json: [String: Any] {
        var out: [String: Any] = [
            "subs": subs.map { s in s.exit.map { ["name": s.name, "exit": $0] } ?? ["name": s.name] },
            "defaults": defaults.mapValues { d in d.via.map { ["mode": d.mode, "via": $0] } ?? ["mode": d.mode] },
        ]
        if let cascadeExit { out["cascadeExit"] = cascadeExit }
        return out
    }

    /// Подписка браузера того Mac: та, что стоит у него, а без нее первая. "" когда подписка одна. Закрытую сторожем тот
    /// Mac на выбор не присылает, но по умолчанию остается она: на другую страну браузер сам не переходит.
    var browserHome: String { defaults[RouteTarget.browser.rawValue]?.via ?? subs.first?.name ?? "" }

    /// Подписку браузера закрыл сторож того Mac.
    var browserClosed: Bool { !browserHome.isEmpty && !subs.contains { $0.name == browserHome } }
}

/// Откуда мост берет вкладки. В приложении это Workspace, в тестах подделка.
@MainActor
protocol RemoteTabSource: AnyObject {
    func remoteTabs() -> [RemoteTab]
    func previewSession(_ id: String) -> (project: URL, session: String)?
    /// Видимый экран вкладки текстом, строки без хвостовых пробелов. nil: такой вкладки нет.
    /// Видимый экран вкладки. С [to]: только строки истории [from, to) без обрезки поля ввода (кусок над экраном).
    func remoteScreen(_ id: String, from: Int?, to: Int?) -> RemoteScreen?
    /// Звать handler с потока терминала на каждый вывод вкладки, nil: больше не звать. false: такой вкладки нет.
    func remoteOutput(_ id: String, _ handler: (@Sendable () -> Void)?) -> Bool
    /// now: отправить сразу, как Ctrl+Enter в Claude Code (пока агент занят, Enter ставит запрос в очередь).
    func remoteSend(_ id: String, text: String, now: Bool) -> RemoteRefusal?
    func remoteAnswerText(_ id: String, text: String, mark: String) -> RemoteRefusal?
    func remoteKey(_ id: String, key: String) -> RemoteRefusal?
    /// Вопрос, на который ответила бы клавиша, нажатая сейчас.
    func remoteQuestion(_ id: String) -> RemoteKeyQuestion?
    /// Ответ кнопкой на вопрос с вариантами (choice). У Ori Code ответ уходит его серверу, у остальных клавишей.
    func remoteChoiceAnswer(_ id: String, key: String) -> RemoteRefusal?
    func remoteProjects() -> [RemoteProject]
    /// Подписки и маршруты по умолчанию для выбора на телефоне. nil: proxy не настроен.
    func remoteRoutes() -> RemoteRoutes?
    /// Новая вкладка агента в проекте. [model]: модель Ori Code, nil модель по умолчанию на Mac. Возвращает id вкладки.
    func remoteOpen(project: String, agent: String, prompt: String?, route: RemoteRoute, model: String?) -> Result<String, RemoteRefusal>
    /// Агенты, которые стоят на Mac, для выбора в новой сессии на телефоне.
    func remoteAgents() -> [String]
    /// Модель Ori Code по умолчанию на Mac: ее возьмет новая вкладка Ori с телефона без своей.
    func remoteOriModel() -> String?
    /// Последние сохраненные сессии проекта, новые первыми. [agent] nil: claude, codex и ori вместе.
    func remoteSessions(project: String, agent: String?) -> Result<[RemoteSession], RemoteRefusal>
    /// Продолжить сохраненную сессию проекта маршрутом [route], как у [remoteOpen]. Уже открыта во вкладке, видной
    /// телефону: id этой вкладки без второго запуска. Возвращает id вкладки.
    func remoteResume(project: String, agent: String, session: String, route: RemoteRoute) -> Result<String, RemoteRefusal>
    /// Новая вкладка Claude Code с контекстом вкладки Codex, в той же папке и тем же маршрутом. [direct]: каким
    /// маршрут видел человек, когда соглашался. Вкладка уже идет другим, отказ gone. Возвращает id вкладки.
    func remoteMoveToClaude(_ id: String, direct: Bool) -> Result<String, RemoteRefusal>
    /// Перезапустить Agentmeister, как «Перезапустить…» в меню приложения: вкладки и сессии вернутся сами.
    func remoteRestart()
    /// Режимы и обновление Agentmeister.
    func remoteStatus() -> RemoteStatus
    /// Заряд и загрузка этого Mac.
    func remoteLoad() -> MacLoad
    /// Включить или выключить режим. Возвращается, когда команда отработала.
    func remoteMode(_ name: String, on: Bool) async -> RemoteRefusal?
    /// Проверить обновления, а с install поставить скачанное: приложение перезапустится.
    func remoteUpdate(install: Bool) -> RemoteRefusal?
    /// На Mac есть ключ перевода: телефон тогда показывает кнопку перевода в строке ввода.
    func remoteCanTranslate() -> Bool
    /// Перевести запрос на английский, как ⌘⇧T в строке ввода Mac. Отказ сразу или nil, а потом [done] с переводом
    /// или с причиной, почему перевода нет (короткий текст для человека).
    func remoteTranslate(_ text: String, done: @escaping @MainActor (_ english: String?, _ reason: String?) -> Void) -> RemoteRefusal?
    /// Закрыть вкладку агента: процесс завершается, как кнопкой закрытия.
    func remoteClose(_ id: String) -> RemoteRefusal?
    /// Продолжить сессию вкладки, в которой агент вышел или уснул, тем же маршрутом. Идущая вкладка остается как есть.
    func remoteTabResume(_ id: String) -> RemoteRefusal?
    /// Поставить вкладку сразу после [near] или, без [after], сразу перед ней.
    func remoteTabMove(_ id: String, near: String, after: Bool) -> RemoteRefusal?
    /// Переименовать сессию вкладки, как в ее меню на Mac. Возвращается, когда название записано.
    func remoteTabRename(_ id: String, title: String) async -> RemoteRefusal?
    /// Прошлые запросы вкладки для ↑ и ↓ на телефоне, новые первыми.
    func remoteHistory(_ id: String) -> Result<[String], RemoteRefusal>
    /// PNG иконки проекта по id из списка вкладок. nil: такой иконки нет.
    func remoteIcon(_ id: String) -> Data?
    /// Заметки Heads up и You should know от Claude Code, новые первыми.
    func remoteNotes() -> [RemoteNote]
    /// Эти заметки прочли с телефона или другого Mac.
    func remoteNotesRead(_ ids: Set<String>)
    /// Команды через "/" для агента вкладки.
    func remoteCommands(_ id: String) -> Result<[RemoteCommand], RemoteRefusal>
    /// Подробности подзадачи вкладки: kind agent или shell. gone: такой подзадачи уже нет.
    func remoteSubtask(_ id: String, kind: String, item: String) -> Result<[String: Any], RemoteRefusal>
    /// Остановить подзадачу вкладки. Команду Mac останавливает сам, false. Фонового агента просит остановить сессию, true:
    /// он закончится, когда сессия дойдет до этой просьбы.
    func remoteSubtaskStop(_ id: String, kind: String, item: String) async -> Result<Bool, RemoteRefusal>
    /// «Не спать» и строгий режим вкладки, как в ее меню на Mac. Строгий режим перезапускает ту же сессию.
    func remoteSet(_ id: String, awake: Bool?, strict: Bool?) -> RemoteRefusal?
    /// Сообщения из очереди Claude Code на правку, как ↑ в пустом поле на Mac: они уходят из очереди, поле на Mac
    /// очищается, а [done] получает их текст для поля ввода телефона. Отказ сразу или nil, а потом [done].
    func remoteQueueEdit(_ id: String, done: @escaping @MainActor (Result<String, RemoteRefusal>) -> Void) -> RemoteRefusal?
    /// Забранное из очереди некому отдать: вернуть в поле вкладки, не отправляя.
    func remoteQueueBack(_ id: String, text: String)
    /// Модели, на которые можно перевести вкладку Claude Code или Codex, с отметкой у текущей.
    func remoteModels(_ id: String) -> Result<RemoteModelList, RemoteRefusal>
    /// Сменить усилие, модель остается.
    func remoteEffortSet(_ id: String, effort: String) -> RemoteRefusal?
    /// Сменить модель вкладки командой /model в поле агента.
    func remoteModelSet(_ id: String, model: String) -> RemoteRefusal?
    /// Экран проекта: git, бэклог, параллельные задачи.
    func remoteProject(_ id: String) async -> Result<RemoteProjectInfo, RemoteRefusal>
    /// Незакоммиченные изменения проекта или папки вкладки.
    func remoteChanges(project: String?, tab: String?) async -> Result<RemoteChanges, RemoteRefusal>
    /// Дифф файла из этих изменений, строки с [from].
    func remoteDiff(project: String?, tab: String?, path: String, from: Int) async -> Result<RemoteDiff, RemoteRefusal>
    /// Новая параллельная задача в своей ветке и worktree.
    func remoteParallelNew(_ task: RemoteParallelTask) async -> Result<RemoteOpened, RemoteRefusal>
    /// Агент в worktree задачи, у которой вкладки нет.
    func remoteParallelOpen(project: String, branch: String, agent: String, prompt: String?, route: RemoteRoute, model: String?) async -> Result<RemoteOpened, RemoteRefusal>
    /// Завершить задачу: pr, merge или drop. Идет в фоне, как именно, говорит remoteParallelRuns.
    func remoteParallelFinish(project: String, branch: String, action: String, force: Bool) -> RemoteRefusal?
    func remoteParallelRuns(project: String) -> Result<[RemoteParallelRun], RemoteRefusal>
    /// Поиск по всем перепискам, кроме скрытых вкладок.
    func remoteSearch(_ query: String) async -> Result<RemoteSearchResults, RemoteRefusal>
    /// Конец переписки по полному id сессии.
    func remoteRead(_ session: String) async -> Result<RemoteTranscript, RemoteRefusal>
}

extension RemoteTabSource {
    func remoteQuestion(_ id: String) -> RemoteKeyQuestion? { remoteScreen(id, from: nil, to: nil)?.choice.map(RemoteKeyQuestion.init) }
    func remoteAnswerText(_ id: String, text: String, mark: String) -> RemoteRefusal? { .unsupported }
    func previewSession(_ id: String) -> (project: URL, session: String)? { nil }
    func remoteCanTranslate() -> Bool { false }
    func remoteStatus() -> RemoteStatus { .init() }
    func remoteLoad() -> MacLoad { .init() }
    func remoteMode(_ name: String, on: Bool) async -> RemoteRefusal? { .unsupported }
    func remoteUpdate(install: Bool) -> RemoteRefusal? { .unsupported }
    func remoteTranslate(_ text: String, done: @escaping @MainActor (_ english: String?, _ reason: String?) -> Void) -> RemoteRefusal? { .noKey }
    func remoteSubtask(_ id: String, kind: String, item: String) -> Result<[String: Any], RemoteRefusal> { .failure(.noTab) }
    func remoteSubtaskStop(_ id: String, kind: String, item: String) async -> Result<Bool, RemoteRefusal> { .failure(.noTab) }
    func remoteSet(_ id: String, awake: Bool?, strict: Bool?) -> RemoteRefusal? { .noTab }
    func remoteTabResume(_ id: String) -> RemoteRefusal? { .noTab }
    func remoteQueueEdit(_ id: String, done: @escaping @MainActor (Result<String, RemoteRefusal>) -> Void) -> RemoteRefusal? { .noTab }
    func remoteQueueBack(_ id: String, text: String) {}
    func remoteModels(_ id: String) -> Result<RemoteModelList, RemoteRefusal> { .failure(.noTab) }
    func remoteEffortSet(_ id: String, effort: String) -> RemoteRefusal? { .noTab }
    func remoteModelSet(_ id: String, model: String) -> RemoteRefusal? { .noTab }
    func remoteProject(_ id: String) async -> Result<RemoteProjectInfo, RemoteRefusal> { .failure(.noProject) }
    func remoteChanges(project: String?, tab: String?) async -> Result<RemoteChanges, RemoteRefusal> { .failure(.noProject) }
    func remoteDiff(project: String?, tab: String?, path: String, from: Int) async -> Result<RemoteDiff, RemoteRefusal> { .failure(.noProject) }
    func remoteParallelNew(_ task: RemoteParallelTask) async -> Result<RemoteOpened, RemoteRefusal> { .failure(.noProject) }
    func remoteParallelOpen(project: String, branch: String, agent: String, prompt: String?, route: RemoteRoute, model: String?) async -> Result<RemoteOpened, RemoteRefusal> { .failure(.noProject) }
    func remoteMoveToClaude(_ id: String, direct: Bool) -> Result<String, RemoteRefusal> { .failure(.unsupported) }
    func remoteParallelFinish(project: String, branch: String, action: String, force: Bool) -> RemoteRefusal? { .noProject }
    func remoteParallelRuns(project: String) -> Result<[RemoteParallelRun], RemoteRefusal> { .failure(.noProject) }
    func remoteSearch(_ query: String) async -> Result<RemoteSearchResults, RemoteRefusal> { .failure(.failed) }
    func remoteOutput(_ id: String, _ handler: (@Sendable () -> Void)?) -> Bool { false }
    func remoteRead(_ session: String) async -> Result<RemoteTranscript, RemoteRefusal> { .failure(.gone) }
}

/// Карточка заметки плагина you-should-know на экране Claude Code: тег, заголовок, пояснение (после Learn more) и
/// кнопки из ее нижней строки, как они там написаны: "1: Learn more", "2: Chat in main session" и так далее.
struct RemoteCard: Equatable {
    struct Option: Equatable {
        var key: String
        var label: String
    }
    var tag: String
    var headline: String
    var detail: String?
    var options: [Option]

    var json: [String: Any] {
        var out: [String: Any] = ["tag": tag, "headline": headline, "options": options.map { ["key": $0.key, "label": $0.label] }]
        if let detail { out["detail"] = detail }
        return out
    }

    /// Заголовок без лишних пробелов: им телефон и Mac сверяют, та ли карточка на экране.
    static func same(_ a: String, _ b: String) -> Bool {
        a.split(whereSeparator: \.isWhitespace).joined(separator: " ") == b.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

/// Вопрос агента с вариантами ответа на экране: диалог Claude Code на месте поля ввода (разрешение, которое не прошло
/// через хук, выбор) или оценка сессии "How is Claude doing this session?". Телефон показывает его карточкой с
/// кнопками, ответ уходит клавишей варианта.
struct RemoteChoice: Equatable {
    var kind: String
    var title: String?
    var question: String
    var options: [RemoteCard.Option]
    /// Все, что написано в диалоге над пунктами: вопрос "Do you want to proceed?" у каждой команды один и тот же.
    var detail = ""
    /// Метка, которую прислал другой Mac: текста диалога у нас нет.
    var sentMark: String?
    var acceptsText = false
    /// Диалог Claude Code без номеров у пунктов ("❯ No, exit"): номер пункта под стрелкой, с 0. Цифра такой
    /// диалог не выбирает, ответ идет стрелками и Enter (arrowPresses). В метку и сравнение не входит: стрелку
    /// могли сдвинуть на Mac, а вопрос тот же.
    var selected: Int?
    var answerMark: String? { kind == "codex" && acceptsText ? mark : nil }

    /// По метке Mac узнает, что отвечают на тот вопрос, который сейчас на экране. Пробелы не в счет: другая ширина
    /// терминала переносит строки иначе.
    var mark: String {
        if let sentMark { return sentMark }
        let text = ([kind, title ?? "", question, detail] + options.flatMap { [$0.key, $0.label] })
            .map { $0.filter { !$0.isWhitespace } }.joined(separator: "\u{0}")
        return SHA256.hash(data: Data(text.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    static func == (a: RemoteChoice, b: RemoteChoice) -> Bool {
        a.kind == b.kind && a.title == b.title && a.question == b.question && a.options == b.options && a.mark == b.mark && a.acceptsText == b.acceptsText
    }

    /// Клавиши (имена из RemoteInput.keys), которые выбирают пункт key в диалоге без номеров: стрелки от
    /// выбранного пункта и Enter. nil: у пунктов номера, хватит цифры.
    func arrowPresses(_ key: String) -> [String]? {
        guard let selected, let n = options.firstIndex(where: { $0.key == key }) else { return nil }
        return Array(repeating: n < selected ? "up" : "down", count: abs(n - selected)) + ["enter"]
    }

    var json: [String: Any] {
        var out: [String: Any] = ["kind": kind, "question": question, "mark": mark, "options": options.map { ["key": $0.key, "label": $0.label] }]
        if acceptsText { out["acceptsText"] = true }
        if let title { out["title"] = title }
        return out
    }
}

/// Вопрос на экране вкладки глазами клавиши с телефона.
struct RemoteKeyQuestion: Equatable {
    /// Метка вопроса (RemoteChoice.mark). nil: на телефоне он в листе разрешений или еще не показан, и клавишей на него
    /// не ответить.
    var mark: String?
    /// Оценка сессии висит над полем ввода и берет только цифры, остальное попадает в поле.
    var digits = false

    init(mark: String?) { self.mark = mark }
    init(_ choice: RemoteChoice) {
        mark = choice.mark
        digits = choice.kind == "survey"
    }

    /// Отменить, прервать, сдвинуть стрелку и открыть переписку можно и вслепую: ответа из этого не получится.
    static let safe: Set<String> = ["esc", "ctrl-c", "up", "down", "ctrl-o", "ctrl-e"]

    func takes(_ key: String) -> Bool { digits ? key.allSatisfy(\.isNumber) : !Self.safe.contains(key) }
}

/// Экран вкладки для телефона: строки и отрезки с цветом и начертанием (раздел 8 PROTOCOL.md).
struct RemoteScreen: Equatable {
    /// Отрезок строки: начало и длина в UTF-16 (как строки в Kotlin), цвет ("a<0-255>" из палитры терминала или
    /// "#rrggbb"), флаги: 1 жирный, 2 тусклый, 4 курсив. [link]: адрес именованной ссылки (OSC 8), пятым элементом и только когда он есть.
    struct Run: Equatable {
        var start: Int
        var length: Int
        var color: String?
        var flags: Int
        var link: String? = nil
        var json: [Any] { [start, length, color ?? "", flags] + (link.map { [$0] } ?? []) }
        /// Сколько байт отрезок займет в сообщении, с запасом.
        var cost: Int { 24 + (link.map { $0.utf8.count + 4 } ?? 0) }
    }
    var lines: [String]
    var runs: [[Run]]
    /// Подсказка агента в поле ввода (тусклый текст, который Claude Code предлагает отправить следующим).
    /// Само поле ввода на телефон не идет, телефон показывает подсказку в своей строке ввода.
    var suggestion: String?
    /// Текст, который уже стоит в поле ввода агента на Mac (набрали там или вставила заметка). Запрос с телефона
    /// допишется после него.
    var draft: String?
    /// Контекст сессии и лимиты подписки агента, если они известны.
    var meter: RemoteMeter?
    /// Модель, на которой работает агент, если она известна.
    var model: RemoteModel?
    /// Абсолютный номер строки терминала, с которой начинается каждая строка (пусто, если неизвестно).
    var rows: [Int] = []
    /// Самая старая строка, которую терминал еще хранит: выше нее истории нет.
    var oldest: Int?
    /// Карточка Heads up или You should know, которую Claude Code сейчас показывает (из текста она вырезана).
    var card: RemoteCard?
    /// Ширина терминала в колонках: по ней телефон склеивает строки, которые агент сам перенес по ширине.
    var cols: Int?
    /// Фон каждой строки во всю ширину (подложка diff и запросов), nil: без фона. Пусто, если неизвестно.
    var fills: [String?] = []
    /// Запросы пользователя во всей прокрутке вкладки: номер строки терминала и текст, как у закрепленной полосы
    /// на Mac. Телефон по ним показывает свой закрепленный заголовок, даже когда строки запроса у него нет.
    var prompts: [PromptMark] = []
    /// Вопрос с вариантами, на который агент ждет ответа (диалог или оценка). nil: такого нет.
    var choice: RemoteChoice?
    /// Подзадачи вкладки: параллельные задачи, фоновые агенты и команды. nil: их нет.
    var subtasks: RemoteSubtasks?

    init(lines: [String], runs: [[Run]]? = nil, suggestion: String? = nil, meter: RemoteMeter? = nil) {
        self.lines = lines
        self.runs = runs ?? lines.map { _ in [] }
        self.suggestion = suggestion
        self.meter = meter
    }

    /// Экран не больше limit байт UTF-8: лишнее срезается сверху, низ экрана важнее.
    func fit(limit: Int) -> RemoteScreen {
        var out = self
        let extra = (suggestion?.utf8.count ?? 0) + (draft?.utf8.count ?? 0) + prompts.reduce(0) { $0 + $1.text.utf8.count + 16 } + (subtasks?.size ?? 0)
        var size = zip(lines, runs).reduce(extra) { $0 + $1.0.utf8.count + 8 + $1.1.reduce(0) { $0 + $1.cost } }
        while size > limit, !out.lines.isEmpty {
            size -= out.lines.removeFirst().utf8.count + 8 + out.runs.removeFirst().reduce(0) { $0 + $1.cost }
            if !out.rows.isEmpty { out.rows.removeFirst() }
            if !out.fills.isEmpty { out.fills.removeFirst() }
        }
        return out
    }

    func prefix(_ n: Int) -> RemoteScreen {
        var out = RemoteScreen(lines: Array(lines.prefix(n)), runs: Array(runs.prefix(n)), suggestion: suggestion, meter: meter)
        out.rows = Array(rows.prefix(n))
        out.fills = Array(fills.prefix(n))
        out.prompts = prompts
        out.choice = choice
        out.oldest = oldest
        out.card = card
        out.cols = cols
        out.draft = draft
        return out
    }

    /// Без строк [range]: карточка заметки, вырезанная из середины.
    func removing(_ range: Range<Int>) -> RemoteScreen {
        var out = self
        out.lines.removeSubrange(range)
        out.runs.removeSubrange(range)
        if out.rows.count >= range.upperBound { out.rows.removeSubrange(range) }
        if out.fills.count >= range.upperBound { out.fills.removeSubrange(range) }
        return out
    }
}

/// Очередь Claude Code на экране. Запрос, отправленный, пока агент занят, ждет в очереди: под ним тусклая строка
/// "⎿  Queued · ctrl+x ctrl+s to send now" (в узком окне без "Queued"), а в пустом поле подсказка "Press up to edit
/// queued messages". ↑ забирает сообщения в поле. В новом Claude Code ↑ сперва выделяет одно, и подсказка просит
/// Enter, чтобы его открыть.
enum RemoteQueue {
    /// На экране есть сообщение в очереди.
    static func queued(_ lines: [String]) -> Bool {
        lines.contains { line in
            let t = line.trimmingCharacters(in: .whitespaces)
            return t.contains("Press up to edit queued") || t.contains("Press up to select a queued message")
                || ((t.hasPrefix("⎿") || t.hasPrefix("Queued")) && t.hasSuffix("to send now"))
        }
    }

    /// Сообщения очереди в порядке экрана: запрос "❯ …" над строкой "to send now", с переносами одной строкой.
    static func messages(_ lines: [String]) -> [String] {
        let lines = lines.map { $0.trimmingCharacters(in: .whitespaces) }
        return lines.indices.compactMap { i in
            guard lines[i].hasPrefix("⎿") || lines[i].hasPrefix("Queued"), lines[i].hasSuffix("to send now") else { return nil }
            var text: [String] = []
            for line in lines[..<i].reversed() {
                if line.isEmpty { return nil }
                if let mark = ["❯ ", "> "].first(where: line.hasPrefix) {
                    return ([String(line.dropFirst(mark.count))] + text).joined(separator: " ")
                }
                text.insert(line, at: 0)
            }
            return nil
        }
    }

    /// ↑ выделил сообщение очереди, Enter откроет его для правки.
    static func selecting(_ lines: [String]) -> Bool {
        lines.contains { $0.contains("Press Enter to edit the selected message") }
    }
}

/// Забрать сообщение очереди из поля Claude Code: дождаться его, запомнить и стереть. Пока текст стоит в поле, он не
/// забран: следующий запрос ушел бы вместе с ним.
struct RemoteQueueTake {
    enum Act: Equatable { case wait, press(String), taken(String), failed(RemoteRefusal) }

    private var opened = false
    private var text: String?
    private var ticks = 0
    private var empty = 0

    /// Зовут каждые 0,1 с с тем, что на экране: до 2,5 с на сообщение и до 4 с на очистку.
    mutating func next(draft: String?, selecting: Bool) -> Act {
        ticks += 1
        if let text {
            // один пустой кадр бывает посреди перерисовки
            empty = draft == nil ? empty + 1 : 0
            if empty >= 2 { return .taken(text) }
            if ticks > 40 { return .failed(.draft) }
            return draft != nil && ticks % 2 == 0 ? .press(RemoteInput.clearLine) : .wait
        }
        if let draft {
            text = draft
            ticks = 0
            return .press(RemoteInput.clearLine)
        }
        if !opened, selecting {
            // Enter только при этой подсказке: в пустом поле без выделения он отправил бы очередь сразу
            opened = true
            return .press("\r")
        }
        return ticks > 25 ? .failed(.gone) : .wait
    }
}

enum RemoteInput {
    /// Клавиши, которые телефон может нажать во вкладке агента.
    /// y, n и цифры отвечают на диалоги Codex и Antigravity, у которых нет хука разрешений.
    static let keys: [String: String] = ["esc": "\u{1b}", "ctrl-c": "\u{03}", "up": "\u{1b}[A", "down": "\u{1b}[B",
                                         "enter": "\r", "tab": "\t", "y": "y", "n": "n", "1": "1", "2": "2", "3": "3",
                                         "4": "4", "5": "5", "0": "0", "ctrl-o": "\u{0f}", "ctrl-e": "\u{05}"]
    /// Клавиши, которых старые версии не знают: уходят в ответе hello. send-now отправляет текст, который уже стоит в
    /// поле Claude Code, не дожидаясь конца хода.
    static let extraKeys = ["ctrl-o", "ctrl-e", sendNowKey]
    static let sendNowKey = "send-now"

    /// На экране вся переписка, которую Claude Code открывает по Ctrl+O. Поля ввода под ней нет, внизу своя подсказка.
    static func transcript(_ lines: [String]) -> Bool {
        lines.reversed().lazy.filter { !$0.allSatisfy(\.isWhitespace) }.prefix(4).contains { $0.contains("Showing detailed transcript") }
    }
    static let maxText = 16_000
    /// Сколько последних запросов вкладки уходит на телефон с экраном и сколько знаков их текста: заголовку хватает
    /// начала, а все сообщение должно влезть в 64 КБ Noise вместе с экраном.
    static let promptLimit = 100
    static let promptText = 80
    /// Ctrl+E, Ctrl+U, Ctrl+K: стереть строку поля Claude Code по обе стороны курсора, на пустой строке перенос перед
    /// ней или после нее. Агента это не прерывает, в отличие от Ctrl+C. Ctrl+L с 2.1.126 поле не очищает.
    static let clearLine = "\u{05}\u{15}\u{0b}"
    /// Ctrl+X, Ctrl+S: «отправить сразу» в Claude Code.
    static let sendNowChord = ["\u{18}", "\u{13}"]
    /// Сколько строк истории над экраном телефон может попросить.
    static let scrollbackLimit = 3000

    /// Текст запроса без управляющих символов, кроме перевода строки. Иначе телефон мог бы вписать ESC и
    /// управлять терминалом в обход списка клавиш. nil: пусто или слишком длинно.
    static func clean(_ text: String) -> String? {
        let scalars = text.replacingOccurrences(of: "\r\n", with: "\n").unicodeScalars.filter { s in
            s == "\n" || !(s.value < 0x20 || (0x7f...0x9f).contains(s.value))
        }
        let out = String(String.UnicodeScalarView(scalars)).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !out.isEmpty, out.utf8.count <= maxText else { return nil }
        return out
    }

    /// Что вписать в терминал до Enter: многострочный текст вставкой (bracketed paste), чтобы переводы строк не
    /// отправили его по частям. Enter идет отдельно и позже (enterDelay): пришедший в той же записи Claude Code
    /// считает частью вставки и ставит перевод строки вместо отправки.
    static func typed(_ text: String) -> String {
        text.contains("\n") ? "\u{1b}[200~" + text + "\u{1b}[201~" : text
    }

    /// Пауза перед Enter: дольше для длинного текста, который агент разбирает не сразу.
    static func enterDelay(_ text: String) -> TimeInterval {
        0.25 + min(0.75, Double(text.utf8.count) / 20_000)
    }

    /// Строки экрана для телефона. row.text: пустые ячейки пробелами, вторые половины широких символов пропущены.
    /// Строки, которые терминал перенес сам (isWrapped), склеиваются: телефон уже и переносит их по своей ширине.
    static func screenLines(_ rows: [TerminalContentRowSnapshot]) -> [String] { screen(rows).lines }

    /// Строки с отрезками цвета. Пустые ячейки идут пробелами, продолжения широких символов (ширина 0) пропущены,
    /// перенесенные терминалом строки склеены, пробелы в конце строки срезаны вместе с отрезками за ними.
    /// Ячейка экрана без SwiftTerm: текст, ширина (0 у продолжения широкого символа), цвет и флаги.
    struct Cell {
        var text: String
        var width: Int = 1
        var color: String? = nil
        var flags: Int = 0
        /// Фон ячейки в том же виде, что color: по фону последней ячейки строки телефон закрашивает ее во всю ширину.
        var bg: String? = nil
        var link: String? = nil
    }

    /// [links]: адреса ссылок OSC 8 (TerminalCore.links), в самом снимке их нет.
    static func screen(_ rows: [TerminalContentRowSnapshot], links: [Int: [Int: String]] = [:]) -> RemoteScreen {
        screen(rows.map { row in
            let targets = links[row.absoluteRow]
            return row.cells.enumerated().map { col, c -> Cell in
                let a = c.attribute
                func spec(_ color: SwiftTerm.Attribute.Color) -> String? {
                    switch color {
                    case .ansi256(let code): return "a\(code)"
                    case .trueColor(let r, let g, let b): return String(format: "#%02x%02x%02x", r, g, b)
                    default: return nil
                    }
                }
                let flags = (a.style.contains(.bold) ? 1 : 0) | (a.style.contains(.dim) ? 2 : 0) | (a.style.contains(.italic) ? 4 : 0)
                return Cell(text: c.isBlank ? "" : c.text, width: c.width, color: spec(a.fg), flags: flags, bg: spec(a.bg), link: targets?[col])
            }
        }, wrapped: rows.map(\.isWrapped))
    }

    static func screen(_ rows: [[Cell]], wrapped: [Bool]) -> RemoteScreen {
        var lines: [String] = []
        var runs: [[RemoteScreen.Run]] = []
        var starts: [Int] = []
        var fills: [String?] = []
        for (index, (row, isWrapped)) in zip(rows, wrapped).enumerated() {
            if !(isWrapped && !lines.isEmpty) { starts.append(index) } else if !fills.isEmpty { fills.removeLast() }
            // фон строки во всю ширину (diff, запрос пользователя): фон последней ячейки ее последнего ряда
            fills.append(row.last(where: { $0.width != 0 })?.bg)
            var text = (isWrapped && !lines.isEmpty) ? lines.removeLast() : ""
            var lineRuns = (isWrapped && !runs.isEmpty) ? runs.removeLast() : []
            for cell in row where cell.width != 0 {
                let blank = cell.text.isEmpty || cell.text == "\u{0}"
                let ch = blank ? " " : cell.text
                let start = text.utf16.count
                text += ch
                // пробел внутри ссылки тоже ее часть
                guard cell.link != nil || (!blank && ch != " " && (cell.color != nil || cell.flags != 0)) else { continue }
                let n = ch.utf16.count
                if var last = lineRuns.last, last.color == cell.color, last.flags == cell.flags, last.link == cell.link,
                   last.start + last.length == start {
                    last.length += n
                    lineRuns[lineRuns.count - 1] = last
                } else {
                    lineRuns.append(.init(start: start, length: n, color: cell.color, flags: cell.flags, link: cell.link))
                }
            }
            lines.append(text)
            runs.append(lineRuns)
        }
        for i in lines.indices {
            lines[i] = String(lines[i].reversed().drop(while: \.isWhitespace).reversed())
            let end = lines[i].utf16.count
            runs[i] = runs[i].compactMap { r in
                guard r.start < end else { return nil }
                var r = r
                r.length = min(r.length, end - r.start)
                return r
            }
        }
        var out = RemoteScreen(lines: lines, runs: runs)
        out.rows = starts
        out.fills = fills
        return out
    }

    /// Поле ввода агента и строка состояния под ним: на телефоне вместо них своя строка ввода. Сколько строк сверху
    /// оставить. У Claude Code и Ori Code это черта, строка с "❯", черта и строка состояния; у Codex строка с "›" и подсказки
    /// под ней. Диалог разрешения стоит на месте поля ввода, поэтому его экран не обрезается. Пустые строки внизу
    /// не считаются: когда интерфейс агента становится ниже (например, во время /compact), терминал оставляет под
    /// ним пустые строки, и поле ввода оказывается выше последних 16.
    /// Верхняя черта поля над строкой "❯" [prompt]. У сессии с именем Claude Code пишет его в черту справа
    /// ("──── recipes-fixes ─"), а хвост черты, перенесенный терминалом, бывает отдельной строкой из одного-двух "─".
    static func composerTop(_ lines: [String], prompt i: Int) -> Int? {
        func top(_ s: String) -> Bool {
            let t = s.trimmingCharacters(in: .whitespaces)
            guard t.prefix(8).count == 8, t.prefix(8).allSatisfy({ "─━═".contains($0) }) else { return false }
            let label = t.filter { !"─━═".contains($0) }.trimmingCharacters(in: .whitespaces)
            return label.count <= 60 && !label.contains("❯")
        }
        guard i > 0 else { return nil }
        if top(lines[i - 1]) { return i - 1 }
        let tail = lines[i - 1].trimmingCharacters(in: .whitespaces)
        if i > 1, !tail.isEmpty, tail.count < 8, tail.allSatisfy({ "─━═".contains($0) }), top(lines[i - 2]) { return i - 2 }
        return nil
    }

    /// Строка "❯" поля, которое начинается чертой [composer]: сразу под чертой или под хвостом ее переноса. Поля нет
    /// (composerStart вернул lines.count: вкладка запускается, диалог на месте поля): nil.
    static func promptLine(_ lines: [String], composer start: Int) -> Int? {
        guard start + 1 < lines.count else { return nil }
        return (start + 1..<min(start + 3, lines.count)).first { lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("❯") }
    }

    static func composerStart(_ lines: [String], agent: String) -> Int {
        func rule(_ s: String) -> Bool {
            let t = s.trimmingCharacters(in: .whitespaces)
            return t.count >= 8 && t.allSatisfy { "─━═".contains($0) }
        }
        let end = (lines.lastIndex { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? -1) + 1
        switch agent {
        case "claude", "ori":
            // У Ori Code поле устроено так же: черта, "❯", черта и строка состояния в одну-три строки.
            // Набранный текст делает поле высоким (заметка после Chat in main session в два десятка строк),
            // поэтому ищем глубже, но только поле целиком: черта, "❯", черта снизу и под ней не больше строк,
            // чем у строки состояния.
            guard let i = (max(0, end - 80)..<end).reversed().first(where: { i in
                guard lines[i].trimmingCharacters(in: .whitespaces).hasPrefix("❯"), composerTop(lines, prompt: i) != nil else { return false }
                guard let bottom = ((i + 1)..<end).first(where: { rule(lines[$0]) }) else { return false }
                return end - bottom <= 12
            }), var top = composerTop(lines, prompt: i) else { return lines.count }
            // черты, которые Claude Code оставил прямо над полем при перерисовке, тоже часть поля
            while top > 0, rule(lines[top - 1]) { top -= 1 }
            return top
        case "codex":
            if CodexInteraction.read(lines)?.expanded == true { return lines.count }
            guard let i = (max(0, end - 8)..<end).reversed().first(where: {
                lines[$0].trimmingCharacters(in: .whitespaces).hasPrefix("›")
            }) else { return lines.count }
            return i
        default:
            return lines.count
        }
    }

    /// Диалог Claude Code на месте поля ввода (разрешение, вопрос, план): его верхняя черта. Ищем снизу вверх до
    /// первой строки ответа агента ("⏺"): самая верхняя черта ниже нее и есть начало диалога, черты внутри диалога
    /// ниже ее. nil: черты нет.
    static func dialogStart(_ lines: [String]) -> Int? {
        let end = (lines.lastIndex { !$0.trimmingCharacters(in: .whitespaces).isEmpty } ?? -1) + 1
        var top: Int?
        for i in stride(from: end - 1, through: max(0, end - 80), by: -1) {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("⏺") || t.hasPrefix("●") { break }
            if t.count >= 8, t.allSatisfy({ "─━═".contains($0) }) { top = i }
        }
        return top
    }

    /// Карточка заметки плагина you-should-know над полем ввода Claude Code: строка "[-]" (или "[+]"), строка
    /// "✦ Heads up · заголовок" (или You should know), продолжение заголовка, после пустой строки пояснение (когда
    /// нажали Learn more) и строка кнопок "1: … 2: … 0: …". Ищем в последних 60 строках. Без строки кнопок карточкой
    /// считаем только заголовок до пустой строки, а кнопок нет. С 2.1.345 значка "✦" перед тегом нет: такую строку
    /// считаем карточкой, только если под ней есть кнопки, а ниже нет строк ответа агента, иначе это просто текст.
    static func noteCard(_ lines: [String]) -> (range: Range<Int>, card: RemoteCard)? {
        let from = max(0, lines.count - 60)
        for i in stride(from: lines.count - 1, through: from, by: -1) {
            let t = lines[i].trimmingCharacters(in: .whitespaces)
            let marked = t.hasPrefix("✦ ")
            let body = marked ? t.dropFirst(2) : t[...]
            guard let tag = ["Heads up", "You should know"].first(where: { body.hasPrefix($0 + " · ") }) else { continue }
            var headline = [String(body.dropFirst(tag.count + 3))]
            var detail: [String] = []
            var inDetail = false
            var end = i + 1
            var options: [RemoteCard.Option] = []
            var j = i + 1
            while j < lines.count, j - i <= 60 {
                let l = lines[j].trimmingCharacters(in: .whitespaces)
                let found = cardOptions(l)
                if !found.isEmpty {
                    options = found
                    end = j + 1
                    break
                }
                if l.isEmpty {
                    if !inDetail { end = j }
                    inDetail = true
                } else if inDetail {
                    detail.append(l)
                } else {
                    headline.append(l)
                    end = j + 1
                }
                j += 1
            }
            if !marked, options.isEmpty || lines[(i + 1)...].contains(where: agentLine) { continue }
            if options.isEmpty { detail = [] }
            var start = i
            if start > 0, ["[-]", "[+]"].contains(lines[start - 1].trimmingCharacters(in: .whitespaces)) { start -= 1 }
            let card = RemoteCard(tag: tag, headline: headline.joined(separator: " "), detail: detail.isEmpty ? nil : detail.joined(separator: "\n"), options: options)
            return (start..<end, card)
        }
        return nil
    }

    /// Диалог Claude Code на месте поля ввода: верхняя черта (dialogStart), вопрос и пункты "❯ 1. Yes", "2. No" до
    /// подсказки внизу ("Esc to cancel"). Вопрос: последняя строка над пунктами, заголовок: первая строка под чертой
    /// ("Bash command"). Пунктов меньше двух или они не идут с 1 по порядку: не диалог.
    static func dialogChoice(_ lines: [String]) -> RemoteChoice? {
        guard let top = dialogStart(lines) else { return nil }
        let option = try? NSRegularExpression(pattern: #"^\s*(?:❯\s*)?(\d)\.\s+(\S.*?)\s*$"#)
        var options: [RemoteCard.Option] = []
        var first: Int?
        var last: Int?
        for i in (top + 1)..<lines.count {
            let line = lines[i]
            let ns = line as NSString
            if let m = option?.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) {
                let key = ns.substring(with: m.range(at: 1))
                // пункты идут подряд с 1, повтор номера значит новый список (например, в тексте над пунктами)
                if key == "1" { options = []; first = i }
                guard key == String(options.count + 1) else { continue }
                options.append(.init(key: key, label: ns.substring(with: m.range(at: 2))))
                last = i
            }
        }
        guard options.count >= 2, let first, last != nil else { return arrowChoice(lines, top: top) }
        let above = lines[(top + 1)..<first].map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty && !$0.allSatisfy { "─━═│╭╮╰╯".contains($0) } }
        guard let question = above.last else { return nil }
        let title = above.count > 1 ? above.first : nil
        return RemoteChoice(kind: "dialog", title: title, question: question, options: options, detail: above.joined(separator: "\n"))
    }

    /// Диалог, где у пунктов нет номеров, а выбранный отмечен "❯". Так Claude Code спрашивает о доверии папке:
    /// "❯ No, exit", "Yes, I trust this folder", ниже "Enter to confirm · Esc to cancel". Пункты: строки подряд над
    /// этой подсказкой, текст у всех с одной колонки, стрелка ровно у одной. Вопрос: последняя строка с "?" на конце,
    /// иначе заголовок с двоеточием и строка под ним ("Accessing workspace: /Users/me").
    private static func arrowChoice(_ lines: [String], top: Int) -> RemoteChoice? {
        func blank(_ s: String) -> Bool { s.allSatisfy(\.isWhitespace) }
        guard let footer = lines.indices.last(where: {
            $0 > top && lines[$0].range(of: "enter to confirm", options: .caseInsensitive) != nil
        }) else { return nil }
        var end = footer
        while end > top + 1, blank(lines[end - 1]) { end -= 1 }
        var start = end
        while start > top + 1, !blank(lines[start - 1]) { start -= 1 }
        guard (2...9).contains(end - start) else { return nil }
        var column: Int?
        var selected: Int?
        var options: [RemoteCard.Option] = []
        for (n, line) in lines[start..<end].enumerated() {
            let chars = Array(line)
            let indent = chars.prefix { $0.isWhitespace }.count
            var col = indent
            if chars[indent] == "❯" {
                guard selected == nil else { return nil }
                selected = n
                col = indent + 1 + chars[(indent + 1)...].prefix { $0.isWhitespace }.count
            }
            guard column == nil || column == col else { return nil }
            column = col
            let label = String(chars[col...]).trimmingCharacters(in: .whitespaces)
            guard !label.isEmpty else { return nil }
            options.append(.init(key: String(n + 1), label: String(label.prefix(180))))
        }
        guard let selected else { return nil }
        let above = lines[(top + 1)..<start].map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.allSatisfy { "─━═│╭╮╰╯".contains($0) } }
        guard let last = above.last else { return nil }
        var title: String?
        let question: String
        if let asked = above.last(where: { $0.hasSuffix("?") }) {
            question = asked
            title = above.first == asked ? nil : above.first
        } else if above.count > 1, above[0].hasSuffix(":") {
            question = above[0] + " " + above[1]
        } else {
            question = last
            title = above.count > 1 ? above.first : nil
        }
        var choice = RemoteChoice(kind: "dialog", title: title, question: String(question.prefix(320)), options: options,
                                  detail: above.joined(separator: "\n"))
        choice.selected = selected
        return choice
    }

    /// На месте поля ввода диалог: разрешение, вопрос или план. Запрос туда печатать нельзя: цифра из текста выбрала
    /// бы вариант, а Enter нажал бы выбранный заранее, у Claude Code это "Yes". [waiting]: статус вкладки.
    static func dialogOpen(_ lines: [String], agent: String, waiting: Bool) -> Bool {
        if transcript(lines) { return false }
        switch agent {
        case "claude":
            // поле на экране: диалога нет, а статус опаздывает на опрос
            return composerStart(lines, agent: agent) == lines.count && (waiting || dialogChoice(lines) != nil)
        case "codex":
            // waiting бывает и у свернутого вопроса, а поле ввода при нем свободно
            return CodexInteraction.read(lines)?.expanded == true
        default:
            return waiting
        }
    }

    /// Вопрос, на который ответила бы клавиша. choice: что из него показано телефону кнопками, sheet: он в листе
    /// разрешений. Меню без пунктов, которые мы узнаем (/model, /config), вопросом не считаем: метки у него нет, а
    /// ходить по нему с телефона можно только клавишами.
    static func question(_ lines: [String], agent: String, choice: RemoteChoice?, sheet: Bool) -> RemoteKeyQuestion? {
        if agent == "codex", CodexInteraction.read(lines)?.expanded == false { return nil }  // свернут в очередь, клавиши идут в поле
        if let choice { return RemoteKeyQuestion(choice) }
        guard agent == "claude", !transcript(lines), composerStart(lines, agent: agent) == lines.count,
              sheet || dialogChoice(lines) != nil else { return nil }
        return RemoteKeyQuestion(mark: nil)
    }

    /// Оценка сессии Claude Code: строка вопроса ("● How is Claude doing this session? (optional)") и под ней
    /// варианты "1: Bad    2: Fine    3: Good    0: Dismiss". Ищем в последних 12 строках.
    static func surveyChoice(_ lines: [String]) -> RemoteChoice? {
        let from = max(0, lines.count - 12)
        for i in stride(from: lines.count - 1, to: from, by: -1) {
            let found = cardOptions(lines[i].trimmingCharacters(in: .whitespaces))
            guard found.count >= 2 else { continue }
            guard let q = (from..<i).reversed().map({ lines[$0].trimmingCharacters(in: .whitespaces) }).first(where: { !$0.isEmpty }),
                  q.hasSuffix("?") || q.hasSuffix("(optional)") else { return nil }
            // маркер строки (●, ⏺) не часть вопроса
            let question = q.drop(while: { "●⏺•*✻ ".contains($0) })
            return RemoteChoice(kind: "survey", title: nil, question: String(question), options: found)
        }
        return nil
    }

    /// Что было не так с закрытой заметкой: после Dismiss плагин иногда спрашивает об этом одной строкой на месте
    /// карточки, "Dismissed.   1: That was helpful   2: Not relevant   …   0: Dismiss". В узком окне варианты
    /// продолжаются на следующих строках. Телефону это та же оценка (survey): вопрос это текст перед вариантами.
    static func noteFeedback(_ lines: [String]) -> RemoteChoice? {
        guard let re = try? NSRegularExpression(pattern: #"^(\D.*?)\s{2,}(\d: \S.*)$"#) else { return nil }
        for i in stride(from: lines.count - 1, through: max(0, lines.count - 12), by: -1) {
            let line = lines[i].trimmingCharacters(in: .whitespaces)
            let ns = line as NSString
            guard !agentLine(line), let m = re.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else { continue }
            var options = cardOptions(ns.substring(with: m.range(at: 2)))
            for next in lines[(i + 1)...] {
                let more = cardOptions(next.trimmingCharacters(in: .whitespaces))
                if more.isEmpty { break }
                options += more
            }
            guard options.count >= 2, options.contains(where: { $0.key == "0" }), !lines[(i + 1)...].contains(where: agentLine) else { continue }
            return RemoteChoice(kind: "survey", title: nil, question: ns.substring(with: m.range(at: 1)), options: options)
        }
        return nil
    }

    /// Строка ответа агента или индикатора работы, а не карточки над полем ввода. Запрос в очереди ("❯ …") сюда не
    /// входит: он может стоять под карточкой.
    private static func agentLine(_ line: String) -> Bool {
        line.trimmingCharacters(in: .whitespaces).first.map { "⏺●✻✽✢✳✶".contains($0) } ?? false
    }

    /// Строка кнопок карточки: "1: Learn more   2: Knew this already   0: Dismiss". Пусто, если это не она.
    static func cardOptions(_ line: String) -> [RemoteCard.Option] {
        guard line.range(of: #"^\d: \S"#, options: .regularExpression) != nil,
              let re = try? NSRegularExpression(pattern: #"(\d):\s+(.+?)(?=\s{2,}\d:\s|$)"#) else { return [] }
        let ns = line as NSString
        return re.matches(in: line, range: NSRange(location: 0, length: ns.length)).map {
            RemoteCard.Option(key: ns.substring(with: $0.range(at: 1)), label: ns.substring(with: $0.range(at: 2)).trimmingCharacters(in: .whitespaces))
        }
    }

    /// Подсказка в поле ввода Claude Code: текст после "❯" до черты снизу, если он весь тусклый или серый.
    /// Набранный текст идет цветом по умолчанию, поэтому не считается. Первый знак не проверяется: на нем курсор
    /// агента (инверсия). Заготовка пустого поля "Try "…"" подсказкой не считается.
    static func suggestion(_ screen: RemoteScreen, composer start: Int, agent: String) -> String? {
        guard agent == "claude", let p = promptLine(screen.lines, composer: start) else { return nil }
        let first = screen.lines[p]
        guard let mark = first.firstIndex(of: "❯") else { return nil }
        var parts: [String] = []
        var chars = 0
        for i in (p)..<screen.lines.count {
            let line = screen.lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if i > p, t.count >= 8, t.allSatisfy({ "─━═".contains($0) }) { break }
            let from = i == p ? mark.utf16Offset(in: line) + 1 : 0
            let u = Array(line.utf16)
            for (k, unit) in u.enumerated() where k >= from {
                guard let scalar = Unicode.Scalar(unit), !CharacterSet.whitespaces.contains(scalar) else { continue }
                chars += 1
                if chars == 1 { continue }
                let styled = screen.runs[i].contains { r in
                    r.start <= k && k < r.start + r.length && (r.flags & 2 != 0 || gray(r.color))
                }
                if !styled { return nil }
            }
            let body = String(decoding: u[min(from, u.count)...], as: UTF16.self).trimmingCharacters(in: .whitespaces)
            if !body.isEmpty { parts.append(body) }
        }
        let text = parts.joined(separator: " ")
        // служебные подсказки пустого поля: заготовка "Try …" и "Press up to edit queued messages" при очереди
        guard chars >= 2, !text.hasPrefix("Try \""), !text.hasPrefix("Press up to edit queued"), text.utf8.count <= maxText else { return nil }
        return text
    }

    /// Текст, набранный в поле ввода Claude Code: на Mac руками или заметкой после Chat in main session. Строки
    /// поля как есть, без "❯" и отступа продолжения. nil: поле пустое или в нем подсказка, заготовка "Try" или
    /// подсказка очереди (они тусклые или серые).
    static func draft(_ screen: RemoteScreen, composer start: Int, agent: String) -> String? {
        guard agent == "claude", let p = promptLine(screen.lines, composer: start) else { return nil }
        let first = screen.lines[p]
        guard let mark = first.firstIndex(of: "❯") else { return nil }
        var parts: [String] = []
        var plain = false
        var chars = 0
        for i in (p)..<screen.lines.count {
            let line = screen.lines[i]
            let t = line.trimmingCharacters(in: .whitespaces)
            if i > p, t.count >= 8, t.allSatisfy({ "─━═".contains($0) }) { break }
            let from = i == p ? mark.utf16Offset(in: line) + 1 : 0
            let u = Array(line.utf16)
            for (k, unit) in u.enumerated() where k >= from && !plain {
                guard let scalar = Unicode.Scalar(unit), !CharacterSet.whitespaces.contains(scalar) else { continue }
                // первый знак не проверяется: на нем может стоять курсор агента (инверсия без цвета)
                chars += 1
                if chars == 1 { continue }
                let styled = screen.runs[i].contains { r in
                    r.start <= k && k < r.start + r.length && (r.flags & 2 != 0 || gray(r.color))
                }
                if !styled { plain = true }
            }
            var body = String(decoding: u[min(from, u.count)...], as: UTF16.self)
            body = String(body.reversed().drop(while: \.isWhitespace).reversed())
            // продолжение поля Claude Code сдвинуто на два знака под "❯ "
            if i > p, body.hasPrefix("  ") { body.removeFirst(2) } else if i == p, body.hasPrefix(" ") { body.removeFirst() }
            parts.append(body)
        }
        while parts.last?.isEmpty == true { parts.removeLast() }
        let text = unwrap(parts, cols: screen.cols)
        guard plain, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return String(text.prefix(maxText))
    }

    /// Строки поля ввода одним текстом. Длинную строку Claude Code переносит по ширине терминала, и от набранного
    /// переноса это отличает только ширина: следующее слово в строку уже не влезло бы. Слово длиннее строки он режет.
    static func unwrap(_ parts: [String], cols: Int?) -> String {
        // слева в поле два знака под "❯ ", справа до трех свободных
        guard let cols, cols > 20, var last = parts.first else { return parts.joined(separator: "\n") }
        let width = cols - 5
        var text = last
        for part in parts.dropFirst() {
            defer { last = part }
            let item = part.range(of: #"^([-*+•>#]|\d{1,3}[.)])\s"#, options: .regularExpression) != nil
            let head = part.prefix { !$0.isWhitespace }.count, tail = last.reversed().prefix { !$0.isWhitespace }.count
            if last.isEmpty || part.isEmpty || part.hasPrefix("  ") || item {
                text += "\n" + part
            } else if head > 0, last.count >= width, tail + head >= width {
                text += part
            } else if last.count + 1 + head >= width {
                text += (part.hasPrefix(" ") ? "" : " ") + part
            } else {
                text += "\n" + part
            }
        }
        return text
    }

    /// Серый цвет: 8 и оттенки 240–250 палитры или #rrggbb с почти равными каналами в середине яркости.
    /// Заметка уже стоит в этом тексте: ее вставила кнопка на карточке Claude Code или такая же кнопка раньше. Поле
    /// переносит строки по-своему, поэтому пробелы не сравниваются.
    static func holds(_ draft: String?, note headline: String) -> Bool {
        func tight(_ s: String) -> String { s.filter { !$0.isWhitespace } }
        guard let draft else { return false }
        let wanted = tight(headline)
        return !wanted.isEmpty && tight(draft).contains(wanted)
    }

    static func gray(_ color: String?) -> Bool {
        guard let c = color else { return false }
        if c.hasPrefix("a"), let n = Int(c.dropFirst()) { return n == 8 || (240...250).contains(n) }
        guard c.hasPrefix("#"), c.count == 7, let v = Int(c.dropFirst(), radix: 16) else { return false }
        let r = v >> 16 & 0xff, g = v >> 8 & 0xff, b = v & 0xff
        return max(r, g, b) - min(r, g, b) < 24 && (0x50...0xb8).contains(r)
    }
}

@MainActor
extension Workspace: RemoteTabSource {
    /// Скрытая с телефона вкладка для телефона не существует.
    func visibleTab(_ id: String) -> TerminalTab? {
        guard !RemoteBridge.shared.hiddenTabs.contains(id) else { return nil }
        return tabs.first { $0.id.uuidString == id }
    }

    func remoteTabs() -> [RemoteTab] {
        let proxy = Backend.main?.state.proxy, l = L(Backend.main?.state.lang ?? "en")
        let hidden = RemoteBridge.shared.hiddenTabs
        let visible = tabs.filter { !hidden.contains($0.id.uuidString) }
        return visible.map { t in
            let s = t.spec
            // как ряд подзадач под вкладкой на Mac: агенты и команды сессии и вкладки параллельных задач
            let children = visible.filter { $0.spec.parent == t.id && $0.running && ["busy", "waiting"].contains($0.status ?? "") }.count
            let working = t.allAgents.filter { !$0.finished }.count + t.shells.filter { $0.status == nil }.count + children
            // те же подзадачи и в том же порядке, что кольцо вкладки на Mac (live в TabChip)
            let ring = visible.filter { $0.spec.parent == t.id }.map { RemoteTab.RingItem(id: $0.id.uuidString, state: $0.running && $0.status != "idle" ? "running" : "done") }
                + t.allAgents.map { RemoteTab.RingItem(id: "agent-" + $0.id, state: !$0.finished ? "running" : $0.failed ? "failed" : "done") }
                + t.shells.map { RemoteTab.RingItem(id: "shell-" + $0.id, state: $0.status == nil ? "running" : $0.failed ? "failed" : "done") }
            let readOnly = s.terminal || s.utility != nil
            let status: String
            let cut = readOnly ? nil : t.cutOff
            // ход оборвался: пока сессия ждет сброса лимита, реестр может звать ее занятой
            if !t.running { status = "exited" } else if readOnly || cut != nil { status = "idle" } else {
                switch t.status {
                case "waiting": status = "waiting"
                case "busy": status = "busy"
                case "idle", "shell": status = "idle"
                default: status = "unknown"
                }
            }
            let subs = proxy?.subscriptions ?? []
            let sub = s.proxied ? (s.subscription ?? (subs.count > 1 ? proxy?.current : nil)) : nil
            let exit = s.proxied ? (sub.flatMap { n in subs.first { $0.name == n }?.exit } ?? (s.subscription == nil ? proxy?.exit : nil)) : nil
            return RemoteTab(id: t.id.uuidString, title: t.title, project: s.projectName,
                             agent: s.terminal ? "terminal" : RouteTarget(s.agent).rawValue, status: status,
                             direct: !s.proxied, subscription: sub, exit: exit, strict: s.strictSandbox, readOnly: readOnly,
                             icon: RemoteIcons.id(forProject: s.projectPath),
                             parent: s.parent.map { $0.uuidString }, cascade: s.proxied && s.subscription == nil,
                             awake: s.awake, canStrict: s.proxied && s.agent == .claude && !s.terminal && s.utility == nil,
                             canRename: t.canRename, working: working, ring: RemoteTab.fit(ring, 40),
                             failed: cut.map { .init(at: $0.at.timeIntervalSince1970, kind: $0.kind.rawValue, text: $0.reason(l),
                                                     resets: $0.back ? nil : $0.resets?.timeIntervalSince1970) },
                             waits: readOnly ? nil : t.pendingWaits.map { .init(text: $0.words(l), next: $0.wakeups.first?.next.timeIntervalSince1970) },
                             starting: t.remoteStarting())
        }
    }

    func remoteIcon(_ id: String) -> Data? { RemoteIcons.png(id: id) }

    func remoteNotes() -> [RemoteNote] {
        let store = HeadsUpStore.shared
        store.start()
        let hidden = RemoteBridge.shared.hiddenTabs
        var bySession: [String: String] = [:]
        for t in tabs where !hidden.contains(t.id.uuidString) {
            if let sid = t.sessionId { bySession[sid] = t.id.uuidString }
        }
        let secret = RemoteBridge.shared.hiddenSessions
        return RemoteNote.fit(store.entries.filter { $0.session.map(secret.contains) != true }.map { e in
            RemoteNote.from(e, tab: e.session.flatMap { bySession[$0] }, read: store.wasRead(e))
        })
    }

    func remoteNotesRead(_ ids: Set<String>) {
        // о заметках скрытых вкладок телефон не знает, отметить их он тоже не может
        HeadsUpStore.shared.markRead(ids.intersection(remoteNotes().map(\.id)))
    }

    /// Последний ответ агента вкладки для push: у Claude Code и Codex из переписки. У Ori, пока он ждет ответа,
    /// это его вопрос, а после хода последний ответ с его сервера (Workspace.trackOri).
    func remoteLastReply(_ id: String) -> String? {
        guard let t = visibleTab(id), let sid = t.sessionId, t.spec.utility == nil, !t.spec.terminal else { return nil }
        if t.spec.agent == .ori {
            if let question = t.oriPendingQuestion {
                return question.text + (question.options.isEmpty ? "" : " (" + question.options.joined(separator: " / ") + ")")
            }
            return t.status == "waiting" ? nil : t.oriLastReply
        }
        let agent = RouteTarget(t.spec.agent).rawValue
        guard agent == "claude" || agent == "codex" else { return nil }
        // открытый вопрос Codex берем с экрана: после него агент мог написать что-то еще, а разрешения в переписке нет
        if agent == "codex", t.status == "waiting", let asked = CodexInteraction.read(t.liveLines), asked.expanded {
            return asked.choice.question
        }
        return SessionContext.lastReply(agent: agent, sessionId: sid)
    }

    func previewSession(_ id: String) -> (project: URL, session: String)? {
        guard let t = visibleTab(id), t.spec.codexSession, let sid = t.sessionId else { return nil }
        return (URL(fileURLWithPath: t.spec.projectPath, isDirectory: true), sid)
    }

    func remoteScreen(_ id: String, from: Int?, to: Int?) -> RemoteScreen? {
        guard let t = visibleTab(id) else { return nil }
        guard let viewport = t.view.terminalContentSnapshot(region: .viewport) else { return RemoteScreen(lines: []) }
        let top = viewport.liveTopRow
        // история над экраном есть только в обычном буфере; не дальше 3000 строк выше экрана
        let normal = viewport.bufferKind == .normal
        let oldest = max(normal ? (t.view.terminalContentSnapshot(region: .rows(0..<0))?.capturedRange.lowerBound ?? top) : top,
                         top - RemoteInput.scrollbackLimit)
        let start = from.map { min(top, max(oldest, $0)) } ?? top
        let files = t.spec.codexSession ? CodexFiles(project: URL(fileURLWithPath: t.spec.projectPath, isDirectory: true)) : nil
        if let to {
            // кусок истории: телефон берет его один раз и держит у себя, экран дальше просит отдельно
            let end = min(max(start, to), top)
            let rows = end > start ? (t.view.terminalContentSnapshot(region: .rows(start..<end))?.rows ?? []) : []
            var chunk = RemoteInput.screen(rows, links: t.view.core.links(start..<end))
            chunk.rows = chunk.rows.map { start + $0 }
            files?.annotate(&chunk)
            chunk.oldest = oldest
            chunk.cols = viewport.dimensions.cols
            return chunk
        }
        let rows = t.view.terminalContentSnapshot(region: .rows(start..<(top + viewport.dimensions.rows)))?.rows ?? viewport.rows
        var screen = RemoteInput.screen(rows, links: t.view.core.links(start..<(top + viewport.dimensions.rows)))
        screen.rows = screen.rows.map { start + $0 }
        screen.oldest = oldest
        screen.cols = viewport.dimensions.cols
        let agent = t.spec.terminal ? "terminal" : RouteTarget(t.spec.agent).rawValue
        var composer = RemoteInput.composerStart(screen.lines, agent: agent)
        // модель Codex видна в строке под полем ввода, ее ниже срежем вместе с полем
        let model = t.spec.utility == nil ? remoteModel(t, agent: agent, lines: screen.lines) : nil
        if agent == "codex" { screen.choice = CodexInteraction.read(screen.lines)?.choice }
        screen.suggestion = RemoteInput.suggestion(screen, composer: composer, agent: agent)
        if screen.suggestion == nil { screen.draft = RemoteInput.draft(screen, composer: composer, agent: agent) }
        // запросы всей прокрутки, как у закрепленной полосы на Mac: прокрутка читается один раз и потом из кеша
        if agent == "claude" || agent == "codex" {
            if case .scan(let scan) = t.prompts.index.update(TerminalRef(view: t.view), agent: t.spec.agent) {
                // у Codex метки сверяются с перепиской сессии, это делает полоса на Mac, когда вкладку видно
                let marks = agent == "codex" ? (t.prompts.scan?.marks ?? scan.marks) : scan.marks
                screen.prompts = marks.suffix(RemoteInput.promptLimit).filter { $0.row < composerRow(screen, composer) }
                    .map { PromptMark(row: $0.row, text: String($0.text.prefix(RemoteInput.promptText))) }
            }
        }
        // вопрос с вариантами, на который телефон ответит кнопкой: диалог на месте поля ввода (когда его нет в листе
        // разрешений) или оценка сессии над полем ввода
        let viaSheet = RemoteBridge.shared.approvals.remoteApprovals().contains(where: { $0.tab == id })
        // вопрос Ori Code (ask_user) приходит с его сервера, а не с экрана: на экране он в TUI Ori
        if agent == "ori", let question = t.oriPendingQuestion, question.options.count >= 2 {
            screen.choice = RemoteChoice(kind: "dialog", title: question.header ?? "Ori Code", question: question.text,
                                         options: question.options.prefix(9).enumerated().map {
                                             RemoteCard.Option(key: String($0.offset + 1), label: $0.element)
                                         })
        }
        if agent == "claude" {
            // нумерованный список из переписки не вопрос
            let dialog = composer == screen.lines.count && !viaSheet && !RemoteInput.transcript(screen.lines) ? RemoteInput.dialogChoice(screen.lines) : nil
            let verdict = RemoteBridge.shared.dialogs.check(id, dialog)
            if verdict == .started { RemoteBridge.shared.expectApproval(id) }
            if composer == screen.lines.count { screen.choice = verdict == .show ? dialog : nil }
            else if composer < screen.lines.count {
                let above = Array(screen.lines.prefix(composer))
                screen.choice = RemoteInput.surveyChoice(above) ?? RemoteInput.noteFeedback(above)
            }
        }
        // запрос разрешения, вопрос или план телефон показывает своим листом: тот же диалог в тексте экрана лишний
        if agent == "claude", composer == screen.lines.count,
           RemoteBridge.shared.approvals.remoteApprovals().contains(where: { $0.tab == id }),
           let dialog = RemoteInput.dialogStart(screen.lines) {
            composer = dialog
        }
        screen = screen.prefix(composer)
        files?.annotate(&screen)
        // карточку заметки телефон показывает своей: из текста ее убираем, а что на ней, сообщаем отдельно
        if agent == "claude", let found = RemoteInput.noteCard(screen.lines) {
            screen = screen.removing(found.range)
            screen.card = found.card
            // заголовок заметки с "?" на конце похож на вопрос оценки: кнопки те же, второй карточки не нужно
            if let choice = screen.choice, choice.options == found.card.options { screen.choice = nil }
        }
        while screen.lines.last?.trimmingCharacters(in: .whitespaces).isEmpty == true { screen = screen.prefix(screen.lines.count - 1) }
        if let sid = t.sessionId, t.spec.utility == nil, agent == "claude" || agent == "codex" {
            let meter = RemoteMeter.memoized(id + "/" + sid) {
                agent == "codex"
                    ? RemoteMeter(context: SessionContext.codex(sid), limits: RemoteMeter.codexLimits(sid))
                    : RemoteMeter(context: SessionContext.claude(sid), limits: RemoteMeter.claudeLimits())
            }
            if !meter.isEmpty { screen.meter = meter }
        }
        screen.model = model
        let children = subtasks(of: t).filter { !RemoteBridge.shared.hiddenTabs.contains($0.id.uuidString) }.map { c in
            (id: c.id.uuidString, title: c.title, project: c.spec.projectName, running: c.running,
             status: !c.running ? "exited" : (c.status.flatMap { ["waiting", "busy", "idle"].contains($0) ? $0 : nil } ?? "unknown"))
        }
        let subs = RemoteSubtasks.of(children: children, agents: t.agents, flows: t.flows, shells: t.shells)
        if !subs.isEmpty { screen.subtasks = subs }
        return screen
    }

    private func remoteModel(_ t: TerminalTab, agent: String, lines: [String]) -> RemoteModel? {
        switch agent {
        case "claude": return RemoteModels.memoized(t.id.uuidString + "/" + (t.sessionId ?? "")) { RemoteModels.claude(t.sessionId) }
        case "codex":
            let models = RemoteModels.codexCatalog()
            if let shown = RemoteModels.codexFooter(lines, models) { return shown.model }
            return RemoteModels.memoized(t.id.uuidString + "/" + (t.sessionId ?? "")) { RemoteModels.codex(t.sessionId, screen: [], models: models)?.model }
        default: return nil
        }
    }

    private func viewportLines(_ t: TerminalTab) -> [String] {
        t.view.terminalContentSnapshot(region: .viewport).map { RemoteInput.screenLines($0.rows) } ?? []
    }

    func remoteModels(_ id: String) -> Result<RemoteModelList, RemoteRefusal> {
        switch agentTab(id) {
        case .failure(let r): return .failure(r)
        case .success(let t):
            let agent = RouteTarget(t.spec.agent).rawValue
            guard agent == "claude" || agent == "codex" else { return .failure(.badAgent) }
            let now = remoteModel(t, agent: agent, lines: viewportLines(t)), codex = agent == "codex" ? RemoteModels.codexCatalog() : []
            return .success(RemoteModelList(items: RemoteModels.items(agent: agent, now: now, codex: codex),
                                            efforts: RemoteModels.efforts(agent: agent, now: now, codex: codex)))
        }
    }

    func remoteModelSet(_ id: String, model: String) -> RemoteRefusal? {
        switch agentTab(id) {
        case .failure(let r): return r
        case .success(let t):
            let agent = RouteTarget(t.spec.agent).rawValue
            guard agent == "claude" || agent == "codex" else { return .badAgent }
            let codex = agent == "codex" ? RemoteModels.codexCatalog() : []
            let now = agent == "codex" ? RemoteModels.codex(t.sessionId, screen: viewportLines(t), models: codex) : nil
            guard let command = RemoteModels.command(agent: agent, id: model, now: now, codex: codex) else { return .noModel }
            return modelCommand(command, t)
        }
    }

    func remoteEffortSet(_ id: String, effort: String) -> RemoteRefusal? {
        switch agentTab(id) {
        case .failure(let r): return r
        case .success(let t):
            let agent = RouteTarget(t.spec.agent).rawValue
            guard agent == "claude" || agent == "codex" else { return .badAgent }
            let codex = agent == "codex" ? RemoteModels.codexCatalog() : []
            let command = RemoteModels.effortCommand(
                agent: agent, effort: effort,
                now: agent == "codex" ? RemoteModels.codex(t.sessionId, screen: viewportLines(t), models: codex) : nil,
                claude: agent == "claude" ? remoteModel(t, agent: agent, lines: []) : nil, codex: codex)
            guard let command else { return .noEffort }
            return modelCommand(command, t)
        }
    }

    /// Ввести /model или /effort в поле агента.
    private func modelCommand(_ command: String, _ t: TerminalTab) -> RemoteRefusal? {
        let id = t.id.uuidString
        // после чужого текста в поле команда стала бы частью запроса
        if remoteScreen(id, from: nil, to: nil)?.draft != nil { return .draft }
        if let r = remoteSend(id, text: command, now: false) { return r }
        RemoteModels.changed(id + "/" + (t.sessionId ?? ""))
        return nil
    }

    func remoteSet(_ id: String, awake: Bool?, strict: Bool?) -> RemoteRefusal? {
        switch agentTab(id) {
        case .failure(let r): return r
        case .success(let t):
            if let strict, strict != t.spec.strict {
                // как переключатель в меню вкладки на Mac: только у Claude Code через proxy
                guard t.spec.proxied, t.spec.agent == .claude, !t.spec.terminal else { return .route }
                t.switchStrict(to: strict)
            }
            if let awake, awake != t.spec.awake { t.setAwake(awake) }
            return nil
        }
    }

    func remoteSubtask(_ id: String, kind: String, item: String) -> Result<[String: Any], RemoteRefusal> {
        guard let t = visibleTab(id) else { return .failure(.noTab) }
        switch kind {
        case "agent":
            guard let agent = t.allAgents.first(where: { $0.id == item }) else { return .failure(.gone) }
            return .success(RemoteSubtasks.agentDetail(agent, transcript: SubAgents.transcript(agent.file)))
        case "shell":
            guard let shell = t.shells.first(where: { $0.id == item }) else { return .failure(.gone) }
            return .success(RemoteSubtasks.shellDetail(shell, output: shell.output.flatMap { RemoteSubtasks.tail($0) }))
        default:
            return .failure(.gone)
        }
    }

    func remoteSubtaskStop(_ id: String, kind: String, item: String) async -> Result<Bool, RemoteRefusal> {
        let t: TerminalTab
        switch agentTab(id) {
        case .failure(let r): return .failure(r)
        case .success(let tab): t = tab
        }
        switch kind {
        case "shell":
            guard let shell = t.shells.first(where: { $0.id == item }), shell.status == nil else { return .failure(.gone) }
            let stopped = await Task.detached(priority: .userInitiated) { BackgroundShells.stop(shell) }.value
            await trackSubtasks()?.value
            return stopped ? .success(false) : .failure(.gone)
        case "agent":
            guard let agent = t.allAgents.first(where: { $0.id == item }), !agent.finished else { return .failure(.gone) }
            // агент workflow не задача сессии, и TaskStop его не знает: просьба ушла бы главному агенту впустую
            if agent.flow != nil { return .failure(.readOnly) }
            // сессия занята, просьба стоит в ее очереди: второе нажатие не пишет ее еще раз
            if let asked = agentStopsAsked[item], Date().timeIntervalSince(asked) < 120 { return .success(true) }
            if t.status == "waiting" { return .failure(.waiting) }
            // недописанный текст человека ушел бы вместе с просьбой
            if remoteScreen(id, from: nil, to: nil)?.draft != nil { return .failure(.draft) }
            if let refusal = remoteSend(id, text: RemoteSubtasks.stopRequest(agent), now: false) { return .failure(refusal) }
            agentStopsAsked[item] = Date()
            return .success(true)
        default:
            return .failure(.gone)
        }
    }

    /// Номер строки терминала, с которой начинается поле ввода агента (или конец экрана): "❯" в поле ввода не запрос.
    private func composerRow(_ screen: RemoteScreen, _ composer: Int) -> Int {
        composer < screen.rows.count ? screen.rows[composer] : (screen.rows.last.map { $0 + 1 } ?? Int.max)
    }

    private func agentTab(_ id: String) -> Result<TerminalTab, RemoteRefusal> {
        guard let t = visibleTab(id) else { return .failure(.noTab) }
        if t.spec.terminal || t.spec.utility != nil { return .failure(.readOnly) }
        if !t.running { return .failure(.exited) }
        t.lastUsed = Date()
        return .success(t)
    }

    func remoteAnswerText(_ id: String, text: String, mark: String) -> RemoteRefusal? {
        guard case .success(let t) = agentTab(id), t.spec.codexSession,
              let rows = t.view.terminalContentSnapshot(region: .viewport)?.rows,
              let interaction = CodexInteraction.read(RemoteInput.screenLines(rows)),
              interaction.acceptsText, interaction.choice.mark == mark else { return .gone }
        guard let clean = RemoteInput.clean(text) else { return .badText }
        t.view.send(txt: "\u{1b}[200~" + clean + "\u{1b}[201~\r")
        return nil
    }

    func remoteSend(_ id: String, text: String, now: Bool) -> RemoteRefusal? {
        switch agentTab(id) {
        case .failure(let r): return r
        case .success(let t):
            guard let clean = RemoteInput.clean(text) else { return .badText }
            // при открытой переписке поля нет, и буквы запроса стали бы ее командами: сначала закрываем
            if RouteTarget(t.spec.agent).rawValue == "claude", transcriptOpen(id) {
                t.view.send(txt: RemoteInput.keys["ctrl-o"] ?? "")
                afterTranscript(id, t) { [weak self] in _ = self?.remoteSend(id, text: text, now: now) }
                return nil
            }
            if dialogOpen(t) { return .waiting }
            // в поле ввода на Mac уже есть текст (заметка после Chat in main session): запрос идет после него абзацем
            let typed = remoteScreen(id, from: nil, to: nil)?.draft == nil ? clean : "\n\n" + clean
            t.view.send(txt: RemoteInput.typed(typed))
            // /exit с телефона: вкладка закроется, когда агент завершится
            if TypedLine.asksToExit(typed, terminal: t.spec.terminal) { t.exitAskedAt = Date() }
            let sendNow = now && RouteTarget(t.spec.agent).rawValue == "claude"
            DispatchQueue.main.asyncAfter(deadline: .now() + RemoteInput.enterDelay(typed)) { [weak self, weak t] in
                guard let self, let t else { return }
                self.pressEnter(t, now: sendNow)
            }
            return nil
        }
    }

    /// Enter после напечатанного запроса. Если за паузу открылся диалог, Enter ответил бы на него, а текст остался в
    /// поле под диалогом: ждем, пока на диалог ответят, до 10 минут. Потом Enter нажимаем, только если текст еще там.
    private func pressEnter(_ t: TerminalTab, now: Bool, tries: Int = 1200, waited: Bool = false) {
        guard t.running else { return }
        if dialogOpen(t) {
            guard tries > 0 else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self, weak t] in
                guard let self, let t else { return }
                self.pressEnter(t, now: now, tries: tries - 1, waited: true)
            }
            return
        }
        if waited, remoteScreen(t.id.uuidString, from: nil, to: nil)?.draft == nil { return }
        if now { pressSendNow(t) } else { t.view.send(txt: "\r") }
    }

    /// Диалог на экране вкладки. Экран берем целиком: remoteScreen вырезает диалог, который телефон показывает листом.
    func dialogOpen(_ t: TerminalTab) -> Bool {
        guard let rows = t.view.terminalContentSnapshot(region: .viewport)?.rows else { return t.status == "waiting" }
        return RemoteInput.dialogOpen(RemoteInput.screenLines(rows), agent: RouteTarget(t.spec.agent).rawValue, waiting: t.status == "waiting")
    }

    /// chat:sendNow у Claude Code: Ctrl+Enter или аккорд Ctrl+X Ctrl+S. Аккорд из простых управляющих байтов доходит из
    /// любого терминала, Ctrl+Enter без расширенного протокола клавиатуры нет.
    /// Клавиши по одной с паузой: пачку в одной записи Claude Code может принять за вставку текста.
    private func press(_ t: TerminalTab, _ keys: [String]) {
        for (i, key) in keys.enumerated() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06 * Double(i)) { [weak t] in
                guard let t, t.running else { return }
                t.view.send(txt: key)
            }
        }
    }

    private func pressSendNow(_ t: TerminalTab) {
        t.view.send(txt: RemoteInput.sendNowChord[0])
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) { [weak t] in
            guard let t, t.running else { return }
            t.view.send(txt: RemoteInput.sendNowChord[1])
        }
    }

    private func transcriptOpen(_ id: String) -> Bool { RemoteInput.transcript(remoteScreen(id, from: nil, to: nil)?.lines ?? []) }

    /// Ждать, пока Claude Code закроет переписку: длинную он перерисовывает не сразу. Через 15 секунд бросаем, запрос
    /// в открытую переписку не печатаем.
    private func afterTranscript(_ id: String, _ t: TerminalTab, tries: Int = 150, then: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak t] in
            guard let self, let t, t.running, tries > 0 else { return }
            if self.transcriptOpen(id) { self.afterTranscript(id, t, tries: tries - 1, then: then) } else {
                // поле появляется вместе с последней перерисовкой
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { then() }
            }
        }
    }

    func remoteProjects() -> [RemoteProject] {
        (Backend.main?.state.projects ?? []).map { RemoteProject(id: RemoteProject.id($0.path), name: $0.name, icon: RemoteIcons.id(forProject: $0.path)) }
    }

    func remoteRoutes() -> RemoteRoutes? {
        guard let state = Backend.main?.state, let proxy = state.proxy, proxy.configured else { return nil }
        let subs = proxy.choices.filter { $0.blocked != true }.map { RemoteRoutes.Sub(name: $0.name, exit: BrowserRoute.subscription($0.name).exit(proxy)) }
        var defaults: [String: RemoteRoutes.Default] = [:]
        for target in [RouteTarget.claude, .codex, .agy, .ori, .browser] {
            let route = state.route(for: target)
            let mode = route == "direct" || route == "ask" ? route : "proxy"
            // у браузера каскада нет: телефону уходит подписка, с которой он откроется, даже закрытая сторожем (в subs ее
            // тогда нет). Иначе он взял бы первую из оставшихся, то есть другую страну
            let via = target == .browser ? BrowserRoute.home(proxy).via : mode == "proxy" ? state.defaultSubscription(target) : nil
            defaults[target.rawValue] = RemoteRoutes.Default(mode: mode, via: via)
        }
        return RemoteRoutes(subs: subs, cascadeExit: BrowserRoute.cascade.exit(proxy), defaults: defaults)
    }

    func remoteAgents() -> [String] { Backend.main?.state.availableAgents.map(\.rawValue) ?? [] }

    func remoteOriModel() -> String? { OriModels.defaultModel }

    /// Модель Ori с телефона: id OpenRouter вида vendor/model, без пробелов и управляющих символов.
    nonisolated static func validOriModel(_ model: String) -> Bool {
        model.count <= 200 && model.range(of: #"^[A-Za-z0-9~][A-Za-z0-9._:/~-]*$"#, options: .regularExpression) != nil
    }

    func remoteOpen(project: String, agent: String, prompt: String?, route: RemoteRoute, model: String?) -> Result<String, RemoteRefusal> {
        guard let p = Backend.main?.state.projects.first(where: { RemoteProject.id($0.path) == project }) else { return .failure(.noProject) }
        return remoteStart(name: p.name, path: p.path, agent: agent, prompt: prompt, route: route, model: model)
    }

    /// Новый агент в этой папке.
    func remoteStart(name: String, path: String, agent: String, prompt: String?, route: RemoteRoute, model: String?) -> Result<String, RemoteRefusal> {
        guard let state = Backend.main?.state else { return .failure(.noProject) }
        guard let a = LaunchSpec.Agent(rawValue: agent) else { return .failure(.badAgent) }
        let subscription: String?
        switch remoteSubscription(state, target: RouteTarget(a), route: route) {
        case .failure(let r): return .failure(r)
        case .success(let s): subscription = s
        }
        var spec = LaunchSpec(projectName: name, projectPath: path, agent: a, direct: route == .direct, subscription: subscription)
        if a == .ori, let model {
            guard Self.validOriModel(model) else { return .failure(.badText) }
            spec.oriModel = model
            OriModels.remember(model)
        }
        // как на Mac: без модели Ori не открываем, иначе он взял бы openrouter/auto
        if spec.needsOriModel { return .failure(.noModel) }
        if let prompt {
            guard let clean = RemoteInput.clean(prompt) else { return .failure(.badText) }
            spec.firstPrompt = clean
        }
        open(spec, select: false)
        guard let tab = tabs.last(where: { $0.spec.projectPath == path && $0.spec.agent == a }) else { return .failure(.noProject) }
        return .success(tab.id.uuidString)
    }

    /// Подписка новой сессии с телефона. nil в ответе: каскад, а у .direct подписки нет вовсе.
    func remoteSubscription(_ state: AppState, target: RouteTarget, route: RemoteRoute) -> Result<String?, RemoteRefusal> {
        let via: String
        switch route {
        case .direct: return .success(nil)
        case .standard:
            return state.route(for: target).hasPrefix("vps") ? .success(state.defaultSubscription(target)) : .failure(.route)
        case .proxy(let name): via = name
        }
        // телефон выбрал маршрут сам: каскад или подписку, только через proxy
        guard let proxy = state.proxy, proxy.configured else { return .failure(.route) }
        if via.isEmpty { return .success(nil) }
        guard proxy.subscriptions?.contains(where: { $0.name == via }) == true else { return .failure(.route) }
        return .success(via)
    }

    /// Сессии во вкладках, видных телефону: id сессии -> id вкладки.
    var remoteSessionTabs: [String: String] {
        let hidden = RemoteBridge.shared.hiddenTabs
        var out: [String: String] = [:]
        for t in tabs where t.running && !hidden.contains(t.id.uuidString) {
            if let sid = t.sessionId { out[sid] = t.id.uuidString }
        }
        return out
    }

    /// Сессии, которые идут не во вкладках, видных телефону: в другом окне, в терминале, в скрытой вкладке.
    var remoteSessionsElsewhere: Set<String> {
        let hidden = RemoteBridge.shared.hiddenTabs
        return liveElsewhere.union(tabs.filter { $0.running && hidden.contains($0.id.uuidString) }.compactMap(\.sessionId))
    }

    func remoteSessions(project: String, agent: String?) -> Result<[RemoteSession], RemoteRefusal> {
        guard let state = Backend.main?.state,
              let p = state.projects.first(where: { RemoteProject.id($0.path) == project }) else { return .failure(.noProject) }
        var kind: LaunchSpec.Agent?
        if let agent {
            guard let a = LaunchSpec.Agent(rawValue: agent) else { return .failure(.badAgent) }
            // сохраненные сессии agentmeister знает у Claude Code, Codex и Ori (у Ori свой список)
            guard a == .claude || a == .codex || a == .ori else { return .success([]) }
            kind = a
        }
        let ori = (state.oriSessions ?? []).filter { p.contains($0.cwd) }
        let saved = kind == .ori ? ori : kind == nil ? (state.sessions(in: p) + ori).sorted { $0.mtime > $1.mtime }
            : state.sessions(in: p, agent: kind)
        let hidden = RemoteBridge.shared.hiddenSessions
        return .success(RemoteSession.list(saved.filter { !hidden.contains($0.id) }, tabs: remoteSessionTabs, elsewhere: remoteSessionsElsewhere))
    }

    func remoteCanTranslate() -> Bool { TranslateKey.saved }

    func remoteRestart() {
        // без вопроса о работающих агентах: телефон уже спросил и показал, сколько их
        AppDelegate.restarting = true
        AppDelegate.relaunch()
    }

    func remoteStatus() -> RemoteStatus {
        let modes = Backend.main?.state.modes.filter { SidebarFooter.order.contains($0.key) } ?? [:]
        return RemoteStatus(modes: modes, update: Updates.shared.remote)
    }

    func remoteLoad() -> MacLoad { MacLoadMeter.shared.read() }

    func remoteMode(_ name: String, on: Bool) async -> RemoteRefusal? {
        guard let backend = Backend.main, SidebarFooter.order.contains(name), backend.state.modes[name] != nil else { return .badRequest }
        guard backend.state.modes[name] != on else { return nil }
        guard await backend.perform([name, on ? "on" : "off"], quiet: true) else { return .failed }
        // состояние перечитывается отдельной командой
        for _ in 0..<50 where Backend.main?.state.modes[name] != on { try? await Task.sleep(for: .milliseconds(100)) }
        return Backend.main?.state.modes[name] == on ? nil : .failed
    }

    func remoteUpdate(install: Bool) -> RemoteRefusal? {
        guard install else { return Updates.shared.checkQuietly() ? nil : .unsupported }
        guard Updates.shared.ready != nil else { return .gone }
        // вопрос о работающих агентах уже задал тот Mac, а здесь отвечать некому
        AppDelegate.restarting = true
        Updates.shared.installNow()
        return nil
    }

    func remoteTranslate(_ text: String, done: @escaping @MainActor (_ english: String?, _ reason: String?) -> Void) -> RemoteRefusal? {
        guard TranslateKey.saved else { return .noKey }
        guard let clean = RemoteInput.clean(text) else { return .badText }
        // для какой вкладки текст, телефон не говорит: маршрут Claude Code по умолчанию
        let route = Backend.main?.state.routeKey(.claude) ?? "vps"
        Task {
            // тот же agentmeister translate text, что у поля первого запроса: секреты, слэш-команды и длинное наружу не уходят
            let r = await Backend.translate(clean, route: route)
            if r.ok, !r.text.isEmpty { done(r.text, nil) } else { done(nil, r.text) }
        }
        return nil
    }

    func remoteMoveToClaude(_ id: String, direct: Bool) -> Result<String, RemoteRefusal> {
        guard let t = visibleTab(id) else { return .failure(.noTab) }
        // маршрут сменился после вопроса: человек соглашался на другой
        guard t.spec.codexSession, let sid = t.sessionId, t.spec.direct == direct else { return .failure(.gone) }
        guard remoteAgents().contains(LaunchSpec.Agent.claude.rawValue) else { return .failure(.badAgent) }
        let before = Set(tabs.map(\.id))
        open(CodexTransfer.launch(CodexTransfer.destination(t.spec), sessionID: sid), select: false)
        guard let tab = tabs.last(where: { !before.contains($0.id) && $0.spec.claudeSession }) else { return .failure(.failed) }
        return .success(tab.id.uuidString)
    }

    /// Сессия спящей вкладки: вкладка просыпается со своим маршрутом и строгостью, а не с теми, что прислал телефон. Nil,
    /// если такой вкладки нет.
    func remoteWake(_ session: String) -> Result<String, RemoteRefusal>? {
        sleeping(session: session).map { $0.wake() ? .success($0.id.uuidString) : .failure(.live) }
    }

    func remoteResume(project: String, agent: String, session: String, route: RemoteRoute) -> Result<String, RemoteRefusal> {
        guard let state = Backend.main?.state,
              let p = state.projects.first(where: { RemoteProject.id($0.path) == project }) else { return .failure(.noProject) }
        guard let a = LaunchSpec.Agent(rawValue: agent) else { return .failure(.badAgent) }
        let known = a == .ori ? (state.oriSessions ?? []).filter { p.contains($0.cwd) } : state.sessions(in: p, agent: a)
        guard !RemoteBridge.shared.hiddenSessions.contains(session), let saved = known.first(where: { $0.id == session }) else { return .failure(.gone) }
        // уже открыта: та же вкладка, какой бы маршрут у нее ни был, второй агент на переписке не нужен
        if let tab = remoteSessionTabs[session] { return .success(tab) }
        if let woken = remoteWake(session) { return woken }
        if remoteSessionsElsewhere.contains(session) { return .failure(.live) }
        let subscription: String?
        switch remoteSubscription(state, target: RouteTarget(a), route: route) {
        case .failure(let r): return .failure(r)
        case .success(let s): subscription = s
        }
        var spec = LaunchSpec.resume(saved, project: p, state: state)
        spec.direct = route == .direct
        spec.subscription = subscription
        open(spec, select: false)
        guard let tab = tabs.last(where: { $0.sessionId == session }) else { return .failure(.live) }
        return .success(tab.id.uuidString)
    }

    func remoteCommands(_ id: String) -> Result<[RemoteCommand], RemoteRefusal> {
        switch agentTab(id) {
        case .failure(let r): return .failure(r)
        case .success(let t):
            switch t.spec.agent {
            case .claude: return .success(RemoteCommands.claude(project: t.spec.projectPath))
            case .codex: return .success(RemoteCommands.codex())
            case .ori: return .success(RemoteCommands.ori(project: t.spec.projectPath))
            default: return .success([])
            }
        }
    }

    func remoteHistory(_ id: String) -> Result<[String], RemoteRefusal> {
        switch agentTab(id) {
        case .failure(let r): return .failure(r)
        case .success(let t):
            switch t.spec.agent {
            case .claude:
                let path = (LoginEnvironment.claudeHome as NSString).appendingPathComponent("history.jsonl")
                return .success(RemoteHistory.claude(RemoteHistory.lines(path), project: t.spec.projectPath, hidden: RemoteBridge.shared.hiddenSessions))
            case .codex:
                guard let sid = t.sessionId else { return .success([]) }
                let path = (LoginEnvironment.codexHome as NSString).appendingPathComponent("history.jsonl")
                return .success(RemoteHistory.codex(RemoteHistory.lines(path), session: sid))
            default:
                return .success([])
            }
        }
    }

    func remoteClose(_ id: String) -> RemoteRefusal? {
        guard let t = visibleTab(id) else { return .noTab }
        if t.spec.terminal || t.spec.utility != nil { return .readOnly }
        close(t.id)
        return nil
    }

    func remoteTabMove(_ id: String, near: String, after: Bool) -> RemoteRefusal? {
        guard let t = visibleTab(id), let n = visibleTab(near) else { return .noTab }
        place(t.id, near: n.id, after: after)
        return nil
    }

    func remoteTabRename(_ id: String, title: String) async -> RemoteRefusal? {
        guard let t = visibleTab(id) else { return .noTab }
        if t.spec.terminal || t.spec.utility != nil { return .readOnly }
        guard t.spec.agent == .claude else { return .badAgent }
        // сессия еще не началась: названия у нее нет
        guard t.canRename, let backend = Backend.main else { return .failed }
        return await t.rename(title, backend: backend, quiet: true).value ? nil : .failed
    }

    func remoteTabResume(_ id: String) -> RemoteRefusal? {
        guard let t = visibleTab(id) else { return .noTab }
        if t.spec.terminal || t.spec.utility != nil { return .readOnly }
        t.lastUsed = Date()
        if t.asleep { return t.wake() ? nil : .live }
        if t.running { return nil }
        // сессию тем временем продолжили в другом месте: второй агент перемешал бы ответы
        if let sid = t.sessionId, liveElsewhere.contains(sid) || tabs.contains(where: { $0 !== t && $0.running && $0.sessionId == sid }) { return .live }
        t.restart()
        return nil
    }

    func remoteChoiceAnswer(_ id: String, key: String) -> RemoteRefusal? {
        if case .success(let t) = agentTab(id), t.spec.codexSession,
           let sequence = CodexInteraction.keys[key] ?? (["6", "7", "8", "9"].contains(key) ? key : nil) {
            t.view.send(txt: sequence)
            return nil
        }
        // диалог Claude Code без номеров у пунктов: стрелки до нужного пункта и Enter
        if case .success(let t) = agentTab(id), t.spec.agent == .claude,
           let presses = remoteScreen(id, from: nil, to: nil)?.choice?.arrowPresses(key) {
            press(t, presses.compactMap { RemoteInput.keys[$0] })
            return nil
        }
        guard case .success(let t) = agentTab(id), t.spec.agent == .ori else { return remoteKey(id, key: key) }
        guard let wait = t.oriWait, let question = t.oriPendingQuestion, let n = Int(key), n >= 1,
              n <= min(question.options.count, 9) else { return .gone }
        t.oriAnswers[question.id] = question.options[n - 1]
        // у вопроса несколько частей: следующую телефон увидит на экране, ответ уйдет, когда будут все
        guard t.oriPendingQuestion == nil, let socket = t.oriSocket, let sid = t.sessionId else { return nil }
        let answers = t.oriAnswers
        Task.detached(priority: .userInitiated) {
            let ok = OriStatus.answer(socket, sid: sid, wait: wait, answers: answers)
            // сервер не принял ответ: вопрос вернется на телефон, его можно ответить снова
            if !ok { await MainActor.run { if t.oriWait?.token == wait.token { t.oriAnswers = [:] } } }
        }
        return nil
    }

    func remoteKey(_ id: String, key: String) -> RemoteRefusal? {
        switch agentTab(id) {
        case .failure(let r): return r
        case .success(let t):
            if key == RemoteInput.sendNowKey {
                guard RouteTarget(t.spec.agent).rawValue == "claude" else { return .badKey }
                pressSendNow(t)
                return nil
            }
            guard let seq = RemoteInput.keys[key] else { return .badKey }
            t.view.send(txt: seq)
            return nil
        }
    }

    func remoteQuestion(_ id: String) -> RemoteKeyQuestion? {
        guard let t = visibleTab(id), let rows = t.view.terminalContentSnapshot(region: .viewport)?.rows else { return nil }
        return RemoteInput.question(RemoteInput.screenLines(rows), agent: t.spec.terminal ? "terminal" : RouteTarget(t.spec.agent).rawValue,
                                    choice: remoteScreen(id, from: nil, to: nil)?.choice,
                                    sheet: RemoteBridge.shared.approvals.remoteApprovals().contains { $0.tab == id })
    }

    func remoteQueueEdit(_ id: String, done: @escaping @MainActor (Result<String, RemoteRefusal>) -> Void) -> RemoteRefusal? {
        let t: TerminalTab
        switch agentTab(id) {
        case .failure(let r): return r
        case .success(let tab): t = tab
        }
        guard RouteTarget(t.spec.agent).rawValue == "claude" else { return .badAgent }
        guard let screen = remoteScreen(id, from: nil, to: nil) else { return .noTab }
        if screen.draft != nil { return .draft }
        guard RemoteQueue.queued(screen.lines) else { return .gone }
        var take = RemoteQueueTake()
        t.view.send(txt: RemoteInput.keys["up"] ?? "")
        // экран Claude Code перерисовывается не сразу: смотрим каждые 0,1 с
        func step() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [weak self, weak t] in
                guard let self, let t, t.running else { return done(.failure(.exited)) }
                let now = self.remoteScreen(id, from: nil, to: nil)
                switch take.next(draft: now?.draft, selecting: now.map { RemoteQueue.selecting($0.lines) } ?? false) {
                case .wait: break
                case .press(let keys): t.view.send(txt: keys)
                case .taken(let text): return done(.success(text))
                case .failed(let why): return done(.failure(why))
                }
                step()
            }
        }
        step()
        return nil
    }

    func remoteQueueBack(_ id: String, text: String) { queueBack(id, text: text, tries: 600) }

    /// В открытый диалог или переписку не печатаем: буквы стали бы ответом или командами. Ждем, пока закроют, до 10 минут.
    private func queueBack(_ id: String, text: String, tries: Int) {
        guard tries > 0, let clean = RemoteInput.clean(text), let t = tabs.first(where: { $0.id.uuidString == id }), t.running else { return }
        guard !transcriptOpen(id), !dialogOpen(t) else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.queueBack(id, text: text, tries: tries - 1) }
            return
        }
        t.view.send(txt: RemoteInput.typed(remoteScreen(id, from: nil, to: nil)?.draft == nil ? clean : "\n\n" + clean))
    }
}
