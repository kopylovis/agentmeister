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
    private var windows: [WindowKey: (window: NSWindow, model: BrowserModel, watch: AnyCancellable, close: AnyCancellable)] = [:]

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
    private static func storeId(for subscription: String) -> UUID {
        var bytes = Array(Insecure.MD5.hash(data: Data(("agentmeister-browser-" + subscription).utf8)))
        bytes[6] = (bytes[6] & 0x0F) | 0x30
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return NSUUID(uuidBytes: bytes) as UUID
    }

    /// port и via: порт и подписка вкладки, от которой пришла ссылка. Без них порт каскада.
    /// Без url окно открывается на стартовой странице выхода, а открытое просто выходит вперед.
    func open(_ url: URL?, port: Int? = nil, via: String? = nil) {
        if let url, offer(url) { return }
        let port = port ?? self.port
        if raise(.port(port), url) { return }
        let store = WKWebsiteDataStore(forIdentifier: via.map(Self.storeId(for:)) ?? Self.storeId)
        let model = BrowserModel(store: store, port: port, via: via, identity: BrowserIdentity.of(BrowserRoute(via: via), proxy))
        show(.port(port), model, url, frame: via.map { "ProxyBrowser-" + $0 } ?? "ProxyBrowser",
             title: L(lang).t("Браузер через proxy", "Proxy browser") + (via.map { " " + $0 } ?? ""))
    }

    /// Ссылка из вкладки другого Mac: страница идет через proxy того Mac, тем же выходом, что сессия. У каждого Mac
    /// и выхода свое окно и свои куки.
    func open(_ url: URL, tab: RemoteTab, mac: RemoteMac) {
        guard RemoteLinks.web(url.absoluteString) != nil else { return }
        let via = tab.browserVia, name = "mac-" + mac.id + "-" + via
        if raise(.mac(name), url) { return }
        let tunnel = RemoteMacTunnel(macName: mac.name, via: via) {
            let s = RemoteMacMode.shared.session
            return s?.mac.id == mac.id ? s : nil
        }
        // порт появится, когда тот Mac ответит. До этого идти некуда: запасного пути у окна нет
        let model = BrowserModel(store: WKWebsiteDataStore(forIdentifier: Self.storeId(for: name)), port: 1, remote: tunnel)
        show(.mac(name), model, url, frame: "ProxyBrowser-" + name, title: mac.name)
    }

    /// Открытое раньше окно выходит вперед и загружает страницу. false: такого нет.
    private func raise(_ key: WindowKey, _ url: URL?) -> Bool {
        guard let entry = windows[key] else { return false }
        // proxy мог упасть, пока окно стояло открытым
        entry.model.hold()
        if let url { entry.model.load(url) }
        entry.window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }

    private func show(_ key: WindowKey, _ model: BrowserModel, _ url: URL?, frame: String, title fallback: String) {
        model.holdsProxy = true
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 780),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.contentView = NSHostingView(rootView: BrowserView(model: model, l: L(lang)))
        window.setFrameAutosaveName(frame)
        if window.frame.origin == .zero { window.center() }
        window.title = fallback
        // NSHostingView в своем NSWindow не берет navigationTitle, заголовок для меню Window ставим сами
        let watch = model.$title.sink { [weak window] title in window?.title = title.isEmpty ? fallback : title }
        // окно закрыли: страница уходит вместе с ним, иначе звук играл бы дальше, а mihomo без сессий остановится.
        // Куки остаются в хранилище, следующее открытие создает окно заново
        let close = NotificationCenter.default.publisher(for: NSWindow.willCloseNotification, object: window)
            .sink { [weak self, weak model, weak window] _ in
                MainActor.assumeIsolated {
                    model?.close()
                    let closed = self?.windows.removeValue(forKey: key)
                    // AppKit еще закрывает это окно, отпускаем его после
                    DispatchQueue.main.async {
                        window?.contentView = nil
                        _ = closed
                    }
                }
            }
        windows[key] = (window, model, watch, close)
        model.hold()
        if let url { model.load(url) }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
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
        let script = """
        #!/bin/sh
        # Открывает ссылку во встроенном браузере Agentmeister, который ходит в сеть через mihomo.
        # Его ставит BROWSER во вкладках через proxy. Файл пишет приложение при запуске.
        for u in "$@"; do
          enc=$(/usr/bin/python3 -I -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$u") || exit 1
          # вкладка, из которой ссылка: приложение откроет ее через подписку этой вкладки
          /usr/bin/open "agentmeister://browse?url=$enc&tab=${AGENTMEISTER_TAB:-}" || exit 1
        done

        """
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
}

@MainActor
final class BrowserModel: NSObject, ObservableObject, WKNavigationDelegate, WKUIDelegate {
    let webView: WKWebView
    @Published var address = ""
    @Published var title = ""
    @Published var loading = false
    @Published var canBack = false
    @Published var canForward = false
    @Published var error: String?
    @Published var proxyUp = true
    /// mihomo поднимается для этого окна (нет ни одной сессии через proxy, ProxyHold).
    @Published var starting = false
    /// mihomo для окна не поднялся: текст ошибки от agentmeister proxy hold.
    @Published var holdError: String?
    /// Окно само держит mihomo, пока открыто (окна ProxyBrowser). Окно входа в агента не держит: mihomo
    /// держит команда входа.
    var holdsProxy = false
    private var holding = false
    private var ticket: ProxyHold.Ticket?
    private var pending: URL?
    var port: Int {
        didSet { applyProxy() }
    }
    /// false у окна диалога входа с маршрутом напрямую: страница идет мимо mihomo.
    let proxied: Bool
    /// Подписка окна, nil у каскада.
    let via: String?
    /// Окно ходит в сеть через другой Mac, а не через mihomo этого.
    let remote: RemoteMacTunnel?
    var route: BrowserRoute { BrowserRoute(via: via) }
    /// Пояс страны выхода, который видят страницы окна. Задается при создании окна. Язык WebKit остается
    /// системным, см. BrowserIdentity.install.
    private(set) var identity: BrowserIdentity

    init(store: WKWebsiteDataStore, port: Int, proxied: Bool = true, via: String? = nil,
         identity: BrowserIdentity = BrowserIdentity(), remote: RemoteMacTunnel? = nil) {
        self.port = port
        self.remote = remote
        self.proxied = proxied
        self.via = via
        self.identity = proxied ? BrowserIdentity(zone: identity.zone, language: nil) : BrowserIdentity()
        let config = WKWebViewConfiguration()
        config.websiteDataStore = store
        self.identity.install(in: config)
        // proxy WebKit касается только HTTP, а WebRTC шлет UDP напрямую и выдает сайту настоящий IP. Через proxy
        // RTCPeerConnection выключен. Публичного ключа нет, скрытый сеттер _setPeerConnectionEnabled: ищет KVC
        if proxied && config.preferences.responds(to: NSSelectorFromString("_setPeerConnectionEnabled:")) {
            config.preferences.setValue(false, forKey: "peerConnectionEnabled")
        }
        config.applicationNameForUserAgent = Self.safariName
        webView = WKWebView(frame: .zero, configuration: config)
        super.init()
        applyProxy()
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
    }

    /// Хвост user agent, как у Safari на этом Mac. Без него WebKit не называет браузер, и сайты отдают страницы для
    /// неизвестных: Google упрощенную, а вход в аккаунт не пускает.
    nonisolated static let safariName: String = {
        let safari = Bundle(path: "/Applications/Safari.app")?.infoDictionary?["CFBundleShortVersionString"] as? String
        let version = safari ?? "\(ProcessInfo.processInfo.operatingSystemVersion.majorVersion).0"
        return "Version/\(version) Safari/605.1.15"
    }()

    /// Поменять пояс страниц, например когда страна выхода стала известна уже после создания окна (вход из
    /// мастера). Действует со следующей загрузки страницы.
    func setIdentity(_ identity: BrowserIdentity) {
        let next = proxied ? BrowserIdentity(zone: identity.zone, language: nil) : BrowserIdentity()
        guard next != self.identity else { return }
        self.identity = next
        let controller = webView.configuration.userContentController
        controller.removeAllUserScripts()
        next.install(in: controller)
    }

    /// Весь трафик страницы идет через mihomo CONNECT, кроме localhost: туда агент принимает ответ входа.
    /// allowFailover выключен, так что без mihomo страница не откроется напрямую.
    private func applyProxy() {
        guard proxied else {
            webView.configuration.websiteDataStore.proxyConfigurations = []
            return
        }
        guard let p = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return }
        var proxy = ProxyConfiguration(httpCONNECTProxy: .hostPort(host: "127.0.0.1", port: p))
        proxy.allowFailover = false
        proxy.excludedDomains = ["localhost", "127.0.0.1", "::1"]
        webView.configuration.websiteDataStore.proxyConfigurations = [proxy]
    }

    /// Взять mihomo для окна. Страница, открытая до того, как он поднялся, загрузится потом, уже с поясом выхода.
    func hold() {
        guard proxied, holdsProxy, !holding else { return }
        holding = true
        starting = true
        holdError = nil
        if let remote { return hold(remote) }
        ticket = ProxyHold.shared.acquire(via: via, done: { [weak self] problem in
            guard let self else { return }
            self.starting = false
            if let problem {
                self.dropHold(problem)
                return
            }
            self.proxyUp = true
            // страна выхода могла смениться, а без сессий она и не была известна при создании окна
            self.setIdentity(BrowserIdentity.of(self.route, ProxyBrowser.shared.proxy))
            if let url = self.pending {
                self.pending = nil
                self.load(url)
            }
        }, lost: { [weak self] problem in
            // держатель умер после ready (выход не прошел проверку, mihomo упал): ⌘R и «Повторить» возьмут снова
            self?.dropHold(problem)
        })
    }

    /// Тот Mac открывает поток до своего mihomo и называет выход, потом страница грузится через локальный порт.
    private func hold(_ remote: RemoteMacTunnel) {
        Task { [weak self] in
            do {
                let port = try await remote.start()
                // окно закрыли, пока тот Mac отвечал
                guard let self, self.holding else { return remote.stop() }
                self.starting = false
                self.proxyUp = true
                if self.port != port { self.port = port }
                self.setIdentity(BrowserIdentity(zone: remote.route?.zone, language: nil))
                if let url = self.pending {
                    self.pending = nil
                    self.load(url)
                }
            } catch {
                if let self, self.holding { self.dropHold(Self.problem(error)) }
            }
        }
    }

    static func problem(_ error: Error) -> String {
        let code = if case RemoteMacError.refused(let code) = error { code } else { "link" }
        return RemoteMacText.refusal(code, L(ProxyBrowser.shared.lang))
    }

    /// Слушает ли proxy этого окна. Локальный порт другого Mac не трогаем: каждое соединение к нему это поток там.
    private var reachable: Bool { !proxied || remote?.running ?? ProxyBrowser.listening(port) }

    private func dropHold(_ problem: String) {
        holding = false
        starting = false
        ticket = nil
        holdError = problem
        proxyUp = false
    }

    /// Конец окна. Пустая страница вытесняет открытую вместе со всем, что в ней играло, в том числе картинку в картинке.
    func close() {
        unhold()
        webView.stopLoading()
        webView.pauseAllMediaPlayback(completionHandler: nil)
        webView.closeAllMediaPresentations(completionHandler: nil)
        webView.loadHTMLString("", baseURL: nil)
    }

    func unhold() {
        remote?.stop()
        guard holding else { return }
        holding = false
        starting = false
        pending = nil
        ProxyHold.shared.release(ticket)
        ticket = nil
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

    func load(_ url: URL) {
        address = url.absoluteString
        error = nil
        if refusesLoopback(url) { return }
        if holdsProxy && proxied && (!holding || starting) {
            pending = url
            hold()
            return
        }
        proxyUp = reachable
        guard proxyUp else { return }
        webView.load(URLRequest(url: url))
    }

    /// Строка адреса: полный адрес, домен или поиск не нужен, достаточно дописать https://.
    func go(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return }
        let withScheme = trimmed.contains("://") ? trimmed : "https://" + trimmed
        if let url = URL(string: withScheme) { load(url) }
    }

    func reload() {
        // страница, которая не дождалась proxy, важнее той, что открыта до нее
        if holdsProxy && proxied && !holding, let url = pending ?? webView.url ?? URL(string: address) {
            load(url)
            return
        }
        if holdsProxy && proxied && !holding {
            hold()
            return
        }
        proxyUp = reachable
        guard proxyUp else { return }
        if webView.url == nil, let url = URL(string: address) { webView.load(URLRequest(url: url)) } else { webView.reload() }
    }

    private func sync() {
        if let url = webView.url { address = url.absoluteString }
        title = webView.title ?? ""
        loading = webView.isLoading
        canBack = webView.canGoBack
        canForward = webView.canGoForward
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) { error = nil; sync() }
    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) { sync() }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { sync() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { fail(error) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { fail(error) }

    private func fail(_ err: Error) {
        sync()
        let ns = err as NSError
        if ns.domain == NSURLErrorDomain && ns.code == NSURLErrorCancelled { return }
        proxyUp = reachable
        error = err.localizedDescription
        // страница упала, потому что тот Mac больше не пускает или связи нет: сказать это, а не код WebKit
        if let remote {
            let wanted = ns.userInfo[NSURLErrorFailingURLErrorKey] as? URL
            Task { [weak self] in
                do { try await remote.probe() } catch {
                    guard let self, self.holding, self.error != nil else { return }
                    // «Повторить» откроет ее, а не страницу, которая была до нее
                    self.pending = wanted
                    self.dropHold(Self.problem(error))
                }
            }
        }
    }

    /// http и https остаются здесь. Остальные схемы (приложения, mailto) отдаются системе, как в обычном браузере.
    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased() else { return .allow }
        if remote != nil, Self.loopback(url) {
            if action.targetFrame?.isMainFrame ?? true { _ = refusesLoopback(url) }
            return .cancel
        }
        if ["http", "https", "about", "blob", "data"].contains(scheme) { return .allow }
        // другие схемы запускают приложения на Mac: только по клику пользователя в основном окне страницы,
        // только после вопроса, и никогда file:
        guard scheme != "file", action.navigationType == .linkActivated, action.targetFrame?.isMainFrame ?? true else { return .cancel }
        let alert = NSAlert()
        alert.messageText = "Open \(scheme): link?"
        alert.informativeText = url.absoluteString
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Open")
        if alert.runModal() == .alertSecondButtonReturn { NSWorkspace.shared.open(url) }
        return .cancel
    }

    /// target=_blank и window.open открываются в этом же окне.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for action: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        if let url = action.request.url { webView.load(URLRequest(url: url)) }
        return nil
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
        VStack(spacing: 14) {
            Text(l.t("ВЫХОД В СЕТЬ", "NETWORK EXIT")).font(.system(size: 12, weight: .medium)).kerning(1).foregroundStyle(Ink.faint)
            // IP и сервер app-state знает только у каскада, у подписки только страну
            Text(route == .cascade ? proxy?.ip ?? route.title(l) : route.title(l))
                .font(.system(size: 40, weight: .semibold))
                .textSelection(.enabled)
            HStack(spacing: 8) {
                if let exit = route.exit(proxy) { chip(exit, Ink.teal, Ink.tealChip) }
                if route == .cascade, let node = proxy?.node { chip(node, Ink.text2, Ink.chip) }
                if route == .cascade, let current = proxy?.current { chip(current, Ink.text2, Ink.chip) }
                chip("127.0.0.1:\(model.port)", Ink.text2, Ink.chip)
            }
            // пояс, который видят сайты: как у сессий через этот выход
            if let zone = model.identity.zone {
                Label(zone, systemImage: "clock").font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            Text(l.t("Адрес вводится в строке сверху, ⌘L", "Type an address in the bar above, ⌘L"))
                .font(.system(size: 12))
                .foregroundStyle(Ink.faint)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(.background)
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
                        Button { model.loading ? model.webView.stopLoading() : model.reload() } label: {
                            Image(systemName: model.loading ? "xmark" : "arrow.clockwise").frame(width: 28, height: 24)
                        }
                    }
                    .buttonStyle(.hover(8))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
                }
                TextField(l.t("Адрес", "Address"), text: $editing)
                    .textFieldStyle(.plain)
                    .focused($addressFocused)
                    .onSubmit { model.go(editing); addressFocused = false }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .glassEffect(.regular, in: .capsule)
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
            if model.loading {
                ProgressView().progressViewStyle(.linear).controlSize(.small)
            } else {
                Divider()
            }
            ZStack {
                WebViewHost(webView: model.webView)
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
                } else if model.address.isEmpty && !model.loading {
                    BrowserStartPage(model: model, l: l)
                }
            }
        }
        .frame(minWidth: 640, minHeight: 420)
        .onAppear { editing = model.address }
        .onChange(of: model.address) { if !addressFocused { editing = model.address } }
        .background {
            Button("") { model.reload() }.keyboardShortcut("r", modifiers: .command).hidden()
            Button("") { addressFocused = true }.keyboardShortcut("l", modifiers: .command).hidden()
        }
        .navigationTitle(model.title.isEmpty ? l.t("Браузер через proxy", "Proxy browser") : model.title)
    }

    private func remoteRoute(_ t: RemoteMacTunnel) -> String {
        [t.macName, t.via.isEmpty ? l.t("каскад", "cascade") : t.via, t.route?.exit].compactMap { $0 }.joined(separator: " · ")
    }

    /// Маршруты окна с портами. Закрытый сторожем выключен. Другой маршрут открывает эту страницу в своем окне:
    /// у каждого порта свое окно и свои cookie, сайт не свяжет два выхода.
    @ViewBuilder private var routeMenu: some View {
        let proxy = ProxyBrowser.shared.proxy
        let page = model.webView.url ?? URL(string: model.address)
        Section(l.t("Маршрут окна", "Window route")) {
            ForEach(BrowserRoute.choices(proxy, chrome: false), id: \.self) { route in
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
