import SwiftUI

/// Что сайт узнает о человеке в окне Agentmeister и в отдельном профиле. Считается по тому, как приложение запускает
/// обоих, а не по сайту: настоящий ответ дают кнопки «Тест IP» и «Тест WebRTC».
struct SiteView {
    struct Cell: Equatable {
        var text: String
        /// Сайт видит данные этого Mac: true настоящий IP или пояс, false чужие. Nil: неизвестно.
        var real: Bool?
    }

    struct Row: Equatable { var name: String; var window: Cell; var profile: Cell }

    /// check: что ответил браузер профиля на ключи запуска, nil пока не проверяли.
    static func rows(_ route: BrowserRoute, _ proxy: AppState.Proxy?, check: BrowserCheck?, mac: String = Locale.preferredLanguages.first ?? "en", l: L) -> [Row] {
        let identity = BrowserIdentity.of(route, proxy)
        let sub = proxy?.subscriptions?.first { $0.name == route.via }
        let address = [route == .cascade ? proxy?.ip : sub?.ip, route.exit(proxy)].compactMap { $0 }.joined(separator: " · ")
        let ip = address.isEmpty ? l.t("IP выхода", "the exit's IP") : address
        let known = check.map { !$0.outdated && ["ok", "rejected"].contains($0.status) } ?? false

        /// Ключ профиля: принят, не принят или ответа нет.
        func taken(_ key: String, _ good: String, _ bad: String) -> Cell {
            guard known, let check else { return Cell(text: good + l.t(", не проверено", ", not checked"), real: nil) }
            if check.rejected?.contains(key) == true { return Cell(text: bad, real: true) }
            return check.accepted?.contains(key) == true ? Cell(text: good, real: false) : Cell(text: good + l.t(", не проверено", ", not checked"), real: nil)
        }

        let same = Cell(text: l.t("как у Mac", "same as the Mac"), real: true)
        let macLanguage = Cell(text: l.t("\(mac), как у Mac", "\(mac), same as the Mac"), real: true)
        return [
            Row(name: "IP", window: Cell(text: ip, real: false), profile: taken("proxy", ip, l.t("настоящий", "the real one"))),
            Row(name: "WebRTC", window: Cell(text: l.t("выключен", "off"), real: false),
                profile: taken("webrtc", l.t("только через proxy", "only through the proxy"), l.t("может выдать настоящий IP", "may give away the real IP"))),
            Row(name: l.t("Часовой пояс", "Time zone"),
                window: identity.zone.map { Cell(text: l.t("\($0), кроме Web Workers", "\($0), except in Web Workers"), real: false) } ?? same,
                profile: identity.zone.map { Cell(text: $0, real: false) } ?? same),
            Row(name: l.t("Язык", "Language"), window: macLanguage,
                profile: identity.language.map { taken("language", $0, macLanguage.text) } ?? macLanguage),
        ]
    }
}

/// Таблица «Что видит сайт»: слева окно Agentmeister, справа отдельный профиль, если для него есть браузер.
struct SiteViewTable: View {
    let rows: [SiteView.Row]
    /// Имя браузера профиля, nil без него.
    let browser: String?
    let l: L

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 10) {
            GridRow {
                Text("")
                head(l.t("Окно Agentmeister", "Agentmeister window"))
                if let browser { head(l.t("Профиль \(browser)", "\(browser) profile")) }
            }
            ForEach(rows, id: \.name) { row in
                GridRow {
                    Text(row.name).foregroundStyle(Ink.muted)
                    cell(row.window)
                    if browser != nil { cell(row.profile) }
                }
                .accessibilityElement(children: .combine)
            }
        }
        .font(.system(size: 13))
    }

    private func head(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func cell(_ cell: SiteView.Cell) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 7) {
            Circle().fill(cell.real == false ? Ink.tealDot : cell.real == true ? Ink.amber : Ink.faint)
                .frame(width: 6, height: 6)
                .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 2 }
                .accessibilityHidden(true)
            Text(cell.text).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
