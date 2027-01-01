import AppKit
import Combine
import CryptoKit
import Network
import SwiftUI
import WebKit

/// Встроенный браузер, который ходит в сеть через тот же mihomo, что и сессии через proxy. В него попадают страницы,
/// которые открывает сам агент (вход, OAuth для MCP): вкладкам через proxy приложение ставит BROWSER на свой
/// помощник, а помощник передает ссылку сюда через agentmeister://browse. Без mihomo браузер ничего не грузит,
/// напрямую страница не пойдет.
@MainActor
final class ProxyBrowser {
    static let shared = ProxyBrowser()

    /// Порт mihomo и язык из app-state. Обновляет Backend при каждом ответе.
    var port = 17890
    var lang = "en"
    /// Состояние proxy из app-state: подписки, порты и выходы для меню маршрута и стартовой страницы.
    var proxy: AppState.Proxy?

    /// Окно на каждый порт mihomo: страница из вкладки только через home идет через порт home и в своем окне,
    /// чтобы следующая страница каскада не переключила ее на другой выход.
    private var windows: [WindowKey: (window: NSWindow, tabs: BrowserTabs, watch: [AnyCancellable])] = [:]

    private enum WindowKey: Hashable { case port(Int), mac(String) }

    /// Перехват страниц для диалога входа: пока он ждет страницу входа, он забирает ее себе и открывает там,
    /// где выбрано (в своем окне, в Chrome или в браузере системы). true значит, что ссылка взята.
    private var intercept: (@MainActor (URL) -> Bool)?
    /// Чей перехват стоит сейчас. Диалогов входа может быть два, и закрытый не снимает перехват открытого.
    private var interceptOwner: UUID?

    /// Поставить перехват диалога owner. Перехват другого диалога он заменяет: страницу ждет последний начатый вход.
    func setIntercept(owner: UUID, _ handler: @escaping @MainActor (URL) -> Bool) {
        intercept = handler
        interceptOwner = owner
    }

    /// Снять перехват, если он все еще этого диалога.
    func clearIntercept(owner: UUID) {
        guard interceptOwner == owner else { return }
        intercept = nil
        interceptOwner = nil
    }

    /// Отдать ссылку диалогу входа, если он ее ждет.
    func offer(_ url: URL) -> Bool { intercept?(url) ?? false }

    /// Отдельное постоянное хранилище: куки входа живут между запусками и не смешиваются с другими WKWebView.
    private static let storeId = UUID(uuidString: "5E3C1B2A-7D4F-4C61-9B0E-A6E1D2F3C4B5")!

    /// Хранилище окна подписки: у каждой свои куки, сайт не связывает выходы разных подписок.
    static func storeId(for subscription: String) -> UUID {
        var bytes = Array(Insecure.MD5.hash(data: Data(("agentmeister-browser-" + subscription).utf8)))
        bytes[6] = (bytes[6] & 0x0F) | 0x30
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return NSUUID(uuidBytes: bytes) as UUID
    }

    /// Хранилище кук маршрута, общее у окна браузера и входа в агента. clean и напрямую без сохраненных входов:
    /// постоянные куки получены через proxy, мимо него им нельзя.
    static func store(_ route: BrowserRoute, clean: Bool = false) -> WKWebsiteDataStore {
        if clean || route == .direct { return .nonPersistent() }
        return WKWebsiteDataStore(forIdentifier: route.via.map(storeId(for:)) ?? storeId)
    }

    /// Хранилища окон на диске: чьи они и открыто ли окно. Имя в UUID захеширован, поэтому прежние окна узнаем по
    /// запомненным рамкам: AppKit держит их в настройках под именем окна.
    func stores(_ subscriptions: [String]) -> [SignIns] {
        let bundle = Bundle.main.bundleIdentifier ?? "com.agentmeister.app"
        let folder = (NSHomeDirectory() as NSString).appendingPathComponent("Library/WebKit/\(bundle)/WebsiteDataStore")
        let frame = "NSWindow Frame ProxyBrowser-"
        let seen = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasPrefix(frame) }.map { String($0.dropFirst(frame.count)) }
        return Self.stores(folder, subscriptions: subscriptions, windows: seen,
                           macs: RemoteMacMode.shared.macs.map { ($0.id, $0.name) }).map { item in
            var item = item
            switch item.kind {
            case .window(let route): item.open = route.port(proxy).map { windows[.port($0)] != nil } ?? false
            case .mac(_, let via): item.open = RemoteMacMode.shared.macs.contains { Self.storeId(for: "mac-\($0.id)-\(via)") == item.store && windows[.mac("mac-\($0.id)-\(via)")] != nil }
            default: break
            }
            return item
        }
    }

    /// windows: имена окон, которые когда-то открывали: подписка или mac-<id>-<подписка того Mac>.
    static func stores(_ folder: String, subscriptions: [String], windows: [String], macs: [(id: String, name: String)]) -> [SignIns] {
        var known: [UUID: SignIns.Kind] = [storeId: .window(.cascade)]
        for name in windows {
            if let mac = macs.first(where: { name.hasPrefix("mac-\($0.id)-") }) {
                known[storeId(for: name)] = .mac(name: mac.name, via: String(name.dropFirst("mac-\(mac.id)-".count)))
            } else if !name.hasPrefix("mac-") {
                known[storeId(for: name)] = .window(.subscription(name))
            }
        }
        for name in subscriptions { known[storeId(for: name)] = .window(.subscription(name)) }
        return ((try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []).sorted().compactMap { name in
            guard let id = UUID(uuidString: name) else { return nil }
            return SignIns(kind: known[id] ?? .lostWindow, path: (folder as NSString).appendingPathComponent(name), store: id)
        }
    }

    /// port и via: порт и подписка вкладки, от которой пришла ссылка. Без подписки (сессия на каскаде) подписка браузера.
    /// Без url окно открывается на стартовой странице выхода, а открытое просто выходит вперед.
    /// offered: ссылка уже прошла через диалог входа, второй раз ему ее не отдавать.
    func open(_ url: URL?, port: Int? = nil, via: String? = nil, offered: Bool = false) {
        if let url, !offered, offer(url) { return }
        let route = BrowserRoute(via: via).page(proxy), via = route.via
        let port = route == .cascade ? port ?? self.port : route.port(proxy) ?? port ?? self.port
        if raise(.port(port), url) { return }
        let exit = BrowserExit(store: Self.store(route), port: port, via: via, identity: BrowserIdentity.of(route, proxy))
        if let via { BrowserSaved.adopt("ProxyBrowser", into: "ProxyBrowser-" + via, home: route == BrowserRoute.home(proxy)) }
        show(.port(port), exit, url, frame: via.map { "ProxyBrowser-" + $0 } ?? "ProxyBrowser",
             title: L(lang).t("Браузер через proxy", "Proxy browser") + (via.map { " " + $0 } ?? ""))
    }

    /// Ссылка из вкладки другого Mac: страница идет через proxy того Mac, тем же выходом, что сессия. У каждого Mac
    /// и выхода свое окно и свои куки.
    func open(_ url: URL, tab: RemoteTab, mac: RemoteMac) {
        guard RemoteLinks.web(url.absoluteString) != nil else { return }
        open(url, via: tab.browserVia, mac: mac)
    }

    /// Окно через proxy другого Mac, без url на стартовой странице. via подписка того Mac. "" у сессии на каскаде: тогда
    /// подписку браузера называет тот Mac, а если она там одна, окно идет общим портом.
    func open(_ url: URL?, via: String, mac: RemoteMac) {
        guard via.isEmpty, let session = RemoteMacMode.shared.session, session.mac.id == mac.id else { return show(url, via: via, mac: mac) }
        Task {
            let routes = try? await session.projects().routes
            show(url, via: routes?.browserHome ?? "", mac: mac)
        }
    }

    private func show(_ url: URL?, via: String, mac: RemoteMac) {
        let name = "mac-" + mac.id + "-" + via
        if raise(.mac(name), url) { return }
        let tunnel = RemoteMacTunnel(macName: mac.name, via: via) {
            let s = RemoteMacMode.shared.session
            return s?.mac.id == mac.id ? s : nil
        }
        // порт появится, когда тот Mac ответит. До этого идти некуда: запасного пути у окна нет
        let exit = BrowserExit(store: WKWebsiteDataStore(forIdentifier: Self.storeId(for: name)), port: 1, remote: tunnel)
        show(.mac(name), exit, url, frame: "ProxyBrowser-" + name, title: mac.name)
    }

    /// Открытое раньше окно выходит вперед, страница в новой вкладке. false: такого нет.
    private func raise(_ key: WindowKey, _ url: URL?) -> Bool {
        guard let entry = windows[key] else { return false }
        // proxy мог упасть, пока окно стояло открытым
        entry.tabs.exit.hold()
        if let url { entry.tabs.open(url) }
        entry.window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }

    private func show(_ key: WindowKey, _ exit: BrowserExit, _ url: URL?, frame: String, title fallback: String) {
        exit.holdsProxy = true
        let tabs = BrowserTabs(exit: exit, saved: Demo.active ? .init() : .load(frame))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = NSHostingView(rootView: BrowserWindow(tabs: tabs, l: L(lang)))
        window.setFrameAutosaveName(frame)
        if window.frame.origin == .zero { window.center() }
        window.title = fallback
        // NSHostingView в своем NSWindow не берет navigationTitle, заголовок для меню Window ставим сами
        let watch = tabs.$current.map(\.$title).switchToLatest()
            .sink { [weak window] title in window?.title = title.isEmpty ? fallback : title }
        tabs.closeWindow = { [weak window] in window?.performClose(nil) }
        // приложение закрывают с открытым окном: вкладки вернутся в следующий раз
        let quit = NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak tabs] _ in MainActor.assumeIsolated { if !Demo.active { tabs?.snapshot().save(frame) } } }
        // окно закрыли: страницы уходят вместе с ним, иначе звук играл бы дальше, а mihomo без сессий остановится.
        // Куки остаются в хранилище, адреса вкладок запоминаются, следующее открытие создает окно заново
        let close = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
            .sink { [weak self, weak tabs, weak window] _ in
                MainActor.assumeIsolated {
                    if !Demo.active { tabs?.snapshot().save(frame) }
                    tabs?.closeAll()
                    let closed = self?.windows.removeValue(forKey: key)
                    // AppKit еще закрывает это окно, отпускаем его после
                    DispatchQueue.main.async {
                        window?.contentView = nil
                        _ = closed
                    }
                }
            }
        windows[key] = (window, tabs, [watch, close, quit])
        exit.hold()
        if let url { tabs.open(url) } else { tabs.current.wake() }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// Выдуманные страницы для снимка окна с вкладками.
    func demoTabs() {
        guard Demo.active, let tabs = windows[.port(port)]?.tabs else { return }
        for (n, page) in [("docs.example.com", "Webhooks · Docs"), ("status.example.com", "All systems operational"), ("github.com", "Retry webhooks by Retry-After")].enumerated() {
            if n > 0 { tabs.add(from: tabs.tabs[0]) }
            tabs.current.webView.loadHTMLString("<title>\(page.1)</title><body style='font:28px -apple-system;padding:48px'>\(page.1)", baseURL: URL(string: "https://\(page.0)/"))
        }
    }

    /// Слушает ли кто-то порт на 127.0.0.1. Для проверки, что mihomo запущен, этого хватает.
    nonisolated static func listening(_ port: Int) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        return withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0 }
        }
    }

    /// Помощник для BROWSER: Claude Code запускает его со ссылкой вместо open. Пишется при каждом запуске,
    /// чтобы путь к нему был всегда свежим.
    static let helper: String? = {
        let fm = FileManager.default
        // путь без пробелов: gh и другие программы делят BROWSER по пробелам
        let dir = URL(fileURLWithPath: AppDirs.cache).appendingPathComponent("app/bin")
        let file = dir.appendingPathComponent("agentmeister-browse")
        let script = helperScript(browse: LoginEnvironment.besideCLI("libexec/agentmeister/lib/browse.py"))
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            if (try? String(contentsOf: file, encoding: .utf8)) != script {
                try script.write(to: file, atomically: true, encoding: .utf8)
            }
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            return file.path
        } catch {
            return nil
        }
    }()

    /// Текст помощника. Строгой сессии open закрыт, поэтому в ней ссылку передает browse.py файлом-запросом
    /// (takeOpenRequests). Без него, у CLI старой версии, остается прежний путь.
    nonisolated static func helperScript(browse: String?) -> String {
        let quoted = browse.map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" } ?? "''"
        return """
        #!/bin/sh
        # Открывает ссылку через приложение Agentmeister: во встроенном браузере или в профиле Chrome, оба через mihomo.
        # Его ставит BROWSER во вкладках через proxy. Файл пишет приложение при запуске.
        browse=\(quoted)
        if [ "${MNRH_PROXY_STRICT:-}" = 1 ] && [ -f "$browse" ]; then
          exec /usr/bin/python3 "$browse" --agent "$@"
        fi
        for u in "$@"; do
          enc=$(/usr/bin/python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$u") || exit 1
          # вкладка, из которой ссылка: приложение откроет ее через подписку этой вкладки
          /usr/bin/open "agentmeister://browse?url=$enc&tab=${AGENTMEISTER_TAB:-}&place=auto" || exit 1
        done

        """
    }
}

extension BrowseRequest {
    /// Открыть запрос: по ссылке agentmeister://browse или файлом из строгой сессии. tab вкладка, из которой он
    /// пришел. false: подписки больше нет, мимо нее страница не идет.
    @MainActor func open(tab spec: LaunchSpec?, proxy: AppState.Proxy?) -> Bool {
        guard let route = resolve(tabProxied: spec?.proxied == true, tabVia: spec?.subscription, proxy: proxy) else { return false }
        // открытый диалог входа забирает страницу себе, где бы ни открывались остальные
        if auto, let url, ProxyBrowser.shared.offer(url) { return true }
        let chrome = inChrome(agentPlace: BrowserSettings.agentPlace, signIn: spec?.signIn == true || spec?.signInDialog == true)
        BrowserLauncher.open(url, chrome: chrome, route: route, proxy: proxy)
        return true
    }
}

/// Выход окна в сеть: порт mihomo или другой Mac, хранилище cookie и пояс. Один на все вкладки окна.
@MainActor
final class BrowserExit: ObservableObject {
    let store: WKWebsiteDataStore
    @Published var port: Int {
        didSet { if port != oldValue { applyProxy() } }
    }
    /// false у окна диалога входа с маршрутом напрямую: страница идет мимо mihomo.
    let proxied: Bool
    /// Подписка окна, nil у каскада.
    let via: String?
    /// Окно ходит в сеть через другой Mac, а не через mihomo этого.
    let remote: RemoteMacTunnel?
    @Published var proxyUp = true
    /// mihomo поднимается для этого окна (нет ни одной сессии через proxy, ProxyHold).
    @Published private(set) var starting = false
    /// mihomo для окна не поднялся: текст ошибки от agentmeister proxy hold.
    @Published private(set) var holdError: String?
    /// Окно само держит mihomo, пока открыто (окна ProxyBrowser). Окно входа в агента не держит: mihomo
    /// держит команда входа.
    var holdsProxy = false
    /// Пояс страны выхода, который видят страницы. Язык WebKit остается системным, см. BrowserIdentity.install.
    private(set) var identity: BrowserIdentity
    private(set) var holding = false
    /// Правила для окна другого Mac: страницы из интернета не видят его домашнюю сеть (RemoteLan).
    private var lan: WKContentRuleList?
    private var ticket: ProxyHold.Ticket?
    private let pages = NSHashTable<BrowserModel>.weakObjects()

    /// Страница должна подождать, пока маршрут возьмут.
    var waits: Bool { holdsProxy && proxied && (!holding || starting) }
    /// Маршрут отпущен или потерян, его надо брать заново.
    var dropped: Bool { holdsProxy && proxied && !holding }

    init(store: WKWebsiteDataStore, port: Int, proxied: Bool = true, via: String? = nil,
         identity: BrowserIdentity = BrowserIdentity(), remote: RemoteMacTunnel? = nil) {
        self.store = store
        self.port = port
        self.proxied = proxied
        self.via = via
        self.remote = remote
        self.identity = proxied ? BrowserIdentity(zone: identity.zone, language: nil) : BrowserIdentity()
        applyProxy()
    }

    func add(_ page: BrowserModel) { pages.add(page) }

    /// Настройки первой страницы. Вкладка, которую открыла страница, получает их от WebKit копией.
    func configuration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        identity.install(in: config)
        if let lan { config.userContentController.add(lan) }
        // proxy WebKit касается только HTTP, а WebRTC шлет UDP напрямую и выдает сайту настоящий IP. Через proxy
        // RTCPeerConnection выключен. Публичного ключа нет, скрытый сеттер _setPeerConnectionEnabled: ищет KVC
        if proxied && config.preferences.responds(to: NSSelectorFromString("_setPeerConnectionEnabled:")) {
            config.preferences.setValue(false, forKey: "peerConnectionEnabled")
        }
        // правила RemoteLan стоят на странице, а эти скрипты живут отдельно от нее. Действуют ли на них правила, не
        // проверено, поэтому в окне другого Mac их просто нет
        if remote != nil { config.preferences.turnOff(["SharedWorkerEnabled", "ServiceWorkersEnabled"]) }
        // новая вкладка только по клику в странице, как в Safari
        config.preferences.javaScriptCanOpenWindowsAutomatically = false
        config.applicationNameForUserAgent = BrowserModel.safariName
        return config
    }

    /// Весь трафик страницы идет через mihomo CONNECT, кроме localhost: туда агент принимает ответ входа.
    /// allowFailover выключен, так что без mihomo страница не откроется напрямую.
    private func applyProxy() {
        guard proxied else {
            store.proxyConfigurations = []
            return
        }
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return }
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: p))
        proxy.allowFailover = false
        if let remote { proxy.applyCredential(username: remote.user, password: remote.password) }
        proxy.excludedDomains = ["localhost", "127.0.0.1", "::1"]
        store.proxyConfigurations = [proxy]
    }

    /// Поменять пояс страниц, например когда страна выхода стала известна уже после создания окна (вход из
    /// мастера). Действует со следующей загрузки страницы.
    func setIdentity(_ identity: BrowserIdentity) {
        let next = proxied ? BrowserIdentity(zone: identity.zone, language: nil) : BrowserIdentity()
        guard next != self.identity else { return }
        self.identity = next
        for page in pages.allObjects {
            let controller = page.webView.configuration.userContentController
            controller.removeAllUserScripts()
            next.install(in: controller)
        }
    }

    /// Взять mihomo для окна. Страницы, открытые до того, как он поднялся, загрузятся потом, уже с поясом выхода.
    func hold() {
        guard dropped else { return }
        holding = true
        starting = true
        holdError = nil
        if let remote { return hold(remote) }
        ticket = ProxyHold.shared.acquire(via: via, done: { [weak self] problem in
            guard let self else { return }
            if let problem { return self.drop(problem) }
            // страна выхода могла смениться, а без сессий она и не была известна при создании окна
            self.up(BrowserIdentity.of(BrowserRoute(via: self.via), ProxyBrowser.shared.proxy))
        }, lost: { [weak self] problem in
            // держатель умер после ready (выход не прошел проверку, mihomo упал): ⌘R и «Повторить» возьмут снова
            self?.drop(problem)
        })
    }

    /// Тот Mac открывает поток до своего mihomo и называет выход, потом страница грузится через локальный порт.
    private func hold(_ remote: RemoteMacTunnel) {
        Task { [weak self] in
            do {
                let port = try await remote.start(), rules = try await RemoteLan.ruleList()
                // окно закрыли, пока тот Mac отвечал
                guard let self, self.holding else { return remote.stop() }
                if self.lan == nil {
                    self.lan = rules
                    self.pages.allObjects.forEach { $0.webView.configuration.userContentController.add(rules) }
                }
                self.port = port
                self.up(BrowserIdentity(zone: remote.route?.zone, language: nil))
            } catch {
                if let self, self.holding { self.drop(BrowserModel.problem(error)) }
            }
        }
    }

    private func up(_ identity: BrowserIdentity) {
        starting = false
        proxyUp = true
        setIdentity(identity)
        pages.allObjects.forEach { $0.exitReady() }
    }

    func drop(_ problem: String) {
        holding = false
        starting = false
        ticket = nil
        holdError = problem
        proxyUp = false
    }

    func unhold() {
        remote?.stop()
        guard holding else { return }
        holding = false
        starting = false
        ProxyHold.shared.release(ticket)
        ticket = nil
    }

    /// Слушает ли proxy этого окна. Локальный порт другого Mac не трогаем: каждое соединение к нему это поток там.
    func check() -> Bool {
        let up = !proxied || remote?.running ?? ProxyBrowser.listening(port)
        if proxyUp != up { proxyUp = up }
        return up
    }
}

/// Настройки WebKit, у которых нет публичного имени: те же, что в меню разработчика Safari. WebKit их больше не отдает или
/// переименовал: остается как было.
extension WKPreferences {
    private static let setter = NSSelectorFromString("_setEnabled:forFeature:"), getter = NSSelectorFromString("_isEnabledForFeature:")

    private static func features(_ keys: Set<String>) -> [NSObject] {
        let list = NSSelectorFromString("_features"), key = NSSelectorFromString("key")
        guard responds(to: list), let all = perform(list)?.takeUnretainedValue() as? [NSObject] else { return [] }
        return all.filter { $0.responds(to: key) && ($0.value(forKey: "key") as? String).map(keys.contains) == true }
    }

    func turnOff(_ keys: Set<String>) {
        guard responds(to: Self.setter) else { return }
        let set = unsafeBitCast(method(for: Self.setter), to: (@convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void).self)
        for feature in Self.features(keys) { set(self, Self.setter, false, feature) }
    }

    /// nil: такой настройки у этого WebKit нет.
    func isOn(_ key: String) -> Bool? {
        guard responds(to: Self.getter), let feature = Self.features([key]).first else { return nil }
        return unsafeBitCast(method(for: Self.getter), to: (@convention(c) (AnyObject, Selector, AnyObject) -> Bool).self)(self, Self.getter, feature)
    }
}

/// Страница браузера: вкладка окна или единственная страница диалога входа.
@MainActor
final class BrowserModel: NSObject, ObservableObject, Identifiable, WKNavigationDelegate, WKUIDelegate {
    let exit: BrowserExit
    let webView: WKWebView
    @Published var address = ""
    @Published var title = ""
    @Published var loading = false
    @Published var canBack = false
    @Published var canForward = false
    @Published var error: String?
    private var pending: URL?
    /// Адрес, который не открылся: остается в строке, и «обновить» пробует его, а не страницу, которая была до него.
    private(set) var failed: URL?
    /// Адрес страницы, которая сейчас на экране.
    private var committed: URL?
    /// Вкладка из прошлого раза, к которой еще не возвращались.
    private var asleep: URL?
    /// Ее место на странице и история. Уходит, как только вкладка открыла что-то другое.
    private var restored: Any?
    private var watching: Set<AnyCancellable> = []
    /// Окно с вкладками. nil у диалога входа: там новые окна страницы открываются на ее месте.
    weak var tabs: BrowserTabs?
    /// Вкладка, из которой открыли эту: закрытая возвращает к ней.
    weak var opener: BrowserModel? {
        didSet { lan = RemoteLanPage(opener: opener?.lan) }
    }
    /// Куда этой вкладке можно в домашней сети того Mac.
    private var lan = RemoteLanPage()

    var port: Int { exit.port }
    var proxied: Bool { exit.proxied }
    var via: String? { exit.via }
    var remote: RemoteMacTunnel? { exit.remote }
    var route: BrowserRoute { BrowserRoute(via: exit.via) }
    var identity: BrowserIdentity { exit.identity }
    var proxyUp: Bool { exit.proxyUp }
    var starting: Bool { exit.starting }
    var holdError: String? { exit.holdError }
    /// В ней еще ничего не открывали.
    var blank: Bool { address.isEmpty && pending == nil && webView.url == nil && opener == nil }

    init(exit: BrowserExit, configuration: WKWebViewConfiguration? = nil) {
        self.exit = exit
        webView = WKWebView(frame: .zero, configuration: configuration ?? exit.configuration())
        super.init()
        exit.add(self)
        exit.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &watching)
        // заголовок приходит после загрузки, а приложения в странице меняют его и адрес без нее
        webView.publisher(for: \.title).dropFirst().removeDuplicates()
            .sink { [weak self] in self?.title = $0 ?? "" }.store(in: &watching)
        webView.publisher(for: \.url).dropFirst().removeDuplicates()
            .sink { [weak self] in if let url = $0 { self?.show(url) } }.store(in: &watching)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    convenience init(store: WKWebsiteDataStore, port: Int, proxied: Bool = true, via: String? = nil,
                     identity: BrowserIdentity = BrowserIdentity(), remote: RemoteMacTunnel? = nil) {
        self.init(exit: BrowserExit(store: store, port: port, proxied: proxied, via: via, identity: identity, remote: remote))
    }

    /// Хвост user agent, как у Safari на этом Mac. Без него WebKit не называет браузер, и сайты отдают страницы для
    /// неизвестных: Google упрощенную, а вход в аккаунт не пускает.
    nonisolated static let safariName: String = {
        let safari = Bundle(path: "/Applications/Safari.app")?.infoDictionary?["CFBundleShortVersionString"] as? String
        let version = safari ?? "\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).0"
        return "Version/\(version) Safari/605.1.15"
    }()

    func setIdentity(_ identity: BrowserIdentity) { exit.setIdentity(identity) }

    static func problem(_ error: Error) -> String {
        let code = if case RemoteMacError.refused(let code) = error { code } else { "link" }
        return RemoteMacText.refusal(code, L(ProxyBrowser.shared.lang))
    }

    /// Вкладка из прошлого раза: название видно сразу, страница загрузится, когда вкладку откроют.
    func sleep(_ tab: BrowserSaved.Tab, state: Any?) {
        address = tab.url.absoluteString
        title = tab.title
        asleep = tab.url
        restored = state
    }

    func wake() {
        guard let url = asleep else { return }
        asleep = nil
        load(url, restoring: true)
    }

    /// Для снимка окна.
    var state: Any? { webView.url == nil ? restored : webView.interactionState }

    /// Маршрут взят: загрузить страницу, которая его ждала.
    fileprivate func exitReady() {
        guard let url = pending else { return }
        pending = nil
        load(url, restoring: true)
    }

    /// Убрать страницу. Пустая вытесняет открытую вместе со всем, что в ней играло, в том числе картинку в картинке.
    func drop() {
        pending = nil
        webView.stopLoading()
        webView.pauseAllMediaPlayback(completionHandler: nil)
        webView.closeAllMediaPresentations(completionHandler: nil)
        webView.loadHTMLString("", baseURL: nil)
    }

    /// Конец окна с одной страницей.
    func close() {
        exit.unhold()
        drop()
    }

    /// На localhost WebKit ходит напрямую, какой бы proxy ему ни дали. Ссылка с другого Mac открыла бы то, что слушает
    /// на этом, а ответ входа ушел бы чужой программе.
    static func loopback(_ url: URL) -> Bool {
        guard let host = url.host?.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[].")) else { return false }
        return host == "localhost" || host.hasSuffix(".localhost") || host == "::1" || host == "0.0.0.0" || host.hasPrefix("127.")
    }

    private func refusesLoopback(_ url: URL) -> Bool {
        guard let remote, Self.loopback(url) else { return false }
        error = L(ProxyBrowser.shared.lang).t("\(url.host ?? "localhost") здесь это \(remote.macName), открыть его можно только там",
                                              "\(url.host ?? "localhost") here means \(remote.macName), it opens only there")
        return true
    }

    /// Страница из интернета зовет на адрес домашней сети того Mac. Фрейму отказ молча, а о переходе вкладка говорит.
    private func refusesLan(_ url: URL, _ action: WKNavigationAction) -> Bool {
        guard remote != nil else { return false }
        let main = action.targetFrame?.isMainFrame ?? true
        // новое окно, ⌘-клик и скачивание: сама вкладка никуда не уходит
        if action.targetFrame == nil || opensTab(action) || action.shouldPerformDownload {
            guard lan.refuses(url) else { return false }
        } else {
            if main, returns(action) { lan.typed(url) }
            // адрес вкладки WebKit меняет раньше, чем спрашивает о перенаправлении: по нему оно и узнается
            guard !lan.allows(url, main: main, redirect: lan.underway && webView.url == url) else { return false }
        }
        if main { refuse(url) }
        return true
    }

    private func refuse(_ url: URL) {
        guard let remote else { return }
        error = L(ProxyBrowser.shared.lang).t("Страница хотела открыть \(url.host ?? ""), это домашняя сеть \(remote.macName). Если он тебе нужен, набери адрес сам",
                                              "The page tried to open \(url.host ?? ""), which is \(remote.macName)'s home network. If you need it, type the address yourself")
    }

    /// Назад и вперед, туда, где вкладка уже была. Посреди перехода так может назваться и перенаправление с сайта, поэтому
    /// тогда не в счет.
    private func returns(_ action: WKNavigationAction) -> Bool {
        // нужную запись WebKit к этому вопросу уже считает текущей
        let list = webView.backForwardList, been = list.backList + list.forwardList + [list.currentItem].compactMap { $0 }
        return action.navigationType == .backForward && !lan.underway && been.contains { $0.url == action.request.url }
    }

    /// ⌘-клик по ссылке открывает ее в новой вкладке, эта остается на экране.
    private func opensTab(_ action: WKNavigationAction) -> Bool {
        tabs != nil && action.navigationType == .linkActivated && action.modifierFlags.contains(.command)
            && ["http", "https"].contains(action.request.url?.scheme?.lowercased() ?? "")
    }

    func stop() {
        webView.stopLoading()
        lan.stayed()
    }

    /// restoring: вернуть странице место и историю из прошлого раза, если они есть.
    func load(_ url: URL, restoring: Bool = false) {
        asleep = nil
        failed = nil
        if !restoring { restored = nil }
        address = url.absoluteString
        error = nil
        if refusesLoopback(url) { return }
        if exit.waits {
            pending = url
            exit.hold()
            return
        }
        guard exit.check() else {
            // "Повторить" откроет ее
            pending = url
            return
        }
        lan.typed(url)
        if let restored {
            self.restored = nil
            webView.interactionState = restored
        } else {
            webView.load(URLRequest(url: url))
        }
    }

    /// Строка адреса: адрес открывается, остальное ищет выбранный поисковик.
    func go(_ text: String) {
        if let url = BrowserAddress.url(text) { load(url) }
    }

    func reload() {
        // страница, которая не дождалась proxy, важнее той, что открыта до нее
        if exit.dropped {
            if let url = pending ?? webView.url ?? URL(string: address) { load(url) } else { exit.hold() }
            return
        }
        guard exit.check() else { return }
        if let failed { return load(failed) }
        if webView.url == nil, let url = URL(string: address) { return load(url) }
        lan.typed(committed)
        webView.reload()
    }

    /// WebKit сообщает адрес, как только страница начала переход, а на экране еще прежняя. Переход на чужой сайт, который
    /// не отвечает, показал бы в строке его адрес над этой страницей, поэтому чужой адрес ждет, пока страница сменится.
    /// То же у окна, которое открыла страница: его содержимое до перехода пишет она.
    private func show(_ url: URL) {
        guard failed == nil else { return }
        if webView.isLoading, url.host != committed?.host, committed != nil || opener != nil { return }
        address = url.absoluteString
    }

    private func sync() {
        if let url = webView.url { show(url) }
        title = webView.title ?? ""
        loading = webView.isLoading
        canBack = webView.canGoBack
        canForward = webView.canGoForward
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        error = nil
        failed = nil
        lan.started()
        sync()
    }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        committed = webView.url
        lan.opened(webView.url)
        sync()
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { sync() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        // отмену шлет и прежний переход, когда новый уже разрешен: она о новом ничего не говорит
        if (error as NSError).code != NSURLErrorCancelled { lan.stayed() }
        fail(error)
    }

    private func fail(_ err: Error) {
        sync()
        let ns = err as NSError
        if Self.harmless(ns) { return }
        _ = exit.check()
        if let url = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL {
            failed = url
            address = url.absoluteString
        }
        error = err.localizedDescription
        // страница упала, потому что тот Mac больше не пускает или связи нет: сказать это, а не код WebKit
        if let remote {
            let wanted = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL
            Task { [weak self] in
                do { try await remote.probe() } catch {
                    guard let self, self.exit.holding, self.error != nil else { return }
                    // «Повторить» откроет ее, а не страницу, которая была до нее
                    self.pending = wanted
                    self.exit.drop(Self.problem(error))
                }
            }
        }
    }

    /// Переход отменили или он стал скачиванием (WebKitErrorFrameLoadInterruptedByPolicyChange): страница на месте.
    nonisolated static func harmless(_ error: NSError) -> Bool {
        error.domain == NSURLErrorDomain && error.code == NSURLErrorCancelled || error.domain == "WebKitErrorDomain" && error.code == 102
    }

    /// Файл, который показать нечем или который сайт отдает как вложение, скачивается.
    func webView(_ webView: WKWebView, decidePolicyFor response: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let header = (response.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")
        return Self.downloads(header, canShow: response.canShowMIMEType) ? .download : .allow
    }

    nonisolated static func downloads(_ disposition: String?, canShow: Bool) -> Bool {
        !canShow || disposition?.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment") == true
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) { take(download) }
    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) { take(download) }

    private func take(_ download: WKDownload) {
        let saver = BrowserDownload(window: webView.window) { [weak self] saver in self?.saving.removeAll { $0 === saver } }
        if remote != nil { saver.refuse = { [weak self] in self?.refuse($0) } }
        saving.append(saver)
        download.delegate = saver
    }

    /// Выбор файла на странице (input type=file).
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        guard let window = webView.window else { return nil }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        return await panel.beginSheetModal(for: window) == .OK ? panel.urls : nil
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        _ = await ask(message, frame, cancel: false)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        await ask(message, frame)
    }

    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String, defaultText: String?,
                 initiatedByFrame frame: WKFrameInfo) async -> String? {
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 280, height: 24)
        return await ask(prompt, frame, field: field) ? field.stringValue : nil
    }

    /// Окно alert, confirm и prompt страницы. Чье оно, видно в заголовке. У вкладки, которой нет на экране, ответ сразу
    /// «отмена»: иначе страница ждала бы его вечно.
    private func ask(_ message: String, _ frame: WKFrameInfo, cancel: Bool = true, field: NSTextField? = nil) async -> Bool {
        guard let window = webView.window else { return false }
        let l = L(ProxyBrowser.shared.lang), host = frame.securityOrigin.host
        let alert = NSAlert()
        alert.messageText = host.isEmpty ? l.t("Сообщение страницы", "Message from the page") : l.t("Сообщение \(host)", "\(host) says")
        alert.informativeText = String(message.prefix(2000))
        alert.addButton(withTitle: "OK")
        if cancel { alert.addButton(withTitle: l.t("Отмена", "Cancel")) }
        if let field {
            alert.accessoryView = field
            alert.window.initialFirstResponder = field
        }
        return await alert.beginSheetModal(for: window) == .alertFirstButtonReturn
    }

    /// http и https остаются здесь. Остальные схемы (приложения, mailto) отдаются системе, как в обычном браузере.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .allow }
        if remote != nil, Self.loopback(url) {
            if action.targetFrame?.isMainFrame ?? true { _ = refusesLoopback(url) }
            return .cancel
        }
        if refusesLan(url, action) { return .cancel }
        if let tabs, opensTab(action) {
            tabs.add(from: self, select: false).load(url)
            return .cancel
        }
        if ["http", "https", "about", "blob", "data"].contains(scheme) { return action.shouldPerformDownload ? .download : .allow }
        // другие схемы запускают приложения на Mac: только по клику пользователя в основном окне страницы,
        // только после вопроса, и никогда file:
        guard scheme != "file", action.navigationType == .linkActivated, action.targetFrame?.isMainFrame ?? true else { return .cancel }
        let l = L(ProxyBrowser.shared.lang)
        let alert = NSAlert()
        alert.messageText = l.t("Открыть ссылку \(scheme): в другом приложении?", "Open the \(scheme): link in another app?")
        alert.informativeText = url.absoluteString
        alert.addButton(withTitle: l.t("Отмена", "Cancel"))
        alert.addButton(withTitle: l.t("Открыть", "Open"))
        if await Question.answer(alert) == .alertSecondButtonReturn { NSWorkspace.shared.open(url) }
        return .cancel
    }

    /// target=_blank и window.open открываются в новой вкладке, страница видит ее как свое окно: так ходят входы
    /// через Google. В диалоге входа вкладок нет, там на месте страницы.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let tabs { return tabs.add(from: self, configuration: configuration).webView }
        if let url = action.request.url { webView.load(URLRequest(url: url)) }
        return nil
    }

    /// Страница закрыла себя сама (window.close), обычно после входа.
    func webViewDidClose(_ webView: WKWebView) { tabs?.close(self) }

    private var saving: [BrowserDownload] = []
}

/// Скачивание из страницы. Куда сохранить, каждый раз спрашивает лист: сайт не кладет файлы на диск сам.
@MainActor
final class BrowserDownload: NSObject, WKDownloadDelegate {
    private weak var window: NSWindow?
    private let done: @MainActor (BrowserDownload) -> Void
    private var file: URL?
    /// Пока файл качается, он лежит рядом во временной папке: оборванное скачивание не тронет прежний файл.
    private var part: URL?
    /// Окно другого Mac: файл с сайта перевели на адрес его домашней сети. nil, когда браузер выходит в сеть с этого Mac.
    var refuse: ((URL) -> Void)?

    init(window: NSWindow?, done: @escaping @MainActor (BrowserDownload) -> Void) {
        self.window = window
        self.done = done
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        guard let window else { return nil }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = suggestedFilename
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        guard await panel.beginSheetModal(for: window) == .OK, let url = panel.url else { return nil }
        guard let dir = try? FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: url, create: true)
        else { return nil }
        file = url
        part = dir.appendingPathComponent(url.lastPathComponent)
        return part
    }

    /// О перенаправлении скачивания WebKit спрашивает здесь, а не как о переходе.
    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest) async -> WKDownload.RedirectPolicy {
        guard let refuse, let url = request.url, RemoteLan.isPrivate(url), !RemoteLan.isPrivate(response.url) else { return .allow }
        refuse(url)
        return .cancel
    }

    func downloadDidFinish(_ download: WKDownload) {
        defer { finish() }
        guard let file, let part else { return }
        do {
            try Self.place(part, at: file)
            DistributedNotificationCenter.default().post(name: .init("com.apple.DownloadFileFinished"), object: file.path)
        } catch { tell(error) }
    }

    /// Скачанное на место. Заменить существующий файл человек согласился в листе.
    static func place(_ part: URL, at file: URL) throws {
        var part = part
        // из сети, как у любого браузера: Gatekeeper проверит программу перед первым запуском
        var values = URLResourceValues()
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        try part.setResourceValues(values)
        if FileManager.default.fileExists(atPath: file.path) {
            _ = try FileManager.default.replaceItemAt(file, withItemAt: part, options: .usingNewMetadataOnly)
        } else {
            try FileManager.default.moveItem(at: part, to: file)
        }
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        // без file от сохранения отказались в листе
        if file != nil, !BrowserModel.harmless(error as NSError) { tell(error) }
        finish()
    }

    private func finish() {
        if let part { try? FileManager.default.removeItem(at: part.deletingLastPathComponent()) }
        done(self)
    }

    private func tell(_ error: Error) {
        guard let window else { return }
        let alert = NSAlert()
        alert.messageText = L(ProxyBrowser.shared.lang).t("Файл не скачался", "The file didn't download")
        alert.informativeText = error.localizedDescription
        alert.beginSheetModal(for: window)
    }
}

struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView
    func makeNSView(context: Context) -> WKWebView { webView }
    func updateNSView(_ nsView: WKWebView, context: Context) {}
}

/// Пустое окно, открытое без ссылки: куда оно выходит в сеть, до того как открыть сайт.
struct BrowserStartPage: View {
    @ObservedObject var model: BrowserModel
    let l: L

    var body: some View {
        let proxy = ProxyBrowser.shared.proxy
        let route = model.route
        if let remote = model.remote {
            away(remote)
        } else {
        VStack(spacing: 14) {
            Text(l.t("ВЫХОД В СЕТЬ", "NETWORK EXIT")).font(.system(size: 12, weight: .medium)).kerning(1).foregroundStyle(Ink.faint)
            // у подписки крупно ее имя, а IP рядом со страной; сервер app-state знает только у общего порта
            Text(route == .cascade ? proxy?.ip ?? route.name(l, proxy) : route.title(l))
                .font(.system(size: 40, weight: .semibold))
                .textSelection(.enabled)
            HStack(spacing: 8) {
                if let exit = route.exit(proxy) { chip(exit, Ink.teal, Ink.tealChip) }
                if let via = route.via, let ip = proxy?.subscriptions?.first(where: { $0.name == via })?.ip { chip(ip, Ink.text2, Ink.chip) }
                if route == .cascade, let node = proxy?.node { chip(node, Ink.text2, Ink.chip) }
                if route == .cascade, let current = proxy?.current { chip(current, Ink.text2, Ink.chip) }
                chip("127.0.0.1:\(model.port)", Ink.text2, Ink.chip)
            }
            // пояс, который видят сайты: как у сессий через этот выход
            if let zone = model.identity.zone {
                Label(zone, systemImage: "clock").font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            checks
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
        }
    }

    /// Окно через другой Mac: его proxy знает только он сам, здесь видно то, что он назвал.
    private func away(_ remote: RemoteMacTunnel) -> some View {
        VStack(spacing: 14) {
            Text(l.t("ВЫХОД В СЕТЬ", "NETWORK EXIT")).font(.system(size: 12, weight: .medium)).kerning(1).foregroundStyle(Ink.faint)
            Text(remote.macName).font(.system(size: 40, weight: .semibold)).lineLimit(1)
            HStack(spacing: 8) {
                if let exit = remote.route?.exit { chip(exit, Ink.teal, Ink.tealChip) }
                if !remote.via.isEmpty { chip(remote.via, Ink.text2, Ink.chip) }
            }
            if let zone = model.identity.zone {
                Label(zone, systemImage: "clock").font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            checks
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
    }

    /// Проверить выход на сайте: какой IP он видит и не выдает ли настоящий WebRTC.
    private var checks: some View {
        VStack(spacing: 14) {
            HStack(spacing: 10) {
                ForEach(BrowserAddress.checks, id: \.title) { check in
                    Button { model.load(check.url) } label: {
                        Label(check.title, systemImage: check.icon)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(Ink.text2)
                            .padding(.horizontal, 16)
                            .frame(height: 34)
                            .background(Capsule().fill(Ink.chip))
                    }
                    .buttonStyle(.hover(17, .overlay))
                    .help(check.url.absoluteString)
                }
            }
            Text(l.t("Адрес или запрос для \(SearchEngine.chosen.name(l)) вводится в строке сверху, ⌘L", "Type an address or a \(SearchEngine.chosen.name(l)) search in the bar above, ⌘L"))
                .font(.system(size: 12))
                .foregroundStyle(Ink.faint)
        }
        .padding(.top, 10)
    }

    private func chip(_ text: String, _ ink: Color, _ fill: Color) -> some View {
        Text(text)
            .font(.system(size: 13))
            .foregroundStyle(ink)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Capsule().fill(fill))
    }
}

struct BrowserView: View {
    @ObservedObject var model: BrowserModel
    @ObservedObject var tabs: BrowserTabs
    let l: L
    @State private var editing = ""
    @FocusState private var addressFocused: Bool

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Spacer().frame(width: 64)
                GlassEffectContainer {
                    HStack(spacing: 2) {
                        Button { model.webView.goBack() } label: { Image(systemName: "chevron.left").frame(width: 28, height: 24) }
                            .help(l.t("Назад", "Back")).accessibilityLabel(l.t("Назад", "Back"))
                            .disabled(!model.canBack)
                        Button { model.webView.goForward() } label: { Image(systemName: "chevron.right").frame(width: 28, height: 24) }
                            .help(l.t("Вперед", "Forward")).accessibilityLabel(l.t("Вперед", "Forward"))
                            .disabled(!model.canForward)
                        Button { model.loading ? model.stop() : model.reload() } label: {
                            Image(systemName: model.loading ? "xmark" : "arrow.clockwise").frame(width: 28, height: 24)
                        }
                        .help(model.loading ? l.t("Остановить", "Stop") : l.t("Обновить  ⌘R", "Reload  ⌘R"))
                        .accessibilityLabel(model.loading ? l.t("Остановить", "Stop") : l.t("Обновить", "Reload"))
                    }
                    .buttonStyle(.hover(8))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                }
                TextField(l.t("Адрес или поиск в \(SearchEngine.chosen.name(l))", "Address or \(SearchEngine.chosen.name(l)) search"), text: $editing)
                    .textFieldStyle(.plain)
                    .focused($addressFocused)
                    .onSubmit { model.go(editing); addressFocused = false }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                Button { tabs.new() } label: { Image(systemName: "plus").frame(width: 28, height: 24) }
                    .buttonStyle(.hover(8))
                    .help(l.t("Новая вкладка  ⌘T", "New tab  ⌘T")).accessibilityLabel(l.newTab)
                // бейдж маршрута и меню: другой маршрут открывает эту страницу в окне своего порта
                if let remote = model.remote {
                    Label(remoteRoute(remote), systemImage: "desktopcomputer")
                        .font(.callout)
                        .foregroundStyle(model.proxyUp ? Ink.teal : Ink.amber)
                        .fixedSize()
                        .help(l.t("Страница идет через proxy этого Mac", "The page goes through that Mac's proxy"))
                } else {
                Menu {
                    routeMenu
                } label: {
                    Label(model.starting ? l.t("proxy запускается…", "proxy starting…")
                          : model.proxyUp ? model.route.label(l, ProxyBrowser.shared.proxy) : l.t("proxy выключен", "proxy is off"),
                          systemImage: "shield.lefthalf.filled")
                        .font(.callout)
                        .foregroundStyle(model.proxyUp ? Ink.teal : Ink.amber)
                }
                .menuStyle(.button)
                .buttonStyle(.hover(8))
                .fixedSize()
                .help("127.0.0.1:\(model.port)")
                .accessibilityLabel(l.t("Маршрут окна", "Window route"))
                }
                Button {
                    if let url = model.webView.url ?? URL(string: model.address) { NSWorkspace.shared.open(url) }
                } label: {
                    Image(systemName: "safari").frame(width: 28, height: 24)
                }
                .buttonStyle(.hover(8))
                .help(l.t("Открыть в браузере системы, мимо proxy", "Open in the system browser, bypassing the proxy"))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            if tabs.tabs.count > 1 { BrowserTabStrip(tabs: tabs, l: l).padding(.horizontal, 10).padding(.bottom, 8) }
            if model.loading {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            } else {
                Divider()
            }
            ZStack {
                // у каждой вкладки свой WKWebView, без id SwiftUI оставил бы прежний
                WebViewHost(webView: model.webView).id(model.id)
                if model.starting {
                    VStack(spacing: 12) {
                        ProgressView().controlSize(.regular)
                        Text(model.remote.map { l.t("Открываю через \($0.macName)…", "Opening through \($0.macName)…") }
                             ?? l.t("Поднимаю proxy…", "Starting the proxy…")).font(.system(size: 15, weight: .medium))
                        if model.remote == nil { Text(l.t("mihomo проверяет страну выхода. Окно держит proxy, пока открыто, даже без сессий.",
                                 "mihomo is checking the exit country. The window keeps the proxy up while it's open, even without sessions."))
                            .font(.system(size: 12)).foregroundStyle(Ink.muted).multilineTextAlignment(.center).frame(maxWidth: 380) }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(.background)
                } else if !model.proxyUp {
                    ContentUnavailableView {
                        Label(model.remote != nil ? l.t("Страница не открылась", "The page didn't load")
                              : model.holdError == nil ? l.t("mihomo не запущен", "mihomo isn't running") : l.t("Proxy не поднялся", "The proxy didn't start"),
                              systemImage: "shield.slash")
                    } description: {
                        Text(model.holdError ?? l.t("Браузер ходит в сеть только через proxy. Нажмите ⌘R, чтобы поднять его.",
                                                    "The browser reaches the network only through the proxy. Press ⌘R to start it."))
                    } actions: {
                        Button(l.t("Повторить", "Retry")) { model.reload() }
                    }
                    .background(.background)
                } else if let error = model.error {
                    ContentUnavailableView(l.t("Страница не открылась", "The page didn't load"), systemImage: "exclamationmark.triangle",
                                           description: Text(error))
                        .background(.background)
                } else if model.blank {
                    BrowserStartPage(model: model, l: l)
                }
            }
        }
        .frame(minWidth: 640, minHeight: 420)
        .onAppear { editing = model.address }
        .onChange(of: model.id) {
            editing = model.address
            addressFocused = model.blank
        }
        .onChange(of: model.address) { if !addressFocused { editing = model.address } }
        .background {
            Button("") { model.reload() }.keyboardShortcut("r", modifiers: .command).hidden()
            Button("") { addressFocused = true }.keyboardShortcut("l", modifiers: .command).hidden()
            Button("") { tabs.new() }.keyboardShortcut("t", modifiers: .command).hidden()
            Button("") { tabs.close(model) }.keyboardShortcut("w", modifiers: .command).hidden()
            Button("") { tabs.step(1) }.keyboardShortcut(.tab, modifiers: .control).hidden()
            Button("") { tabs.step(-1) }.keyboardShortcut(.tab, modifiers: [.control, .shift]).hidden()
        }
        .navigationTitle(model.title.isEmpty ? l.t("Браузер через proxy", "Proxy browser") : model.title)
    }

    private func remoteRoute(_ t: RemoteMacTunnel) -> String {
        [t.macName, t.via.isEmpty ? nil : t.via, t.route?.exit].compactMap { $0 }.joined(separator: " · ")
    }

    /// Маршруты окна с портами. Закрытый сторожем выключен. Другой маршрут открывает эту страницу в своем окне:
    /// у каждого порта свое окно и свои cookie, сайт не свяжет два выхода.
    @ViewBuilder private var routeMenu: some View {
        let proxy = ProxyBrowser.shared.proxy
        let page = model.webView.url ?? URL(string: model.address)
        Section(l.t("Маршрут окна", "Window route")) {
            ForEach(BrowserRoute.pages(proxy, chrome: false), id: \.self) { route in
                let port = route.port(proxy)
                Button {
                    BrowserLauncher.open(page, chrome: false, route: route, proxy: proxy)
                } label: {
                    let text = route.label(l, proxy) + (route.blocked(proxy) ? l.t(", закрыт сторожем", ", closed by the watcher")
                                                         : port.map { "  :\($0)" } ?? "")
                    if route == model.route { Label(text, systemImage: "checkmark") } else { Text(text) }
                }
                .disabled(route == model.route || route.blocked(proxy) || port == nil)
            }
        }
        if ChromeProfile.app != nil {
            Divider()
            Button(l.t("Открыть в профиле \(ChromeProfile.name)", "Open in the \(ChromeProfile.name) profile")) {
                BrowserLauncher.open(page, chrome: true, route: model.route, proxy: proxy)
            }
        }
    }
}
