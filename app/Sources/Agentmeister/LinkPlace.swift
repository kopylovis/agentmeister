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
    /// Выбор в Настройках > Proxy > Браузер через proxy, по умолчанию первый установленный из known.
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

    /// Без Chrome ссылка уходит браузеру системы. Без ссылки профиль открывается с новой вкладкой.
    /// identity: пояс и язык страны выхода. Chrome берет пояс из TZ своего процесса, язык из --lang, --accept-lang и
    /// AppleLanguages, поэтому подмена полная, и в Web Workers тоже. Как и --proxy-server, действует на новый процесс
    /// профиля: открытое до этого окно профиля надо закрыть.
    static func open(_ link: URL?, profile: String, proxyPort: Int?, identity: BrowserIdentity = BrowserIdentity()) {
        guard let app else {
            if let link { NSWorkspace.shared.open(link) }
            return
        }
        var args = ["--user-data-dir=" + dir(profile),
                    "--no-first-run", "--no-default-browser-check"]
        if let proxyPort {
            args.append("--proxy-server=http://127.0.0.1:\(proxyPort)")
            // WebRTC иначе шлет UDP напрямую, мимо proxy, и сайт видит настоящий IP. Флаг действует на новый процесс
            // Chrome: окно профиля, открытое до него, надо закрыть
            args.append("--force-webrtc-ip-handling-policy=disable_non_proxied_udp")
        }
        if let language = identity.language, let accept = identity.acceptLanguage {
            args += ["--lang=" + language, "--accept-lang=" + accept, "-AppleLanguages", "(\(language))"]
        }
        if let link { args.append(link.absoluteString) }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = args
        if let zone = identity.zone { config.environment = ["TZ": zone] }
        config.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: app, configuration: config) { _, _ in }
    }
}

@MainActor
enum LinkOpener {
    /// Открыть ссылку из вкладки через proxy там, где выбрано. ask спрашивает в листе поверх окна вкладки.
    /// port и via: порт mihomo и подписка вкладки. Без них порт каскада.
    static func open(_ url: URL, place: LinkPlace, window: NSWindow?, port: Int? = nil, via: String? = nil) {
        switch place {
        // лист открывается после клика, а не внутри mouseUp терминала: модальный лист посреди обработки события
        // ронял AppKit на пересчете constraints
        case .ask: DispatchQueue.main.async { ask(url, window: window, port: port, via: via) }
        case .builtin: ProxyBrowser.shared.open(url, port: port, via: via)
        // свой профиль, не профиль входа: куки сайтов из ссылок живут отдельно от чистого входа в агента
        // Chrome запомнили, а потом удалили: спросить заново, Chrome в вопросе уже не будет
        case .chrome where ChromeProfile.app == nil: DispatchQueue.main.async { ask(url, window: window, port: port, via: via) }
        // у каждой подписки свой профиль Chrome: --proxy-server Chrome берет только при первом запуске профиля
        case .chrome: ChromeProfile.open(url, profile: "chrome-links-proxy" + (via.map { "-" + $0 } ?? ""),
                                         proxyPort: port ?? ProxyBrowser.shared.port,
                                         identity: BrowserIdentity.of(BrowserRoute(via: via), ProxyBrowser.shared.proxy))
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
            if remember { UserDefaults.standard.set(place.rawValue, forKey: BrowserSettings.linkPlaceKey) }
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
/// в Настройки, раздел Proxy, там же можно вернуть вопрос.
struct LinkPlaceSheet: View {
    let url: URL
    let l: L
    /// nil значит отмену. Второй аргумент говорит, запомнить ли место.
    let done: (LinkPlace?, Bool) -> Void
    @State private var place: LinkPlace = .builtin
    @State private var remember = false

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
                Toggle(l.t("Запомнить выбор", "Remember my choice"), isOn: $remember)
                    .toggleStyle(.checkbox)
                Text(l.t("Поменять можно в настройках, раздел Proxy", "You can change it in Settings > Proxy"))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            HStack(spacing: 8) {
                Spacer()
                PillButton(title: l.t("Отмена", "Cancel")) { done(nil, false) }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Открыть", "Open"), prominent: true) { done(place, remember) }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 480)
        .foregroundStyle(Ink.text)
    }

    private func row(_ value: LinkPlace, _ title: String, _ desc: String) -> some View {
        OptionRow(on: place == value, title: title, desc: desc, compact: true) { place = value }
    }
}
