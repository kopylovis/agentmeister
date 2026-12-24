import SwiftUI

/// Что нового в версии: share/agentmeister/whats-new.json, строки «Теперь …» на двух языках. Из того же файла
/// собираются заметки к релизу на GitHub (.claude/skills/release/notes.py).
struct WhatsNew: Decodable, Equatable, Identifiable {
    struct Line: Decodable, Equatable {
        let ru: String
        let en: String
        func text(_ l: L) -> String { l.t(ru, en) }
    }

    struct Group: Decodable, Equatable {
        let icon: String
        let title: Line
        let items: [Line]
    }

    let version: String
    /// День выпуска, 2026-12-24.
    var date: String? = nil
    let groups: [Group]
    var id: String { version }

    /// Какую версию человек уже видел: окно с изменениями закрыли, или Agentmeister тогда поставили впервые.
    static let seenKey = "whatsNewSeen"

    static let all = file.map(read) ?? []

    static func read(_ path: String) -> [WhatsNew] { FileManager.default.contents(atPath: path).flatMap(parse) ?? [] }

    static func parse(_ data: Data) -> [WhatsNew]? { try? JSONDecoder().decode([WhatsNew].self, from: data) }

    /// В приложении файл лежит рядом со встроенным CLI, у сборки из исходников в самом репозитории.
    private static var file: String? {
        let name = "share/agentmeister/whats-new.json"
        if Bundle.main.bundleURL.pathExtension == "app" { return Bundle.main.resourcePath.map { $0 + "/agentmeister/" + name } }
        var dir = Bundle.main.executableURL?.deletingLastPathComponent()
        for _ in 0..<7 {
            guard let d = dir else { return nil }
            let path = d.appendingPathComponent(name).path
            if FileManager.default.fileExists(atPath: path) { return path }
            dir = d.deletingLastPathComponent()
        }
        return nil
    }

    /// Версии, о которых еще не рассказывали: новее seen и не новее установленной. Если человек пропустил несколько,
    /// в окне все. seen нет у тех, кто обновился с версии без этого окна (оно появилось в 1.86.0): им показываем все с
    /// 1.85.0, а более старое лежит в истории.
    static func unseen(_ all: [WhatsNew], seen: String?, current: String) -> [WhatsNew] {
        all.filter { news in
            compare(news.version, current) != .orderedDescending && compare(news.version, seen ?? "1.84.99") == .orderedDescending
        }
    }

    static func compare(_ a: String, _ b: String) -> ComparisonResult { a.compare(b, options: .numeric) }

    /// Что показать при запуске. Первая установка: рассказывать не о чем, версия сразу считается виденной.
    @MainActor
    static func atLaunch(defaults: UserDefaults = .standard, all: [WhatsNew] = all,
                         current: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) -> [WhatsNew] {
        if Demo.active { return ["whats-new", "whats-new-all"].contains(Demo.scene) ? Array(all.prefix(1)) : [] }
        guard let current else { return [] }
        let news = defaults.bool(forKey: "onboardingDone") ? unseen(all, seen: defaults.string(forKey: seenKey), current: current) : []
        if news.isEmpty { defaults.set(current, forKey: seenKey) }
        return news
    }

    /// Окно закрыли: об этой версии больше не рассказываем.
    static func markSeen(defaults: UserDefaults = .standard,
                         current: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) {
        guard !Demo.active, let current else { return }
        defaults.set(current, forKey: seenKey)
    }
}

/// История изменений: встроенный список и свежий с GitHub, где уже есть версии новее установленной.
@MainActor
final class Changelog: ObservableObject {
    enum Status { case idle, loading, failed }
    static let source = URL(string: "https://raw.githubusercontent.com/kopylovis/agentmeister/main/share/agentmeister/whats-new.json")!

    @Published private(set) var all = WhatsNew.all
    @Published private(set) var status = Status.idle

    func refresh() async {
        guard !Demo.active, status != .loading else { return }
        status = .loading
        let request = URLRequest(url: Self.source, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        let answer = try? await URLSession(configuration: .ephemeral).data(for: request)
        guard let (data, response) = answer, (response as? HTTPURLResponse)?.statusCode == 200, let fetched = Self.accept(data) else {
            status = .failed
            return
        }
        all = Self.merge(WhatsNew.all, fetched)
        status = .idle
    }

    /// Ответ сети: не больше мегабайта, список не пуст, а номера похожи на версии.
    nonisolated static func accept(_ data: Data) -> [WhatsNew]? {
        guard data.count <= 1_000_000, let news = WhatsNew.parse(data), !news.isEmpty,
              news.allSatisfy({ $0.version.range(of: #"^\d{1,4}(\.\d{1,4}){1,3}\z"#, options: .regularExpression) != nil }) else { return nil }
        return news
    }

    /// Версия из сети важнее встроенной: в ней могли исправить текст. То, чего в сети нет, остается.
    nonisolated static func merge(_ bundled: [WhatsNew], _ fetched: [WhatsNew]) -> [WhatsNew] {
        var byVersion: [String: WhatsNew] = [:]
        for news in bundled + fetched { byVersion[news.version] = news }
        return byVersion.values.sorted { WhatsNew.compare($0.version, $1.version) == .orderedDescending }
    }

    /// Поиск: номер версии с начала или слова в строках. От версии остаются только подходящие строки.
    nonisolated static func filter(_ all: [WhatsNew], _ query: String, _ l: L) -> [WhatsNew] {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else { return all }
        return all.compactMap { news in
            if news.version.hasPrefix(q) { return news }
            let groups = news.groups.compactMap { g in
                let items = g.items.filter { $0.text(l).localizedCaseInsensitiveContains(q) }
                return items.isEmpty ? nil : WhatsNew.Group(icon: g.icon, title: g.title, items: items)
            }
            return groups.isEmpty ? nil : WhatsNew(version: news.version, date: news.date, groups: groups)
        }
    }
}

/// Лист «Что нового»: все строки по разделам, прошлые версии ниже под чертой. Он же показывает историю всех версий.
struct WhatsNewSheet: View {
    @Environment(\.appLang) private var lang
    @Environment(\.dismiss) private var dismiss
    let news: [WhatsNew]
    @State var history = false
    @StateObject private var changelog = Changelog()
    @State private var query = ""
    @FocusState private var searching: Bool
    private var l: L { L(lang) }

    private var installed: String? { Demo.active ? WhatsNew.all.first?.version : Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }
    private var title: String {
        history ? l.t("История изменений", "Version history") : l.t("Что нового в ", "What's new in ") + (news.first?.version ?? "")
    }

    private var subtitle: String {
        guard history else { return l.t("Вернуться сюда можно из меню «Справка»", "You can come back here from the Help menu") }
        switch changelog.status {
        case .loading: return l.t("Смотрю, что нового на GitHub…", "Checking GitHub for news…")
        case .failed: return l.t("GitHub не ответил, здесь список из приложения", "GitHub didn't answer, this is the list from the app")
        case .idle: return l.t("Все версии начиная с \(changelog.all.last?.version ?? "")", "Every version since \(changelog.all.last?.version ?? "")")
        }
    }

    private func mark(_ size: CGFloat) -> some View {
        Image(nsImage: AboutView.icon).resizable().frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: size * 0.23, style: .continuous)).accessibilityHidden(true)
    }

    /// Разметка в строках только для вида: ссылок в них не бывает, а файл с GitHub их не добавит.
    static func plain(_ text: String) -> AttributedString {
        var out = (try? AttributedString(markdown: text)) ?? AttributedString(text)
        out.link = nil
        return out
    }

    private func line(_ item: WhatsNew.Line) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 9) {
            Circle().fill(Ink.link).frame(width: 5, height: 5).offset(y: -2)
            Text(Self.plain(item.text(l)))
                .font(.system(size: 13)).foregroundStyle(Ink.text).lineSpacing(2)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func group(_ g: WhatsNew.Group) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Label(g.title.text(l), systemImage: g.icon)
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text2)
            VStack(alignment: .leading, spacing: 8) { ForEach(g.items, id: \.en) { line($0) } }
        }
    }

    private var versions: some View {
        VStack(alignment: .leading, spacing: 20) {
            ForEach(news) { n in
                if n.id != news.first?.id {
                    HStack(spacing: 10) {
                        Text(l.t("Раньше, в \(n.version)", "Earlier, in \(n.version)")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.muted)
                        Rectangle().fill(Ink.hairline).frame(height: 1)
                    }
                    .padding(.top, 4)
                }
                ForEach(n.groups, id: \.title.en) { group($0) }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func day(_ date: String?) -> String? {
        guard let date, let day = try? Date(date, strategy: .iso8601.year().month().day()) else { return nil }
        var style = Date.FormatStyle(date: .long, time: .omitted, locale: l.locale)
        style.timeZone = .gmt
        return day.formatted(style)
    }

    private func versionHeader(_ n: WhatsNew) -> some View {
        HStack(spacing: 10) {
            Text(n.version).font(.system(size: 16, weight: .bold)).foregroundStyle(Ink.text)
            if let day = day(n.date) { Text(day).font(.system(size: 12)).foregroundStyle(Ink.muted) }
            if let installed {
                switch WhatsNew.compare(n.version, installed) {
                case .orderedSame: Chip(height: 22) { Text(l.t("установлена", "installed")) }
                case .orderedDescending: Chip(background: Ink.modeOnBg, foreground: Ink.modeOn, height: 22) { Text(l.t("новее твоей", "newer than yours")) }
                case .orderedAscending: EmptyView()
                }
            }
            Rectangle().fill(Ink.hairline).frame(height: 1)
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }

    private var search: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").foregroundStyle(Ink.muted)
            TextField(l.t("Слово или номер версии", "A word or a version number"), text: $query)
                .textFieldStyle(.plain).focused($searching)
                .accessibilityLabel(l.t("Поиск по истории", "Search the history"))
            if changelog.status == .loading { ProgressView().controlSize(.small) }
        }
        .padding(.horizontal, 14).frame(height: 36)
        .background(Capsule().fill(Ink.chip))
        .padding(.horizontal, 24).padding(.vertical, 12)
    }

    @ViewBuilder private var all: some View {
        let shown = Changelog.filter(changelog.all, query, l)
        LazyVStack(alignment: .leading, spacing: 28) {
            ForEach(shown) { n in
                VStack(alignment: .leading, spacing: 14) {
                    versionHeader(n)
                    ForEach(n.groups, id: \.title.en) { group($0) }
                }
            }
            if shown.isEmpty {
                Text(l.t("Ничего не нашлось", "Nothing found")).font(.system(size: 13)).foregroundStyle(Ink.muted)
                    .frame(maxWidth: .infinity).padding(.top, 40)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                mark(48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 20, weight: .bold))
                    Text(subtitle).font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
            }
            .padding(24)
            Divider()
            if history {
                search
                ScrollView { all.padding(.horizontal, 24).padding(.top, 8).padding(.bottom, 24) }
            } else {
                ScrollView { versions.padding(24) }
            }
            Divider()
            HStack {
                if !history { PillButton(title: l.t("Все версии", "All versions")) { history = true } }
                Spacer()
                PillButton(title: history ? l.t("Закрыть", "Close") : l.t("Понятно", "Got it"), prominent: true) { dismiss() }
            }
            .padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: 580, height: 620)
        .task(id: history) {
            guard history else { return }
            searching = true
            await changelog.refresh()
        }
    }
}
