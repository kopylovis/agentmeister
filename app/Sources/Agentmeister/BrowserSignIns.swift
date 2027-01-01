import AppKit
import SwiftUI
import WebKit

/// Где лежат входы на сайты: хранилище окна Agentmeister или папка отдельного профиля.
struct SignIns: Identifiable, Equatable {
    enum Kind: Equatable {
        /// Окно Agentmeister с маршрутом этого Mac.
        case window(BrowserRoute)
        /// Окно, которое ходит через proxy другого Mac.
        case mac(name: String, via: String)
        /// Хранилище окна, про которое уже не узнать, чье оно: подписку или другой Mac убрали.
        case lostWindow
        /// Отдельный профиль: браузер (bundle id и имя) и маршрут.
        case profile(browser: String, name: String, route: BrowserRoute)
        /// Папка прежних версий, приложение ей больше не пользуется.
        case old
    }

    let kind: Kind
    let path: String
    /// Хранилище WebKit, у папок профилей nil.
    var store: UUID? = nil
    var open = false
    var bytes: Int? = nil

    var id: String { path }

    func title(_ l: L) -> String {
        let window = l.t("Окно Agentmeister", "Agentmeister window")
        switch kind {
        case .window(let route): return window + " · " + route.title(l)
        case .mac(let name, let via): return window + " · " + name + (via.isEmpty ? "" : " · " + via)
        case .lostWindow: return window + " · " + l.t("прежнее", "former")
        case .profile(_, let name, let route): return name + " · " + route.title(l)
        case .old: return (path as NSString).lastPathComponent
        }
    }

    /// Чей это профиль по имени папки, обратное к ChromeProfile.dir. Имя подписки может кончаться как имя браузера,
    /// поэтому сначала точные имена известных подписок. Nil: такой папки приложение не делает.
    static func profile(of folder: String, subscriptions: [String]) -> Kind? {
        func suffix(_ b: (id: String, name: String)) -> String { b.id == ChromeProfile.known[0].id ? "" : "-" + b.name.lowercased() }
        let routes = [BrowserRoute.direct, .cascade] + subscriptions.map { .subscription($0) }
        for browser in ChromeProfile.known {
            if let route = routes.first(where: { ChromeProfile.profile($0) + suffix(browser) == folder }) {
                return .profile(browser: browser.id, name: browser.name, route: route)
            }
        }
        let start = ChromeProfile.profile(.cascade) + "-"
        guard folder.hasPrefix(start) else { return nil }
        var via = String(folder.dropFirst(start.count))
        let browser = ChromeProfile.known.dropFirst().first { via.hasSuffix(suffix($0)) } ?? ChromeProfile.known[0]
        via.removeLast(suffix(browser).count)
        return via.isEmpty ? nil : .profile(browser: browser.id, name: browser.name, route: .subscription(via))
    }

    /// Папки профилей в root. Ссылки и чужие имена пропускаем.
    static func profiles(root: String, subscriptions: [String]) -> [SignIns] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: root)) ?? []).sorted().compactMap { folder in
            let path = (root as NSString).appendingPathComponent(folder)
            guard folder.hasPrefix("chrome-"),
                  (try? fm.attributesOfItem(atPath: path))?[.type] as? FileAttributeType == .typeDirectory else { return nil }
            return SignIns(kind: profile(of: folder, subscriptions: subscriptions) ?? .old, path: path,
                           open: ChromeProfile.runningPid(path) != nil)
        }
    }

    /// Сколько папка занимает на диске.
    static func size(_ path: String) -> Int {
        let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .isRegularFileKey]
        guard let files = FileManager.default.enumerator(at: URL(fileURLWithPath: path), includingPropertiesForKeys: Array(keys)) else { return 0 }
        var sum = 0
        for case let file as URL in files {
            guard let v = try? file.resourceValues(forKeys: keys), v.isRegularFile == true else { continue }
            sum += v.totalFileAllocatedSize ?? 0
        }
        return sum
    }
}

/// Список профилей и входов раздела «Браузер»: размер, открыт ли, очистка.
@MainActor
final class SignInsModel: ObservableObject {
    @Published private(set) var items: [SignIns] = []
    /// Что сейчас очищается.
    @Published private(set) var busy: Set<String> = []
    @Published private(set) var problem: String?

    func load(_ proxy: AppState.Proxy?) async {
        if Demo.active { items = Self.sample; return }
        let subscriptions = proxy?.subscriptions?.map(\.name) ?? []
        var found = ProxyBrowser.shared.stores(subscriptions) + SignIns.profiles(root: ChromeProfile.root, subscriptions: subscriptions)
        for i in found.indices { found[i].bytes = items.first { $0.id == found[i].id }?.bytes }
        items = found
        for item in found {
            let bytes = await Task.detached(priority: .utility) { SignIns.size(item.path) }.value
            if let i = items.firstIndex(where: { $0.id == item.id }) { items[i].bytes = bytes }
        }
    }

    /// Стереть входы. Открытый профиль сначала закрывается: из-под работающего браузера папку не убрать.
    func clear(_ item: SignIns, _ proxy: AppState.Proxy?, _ l: L) async {
        guard !Demo.active, busy.insert(item.id).inserted else { return }
        problem = nil
        do {
            if let store = item.store {
                if item.kind == .lostWindow {
                    try await WKWebsiteDataStore.remove(forIdentifier: store)
                } else {
                    await WKWebsiteDataStore(forIdentifier: store)
                        .removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
                }
            } else if await ChromeProfile.close(item.path) {
                let path = item.path
                try await Task.detached { try FileManager.default.removeItem(atPath: path) }.value
            } else {
                problem = l.t("\(item.title(l)) не закрылся, поэтому не очищен. Закрой его и попробуй снова.",
                              "\(item.title(l)) didn't close, so it wasn't cleared. Close it and try again.")
            }
        } catch {
            problem = l.t("Не вышло очистить \(item.title(l)): \(error.localizedDescription)",
                          "Couldn't clear \(item.title(l)): \(error.localizedDescription)")
        }
        busy.remove(item.id)
        await load(proxy)
    }

    private static var sample: [SignIns] {
        [SignIns(kind: .window(.cascade), path: "/demo/window", store: UUID(), bytes: 46_000_000),
         SignIns(kind: .profile(browser: "com.google.Chrome", name: "Chrome", route: .cascade), path: "/demo/chrome", open: true, bytes: 678_000_000),
         SignIns(kind: .profile(browser: "com.google.Chrome", name: "Chrome", route: .subscription("backup")), path: "/demo/backup", bytes: 218_000_000),
         SignIns(kind: .old, path: "/demo/chrome-signin-proxy", bytes: 34_000_000)]
    }
}

/// Раздел «Браузер»: что приложение хранит о входах на сайты, и как это убрать.
struct SignInsSection: View {
    let proxy: AppState.Proxy?
    let l: L
    @StateObject private var model = SignInsModel()
    @State private var clearing: SignIns?

    var body: some View {
        GlassSection {
            SettingsHeading(l.t("Профили и входы", "Profiles and sign-ins"))
            Note(text: l.t("Входы на сайты лежат отдельно у каждого маршрута: в окне Agentmeister и в отдельном профиле.",
                           "Site sign-ins are kept apart for every route: in the Agentmeister window and in the separate profile."))
            ForEach(model.items) { item in
                SettingsRow(item.title(l), detail(item), titleFont: .system(size: 13)) {
                    HStack(spacing: 8) {
                        if canOpen(item) {
                            Button(l.t("Открыть", "Open")) { open(item) }
                                .buttonStyle(PillStyle(small: true))
                                .accessibilityLabel(l.t("Открыть \(item.title(l))", "Open \(item.title(l))"))
                        }
                        if model.busy.contains(item.id) {
                            ProgressView().controlSize(.small)
                        } else {
                            Button(removes(item) ? l.t("Удалить…", "Delete…") : l.t("Очистить…", "Clear…")) { clearing = item }
                                .buttonStyle(PillStyle(small: true))
                                .accessibilityLabel(l.t("Очистить \(item.title(l))", "Clear \(item.title(l))"))
                        }
                    }
                }
            }
            if model.items.isEmpty {
                Text(l.t("Пока пусто: ни окно, ни профиль не открывали.", "Nothing yet: neither the window nor a profile has been opened."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            if let problem = model.problem {
                Text(problem).font(.system(size: 12)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: proxy?.subscriptions?.map(\.name)) { await model.load(proxy) }
        // профиль открыли или закрыли в другом окне
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in Task { await model.load(proxy) } }
        .confirmationDialog(clearing.map { removes($0) ? l.t("Удалить \($0.title(l))?", "Delete \($0.title(l))?") : l.t("Очистить \($0.title(l))?", "Clear \($0.title(l))?") } ?? "",
                            isPresented: Binding(get: { clearing != nil }, set: { if !$0 { clearing = nil } }), presenting: clearing) { item in
            Button(item.open && item.store == nil ? l.t("Закрыть профиль и очистить", "Close the profile and clear it")
                   : removes(item) ? l.t("Удалить", "Delete") : l.t("Очистить", "Clear"), role: .destructive) {
                Task { await model.clear(item, proxy, l) }
            }
        } message: { Text(warning($0)) }
    }

    /// Больше не нужное удаляется целиком, остальное заведется заново при следующем открытии.
    private func removes(_ item: SignIns) -> Bool { item.kind == .old || item.kind == .lostWindow }

    /// Подписки маршрута больше нет.
    /// Входы каскада остались от прежних версий: страницы им больше не ходят.
    private func retired(_ route: BrowserRoute) -> Bool { route.page(proxy) != route }

    private func gone(_ route: BrowserRoute) -> Bool { route != .direct && proxy != nil && route.port(proxy) == nil }

    private func detail(_ item: SignIns) -> String {
        var parts = [item.bytes.map(l.bytes) ?? l.t("считаю размер", "measuring")]
        if item.open { parts.append(l.t("открыт сейчас", "open now")) }
        switch item.kind {
        case .window(let route), .profile(_, _, let route):
            if retired(route) { parts.append(l.t("браузер каскадом больше не ходит", "the browser no longer uses the cascade")) }
            if gone(route) { parts.append(l.t("подписки больше нет", "the subscription is gone")) }
        case .lostWindow: parts.append(l.t("от убранной подписки или другого Mac", "from a removed subscription or another Mac"))
        case .old: parts.append(l.t("папка прежней версии, больше не нужна", "a folder of an earlier version, no longer used"))
        case .mac: break
        }
        return parts.joined(separator: " · ")
    }

    private func warning(_ item: SignIns) -> String {
        if item.store != nil {
            return l.t("Сотрутся входы, cookie и кеш сайтов. Вернуть их нельзя, на сайты придется войти заново.",
                       "Sign-ins, cookies and site caches go away. This can't be undone, you'll have to sign in to the sites again.")
        }
        return l.t("Сотрется весь профиль: входы, cookie, история, закладки, расширения и пароли, сохраненные в нем. Вернуть их нельзя.",
                   "The whole profile goes away: sign-ins, cookies, history, bookmarks, extensions and passwords saved in it. This can't be undone.")
    }

    private func canOpen(_ item: SignIns) -> Bool {
        switch item.kind {
        case .window(let route): return !retired(route) && route.port(proxy) != nil
        // ключи и имя папки приложение считает для выбранного браузера
        case .profile(let browser, _, let route): return ChromeProfile.chosen?.id == browser && !retired(route) && (route == .direct || route.port(proxy) != nil)
        case .mac, .lostWindow, .old: return false
        }
    }

    private func open(_ item: SignIns) {
        switch item.kind {
        case .window(let route): BrowserLauncher.open(nil, chrome: false, route: route, proxy: proxy)
        case .profile(_, _, let route): BrowserLauncher.open(nil, chrome: true, route: route, proxy: proxy)
        case .mac, .lostWindow, .old: break
        }
    }
}
