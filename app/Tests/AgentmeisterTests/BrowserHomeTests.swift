import Foundation
import Testing
@testable import Agentmeister

private func proxy(_ browser: String? = nil, common: String? = nil, subs: [String] = ["main", "kz"]) throws -> AppState.Proxy {
    let list = subs.enumerated().map { #"{"name": "\#($1)", "port": \#(subs.count > 1 ? String(17891 + $0) : "null"), "exit": "KZ"}"# }.joined(separator: ",")
    let routes = browser.map { #"{"browser": "\#($0)"}"# } ?? "{}"
    let common = common.map { #""\#($0)""# } ?? "null"
    return try JSONDecoder().decode(AppState.Proxy.self, from: Data(
        #"{"configured": true, "port": 17890, "defaultSubscription": \#(common), "routes": \#(routes), "subscriptions": [\#(list)]}"#.utf8))
}

/// Каскада у браузера нет: своя подписка, подписка всех или первая.
@Test func browserHomeIsASubscription() throws {
    #expect(BrowserRoute.home(try proxy()) == .subscription("main"))
    #expect(BrowserRoute.home(try proxy("vps:kz")) == .subscription("kz"))
    #expect(BrowserRoute.home(try proxy(common: "kz")) == .subscription("kz"))
    // прежнее «по очереди» это «как у всех»; «спрашивать», «напрямую» и убранная подписка ведут в первую
    #expect(BrowserRoute.home(try proxy("vps", common: "kz")) == .subscription("kz"))
    for own in ["ask", "direct", "vps:gone"] { #expect(BrowserRoute.home(try proxy(own, common: "kz")) == .subscription("main")) }
    // подписка одна: своего порта у нее нет, остается общий
    #expect(BrowserRoute.home(try proxy(subs: ["main"])) == .cascade)
    #expect(BrowserRoute.home(nil) == .cascade)
}

@Test func browserRoutesHaveNoCascade() throws {
    #expect(BrowserRoute.pages(try proxy(), chrome: false) == [.subscription("main"), .subscription("kz")])
    #expect(BrowserRoute.pages(try proxy(), chrome: true) == [.subscription("main"), .subscription("kz"), .direct])
    let one = try proxy(subs: ["main"])
    #expect(BrowserRoute.pages(one, chrome: false) == [.cascade])
    #expect(BrowserRoute.cascade.label(L("ru"), one) == "main")
    // вход в агента и обновления каскадом ходят по-прежнему
    #expect(BrowserRoute.choices(try proxy(), chrome: false).first == .cascade)
}

/// Страница из сессии на каскаде идет подпиской браузера, остальные своим маршрутом.
@MainActor
@Test func pagesOfACascadeSessionTakeTheBrowserSubscription() throws {
    let state = try proxy("vps:kz")
    #expect(BrowserRoute.cascade.page(state) == .subscription("kz"))
    #expect(BrowserRoute.subscription("main").page(state) == .subscription("main"))
    #expect(BrowserRoute.direct.page(state) == .direct)
    #expect(BrowseRequest().resolve(tabProxied: true, tabVia: nil, proxy: state) == .subscription("kz"))
    #expect(BrowseRequest(route: .cascade).resolve(tabProxied: true, tabVia: "main", proxy: state) == .subscription("kz"))
    #expect(BrowseRequest().resolve(tabProxied: true, tabVia: "main", proxy: state) == .subscription("main"))
    #expect(BrowseRequest().resolve(tabProxied: true, tabVia: "gone", proxy: state) == nil)
}

@Test func browserHomeOfAnotherMac() {
    func home(_ subs: [String], _ via: String?) -> String {
        RemoteRoutes(subs: subs.map { .init(name: $0) }, cascadeExit: nil, defaults: ["browser": .init(mode: "proxy", via: via)]).browserHome
    }
    #expect(home(["main", "kz"], "kz") == "kz")
    #expect(home(["main", "kz"], nil) == "main")
    // закрытая сторожем: в списке ее нет, но на другую страну браузер сам не переходит
    #expect(home(["kz"], "main") == "main" && home([], "main") == "main")
    let shut = RemoteRoutes(subs: [.init(name: "kz")], cascadeExit: nil, defaults: ["browser": .init(mode: "proxy", via: "main")])
    #expect(shut.browserClosed)
    #expect(!RemoteRoutes(subs: [], cascadeExit: nil, defaults: [:]).browserClosed)
    #expect(home([], nil) == "")
}

/// Вкладки окна каскада переходят в окно подписки браузера один раз и не затирают свои.
@MainActor
@Test func cascadeTabsMoveToTheBrowserSubscription() throws {
    let name = "am-adopt-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let (old, main, kz) = (name + "-old", name + "-main", name + "-kz")
    let tab = BrowserSaved.Tab(url: URL(string: "https://example.com")!, title: "Example")
    BrowserSaved(tabs: [tab]).save(old, to: defaults)
    BrowserSaved.adopt(old, into: kz, home: false, defaults: defaults)
    #expect(BrowserSaved.load(kz, from: defaults).tabs.isEmpty)
    BrowserSaved.adopt(old, into: main, home: true, defaults: defaults)
    #expect(BrowserSaved.load(main, from: defaults).tabs == [tab])
    #expect(BrowserSaved.load(old, from: defaults).tabs.isEmpty)
    let other = BrowserSaved.Tab(url: URL(string: "https://example.org")!, title: "Other")
    BrowserSaved(tabs: [other]).save(old, to: defaults)
    BrowserSaved.adopt(old, into: main, home: true, defaults: defaults)
    #expect(BrowserSaved.load(main, from: defaults).tabs == [tab])
}
