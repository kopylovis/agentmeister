import AppKit
import SwiftUI

/// Маршрут страниц, входа и обновления агентов: каскад по подпискам, одна подписка или напрямую. Напрямую бывает только
/// профиль Chrome: встроенное окно ходит в сеть только через mihomo. Страницы браузера каскадом не ходят (page).
enum BrowserRoute: Hashable {
    case cascade, subscription(String), direct

    /// Подписка маршрута, nil у каскада и прямого.
    var via: String? {
        if case .subscription(let name) = self { return name }
        return nil
    }

    init(via: String?) {
        self = via.map { .subscription($0) } ?? .cascade
    }

    /// Из чего выбирать браузеру: подписки и напрямую для Chrome. Каскада нет: он посреди входа на сайт уходил в другую
    /// страну. Когда подписка одна, своего порта у нее нет, и ее маршрут это общий порт.
    static func pages(_ proxy: AppState.Proxy?, chrome: Bool) -> [BrowserRoute] {
        let all = choices(proxy, chrome: chrome)
        return proxy?.choices.isEmpty == false ? all.filter { $0 != .cascade } : all
    }

    /// Подписка браузера: выбранная для него или для всех, а без выбора первая. Сервер в ней не ответил, и на другую
    /// подписку браузер сам не перейдет. Каскад, когда подписка одна.
    static func home(_ proxy: AppState.Proxy?) -> BrowserRoute {
        guard let proxy, let first = proxy.choices.first else { return .cascade }
        // «по очереди» у браузера осталось от прежних версий: это то же, что без своего выбора
        let own = proxy.routes?[RouteTarget.browser.rawValue].flatMap { $0 == "vps" ? nil : $0 }
        let name = own.map { $0.hasPrefix("vps:") ? String($0.dropFirst(4)) : "" } ?? proxy.defaultSubscription
        return .subscription(proxy.choices.first { $0.name == name }?.name ?? first.name)
    }

    /// Каким маршрутом открыть страницу: у сессии на каскаде это подписка браузера, остальные идут своим.
    func page(_ proxy: AppState.Proxy?) -> BrowserRoute { self == .cascade ? Self.home(proxy) : self }

    /// Из чего выбирать: каскад, подписки, если их больше одной, и напрямую для Chrome. Без настроенного proxy
    /// только напрямую.
    static func choices(_ proxy: AppState.Proxy?, chrome: Bool) -> [BrowserRoute] {
        guard proxy?.configured == true else { return chrome ? [.direct] : [] }
        return [.cascade] + (proxy?.choices.map { .subscription($0.name) } ?? []) + (chrome ? [.direct] : [])
    }

    /// Маршрут обновления агентов: проверка версий, загрузка и обновление перед перезапуском. Без своего в настройках
    /// вкладка обновляет агента своим маршрутом (tab), остальное идет каскадом.
    static func updates(_ proxy: AppState.Proxy?, tab: BrowserRoute? = nil) -> BrowserRoute {
        guard let proxy, proxy.configured else { return tab ?? .direct }
        switch proxy.routes?[UpdateRouteMenu.target] {
        case "direct": return .direct
        case "vps": return .cascade
        case let own? where own.hasPrefix("vps:"): return .subscription(String(own.dropFirst(4)))
        default: return tab ?? .cascade
        }
    }

    func title(_ l: L) -> String {
        switch self {
        case .cascade: return l.t("Каскад", "Cascade")
        case .subscription(let name): return name
        case .direct: return l.directly
        }
    }

    /// Страна выхода: у каскада по ответу mihomo, у подписки через ее порт или из ее настройки.
    func exit(_ proxy: AppState.Proxy?) -> String? {
        switch self {
        case .cascade: return proxy?.exit
        case .subscription(let name):
            let sub = proxy?.subscriptions?.first { $0.name == name }
            return sub?.exit ?? sub?.country?.uppercased()
        case .direct: return nil
        }
    }

    /// Порт mihomo. Nil у прямого и у подписки, которой больше нет.
    @MainActor func port(_ proxy: AppState.Proxy?) -> Int? {
        switch self {
        case .direct: return nil
        case .cascade, .subscription:
            guard let proxy else { return ProxyBrowser.shared.port }
            return proxy.port(for: via)
        }
    }

    /// Сторож закрыл маршрут: ни один живой сервер не выходит в нужной стране.
    func blocked(_ proxy: AppState.Proxy?) -> Bool {
        self != .direct && proxy?.isBlocked(via) == true
    }

    /// Имя маршрута: с одной подпиской каскада по сути нет, и он называется ею.
    func name(_ l: L, _ proxy: AppState.Proxy?) -> String {
        if self == .cascade, let subs = proxy?.subscriptions, subs.count == 1 { return subs[0].name }
        return title(l)
    }

    /// Подпись в переключателе и меню: имя и страна выхода.
    func label(_ l: L, _ proxy: AppState.Proxy?) -> String {
        name(l, proxy) + (exit(proxy).map { " · " + $0 } ?? "")
    }
}

/// agentmeister://browse. Его шлют помощник BROWSER во вкладке через proxy, команда agentmeister browse и
/// MCP-инструмент open_browser. url страница (без него стартовая страница выхода), tab вкладка, откуда пришел
/// запрос, via имя подписки (без него маршрут вкладки, cascade прежних версий это подписка браузера), place=chrome профиль Chrome, place=auto (его шлет
/// помощник BROWSER) место страниц агента из настроек. Мимо proxy ссылка
/// не открывает: ее может прислать агент из песочницы, а tab он пишет сам. Напрямую только из листа ⌘⇧B.
struct BrowseRequest: Equatable {
    var url: URL?
    var tab: UUID?
    /// Nil значит маршрут вкладки.
    var route: BrowserRoute?
    var chrome = false
    /// Страницу открыл агент через BROWSER: место берется из его настройки.
    var auto = false

    static func parse(_ link: URL) -> BrowseRequest? {
        guard link.scheme == "agentmeister", link.host() == "browse" else { return nil }
        let items = URLComponents(url: link, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return parse { name in items.first { $0.name == name }?.value }
    }

    /// Тот же запрос файлом: строгой сессии open закрыт, и agentmeister browse с помощником BROWSER кладут его в
    /// папку запросов вкладок. Вкладка в нем называется from, как у остальных запросов.
    static func parse(file: [String: Any]) -> BrowseRequest? {
        parse { name in file[name == "tab" ? "from" : name] as? String }
    }

    private static func parse(_ field: (String) -> String?) -> BrowseRequest? {
        func value(_ name: String) -> String? { field(name).flatMap { $0.isEmpty ? nil : $0 } }
        var request = BrowseRequest()
        if let raw = value("url") {
            guard let target = URL(string: raw), ["http", "https"].contains(target.scheme?.lowercased() ?? "") else { return nil }
            request.url = target
        }
        request.tab = value("tab").flatMap { UUID(uuidString: $0) }
        request.chrome = value("place") == "chrome"
        request.auto = value("place") == "auto"
        if let via = value("via") {
            // имя подписки попадает в имя папки профиля Chrome: только как у proxy add, без путей
            guard via == "cascade" || via.range(of: #"^[a-z][a-z0-9-]{0,19}\z"#, options: .regularExpression) != nil
            else { return nil }
            request.route = via == "cascade" ? .cascade : .subscription(via)
        }
        return request
    }

    /// Открыть ли в профиле Chrome. Страница от BROWSER идет туда, только если Chrome выбран для страниц агента. С
    /// "Браузером по умолчанию" BROWSER во вкладке не ставится, а вкладка, открытая до этого выбора, получает
    /// встроенное окно: запрос агента мимо proxy не уходит. Вход в агента тоже во встроенном окне, как ссылки по
    /// клику из вкладки входа.
    func inChrome(agentPlace: LinkPlace, signIn: Bool) -> Bool {
        chrome || (auto && agentPlace == .chrome && !signIn)
    }

    /// Маршрут с учетом вкладки. Nil значит не открывать: подписки больше нет.
    @MainActor func resolve(tabProxied: Bool, tabVia: String?, proxy: AppState.Proxy?) -> BrowserRoute? {
        let route = (self.route ?? BrowserRoute(via: tabProxied ? tabVia : nil)).page(proxy)
        if route == .direct { return nil }
        if proxy != nil, route.port(proxy) == nil { return nil }
        return route
    }
}

@MainActor
enum BrowserLauncher {
    /// Открыть браузер. url nil открывает стартовую страницу выхода во встроенном окне или пустой профиль Chrome.
    static func open(_ url: URL?, chrome: Bool, route: BrowserRoute, proxy: AppState.Proxy?) {
        let route = route.page(proxy)
        if route == .direct {
            if ChromeProfile.app != nil {
                ChromeProfile.open(url, profile: ChromeProfile.profile(.direct), proxyPort: nil)
            } else if let url {
                NSWorkspace.shared.open(url)
            }
            return
        }
        guard let port = route.port(proxy) else { return }
        // без Chrome остается встроенное окно: браузер системы ушел бы мимо proxy
        if chrome, ChromeProfile.app != nil {
            // у каждой подписки свой профиль: --proxy-server Chrome берет только при первом запуске профиля
            ChromeProfile.open(url, profile: ChromeProfile.profile(route), proxyPort: port,
                               via: route.via, identity: BrowserIdentity.of(route, proxy))
        } else {
            ProxyBrowser.shared.open(url, port: port, via: route.via)
        }
    }
}

/// ⌘⇧B: новое окно браузера без ссылки. Где открыть (окно Agentmeister или профиль Chrome) плитками, маршрут
/// переключателем. ←→ меняют место, ⇥ маршрут, ⌘L ставит курсор в адрес, ↩ открывает.
struct NewBrowserSheet: View {
    @EnvironmentObject var backend: Backend
    @Environment(\.dismiss) private var dismiss

    @State private var chrome = false
    /// nil, пока маршрут не выбран: у браузера в настройках "спрашивать каждый раз".
    @State private var route: BrowserRoute?
    @State private var text = ""
    @State private var ready = false
    @FocusState private var addressFocused: Bool

    var l: L { L(backend.state.lang) }
    private var proxy: AppState.Proxy? { backend.state.proxy }
    private var proxyReady: Bool { proxy?.configured == true }
    private var chromeName: String? { ChromeProfile.app != nil ? ChromeProfile.name : nil }
    private var routes: [BrowserRoute] { BrowserRoute.pages(proxy, chrome: chrome) }
    private var typedBad: Bool { !text.trimmingCharacters(in: .whitespaces).isEmpty && BrowserAddress.url(text) == nil }
    private var canOpen: Bool {
        guard let route else { return false }
        return routes.contains(route) && !route.blocked(proxy) && !typedBad
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            Text(l.t("Новое окно браузера", "New browser window")).font(.system(size: 17, weight: .semibold))
            HStack(spacing: 12) {
                tile(false, icon: "macwindow", title: l.t("Окно Agentmeister", "Agentmeister window"),
                     detail: l.t("WebKit, у каждой подписки свои cookie", "WebKit, each subscription keeps its own cookies"))
                    .disabled(!proxyReady)
                if let chromeName {
                    tile(true, icon: "globe", title: l.t("Профиль \(chromeName)", "\(chromeName) profile"),
                         detail: l.t("отдельный профиль на каждый маршрут", "a separate profile per route"))
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                Text(l.route).font(.system(size: 12)).foregroundStyle(Ink.label).padding(.horizontal, 4)
                if routes.count > 1 {
                    SegmentedCapsule(selection: $route, options: routes.map { r in
                        (Optional(r), r.label(l, proxy), r == .direct ? Ink.direct : Ink.teal)
                    })
                }
                Text(note)
                    .font(.system(size: 12))
                    .foregroundStyle(route.map { $0 == .direct || $0.blocked(proxy) } ?? true ? Ink.amber : Ink.teal)
                    .padding(.horizontal, 4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 6) {
                TextField(l.t("Адрес", "Address"), text: $text,
                          prompt: Text(l.t("адрес или запрос, можно оставить пустым", "address or search, can be left empty")))
                    .textFieldStyle(.plain)
                    .focused($addressFocused)
                    .onSubmit { if canOpen { open() } }
                    .padding(.horizontal, 14)
                    .frame(height: 32)
                    .background(Capsule().fill(Ink.field))
                    .overlay(Capsule().strokeBorder(typedBad ? Ink.redBorder : Ink.fieldBorder))
                    .accessibilityLabel(l.t("Адрес", "Address"))
                Text(chrome ? l.t("пустой адрес откроет новую вкладку профиля", "an empty address opens a new profile tab")
                     : l.t("пустой адрес откроет страницу выхода, на ней видно, куда выходит окно",
                           "an empty address opens the exit page that shows where the window goes out"))
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.faint)
                    .padding(.horizontal, 4)
            }
            HStack(spacing: 16) {
                if chromeName != nil && proxyReady { Text("←→ " + l.t("где", "where")) }
                if routes.count > 1 { Text("⇥ " + l.route.lowercased()) }
                Text("⌘L " + l.t("адрес", "address"))
                Button("esc " + l.t("закрыть", "close")) { dismiss() }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                PillButton(title: l.t("Открыть  ↩", "Open  ↩"), prominent: true) { open() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(!canOpen)
                    .fixedSize()
            }
            .font(.system(size: 11))
            .foregroundStyle(Ink.faint)
        }
        .padding(24)
        .frame(width: 560)
        .background(OutsideClickMonitor { dismiss() })
        // стрелки и ⇥ как сочетания, пока курсор не в адресе: в поле они двигают курсор и фокус
        .background {
            Group {
                Button("") { pick(!chrome) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("") { pick(!chrome) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("") { step() }.keyboardShortcut(.tab, modifiers: [])
            }
            .disabled(addressFocused)
            .opacity(0)
            .accessibilityHidden(true)
            Button("") { addressFocused = true }.keyboardShortcut("l", modifiers: .command).opacity(0).accessibilityHidden(true)
        }
        .onAppear(perform: preselect)
        // лист отдает фокус полю адреса сам, тогда ←→ и ⇥ не работали бы. Курсор в адрес ставит ⌘L или клик
        .task { addressFocused = false }
        .onChange(of: chrome) { if let route, !routes.contains(route) { self.route = defaultRoute() } }
    }

    private func tile(_ value: Bool, icon: String, title: String, detail: String) -> some View {
        let on = chrome == value
        return Button { pick(value) } label: {
            VStack(spacing: 6) {
                Image(systemName: icon).font(.system(size: 24)).foregroundStyle(Ink.teal).padding(.bottom, 2)
                Text(title).font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.text)
                Text(detail)
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.muted)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .frame(height: 120)
            .background(RoundedRectangle(cornerRadius: 16).fill(on ? Color.accentColor.opacity(0.22) : Ink.card))
            .overlay(RoundedRectangle(cornerRadius: 16)
                .strokeBorder(on ? Color.accentColor : Ink.buttonBorder, lineWidth: on ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var note: String {
        if routes.isEmpty { return l.t("proxy не настроен, а встроенное окно ходит только через него", "the proxy isn't set up, and the built-in window only goes through it") }
        guard let route else { return chrome ? l.t("Выбери маршрут: подписку или напрямую", "Pick a route: a subscription or direct")
            : l.t("Выбери подписку", "Pick a subscription") }
        if route == .direct { return l.t("сеть системы, сайт увидит настоящий IP", "the system network, the site sees your real IP") }
        if route.blocked(proxy) {
            return l.t("маршрут закрыт сторожем: нет живого сервера в нужной стране", "the watcher closed this route: no live server in the right country")
        }
        let port = route.port(proxy) ?? ProxyBrowser.shared.port
        var line = route == .cascade
            ? l.t("сеть через 127.0.0.1:\(port), при отказе сервера mihomo берет следующий", "network via 127.0.0.1:\(port), mihomo moves to the next server if one fails")
            : l.t("сеть через 127.0.0.1:\(port), только серверы подписки \(route.title(l))", "network via 127.0.0.1:\(port), only servers of the \(route.title(l)) subscription")
        if chrome { line += l.t(", WebRTC мимо proxy выключен", ", WebRTC outside the proxy is off") }
        return line
    }

    private func pick(_ value: Bool) {
        guard value ? chromeName != nil : proxyReady else { return }
        chrome = value
    }

    private func step() {
        guard !routes.isEmpty else { return }
        let index = route.flatMap { routes.firstIndex(of: $0) } ?? -1
        route = routes[(index + 1) % routes.count]
    }

    private func preselect() {
        guard !ready else { return }
        ready = true
        if !proxyReady { chrome = chromeName != nil }
        // напрямую умеет только Chrome: встроенное окно ходит лишь через proxy
        if backend.state.route(for: .browser) == "direct" && chromeName != nil { chrome = true }
        route = defaultRoute()
    }

    /// Маршрут браузера по умолчанию из настроек proxy. Спрашивать: не выбран, если есть из чего выбирать.
    private func defaultRoute() -> BrowserRoute? {
        let choice = backend.state.route(for: .browser)
        let wanted: BrowserRoute? = switch choice {
        case "ask": nil
        case "direct": .direct
        default: BrowserRoute.home(proxy)
        }
        if let wanted, routes.contains(wanted) { return wanted }
        return wanted == nil && routes.count > 1 ? nil : routes.first
    }

    private func open() {
        guard canOpen else { return }
        let url = BrowserAddress.url(text)
        let proxy = proxy
        dismiss()
        guard let route else { return }
        BrowserLauncher.open(url, chrome: chrome, route: route, proxy: proxy)
    }
}
