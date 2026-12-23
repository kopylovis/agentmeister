import Foundation
import Network
import WebKit

/// Домашняя сеть того Mac в браузере через него. mihomo пускает частные адреса напрямую (LAN_NETS в proxy.py), это нужно
/// агентам и тому, кто набрал адрес роутера сам. Но страница из интернета могла бы так слать запросы роутеру или NAS,
/// поэтому с нее частные адреса закрыты: открыть их можно из строки адреса и со страниц самой этой сети.
@MainActor
enum RemoteLan {
    /// Имена здесь не разбираются: адрес по имени mihomo не узнает и отдает серверу proxy, домой оно не попадет.
    nonisolated static func isPrivate(_ url: URL?) -> Bool { address(url) != nil }

    /// Частный адрес ссылки в одном и том же виде, как его ни запиши; nil у имен и адресов интернета.
    nonisolated static func address(_ url: URL?) -> Data? {
        guard let host = url?.host(percentEncoded: false)?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return nil }
        if let v4 = IPv4Address(host) ?? IPv6Address(host)?.asIPv4 {
            let b = [UInt8](v4.rawValue)
            return b[0] == 10 || b[0] == 172 && b[1] & 0xF0 == 16 || b[0] == 192 && b[1] == 168 || b[0] == 169 && b[1] == 254 ? v4.rawValue : nil
        }
        return IPv6Address(host).flatMap { $0.isUniqueLocal || $0.isLinkLocal ? $0.rawValue : nil }
    }

    /// Те же адреса для правил WebKit: его выражения не знают ни `|`, ни `{n}`. IPv4 внутри IPv6 он пишет числами (c0a8 это
    /// 192.168), и общий `::ffff:` не годится: страница на внешнем адресе в такой записи сошла бы за свою.
    nonisolated private static let hosts = [
        #"10\.[0-9.]+"#, #"172\.1[6-9]\.[0-9.]+"#, #"172\.2[0-9]\.[0-9.]+"#, #"172\.3[01]\.[0-9.]+"#, #"192\.168\.[0-9.]+"#, #"169\.254\.[0-9.]+"#,
        #"\[::ffff:a[0-9a-f][0-9a-f]:[0-9a-f]+\]"#, #"\[::ffff:ac1[0-9a-f]:[0-9a-f]+\]"#, #"\[::ffff:c0a8:[0-9a-f]+\]"#, #"\[::ffff:a9fe:[0-9a-f]+\]"#,
        #"\[f[cd][0-9a-f][0-9a-f]:[0-9a-f:]*\]"#, #"\[fe[89ab][0-9a-f]:[0-9a-f:]*\]"#,
    ]

    /// Все, что страница грузит сама: картинки, запросы, вложенные окна, WebSocket. Переходы проверяет BrowserModel.
    nonisolated static var rules: String {
        let urls = hosts.map { "^[a-z]+://([^/]*@)?" + $0 + "[:/]" }
        var list: [[String: Any]] = urls.map { ["trigger": ["url-filter": $0, "unless-top-url": urls], "action": ["type": "block"]] }
        // новое окно правила оборвали бы молча, а BrowserModel скажет, почему оно закрыто
        list.append(["trigger": ["url-filter": ".*", "resource-type": ["popup"]], "action": ["type": "ignore-previous-rules"]])
        return String(decoding: (try? JSONSerialization.data(withJSONObject: list)) ?? Data(), as: UTF8.self)
    }

    private static var compiled: WKContentRuleList?

    static func ruleList() async throws -> WKContentRuleList {
        if let compiled { return compiled }
        guard let list = try await WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "remote-lan", encodedContentRuleList: rules) else {
            throw RemoteMacError.broken("no rules")
        }
        compiled = list
        return list
    }
}

/// Куда пускать одну вкладку: в домашнюю сеть только по адресу, который набрал сам человек, и со страницы, которая сама в
/// ней. То же правило, что LanPage на телефонах. По webView.url судить нельзя: к вопросу о перенаправлении WebKit уже
/// подставил туда новый адрес, и 302 с сайта на роутер выглядит переходом со страницы роутера.
struct RemoteLanPage {
    /// Страница на экране из домашней сети.
    private var atHome = false
    /// Вкладка уже уходит в интернет, куда ее переведут дальше, решает сайт.
    private var leaving = false
    /// Адрес дома, куда открыто: набранный человеком или тот, куда идет страница из этой сети.
    private var open: Data?
    /// Переход начался, а новая страница еще не пришла.
    private(set) var underway = false

    /// Пустое окно пускает туда же, куда страница, которая его открыла.
    init(opener: RemoteLanPage? = nil) { atHome = opener.map { $0.atHome && !$0.leaving } ?? false }

    /// Адрес открывает человек: строка адреса, «Обновить», «Назад», ссылка из терминала, сохраненная вкладка.
    mutating func typed(_ url: URL?) {
        leaving = false
        open = RemoteLan.address(url)
    }

    /// Закрыт ли адрес для этой вкладки сейчас.
    func refuses(_ url: URL?) -> Bool {
        guard let to = RemoteLan.address(url) else { return false }
        return leaving || !atHome && to != open
    }

    /// Пустить ли запрос. main переход самой вкладки, redirect его перенаправление: из уже открытого адреса домашней сети
    /// дальше ведет он, а не страница на экране.
    mutating func allows(_ url: URL, main: Bool, redirect: Bool) -> Bool {
        guard let to = RemoteLan.address(url) else {
            if main, Self.web(url) { leaving = true }
            return true
        }
        guard !refuses(url) || main && redirect && !leaving && open != nil else { return false }
        if main { open = to }
        return true
    }

    mutating func started() { underway = true }

    /// На экране новая страница.
    mutating func opened(_ url: URL?) {
        underway = false
        guard let url, Self.web(url) else { return }
        let to = RemoteLan.address(url)
        atHome = to != nil && !leaving && to == open
        leaving = false
        if !atHome { open = nil }
    }

    /// Переход не состоялся, на экране прежняя страница. Если она из интернета, набранный адрес ей не достается.
    mutating func stayed() {
        (underway, leaving) = (false, false)
        if !atHome { open = nil }
    }

    /// about:blank, blob: и data: страницу из сети не меняют.
    private static func web(_ url: URL) -> Bool { ["http", "https"].contains(url.scheme?.lowercased() ?? "") }
}
