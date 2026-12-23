import Testing
@testable import Agentmeister

/// Что принимает поле подписки в Настройках и в мастере первого запуска: ссылку, ссылки серверов, файл и профиль клиента.
@MainActor
@Test func proxySourceTakesLinksFilesAndProfiles() {
    let l = L("en")
    for good in ["https://example.com/sub/abc", "vless://id@host:443", "hysteria2://pass@host:443#name", "/Users/me/sub.yaml",
                 "~/sub.txt", "file:///Users/me/sub.yaml", "client:clash:home"] {
        #expect(ProxySourceSheet.problem(good, own: false, l) == nil, "\(good)")
    }
    #expect(ProxySourceSheet.problem("happ://crypt/abc", own: false, l)?.contains("Happ") == true)
    #expect(ProxySourceSheet.problem("example.com/sub", own: false, l) != nil)
    // пустое поле не ошибка, кнопку гасит сама форма
    #expect(ProxySourceSheet.problem("", own: false, l) == nil)
}

@MainActor
@Test func ownProxyNeedsAnAddressWithAPort() {
    let l = L("en")
    for good in ["socks5://127.0.0.1:1080", "http://user:pass@proxy.corp:3128", "ssh://me@host", "ssh://me@host:2222?key=~/.ssh/id"] {
        #expect(ProxySourceSheet.problem(good, own: true, l) == nil, "\(good)")
    }
    #expect(ProxySourceSheet.problem("socks5://127.0.0.1", own: true, l) != nil)
    #expect(ProxySourceSheet.problem("vless://id@host:443", own: true, l) != nil)
}
