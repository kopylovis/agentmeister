import AppKit
import Foundation

/// Окружение входа пользователя. Приложение запускают из Finder или Dock, а там PATH короткий и без Homebrew.
/// Поэтому один раз спрашиваем zsh и дальше запускаем agentmeister и вкладки с тем же окружением. Нужен именно
/// интерактивный вход (-l -i): PATH часто дописывают в .zshrc, а zsh -l его не читает.
/// Папки agentmeister, как mnrhlib.app_dir: раньше они звались mnrh. Пока их не перенесли (agentmeister migrate),
/// то есть есть ~/.config/mnrh и нет ~/.config/agentmeister, берется старое имя. Кеш в ~/.cache, как mnrhlib.CACHE.
/// ~/.config/mnrh своя, только если в ней есть файл agentmeister (mnrhlib.LEGACY_MARKERS): config там заводит и
/// отдельная утилита mnrh.
enum AppDirs {
    static var configHome: String {
        LoginEnvironment.shared["XDG_CONFIG_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".config")
    }

    static let legacyMarkers = ["claude-setup.json", "proxy", "host-run", "todo", "remote", "remote-answers"]

    static var name: String { name(configHome: configHome) }

    static func name(configHome: String) -> String {
        let fm = FileManager.default
        let base = configHome as NSString
        var dir: ObjCBool = false
        if fm.fileExists(atPath: base.appendingPathComponent("agentmeister"), isDirectory: &dir) && dir.boolValue {
            return "agentmeister"
        }
        let old = base.appendingPathComponent("mnrh") as NSString
        let own = legacyMarkers.contains {
            let path = old.appendingPathComponent($0)
            return fm.fileExists(atPath: path) || (try? fm.destinationOfSymbolicLink(atPath: path)) != nil
        }
        return own ? "mnrh" : "agentmeister"
    }

    static var config: String { (configHome as NSString).appendingPathComponent(name) }
    static var cache: String { (NSHomeDirectory() as NSString).appendingPathComponent(".cache/" + name) }

    /// ~/.local/state/agentmeister или XDG_STATE_HOME из окружения входа, как у mnrhlib.STATE_HOME.
    static var state: String {
        let home = LoginEnvironment.shared["XDG_STATE_HOME"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".local/state")
        return (home as NSString).appendingPathComponent(name)
    }
}

enum LoginEnvironment {
    static let shared: [String: String] = load()

    /// Папка настроек Claude Code: CLAUDE_CONFIG_DIR из окружения входа или ~/.claude, как у самого claude.
    static var claudeHome: String {
        shared["CLAUDE_CONFIG_DIR"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".claude")
    }

    /// Папка Codex: CODEX_HOME из окружения входа или ~/.codex.
    static var codexHome: String {
        shared["CODEX_HOME"].flatMap { $0.isEmpty ? nil : ($0 as NSString).expandingTildeInPath }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent(".codex")
    }

    private static let marker = "__AGENTMEISTER_ENV__"
    /// Переменные самой оболочки, которые не нужно переносить во вкладки.
    private static let shellOnly: Set<String> = ["PWD", "OLDPWD", "SHLVL", "_", "TERM", "ZSH_EXECUTION_STRING"]

    private static func load() -> [String: String] {
        var env = ProcessInfo.processInfo.environment
        let captured = capture(["-l", "-i", "-c"]) ?? capture(["-l", "-c"]) ?? [:]
        for (key, value) in captured where !shellOnly.contains(key) { env[key] = value }
        env["PATH"] = withFallbacks(env["PATH"] ?? "/usr/bin:/bin")
        // встроенный CLI последним: agentmeister по имени во вкладках находится, даже если его не ставили отдельно
        if let bundled = bundledCLI {
            let dir = (bundled as NSString).deletingLastPathComponent
            if !(env["PATH"] ?? "").split(separator: ":").contains(Substring(dir)) { env["PATH"]! += ":" + dir }
        }
        return env
    }

    /// Окружение из zsh с данными флагами. Вывод .zshrc отсекается меткой, зависшая оболочка снимается через 5 секунд.
    private static func capture(_ flags: [String]) -> [String: String]? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = flags + ["print -rn -- \(marker); env -0"]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return nil }
        var data = Data()
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            data = pipe.fileHandleForReading.readDataToEndOfFile()
            done.signal()
        }
        if done.wait(timeout: .now() + 5) == .timedOut {
            task.terminate()
            return nil
        }
        waitQuietly(task)
        guard let range = data.range(of: Data(marker.utf8)) else { return nil }
        var env: [String: String] = [:]
        for entry in data[range.upperBound...].split(separator: 0) {
            guard let line = String(data: Data(entry), encoding: .utf8), let eq = line.firstIndex(of: "=") else { continue }
            env[String(line[..<eq])] = String(line[line.index(after: eq)...])
        }
        return env["PATH"] == nil ? nil : env
    }

    /// Обычные места установки в конец PATH, если их там нет: install.sh кладет agentmeister в ~/.local/bin.
    static func withFallbacks(_ path: String) -> String {
        var dirs = path.split(separator: ":").map(String.init)
        let home = NSHomeDirectory()
        for dir in ["\(home)/.local/bin", "/opt/homebrew/bin", "/usr/local/bin"] where !dirs.contains(dir) {
            dirs.append(dir)
        }
        return dirs.joined(separator: ":")
    }

    /// Файл рядом с тем agentmeister, который запускают вкладки, или nil, если в этой версии CLI его нет.
    static func besideCLI(_ relative: String) -> String? {
        let real = (agentmeister as NSString).resolvingSymlinksInPath
        let root = ((real as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        let path = (root as NSString).appendingPathComponent(relative)
        return FileManager.default.fileExists(atPath: path) ? path : nil
    }

    /// restart_job.py рядом с тем agentmeister, который запускают вкладки. Нет его, и вкладка без перезапуска.
    static let restartJob: String? = besideCLI("libexec/agentmeister/lib/restart_job.py")

    /// EDITOR вкладок Claude Code: по ⌘⇧T переводит строку ввода, иначе открывает обычный редактор.
    static let translateEditor: String? = besideCLI("libexec/agentmeister/editor/agentmeister")

    /// CLI, который едет внутри приложения (Contents/Resources/agentmeister), его кладет туда bundle.sh.
    static let bundledCLI: String? = {
        guard let resources = Bundle.main.resourcePath else { return nil }
        let path = resources + "/agentmeister/bin/agentmeister"
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }()

    /// Полный путь к agentmeister. Из PATH пользователя, если он новее встроенного, или той же версии, но это
    /// git-репозиторий (разработка agentmeister: правки в нем должны работать сразу). Иначе встроенный: VERSION
    /// поднимается не с каждым изменением, и CLI той же версии из Homebrew может не знать новых команд.
    static let agentmeister: String = {
        let path = shared["PATH"] ?? "/usr/bin:/bin"
        let first = path.split(separator: ":").map { "\($0)/agentmeister" }
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        guard let bundled = bundledCLI else { return first ?? "agentmeister" }
        guard let first, realPath(first) != realPath(bundled) else { return bundled }
        let order = compareVersions(cliVersion(first), cliVersion(bundled))
        return order > 0 || (order == 0 && isCheckout(first)) ? first : bundled
    }()

    static var found: Bool { agentmeister.hasPrefix("/") }

    /// Встроенный CLI сейчас главный: в PATH своего нет или он старее.
    static var usesBundledCLI: Bool { bundledCLI != nil && realPath(agentmeister) == realPath(bundledCLI!) }

    private static func realPath(_ path: String) -> String { (path as NSString).resolvingSymlinksInPath }

    /// CLI лежит в git-репозитории (bin/.. содержит .git).
    private static func isCheckout(_ path: String) -> Bool {
        let root = ((realPath(path) as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        return FileManager.default.fileExists(atPath: root + "/.git")
    }

    /// Версия CLI из файла VERSION в его корне (bin/..), без него из agentmeister --version.
    private static func cliVersion(_ path: String) -> String {
        let root = ((realPath(path) as NSString).deletingLastPathComponent as NSString).deletingLastPathComponent
        if let text = try? String(contentsOfFile: root + "/VERSION", encoding: .utf8) {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = ["--version"]
        task.environment = shared
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        task.standardInput = FileHandle.nullDevice
        guard (try? task.run()) != nil else { return "0" }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        waitQuietly(task)
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "0"
    }

    /// Дождаться выхода процесса, который уже закрыл вывод, не крутя главный цикл. waitUntilExit его крутит, и
    /// SwiftUI успевал перерисовать вкладку посреди создания LoginEnvironment.shared: тема терминала звала его
    /// второй раз из той же разовой инициализации, и приложение падало.
    private static func waitQuietly(_ task: Process) {
        let deadline = Date().addingTimeInterval(2)
        while task.isRunning, Date() < deadline { usleep(2000) }
    }

    private static func compareVersions(_ a: String, _ b: String) -> Int {
        let x = a.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        let y = b.split(separator: ".").map { Int($0.prefix { $0.isNumber }) ?? 0 }
        for i in 0..<max(x.count, y.count) {
            let l = i < x.count ? x[i] : 0, r = i < y.count ? y[i] : 0
            if l != r { return l < r ? -1 : 1 }
        }
        return 0
    }

    /// promptsill, который едет внутри приложения (Contents/Resources/promptsill), его кладет туда bundle.sh.
    static let bundledPromptsill: String? = {
        guard let resources = Bundle.main.resourcePath else { return nil }
        let path = resources + "/promptsill/promptsill"
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }()

    /// Команды в терминале сразу после установки приложения: ссылки ~/.local/bin/agentmeister и
    /// ~/.local/bin/promptsill на то, что едет внутри. statusLine Claude Code на promptsill ставит agentmeister setup.
    static func linkCommand() {
        if let cli = bundledCLI { link("agentmeister", to: cli) }
        if let promptsill = bundledPromptsill { link("promptsill", to: promptsill) }
    }

    /// Ссылка ~/.local/bin/<name> на копию внутри приложения. Только из Applications и только если команды еще
    /// нигде нет. Ссылку на копию внутри другого Agentmeister.app (приложение перенесли) переводит на эту.
    private static func link(_ name: String, to bundled: String) {
        let home = NSHomeDirectory()
        let app = Bundle.main.bundlePath
        guard app.hasPrefix("/Applications/") || app.hasPrefix(home + "/Applications/") else { return }
        let fm = FileManager.default
        let link = home + "/.local/bin/" + name
        if let target = try? fm.destinationOfSymbolicLink(atPath: link) {
            guard target != bundled, target.contains("/Agentmeister.app/Contents/Resources/") else { return }
        } else {
            // agentmeister уже есть где-то в PATH входа (Homebrew, ~/bin, bin/ репозитория): своя ссылка его бы
            // перекрыла, а make install потом счел бы ~/.local/bin/agentmeister чужим
            let ownDir = (bundled as NSString).deletingLastPathComponent
            let dirs = (shared["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0 != ownDir }
            if fm.fileExists(atPath: link) || (dirs + ["/opt/homebrew/bin", "/usr/local/bin"]).contains(where: {
                fm.isExecutableFile(atPath: $0 + "/" + name)
            }) {
                return
            }
        }
        try? fm.createDirectory(atPath: home + "/.local/bin", withIntermediateDirectories: true)
        try? fm.removeItem(atPath: link)
        try? fm.createSymbolicLink(atPath: link, withDestinationPath: bundled)
    }
}

/// Ответ agentmeister app-state.
struct AppState: Decodable, Equatable {
    struct Project: Decodable, Hashable, Identifiable {
        let name: String
        let path: String
        var id: String { path }

        /// Домашняя папка, как "Открыть в домашней папке" в меню CLI. Приложение добавляет ее само.
        var isHome: Bool { path == NSHomeDirectory() }

        /// Лежит ли путь в проекте. Домашней папке принадлежит только она сама: иначе в нее попали бы все проекты
        /// и все сессии.
        func contains(_ other: String) -> Bool {
            if other == path { return true }
            guard !isHome else { return false }
            // без path + "/": боковая панель зовет это для каждой пары проект и сессия, новая строка на каждый вызов
            let mine = path.utf8, theirs = other.utf8
            guard theirs.count > mine.count, theirs.starts(with: mine) else { return false }
            return theirs[theirs.index(theirs.startIndex, offsetBy: mine.count)] == UInt8(ascii: "/")
        }
    }

    struct Session: Decodable, Hashable, Identifiable {
        let id: String
        let cwd: String
        let title: String
        let branch: String
        let mtime: Double
        let size: Int
        let running: Bool
        /// Есть ли еще папка проекта. Nil в старом ответе app-state.
        let cwdExists: Bool?
        /// claude, codex или ori. Nil в старом ответе app-state, это Claude Code.
        var agent: String? = nil
        /// Когда тред Codex начался, секунды Unix.
        var created: Double? = nil

        var kind: LaunchSpec.Agent { agent == "codex" ? .codex : agent == "ori" ? .ori : .claude }
    }

    struct Live: Decodable, Hashable {
        let sessionId: String?
        let pid: Int32?
        let cwd: String?
        let status: String?
        let name: String?
        /// Сессия Remote Control, к которой сейчас подключена эта сессия. Claude Code пишет его в реестр при
        /// подключении и стирает при отключении.
        let bridgeSessionId: String?
    }

    struct Proxy: Decodable, Hashable {
        let configured: Bool
        let running: Bool?
        let exit: String?
        let `protocol`: String?
        let sessions: Int?
        let port: Int?
        let ip: String?
        let node: String?
        let defaultRoute: String?
        /// Подписка новых сессий, если по умолчанию выбрана одна (agentmeister -x <имя>). Nil у каскада.
        let defaultSubscription: String?
        /// Свои маршруты по умолчанию у агентов, терминала и браузера (proxy remember --agent): direct, vps,
        /// vps:<имя> или ask. У кого своего нет, тот идет по общему.
        let routes: [String: String]?
        /// Подписки proxy: основная и добавленные через proxy add.
        let subscriptions: [Subscription]?
        /// Подписка, на которой каскад (просто -x) сейчас, по ответу mihomo. Nil, если подписка одна, mihomo не
        /// запущен или живых серверов нет.
        let current: String?
        /// Сторож закрыл очередь подписок: ни один живой сервер не выходит в стране основной.
        let blocked: Bool?
        /// Профили клиентов Clash и mihomo на этом Mac (proxy import): id для client:<id>, приложение и имя.
        var clients: [Client]? = nil

        struct Client: Decodable, Hashable {
            let id: String
            let app: String
            let name: String
            /// link (подписка будет обновляться) или file.
            let kind: String
        }

        /// Строгий режим для всех Claude-сессий через proxy (proxy strict on). Nil в старом ответе.
        var strict: Bool? = nil
        /// Часовой пояс сессий: auto, off или имя пояса (proxy timezone). timezoneZone это пояс новой сессии.
        var timezone: String? = nil
        var timezoneZone: String? = nil
        /// Язык сессий: auto, off или локаль (proxy locale). localeName это LANG новой сессии.
        var locale: String? = nil
        var localeName: String? = nil

        /// Закрыта ли вкладка с этой подпиской (nil у каскада).
        func isBlocked(_ subscription: String?) -> Bool {
            guard let subscription else { return blocked == true }
            return subscriptions?.first { $0.name == subscription }?.blocked == true
        }

        struct Subscription: Decodable, Hashable {
            let name: String
            let port: Int?
            /// Страна выхода из настройки подписки (--country).
            let country: String?
            /// Страна выхода через порт только этой подписки при запуске mihomo.
            let exit: String?
            /// IP и протокол сервера, через который выходит порт подписки. Nil, пока mihomo не мерил выход или
            /// после смены сервера.
            var ip: String? = nil
            var `protocol`: String? = nil
            /// Идет ли подписка в каскад просто -x. Не идет, если ее страна не совпала со страной основной.
            let inCascade: Bool?
            /// Сторож закрыл порт подписки: ни один живой сервер не выходит в ее стране.
            let blocked: Bool?
            /// Отбор серверов по имени (--only), nil значит все.
            var only: String? = nil
            /// Свой прокси вместо подписки (--upstream).
            var own: Bool? = nil
            /// Цепочка (proxy chain): подписка выходит в сеть через серверы этой подписки. Nil, если сама.
            var via: String? = nil
            /// Закрепленный сервер (proxy pin) и серверы подписки. Только в ответе для настроек.
            var pinned: String? = nil
            /// Почему закрепленный сервер сейчас не держит выход: dead не отвечает, country выходит не в той стране.
            var pinProblem: String? = nil
            var servers: [Server]? = nil
            /// Часовой пояс и локаль сессий и окон браузера через эту подписку (proxy timezone, proxy locale).
            var zone: String? = nil
            var locale: String? = nil

            struct Server: Decodable, Hashable {
                let name: String
                /// Отвечает ли сервер по проверке mihomo. Nil, когда mihomo не запущен.
                let alive: Bool?
                let delay: Int?
            }
        }

        /// Порт mihomo для вкладки: каскад или порт ее подписки. Nil, если подписки больше нет: открывать
        /// через другую нельзя.
        func port(for subscription: String?) -> Int? {
            guard let subscription else { return port }
            return subscriptions?.first { $0.name == subscription }?.port
        }

        /// Выход вкладки: страна и протокол ("KZ, vless") и IP сервера, у каскада общие, у вкладки через одну
        /// подписку из ее порта. Nil, если выход неизвестен.
        func exitHop(for subscription: String?) -> (title: String, ip: String?)? {
            var country = exit, proto = self.protocol, address = ip
            if let subscription {
                guard let sub = subscriptions?.first(where: { $0.name == subscription }) else { return nil }
                (country, proto, address) = (sub.exit ?? sub.country, sub.protocol, sub.ip)
            }
            let title = [country, proto].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: ", ")
            guard !title.isEmpty else { return nil }
            return (title, address.flatMap { $0.isEmpty ? nil : $0 })
        }

        /// Выход для коротких подписей: страна и IP сервера без протокола, "KZ 203.0.113.24". Nil, если неизвестен.
        func exitShort(for subscription: String?) -> String? {
            var country = exit, address = ip
            if let subscription {
                guard let sub = subscriptions?.first(where: { $0.name == subscription }) else { return nil }
                (country, address) = (sub.exit ?? sub.country, sub.ip)
            }
            let parts = [country, address].compactMap { $0 }.filter { !$0.isEmpty }
            return parts.isEmpty ? nil : parts.joined(separator: " ")
        }

        /// Из чего выбирать подписку: только когда их больше одной.
        var choices: [Subscription] { (subscriptions?.count ?? 0) > 1 ? subscriptions ?? [] : [] }
    }

    /// Общий маршрут новых сессий как у proxy remember: direct, vps, vps:<имя> или ask.
    var commonRoute: String {
        guard let proxy, proxy.configured else { return "direct" }
        switch proxy.defaultRoute {
        case "direct": return "direct"
        case "ask": return "ask"
        default: return proxy.defaultSubscription.map { "vps:" + $0 } ?? "vps"
        }
    }

    /// Маршрут по умолчанию для агента, терминала или браузера: свой, если задан, иначе общий. Без proxy всегда
    /// direct.
    func route(for target: RouteTarget) -> String {
        guard let proxy, proxy.configured else { return "direct" }
        return proxy.routes?[target.rawValue] ?? commonRoute
    }

    /// Настроен ли proxy, по его конфигу на диске: для случая, когда app-state не ответил. Папка закрыта песочнице на запись.
    static var proxyOnDisk: Bool { FileManager.default.fileExists(atPath: AppDirs.config + "/proxy/config.yaml") }

    /// Новая вкладка цели идет напрямую.
    func routeDirect(_ target: RouteTarget) -> Bool { route(for: target) == "direct" }

    /// Режим "спрашивать каждый раз" у цели: маршрут выбирают перед каждым запуском.
    func askRoute(_ target: RouteTarget) -> Bool { route(for: target) == "ask" }

    /// Подписка новых вкладок цели: nil у каскада по всем подпискам, у прямого маршрута и у подписки, которой
    /// больше нет среди выбора.
    func defaultSubscription(_ target: RouteTarget) -> String? {
        let choice = route(for: target)
        guard choice.hasPrefix("vps:"), let proxy else { return nil }
        let name = String(choice.dropFirst(4))
        return proxy.choices.contains { $0.name == name } ? name : nil
    }

    var version = ""
    var lang = "en"
    /// Что выбрано в ~/.config/agentmeister/config: ru, en или auto (язык macOS).
    var langSetting: String?
    var projectsDir = ""
    /// Все папки с проектами, первая главная. Nil в старом ответе app-state.
    var projectsDirs: [String]?
    /// Умолчания сессий, которые открывает сам agentmeister (agentmeister defaults). Nil в старом ответе app-state.
    struct SessionDefaults: Decodable, Hashable {
        var mode: String
        var remoteControl: Bool
        var restartUpdate: Bool
        var askModel: String
        /// Порог подсказки о /compact в тысячах токенов. Nil в старом ответе app-state.
        var compactHintK: Int?
    }
    var sessionDefaults: SessionDefaults?
    /// Remote Control новых сессий Claude из настройки на карточке Claude Code. Выключен, как и в agentmeister defaults,
    /// если старый app-state ее не прислал.
    var remoteControlDefault: Bool { sessionDefaults?.remoteControl ?? false }
    var projects: [Project] = []
    var sessions: [Session] = []
    /// Треды Codex. app-state отдает их отдельно, Backend сливает их в sessions.
    var codexSessions: [Session]?
    /// Сессии Ori Code из хранилищ маршрутов. В sessions их нет: боковая панель, библиотека и превью читают
    /// переписки Claude и Codex, а Ori нужен только для «Продолжить последнюю» в листе New session.
    var oriSessions: [Session]?
    var live: [Live] = []
    var proxy: Proxy?
    var modes: [String: Bool] = [:]
    /// Работает ли исполнитель host-run и сколько команд в белом списке.
    var hostRun: HostRun?

    struct HostRun: Decodable, Hashable {
        let running: Bool
        /// Сессия только что запустила исполнитель, а он еще не слушает. Nil в старом ответе.
        var starting: Bool? = nil
        let commands: Int
        let log: String?
        /// Сами команды. Nil у agentmeister, который отдает только их число.
        var list: [Command]? = nil

        struct Command: Decodable, Hashable {
            let name: String
            let cwd: String
            let run: [String]

            var line: String { run.joined(separator: " ") }
        }

        var isStarting: Bool { !running && starting == true }

        /// Состояние одной строкой: работает, запускается или не запущен.
        func status(_ l: L) -> String {
            running ? l.t("host-run работает", "host-run running")
                : isStarting ? l.t("host-run запускается…", "host-run starting…")
                : l.t("host-run не запущен", "host-run isn't running")
        }

        var dot: Color { running ? Ink.tealDot : isStarting ? Ink.faint : Ink.amberDot }
    }

    /// Звуки событий: приложение само играет вопрос и конец подзадачи. Nil в старом ответе app-state.
    var sounds: EventSounds?
    /// Выполнен ли вход в агентов, по их собственным файлам.
    var signedIn: [String: Bool]?
    /// Какие агенты стоят на этом Mac. Nil в старом ответе: тогда показываются все.
    var installed: [String: Bool]? = nil

    /// Агент есть на Mac. Неустановленного нет в выборе агента: вкладка с ним сразу завершилась бы. Агента,
    /// о котором CLI не знает (CLI старше приложения), тоже нет.
    func hasAgent(_ agent: LaunchSpec.Agent) -> Bool { installed.map { $0[agent.rawValue] ?? false } ?? true }

    /// Агенты для выбора: установленные, в обычном порядке.
    var availableAgents: [LaunchSpec.Agent] { LaunchSpec.Agent.allCases.filter(hasAgent) }
    /// Агент для новой сессии: из настроек, а если его удалили, первый из установленных. Иначе "+" и быстрый запуск
    /// открывали бы вкладку, которая сразу завершается.
    var preferredAgent: LaunchSpec.Agent {
        let wanted = AgentPrefs.preferredAgent
        return hasAgent(wanted) ? wanted : availableAgents.first ?? wanted
    }
    /// Есть ли у CLI команда review. Старый CLI принял бы это слово за имя проекта, поэтому без пометки кнопки нет.
    var review: Bool?
    /// Умеет ли CLI claude-context: без этого Codex не получил бы выжимку, и «Продолжить в Codex» нет.
    var claudeContext: Bool?
    /// Сколько дней Claude Code хранит переписки.
    var retentionDays: Int?
    /// Модель и усилие из настроек агентов, "opus high" и "gpt-5.5 high". Nil, если не выбраны.
    var models: [String: String?]?
    var errors: [String: String] = [:]

    /// Индексы сессий, их строит Backend после разбора ответа. В app-state такого поля нет.
    var index: Index?

    init() {}

    /// Проект, в папке которого лежит путь. Из вложенных проектов берется самый глубокий.
    func project(containing path: String) -> Project? {
        if let index, let known = index.projectOfPath[path] { return known }
        return Self.deepestProject(containing: path, in: projects)
    }

    static func deepestProject(containing path: String, in projects: [Project]) -> Project? {
        projects.filter { $0.contains(path) }.max { $0.path.count < $1.path.count }
    }

    /// Последняя сессия Ori Code в проекте: их список отдельный (oriSessions), в общий список сессий они не входят.
    func lastOriSession(in project: Project) -> Session? {
        (oriSessions ?? []).filter { project.contains($0.cwd) }.max { $0.mtime < $1.mtime }
    }

    func sessions(in project: Project, agent: LaunchSpec.Agent? = nil) -> [Session] {
        let all = index?.sessionsByProject[project.path] ?? sessions.filter { project.contains($0.cwd) }
        return agent.map { agent in all.filter { $0.kind == agent } } ?? all
    }

    /// Сохраненная сессия по id.
    func session(id: String?) -> Session? {
        guard let id else { return nil }
        if let index { return index.sessionById[id] }
        return sessions.first { $0.id == id }
    }

    /// Проект сохраненной сессии: в чьей папке она шла.
    func project(ofSession id: String) -> Project? { session(id: id).flatMap { project(containing: $0.cwd) } }

    /// Построить индексы. Боковая панель, палитра и Сессии спрашивают сессии проекта и проект пути на каждой
    /// перерисовке, а без индекса это проход по всем сессиям для каждого проекта.
    mutating func buildIndex() {
        var byProject: [String: [Session]] = [:]
        var byId: [String: Session] = [:]
        var projectOf: [String: Project] = [:]
        for session in sessions {
            if byId[session.id] == nil { byId[session.id] = session }
            for project in projects where project.contains(session.cwd) {
                byProject[project.path, default: []].append(session)
            }
            if projectOf[session.cwd] == nil, let project = Self.deepestProject(containing: session.cwd, in: projects) {
                projectOf[session.cwd] = project
            }
        }
        for project in projects where projectOf[project.path] == nil {
            projectOf[project.path] = Self.deepestProject(containing: project.path, in: projects)
        }
        index = Index(sessionsByProject: byProject, sessionById: byId, projectOfPath: projectOf)
    }

    /// Производные данные. В сравнении состояний не участвуют: они целиком следуют из сессий и проектов.
    final class Index: Decodable, Equatable {
        let sessionsByProject: [String: [Session]]
        let sessionById: [String: Session]
        let projectOfPath: [String: Project]

        init(sessionsByProject: [String: [Session]], sessionById: [String: Session], projectOfPath: [String: Project]) {
            self.sessionsByProject = sessionsByProject
            self.sessionById = sessionById
            self.projectOfPath = projectOfPath
        }

        required init(from decoder: Decoder) throws {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "index is built locally"))
        }

        static func == (a: Index, b: Index) -> Bool { true }
    }
}

struct SearchResults: Decodable {
    struct Hit: Decodable, Hashable {
        let at: Int
        let role: String
        let time: Double?
        let snippet: String
    }

    struct Result: Decodable, Hashable, Identifiable {
        let id: String
        let title: String
        let home: String
        let last: Double?
        let count: Int
        let size: Int?
        let hits: [Hit]
    }

    let query: String
    let exact: Bool
    let scanned: Int
    let results: [Result]
}

struct SessionPreview: Decodable {
    struct Message: Decodable, Hashable, Identifiable {
        let at: Int
        let role: String
        let time: Double?
        let text: String
        var id: Int { at }
    }

    let id: String?
    let title: String?
    let home: String?
    let total: Int?
    let first: Double?
    let last: Double?
    let messages: [Message]?
    let error: String?
    /// codex для треда Codex. Nil у сессий Claude Code.
    var agent: String? = nil
}

/// Открытые сессии из реестра Claude Code. Отдельно от Backend.state: статусы меняются раз в несколько секунд, пока
/// агенты работают, и с ними перерисовывалось бы все, что следит за Backend, а нужны они списку вкладок и сессий.
@MainActor
final class LiveSessions: ObservableObject {
    static let shared = LiveSessions()
    @Published private(set) var list: [AppState.Live] = []

    func set(_ fresh: [AppState.Live]) {
        if fresh != list { list = fresh }
    }
}

/// Раз в несколько секунд спрашивает agentmeister app-state и раздает результат окнам.
@MainActor
final class Backend: ObservableObject {
    @Published private(set) var state = AppState() {
        didSet { LaunchSpec.strictForNewTabs = state.proxy?.strict == true }
    }
    @Published private(set) var lastError: String?
    /// Выход proxy сменился сам, пока шли сессии. Баннер вкладки показывает это, пока его не скроют.
    @Published var exitChange: (from: String, to: String)?
    /// mihomo не отвечает два опроса подряд, пока идет вкладка через proxy. Одна неудача бывает и у живого mihomo,
    /// когда Mac занят (например, сразу после запуска приложения), и не стоит красного баннера. Без вкладок
    /// через proxy mihomo остановлен нарочно, и промахи не считаются.
    @Published var proxyDown = false
    private var proxyMisses = 0
    /// Backend приложения. Вкладка через proxy при старте просит по нему свежий app-state.
    static weak var main: Backend?
    /// Первый ответ app-state пришел (или не пришел, но попытка была). После него можно восстанавливать вкладки.
    @Published private(set) var ready = false
    private var liveTimer: Timer?
    private var fullTimer: Timer?
    private var refreshQueued = false
    private var loading = false
    private var pendingRefresh: Task<Void, Never>?
    private var switchingModes: Set<String> = []
    private var activation: NSObjectProtocol?

    /// Опрос в два темпа. Статусы открытых сессий меняются часто, а читаются дешево: это несколько маленьких
    /// файлов ~/.claude/sessions/<pid>.json, их приложение читает само раз в 2 секунды. Полный app-state
    /// (Python, проекты, сессии, proxy, режимы) идет при запуске, когда окно становится активным, раз в минуту
    /// и после смены статуса какой-то сессии: тогда ее переписка и заголовок могли измениться.
    init() {
        Self.main = self
        refresh()
        if Demo.active {
            // в демо данные не меняются, опрашивать нечего. Только для замеров статусы меняются сами
            if Demo.churn {
                liveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
                    Task { @MainActor in self?.churnDemo() }
                }
            }
            return
        }
        liveTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.pollLive() }
        }
        fullTimer = Timer.scheduledTimer(withTimeInterval: 60, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        activation = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                                                            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.refreshSoon() }
        }
    }

    /// Полный app-state через секунду. Несколько поводов подряд дают один запуск.
    func refreshSoon() {
        pendingRefresh?.cancel()
        pendingRefresh = Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self.refresh()
        }
    }

    /// Вкладка через proxy запустилась: mihomo мог быть остановлен и сейчас поднимается. Свежий app-state сразу
    /// и еще раз, когда кончаются 20 секунд, которые баннер mihomo дает вкладке на старт.
    func proxiedTabStarted() {
        refreshSoon()
        refreshLater(20)
    }

    /// refreshSoon через столько секунд. Не отменяет уже назначенный refreshSoon.
    private func refreshLater(_ seconds: Double) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            self?.refreshSoon()
        }
    }

    private var churnTick = 0

    /// --demo-churn: записи реестра для вкладок Claude, busy и waiting по очереди. Дальше тот же путь, что у pollLive:
    /// новый live, sync вкладок и полный app-state через секунду.
    private func churnDemo() {
        churnTick += 1
        let tabs = Workspace.main?.tabs.filter { $0.running && $0.spec.claudeSession } ?? []
        LiveSessions.shared.set(tabs.enumerated().map { i, tab in
            AppState.Live(sessionId: "demo-churn-\(i)", pid: tab.shellPid, cwd: tab.spec.projectPath,
                          status: (i + churnTick) % 2 == 0 ? "busy" : "waiting", name: nil, bridgeSessionId: nil)
        })
        refreshSoon()
    }

    private func pollLive() {
        Task.detached(priority: .utility) {
            let live = Self.readLive()
            await MainActor.run {
                // Remote Control тоже: кнопка панели сессии показывает, подключена ли сессия на самом деле
                let old = LiveSessions.shared.list
                let before = Dictionary(old.compactMap { r in r.sessionId.map { ($0, (r.status ?? "") + " " + (r.bridgeSessionId ?? "")) } },
                                        uniquingKeysWith: { a, _ in a })
                let after = Dictionary(live.compactMap { r in r.sessionId.map { ($0, (r.status ?? "") + " " + (r.bridgeSessionId ?? "")) } },
                                       uniquingKeysWith: { a, _ in a })
                guard before != after || old.map(\.pid) != live.map(\.pid) else { return }
                LiveSessions.shared.set(live)
                self.refreshSoon()
            }
        }
    }

    /// Открытые сессии из реестра Claude Code, у которых жив процесс. То же, что claude_live.live() в CLI.
    nonisolated static func readLive() -> [AppState.Live] {
        if Demo.active { return [] }
        let dir = (LoginEnvironment.claudeHome as NSString).appendingPathComponent("sessions")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: dir) else { return [] }
        var out: [AppState.Live] = []
        for name in names where name.hasSuffix(".json") {
            guard let data = FileManager.default.contents(atPath: (dir as NSString).appendingPathComponent(name)),
                  let record = try? JSONDecoder().decode(AppState.Live.self, from: data),
                  let pid = record.pid, pid > 0 else { continue }
            if kill(pid, 0) != 0 && errno != EPERM { continue }
            out.append(record)
        }
        return out.sorted { a, b in
            if (a.status == "waiting") != (b.status == "waiting") { return a.status == "waiting" }
            return (a.sessionId ?? "") < (b.sessionId ?? "")
        }
    }

    /// Состояние proxy прямо сейчас, а не из последнего опроса. Нужно вход в агента из мастера: mihomo поднимает
    /// сама команда входа за секунду до страницы, и страны выхода (а с ней пояса и языка) в прошлом опросе еще нет.
    func freshProxy() async -> AppState.Proxy? {
        let result = await Task.detached(priority: .userInitiated) {
            Self.run(["app-state"], timeout: Self.stateTimeout).flatMap { data in Result { try Self.decodeState(data) } }
        }.value
        guard case .success(let state) = result else { return ProxyBrowser.shared.proxy }
        ProxyBrowser.shared.proxy = state.proxy
        refresh()
        return state.proxy
    }

    func refreshProjects() {
        ProjectIcons.shared.invalidate()
        refresh()
    }

    func refresh() {
        // ответ, который уже готовится, мог начаться до изменения: после него спросим еще раз
        guard !loading else {
            refreshQueued = true
            return
        }
        loading = true
        Task.detached(priority: .utility) {
            let result = Self.run(["app-state"], timeout: Self.stateTimeout).flatMap { data in Result { try Self.decodeState(data) } }
            await MainActor.run {
                self.loading = false
                switch result {
                case .success(var state):
                    let previous = self.state.proxy
                    // в демо live нет в app-state.json, его дает churnDemo
                    if !Demo.churn { LiveSessions.shared.set(state.live) }
                    state.live = []
                    // Каждая публикация перерисовывает все, что следит за Backend. Ответ раз в минуту и после каждой
                    // смены статуса чаще всего такой же, как прошлый
                    if state != self.state { self.state = state }
                    if let k = state.sessionDefaults?.compactHintK { SessionContext.compactHint = k * 1000 }
                    let watching = Workspace.main?.tabs.contains { $0.running && $0.spec.proxied } ?? false
                    self.proxyMisses = watching && state.proxy?.running == false ? self.proxyMisses + 1 : 0
                    if self.proxyDown != (self.proxyMisses >= 2) { self.proxyDown = self.proxyMisses >= 2 }
                    // первый промах проверяем через 10 секунд, а не через минуту: настоящий сбой виден сразу
                    if self.proxyMisses == 1 { self.refreshLater(10) }
                    if let from = previous?.exit, let to = self.state.proxy?.exit, from != to,
                       previous?.running == true, self.state.proxy?.running == true {
                        self.exitChange = (from, to)
                    }
                    if self.lastError != nil { self.lastError = nil }
                    // исполнитель поднимается: через пару секунд он уже слушает, баннер "запускается" уйдет
                    if state.hostRun?.isStarting == true { self.refreshLater(2) }
                    ProxyBrowser.shared.port = self.state.proxy?.port ?? 17890
                    ProxyBrowser.shared.lang = self.state.lang
                    ProxyBrowser.shared.proxy = self.state.proxy
                    EventSounds.move(self)
                case .failure(let error):
                    let text = error is DecodingError ? "app-state: \(error.localizedDescription)" : error.localizedDescription
                    if self.lastError != text { self.lastError = text }
                }
                if !self.ready { self.ready = true }
                if self.refreshQueued {
                    self.refreshQueued = false
                    self.refresh()
                }
            }
        }
    }

    /// Ответ app-state в том виде, в каком его видят окна: треды Codex в общем списке, домашняя папка среди
    /// проектов, индексы построены. Идет вне главного потока.
    nonisolated static func decodeState(_ data: Data) throws -> AppState {
        var state = try JSONDecoder().decode(AppState.self, from: data)
        if let codex = state.codexSessions, !codex.isEmpty {
            // один список на все окна, новые первыми, как у Claude Code
            state.sessions = (state.sessions + codex).sorted { $0.mtime > $1.mtime }
        }
        // домашняя папка первой, как в меню CLI. В боковой панели она встает после проектов с вкладками
        let home = NSHomeDirectory()
        if !state.projects.contains(where: { $0.path == home }) {
            state.projects.insert(AppState.Project(name: L(state.lang).t("Домашняя папка", "Home"), path: home), at: 0)
        }
        state.buildIndex()
        return state
    }

    /// Переключить режим так же, как это делает меню: agentmeister <режим> on|off. Отказ виден окном: плитка после него
    /// остается как была. Пока команда идет, второй клик не нужен: у lid в это время открыто окно пароля.
    func setMode(_ name: String, on: Bool) {
        guard switchingModes.insert(name).inserted else { return }
        Task {
            _ = await perform(Self.modeCommand(name, on: on))
            switchingModes.remove(name)
        }
    }

    /// lid без правила sudoers спрашивает пароль, а терминала у приложения нет: пусть спросит окно macOS.
    nonisolated static func modeCommand(_ name: String, on: Bool) -> [String] {
        [name, on ? "on" : "off"] + (name == "lid" && on ? ["--gui"] : [])
    }

    /// Поиск по всем сессиям: agentmeister app-state search.
    func search(_ query: String) async -> SearchResults? {
        await Self.json(["app-state", "search", query])
    }

    /// Последние сообщения сессии для превью: agentmeister app-state read.
    func read(_ id: String, all: Bool = false) async -> SessionPreview? {
        await Self.json(["app-state", "read", id] + (all ? ["--all"] : []))
    }

    /// Команда agentmeister без JSON, например sessions rm <id> -y. После нее состояние перечитывается.
    /// Отказ показывается окном с текстом команды. quiet: вызывающий сообщает о нем сам.
    func perform(_ args: [String], quiet: Bool = false) async -> Bool {
        let result = await Task.detached(priority: .userInitiated) { Self.runForText(args) }.value
        refresh()
        if !result.ok && !quiet { refused(result.text) }
        return result.ok
    }

    func refused(_ text: String) {
        let l = L(state.lang), alert = NSAlert()
        alert.messageText = l.t("Не получилось", "That didn't work")
        // в ошибке важен конец вывода
        alert.informativeText = text.isEmpty ? l.t("Команда не объяснила почему.", "The command didn't say why.") : DoctorPane.tail(text, lines: 12)
        // без окна (приложение в строке меню, команда из панели) отдельным окном, иначе ошибка пропала бы молча
        guard let window = NSApp.keyWindow ?? NSApp.mainWindow else {
            NSApp.activate()
            Question.later { alert.runModal() }
            return
        }
        alert.beginSheetModal(for: window)
    }

    /// Отмена задачи снимает и процесс agentmeister: поиск по мере набора отменяет прошлый запрос, а без этого
    /// брошенные поиски по всем перепискам шли бы параллельно до конца.
    nonisolated static func json<T: Decodable>(_ args: [String]) async -> T? {
        let handle = RunHandle()
        return await withTaskCancellationHandler {
            await Task.detached(priority: .userInitiated) {
                guard case .success(let data) = run(args, handle: handle) else { return nil }
                return try? JSONDecoder().decode(T.self, from: data)
            }.value
        } onCancel: {
            handle.cancel()
        }
    }

    /// Процесс, который можно снять из другого потока. cancel до запуска не дает ему стартовать.
    final class RunHandle: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var cancelled = false

        /// Запомнить процесс. False, если отмена пришла раньше и запускать не нужно.
        func attach(_ task: Process) -> Bool {
            lock.lock()
            defer { lock.unlock() }
            process = task
            return !cancelled
        }

        var isCancelled: Bool {
            lock.lock()
            defer { lock.unlock() }
            return cancelled
        }

        func cancel() {
            lock.lock()
            cancelled = true
            let task = process
            lock.unlock()
            if let task, task.isRunning { task.terminate() }
        }
    }

    /// Исполнитель host-run в фоне, как (agentmeister host-run serve &) в обычном терминале.
    static func startHostRunner() {
        guard !Demo.active, LoginEnvironment.found else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: LoginEnvironment.agentmeister)
        task.arguments = ["host-run", "serve"]
        task.environment = LoginEnvironment.shared
        task.standardInput = FileHandle.nullDevice
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try? task.run()
    }

    /// Команда agentmeister ради результата для человека: удалось ли и что она напечатала (stdout и stderr вместе,
    /// без цветов). Для действий, у которых вывод в терминале не нужен, а ошибку показать надо.
    nonisolated static func runForText(_ args: [String]) -> (ok: Bool, text: String) {
        if Demo.active { return (true, "") }
        guard LoginEnvironment.found else { return (false, "agentmeister isn't in PATH") }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: LoginEnvironment.agentmeister)
        task.arguments = args
        task.environment = LoginEnvironment.shared
        return text(of: task)
    }

    nonisolated private static func text(of task: Process, input: String? = nil) -> (ok: Bool, text: String) {
        do {
            let out = try Subprocess.start(task, merge: true, input: input.map { Data(($0 + "\n").utf8) }).finish()
            let text = out.text.replacingOccurrences(of: "\u{1b}\\[[0-9;]*m", with: "", options: .regularExpression)
            return (out.status == 0, text.trimmingCharacters(in: .whitespacesAndNewlines))
        } catch {
            return (false, error.localizedDescription)
        }
    }

    /// Команда agentmeister с текстом на stdin, для секретов: в аргументах их видно в ps.
    nonisolated static func runWithInput(_ args: [String], input: String) -> (ok: Bool, text: String) {
        if Demo.active { return (true, "") }
        guard LoginEnvironment.found else { return (false, "agentmeister isn't in PATH") }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: LoginEnvironment.agentmeister)
        task.arguments = args
        task.environment = LoginEnvironment.shared
        return text(of: task, input: input)
    }

    /// Сколько ждать app-state. Обычно это секунда-две; дольше минуты он идет, только если на чем-то завис, и тогда
    /// окно показывает ошибку и спрашивает снова, а не остается без проектов и сессий.
    nonisolated static let stateTimeout: TimeInterval = 60

    /// timeout nil: команда идет, сколько ей нужно. anyStatus: вывод нужен и у неудачной команды, причина в нем.
    nonisolated static func run(_ args: [String], handle: RunHandle? = nil, timeout: TimeInterval? = nil,
                                anyStatus: Bool = false) -> Result<Data, Error> {
        if Demo.active { return Demo.response(args) }  // демо для скриншотов: готовые ответы, ничего не запускается
        guard LoginEnvironment.found else {
            return .failure(NSError(domain: "agentmeister", code: 127, userInfo: [NSLocalizedDescriptionKey:
                "agentmeister isn't in PATH. Install it (./install.sh) or check PATH in ~/.zshrc."]))
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: LoginEnvironment.agentmeister)
        task.arguments = args
        task.environment = LoginEnvironment.shared
        if let handle, !handle.attach(task) { return .failure(CancellationError()) }
        do {
            let running = try Subprocess.start(task)
            // отмена могла прийти между attach и start, пока процесс еще не шел
            if handle?.isCancelled == true { task.terminate() }
            let out = running.finish(timeout: timeout)
            if out.status != 0, !anyStatus || out.timedOut || out.data.isEmpty {
                let why = out.timedOut ? "didn't answer in \(Int(timeout ?? 0)) s" : "exited with code \(out.status)"
                return .failure(NSError(domain: "agentmeister", code: Int(out.status),
                                        userInfo: [NSLocalizedDescriptionKey: "agentmeister \(args.joined(separator: " ")) \(why)"]))
            }
            return .success(out.data)
        } catch {
            return .failure(error)
        }
    }
}

/// Для кого маршрут по умолчанию: агенты, терминал и браузер приложения. Значения как у proxy remember --agent.
enum RouteTarget: String, CaseIterable, Identifiable {
    case claude, codex, agy, ori, terminal, browser
    var id: String { rawValue }

    init(_ agent: LaunchSpec.Agent) {
        switch agent {
        case .claude: self = .claude
        case .codex: self = .codex
        case .agy: self = .agy
        case .ori: self = .ori
        }
    }

    func title(_ l: L) -> String {
        switch self {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .agy: return "Antigravity"
        case .ori: return "Ori Code"
        case .terminal: return l.t("Терминал", "Terminal")
        case .browser: return l.t("Браузер", "Browser")
        }
    }
}
