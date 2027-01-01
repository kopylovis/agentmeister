import SwiftUI

/// Что браузер ответил на ключи запуска профиля (agentmeister browser-check): Chrome незнакомый ключ пропускает молча,
/// и WebRTC уходил мимо proxy.
struct BrowserCheck: Decodable, Equatable {
    /// ok, rejected или unknown (проверить не вышло).
    let status: String
    var app: String? = nil
    var name: String? = nil
    /// Версия, которую проверили, и та, что стоит сейчас.
    var version: String? = nil
    var installed: String? = nil
    /// proxy, webrtc, language.
    var accepted: [String]? = nil
    var rejected: [String]? = nil
    var time: Int? = nil

    /// Браузер обновился после проверки: ответ прежней версии ничего не говорит о новой.
    var outdated: Bool { installed != nil && installed != version }

    static func words(_ keys: [String], _ l: L) -> String {
        keys.compactMap { ["proxy": "proxy", "webrtc": "WebRTC", "language": l.t("язык", "language")][$0] }.joined(separator: ", ")
    }

    /// Аргументы команды перед запуском профиля.
    static func command(app: String, profile: String, switches: [String]) -> [String] {
        ["browser-check", "--json", "--profile", profile, "--app", app, "--"] + switches
    }

    /// Почему профиль нельзя открыть молча.
    enum Stop: Equatable {
        case refused([String])
        /// Проверка сорвалась: браузер не ответил или agentmeister не запустился. Принял ли он ключи, неизвестно.
        case unchecked

        /// Без proxy страница ушла бы напрямую: так профиль не открываем и по просьбе.
        var canOpenAsIs: Bool {
            if case .refused(let keys) = self { return !keys.contains("proxy") }
            return true
        }

        func title(_ name: String, _ l: L) -> String {
            switch self {
            case .refused(let keys):
                return l.t("\(name) не принял настройки: \(BrowserCheck.words(keys, l))",
                           "\(name) didn't accept the settings: \(BrowserCheck.words(keys, l))")
            case .unchecked:
                return l.t("Не вышло проверить настройки \(name)", "Couldn't check the settings of \(name)")
            }
        }

        func text(_ l: L) -> String {
            let window = l.t(" Окно Agentmeister идет тем же маршрутом и от этих настроек не зависит.",
                             " The Agentmeister window takes the same route and doesn't depend on these settings.")
            switch self {
            case .refused:
                return l.t("Скорее всего, браузер обновился и понимает их по-другому. В отдельном профиле сайт может увидеть настоящие данные этого Mac.",
                           "The browser was probably updated and reads them differently now. In the separate profile a site may see this Mac's real data.") + window
            case .unchecked:
                return l.t("Принял ли браузер proxy, запрет WebRTC и язык, неизвестно. Если нет, сайт увидит настоящий IP этого Mac. При следующем запуске профиля проверка повторится.",
                           "It's unknown whether the browser accepted the proxy, the WebRTC block and the language. If it didn't, a site sees this Mac's real IP. The check runs again the next time the profile starts.") + window
            }
        }
    }

    /// Nil: ключи приняты, открывать.
    static func stop(_ check: BrowserCheck?) -> Stop? {
        guard let check else { return .unchecked }
        if check.status == "ok" { return nil }
        guard check.status == "rejected", let rejected = check.rejected, !rejected.isEmpty else { return .unchecked }
        return .refused(rejected)
    }
}

/// Раздел "Браузер": где и каким маршрутом открываются страницы, браузер отдельного профиля и проверка его ключей.
struct BrowserPane: View {
    @EnvironmentObject var settings: SettingsState
    @EnvironmentObject private var ui: UIState
    @Environment(\.commandHost) private var host
    @ObservedObject private var runs = CommandRuns.shared
    let data: SettingsData?
    let reload: () async -> Void
    @AppStorage(BrowserSettings.agentPlaceKey) private var agentPlace = BrowserSettings.agentPlace.rawValue
    @AppStorage(BrowserSettings.linkPlaceKey) private var linkPlace = BrowserSettings.linkPlace.rawValue
    @AppStorage(SearchEngine.key) private var search = SearchEngine.google.rawValue
    @AppStorage(ChromeProfile.key) private var chromium = ""
    @AppStorage("settingsSection") private var section = SettingsSection.general.rawValue

    var l: L { L(settings.state.lang) }

    var body: some View {
        PaneTitle(l.t("Браузер", "Browser"))
        siteView
        pages
        SiteRulesSection(l: l)
        profile
        SignInsSection(proxy: settings.state.proxy, l: l).id("browser-signins")
    }

    /// Маршрут, который показывает таблица: подписка браузера.
    private var route: BrowserRoute { BrowserRoute.home(settings.state.proxy) }

    @ViewBuilder private var siteView: some View {
        if let proxy = settings.state.proxy, proxy.configured {
            GlassSection {
                HStack(spacing: 10) {
                    SettingsHeading(l.t("Что видит сайт", "What a site sees"))
                    Chip(background: Ink.tealChip, foreground: Ink.teal, height: 22) { Text(route.label(l, proxy)) }
                    Spacer()
                    Button(l.t("Новое окно", "New window")) {
                        Workspace.openSheet {
                            Workspace.bringMainWindowForward()
                            ui.showBrowser = true
                        }
                    }
                    .buttonStyle(PillStyle(small: true))
                }
                SiteViewTable(rows: SiteView.rows(route, proxy, check: check, l: l), browser: ChromeProfile.app == nil ? nil : ChromeProfile.name, l: l)
                HStack(spacing: 8) {
                    ForEach(BrowserAddress.checks, id: \.title) { test in
                        Button(l.t("Тест \(test.title)", "\(test.title) test")) { BrowserLauncher.open(test.url, chrome: false, route: route, proxy: proxy) }
                            .buttonStyle(PillStyle(small: true))
                            .help(l.t("Открыть \(test.url.host() ?? "") в окне Agentmeister", "Open \(test.url.host() ?? "") in the Agentmeister window"))
                    }
                }
                SettingsRow(l.t("Часовой пояс и язык страниц", "Time zone and language of pages"),
                            l.t("Те же, что у сессий: по стране выхода или свои.", "The same as for sessions: from the exit country or your own."),
                            titleFont: .system(size: 13)) {
                    Button(l.t("Пояс и язык…", "Zone and language…")) { section = SettingsSection.proxy.rawValue }
                        .buttonStyle(PillStyle(small: true))
                }
                if ChromeProfile.app != nil { checkRow }
            }
        }
    }

    private var pages: some View {
        GlassSection {
            SettingsHeading(l.t("Страницы из вкладок", "Pages from tabs"))
            SettingsRow(l.t("Агент открывает страницу", "The agent opens a page"),
                        l.t("Артефакты, OAuth для MCP и другое, что агент открывает сам. Вкладкам, которые уже открыты, браузер по умолчанию достанется после перезапуска.",
                            "Artifacts, MCP OAuth and whatever else the agent opens by itself. Tabs that are already open switch to or from the default browser after a restart."),
                        titleFont: .system(size: 13)) {
                Picker(l.t("Агент открывает страницу", "The agent opens a page"), selection: $agentPlace) { LinkPlaces(l: l) }
                    .labelsHidden()
                    // выбранный Chrome без Chrome: страница все равно откроется в окне Agentmeister
                    .onAppear { if agentPlace == LinkPlace.chrome.rawValue && ChromeProfile.app == nil { agentPlace = LinkPlace.builtin.rawValue } }
            }
            SettingsRow(l.t("Ты кликаешь ссылку во вкладке", "You click a link in a tab"),
                        l.t("Маршрутом той же вкладки. В вопросе можно запомнить выбор.", "Over that tab's route. The question can remember your choice."),
                        titleFont: .system(size: 13)) {
                Picker(l.t("Ты кликаешь ссылку во вкладке", "You click a link in a tab"), selection: $linkPlace) {
                    Text(l.t("Спрашивать", "Ask")).tag(LinkPlace.ask.rawValue)
                    LinkPlaces(l: l)
                }
                .labelsHidden()
                // запомненный Chrome без Chrome: в списке его нет, ссылка все равно спросит
                .onAppear { if linkPlace == LinkPlace.chrome.rawValue && ChromeProfile.app == nil { linkPlace = LinkPlace.ask.rawValue } }
            }
            if let proxy = data?.proxy, proxy.configured {
                SettingsRow(l.t("Маршрут нового окна", "Route of a new window"),
                            l.t("Для окна, открытого без ссылки: ⇧⌘B, меню «+» или значок в строке меню. Ссылка из вкладки идет подпиской этой вкладки, а из сессии на подписках по очереди этим маршрутом. Сам на другую подписку браузер не переходит.",
                                "For a window opened without a link: ⇧⌘B, the + menu or the menu bar icon. A link from a tab takes that tab's subscription, and a link from a session on subscriptions in order takes this route. The browser never moves to another subscription by itself."),
                            titleFont: .system(size: 13)) {
                    TargetRouteMenu(target: .browser, proxy: proxy, reload: reload)
                }
            }
            SettingsRow(l.t("Поиск из адресной строки", "Search from the address bar"),
                        l.t("С чужого IP Google чаще просит капчу.", "From a shared exit IP Google asks for a captcha more often."),
                        titleFont: .system(size: 13)) {
                Picker(l.t("Поиск из адресной строки", "Search from the address bar"), selection: $search) {
                    ForEach(SearchEngine.allCases, id: \.rawValue) { Text($0.name(l)).tag($0.rawValue) }
                }
                .labelsHidden()
                .fixedSize()
            }
            Note(text: l.t("Если mihomo не работает, страница через proxy не откроется: сама она напрямую не уйдет.",
                           "If mihomo isn't running, a proxied page doesn't open: it never falls back to a direct connection."))
        }
    }

    @ViewBuilder private var profile: some View {
        GlassSection {
            SettingsHeading(l.t("Отдельный профиль", "Separate profile"))
            if ChromeProfile.app == nil {
                Note(text: l.t("Нужен Chrome, Brave, Edge, Vivaldi, Chromium или Яндекс Браузер. Без него страницы открываются в окне Agentmeister.",
                               "Needs Chrome, Brave, Edge, Vivaldi, Chromium or Yandex Browser. Without one, pages open in the Agentmeister window."))
            } else {
                SettingsRow(l.t("Браузер для отдельного профиля", "Browser for the separate profile"),
                            l.t("Открывает вход и ссылки через proxy, с профилем на каждый маршрут.",
                                "Opens sign-in and links through the proxy, with a profile per route."),
                            titleFont: .system(size: 13)) {
                    if ChromeProfile.installed.count > 1 {
                        Picker(l.t("Браузер для отдельного профиля", "Browser for the separate profile"), selection: $chromium) {
                            ForEach(ChromeProfile.installed, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden()
                        .frame(width: 160)
                        .onAppear { if !ChromeProfile.installed.contains(where: { $0.id == chromium }) { chromium = ChromeProfile.chosen?.id ?? "" } }
                    } else {
                        Text(ChromeProfile.name).foregroundStyle(Ink.muted)
                    }
                }
            }
        }
    }

    /// Запись о выбранном сейчас браузере.
    private var check: BrowserCheck? {
        if Demo.active { return data?.browser?.first }
        guard let path = ChromeProfile.app?.resolvingSymlinksInPath().path else { return nil }
        return data?.browser?.first { $0.app == path }
    }

    @ViewBuilder private var checkRow: some View {
        SettingsRow(l.t("Проверка настроек профиля", "Profile settings check"),
                    l.t("После обновления браузера приложение проверяет, что он принял proxy, запрет WebRTC мимо proxy и язык. Если нет или проверить не вышло, профиль не откроется без вопроса.",
                        "After the browser updates, the app checks that it accepted the proxy, the block on WebRTC outside the proxy and the language. If not, or if the check fails, the profile won't open without asking."),
                    titleFont: .system(size: 13)) {
            // проверять нечего, пока профиль не открывали: ключи и маршрут берутся из последнего запуска
            if check != nil {
                Button {
                    CommandRuns.shared.start(["browser-check"], title: l.t("Проверить настройки профиля", "Check profile settings"),
                                             icon: "checkmark.shield", host: host, sheet: false) { await reload() }
                } label: {
                    if runs.latest(["browser-check"])?.phase == .running {
                        ProgressView().controlSize(.small)
                    } else {
                        Text(l.t("Проверить", "Check"))
                    }
                }
                .buttonStyle(PillStyle(small: true))
            }
        }
        let look = verdict
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            Image(systemName: look.icon).foregroundStyle(look.ink)
            Text(look.text).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
        }
        .font(.system(size: 12))
    }

    private var verdict: (text: String, icon: String, ink: Color) {
        guard let check else {
            return (l.t("\(ChromeProfile.name) проверится, когда профиль откроется через proxy.",
                        "\(ChromeProfile.name) will be checked when the profile opens through the proxy."), "clock", Ink.muted)
        }
        let who = [check.name ?? ChromeProfile.name, check.version].compactMap { $0 }.joined(separator: " ")
        if check.outdated {
            return (l.t("Браузер обновился до \(check.installed ?? "") и проверится при следующем открытии профиля.",
                        "The browser was updated to \(check.installed ?? "") and will be checked the next time the profile opens."), "clock", Ink.amber)
        }
        switch check.status {
        case "ok":
            return (l.t("\(who) принял: \(BrowserCheck.words(check.accepted ?? [], l)).", "\(who) accepted: \(BrowserCheck.words(check.accepted ?? [], l))."),
                    "checkmark.shield", Ink.teal)
        case "rejected":
            return (l.t("\(who) не принял: \(BrowserCheck.words(check.rejected ?? [], l)). Открывай страницы в окне Agentmeister.",
                        "\(who) didn't accept: \(BrowserCheck.words(check.rejected ?? [], l)). Open pages in the Agentmeister window."),
                    "exclamationmark.shield", Ink.red)
        default:
            return (l.t("Проверить \(who) не вышло. Перед запуском профиля приложение проверит снова и спросит, если опять не выйдет.",
                        "Couldn't check \(who). Before the profile starts the app checks again and asks if that fails too."), "exclamationmark.shield", Ink.amber)
        }
    }
}
