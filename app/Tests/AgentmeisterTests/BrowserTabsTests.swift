import Foundation
import Testing
import WebKit
@testable import Agentmeister

@MainActor
private func direct() -> BrowserTabs { BrowserTabs(exit: BrowserExit(store: .nonPersistent(), port: 1, proxied: false)) }

@MainActor
@Test func browserTabsOpenNextToTheirPageAndCloseBackToIt() {
    let t = direct(), first = t.current
    var closed = 0
    t.closeWindow = { closed += 1 }
    // пустая вкладка занимается ссылкой, вторая пустая не заводится
    t.new()
    #expect(t.tabs.count == 1)
    t.open(URL(string: "http://127.0.0.1:1/a")!)
    #expect(t.tabs.count == 1 && first.address.hasSuffix("/a"))
    t.open(URL(string: "http://127.0.0.1:1/b")!)
    let second = t.current
    #expect(t.tabs.count == 2 && second.address.hasSuffix("/b"))
    // открытые из страницы встают за ней по порядку, в фоне не выходят вперед
    let one = t.add(from: first, select: false), two = t.add(from: first)
    #expect(t.tabs.map(\.id) == [first, one, two, second].map(\.id) && t.current === two)
    #expect(t.tabs.allSatisfy { $0.webView.configuration.websiteDataStore === first.webView.configuration.websiteDataStore })
    t.close(two)
    #expect(t.current === first)
    t.step(-1)
    #expect(t.current === second)
    t.close(second)
    #expect(t.current === one)
    t.close(first)
    #expect(t.tabs.count == 1 && t.current === one && closed == 0)
    // последняя закрывает окно, а не оставляет его пустым
    t.close(one)
    #expect(closed == 1 && t.tabs.count == 1)
    #expect(BrowserTabStrip.tabWidth(1000, count: 2) == 220 && BrowserTabStrip.tabWidth(800, count: 5) < 160 && BrowserTabStrip.tabWidth(800, count: 40) == 110)
}

/// Вход через Google открывает окно и ждет от него ответа: вкладка должна видеть страницу, которая ее открыла.
@MainActor
@Test func pageOpensATabThatKnowsItsOpener() async throws {
    let t = direct(), page = t.current
    page.webView.loadHTMLString("<title>app</title>", baseURL: URL(string: "https://example.com"))
    for _ in 0..<200 where page.title != "app" { try await Task.sleep(for: .milliseconds(25)) }
    _ = try await page.webView.evaluateJavaScript("document.title = 'app 2'; 1")
    for _ in 0..<200 where page.title != "app 2" { try await Task.sleep(for: .milliseconds(25)) }
    #expect(page.title == "app 2")
    _ = try await page.webView.evaluateJavaScript("window.w = window.open('about:blank'); 1")
    for _ in 0..<200 where t.tabs.count < 2 { try await Task.sleep(for: .milliseconds(25)) }
    let popup = t.current
    #expect(t.tabs.count == 2 && popup !== page && popup.opener === page)
    #expect(try await popup.webView.evaluateJavaScript("window.opener.document.title") as? String == "app 2")
    _ = try await popup.webView.evaluateJavaScript("window.close(); 1")
    for _ in 0..<200 where t.tabs.count > 1 { try await Task.sleep(for: .milliseconds(25)) }
    #expect(t.tabs.count == 1 && t.current === page)
}

/// Закрытое окно помнит вкладки, но не держит страницы: они загружаются, когда до них дошли.
@MainActor
@Test func closedWindowRemembersItsTabs() async throws {
    let defaults = try #require(UserDefaults(suiteName: "browser-tabs-test"))
    defaults.removePersistentDomain(forName: "browser-tabs-test")
    let t = direct()
    let html = "<title>long</title><body style='height:9000px'>text"
    t.current.webView.loadHTMLString(html, baseURL: URL(string: "https://example.com/a"))
    for _ in 0..<200 where t.current.title != "long" { try await Task.sleep(for: .milliseconds(25)) }
    let second = t.add(from: t.current)
    second.sleep(.init(url: URL(string: "https://example.com/b")!, title: "second"), state: nil)
    let local = t.add(from: second, select: false)
    local.sleep(.init(url: URL(string: "http://localhost:3000/?code=1")!, title: "sign-in"), state: nil)
    let saved = t.snapshot()
    // ответ входа на localhost и пустые вкладки не запоминаются
    #expect(saved.tabs == [.init(url: URL(string: "https://example.com/a")!, title: "long"), .init(url: URL(string: "https://example.com/b")!, title: "second")])
    #expect(saved.current == 1 && saved.states[0] != nil)
    saved.save("test", to: defaults)
    let again = BrowserTabs(exit: t.exit, saved: .load("test", from: defaults))
    #expect(again.tabs.map(\.title) == ["long", "second"] && again.current.title == "second")
    #expect(again.tabs.allSatisfy { $0.webView.url == nil && !$0.loading && !$0.blank })
    // ссылка снаружи встает новой вкладкой, а не на место прошлой
    again.open(URL(string: "http://127.0.0.1:1/c")!)
    #expect(again.tabs.count == 3 && again.tabs[1].webView.url == nil)
    // не открытые вкладки запоминаются снова вместе со своим местом
    #expect(again.snapshot().tabs.count == 2 && again.snapshot().states[0] != nil)
    // последнюю вкладку закрыли саму: следующее окно пустое
    while again.tabs.count > 1 { again.close(again.tabs[0]) }
    again.close(again.tabs[0])
    #expect(again.snapshot().tabs.isEmpty)
    again.snapshot().save("test", to: defaults)
    #expect(defaults.data(forKey: "browserTabs.test") == nil)
}
