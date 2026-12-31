import SwiftUI

/// Настройка, которую находит поиск: раздел, заголовок ряда или карточки на обоих языках и слова, которыми ее еще ищут.
struct SettingsHit: Identifiable, Equatable {
    let section: SettingsSection
    let ru: String
    let en: String
    var words = ""
    /// Режим в списке раздела "Режимы": его надо еще и выбрать.
    var mode: String? = nil

    var id: String { section.rawValue + "/" + en }

    @MainActor func title(_ l: L) -> String { l.t(ru, en) }

    /// Открыть окно настроек на этом месте. Окно открывает вызывающий.
    @MainActor func aim(_ l: L) {
        UserDefaults.standard.set(section.rawValue, forKey: "settingsSection")
        if let mode { UserDefaults.standard.set(mode, forKey: "modes.selected") }
        SettingsTarget.shared.aim(at: title(l))
    }
}

/// Список настроек для поиска. Заголовки те же, что у рядов и карточек (SettingsIndexTests сверяет их с разделами):
/// по ним окно прокручивает раздел и подсвечивает найденное.
enum SettingsIndex {
    static let all: [SettingsHit] = [
        .init(section: .general, ru: "Язык", en: "Language", words: "english русский английский"),
        .init(section: .general, ru: "Оформление", en: "Appearance", words: "тема темная светлая dark light theme"),
        .init(section: .general, ru: "Мастер первого запуска", en: "First-run setup", words: "onboarding wizard"),
        .init(section: .general, ru: "История изменений", en: "Version history", words: "changelog что нового версии обновления what's new releases"),
        .init(section: .general, ru: "Папки с проектами", en: "Project folders", words: "projects-dir Developer каталог"),
        .init(section: .general, ru: "Показывать в строке меню", en: "Show in menu bar", words: "значок menubar icon"),
        .init(section: .general, ru: "Оставаться в строке меню после закрытия окна", en: "Keep running in the menu bar when the window closes", words: "фон background dock"),
        .init(section: .general, ru: "Усыплять вкладки без дела", en: "Put idle tabs to sleep", words: "сон память memory sleep idle ram"),
        .init(section: .general, ru: "Проверять обновления", en: "Check for updates", words: "sparkle версия version"),
        .init(section: .general, ru: "Скачивать и ставить при выходе", en: "Download and install on quit", words: "автообновление auto update"),
        .init(section: .general, ru: "Обновлять agentmeister и promptsill в Homebrew", en: "Upgrade agentmeister and promptsill in Homebrew", words: "brew cli"),
        .init(section: .general, ru: "Спрашивать об обновлениях агентов", en: "Ask about agent updates", words: "claude codex версия"),
        .init(section: .general, ru: "Маршрут обновлений", en: "Update route", words: "proxy скачивать download"),
        .init(section: .general, ru: "Подсказка о /compact", en: "/compact hint", words: "контекст context токены tokens"),
        .init(section: .general, ru: "Субагенты в списке", en: "Subagents in the list", words: "минуты minutes"),

        .init(section: .proxy, ru: "Подписки", en: "Subscriptions", words: "сервер vless hysteria каскад cascade добавить add страна country"),
        .init(section: .proxy, ru: "Маршрут по агентам", en: "Route per agent", words: "напрямую direct по умолчанию default"),
        .init(section: .proxy, ru: "Строгий режим для всех сессий Claude Code", en: "Strict mode for every Claude Code session", words: "strict строгий dns sandbox песочница"),
        .init(section: .proxy, ru: "Блокировать Claude без VPN и proxy", en: "Block Claude without a VPN or proxy", words: "shield защита firewall pf"),
        .init(section: .proxy, ru: "Claude Desktop через proxy", en: "Claude Desktop through the proxy", words: "приложение app"),
        .init(section: .proxy, ru: "Часовой пояс сессий", en: "Session time zone", words: "timezone TZ время"),
        .init(section: .proxy, ru: "Язык сессий", en: "Session language", words: "locale LANG локаль"),
        .init(section: .proxy, ru: "Команды host-run", en: "host-run commands", words: "белый список allowlist вне песочницы"),

        .init(section: .browser, ru: "Что видит сайт", en: "What a site sees", words: "ip webrtc fingerprint утечка leak тест test"),
        .init(section: .browser, ru: "Часовой пояс и язык страниц", en: "Time zone and language of pages", words: "timezone locale navigator accept-language"),
        .init(section: .browser, ru: "Агент открывает страницу", en: "The agent opens a page", words: "страницы от агента через proxy webkit oauth артефакты artifacts"),
        .init(section: .browser, ru: "Ты кликаешь ссылку во вкладке", en: "You click a link in a tab", words: "ссылки по клику links открывать url"),
        .init(section: .browser, ru: "Маршрут нового окна", en: "Route of a new window", words: "напрямую direct подписка subscription каскад cascade"),
        .init(section: .browser, ru: "Правила для сайтов", en: "Rules for sites", words: "сайт домен github.com site domain rule правило"),
        .init(section: .browser, ru: "Поиск из адресной строки", en: "Search from the address bar", words: "поисковик google duckduckgo яндекс yandex bing engine"),
        .init(section: .browser, ru: "Браузер для отдельного профиля", en: "Browser for the separate profile", words: "chrome brave edge vivaldi chromium yandex яндекс"),
        .init(section: .browser, ru: "Профили и входы", en: "Profiles and sign-ins", words: "cookie куки очистить clear размер size место диск"),
        .init(section: .browser, ru: "Проверка настроек профиля", en: "Profile settings check", words: "webrtc chrome утечка leak ip ключи switches"),

        .init(section: .modes, ru: "guard, спрашивает об опасных командах", en: "guard, asks about risky commands", words: "защита секреты secrets push force", mode: "guard"),
        .init(section: .modes, ru: "humanize, текст без примет ИИ", en: "humanize, writing without AI tells", words: "стиль style", mode: "humanize"),
        .init(section: .modes, ru: "translate, перевод запросов", en: "translate, prompt translation", words: "openrouter google ключ key", mode: "translate"),
        .init(section: .modes, ru: "buildlog, выжимка длинных сборок", en: "buildlog, digest of long builds", words: "gradle xcodebuild вывод output", mode: "buildlog"),
        .init(section: .modes, ru: "lid, не спать с закрытой крышкой", en: "lid, awake with the lid closed", words: "сон sleep caffeinate", mode: "lid"),

        .init(section: .notify, ru: "Уведомления на этом Mac", en: "Notifications on this Mac", words: "notify баннер banner"),
        .init(section: .notify, ru: "Сообщать, если ход длился дольше", en: "Tell me when a turn took longer than", words: "секунды seconds порог"),
        .init(section: .notify, ru: "Агент закончил", en: "Agent finished", words: "звук sound prompt chord iphone samsung мелодия рингтон ringtone тихо silent"),
        .init(section: .notify, ru: "Подзадача закончилась", en: "Subtask finished", words: "звук sound субагент subagent"),
        .init(section: .notify, ru: "Агент спрашивает", en: "Agent asks", words: "звук sound вопрос question разрешение permission"),
        .init(section: .notify, ru: "Значок в Dock", en: "Dock icon", words: "badge подпрыгивает bounce"),
        .init(section: .notify, ru: "На телефон", en: "To your phone", words: "уведомления notifications telegram tossling ntfy бот bot канал channel push"),
        .init(section: .notify, ru: "Не за Mac после", en: "Away after", words: "минуты minutes экран заблокирован locked отошел"),

        .init(section: .remote, ru: "Устройства", en: "Devices", words: "телефон phone iphone android qr подключить pair отозвать revoke mac"),
        .init(section: .remote, ru: "Ретранслятор", en: "Relay", words: "сервер server адрес address ключ key"),
        .init(section: .remote, ru: "Push и ключ Mac", en: "Push and the Mac key", words: "firebase fcm apns"),

        .init(section: .terminal, ru: "Текст и курсор", en: "Text and cursor", words: "шрифт font размер size тема theme"),
        .init(section: .terminal, ru: "Ссылки", en: "Links", words: "клик click cmd"),
        .init(section: .terminal, ru: "Звонок", en: "Bell", words: "звук sound"),
        .init(section: .terminal, ru: "Прокрутка назад", en: "Scrollback", words: "история history строки lines"),
        .init(section: .terminal, ru: "Закреплять поле ввода", en: "Pin the input", words: "полоса снизу вопрос черновик прокрутка sticky pinned draft question scroll claude codex"),
        .init(section: .terminal, ru: "Claude Code в прокрутке", en: "Claude Code in the scrollback", words: "история history"),
        .init(section: .terminal, ru: "Codex в прокрутке", en: "Codex in the scrollback", words: "история history"),

        .init(section: .agents, ru: "Агент для новых сессий", en: "Agent for new sessions", words: "claude codex antigravity ori по умолчанию default"),
        .init(section: .agents, ru: "Хуки и MCP", en: "Hooks and MCP", words: "setup настроить set up убрать удалить remove uninstall"),
        .init(section: .skills, ru: "Правила и скиллы", en: "Rules and skills", words: "skills claude.md agents.md копии разошлись свести ссылка merge link"),
        .init(section: .skills, ru: "Читается в каждой сессии", en: "Read in every session", words: "вес описания контекст weight context claude.md agents.md"),
        .init(section: .agents, ru: "Сессии, которые открывает agentmeister", en: "Sessions agentmeister opens", words: "модель model разрешения permissions канал channel"),
    ]

    /// Подходит каждое слово запроса, на любом из двух языков. Сначала совпавшие заголовком.
    static func find(_ query: String) -> [SettingsHit] {
        let words = PaletteSearch.words(query)
        guard !words.isEmpty else { return [] }
        return all.enumerated().compactMap { i, hit -> (SettingsHit, Int, Int)? in
            let ru = PaletteSearch.Text(hit.ru), en = PaletteSearch.Text(hit.en), more = PaletteSearch.Text(hit.words)
            var total = 0
            for word in words {
                guard let best = [PaletteSearch.score(word, title: ru, detail: more), PaletteSearch.score(word, title: en, detail: more)]
                    .compactMap({ $0 }).max() else { return nil }
                total += best
            }
            return (hit, total, i)
        }
        .sorted { ($1.1, $0.2) < ($0.1, $1.2) }
        .map(\.0)
    }
}

/// Куда привел поиск: заголовок ряда, который раздел прокручивает на экран и подсвечивает на пару секунд.
@MainActor
final class SettingsTarget: ObservableObject {
    static let shared = SettingsTarget()
    @Published private(set) var title: String?
    private var fade: Task<Void, Never>?

    func aim(at title: String) {
        self.title = title
        fade?.cancel()
        fade = Task {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self.title = nil }
        }
    }
}

/// Место, к которому умеет вести поиск.
private struct SettingsAnchor: ViewModifier {
    let title: String
    @ObservedObject private var target = SettingsTarget.shared

    func body(content: Content) -> some View {
        content
            .background {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Ink.selection)
                    .padding(.horizontal, -10)
                    .padding(.vertical, -6)
                    .opacity(target.title == title ? 1 : 0)
                    .animation(.easeOut(duration: 0.4), value: target.title == title)
            }
            .id("setting-" + title)
    }
}

extension View {
    func settingsAnchor(_ title: String) -> some View { modifier(SettingsAnchor(title: title)) }
}

/// Заголовок карточки настроек. Поиск ведет и к нему.
struct SettingsHeading: View {
    let text: String
    init(_ text: String) { self.text = text }
    var body: some View { Text(text).font(.system(size: 13, weight: .semibold)).settingsAnchor(text) }
}
