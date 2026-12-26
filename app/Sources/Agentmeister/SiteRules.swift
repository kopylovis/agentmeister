import Foundation
import SwiftUI

/// Правила для сайтов: где открывать ссылку на сайт и его поддомены, по которой кликнули, например github.com всегда в
/// браузере по умолчанию. Действуют только на клики: страницу, которую открывает агент, правило мимо proxy не пустит.
struct SiteRules: Equatable {
    struct Rule: Codable, Equatable { var site: String; var place: String }

    static let key = "browserSiteRules"
    private(set) var rules: [Rule] = []

    init() {}

    /// Из UserDefaults: строка JSON, чтобы ее держал и @AppStorage. Чужое и битое пропускаем.
    init(text: String) {
        let saved = (try? JSONDecoder().decode([Rule].self, from: Data(text.utf8))) ?? []
        rules = saved.filter { Self.site($0.site) == $0.site && LinkPlace(rawValue: $0.place) != nil }
    }

    static var saved: SiteRules { SiteRules(text: UserDefaults.standard.string(forKey: key) ?? "") }

    var text: String { (try? JSONEncoder().encode(rules)).map { String(decoding: $0, as: UTF8.self) } ?? "" }

    /// Имя сайта из адреса или из набранного: без www., порта и пути. Nil, если это не имя.
    static func site(_ text: String) -> String? {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, !t.contains(where: \.isWhitespace), let url = URL(string: t.contains("://") ? t : "https://" + t),
              ["http", "https"].contains(url.scheme?.lowercased() ?? ""), var host = url.host()?.lowercased(), !host.isEmpty else { return nil }
        if host.hasSuffix(".") { host.removeLast() }
        if host.hasPrefix("www."), host.dropFirst(4).contains(".") { host.removeFirst(4) }
        return host.isEmpty ? nil : host
    }

    mutating func set(_ site: String, _ place: LinkPlace) {
        if let i = rules.firstIndex(where: { $0.site == site }) { rules[i].place = place.rawValue }
        else { rules.append(Rule(site: site, place: place.rawValue)); rules.sort { $0.site < $1.site } }
    }

    mutating func remove(_ site: String) { rules.removeAll { $0.site == site } }

    /// Правило сайта, а без него ближайшего домена над ним: gist.github.com берет правило github.com.
    func place(for url: URL) -> LinkPlace? {
        guard var host = Self.site(url.absoluteString) else { return nil }
        while true {
            if let rule = rules.first(where: { $0.site == host }) { return LinkPlace(rawValue: rule.place) }
            guard let dot = host.firstIndex(of: "."), host[host.index(after: dot)...].contains(".") else { return nil }
            host = String(host[host.index(after: dot)...])
        }
    }
}

/// Раздел «Браузер»: список правил для сайтов и поле нового.
struct SiteRulesSection: View {
    let l: L
    @AppStorage(SiteRules.key) private var text = ""
    @State private var adding = ""

    private var rules: SiteRules {
        guard Demo.active, text.isEmpty else { return SiteRules(text: text) }
        var sample = SiteRules()
        sample.set("github.com", .system)
        sample.set("grafana.example.com", .builtin)
        return sample
    }

    private func change(_ edit: (inout SiteRules) -> Void) {
        var next = rules
        edit(&next)
        text = next.text
    }

    private var site: String? { SiteRules.site(adding) }

    private func add() {
        guard let site else { return }
        change { $0.set(site, .system) }
        adding = ""
    }

    var body: some View {
        GlassSection {
            SettingsHeading(l.t("Правила для сайтов", "Rules for sites"))
            Note(text: l.t("Для ссылок, по которым кликаешь ты: сайт и его поддомены всегда открываются там, где выбрано. Страниц агента правила не касаются.",
                           "For links you click: a site and its subdomains always open where you picked. The rules don't touch the agent's pages."))
            ForEach(rules.rules, id: \.site) { rule in
                SettingsRow(rule.site, titleFont: .system(size: 13)) {
                    HStack(spacing: 8) {
                        Picker(rule.site, selection: Binding(get: { rule.place }, set: { place in
                            if let place = LinkPlace(rawValue: place) { change { $0.set(rule.site, place) } }
                        })) {
                            Text(l.t("Спрашивать", "Ask")).tag(LinkPlace.ask.rawValue)
                            LinkPlaces(l: l)
                        }
                        .labelsHidden()
                        Button(l.t("Удалить", "Remove")) { change { $0.remove(rule.site) } }
                            .buttonStyle(PillStyle(small: true))
                            .accessibilityLabel(l.t("Удалить правило \(rule.site)", "Remove the rule for \(rule.site)"))
                    }
                }
            }
            HStack(spacing: 8) {
                TextField("github.com", text: $adding)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(add)
                    .accessibilityLabel(l.t("Сайт для нового правила", "Site for a new rule"))
                Button(l.t("Добавить", "Add"), action: add)
                    .buttonStyle(PillStyle(small: true))
                    .disabled(site == nil)
            }
        }
    }
}

/// Места для страниц в списках раздела «Браузер», кроме «Спрашивать».
struct LinkPlaces: View {
    let l: L

    var body: some View {
        Text(l.t("Окно Agentmeister", "Agentmeister window")).tag(LinkPlace.builtin.rawValue)
        if ChromeProfile.app != nil {
            Text(l.t("Отдельный профиль \(ChromeProfile.name)", "Separate \(ChromeProfile.name) profile")).tag(LinkPlace.chrome.rawValue)
        }
        Text(l.t("Браузер по умолчанию, мимо proxy", "Default browser, outside the proxy")).tag(LinkPlace.system.rawValue)
    }
}
