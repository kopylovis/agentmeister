import Foundation
import Testing
@testable import Agentmeister

/// Текст агента недоверенный: щелчок по ссылке в нем не должен ничего запускать без вопроса.
@Test func aLinkInAgentTextNeverRunsAFile() throws {
    let here: (String) -> Bool = { $0 == "/tmp/report.command" || $0 == "/tmp/мой отчет.md" }
    func link(_ s: String) throws -> TextLink { TextLink(try #require(URL(string: s)), exists: here) }
    #expect(try link("https://example.com/a") == .web(URL(string: "https://example.com/a")!))
    #expect(try link("HTTP://example.com") == .web(URL(string: "HTTP://example.com")!))
    // файл показываем в Finder, какой бы он ни был
    #expect(try link("file:///tmp/report.command") == .reveal(URL(fileURLWithPath: "/tmp/report.command")))
    #expect(try link("FILE://localhost/tmp/report.command") == .reveal(URL(fileURLWithPath: "/tmp/report.command")))
    #expect(try link("file:///tmp/%D0%BC%D0%BE%D0%B9%20%D0%BE%D1%82%D1%87%D0%B5%D1%82.md") == .reveal(URL(fileURLWithPath: "/tmp/мой отчет.md")))
    #expect(try link("file:///tmp/missing.txt") == TextLink.none)
    #expect(try link("file://server/tmp/report.command") == TextLink.none)
    #expect(try link("src/main.swift") == TextLink.none)
    for other in ["agentmeister://project?path=/tmp", "ssh://host", "mailto:a@example.com"] {
        #expect(try link(other) == .ask(URL(string: other)!))
    }
    #expect(try link("mailto:a@example.com?body=" + String(repeating: "a", count: TextLink.maxLength)) == TextLink.none)
}

@Test func theQuestionAboutALinkShowsTheWholeAddress() {
    let url = URL(string: "ssh://user@host/%0Apath")!
    for lang in ["ru", "en"] {
        let q = TextLink.question(url, app: "Terminal", l: L(lang))
        #expect(q.text.contains(url.absoluteString) && q.title.contains("Terminal") && q.destructive)
    }
}

/// Ссылка из отчета идет туда же, куда ссылка из терминала той же вкладки, а не через каскад этого Mac.
@Test func aLinkFromAReportTakesTheRouteOfItsTab() throws {
    let proxy = try JSONDecoder().decode(AppState.Proxy.self, from: Data(#"""
    {"configured": true, "port": 17890, "subscriptions": [{"name": "work", "port": 17891}]}
    """#.utf8))
    #expect(TextOrigin.here.port(proxy) == (true, nil))
    #expect(TextOrigin.tab(subscription: nil).port(proxy) == (true, 17890))
    #expect(TextOrigin.tab(subscription: "work").port(proxy) == (true, 17891))
    #expect(TextOrigin.tab(subscription: "gone").port(proxy).open == false)
    #expect(LaunchSpec(projectName: "p", projectPath: "/tmp", subscription: "work").textOrigin == .tab(subscription: "work"))
    #expect(LaunchSpec(projectName: "p", projectPath: "/tmp", direct: true).textOrigin == .here)

    let mac = RemoteMac(name: "Mac mini", relay: "https://relay.example", mailbox: "one", macKey: "k", token: "t", phoneId: "p",
                        pairedAt: 1, key: .init(kind: "enclave", data: "d"))
    var tab = RemoteTab(id: "a", title: "t", project: "p", agent: "claude", status: "idle", direct: false, strict: false, readOnly: false)
    tab.subscription = "work"
    #expect(tab.origin(mac) == .mac(mac, via: "work"))
    tab.cascade = true
    #expect(tab.origin(mac) == .mac(mac, via: ""))
    // файл из текста того Mac лежит там: здесь по такому пути может быть другой
    #expect(!tab.origin(mac).isHere && TextOrigin.tab(subscription: nil).isHere)
    #expect(TextLink(URL(string: "file:///tmp/a.md")!, here: false, exists: { _ in true }) == TextLink.none)
}
