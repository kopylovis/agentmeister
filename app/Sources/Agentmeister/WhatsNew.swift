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
    let groups: [Group]
    var id: String { version }

    /// Какую версию человек уже видел: окно с изменениями закрыли, или Agentmeister тогда поставили впервые.
    static let seenKey = "whatsNewSeen"

    static let all = file.map(read) ?? []

    static func read(_ path: String) -> [WhatsNew] {
        FileManager.default.contents(atPath: path).flatMap { try? JSONDecoder().decode([WhatsNew].self, from: $0) } ?? []
    }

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
    /// в окне все. seen нет у тех, кто обновился с версии без этого окна: им показываем все, что есть в файле.
    static func unseen(_ all: [WhatsNew], seen: String?, current: String) -> [WhatsNew] {
        all.filter { news in
            compare(news.version, current) != .orderedDescending && (seen.map { compare(news.version, $0) == .orderedDescending } ?? true)
        }
    }

    private static func compare(_ a: String, _ b: String) -> ComparisonResult { a.compare(b, options: .numeric) }

    /// Что показать при запуске. Первая установка: рассказывать не о чем, версия сразу считается виденной.
    @MainActor
    static func atLaunch(defaults: UserDefaults = .standard, all: [WhatsNew] = all,
                         current: String? = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) -> [WhatsNew] {
        if Demo.active { return Demo.scene == "whats-new" ? all : [] }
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

/// Лист «Что нового»: все строки по разделам, прошлые версии ниже под чертой.
struct WhatsNewSheet: View {
    @Environment(\.appLang) private var lang
    @Environment(\.dismiss) private var dismiss
    let news: [WhatsNew]
    private var l: L { L(lang) }

    private var title: String { l.t("Что нового в ", "What's new in ") + (news.first?.version ?? "") }

    private func mark(_ size: CGFloat) -> some View {
        Image(nsImage: AboutView.icon).resizable().frame(width: size, height: size)
            .clipShape(.rect(cornerRadius: size * 0.23, style: .continuous)).accessibilityHidden(true)
    }

    private func line(_ item: WhatsNew.Line) -> some View {
        let text = item.text(l)
        return HStack(alignment: .firstTextBaseline, spacing: 9) {
            Circle().fill(Ink.link).frame(width: 5, height: 5).offset(y: -2)
            Text((try? AttributedString(markdown: text)) ?? AttributedString(text))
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

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 14) {
                mark(48)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 20, weight: .bold))
                    Text(l.t("Вернуться сюда можно из меню «Справка»", "You can come back here from the Help menu")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
            }
            .padding(24)
            Divider()
            ScrollView { versions.padding(24) }
            Divider()
            HStack { Spacer(); PillButton(title: l.t("Понятно", "Got it"), prominent: true) { dismiss() } }
                .padding(.horizontal, 24).padding(.vertical, 14)
        }
        .frame(width: 580, height: 620)
    }
}
