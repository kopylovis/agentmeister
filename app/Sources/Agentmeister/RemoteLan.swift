import Foundation
import Network
import WebKit

/// Домашняя сеть того Mac в браузере через него. mihomo пускает частные адреса напрямую (LAN_NETS в proxy.py), это нужно
/// агентам и тому, кто набрал адрес роутера сам. Но страница из интернета могла бы так слать запросы роутеру или NAS,
/// поэтому с нее частные адреса закрыты: открыть их можно из строки адреса и со страниц самой этой сети.
@MainActor
enum RemoteLan {
    /// Имена здесь не разбираются: адрес по имени mihomo не узнает и отдает серверу proxy, домой оно не попадет.
    nonisolated static func isPrivate(_ url: URL?) -> Bool {
        guard let host = url?.host(percentEncoded: false)?.trimmingCharacters(in: CharacterSet(charactersIn: "[]")) else { return false }
        if let v4 = IPv4Address(host) ?? IPv6Address(host)?.asIPv4 {
            let b = [UInt8](v4.rawValue)
            return b[0] == 10 || b[0] == 172 && b[1] & 0xF0 == 16 || b[0] == 192 && b[1] == 168 || b[0] == 169 && b[1] == 254
        }
        return IPv6Address(host).map { $0.isUniqueLocal || $0.isLinkLocal } ?? false
    }

    /// Начала тех же адресов для правил WebKit: его выражения не знают ни `|`, ни `{n}`.
    nonisolated private static let hosts = ["10\\.[0-9.]+", "172\\.1[6-9]\\.[0-9.]+", "172\\.2[0-9]\\.[0-9.]+", "172\\.3[01]\\.[0-9.]+",
                                            "192\\.168\\.[0-9.]+", "169\\.254\\.[0-9.]+", "\\[::ffff:[^/]+\\]", "\\[f[cde][^/]+\\]"]

    /// Все, что страница грузит сама: картинки, запросы, вложенные окна, WebSocket. Переходы проверяет BrowserModel.
    nonisolated static var rules: String {
        let urls = hosts.map { "^[a-z]+://([^/]*@)?" + $0 + "[:/]" }
        let list: [[String: Any]] = urls.map { ["trigger": ["url-filter": $0, "unless-top-url": urls], "action": ["type": "block"]] }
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
