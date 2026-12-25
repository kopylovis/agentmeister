import SwiftUI

struct SettingsData: Decodable {
    struct Notify: Decodable {
        /// Последняя ошибка отправки в канал, удачная отправка ее стирает.
        struct SendError: Decodable {
            let at: Double
            let text: String
        }

        struct Telegram: Decodable {
            let connected: Bool
            let bot: String?
            let when: String
            let away: Int
            let approve: Bool
            var error: SendError? = nil
        }

        struct Phone: Decodable {
            let mode: String
            let configured: Bool
        }

        /// Пресет ntfy: канал agentmeister на сервере Tossling. source cli, если настройки взяты у tossling на Mac.
        struct Tossling: Decodable {
            let mode: String
            let configured: Bool
            let server: String?
            let source: String?
            let topic: String
            let body: String
            let docs: String?
            var error: SendError? = nil
        }

        struct Ntfy: Decodable {
            let mode: String
            let configured: Bool
            let server: String
            let topic: String?
            let body: String
            let token: Bool
            let `public`: Bool
            let subscribe: String?
            var error: SendError? = nil
        }

        struct Bark: Decodable {
            let mode: String
            let configured: Bool
            let server: String
            let body: String
            let encrypted: Bool
            let `public`: Bool
            var error: SendError? = nil
        }

        struct Gotify: Decodable {
            struct Priority: Decodable {
                let urgent: Int
                let normal: Int
            }
            let mode: String
            let configured: Bool
            let server: String?
            let body: String
            let priority: Priority
            var error: SendError? = nil
        }

        struct Webhook: Decodable {
            let mode: String
            let configured: Bool
            let host: String?
            let body: String
            let auth: Bool
            var error: SendError? = nil
        }

        struct Pushover: Decodable {
            let mode: String
            let configured: Bool
            let body: String
            var error: SendError? = nil
        }

        /// Apprise шлет по своему config, configured значит: команда apprise есть и config найден.
        struct Apprise: Decodable {
            let mode: String
            let configured: Bool
            let installed: Bool
            let config: String?
            let body: String
            let tag: String?
            var error: SendError? = nil
        }

        let on: Bool
        let after: Int
        let sound: Bool
        /// Prompt, имя системного звука или off; список на выбор. Nil в старом ответе app-state.
        let soundName: String?
        let soundChoices: [String]?
        var away: Int? = nil
        let telegram: Telegram
        let phone: Phone
        var tossling: Tossling? = nil
        var ntfy: Ntfy? = nil
        var bark: Bark? = nil
        var gotify: Gotify? = nil
        var webhook: Webhook? = nil
        var pushover: Pushover? = nil
        var apprise: Apprise? = nil
    }

    struct Guard: Decodable {
        struct Rule: Decodable, Identifiable {
            let id: String
            let text: String
            let textEn: String?
            let on: Bool
        }

        let on: Bool
        let rules: [Rule]
        let log: [String]?
        let logPath: String?
        /// Время последнего срабатывания (ask, hold, allow) в секундах эпохи.
        let lastHit: Double?
        /// Свои маски секретов (guard_secrets). Nil в старом ответе app-state.
        let secrets: [String]?
    }

    struct HostRun: Decodable {
        struct Command: Decodable, Identifiable {
            let name: String
            let cwd: String?
            let run: [String]?
            let args: Bool
            var id: String { name }
        }

        let running: Bool
        let pid: Int?
        let version: String?
        let commands: [Command]
    }

    struct Proxy: Decodable {
        let configured: Bool
        let running: Bool?
        let exit: String?
        let `protocol`: String?
        let sessions: Int?
        let country: String?
        let ip: String?
        let defaultRoute: String?
        let defaultSubscription: String?
        /// Свои маршруты агентов, терминала и браузера (proxy remember --agent).
        let routes: [String: String]?
        let subscriptions: [AppState.Proxy.Subscription]?
        /// proxy strict и proxy timezone, nil в старом ответе.
        var strict: Bool? = nil
        var timezone: String? = nil
        var timezoneZone: String? = nil
        /// Проверка песочницы перед последним запуском строгой сессии.
        struct StrictCheck: Decodable {
            let time: Int
            let ok: Bool
            let failed: [String]?
        }
        var strictCheck: StrictCheck? = nil
        /// Щит Claude (proxy shield): фильтр PF, который пускает к адресам Claude только через VPN. nil в старом ответе.
        struct Shield: Decodable {
            let on: Bool
            let ok: Bool
            /// stale, off, open или outdated, nil без проблем.
            let problem: String?
            let time: Int?
        }
        var shield: Shield? = nil
        /// proxy locale, nil в старом ответе.
        var locale: String? = nil
        var localeName: String? = nil
    }

    struct Agent: Decodable {
        let installed: Bool
        let path: String?
        let version: String?
        let signedIn: Bool?
        let plan: String?
        let email: String?
        let model: String?
        let installedVia: String?
        /// Канал обновлений Claude Code: stable или latest. У других агентов и в старом app-state nil.
        var channel: String? = nil
    }

    struct ModesInfo: Decodable {
        let buildlogDays: Int
        let buildlogLines: Int
        /// Порог выжимки в КБ, nil в старом ответе app-state (было 20).
        let buildlogKB: Int?
        let buildlogDir: String
        let lidReady: Bool
        /// Через сколько минут после последней сессии и при каком заряде lid отпускает крышку. Nil в старом ответе.
        let lidGraceMin: Int?
        let lidBattery: Int?
        /// Строгая типографика humanize (прямые кавычки, без е с точками, без двоеточий). Nil в старом ответе.
        let humanizeTypography: Bool?
        /// Откуда ключ OpenRouter для translate: file, env или nil, если его нет.
        let translateKey: String?
        let translateModel: String?
        /// openrouter или google; translateFallback это второй провайдер с ключом, nil если ключа нет.
        let translateProvider: String?
        let translateFallback: String?
        let translateLog: [String]?
        let translateLogPath: String?
        /// Медиана времени перевода по последним строкам журнала, мс. nil, если переводов в журнале нет.
        let translateMedianMs: Int?
    }

    let notify: Notify?
    /// Удаленный доступ с телефона (agentmeister remote state): без секретов, только есть ли они.
    struct Remote: Decodable {
        struct Phone: Decodable, Identifiable {
            let id: String
            var name: String? = nil
            var device: String? = nil
            var added: Double? = nil
            /// none, plain (push без текста) или text (с названием сессии и запросом).
            var push: String? = nil
            /// Это другой Mac, он управляет этим.
            var mac: Bool? = nil
            /// Приложение на устройстве. Пустая запись: версию оно не назвало, значит, старое.
            var app: RemoteStore.App? = nil
            /// Что устройству разрешено, nil все.
            var access: RemoteAccess? = nil
            /// Когда оно последний раз было на связи.
            var seen: Double? = nil
        }
        var relay: String? = nil
        var page: String? = nil
        let enabled: Bool
        let token: Bool
        /// Ключ администратора убран под Touch ID, Mac входит отдельным (RelayAdminKey).
        var adminSealed: Bool? = nil
        /// Есть ключ доступа к чужому ретранслятору.
        var accessKey: Bool? = nil
        /// Общий ретранслятор Agentmeister (relay.monoroh.com).
        var shared: Bool? = nil
        var key: String? = nil
        /// Проект Firebase, если ключ для push задан.
        var push: String? = nil
        var phones: [Phone] = []
    }
    var remote: Remote? = nil
    let `guard`: Guard?
    let hostRun: HostRun?
    let proxy: Proxy?
    let modes: [String: Bool]?
    let modesInfo: ModesInfo?
    let claude: Agent?
    let codex: Agent?
    let agy: Agent?
    var ori: Agent? = nil
    let errors: [String: String]?
}

struct DoctorData: Decodable {
    struct Row: Decodable, Hashable {
        let check: String
        let level: String
        let text: String
        /// Аргументы agentmeister, которые чинят строку. Пусто: такой команды нет. Nil: CLI старше и поля не знает.
        var fix: [String]? = nil
    }

    var rows: [Row]
}

extension Backend {
    func settings() async -> SettingsData? { await Self.json(["app-state", "settings"]) }
    func doctor() async -> DoctorData? { await Self.json(["app-state", "doctor"]) }
}

/// Разделы окна настроек в порядке макета. General добавлен сверху: язык и вид.
enum SettingsSection: String, CaseIterable, Identifiable {
    case general, proxy, modes, notify, remote, terminal, agents, skills, shortcuts, usage, doctor
    var id: String { rawValue }

    /// Группы в списке разделов: приложение, агенты и их маршрут, связь, сведения.
    static let groups: [[SettingsSection]] = [[.general, .terminal, .shortcuts], [.agents, .skills, .proxy, .modes], [.notify, .remote], [.usage, .doctor]]

    func title(_ l: L) -> String {
        switch self {
        case .general: return l.t("Основные", "General")
        case .proxy: return l.t("Proxy и host-run", "Proxy and host-run")
        case .modes: return l.t("Режимы", "Modes")
        case .notify: return l.t("Уведомления", "Notifications")
        case .remote: return l.t("Удаленный доступ", "Remote access")
        case .terminal: return l.t("Терминал", "Terminal")
        case .agents: return l.t("Агенты", "Agents")
        case .skills: return l.t("Правила и скиллы", "Rules and skills")
        case .shortcuts: return l.t("Горячие клавиши", "Shortcuts")
        case .usage: return l.t("Статистика", "Usage")
        case .doctor: return l.t("Диагностика", "Diagnostics")
        }
    }
}

/// Окно настроек (⌘,) по макету Settings.dc.html: стеклянная боковая панель разделов и раздел справа.
/// Значения берутся из agentmeister app-state settings, изменения идут теми же командами, что в CLI. Шаги, которым
/// нужен терминал (подписка proxy, sudo для lid, токен бота), открываются служебной вкладкой в главном окне.
struct SettingsView: View {
    @Environment(\.openWindow) private var openWindow
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @State private var data: SettingsData?
    @State private var failed = false
    @AppStorage("settingsSection") private var section = SettingsSection.general.rawValue
    @State private var query = Demo.active && Demo.scene == "settings-search" ? "строг" : ""
    @ObservedObject private var target = SettingsTarget.shared
    @FocusState private var searching: Bool

    var l: L { L(settings.state.lang) }

    var body: some View {
        let current = SettingsSection(rawValue: section) ?? .proxy
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                searchField
                if query.trimmingCharacters(in: .whitespaces).isEmpty {
                    ForEach(Array(SettingsSection.groups.enumerated()), id: \.offset) { index, group in
                        ForEach(group) { item in
                            sidebarButton(item.title(l), selected: item == current) { section = item.rawValue }
                        }
                        if index < SettingsSection.groups.count - 1 {
                            Rectangle().fill(Ink.hairline).frame(height: 1).padding(.horizontal, 12).padding(.vertical, 6)
                        }
                    }
                } else {
                    found
                }
                Spacer()
            }
            .padding(10)
            // светофор сдвинут вниз и вправо, как в главном окне: первый раздел начинается под ним
            .padding(.top, 44)
            // полоса со светофором тянет окно и разворачивает его двойным кликом, как заголовок
            .overlay(alignment: .top) { WindowDragArea().frame(height: 44) }
            .frame(width: 210)
            .frame(maxHeight: .infinity)
            .glassEffect(.regular, in: .windowCard)
            .padding(8)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(l.t("Разделы настроек", "Settings sections"))

            // сверху полоса, которая тянет окно. Прокрутка обрезается ровно под ней, без размытия: размытая полоса
            // над карточками выглядела мутным пятном
            VStack(spacing: 0) {
            WindowDragArea().frame(height: 28).frame(maxWidth: .infinity)
            ScrollViewReader { scroller in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if failed, data == nil, [.proxy, .modes, .notify, .remote, .agents].contains(current) { unread } else {
                    switch current {
                    case .general: GeneralPane()
                    case .proxy: ProxyHostRunPane(data: data, reload: reload)
                    case .modes: ModesPane(data: data, reload: reload)
                    case .notify: NotifyPane(data: data, reload: reload)
                    case .remote: RemotePane(data: data, reload: reload)
                    case .terminal: TerminalPane()
                    case .agents: AgentsPane(data: data, reload: reload)
                    case .skills: SkillsPane()
                    case .shortcuts: ShortcutsPane()
                    case .usage: UsagePane()
                    case .doctor: DoctorPane()
                    }
                    }
                }
                .padding(.horizontal, 28)
                // 28 из прежних 36 дает полоса сверху
                .padding(.top, 8)
                .padding(.bottom, 28)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            // поиск привел к настройке: раздел сменился в этой же перерисовке, прокрутить можно на следующей. Раздел, который
            // ждет ответа app-state, прокручивается еще раз, когда данные пришли
            .onChange(of: target.title) { show(target.title, scroller) }
            .onChange(of: data == nil) { show(target.title, scroller) }
            .onAppear { show(target.title, scroller) }
            // демо settings-notify-phone снимает каналы на телефон: прокрутить к ним, когда данные загрузились
            .onAppear {
                // settings-agents так же прокручивает к карточкам агентов
                let target = ["settings-sleep": "setting-" + l.t("Усыплять вкладки без дела", "Put idle tabs to sleep"), "settings-notify-phone": "phone-channels", "settings-agents": "agent-cards", "settings-terminal-lower": "terminal-groups",
                              "settings-usage-lower": "usage-sessions", "settings-proxy-lower": "proxy-protection", "settings-remote-keys": "relay-keys", "settings-remote-key-new": "relay-keys", "settings-remote-key-issued": "relay-keys", "settings-remote-key-limits": "relay-keys", "settings-remote-details": "relay-keys"][Demo.scene]
                guard let target else { return }
                DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { scroller.scrollTo(target, anchor: .top) }
            }
            }
            // macOS 26 рисует у верхнего края прокрутки свою полосу, когда курсор над ней, и прокрученная карточка
            // мелькала под ней пятном
            .scrollEdgeEffectHidden(true, for: .top)
            }
        }
        .ignoresSafeArea(edges: .top)
        .toolbar(removing: .title)
        // у сцены Settings есть панель инструментов, и macOS 26 показывает под курсором ее фон с разделителем
        // полосой над разделом
        .toolbarBackgroundVisibility(.hidden, for: .windowToolbar)
        // без сдвига светофор лежит на скругленном углу стеклянной карточки разделов
        .background(TrafficLightsInset())
        // окно Settings из SwiftUI нельзя ни растянуть, ни развернуть; двойной клик по верху его разворачивает
        .background(ZoomableWindow())
        .frame(minWidth: 960, idealWidth: 1080, minHeight: 640, idealHeight: 740)
        .commandSheets(.settings)
        .task { await reload() }
    }

    private func show(_ title: String?, _ scroller: ScrollViewProxy) {
        guard let title else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            withAnimation(.easeOut(duration: 0.25)) { scroller.scrollTo("setting-" + title, anchor: .center) }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Ink.muted)
            TextField(l.t("Поиск", "Search"), text: $query)
                .textFieldStyle(.plain)
                .focused($searching)
                .onSubmit { if let first = SettingsIndex.find(query).first { first.aim(l) } }
                .onExitCommand { query = "" }
            if !query.isEmpty {
                Button { query = "" } label: { Image(systemName: "xmark.circle.fill").font(.system(size: 12)).foregroundStyle(Ink.faint) }
                    .buttonStyle(.plain)
                    .accessibilityLabel(l.t("Очистить поиск", "Clear the search"))
            }
        }
        .font(.system(size: 13))
        .padding(.horizontal, 10)
        .frame(height: 30)
        .background(RoundedRectangle(cornerRadius: 9).fill(Ink.card))
        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(searching ? Ink.modeOnBorder : Ink.hairline))
        .padding(.bottom, 8)
        // ⌘F, как в любом окне с поиском
        .background {
            Button("") { searching = true }.keyboardShortcut("f", modifiers: .command).hidden().accessibilityHidden(true)
        }
    }

    /// Что нашлось: заголовок настройки и под ним раздел.
    @ViewBuilder private var found: some View {
        let hits = SettingsIndex.find(query)
        if hits.isEmpty {
            Text(l.t("Ничего не нашлось", "Nothing found")).font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 12).padding(.top, 6)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(hits) { hit in
                        Button { hit.aim(l) } label: {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(hit.title(l)).font(.system(size: 12.5)).foregroundStyle(Ink.text).lineLimit(2).multilineTextAlignment(.leading)
                                Text(hit.section.title(l)).font(.system(size: 11)).foregroundStyle(Ink.faint)
                            }
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(RoundedRectangle(cornerRadius: 10).fill(target.title == hit.title(l) ? Ink.selection : .clear))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.hover(10))
                    }
                }
            }
            .scrollIndicators(.never)
        }
    }

    private func sidebarButton(_ title: String, selected: Bool = false, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .fontWeight(selected ? .medium : .regular)
                .foregroundStyle(selected ? Ink.strong : Ink.text2)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 10).fill(selected ? Ink.selection : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(10))
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    /// Не прочиталось: остаются прошлые значения. Если их еще нет, раздел говорит об этом и предлагает повторить.
    func reload() async {
        let fresh = await backend.settings()
        guard !Task.isCancelled else { return }
        if let fresh { data = fresh }
        failed = fresh == nil
    }

    private var unread: some View {
        GlassSection(spacing: 10) {
            Text(l.t("Настройки не прочитались", "Couldn't read the settings")).font(.system(size: 13, weight: .semibold))
            Text(l.t("Команда agentmeister app-state settings завершилась с ошибкой. Ее текст видно, если запустить ее в терминале.",
                     "agentmeister app-state settings failed. Run it in a terminal to see the error."))
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            Button(l.t("Повторить", "Try again")) { Task { await reload() } }.buttonStyle(PillStyle(small: true))
        }
    }
}

/// Заголовок раздела: 20 pt, полужирный, как h1 в макете. Справа можно поставить чип состояния.
struct PaneTitle<Accessory: View>: View {
    let text: String
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        HStack(spacing: 12) {
            Text(text).font(.system(size: 20, weight: .semibold))
            accessory()
        }
    }
}

extension PaneTitle where Accessory == EmptyView {
    init(_ text: String) { self.init(text: text) { EmptyView() } }
}

/// Стеклянная секция раздела, радиус 20.
struct GlassSection<Content: View>: View {
    var spacing: CGFloat = 14
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: spacing, content: content)
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }
}

/// Ряд настройки по макету GeneralRows.dc.html: название и короткое пояснение слева (пояснение переносится),
/// компактный контрол прижат к правому краю по центру и занимает ровно свою ширину.
struct SettingsRow<Control: View>: View {
    let title: String
    var detail: String? = nil
    var titleFont: Font = .system(size: 13, weight: .semibold)
    @ViewBuilder var control: () -> Control

    init(_ title: String, _ detail: String? = nil, titleFont: Font = .system(size: 13, weight: .semibold),
         @ViewBuilder control: @escaping () -> Control) {
        self.title = title
        self.detail = detail
        self.titleFont = titleFont
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: 24) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(titleFont)
                if let detail {
                    Text(detail)
                        .font(.system(size: 12))
                        .foregroundStyle(Ink.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            control().fixedSize()
        }
        .settingsAnchor(title)
    }
}

/// Плитка внутри секции: фон карточки, радиус 14.
struct Tile<Content: View>: View {
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6, content: content)
            .padding(14)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 14).fill(Ink.card))
    }
}

/// Бирюзовый или янтарный чип со светящейся точкой: "mihomo работает".
struct StatusChip: View {
    let text: String
    let ok: Bool

    var body: some View {
        HStack(spacing: 7) {
            GlowDot(color: ok ? Ink.tealDot : Ink.amberDot)
            Text(text)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(ok ? Ink.teal : Ink.amber)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(Capsule().fill(ok ? Ink.tealChip : Ink.amberDot.opacity(0.14)))
    }
}

/// Мелкий абзац пояснения под секцией.
struct Note: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
    }
}

/// Куда UtilityButton отправляет команду. По умолчанию во вкладку главного окна, мастер показывает ее у себя:
/// он открыт листом поверх главного окна и закрыл бы вкладку.
struct UtilityRunnerKey: EnvironmentKey {
    static let defaultValue: (@MainActor ([String]) -> Void)? = nil
}

extension EnvironmentValues {
    var utilityRunner: (@MainActor ([String]) -> Void)? {
        get { self[UtilityRunnerKey.self] }
        set { self[UtilityRunnerKey.self] = newValue }
    }
}

/// Кнопка команды agentmeister. По умолчанию команда идет в фоне, а ее вывод показывает лист CommandSheet.
/// Команды без отчета (inline) работают прямо в кнопке: индикатор, пока идут, и причина под кнопкой, если
/// не прошли. terminal оставлен командам, которые спрашивают что-то в терминале: служебная вкладка главного
/// окна или терминал мастера (utilityRunner).
struct UtilityButton: View {
    enum Mode { case sheet, inline, terminal }

    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @Environment(\.openWindow) private var openWindow
    @Environment(\.utilityRunner) private var runner
    @Environment(\.commandHost) private var host
    @ObservedObject private var runs = CommandRuns.shared
    let title: String
    let args: [String]
    /// Растянуть кнопку на всю доступную ширину (ряд одинаковых кнопок внизу карточки).
    var expand = false
    /// Со значком кнопка рисуется тихой кнопкой карточки (CardActionStyle), без него капсулой (PillStyle).
    var icon: String? = nil
    var prominent = false
    var small = false
    /// Значок перед подписью в капсуле (у icon он рисуется тихой кнопкой карточки).
    var symbol: String? = nil
    var mode: Mode = .sheet
    /// Заголовок листа, если подпись кнопки для него коротка ("Установить" → "Установить Codex").
    var sheetTitle: String? = nil
    /// Подпись на время работы inline-команды, например "Выхожу".
    var busyTitle: String? = nil
    /// После команды, кроме общего обновления состояния: мастер перечитывает свои данные.
    var onFinish: (() async -> Void)? = nil

    private var current: CommandRun? { mode == .terminal ? nil : runs.latest(args) }
    private var busy: Bool { current?.phase == .running }

    var body: some View {
        VStack(alignment: expand ? .center : .leading, spacing: 6) {
            button
            if mode == .inline, let run = current, run.phase == .failed {
                Text(run.stopped ? L(settings.state.lang).t("Остановлено", "Stopped")
                                 : run.reason ?? L(settings.state.lang).t("Команда не прошла", "The command failed"))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                Button(L(settings.state.lang).t("Весь вывод", "Full output")) { CommandRuns.shared.show(run) }
                    .buttonStyle(.link).font(.system(size: 12))
            }
        }
    }

    @ViewBuilder private var button: some View {
        if let icon {
            Button { run() } label: { label(icon: icon) }
                .help("agentmeister " + args.joined(separator: " "))
                .buttonStyle(CardActionStyle())
                .disabled(busy && mode == .inline)
        } else {
            Button { run() } label: { label(icon: symbol).frame(maxWidth: expand ? .infinity : nil) }
                .help("agentmeister " + args.joined(separator: " "))
                .buttonStyle(PillStyle(prominent: prominent && !busy, small: small))
                .disabled(busy && mode == .inline)
        }
    }

    @ViewBuilder private func label(icon: String?) -> some View {
        Group {
            if busy {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.mini)
                    Text(mode == .inline ? busyTitle ?? title : title)
                }
            } else if let icon {
                Label(title, systemImage: icon)
            } else {
                Text(title)
            }
        }
        .lineLimit(1)
    }

    private func run() {
        switch mode {
        case .terminal:
            if let runner {
                runner(args)
                return
            }
            var spec = LaunchSpec(projectName: "agentmeister", projectPath: NSHomeDirectory())
            spec.utility = args
            workspace.open(spec)
            openWindow(id: "main")
        case .sheet, .inline:
            if let current, current.phase == .running {
                CommandRuns.shared.show(current)
                return
            }
            let after = onFinish
            CommandRuns.shared.start(args, title: sheetTitle ?? title, icon: icon ?? symbol ?? "terminal", host: host,
                                     sheet: mode == .sheet) { [backend] in
                backend.refresh()
                await after?()
            }
        }
    }
}

/// Кнопка, которая выполняет команду agentmeister в фоне, без вкладки терминала, и перечитывает настройки.
/// Пока команда идет, на кнопке индикатор. Если она не прошла, под кнопкой конец ее вывода.
struct CommandButton: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    let title: String
    let args: [String]
    let reload: () async -> Void
    var small = false
    var prominent = false
    var symbol: String? = nil
    /// Подпись на время работы команды, например "Настраиваю". Без нее остается title.
    var busyTitle: String? = nil
    @State private var busy = false
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                run()
            } label: {
                if busy {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.mini)
                        Text(busyTitle ?? title)
                    }
                } else if let symbol {
                    Label(title, systemImage: symbol)
                } else {
                    Text(title)
                }
            }
            .lineLimit(1)
            .help("agentmeister " + args.joined(separator: " "))
            .buttonStyle(PillStyle(prominent: prominent && !busy, small: small))
            .disabled(busy)
            if let problem {
                Text(problem)
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.red)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func run() {
        busy = true
        problem = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { [args] in Backend.runForText(args) }.value
            backend.refresh()
            await reload()
            busy = false
            if !result.ok {
                problem = Self.reason(result.text)
                    ?? L(settings.state.lang).t("Команда не прошла и ничего не вывела", "The command failed and printed nothing")
            }
        }
    }

    /// Причина из вывода: последние строки без значков ✗ ! ✓ в начале.
    static func reason(_ text: String, lines: Int = 3) -> String? {
        let tail = text.split(separator: "\n").suffix(lines).map {
            String($0).replacingOccurrences(of: "^[✗!✓] ", with: "", options: .regularExpression)
        }
        return tail.isEmpty ? nil : tail.joined(separator: "\n")
    }
}

/// Папки с проектами. Это категории вроде ~/Developer или ~/Work, а не сами проекты: проектами считаются их
/// подпапки. У каждой видно, сколько в ней проектов, можно добавить еще и убрать лишнюю. Общий для мастера первого
/// запуска и Настроек, пишет то же, что agentmeister projects-dir.
struct ProjectsFolderPicker: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    let l: L
    @State private var busy = false
    @State private var error: String?

    private var folders: [String] {
        let list = settings.state.projectsDirs ?? []
        return list.isEmpty ? [settings.state.projectsDir].filter { !$0.isEmpty } : list
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(folders, id: \.self) { folder in
                let count = settings.state.projects.filter { ($0.path as NSString).deletingLastPathComponent == folder }.count
                HStack(spacing: 12) {
                    Image(systemName: "folder").font(.system(size: 18)).foregroundStyle(Ink.muted)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(tilde(folder))
                            .font(.system(size: 13, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(count == 0 ? l.t("Проектов здесь нет", "No projects here")
                                        : l.t("Проектов внутри: \(count)", count == 1 ? "1 project inside" : "\(count) projects inside"))
                            .font(.system(size: 12))
                            .foregroundStyle(count == 0 ? Ink.amber : Ink.muted)
                    }
                    Spacer(minLength: 8)
                    if folders.count > 1 {
                        Button {
                            run(["projects-dir", "remove", folder])
                        } label: {
                            Image(systemName: "minus.circle").font(.system(size: 14)).foregroundStyle(Ink.muted)
                                .frame(width: 24, height: 24)
                        }
                        .buttonStyle(.hoverCircle())
                        .help(l.t("Убрать папку из списка, сами проекты останутся на месте", "Remove the folder from the list, the projects stay where they are"))
                        .disabled(busy)
                    }
                }
            }
            HStack(spacing: 8) {
                Button { choose() } label: { Label(l.t("Добавить папку с проектами…", "Add a folder of projects…"), systemImage: "plus") }
                    .buttonStyle(PillStyle(small: true))
                    .disabled(busy)
                if busy { ProgressView().controlSize(.small) }
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// Команда agentmeister с выводом ошибки: отказ (папка вложена в другую, это сам проект) виден под списком.
    private func run(_ args: [String]) {
        busy = true
        error = nil
        let quote = { (text: String) in "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        let command = ([LoginEnvironment.agentmeister] + args).map(quote).joined(separator: " ")
        Task.detached {
            let (code, out) = TerminalTab.shell(command)
            let message = out.split(separator: "\n").last.map(String.init) ?? ""
            await MainActor.run {
                busy = false
                if code != 0 { error = message.isEmpty ? l.t("Команда не сработала", "The command failed") : message }
                backend.refresh()
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = l.t("Добавить", "Add")
        panel.message = l.t("Выбери папку, в которой лежат проекты, например ~/Developer. Не сам проект, а папку уровнем выше.",
                            "Pick the folder that holds your projects, like ~/Developer. Not a project itself, the folder one level up.")
        panel.directoryURL = URL(fileURLWithPath: folders.first ?? NSHomeDirectory())
        guard panel.runModal() == .OK, var url = panel.url else { return }
        // выбрали сам проект (в нем есть git): предложить папку уровнем выше
        if FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) {
            let parent = url.deletingLastPathComponent()
            let alert = NSAlert()
            alert.messageText = l.t("Это проект, а не папка с проектами", "This is a project, not a folder of projects")
            alert.informativeText = l.t("В \(url.lastPathComponent) есть git, это сам проект. Agentmeister ждет папку, в которой лежат проекты. Добавить \(tilde(parent.path))?",
                                        "\(url.lastPathComponent) has git, so it is a project itself. Agentmeister wants the folder that holds projects. Add \(tilde(parent.path)) instead?")
            alert.addButton(withTitle: l.t("Добавить \(parent.lastPathComponent)", "Add \(parent.lastPathComponent)"))
            alert.addButton(withTitle: l.cancel)
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            url = parent
        }
        if folders.contains(url.path) {
            error = l.t("\(tilde(url.path)) уже в списке", "\(tilde(url.path)) is already listed")
            return
        }
        // первая настройка: ~/Developer по умолчанию заменяется выбранной папкой, если в нем нет проектов
        let replaceDefault = folders == [NSHomeDirectory() + "/Developer"] && settings.state.projects.allSatisfy(\.isHome)
        run(["projects-dir"] + (replaceDefault ? [] : ["add"]) + [url.path])
    }
}

/// Язык и вид. Язык общий с CLI (agentmeister lang), вид хранит само приложение.
struct GeneralPane: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @EnvironmentObject var ui: UIState
    @Environment(\.openWindow) private var openWindow
    @AppStorage(Appearance.key) private var appearance = Appearance.system.rawValue
    @AppStorage(MenuBarPrefs.showKey) private var showMenuBar = true
    @AppStorage(MenuBarPrefs.keepRunningKey) private var keepRunning = true
    @AppStorage(BrewSync.enabledKey) private var brewSync = true
    @AppStorage(AgentUpdates.atLaunchKey) private var agentUpdatesAtLaunch = true
    @AppStorage(AgentUpdates.intervalKey) private var agentUpdatesInterval = 6
    @State private var skippedForgotten = false
    @AppStorage(SubAgentPrefs.keepKey) private var subagentMinutes = 15
    @AppStorage(SleepPrefs.key) private var sleepHours = 0
    @ObservedObject private var updates = Updates.shared

    var l: L { L(settings.state.lang) }

    var body: some View {
        PaneTitle(l.t("Основные", "General"))
        GlassSection(spacing: 16) {
            SettingsRow(l.t("Язык", "Language"),
                        l.t("Язык общий для приложения и agentmeister в терминале, это agentmeister lang. Как в системе значит русский, только если он стоит первым в macOS, иначе английский.",
                            "The app and agentmeister in a terminal share it, same as agentmeister lang. System means Russian only when it comes first in macOS, English otherwise.")) {
                SegmentedCapsule(selection: Binding(
                    get: { settings.state.langSetting ?? "auto" },
                    set: { value in Task { _ = await backend.perform(["lang", value]) } }
                ), options: [("auto", l.t("Как в системе", "System"), nil), ("ru", "Русский", nil), ("en", "English", nil)], compact: true)
            }
            Divider()
            VStack(alignment: .leading, spacing: 14) {
                VStack(alignment: .leading, spacing: 3) {
                    SettingsHeading(l.t("Оформление", "Appearance"))
                    Text(l.t("Превью показывают окно приложения в каждой теме.", "Previews show the app window in each theme."))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
                AppearancePicker(selection: $appearance, l: l)
            }
        }
        GlassSection {
            SettingsRow(l.t("Мастер первого запуска", "First-run setup"),
                        l.t("Те же семь шагов, что при первом запуске: папки проектов, агенты, proxy, вход, режимы и разрешения.",
                            "The same seven steps as on first launch: project folders, agents, proxy, sign-in, modes and permissions.")) {
                Button {
                    Workspace.openSheet {
                        ui.onboardingStep = 0
                        ui.showOnboarding = true
                        openWindow(id: "main")
                        Workspace.bringMainWindowForward()
                    }
                } label: { Label(l.t("Открыть мастер", "Open setup"), systemImage: "wand.and.stars") }
                    .buttonStyle(PillStyle(small: true))
            }
            Divider()
            SettingsRow(l.t("История изменений", "Version history"),
                        l.t("Что появилось в каждой версии. Свежий список берется с GitHub, без сети виден тот, что в приложении.",
                            "What each version brought. The latest list comes from GitHub, offline you see the one in the app.")) {
                Button { ui.showNews(history: true) { openWindow(id: "main") } } label: { Label(l.t("Открыть историю", "Open history"), systemImage: "clock.arrow.circlepath") }
                    .buttonStyle(PillStyle(small: true))
                    .disabled(WhatsNew.all.isEmpty)
            }
        }
        GlassSection {
            SettingsHeading(l.t("Папки с проектами", "Project folders"))
            ProjectsFolderPicker(l: l)
            Note(text: l.t("Это папки, в которых лежат проекты, например ~/Developer и ~/Work, а не сами проекты. Проектом считается каждая их подпапка. Список общий с agentmeister в терминале, это agentmeister projects-dir.",
                           "These are folders that hold projects, like ~/Developer and ~/Work, not projects themselves. Each of their subfolders is a project. The app and agentmeister in a terminal share the list, same as agentmeister projects-dir."))
        }
        GlassSection {
            SettingsRow(l.t("Показывать в строке меню", "Show in menu bar"),
                        l.t("Значок показывает, работает ли агент или ждет ответа. В панели открытые сессии, proxy, host-run и новая сессия.",
                            "The icon shows whether an agent is working or waiting for you. Its panel lists open sessions, proxy, host-run and starts a new session.")) {
                HeaderSwitch(label: l.t("Показывать в строке меню", "Show in menu bar"), on: showMenuBar) { showMenuBar = $0 }
            }
            Divider()
            SettingsRow(l.t("Оставаться в строке меню после закрытия окна", "Keep running in the menu bar when the window closes"),
                        l.t("Агенты во вкладках работают дальше, значок из Dock уходит, пока окно закрыто. Окно вернет кнопка Окно в строке меню. Выключено: закрытое окно завершает приложение и всех агентов.",
                            "Agents in tabs keep running and the Dock icon goes away while the window is closed. Window in the menu bar brings it back. Off: closing the window quits the app and every agent.")) {
                HeaderSwitch(label: l.t("Оставаться в строке меню", "Keep running in the menu bar"), on: keepRunning && showMenuBar) { keepRunning = $0 }
                    .disabled(!showMenuBar)
            }
        }
        GlassSection {
            SettingsRow(l.t("Усыплять вкладки без дела", "Put idle tabs to sleep"),
                        l.t("Агент останавливается и освобождает память, вкладка остается с последним экраном. Вкладка с работой, вопросом или текстом в строке ввода не засыпает. Первый запрос после долгого сна заново читает контекст и тратит больше лимита.",
                            "The agent stops and frees its memory, and the tab keeps its last screen. A tab with work, a question or text in the prompt stays awake. After a long sleep the first request reads the context again and uses more of the limit.")) {
                SegmentedCapsule(selection: $sleepHours, options: SleepPrefs.hours.map { ($0, SleepPrefs.title($0, l), nil) }, compact: true)
            }
        }
        if updates.available {
            GlassSection {
                Text(l.t("Обновления", "Updates")).font(.system(size: 13, weight: .semibold))
                SettingsRow(l.t("Проверять обновления", "Check for updates"),
                            l.t("Раз в день, без этого только из меню приложения.", "Once a day; without it, only from the app menu.")) {
                    HeaderSwitch(label: l.t("Проверять обновления", "Check for updates"), on: updates.autoCheck) { updates.autoCheck = $0 }
                }
                Divider()
                SettingsRow(l.t("Скачивать и ставить при выходе", "Download and install on quit"),
                            l.t("Иначе Agentmeister спросит, ставить ли новую версию.", "Otherwise Agentmeister asks before installing a new version.")) {
                    HeaderSwitch(label: l.t("Ставить обновления", "Install updates"), on: updates.autoInstall) { updates.autoInstall = $0 }
                        .disabled(!updates.autoCheck)
                }
                Divider()
                SettingsRow(l.t("Обновлять agentmeister и promptsill в Homebrew", "Upgrade agentmeister and promptsill in Homebrew"),
                            l.t("После обновления приложения, если они стоят из kopylovis/tap. Лог в ~/Library/Logs/Agentmeister/brew-upgrade.log.",
                                "After the app updates, if they're installed from kopylovis/tap. Log in ~/Library/Logs/Agentmeister/brew-upgrade.log.")) {
                    HeaderSwitch(label: l.t("Обновлять Homebrew", "Upgrade Homebrew"), on: brewSync) { brewSync = $0 }
                }
            }
        }
        GlassSection {
            let skipped = LaunchSpec.Agent.allCases.compactMap { agent in AgentUpdates.skipped(agent).map { "\(agent.name) \($0)" } }
            SettingsRow(l.t("Спрашивать об обновлениях агентов", "Ask about agent updates"),
                        l.t("Claude Code, Codex, Antigravity и Ori Code.", "Claude Code, Codex, Antigravity and Ori Code.")
                        + (skipped.isEmpty || skippedForgotten ? "" : l.t(" Пропущены ", " Skipped: ") + skipped.joined(separator: ", ") + ".")) {
                HeaderSwitch(label: l.t("Спрашивать об обновлениях агентов", "Ask about agent updates"), on: agentUpdatesAtLaunch) { agentUpdatesAtLaunch = $0 }
            }
            if agentUpdatesAtLaunch {
                SettingsRow(l.t("Как часто проверять", "How often to check"),
                            l.t("При запуске и потом по расписанию, пока приложение открыто. Новая версия откроет тот же лист.",
                                "At launch and then on a schedule while the app is open. A new version opens the same sheet.")) {
                    Picker(l.t("Как часто проверять", "How often to check"), selection: $agentUpdatesInterval) {
                        ForEach(AgentUpdates.intervals, id: \.self) { hours in
                            Text(hours == 0 ? l.t("Только при запуске", "Only at launch") : l.t("Каждые \(hours) ч", "Every \(hours) h")).tag(hours)
                        }
                    }
                    .labelsHidden()
                    .fixedSize()
                }
            }
            if settings.state.proxy?.configured == true {
                SettingsRow(l.t("Маршрут обновлений", "Update route"),
                            l.t("Как проверять и скачивать агентов. Авто значит через proxy по очереди, а при ⌘R маршрутом вкладки. /restart внутри Claude через proxy всегда идет маршрутом сессии.",
                                "How agents are checked and downloaded. Auto means through the proxy in order, and on ⌘R the tab's route. /restart inside proxied Claude always uses the session's route.")) {
                    UpdateRouteMenu(proxy: settings.state.proxy, l: l)
                }
            }
            if !skipped.isEmpty && !skippedForgotten {
                Button(l.t("Забыть пропущенные версии", "Forget skipped versions")) {
                    AgentUpdates.forgetSkipped()
                    skippedForgotten = true
                }
                .buttonStyle(.textLink)
                .font(.system(size: 12))
            }
        }
        GlassSection {
            Text(l.t("Дополнительно", "Advanced")).font(.system(size: 13, weight: .semibold))
            if let hint = settings.state.sessionDefaults?.compactHintK {
                SettingsRow(l.t("Подсказка о /compact", "/compact hint"),
                            l.t("Когда контекст сессии больше этого, счетчик контекста и /slim советуют /compact.",
                                "Above this context size the context meter and /slim suggest /compact.")) {
                    HStack(spacing: 6) {
                        NumberField(value: hint) { value in Task { _ = await backend.perform(["defaults", "compact-hint", String(value)]) } }
                        Text(l.t("тыс. токенов", "k tokens")).foregroundStyle(Ink.muted).fixedSize()
                    }
                }
                Divider()
            }
            SettingsRow(l.t("Субагенты в списке", "Subagents in the list"),
                        l.t("Сколько минут субагент или workflow виден в ряду подзадач после последней записи.",
                            "How many minutes a subagent or a workflow stays in the subtask row after its last write.")) {
                HStack(spacing: 6) {
                    NumberField(value: subagentMinutes) { subagentMinutes = max(1, min($0, 240)) }
                    Text(l.t("мин", "min")).foregroundStyle(Ink.muted).fixedSize()
                }
            }
        }
    }
}

/// Системный, светлый или темный вид. Применяется ко всем окнам через NSApp.appearance.
enum Appearance: String, CaseIterable {
    case system, light, dark
    static let key = "appearance"

    @MainActor
    static func apply(_ raw: String) {
        switch Appearance(rawValue: raw) ?? .system {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }
}

/// Три превью темы равными колонками на всю ширину, подпись под превью, выбранное обведено акцентом. Общий для
/// мастера первого запуска и Настроек.
struct AppearancePicker: View {
    @Binding var selection: String
    let l: L

    var body: some View {
        HStack(alignment: .top, spacing: 16) {
            ForEach(Appearance.allCases, id: \.self) { item in
                AppearanceOption(item: item, title: title(item), on: selection == item.rawValue) {
                    selection = item.rawValue
                    Appearance.apply(item.rawValue)
                }
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func title(_ item: Appearance) -> String {
        switch item {
        case .system: l.t("Как в системе", "System")
        case .light: l.t("Светлая", "Light")
        case .dark: l.t("Темная", "Dark")
        }
    }
}

/// Одно превью темы с подписью. Подсветка под курсором только на самом превью, не на подписи.
private struct AppearanceOption: View {
    let item: Appearance
    let title: String
    let on: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        Button(action: action) {
            VStack(alignment: .leading, spacing: 8) {
                ThemeMiniature(item: item)
                    .aspectRatio(2, contentMode: .fit)
                    .frame(maxWidth: .infinity)
                    .clipShape(shape)
                    .overlay(shape.strokeBorder(Ink.buttonBorder))
                    .overlay(shape.fill(hover && !on ? Ink.hover : .clear))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(on ? Color.accentColor : .clear, lineWidth: 2)
                        .padding(-4))
                Text(title)
                    .fontWeight(on ? .semibold : .regular)
                    .foregroundStyle(Ink.text)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Главное окно Agentmeister в миниатюре для превью темы: полоса проектов с тремя плитками, две вкладки и
/// терминал с несколькими строками, одна зеленая. У светлой и темной свои цвета, текущая тема приложения на них
/// не влияет. Системная поделена пополам: слева светлая, справа темная. Цвета из макета GeneralRows.dc.html.
struct ThemeMiniature: View {
    let item: Appearance

    struct Tones {
        let window: Color
        let rail: Color
        let tiles: [Color]
        let strip: Color
        let tabOn: Color
        let tabOff: Color
        let panel: Color
        let heading: Color
        let line: Color
        let green: Color
    }

    static let light = Tones(window: Color(hex: 0xEEF0F4), rail: .white,
                             tiles: [Color(hex: 0x6C8F4E), Color(hex: 0x4D7CF0), Color(hex: 0xC58B5C)],
                             strip: .white, tabOn: Color(hex: 0xDFE7FB), tabOff: Color(hex: 0xEEF0F4),
                             panel: .white, heading: Color(hex: 0xD7DAE1), line: Color(hex: 0xE6E8ED), green: Color(hex: 0xB5E0C5))
    static let dark = Tones(window: Color(hex: 0x161618), rail: Color(hex: 0x2A2A2D),
                            tiles: [Color(hex: 0x6C8F4E), Color(hex: 0x4D7CF0), Color(hex: 0x8A5A3C)],
                            strip: Color(hex: 0x2A2A2D), tabOn: Color(hex: 0x2D3B5C), tabOff: Color(hex: 0x38383B),
                            panel: Color(hex: 0x0C0C0D), heading: Color(hex: 0x3A3A3D), line: Color(hex: 0x2A2A2D), green: Color(hex: 0x2F6B47))

    var body: some View {
        switch item {
        case .light: window(Self.light)
        case .dark: window(Self.dark)
        case .system:
            HStack(spacing: 0) {
                HStack(spacing: 5) {
                    rail(Self.light, width: 26, tile: 12)
                    terminal(Self.light, short: true)
                }
                .padding(7)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Self.light.window)
                terminal(Self.dark, short: true)
                    .padding(7)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Self.dark.window)
            }
        }
    }

    private func window(_ t: Tones) -> some View {
        HStack(spacing: 5) {
            rail(t, width: 30, tile: 14)
            VStack(spacing: 4) {
                HStack(spacing: 3) {
                    RoundedRectangle(cornerRadius: 2).fill(t.tabOn).frame(width: 28)
                    RoundedRectangle(cornerRadius: 2).fill(t.tabOff).frame(width: 28)
                }
                .padding(3)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 12)
                .background(RoundedRectangle(cornerRadius: 4).fill(t.strip))
                terminal(t, short: false)
            }
        }
        .padding(7)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(t.window)
    }

    private func rail(_ t: Tones, width: CGFloat, tile: CGFloat) -> some View {
        VStack(spacing: 4) {
            ForEach(Array(t.tiles.enumerated()), id: \.offset) { _, color in
                RoundedRectangle(cornerRadius: 3).fill(color).frame(height: tile)
            }
        }
        .padding(4)
        .frame(width: width)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(RoundedRectangle(cornerRadius: 5).fill(t.rail))
    }

    /// Строки терминала долями ширины: заголовок, текст и одна зеленая.
    private func terminal(_ t: Tones, short: Bool) -> some View {
        let lines: [(CGFloat, CGFloat, Color)] = short
            ? [(0.6, 6, t.heading), (0.8, 4, t.line), (0.7, 4, t.line), (0.5, 4, t.green)]
            : [(0.55, 5, t.heading), (0.85, 4, t.line), (0.75, 4, t.line), (0.45, 4, t.green), (0.65, 4, t.line)]
        return GeometryReader { g in
            VStack(alignment: .leading, spacing: short ? 4 : 5) {
                ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                    RoundedRectangle(cornerRadius: 2).fill(line.2).frame(width: g.size.width * line.0, height: line.1)
                }
            }
        }
        .clipped()
        .padding(6)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(RoundedRectangle(cornerRadius: 5).fill(t.panel))
    }
}

/// Proxy и host-run одним разделом, как в макете Settings.dc.html.
struct ProxyHostRunPane: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @EnvironmentObject var workspace: Workspace
    let data: SettingsData?
    let reload: () async -> Void
    @AppStorage(BrowserSettings.forAgentKey) private var browserForAgent = true
    @AppStorage(BrowserSettings.linkPlaceKey) private var linkPlace = BrowserSettings.linkPlace.rawValue
    @AppStorage(ChromeProfile.key) private var chromium = ""
    @State private var confirmRemove = false
    @State private var settingUp = false
    @State private var adding = false

    var l: L { L(settings.state.lang) }

    var body: some View {
        let p = data?.proxy
        PaneTitle(text: l.t("Proxy и host-run", "Proxy and host-run")) {
            if let p {
                StatusChip(text: !p.configured ? l.proxyOff : p.running == true ? l.t("mihomo работает", "mihomo running") : l.t("mihomo ждет сессию", "mihomo waits for a session"),
                           ok: p.running == true)
            }
        }
        if let p {
            GlassSection {
                Text(l.t("Proxy для сессий", "Session proxy")).font(.system(size: 17, weight: .semibold))
                Text(l.t("Каждая сессия через proxy идет в sandbox-exec, ограничение действует с запуска. Маршрут выбирается для вкладки и меняется перезапуском той же сессии.",
                         "Every proxied session runs in sandbox-exec, the restriction applies from launch. The route is set per tab and changes when you restart the same session."))
                    .foregroundStyle(Ink.muted)
                    .frame(maxWidth: 640, alignment: .leading)
                HStack(alignment: .top, spacing: 12) {
                    Tile {
                        Text(p.strict == true ? l.t("Профиль Claude Code, строгий", "Claude Code profile, strict")
                                              : l.t("Профиль Claude Code", "Claude Code profile")).fontWeight(.semibold)
                        Note(text: p.strict == true
                             ? l.t("Без прямой сети и DNS, кроме localhost. ssh, scp и git по ssh идут через mihomo, домашняя сеть доступна по IP.",
                                   "No direct network or DNS except localhost. ssh, scp and git over ssh go through mihomo, the home network is reachable by IP.")
                             : l.t("Внешние порты 80 и 443 только через mihomo, по TCP и QUIC. SSH, локальные серверы и unix-сокеты работают как обычно.",
                                   "External ports 80 and 443 go only through mihomo, over TCP and QUIC. SSH, local servers and Unix sockets work as usual."))
                    }
                    Tile {
                        Text(l.t("Строгий профиль Codex", "Strict Codex profile")).fontWeight(.semibold)
                        Note(text: l.t("Сеть только через порт mihomo. git подписывает через SSH_AUTH_SOCK текущего пользователя.",
                                       "Network only through the mihomo port. git can sign through the current user's SSH_AUTH_SOCK."))
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                HStack(alignment: .top, spacing: 12) {
                    Tile {
                        Text(l.t("Выход", "Exit")).font(.system(size: 11)).foregroundStyle(Ink.faint)
                        Text(p.exit ?? "—").font(.system(size: 22, weight: .semibold))
                        Text([p.protocol, p.ip].compactMap { $0 }.joined(separator: " · "))
                            .font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted)
                    }
                    let agents = workspace.tabs.filter { $0.spec.utility == nil }
                    let directOnes = agents.filter { !$0.spec.proxied }
                    Tile {
                        Text(l.t("Сессий через proxy", "Sessions via proxy")).font(.system(size: 11)).foregroundStyle(Ink.faint)
                        Text(l.t("\(agents.count - directOnes.count) из \(agents.count)", "\(agents.count - directOnes.count) of \(agents.count)"))
                            .font(.system(size: 22, weight: .semibold))
                        if !directOnes.isEmpty {
                            let names = Set(directOnes.map(\.spec.projectName)).sorted()
                            Text(names.joined(separator: ", ") + (names.count == 1 ? l.t(" идет напрямую", " goes direct") : l.t(" идут напрямую", " go direct")))
                                .font(.system(size: 12)).foregroundStyle(Ink.direct).lineLimit(2)
                        }
                    }
                    Tile {
                        Text(l.t("Новые сессии", "New sessions")).font(.system(size: 11)).foregroundStyle(Ink.faint)
                        // "спрашивать каждый раз" тоже маршрут через proxy: повторный щелчок по нему режим не сбрасывает
                        let route = p.defaultRoute == "direct" ? "direct" : "proxy"
                        SegmentedCapsule(selection: Binding(
                            get: { route },
                            set: { value in
                                guard value != route else { return }
                                Task { _ = await backend.perform(["proxy", "remember", value == "direct" ? "direct" : "vps"]); await reload() }
                            }
                        ), options: [("proxy", l.viaProxy, Ink.teal), ("direct", l.directly, Ink.direct)])
                        .font(.system(size: 12))
                        .accessibilityLabel(l.t("Маршрут по умолчанию", "Default route"))
                        if p.defaultRoute != "direct", let subs = p.subscriptions, subs.count > 1 {
                            DefaultSubscriptionPicker(proxy: p, subscriptions: subs) { value in
                                Task { _ = await backend.perform(["proxy", "remember", value]); await reload() }
                            }
                            .font(.system(size: 12))
                            .accessibilityLabel(l.t("Подписка по умолчанию", "Default subscription"))
                        }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
                if p.configured {
                    TargetRoutes(proxy: p, reload: reload)
                    ProxyProtection(proxy: p, reload: reload)
                        .id("proxy-protection")
                    // действия плитками с пояснением: по одному названию кнопки было непонятно, что она сделает
                    ProxyActions(reload: reload)
                    ProxySubscriptions(subscriptions: p.subscriptions ?? [], mainCountry: p.country, reload: reload)
                }
                HStack(spacing: 8) {
                    if p.configured {
                        Spacer()
                        Button(l.t("Удалить proxy", "Remove proxy"), role: .destructive) { confirmRemove = true }
                            .buttonStyle(.textLink(Ink.red))
                            .foregroundStyle(Ink.red)
                            .font(.system(size: 12))
                    } else {
                        Button(l.t("Настроить proxy", "Set up proxy")) { settingUp = true }
                            .buttonStyle(PillStyle(prominent: true))
                    }
                }
                .sheet(isPresented: $settingUp) {
                    ProxySourceSheet(title: l.t("Настроить proxy", "Set up proxy"), onFinish: reload)
                }
                .confirmationDialog(l.t("Удалить настройку proxy?", "Remove the proxy setup?"), isPresented: $confirmRemove) {
                    Button(l.t("Удалить", "Remove"), role: .destructive) {
                        Task { _ = await backend.perform(["proxy", "remove"]); await reload() }
                    }
                } message: {
                    Text(l.t("Подписка и конфиг mihomo удалятся. Сессии через proxy перестанут запускаться, пока proxy не настроен снова.",
                             "The subscription and the mihomo config go away. Proxied sessions won't start until the proxy is set up again."))
                }
            }
            GlassSection(spacing: 10) {
                SettingsHeading(l.t("Браузер через proxy", "Proxy browser"))
                SettingsRow(l.t("Страницы от агента через proxy", "Pages the agent opens go through the proxy"),
                            titleFont: .system(size: 13)) {
                    Toggle(l.t("Страницы от агента через proxy", "Pages the agent opens go through the proxy"), isOn: $browserForAgent)
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
                SettingsRow(l.t("Ссылки по клику из вкладки", "Links you click in a tab"), titleFont: .system(size: 13)) {
                    Picker(l.t("Ссылки по клику из вкладки", "Links you click in a tab"), selection: $linkPlace) {
                        Text(l.t("Спрашивать", "Ask")).tag(LinkPlace.ask.rawValue)
                        Text(l.t("Окно Agentmeister", "Agentmeister window")).tag(LinkPlace.builtin.rawValue)
                        if ChromeProfile.app != nil {
                            Text(l.t("Отдельный профиль \(ChromeProfile.name)", "Separate \(ChromeProfile.name) profile")).tag(LinkPlace.chrome.rawValue)
                        }
                        Text(l.t("Браузер по умолчанию", "Default browser")).tag(LinkPlace.system.rawValue)
                    }
                    .labelsHidden()
                    // запомненный Chrome без Chrome: в списке его нет, ссылка все равно спросит
                    .onAppear { if linkPlace == LinkPlace.chrome.rawValue && ChromeProfile.app == nil { linkPlace = LinkPlace.ask.rawValue } }
                }
                if ChromeProfile.installed.count > 1 {
                    SettingsRow(l.t("Браузер для отдельного профиля", "Browser for the separate profile"),
                                l.t("Тот, что откроет вход и ссылки через proxy, с профилем на каждый маршрут.",
                                    "The one that opens sign-in and links through the proxy, with a profile per route."),
                                titleFont: .system(size: 13)) {
                        Picker(l.t("Браузер для отдельного профиля", "Browser for the separate profile"), selection: $chromium) {
                            ForEach(ChromeProfile.installed, id: \.id) { Text($0.name).tag($0.id) }
                        }
                        .labelsHidden()
                        .frame(width: 160)
                        .onAppear { if !ChromeProfile.installed.contains(where: { $0.id == chromium }) { chromium = ChromeProfile.chosen?.id ?? "" } }
                    }
                }
                Note(text: l.t("Страницы, которые агент во вкладке через proxy открывает сам (артефакты, OAuth для MCP), идут через тот же mihomo: в отдельный профиль, если он выбран для ссылок, иначе во встроенный браузер. У входа в агента свое окно и свой выбор. Если mihomo не запущен, браузер ничего не грузит. Ссылку, по которой кликнули во вкладке через proxy, приложение открывает там, где выбрано, или спрашивает. В вопросе можно запомнить выбор.",
                               "Pages a proxied tab opens by itself (artifacts, MCP OAuth) go through the same mihomo: to the separate profile if you picked it for links, otherwise to the built-in browser. Agent sign-in has its own window and its own choice. With mihomo stopped the browser loads nothing. A link you click in a proxied tab opens where you picked, or the app asks. The question can remember your choice."))
            }
        } else {
            ProgressView()
        }
        if let h = data?.hostRun {
            GlassSection {
                HStack(spacing: 12) {
                    Text("host-run").font(.system(size: 17, weight: .semibold))
                        .settingsAnchor(l.t("Команды host-run", "host-run commands"))
                    Text(l.t("Команды, которые приложение запускает вне песочницы с прямой сетью", "Commands the app runs outside the sandbox with direct network access"))
                        .foregroundStyle(Ink.muted)
                        .lineLimit(2)
                    Spacer()
                    Button(l.t("Добавить команду", "Add command")) { adding = true }
                        .buttonStyle(PillStyle(prominent: true))
                }
                HStack(spacing: 8) {
                    GlowDot(color: h.running ? Ink.tealDot : Ink.amberDot)
                    Text(h.running ? l.t("Исполнитель работает", "The runner is running") + (h.version.map { ", " + $0 } ?? "")
                                   : l.t("Исполнитель не запущен, он поднимется с новой сессией через proxy", "The runner isn't running, it starts with a new proxied session"))
                }
                .font(.system(size: 12))
                .foregroundStyle(h.running ? Ink.teal : Ink.amber)
                HostRunTable(commands: h.commands, l: l) { name in
                    Task { _ = await backend.perform(["host-run", "remove", name]); await reload() }
                }
                Note(text: l.t("Список меняешь только ты, из сессии агента он открыт на чтение. Сейчас его держит файл ~/.config/agentmeister/host-run/commands.json, приложение читает тот же файл. Добавление и удаление подтверждаешь ты, мышью в окне на Mac или с подключенного телефона.",
                               "Only you can change this list. Agent sessions can read it but not write it. It lives in ~/.config/agentmeister/host-run/commands.json today, and the app reads the same file. You confirm adding and removing with a mouse click in a window on the Mac or from a connected phone."))
            }
            .sheet(isPresented: $adding) {
                AddHostRunSheet(l: l) { Task { await reload() } }
            }
        }
    }
}

/// Таблица белого списка: имя, папка, команда, разрешены ли аргументы. Удаление через меню строки.
struct HostRunTable: View {
    let commands: [SettingsData.HostRun.Command]
    let l: L
    let remove: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            row(l.t("Имя", "Name"), l.t("Папка", "Folder"), l.t("Команда", "Command"), l.t("Аргументы", "Arguments"), header: true)
            ForEach(commands) { c in
                Rectangle().fill(Ink.hairline).frame(height: 1)
                row(c.name, tilde(c.cwd ?? ""), (c.run ?? []).joined(separator: " "), c.args ? l.t("да", "yes") : l.t("нет", "no"),
                    header: false, argsOn: c.args)
                    .contextMenu {
                        Button(l.t("Удалить из списка…", "Remove from the list…"), role: .destructive) { remove(c.name) }
                    }
            }
            if commands.isEmpty {
                Text(l.t("Пока пусто", "Empty for now")).foregroundStyle(Ink.muted).padding(12)
            }
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private func row(_ a: String, _ b: String, _ c: String, _ d: String, header: Bool, argsOn: Bool = true) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            Text(a).frame(width: 170, alignment: .leading)
            Text(b).frame(width: 200, alignment: .leading)
            Text(c).frame(maxWidth: .infinity, alignment: .leading)
            Text(d).frame(width: 80, alignment: .leading).foregroundStyle(header ? Ink.faint : argsOn ? Ink.text : Ink.faint)
        }
        .font(header ? .system(size: 11, weight: .semibold) : .system(size: 12, design: .monospaced))
        .foregroundStyle(header ? Ink.faint : Ink.text)
        .lineLimit(1)
        .truncationMode(.middle)
        .padding(.horizontal, 12)
        .padding(.vertical, header ? 8 : 9)
    }
}

/// Добавить команду в белый список host-run. Запрос идет через исполнитель, на Mac появится окно подтверждения.
struct AddHostRunSheet: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @Environment(\.dismiss) private var dismiss
    let l: L
    let done: () -> Void
    @State private var name = ""
    @State private var folder = ""
    @State private var command = ""
    @State private var args = false
    @State private var busy = false
    @State private var failed = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Новая команда host-run", "New host-run command")).font(.system(size: 17, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 10) {
                GridRow {
                    Text(l.t("Имя", "Name")).foregroundStyle(Ink.muted)
                    TextField("myapp-build", text: $name).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                }
                GridRow {
                    Text(l.t("Папка", "Folder")).foregroundStyle(Ink.muted)
                    HStack {
                        TextField("~/Developer/myapp", text: $folder).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                        Button(l.t("Выбрать…", "Choose…")) { choose() }
                            .buttonStyle(PillStyle(small: true))
                    }
                }
                GridRow {
                    Text(l.t("Команда", "Command")).foregroundStyle(Ink.muted)
                    TextField("swift build", text: $command).textFieldStyle(.roundedBorder).font(.system(.body, design: .monospaced))
                }
                GridRow {
                    Color.clear.frame(width: 1, height: 1)
                    Toggle(l.t("Сессия может дописывать аргументы", "The session may append arguments"), isOn: $args)
                }
            }
            Note(text: l.t("После \"Добавить\" на Mac появится окно исполнителя. Запись появится, только если нажать в нем \"Разрешить\" мышью или трекпадом либо разрешить с подключенного телефона.",
                           "After Add the runner shows a window on the Mac. The entry appears only if you click Allow there with a mouse or trackpad, or allow it from a connected phone."))
            if failed {
                Text(l.t("Команда не добавлена: отказ, нет ответа или ошибка в запросе.", "Not added: denied, no answer or a bad request."))
                    .font(.system(size: 12)).foregroundStyle(Ink.red)
            }
            HStack {
                Spacer()
                PillButton(title: l.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Добавить", "Add"), prominent: true, busy: busy) { add() }
                    .keyboardShortcut(.defaultAction)
                .disabled(busy || name.isEmpty || folder.isEmpty || shellWords(command).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        if panel.runModal() == .OK, let url = panel.url { folder = tilde(url.path) }
    }

    private func add() {
        busy = true
        failed = false
        let cwd = (folder as NSString).expandingTildeInPath
        var argv = ["host-run", "add", name, "--cwd", cwd, "--run"] + shellWords(command)
        if args { argv.append("--args") }
        Task {
            let ok = await backend.perform(argv, quiet: true)
            busy = false
            if ok { done(); dismiss() } else { failed = true }
        }
    }
}

/// Разбить строку команды на слова, как оболочка: пробелы, одинарные и двойные кавычки.
func shellWords(_ text: String) -> [String] {
    var words: [String] = []
    var current = ""
    var quote: Character?
    var any = false
    for ch in text {
        if let q = quote {
            if ch == q { quote = nil } else { current.append(ch) }
        } else if ch == "\"" || ch == "'" {
            quote = ch
            any = true
        } else if ch.isWhitespace {
            if any || !current.isEmpty { words.append(current) }
            current = ""
            any = false
        } else {
            current.append(ch)
        }
    }
    if any || !current.isEmpty { words.append(current) }
    return words
}


/// Строгий режим и часовой пояс сессий через proxy: proxy strict и proxy timezone. Действуют в новых сессиях.
struct ProxyProtection: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @Environment(\.commandHost) private var host
    @ObservedObject private var runs = CommandRuns.shared
    let proxy: SettingsData.Proxy
    let reload: () async -> Void
    @State private var custom = false
    @State private var zone = ""
    @State private var zoneError = false
    @State private var customLocale = false
    @State private var localeText = ""
    @State private var localeError = false

    var l: L { L(settings.state.lang) }

    /// auto, off или custom для своего пояса.
    private var mode: String {
        if custom { return "custom" }
        switch proxy.timezone ?? "auto" {
        case "auto", "off": return proxy.timezone ?? "auto"
        default: return "custom"
        }
    }

    /// auto, off или custom для своей локали.
    private var localeMode: String {
        if customLocale { return "custom" }
        switch proxy.locale ?? "auto" {
        case "auto", "off": return proxy.locale ?? "auto"
        default: return "custom"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(l.t("Защита сессий", "Session protection")).font(.system(size: 13, weight: .semibold))
            SettingsRow(l.t("Строгий режим для всех сессий Claude Code", "Strict mode for every Claude Code session"),
                        l.t("Без прямой сети и DNS системы, кроме localhost. ssh, git по ssh, dig и nslookup идут через mihomo, домашняя сеть доступна по IP, ping не работает. Действует в новых сессиях, одну можно запустить командой agentmeister -x --strict. У открытой вкладки режим включается и снимается в ее меню.",
                            "No direct network or system DNS except localhost. ssh, git over ssh, dig and nslookup go through mihomo, the home network is reachable by IP, ping doesn't work. Applies to new sessions, a single one starts with agentmeister -x --strict. An open tab turns it on or off in its menu."),
                        titleFont: .system(size: 13)) {
                HStack(spacing: 12) {
                    // проверка идет в настоящей строгой песочнице, даже когда режим для всех выключен
                    Button {
                        CommandRuns.shared.start(["proxy", "test", "--strict"], title: l.t("Проверить строгий режим", "Check strict mode"),
                                                 icon: "lock.shield", host: host, sheet: true) { await reload() }
                    } label: {
                        if runs.latest(["proxy", "test", "--strict"])?.phase == .running {
                            ProgressView().controlSize(.small)
                        } else {
                            Text(l.t("Проверить", "Check"))
                        }
                    }
                    .buttonStyle(PillStyle(small: true))
                    .help(l.t("Прямой выход, DNS, выход через proxy и ssh через SOCKS изнутри строгой песочницы",
                              "Direct exit, DNS, the exit via proxy and ssh via SOCKS from inside a strict sandbox"))
                    Toggle(l.t("Строгий режим", "Strict mode"), isOn: Binding(
                        get: { proxy.strict == true },
                        set: { on in Task { _ = await backend.perform(["proxy", "strict", on ? "on" : "off"]); await reload() } }))
                        .toggleStyle(.switch)
                        .labelsHidden()
                }
            }
            strictCheckNote
            if let shield = proxy.shield { shieldRow(shield) }
            if ClaudeDesktop.app != nil || Demo.active {
                SettingsRow(l.t("Claude Desktop через proxy", "Claude Desktop through the proxy"),
                            l.t("Открывает Claude Desktop тем же маршрутом, что и сессии Claude, с часовым поясом и языком страны выхода. VPN не нужен, но нужна блокировка выше, потому что автообновление Claude Desktop идет мимо proxy. Из Dock он открывается без proxy.",
                                "Opens Claude Desktop on the same route as Claude sessions, with the exit country's time zone and language. No VPN needed, but the block above has to be on, because Claude Desktop's updater goes around the proxy. Opened from the Dock, it doesn't use the proxy."),
                            titleFont: .system(size: 13)) {
                    Button(l.t("Открыть", "Open")) { ClaudeDesktop.open(backend.state) }
                        .buttonStyle(PillStyle(small: true))
                }
            }
            SettingsRow(l.t("Часовой пояс сессий", "Session time zone"), zoneNote, titleFont: .system(size: 13)) {
                Picker(l.t("Часовой пояс сессий", "Session time zone"), selection: Binding(
                    get: { mode },
                    set: { value in
                        zoneError = false
                        if value == "custom" {
                            custom = true
                            zone = proxy.timezoneZone ?? ""
                        } else {
                            custom = false
                            Task { _ = await backend.perform(["proxy", "timezone", value]); await reload() }
                        }
                    })) {
                    Text(l.t("По стране выхода", "From the exit country")).tag("auto")
                    Text(l.t("Как у Mac", "Same as the Mac")).tag("off")
                    Text(l.t("Свой", "Custom")).tag("custom")
                }
                .labelsHidden()
                .fixedSize()
            }
            if mode == "custom" {
                HStack(spacing: 8) {
                    TextField("Asia/Almaty", text: $zone)
                        .textFieldStyle(.roundedBorder)
                        .frame(maxWidth: 220)
                        .onSubmit(applyZone)
                        .onChange(of: zone) { zoneError = false }
                    Button(l.t("Применить", "Apply"), action: applyZone)
                        .buttonStyle(PillStyle())
                        .disabled(zone.trimmingCharacters(in: .whitespaces).isEmpty)
                    if zoneError {
                        Text(l.t("Нет такого пояса", "No such time zone")).font(.system(size: 12)).foregroundStyle(Ink.red)
                    }
                }
            }
            localeRow
        }
        .onAppear {
            zone = proxy.timezone.flatMap { ["auto", "off"].contains($0) ? nil : $0 } ?? ""
            localeText = proxy.locale.flatMap { ["auto", "off"].contains($0) ? nil : $0 } ?? ""
        }
    }

    /// Что показала проверка песочницы перед последним запуском строгой сессии.
    @ViewBuilder private var strictCheckNote: some View {
        if let check = proxy.strictCheck {
            let when = Date(timeIntervalSince1970: TimeInterval(check.time))
                .formatted(Calendar.current.isDateInToday(Date(timeIntervalSince1970: TimeInterval(check.time)))
                           ? .dateTime.hour().minute() : .dateTime.day().month().hour().minute())
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: check.ok ? "checkmark.shield" : "exclamationmark.shield")
                    .foregroundStyle(check.ok ? Ink.teal : Ink.red)
                Text(check.ok
                     ? l.t("Перед запуском строгой сессии песочница проверяется изнутри. Последний раз \(when): прямой выход и DNS закрыты.",
                           "Every strict session checks its sandbox from inside before it starts. Last time \(when): direct exit and DNS are closed.")
                     : l.t("Проверка перед запуском \(when) нашла выход мимо proxy, сессия не запустилась: ",
                           "The check before the start at \(when) found a way around the proxy, the session didn't start: ")
                        + (check.failed ?? []).joined(separator: "; "))
                    .font(.system(size: 12))
                    .foregroundStyle(check.ok ? Ink.muted : Ink.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            Text(l.t("Перед запуском строгой сессии песочница проверяется изнутри: если прямой выход или DNS открыты, сессия не запустится.",
                     "Every strict session checks its sandbox from inside before it starts: if the direct exit or DNS is open, it doesn't start."))
                .font(.system(size: 12))
                .foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Щит Claude: переключатель ставит и убирает задание root через окно пароля macOS, поэтому идет командой с листом.
    @ViewBuilder private func shieldRow(_ shield: SettingsData.Proxy.Shield) -> some View {
        let on = ["proxy", "shield", "on", "--gui"], off = ["proxy", "shield", "off", "--gui"]
        SettingsRow(l.t("Блокировать Claude без VPN и proxy", "Block Claude without a VPN or proxy"),
                    l.t("Только блокирует, сам через proxy ничего не направляет. Claude Desktop, браузер и прямые сессии не смогут подключиться к Claude напрямую. Через VPN в режиме TUN или proxy Agentmeister все работает. Нужен пароль администратора.",
                        "Only blocks, doesn't send anything through the proxy. Claude Desktop, browsers and direct sessions can't connect to Claude directly. Through a VPN in TUN mode or Agentmeister's proxy everything works. Needs the administrator password."),
                    titleFont: .system(size: 13)) {
            HStack(spacing: 12) {
                if [on, off].contains(where: { runs.latest($0)?.phase == .running }) {
                    ProgressView().controlSize(.small)
                } else if shield.on && !shield.ok {
                    Button(l.t("Исправить", "Fix")) { runShield(on) }
                        .buttonStyle(PillStyle(small: true))
                }
                Toggle(l.t("Блокировать Claude без VPN и proxy", "Block Claude without a VPN or proxy"), isOn: Binding(
                    get: { shield.on },
                    set: { runShield($0 ? on : off) }))
                    .toggleStyle(.switch)
                    .labelsHidden()
            }
        }
        if shield.on {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: shield.ok ? "checkmark.shield" : "exclamationmark.shield")
                    .foregroundStyle(shield.ok ? Ink.teal : Ink.red)
                Text(shieldNote(shield))
                    .font(.system(size: 12))
                    .foregroundStyle(shield.ok ? Ink.muted : Ink.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func runShield(_ args: [String]) {
        CommandRuns.shared.start(args, title: l.t("Блокировать Claude без VPN и proxy", "Block Claude without a VPN or proxy"),
                                 icon: "lock.shield", host: host, sheet: true) { await reload() }
    }

    private func shieldNote(_ shield: SettingsData.Proxy.Shield) -> String {
        switch shield.problem {
        case nil: return l.t("Фильтр на месте, проверяется раз в минуту.", "The filter is in place, checked once a minute.")
        case "stale": return l.t("Фильтр давно не отвечал. Проверь, не выключен ли он в Системных настройках, Объекты входа.",
                                 "The filter hasn't answered for a while. Check that it isn't turned off in System Settings, Login Items.")
        case "outdated": return l.t("Фильтр от другой версии Agentmeister, обнови его.",
                                    "The filter is from another Agentmeister version, update it.")
        case "open": return l.t("Проверочное подключение мимо VPN не остановлено.", "The test connection around the VPN wasn't stopped.")
        default: return l.t("Фильтр установлен, но его правила не действуют.", "The filter is installed, but its rules aren't in force.")
        }
    }

    @ViewBuilder private var localeRow: some View {
        SettingsRow(l.t("Язык сессий", "Session language"), localeNote, titleFont: .system(size: 13)) {
            Picker(l.t("Язык сессий", "Session language"), selection: Binding(
                get: { localeMode },
                set: { value in
                    if value == "custom" {
                        customLocale = true
                        localeText = proxy.localeName ?? ""
                    } else {
                        customLocale = false
                        Task { _ = await backend.perform(["proxy", "locale", value]); await reload() }
                    }
                })) {
                Text(l.t("По стране выхода", "From the exit country")).tag("auto")
                Text(l.t("Как у Mac", "Same as the Mac")).tag("off")
                Text(l.t("Свой", "Custom")).tag("custom")
            }
            .labelsHidden()
            .fixedSize()
        }
        if localeMode == "custom" {
            HStack(spacing: 8) {
                TextField("en_US.UTF-8", text: $localeText)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 220)
                    .onSubmit(applyLocale)
                Button(l.t("Применить", "Apply"), action: applyLocale)
                    .buttonStyle(PillStyle())
                    .disabled(localeText.trimmingCharacters(in: .whitespaces).isEmpty)
                if localeError {
                    Text(l.t("Нет такой локали", "No such locale")).font(.system(size: 12)).foregroundStyle(Ink.red)
                }
            }
        }
    }

    private var localeNote: String {
        switch proxy.locale ?? "auto" {
        case "off":
            return l.t("Сессии через proxy видят язык Mac.", "Proxied sessions see the Mac's language.")
        case "auto":
            let name = proxy.localeName.map { " (\($0))" } ?? ""
            return l.t("LANG и LC_ALL страны выхода\(name), и тот же язык у профиля Chrome через proxy. Если у macOS нет ее языка, английский. Некоторые программы начнут отвечать на этом языке.",
                       "LANG and LC_ALL of the exit country\(name), and the same language in the proxied Chrome profile. English if macOS lacks its language. Some programs will answer in that language.")
        case let name:
            return l.t("Все сессии через proxy получают LANG \(name).", "Every proxied session gets LANG \(name).")
        }
    }

    private func applyLocale() {
        let value = localeText.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        Task {
            let ok = await backend.perform(["proxy", "locale", value], quiet: true)
            localeError = !ok
            if ok { customLocale = false }
            await reload()
        }
    }

    private var zoneNote: String {
        switch proxy.timezone ?? "auto" {
        case "off":
            return l.t("Сессии через proxy видят время Mac.", "Proxied sessions see the Mac's time.")
        case "auto":
            let zone = proxy.timezoneZone.map { " (\($0))" } ?? ""
            return l.t("Агент и сайты в браузере через proxy видят время страны выхода\(zone), а не Mac. Коммиты получают ее смещение.",
                       "The agent and sites in the proxy browser see the exit country's time\(zone), not the Mac's. Commits carry its offset.")
        case let name:
            return l.t("Все сессии через proxy видят время \(name).", "Every proxied session sees \(name) time.")
        }
    }

    private func applyZone() {
        let value = zone.trimmingCharacters(in: .whitespaces)
        guard !value.isEmpty else { return }
        Task {
            let ok = await backend.perform(["proxy", "timezone", value], quiet: true)
            zoneError = !ok
            if ok { custom = false }
            await reload()
        }
    }
}

/// Действия с proxy плитками: значок, название и что произойдет. Общие для настроек и всплывающего окна
/// у значка proxy в шапке.
struct ProxyActions: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @Environment(\.commandHost) private var host
    @ObservedObject private var runs = CommandRuns.shared
    var columns = 2
    let reload: () async -> Void
    @State private var restarting = false
    @State private var changing = false

    var l: L { L(settings.state.lang) }

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: columns), spacing: 8) {
            tile("checkmark.shield", l.t("Проверить выход", "Check exit"),
                 l.t("Страна и IP, с которых сессии выходят в сеть", "Country and IP your sessions go out from"),
                 busy: running(["proxy", "test"]), reopens: true) {
                sheet(["proxy", "test"], l.t("Проверить выход", "Check exit"), "checkmark.shield")
            }
            tile("arrow.triangle.2.circlepath", l.t("Сменить подписку", "Change subscription"),
                 l.t("Новая ссылка или свой прокси вместо подписки", "A new link or your own proxy instead of a subscription")) { changing = true }
            tile("power", l.t("Перезапустить mihomo", "Restart mihomo"),
                 l.t("Подписки скачаются заново, сессии дождутся сети", "Subscriptions download again, sessions wait for the network"),
                 busy: restarting) {
                restarting = true
                Task {
                    _ = await backend.perform(["proxy", "restart"])
                    await reload()
                    restarting = false
                }
            }
            tile("list.bullet.rectangle", l.t("Сервер и протокол", "Server and protocol"),
                 l.t("Подробный отчет: mihomo, сторож сети, сервер при запуске", "A detailed report: mihomo, the network watcher, the server at start"),
                 busy: running(["proxy"]), reopens: true) {
                sheet(["proxy"], l.t("Сервер и протокол", "Server and protocol"), "list.bullet.rectangle")
            }
        }
        .sheet(isPresented: $changing) {
            ProxySourceSheet(title: l.t("Сменить подписку", "Change subscription"), onFinish: reload)
        }
        // демо proxy-change: лист смены подписки поверх раздела Proxy
        .task { if Demo.active && Demo.scene == "proxy-change" { try? await Task.sleep(for: .seconds(1)); changing = true } }
    }

    /// reopens: плитка с листом, пока команда идет, остается нажимаемой и открывает лист снова.
    private func tile(_ icon: String, _ title: String, _ desc: String, busy: Bool = false, reopens: Bool = false,
                      action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                ZStack {
                    Image(systemName: icon).opacity(busy ? 0 : 1)
                    if busy { ProgressView().controlSize(.small) }
                }
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Ink.teal)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Ink.tealDot.opacity(0.16)))
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text)
                    Text(desc).font(.system(size: 11)).foregroundStyle(Ink.muted).lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.hover(12, .overlay))
        .disabled(busy && !reopens)
    }

    private func running(_ args: [String]) -> Bool { runs.latest(args)?.phase == .running }

    /// Отчет команды в листе CommandSheet. Если она еще идет, лист просто открывается снова.
    private func sheet(_ args: [String], _ title: String, _ icon: String) {
        CommandRuns.shared.start(args, title: title, icon: icon, host: host, sheet: true) { await reload() }
    }

}


/// Подписки proxy: основная из proxy setup и добавленные через proxy add. Добавление и удаление идут во
/// вкладке-утилите, как proxy test: mihomo перезапускается и проверяет выход, это видно в выводе.
struct ProxySubscriptions: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @Environment(\.commandHost) private var host
    let subscriptions: [AppState.Proxy.Subscription]
    let mainCountry: String?
    let reload: () async -> Void
    @State private var adding = false
    /// Подписка, которую правят в листе: страна, отбор серверов, новая ссылка.
    @State private var editing: AppState.Proxy.Subscription?
    @State private var removing: String?
    /// Подписка, которую удаляет proxy remove прямо сейчас: mihomo перезапускается, это несколько секунд.
    @State private var deleting: String?
    /// proxy country идет прямо сейчас: mihomo перезапускается и проверяет выход main.
    @State private var settingCountry = false
    @State private var problem: String?

    var l: L { L(settings.state.lang) }
    /// У main нет страны, а подписок больше одной: в очередь идут все, и запасная может вывести сессию в другую страну.
    private var countryMissing: Bool { mainCountry == nil && subscriptions.count > 1 }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                SettingsHeading(l.t("Подписки", "Subscriptions"))
                Spacer()
                Button { adding = true } label: { Label(l.t("Добавить подписку", "Add subscription"), systemImage: "plus") }
                    .buttonStyle(PillStyle(small: true))
            }
            Note(text: subscriptions.count > 1
                 ? l.t("Через proxy по очереди сессия идет по подпискам сверху вниз. Следующая берется, когда у прошлой не отвечает ни один сервер. Подписка с другой страной в очередь не попадает, через нее можно идти только выбрав ее отдельно.",
                       "Via proxy in order, a session goes through the subscriptions from top to bottom. The next one is used when no server of the previous one answers. A subscription with another country isn't in that order and is used only when chosen on its own.")
                 : l.t("Сейчас одна подписка. Вторая пригодится как запасная, когда у основной не отвечает ни один сервер, или для сессий, которые должны идти только через нее.",
                       "There's one subscription now. A second one works as a fallback when no server of the main one answers, or for sessions that must go only through it."))
            if countryMissing {
                Text(l.t("У main не задана страна, поэтому в очереди все подписки, и запасная может вывести сессию в другую страну. Страна задается кнопкой в строке main.",
                         "main has no country, so every subscription is in the order, and a fallback can take a session to another country. Set the country with the button in the main row."))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            ForEach(subscriptions, id: \.name) { s in
                row(s)
            }
            if let problem {
                Text(problem).font(.system(size: 12)).foregroundStyle(Ink.red).fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(isPresented: $adding) {
            AddSubscriptionSheet(mainCountry: mainCountry, taken: subscriptions.map(\.name)) { args, input in
                // лист команды открывается, когда этот уже закрылся
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    CommandRuns.shared.start(args, title: l.t("Новая подписка \(args[2])", "New subscription \(args[2])"),
                                             icon: "plus.circle", host: host, sheet: true, input: input) { await reload() }
                }
            }
        }
        .sheet(item: $editing) { sub in
            EditSubscriptionSheet(sub: sub, mainCountry: mainCountry) { args, input in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                    CommandRuns.shared.start(args, title: l.t("Подписка \(sub.name)", "Subscription \(sub.name)"),
                                             icon: "slider.horizontal.3", host: host, sheet: true, input: input) { await reload() }
                }
            }
        }
        // демо proxy-add: лист новой подписки поверх раздела Proxy
        .task { if Demo.active && Demo.scene == "proxy-add" { try? await Task.sleep(for: .seconds(1)); adding = true } }
        // демо proxy-edit: лист правки запасной подписки
        .task {
            if Demo.active && Demo.scene == "proxy-edit" {
                try? await Task.sleep(for: .seconds(1))
                editing = subscriptions.first { $0.name != "main" }
            }
        }
        .confirmationDialog(l.t("Удалить подписку \(removing ?? "")?", "Remove the \(removing ?? "") subscription?"),
                            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }),
                            presenting: removing) { name in
            Button(l.t("Удалить", "Remove"), role: .destructive) {
                removing = nil
                remove(name)
            }
        } message: { _ in
            Text(l.t("Ссылка и скачанная подписка удалятся, mihomo перезапустится. Пока через нее идут сессии, удалить ее нельзя.",
                     "The link and the downloaded subscription go away and mihomo restarts. It can't be removed while sessions go through it."))
        }
    }

    private func row(_ s: AppState.Proxy.Subscription) -> some View {
        let ordered = s.inCascade != false
        // сервер выхода, как в плитке "Выход"; локальный порт mihomo только в подсказке
        let place = [s.exit ?? s.country, s.protocol, s.ip].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(spacing: 10) {
            Text(s.name).font(.system(size: 13, weight: .medium, design: .monospaced))
            Text(place).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted)
                .help(s.port.map { l.t("Локальный порт mihomo 127.0.0.1:\($0)", "Local mihomo port 127.0.0.1:\($0)") } ?? "")
            if let servers = s.servers, !servers.isEmpty, s.own != true {
                pinMenu(s, servers)
            }
            if s.name != "main" {
                chainMenu(s)
            }
            Text(ordered ? l.t("в очереди", "in order") : l.t("только отдельно", "on its own only"))
                .font(.system(size: 11))
                .foregroundStyle(ordered ? Ink.teal : Ink.direct)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(Capsule().fill(ordered ? Ink.tealChip : Ink.amberDot.opacity(0.14)))
            Spacer()
            action(s.name)
        }
        .padding(.horizontal, 10)
        .frame(height: 34)
        .background(RoundedRectangle(cornerRadius: 10).fill(Ink.card))
    }

    /// Сервер выхода подписки: автоматически (fallback, IP может меняться) или закрепленный (proxy pin).
    private func pinMenu(_ s: AppState.Proxy.Subscription, _ servers: [AppState.Proxy.Subscription.Server]) -> some View {
        let off = s.pinned != nil && s.pinProblem != nil
        return Menu {
            Button {
                pin(s.name, "-")
            } label: {
                Label(l.t("Автоматически", "Automatic"), systemImage: s.pinned == nil ? "checkmark" : "arrow.triangle.branch")
            }
            Divider()
            ForEach(servers, id: \.name) { server in
                Button {
                    pin(s.name, server.name)
                } label: {
                    let state = server.alive == false ? l.t(" · не отвечает", " · not answering")
                        : server.delay.map { " · \($0) ms" } ?? ""
                    Label(server.name + state, systemImage: s.pinned == server.name ? "checkmark" : "server.rack")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: s.pinned == nil ? "arrow.triangle.branch" : off ? "pin.slash.fill" : "pin.fill").font(.system(size: 10))
                Text(s.pinned ?? l.t("авто", "auto")).lineLimit(1).truncationMode(.middle)
            }
            .font(.system(size: 11))
            .foregroundStyle(s.pinned == nil ? Ink.muted : off ? Ink.warn : Ink.teal)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .frame(maxWidth: 180)
            .background(Capsule().fill(s.pinned == nil ? Ink.card : off ? Ink.warnChip : Ink.tealChip))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help(pinHelp(s))
    }

    private func pinHelp(_ s: AppState.Proxy.Subscription) -> String {
        guard let pinned = s.pinned else {
            return l.t("Выход выбирает fallback: первый живой сервер, IP может меняться. Можно закрепить один сервер.",
                       "Fallback picks the exit: the first live server, the IP may change. You can pin one server.")
        }
        switch s.pinProblem {
        case "dead":
            return l.t("\(pinned) не отвечает, выход идет через запасные серверы. Когда он оживет, выход вернется на него.",
                       "\(pinned) isn't answering, the exit goes through the backup servers. It comes back once the server is alive.")
        case "country":
            return l.t("\(pinned) выходит не в той стране, что задана подписке, поэтому выход идет через запасные серверы.",
                       "\(pinned) doesn't exit in the subscription's country, so the exit goes through the backup servers.")
        default:
            return l.t("Выход держится на \(pinned), пока он отвечает и выходит в нужной стране. Если он упадет, сессии уйдут на запасные и вернутся, когда он оживет.",
                       "The exit stays on \(pinned) while it answers and exits in the right country. If it goes down, sessions move to the backups and come back once it's alive.")
        }
    }

    /// Цепочка: подписка выходит в сеть напрямую или через серверы другой (proxy chain). mihomo перезапускается
    /// и проверяет выход, поэтому команда идет в листе с отчетом.
    private func chainMenu(_ s: AppState.Proxy.Subscription) -> some View {
        // промежуточной может быть подписка, которая сама не в цепочке и через которую не идут другие
        let relays = subscriptions.filter { $0.name != s.name && $0.via == nil }.map(\.name)
        let busy = subscriptions.contains { $0.via == s.name }
        return Menu {
            Button {
                chain(s.name, "-")
            } label: {
                Label(l.t("Напрямую", "Directly"), systemImage: s.via == nil ? "checkmark" : "arrow.up.right")
            }
            Divider()
            ForEach(relays, id: \.self) { relay in
                Button {
                    chain(s.name, relay)
                } label: {
                    Label(l.t("Через \(relay)", "Through \(relay)"), systemImage: s.via == relay ? "checkmark" : "link")
                }
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: s.via == nil ? "arrow.up.right" : "link").font(.system(size: 10))
                Text(s.via.map { l.t("через \($0)", "via \($0)") } ?? l.t("напрямую", "direct")).lineLimit(1)
            }
            .font(.system(size: 11))
            .foregroundStyle(s.via == nil ? Ink.muted : Ink.teal)
            .padding(.horizontal, 8)
            .frame(height: 20)
            .background(Capsule().fill(s.via == nil ? Ink.card : Ink.tealChip))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(busy || deleting != nil)
        .help(busy ? l.t("Через эту подписку уже идет цепочка: в цепочке одно звено.", "Another subscription already chains through this one: a chain has one link.")
              : l.t("Цепочка: серверы подписки mihomo набирает через серверы другой. Например, резидентный прокси через VPS, тогда наружу виден IP резидентного прокси.",
                    "A chain: mihomo dials this subscription's servers through another one's. E.g. a residential proxy through a VPS, so the outside sees the residential IP."))
    }

    private func chain(_ sub: String, _ via: String) {
        CommandRuns.shared.start(["proxy", "chain", sub, via],
                                 title: via == "-" ? l.t("\(sub) напрямую", "\(sub) directly") : l.t("\(sub) через \(via)", "\(sub) via \(via)"),
                                 icon: "link", host: host, sheet: true) { await reload() }
    }

    private func pin(_ sub: String, _ server: String) {
        problem = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { Backend.runForText(["proxy", "pin", sub, server]) }.value
            await reload()
            if !result.ok {
                problem = result.text.split(separator: "\n").first.map(String.init)?
                    .replacingOccurrences(of: "^[✗!✓] ", with: "", options: .regularExpression)
            }
        }
    }

    @ViewBuilder private func action(_ name: String) -> some View {
        HStack(spacing: 14) {
            if deleting != name && !(name == "main" && settingCountry) {
                Button(l.t("Изменить", "Edit")) { editing = subscriptions.first { $0.name == name } }
                    .buttonStyle(.textLink(Ink.link))
                    .font(.system(size: 12))
                    .disabled(deleting != nil || settingCountry)
            }
            mainAction(name)
        }
    }

    @ViewBuilder private func mainAction(_ name: String) -> some View {
        if name == "main", countryMissing, let exit = subscriptions.first(where: { $0.name == name })?.exit {
            if settingCountry {
                ProgressView().controlSize(.small)
            } else {
                Button(l.t("Задать страну \(exit)", "Set country \(exit)")) { setCountry(exit) }
                    .buttonStyle(.textLink(Ink.link))
                    .font(.system(size: 12))
                    .disabled(deleting != nil)
                    .help(l.t("Запуск через main будет проверять выход в \(exit), а подписки с другой страной уйдут из очереди. mihomo перезапустится",
                              "Starting through main will check the exit is in \(exit), and subscriptions with another country leave the order. mihomo restarts"))
            }
        } else if name == "main" {
            Text(l.t("основная", "main")).font(.system(size: 11)).foregroundStyle(Ink.faint)
        } else if deleting == name {
            ProgressView().controlSize(.small)
        } else {
            Button(l.t("Удалить", "Remove"), role: .destructive) { removing = name }
                .buttonStyle(.textLink(Ink.red))
                .foregroundStyle(Ink.red)
                .font(.system(size: 12))
                .disabled(deleting != nil)
        }
    }

    /// proxy country без терминала: страна main по ее текущему выходу, без новой ссылки. Ошибку показываем здесь.
    private func setCountry(_ code: String) {
        settingCountry = true
        problem = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { Backend.runForText(["proxy", "country", code]) }.value
            await reload()
            settingCountry = false
            if !result.ok {
                let line = result.text.split(separator: "\n").first { $0.hasPrefix("✗") || $0.hasPrefix("!") }.map(String.init)
                    ?? result.text.split(separator: "\n").last.map(String.init) ?? ""
                problem = line.replacingOccurrences(of: "^[✗!✓] ", with: "", options: .regularExpression)
            }
        }
    }

    /// proxy remove без терминала: ссылку вводить не нужно, а ошибку (через подписку идут сессии) показываем здесь.
    private func remove(_ name: String) {
        deleting = name
        problem = nil
        Task {
            let result = await Task.detached(priority: .userInitiated) { Backend.runForText(["proxy", "remove", name]) }.value
            await reload()
            deleting = nil
            if !result.ok {
                // последняя строка вывода и есть причина, значок в начале не нужен
                let line = result.text.split(separator: "\n").last.map(String.init) ?? ""
                problem = line.replacingOccurrences(of: "^[✗!✓] ", with: "", options: .regularExpression)
            }
        }
    }

}

/// Правка подписки без удаления: страна, отбор серверов и новая ссылка (у основной ссылку меняет "Сменить
/// подписку"). Запускает agentmeister proxy edit, ссылка уходит через stdin. Неизмененное поле не передается.
struct EditSubscriptionSheet: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @Environment(\.dismiss) private var dismiss
    let sub: AppState.Proxy.Subscription
    let mainCountry: String?
    let run: ([String], String) -> Void
    @State private var country = ""
    @State private var only = ""
    @State private var secret = ""
    @State private var ready = false

    var l: L { L(settings.state.lang) }
    private var isMain: Bool { sub.name == "main" }
    private var own: Bool { sub.own == true }
    /// Страна из настройки: у основной из конфига, у остальных из subs.json.
    private var savedCountry: String { (isMain ? mainCountry : sub.country)?.uppercased() ?? "" }
    private var savedOnly: String { sub.only ?? "" }
    private var code: String { country.trimmingCharacters(in: .whitespaces).uppercased() }
    private var clean: String { secret.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var linkProblem: String? { clean.isEmpty ? nil : ProxySourceSheet.problem(clean, own: own, l) }
    private var changed: Bool { code != savedCountry || only != savedOnly || !clean.isEmpty }
    private var valid: Bool {
        (code.isEmpty || code.range(of: "^[A-Z]{2}$", options: .regularExpression) != nil)
            && (only.isEmpty || (try? NSRegularExpression(pattern: only)) != nil) && linkProblem == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Подписка \(sub.name)", "Subscription \(sub.name)")).font(.system(size: 20, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text(l.t("Страна", "Country")).foregroundStyle(Ink.muted)
                    HStack(spacing: 8) {
                        TextField(sub.exit ?? "GE", text: $country).textFieldStyle(.roundedBorder).frame(width: 80)
                        if let exit = sub.exit, code != exit {
                            Button(l.t("как выход, \(exit)", "same as the exit, \(exit)")) { country = exit }
                                .buttonStyle(.textLink(Ink.link))
                                .font(.system(size: 12))
                        }
                    }
                }
                if !own {
                    GridRow {
                        Text(l.t("Серверы", "Servers")).foregroundStyle(Ink.muted)
                        TextField(l.t("все, или выражение для имени, например DE", "all, or a name pattern such as DE"), text: $only)
                            .textFieldStyle(.roundedBorder)
                    }
                }
                GridRow {
                    Text(own ? l.t("Адрес", "Address") : l.t("Ссылка", "Link")).foregroundStyle(Ink.muted)
                    VStack(alignment: .leading, spacing: 4) {
                        SecureField(l.t("пусто, оставить прежнюю", "empty keeps the current one"), text: $secret)
                            .textFieldStyle(.roundedBorder)
                        if !own { SubscriptionSourcePicker(secret: $secret) }
                        if let linkProblem { Text(linkProblem).font(.system(size: 11)).foregroundStyle(Ink.red) }
                    }
                }
            }
            Note(text: isMain
                 ? l.t("От страны основной зависит очередь: подписки с другой страной в нее не входят. Запуск через main проверяет, что выход в этой стране. Новую ссылку можно сохранить, только когда через proxy не идет ни одна сессия.",
                       "The order depends on the main country: subscriptions with another country don't join it. Starting through main checks that the exit is in that country. A new link can be saved only while no session goes through the proxy.")
                 : l.t("Если страна задана, а выход через подписку окажется в другой стране, изменения не сохранятся. Новая ссылка уходит через stdin.",
                       "If a country is set and the subscription exits elsewhere, nothing is saved. A new link goes through stdin."))
            Note(text: l.t("mihomo перезапустится, сессии через proxy переждут несколько секунд.",
                           "mihomo restarts, proxied sessions wait a few seconds."))
            HStack {
                Spacer()
                Button(l.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l.t("Сохранить", "Save")) {
                    // ссылку основной proxy edit не меняет, это proxy setup; страну и отбор он пишет заново, передаем текущие
                    if isMain && !clean.isEmpty {
                        var args = ["proxy", "setup"] + (own ? ["--upstream", "-"] : ["-"])
                        if !code.isEmpty { args += ["--country", code] }
                        if !own && !only.isEmpty { args += ["--only", only] }
                        run(args, clean)
                        dismiss()
                        return
                    }
                    var args = ["proxy", "edit", sub.name]
                    if code != savedCountry { args += ["--country", code.isEmpty ? "-" : code] }
                    if only != savedOnly { args += ["--only", only.isEmpty ? "-" : only] }
                    if !clean.isEmpty { args += [own ? "--upstream" : "--link", "-"] }
                    run(args, clean)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!changed || !valid)
            }
        }
        .padding(24)
        .frame(width: 480)
        .onAppear {
            guard !ready else { return }
            ready = true
            country = savedCountry
            only = savedOnly
        }
    }
}

/// Новая подписка: имя, страна выхода и отбор серверов. Запускает agentmeister proxy add во вкладке-утилите, а
/// ссылку спрашивает уже она, скрытым вводом: в аргументах ее видно в ps и в заголовке вкладки.
struct AddSubscriptionSheet: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @Environment(\.dismiss) private var dismiss
    let mainCountry: String?
    let taken: [String]
    /// Аргументы proxy add и ссылка или адрес для его stdin.
    let run: ([String], String) -> Void
    @State private var name = ""
    @State private var secret = ""
    @State private var country = ""
    @State private var only = ""
    @State private var ownProxy = false

    var l: L { L(settings.state.lang) }

    private var nameError: String? {
        if name.isEmpty { return nil }
        if name.range(of: "^[a-z][a-z0-9-]{0,19}$", options: .regularExpression) == nil {
            return l.t("Латинские строчные буквы, цифры и дефис, до 20 знаков, с буквы", "Lowercase Latin letters, digits and dashes, up to 20, starting with a letter")
        }
        if ["main", "vps", "direct", "reject", "all"].contains(name) { return l.t("Это имя занято", "This name is reserved") }
        if taken.contains(name) { return l.t("Такая подписка уже есть, ее ссылка заменится", "This subscription exists, its link will be replaced") }
        return nil
    }

    private var ready: Bool {
        let nameOK = name.range(of: "^[a-z][a-z0-9-]{0,19}$", options: .regularExpression) != nil
            && !["main", "vps", "direct", "reject", "all"].contains(name)
        let countryOK = country.isEmpty || country.range(of: "^[A-Za-z]{2}$", options: .regularExpression) != nil
        let onlyOK = only.isEmpty || (try? NSRegularExpression(pattern: only)) != nil
        return nameOK && countryOK && onlyOK && !clean.isEmpty && problem == nil
    }

    private var clean: String { secret.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var problem: String? { ProxySourceSheet.problem(clean, own: ownProxy, l) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Новая подписка", "New subscription")).font(.system(size: 20, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                GridRow {
                    Text(l.t("Имя", "Name")).foregroundStyle(Ink.muted)
                    VStack(alignment: .leading, spacing: 4) {
                        TextField("home", text: $name).textFieldStyle(.roundedBorder)
                        if let nameError { Text(nameError).font(.system(size: 11)).foregroundStyle(Ink.direct) }
                    }
                }
                GridRow {
                    Text(l.t("Источник", "Source")).foregroundStyle(Ink.muted)
                    SegmentedCapsule(selection: Binding(get: { ownProxy ? "own" : "sub" }, set: { ownProxy = $0 == "own"; secret = "" }),
                                     options: [("sub", l.t("Подписка", "Subscription"), nil), ("own", l.t("Свой прокси", "Your own proxy"), nil)],
                                     compact: true)
                }
                GridRow {
                    Text(ownProxy ? l.t("Адрес", "Address") : l.t("Ссылка", "Link")).foregroundStyle(Ink.muted)
                    VStack(alignment: .leading, spacing: 4) {
                        SecureField(ownProxy ? "socks5://127.0.0.1:1080" : "https://…", text: $secret).textFieldStyle(.roundedBorder)
                        if !ownProxy { SubscriptionSourcePicker(secret: $secret) }
                        if let problem { Text(problem).font(.system(size: 11)).foregroundStyle(Ink.red) }
                    }
                }
                GridRow {
                    Text(l.t("Страна", "Country")).foregroundStyle(Ink.muted)
                    TextField(mainCountry ?? "DE", text: $country).textFieldStyle(.roundedBorder).frame(width: 80)
                }
                if !ownProxy {
                    GridRow {
                        Text(l.t("Серверы", "Servers")).foregroundStyle(Ink.muted)
                        TextField(l.t("все, или выражение для имени, например DE", "all, or a name pattern such as DE"), text: $only)
                            .textFieldStyle(.roundedBorder)
                    }
                }
            }
            Note(text: mainCountry.map { c in
                l.t("В очередь просто -x подписка попадет, только если ее страна \(c), как у основной. С другой страной через нее можно идти только выбрав ее отдельно.",
                    "Plain -x uses this subscription in order only if its country is \(c), like the main one. With another country it's used only when chosen on its own.")
            } ?? l.t("Если страна задана, а выход через подписку окажется в другой стране, подписка не добавится.",
                     "If a country is set and the subscription exits elsewhere, it won't be added."))
            Note(text: l.t("Ссылка или адрес уходят в agentmeister через stdin, в аргументах и в ps их не видно. Хранятся в ~/.config/agentmeister/proxy/subs/, читать их можешь только ты.",
                           "The link or address goes to agentmeister through stdin, it isn't in the arguments or in ps. It's kept in ~/.config/agentmeister/proxy/subs/, readable only by you."))
            HStack {
                Spacer()
                Button(l.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l.t("Добавить", "Add")) {
                    let code = country.trimmingCharacters(in: .whitespaces).uppercased()
                    run(["proxy", "add", name] + (ownProxy ? ["--upstream", "-"] : ["-"]) + (code.isEmpty ? [] : ["--country", code])
                        + (only.isEmpty || ownProxy ? [] : ["--only", only]), clean)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(!ready)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

extension AppState.Proxy.Subscription: Identifiable {
    var id: String { name }
}


/// Свой маршрут по умолчанию у каждого агента, терминала и браузера: например, Codex всегда через одну
/// подписку, а браузер спрашивает. Плитки как у действий proxy ниже, маршрут чипом с меню. "Как у всех" значит
/// общий маршрут из плитки "Новые сессии".
private struct TargetRoutes: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    let proxy: SettingsData.Proxy
    let reload: () async -> Void
    @State private var saving: RouteTarget?

    var body: some View {
        let l = L(settings.state.lang)
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                SettingsHeading(l.t("Маршрут по агентам", "Route per agent"))
                Text(l.t("Свой маршрут новых вкладок для агента, терминала или браузера. Остальные идут как новые сессии.",
                         "Its own route for new tabs of an agent, the terminal or the browser. The rest follow New sessions."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(RouteTarget.allCases) { target in tile(target, l) }
            }
        }
    }

    private func tile(_ target: RouteTarget, _ l: L) -> some View {
        let own = proxy.routes?[target.rawValue]
        let subs = proxy.subscriptions ?? []
        let cascade = subs.filter { $0.inCascade != false }.map(\.name)
        let common = RouteLook.of(commonChoice, l, subscriptions: subs, cascade: cascade)
        let look = own.map { RouteLook.of($0, l, subscriptions: subs, cascade: cascade) }
            ?? RouteLook(text: l.t("Как у всех", "Default"), kind: .inherit)
        var options: [(String, String)?] = [("default", l.t("Как у всех: ", "Default: ") + common.text.lowercased()), nil,
                                            ("vps", cascade.count > 1 ? l.t("По очереди: ", "In order: ") + cascade.joined(separator: ", ")
                                                                      : l.t("Через proxy", "Via proxy"))]
        if subs.count > 1 {
            for s in subs { options.append(RouteLook.only(s, l)) }
        }
        options += [("direct", l.directly), nil, ("ask", l.t("Спрашивать каждый раз", "Ask every time"))]
        return HStack(spacing: 10) {
            icon(target)
            VStack(alignment: .leading, spacing: 2) {
                Text(target.title(l)).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text)
                Text(own == nil ? common.text : l.t("свой маршрут", "its own route"))
                    .font(.system(size: 11)).foregroundStyle(Ink.muted).lineLimit(1)
            }
            Spacer(minLength: 8)
            RouteMenu(look: look, options: options, selection: own ?? "default", busy: saving == target) { value in
                saving = target
                Task {
                    _ = await backend.perform(["proxy", "remember", value, "--agent", target.rawValue])
                    await reload()
                    saving = nil
                }
            }
            .accessibilityLabel(l.t("Маршрут: ", "Route: ") + target.title(l))
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
    }

    @ViewBuilder private func icon(_ target: RouteTarget) -> some View {
        switch target {
        case .claude: AgentBadge(agent: .claude, size: 30)
        case .codex: AgentBadge(agent: .codex, size: 30)
        case .agy: AgentBadge(agent: .agy, size: 30)
        case .ori: AgentBadge(agent: .ori, size: 30)
        case .terminal, .browser:
            Image(systemName: target == .terminal ? "terminal" : "globe")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(Ink.teal)
                .frame(width: 30, height: 30)
                .background(Circle().fill(Ink.tealDot.opacity(0.16)))
        }
    }

    private var commonChoice: String {
        switch proxy.defaultRoute {
        case "direct": return "direct"
        case "ask": return "ask"
        default: return proxy.defaultSubscription.map { "vps:" + $0 } ?? "vps"
        }
    }
}

/// Подписка новых сессий в настройках proxy: по очереди, одна подписка или "спрашивать каждый раз".
/// Значения как у agentmeister proxy remember: vps, vps:<имя>, ask. Чип с меню, как у маршрутов агентов.
private struct DefaultSubscriptionPicker: View {
    @EnvironmentObject var settings: SettingsState
    let proxy: SettingsData.Proxy
    let subscriptions: [AppState.Proxy.Subscription]
    let onChange: (String) -> Void

    var body: some View {
        let l = L(settings.state.lang)
        let cascade = subscriptions.filter { $0.inCascade != false }.map(\.name)
        let current = proxy.defaultRoute == "ask" ? "ask" : proxy.defaultSubscription.map { "vps:" + $0 } ?? "vps"
        // в узкой плитке список каскада не влезает: он в подсказке и в меню
        let look = current == "vps" ? RouteLook(text: l.t("По очереди", "In order"), kind: .proxy)
            : RouteLook.of(current, l, subscriptions: subscriptions, cascade: cascade)
        RouteMenu(look: look, options: options(l, cascade), selection: current, fill: true, pick: onChange)
            .help(l.t("По очереди: ", "In order: ") + cascade.joined(separator: ", ") + ". "
                  + l.t("Спрашивать каждый раз: перед каждым запуском агента или терминала приложение спрашивает подписку или прямой маршрут.",
                        "Ask every time: before each agent or terminal launch the app asks for a subscription or the direct route."))
    }

    private func options(_ l: L, _ cascade: [String]) -> [(String, String)?] {
        var options: [(String, String)?] = [("vps", l.t("По очереди: ", "In order: ") + cascade.joined(separator: ", ")), nil]
        for s in subscriptions { options.append(RouteLook.only(s, l)) }
        options.append(nil)
        options.append(("ask", l.t("Спрашивать каждый раз", "Ask every time")))
        return options
    }
}
