import AppKit
import SwiftUI

/// Где открыть ссылку, по которой кликнули во вкладке через proxy. ask показывает диалог LinkPlaceSheet.
enum LinkPlace: String, CaseIterable {
    case ask, builtin, chrome, system
}

/// Chrome с отдельным профилем в ~/Library/Application Support/Agentmeister/Browser. С proxyPort он идет через mihomo (--proxy-server), без него
/// напрямую. Флаги Chrome берет только при первом запуске профиля, поэтому у маршрутов профили разные.
/// 127.0.0.1 Chrome и с proxy открывает напрямую, туда агент принимает ответ входа.
@MainActor
enum ChromeProfile {
    /// Браузеры на Chromium, которые понимают --user-data-dir и --proxy-server. Arc эти флаги не берет.
    static let known: [(id: String, name: String)] = [
        ("com.google.Chrome", "Chrome"), ("com.brave.Browser", "Brave"), ("com.microsoft.edgemac", "Edge"),
        ("com.vivaldi.Vivaldi", "Vivaldi"), ("org.chromium.Chromium", "Chromium"), ("ru.yandex.desktop.yandex-browser", "Yandex"),
    ]
    /// Выбор в Настройках > Браузер, по умолчанию первый установленный из known.
    static let key = "chromium.bundle"

    /// Установленные браузеры. Панель Proxy и поле адреса спрашивают это на каждой перерисовке, а это запрос к
    /// LaunchServices на каждый браузер из known: ответ держим 10 секунд.
    static var installed: [(id: String, name: String)] {
        if let cached = installedCache, Date().timeIntervalSince(cached.at) < 10 { return cached.list }
        let list = known.filter { NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0.id) != nil }
        installedCache = (Date(), list)
        return list
    }

    private static var installedCache: (at: Date, list: [(id: String, name: String)])?

    static var chosen: (id: String, name: String)? {
        let list = installed
        let saved = UserDefaults.standard.string(forKey: key)
        return list.first { $0.id == saved } ?? list.first
    }

    /// Путь к выбранному Chrome. Раздел Proxy спрашивает его по несколько раз за рендер, а запрос к LaunchServices
    /// не бесплатный: ответ помнится на выбранный браузер 30 секунд.
    private static var appCache: (id: String, at: Date, url: URL?)?

    static var app: URL? {
        guard let id = chosen?.id else { return nil }
        if let cache = appCache, cache.id == id, Date().timeIntervalSince(cache.at) < 30 { return cache.url }
        let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: id)
        appCache = (id, Date(), url)
        return url
    }
    static var name: String { chosen?.name ?? "Chrome" }

    /// Профили хранят входы на сайты, поэтому лежат в Application Support, а не в ~/.cache: кеш чистят программы
    /// уборки, и вместе с ним пропадали входы в Google и другие сайты.
    static var root: String {
        (NSHomeDirectory() as NSString).appendingPathComponent("Library/Application Support/Agentmeister/Browser")
    }

    /// Профиль маршрута, один для ссылок, окна браузера и входа в агента. У маршрутов профили разные: proxy Chrome
    /// берет только при запуске профиля.
    nonisolated static func profile(_ route: BrowserRoute) -> String {
        route == .direct ? "chrome-links-direct" : "chrome-links-proxy" + (route.via.map { "-" + $0 } ?? "")
    }

    /// Папка профиля: у Chrome прежние имена, у других браузеров свои, их профили между собой несовместимы.
    static func dir(_ profile: String) -> String {
        let suffix = (chosen?.id ?? "com.google.Chrome") == "com.google.Chrome" ? "" : "-" + name.lowercased()
        let folder = profile + suffix
        let path = (root as NSString).appendingPathComponent(folder)
        return moveFromCache(folder, to: path) ?? path
    }

    /// Профиль из прежнего места в кеше (~/.cache/agentmeister/app, до переименования ~/.cache/mnrh/app) переезжает
    /// в root при первом открытии. Пока его держит запущенный браузер (SingletonLock в папке), он остается на месте
    /// и открывается оттуда: переносить папку из-под работающего Chrome нельзя. Nil значит брать новое место.
    static func moveFromCache(_ folder: String, to path: String, home: String = NSHomeDirectory(),
                              cache: String = AppDirs.cache) -> String? {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: path) else { return nil }
        let old = [(cache as NSString).appendingPathComponent("app/" + folder),
                   (home as NSString).appendingPathComponent(".cache/mnrh/app/" + folder)]
        guard let from = old.first(where: { fm.fileExists(atPath: $0) }) else { return nil }
        // SingletonLock это ссылка в никуда, fileExists по ней false
        if (try? fm.destinationOfSymbolicLink(atPath: (from as NSString).appendingPathComponent("SingletonLock"))) != nil {
            return from
        }
        do {
            try fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
            try fm.moveItem(atPath: from, toPath: path)
            return nil
        } catch {
            return from
        }
    }

    /// С чем профиль запущен: Chrome берет proxy, пояс и язык только при старте процесса профиля.
    struct Launch: Codable, Equatable {
        var proxyPort: Int?
        var zone: String?
        var language: String?
        /// Процесс запущен с ключом WebRTC, который понимает Chrome 159. В записи прежних версий его нет: такой
        /// профиль надо перезапустить, иначе WebRTC в нем так и идет мимо proxy.
        var webRTC: Bool? = nil

        var isPlain: Bool { proxyPort == nil && zone == nil && language == nil }

        /// С чем профиль надо запускать сейчас.
        static func wanted(proxyPort: Int?, identity: BrowserIdentity) -> Launch {
            Launch(proxyPort: proxyPort, zone: identity.zone, language: identity.language,
                   webRTC: proxyPort == nil ? nil : true)
        }

        var proxyArguments: [String] {
            guard let proxyPort else { return [] }
            // WebRTC иначе шлет UDP напрямую, мимо proxy, и сайт видит настоящий IP. Chrome 159 читает ключ без
            // force-, браузеры на Chromium постарше с ним. Незнакомый ключ они пропускают молча
            return ["--proxy-server=http://127.0.0.1:\(proxyPort)",
                    "--webrtc-ip-handling-policy=disable_non_proxied_udp",
                    "--force-webrtc-ip-handling-policy=disable_non_proxied_udp"]
        }
    }

    /// Файл в папке профиля, куда пишется Launch при каждом запуске процесса профиля.
    static func stampPath(_ dir: String) -> String { (dir as NSString).appendingPathComponent("agentmeister-launch.json") }

    /// pid работающего процесса профиля: SingletonLock в папке ссылается на "<хост>-<pid>". Nil, если профиль
    /// не запущен.
    nonisolated static func runningPid(_ dir: String) -> pid_t? {
        guard let target = try? FileManager.default.destinationOfSymbolicLink(
                atPath: (dir as NSString).appendingPathComponent("SingletonLock")),
              let last = target.split(separator: "-").last, let pid = pid_t(last), pid > 0, kill(pid, 0) == 0
        else { return nil }
        return pid
    }

    /// Запущенный профиль надо перезапустить: он стартовал с другим proxy, поясом или языком. Профиль, запущенный
    /// до этой версии (записи нет), подозрителен, только если теперь ему нужен proxy, пояс или язык.
    static func stale(had: Launch?, want: Launch) -> Bool {
        guard let had else { return !want.isPlain }
        return had != want
    }

    /// Без Chrome ссылка уходит браузеру системы. Без ссылки профиль открывается с новой вкладкой.
    /// identity: пояс и язык страны выхода. Chrome берет пояс из TZ своего процесса, язык страниц из --accept-lang,
    /// поэтому подмена полная, и в Web Workers тоже. Язык интерфейса Chrome остается системным. Как и --proxy-server, это действует только на
    /// новый процесс профиля: если профиль уже запущен с другими настройками, приложение спрашивает, перезапустить ли
    /// его, иначе ссылка ушла бы в Chrome со старым proxy, поясом и языком.
    /// clean: окно инкогнито того же профиля, без сохраненных входов.
    static func open(_ link: URL?, profile: String, proxyPort: Int?, via: String? = nil,
                     identity: BrowserIdentity = BrowserIdentity(), clean: Bool = false) {
        guard let app else {
            if let link { NSWorkspace.shared.open(link) }
            return
        }
        let path = dir(profile)
        vias[path] = via
        // профиль через proxy держит mihomo, пока запущен: без сессий иначе ходить было бы не через что
        if proxyPort != nil, !holding.contains(path) {
            holding.insert(path)
            let ticket = ProxyHold.shared.acquire(via: via, done: { problem in
                if let problem {
                    drop(path)
                    let alert = NSAlert()
                    alert.messageText = L(ProxyBrowser.shared.lang).t("Proxy не поднялся", "The proxy didn't start")
                    alert.informativeText = problem
                    Question.later { alert.runModal() }
                    return
                }
                watch(path)
                // без сессий страна выхода стала известна только сейчас: пояс и язык берем свежие
                let fresh = BrowserIdentity.of(BrowserRoute(via: via), ProxyBrowser.shared.proxy)
                launchChecked(app, link: link, path: path, proxyPort: proxyPort, identity: fresh.isEmpty ? identity : fresh, clean: clean)
            }, lost: { _ in
                // держатель умер (mihomo не прошел проверку страны): следующая ссылка возьмет маршрут заново
                drop(path)
            })
            if let ticket, holding.contains(path) { tickets[path] = ticket }
            return
        }
        launchChecked(app, link: link, path: path, proxyPort: proxyPort, identity: identity, clean: clean)
    }

    /// Профили, которые сейчас держат mihomo, и их билеты.
    private static var holding: Set<String> = []
    private static var tickets: [String: ProxyHold.Ticket] = [:]
    /// Подписка профиля: если браузер не примет ключи, страница откроется в окне Agentmeister тем же маршрутом.
    private static var vias: [String: String] = [:]
    /// Часы проверки процесса профиля: у профиля одни, новые заменяют прежние.
    private static var watchers: [String: Timer] = [:]
    /// Когда профиль последний раз запускали или перезапускали: в этот промежуток процесса может не быть.
    private static var touched: [String: Date] = [:]

    private static func drop(_ path: String) {
        watchers.removeValue(forKey: path)?.invalidate()
        holding.remove(path)
        ProxyHold.shared.release(tickets.removeValue(forKey: path))
    }

    /// Отпустить mihomo, когда процесс профиля закрылся. Пока профиль не успел стартовать (до минуты) или
    /// перезапускается, ждем его.
    private static func watch(_ path: String) {
        let started = Date()
        var seen = false
        watchers[path]?.invalidate()
        let timer = Timer(timeInterval: 10, repeats: true) { _ in
            MainActor.assumeIsolated {
                if runningPid(path) != nil {
                    seen = true
                } else if Date().timeIntervalSince(touched[path] ?? .distantPast) < 30 {
                    return  // перезапуск профиля: старый процесс вышел, новый еще не поставил SingletonLock
                } else if seen || Date().timeIntervalSince(started) > 60 {
                    drop(path)
                }
            }
        }
        timer.tolerance = 2
        RunLoop.main.add(timer, forMode: .common)
        watchers[path] = timer
    }

    /// Открыть профиль: если он уже запущен с другими proxy, поясом или языком, сначала спросить про перезапуск.
    private static func launchChecked(_ app: URL, link: URL?, path: String, proxyPort: Int?, identity: BrowserIdentity,
                                      clean: Bool) {
        let want = Launch.wanted(proxyPort: proxyPort, identity: identity)
        func outdated() -> (pid: pid_t, had: Launch?)? {
            guard let pid = runningPid(path) else { return nil }
            let had = (try? Data(contentsOf: URL(fileURLWithPath: stampPath(path)))).flatMap { try? JSONDecoder().decode(Launch.self, from: $0) }
            return stale(had: had, want: want) ? (pid, had) : nil
        }
        guard outdated() != nil else {
            launch(app, link: link, dir: path, want: want, identity: identity, clean: clean)
            return
        }
        // ссылку мог открыть агент, пока у Mac никого нет: вопрос не должен останавливать остальное
        Question.later {
            // пока ссылка ждала прежнего вопроса, профиль уже могли перезапустить
            guard let (pid, had) = outdated() else {
                launch(app, link: link, dir: path, want: want, identity: identity, clean: clean)
                return
            }
            askRestart(app, link: link, path: path, pid: pid, had: had, want: want, identity: identity, clean: clean)
        }
    }

    private static func askRestart(_ app: URL, link: URL?, path: String, pid: pid_t, had: Launch?, want: Launch,
                                   identity: BrowserIdentity, clean: Bool) {
        let l = L(ProxyBrowser.shared.lang)
        let alert = NSAlert()
        alert.messageText = l.t("Профиль \(name) запущен с прежними настройками", "The \(name) profile is running with old settings")
        alert.informativeText = l.t(
            "Chrome берет proxy, часовой пояс и язык только при запуске профиля. Пока он не перезапущен, сайты видят то, с чем он стартовал\(had == nil ? ", например пояс Mac" : ""). Нужно: \(describe(want, l)).",
            "Chrome takes the proxy, time zone and language only when the profile starts. Until it restarts, sites see what it started with\(had == nil ? ", such as the Mac's time zone" : ""). Needed: \(describe(want, l)).")
        alert.addButton(withTitle: l.t("Перезапустить профиль", "Restart the profile"))
        alert.addButton(withTitle: l.t("Открыть как есть", "Open as is"))
        alert.addButton(withTitle: l.cancel)
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            touched[path] = Date()
            NSRunningApplication(processIdentifier: pid)?.terminate()
            waitForExit(pid, dir: path, deadline: Date().addingTimeInterval(10)) {
                launch(app, link: link, dir: path, want: want, identity: identity, clean: clean)
            }
        case .alertSecondButtonReturn:
            launch(app, link: link, dir: path, want: want, identity: identity, clean: clean)
        default:
            return
        }
    }

    private static func describe(_ want: Launch, _ l: L) -> String {
        var parts = [want.proxyPort.map { "proxy 127.0.0.1:\($0)" } ?? l.t("напрямую", "direct")]
        if let zone = want.zone { parts.append(zone) }
        if let language = want.language { parts.append(language) }
        if want.webRTC == true { parts.append(l.t("WebRTC только через proxy", "WebRTC only through the proxy")) }
        return parts.joined(separator: ", ")
    }

    /// Дождаться выхода процесса профиля (Chrome закрывает окна и снимает SingletonLock), потом then.
    private static func waitForExit(_ pid: pid_t, dir: String, deadline: Date, then: @escaping @MainActor () -> Void) {
        if kill(pid, 0) != 0 || runningPid(dir) == nil || Date() > deadline {
            then()
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            MainActor.assumeIsolated { waitForExit(pid, dir: dir, deadline: deadline, then: then) }
        }
    }

    /// Закрыть профиль, если он открыт. false: процесс не наш браузер или за 10 секунд не вышел.
    static func close(_ dir: String) async -> Bool {
        guard let pid = runningPid(dir) else { return true }
        // замок мог остаться от упавшего браузера, а его pid достаться другой программе
        guard let running = NSRunningApplication(processIdentifier: pid), known.contains(where: { $0.id == running.bundleIdentifier }) else { return false }
        running.terminate()
        await withCheckedContinuation { done in waitForExit(pid, dir: dir, deadline: Date().addingTimeInterval(10)) { done.resume() } }
        return runningPid(dir) == nil
    }

    /// Запустить профиль. Новый процесс через proxy сначала проверяется: принял ли браузер этой версии ключи.
    /// Проверенная версия отвечает из записи, работающий профиль ключей уже не возьмет, его не проверяем.
    private static func launch(_ app: URL, link: URL?, dir path: String, want: Launch, identity: BrowserIdentity,
                               clean: Bool) {
        guard want.proxyPort != nil, runningPid(path) == nil else {
            start(app, link: link, dir: path, want: want, identity: identity, clean: clean)
            return
        }
        touched[path] = Date()
        let args = BrowserCheck.command(app: app.path, profile: path, switches: switches(want, identity))
        Task {
            let check: BrowserCheck? = await Backend.json(args)
            guard let stop = BrowserCheck.stop(check) else {
                start(app, link: link, dir: path, want: want, identity: identity, clean: clean)
                return
            }
            Question.later { ask(stop) }
        }

        func ask(_ stop: BrowserCheck.Stop) {
            let l = L(ProxyBrowser.shared.lang)
            let alert = NSAlert()
            alert.messageText = stop.title(name, l)
            alert.informativeText = stop.text(l)
            alert.addButton(withTitle: l.t("Открыть в окне Agentmeister", "Open in the Agentmeister window"))
            alert.addButton(withTitle: l.cancel)
            if stop.canOpenAsIs { alert.addButton(withTitle: l.t("Открыть профиль как есть", "Open the profile as is")) }
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                ProxyBrowser.shared.open(link, port: want.proxyPort, via: vias[path], offered: true)
            case .alertThirdButtonReturn:
                start(app, link: link, dir: path, want: want, identity: identity, clean: clean)
            default:
                return
            }
        }
    }

    /// Ключи, от которых зависит, что увидит сайт.
    private static func switches(_ want: Launch, _ identity: BrowserIdentity) -> [String] {
        // --accept-lang задает и Accept-Language, и navigator.language(s). --lang на macOS Chrome не берет, а
        // -AppleLanguages он принимает за адрес и открывает вкладку "(en-us)"
        want.proxyArguments + (identity.languageList.map { ["--accept-lang=" + $0] } ?? [])
    }

    private static func start(_ app: URL, link: URL?, dir path: String, want: Launch, identity: BrowserIdentity,
                              clean: Bool) {
        let fresh = runningPid(path) == nil
        touched[path] = Date()
        var args = ["--user-data-dir=" + path,
                    "--no-first-run", "--no-default-browser-check"]
        args += switches(want, identity)
        if clean { args.append(chosen?.id == "com.microsoft.edgemac" ? "--inprivate" : "--incognito") }
        if let link { args.append(link.absoluteString) }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = args
        if let zone = identity.zone { config.environment = ["TZ": zone] }
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: app, configuration: config) { _, _ in }
        // запись только о новом процессе: ссылка в уже запущенный профиль его настроек не меняет
        if fresh, let data = try? JSONEncoder().encode(want) {
            try? FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
            try? data.write(to: URL(fileURLWithPath: stampPath(path)))
        }
    }
}

@MainActor
enum LinkOpener {
    /// Ссылка, по которой кликнули: по правилу ее сайта, а без него туда, куда идут все ссылки.
    static func click(_ url: URL, window: NSWindow?, port: Int? = nil, via: String? = nil) {
        open(url, place: SiteRules.saved.place(for: url) ?? BrowserSettings.linkPlace, window: window, port: port, via: via)
    }

    /// Открыть ссылку из вкладки через proxy там, где выбрано. ask спрашивает в листе поверх окна вкладки.
    /// port и via: порт mihomo и подписка вкладки. Без подписки (сессия на каскаде) подписка браузера.
    static func open(_ url: URL, place: LinkPlace, window: NSWindow?, port: Int? = nil, via: String? = nil) {
        let proxy = ProxyBrowser.shared.proxy
        let route = BrowserRoute(via: via).page(proxy), via = route.via
        let port = route == .cascade ? port : route.port(proxy) ?? port
        switch place {
        // лист открывается после клика, а не внутри mouseUp терминала: модальный лист посреди обработки события
        // ронял AppKit на пересчете constraints
        case .ask: DispatchQueue.main.async { ask(url, window: window, port: port, via: via) }
        case .builtin: ProxyBrowser.shared.open(url, port: port, via: via)
        // Chrome запомнили, а потом удалили: спросить заново, Chrome в вопросе уже не будет
        case .chrome where ChromeProfile.app == nil: DispatchQueue.main.async { ask(url, window: window, port: port, via: via) }
        // у каждой подписки свой профиль Chrome: --proxy-server Chrome берет только при первом запуске профиля
        case .chrome: ChromeProfile.open(url, profile: ChromeProfile.profile(route),
                                         proxyPort: port ?? ProxyBrowser.shared.port, via: via,
                                         identity: BrowserIdentity.of(route, proxy))
        case .system: NSWorkspace.shared.open(url)
        }
    }

    /// Открытые вопросы. Лист держит окно-родитель, отдельное окно держим сами, пока его не закрыли.
    private static var asking: [NSPanel] = []

    private static func ask(_ url: URL, window: NSWindow?, port: Int?, via: String?) {
        // без fullSizeContentView: у листа safe area менялась на ходу, и AppKit падал на бесконечном пересчете
        // constraints
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 480, height: 300),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.isReleasedWhenClosed = false
        panel.titleVisibility = .hidden
        let close = { [weak panel] in
            guard let panel else { return }
            if let parent = panel.sheetParent { parent.endSheet(panel) } else { panel.close() }
            asking.removeAll { $0 === panel }
        }
        let host = NSHostingView(rootView: LinkPlaceSheet(url: url, l: L(ProxyBrowser.shared.lang)) { place, remember in
            close()
            guard let place else { return }
            switch remember {
            case .no: break
            case .all: UserDefaults.standard.set(place.rawValue, forKey: BrowserSettings.linkPlaceKey)
            case .site(let site):
                var rules = SiteRules.saved
                rules.set(site, place)
                UserDefaults.standard.set(rules.text, forKey: SiteRules.key)
            }
            open(url, place: place, window: nil, port: port, via: via)
        })
        // размер считается один раз: лист, который сам меняет размер окна во время layout, роняет приложение
        let size = host.fittingSize
        host.sizingOptions = []
        panel.setContentSize(NSSize(width: 480, height: max(size.height, 240)))
        panel.contentView = host
        asking.append(panel)
        // на окне уже висит лист (переименование, вход): тогда отдельным окном по центру
        if let window, window.attachedSheet == nil {
            window.beginSheet(panel)
        } else {
            panel.center()
            panel.makeKeyAndOrderFront(nil)
            NSApp.activate()
        }
    }
}

/// Лист "Где открыть ссылку": те же места, что в диалоге входа, и "Запомнить выбор". Запомненное место меняется
/// в Настройки, раздел «Браузер», там же можно вернуть вопрос.
struct LinkPlaceSheet: View {
    let url: URL
    let l: L
    /// Запомнить ли место: нет, для всех ссылок или только для этого сайта.
    enum Remember: Equatable { case no, all, site(String) }
    /// nil значит отмену. Второй аргумент говорит, запомнить ли место.
    let done: (LinkPlace?, Remember) -> Void
    @State private var place: LinkPlace = .builtin
    @State private var remember = Remember.no

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(l.t("Где открыть ссылку", "Where to open the link")).font(.system(size: 17, weight: .semibold))
                Text(url.absoluteString)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Ink.label)
                    .lineLimit(2)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            VStack(spacing: 6) {
                row(.builtin, l.t("Окно Agentmeister", "Agentmeister window"),
                    l.t("через тот же proxy, что и агенты", "through the same proxy as the agents"))
                if ChromeProfile.app != nil {
                    row(.chrome, l.t("Отдельный профиль \(ChromeProfile.name)", "Separate \(ChromeProfile.name) profile"),
                        l.t("через proxy, свои cookie", "through the proxy, own cookies"))
                }
                row(.system, l.t("Браузер по умолчанию", "Default browser"),
                    l.t("по сети системы, мимо proxy", "over the system network, bypassing the proxy"))
            }
            .accessibilityElement(children: .contain)
            .accessibilityLabel(l.t("Где открыть ссылку", "Where to open the link"))
            VStack(alignment: .leading, spacing: 4) {
                // отмечен один из двух: место либо для сайта, либо для всех
                if let site = SiteRules.site(url.absoluteString) {
                    Toggle(l.t("Запомнить для \(site)", "Remember for \(site)"), isOn: on(.site(site)))
                        .toggleStyle(.checkbox).lineLimit(1).truncationMode(.middle)
                }
                Toggle(l.t("Запомнить для всех ссылок", "Remember for all links"), isOn: on(.all))
                    .toggleStyle(.checkbox)
                Text(l.t("Поменять можно в настройках, раздел «Браузер»", "You can change it in Settings > Browser"))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            HStack(spacing: 8) {
                Spacer()
                PillButton(title: l.t("Отмена", "Cancel")) { done(nil, .no) }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Открыть", "Open"), prominent: true) { done(place, remember) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
        .foregroundStyle(Ink.text)
    }

    private func on(_ value: Remember) -> Binding<Bool> {
        Binding(get: { remember == value }, set: { remember = $0 ? value : .no })
    }

    private func row(_ value: LinkPlace, _ title: String, _ desc: String) -> some View {
        OptionRow(on: place == value, title: title, desc: desc, compact: true) { place = value }
    }
}
