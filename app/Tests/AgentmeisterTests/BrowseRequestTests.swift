import Foundation
import Testing
@testable import Agentmeister

private func parse(_ text: String) -> BrowseRequest? { BrowseRequest.parse(URL(string: text)!) }

@Test func browseHelperLinkKeepsTabRoute() throws {
    let tab = UUID()
    let request = try #require(parse("agentmeister://browse?url=https%3A%2F%2Fexample.com%2Fa&tab=\(tab.uuidString.lowercased())"))
    #expect(request.url == URL(string: "https://example.com/a"))
    #expect(request.tab == tab)
    #expect(request.route == nil)
    #expect(!request.chrome)
}

@Test func browseWithoutUrlOpensStartPage() throws {
    let request = try #require(parse("agentmeister://browse?tab=&via=cascade"))
    #expect(request.url == nil)
    #expect(request.tab == nil)
    #expect(request.route == .cascade)
}

@Test func browseParsesSubscriptionAndChrome() throws {
    let sub = try #require(parse("agentmeister://browse?via=nl&place=chrome"))
    #expect(sub.route == .subscription("nl"))
    #expect(sub.chrome)
}

/// Страница от BROWSER открывается там, где выбрано для агента, но мимо proxy не уходит и вход не трогает.
@Test func browseFromAgentFollowsItsPlace() throws {
    let auto = try #require(parse("agentmeister://browse?url=https%3A%2F%2Fexample.com&place=auto"))
    #expect(auto.auto && !auto.chrome)
    #expect(auto.inChrome(agentPlace: .chrome, signIn: false))
    #expect(!auto.inChrome(agentPlace: .chrome, signIn: true))
    for place in [LinkPlace.ask, .builtin, .system] { #expect(!auto.inChrome(agentPlace: place, signIn: false)) }
    // agentmeister browse без --chrome просит встроенное окно, с ним Chrome при любой настройке
    #expect(!BrowseRequest().inChrome(agentPlace: .chrome, signIn: false))
    #expect(BrowseRequest(chrome: true).inChrome(agentPlace: .builtin, signIn: false))
}

/// У агента и у клика свой выбор. Прежний переключатель и место ссылок, от которых зависели страницы агента, переходят в него.
@Test func agentPlaceIsItsOwnChoice() throws {
    let name = "am-agent-place-" + UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    #expect(BrowserSettings.agentPlace(defaults) == .builtin)
    defaults.set("system", forKey: BrowserSettings.linkPlaceKey)
    #expect(BrowserSettings.agentPlace(defaults) == .builtin)
    defaults.set("chrome", forKey: BrowserSettings.linkPlaceKey)
    #expect(BrowserSettings.agentPlace(defaults) == .chrome)
    defaults.set(false, forKey: "browserForAgent")
    #expect(BrowserSettings.agentPlace(defaults) == .system)
    defaults.set("builtin", forKey: BrowserSettings.agentPlaceKey)
    #expect(BrowserSettings.agentPlace(defaults) == .builtin)
    defaults.set("ask", forKey: BrowserSettings.agentPlaceKey)
    #expect(BrowserSettings.agentPlace(defaults) == .system)
}

/// Ссылку может прислать агент из песочницы: мимо proxy она не открывает ни с какими параметрами.
@Test func browseLinkNeverGoesDirect() throws {
    let request = try #require(parse("agentmeister://browse?direct=1&place=chrome&url=https%3A%2F%2Fexample.com"))
    #expect(request.route == nil)
}

@Test func browseRefusesOtherSchemes() {
    #expect(parse("agentmeister://browse?url=file%3A%2F%2F%2Fetc%2Fpasswd") == nil)
    #expect(parse("agentmeister://browse?url=javascript%3Aalert(1)") == nil)
    #expect(parse("agentmeister://project?path=/tmp") == nil)
}

/// Запрос файлом из строгой сессии проверяется так же, как ссылка.
@Test func browseFileRequestIsCheckedLikeTheLink() throws {
    let tab = UUID()
    let file: [String: Any] = ["agent": "browser", "url": "https://example.com/a?b=1", "from": tab.uuidString.lowercased(),
                               "place": "auto", "at": 1.0]
    let request = try #require(BrowseRequest.parse(file: file))
    #expect(request.url == URL(string: "https://example.com/a?b=1"))
    #expect(request.tab == tab && request.auto && !request.chrome && request.route == nil)
    #expect(BrowseRequest.parse(file: ["via": "nl", "place": "chrome", "url": ""]) == BrowseRequest(route: .subscription("nl"), chrome: true))
    #expect(BrowseRequest.parse(file: ["url": "file:///etc/passwd"]) == nil)
    #expect(BrowseRequest.parse(file: ["via": "../x"]) == nil)
    #expect(BrowseRequest.parse(file: ["via": "direct"])?.route == .subscription("direct"))
}

/// В строгой сессии помощник BROWSER не зовет open, а отдает ссылку browse.py.
@Test func browseHelperAsksByFileInStrictSessions() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-browse it's-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let browse = dir.appendingPathComponent("browse.py")
    try "import sys; print(sys.argv[1:])".write(to: browse, atomically: true, encoding: .utf8)
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/bin/sh")
    task.arguments = ["-c", ProxyBrowser.helperScript(browse: browse.path), "agentmeister-browse", "https://example.com/?a=1&b=2"]
    task.environment = ["MNRH_PROXY_STRICT": "1", "PATH": "/usr/bin:/bin"]
    let out = Pipe()
    task.standardOutput = out
    try task.run()
    task.waitUntilExit()
    let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
    #expect(text == "['--agent', 'https://example.com/?a=1&b=2']\n")
}

@MainActor
@Test func browseRouteFollowsTab() {
    var request = BrowseRequest()
    #expect(request.resolve(tabProxied: true, tabVia: "nl", proxy: nil) == .subscription("nl"))
    #expect(request.resolve(tabProxied: false, tabVia: "nl", proxy: nil) == .cascade)
    request.route = .direct
    #expect(request.resolve(tabProxied: false, tabVia: nil, proxy: nil) == nil)
}

@Test(arguments: [
    ("github.com/login", "https://github.com/login"), (" Example.com ", "https://Example.com"), ("http://intra.lan/a", "http://intra.lan/a"),
    ("localhost:3000", "https://localhost:3000"), ("nas:5000/x", "https://nas:5000/x"), ("nas/", "https://nas/"),
    ("192.168.1.1", "https://192.168.1.1"), ("[::1]:80", "https://[::1]:80"), ("example.com?q=a", "https://example.com?q=a"),
    ("raw.example.com/main.js", "https://raw.example.com/main.js"),
])
func browserOpensAddresses(_ text: String, _ url: String) {
    #expect(BrowserAddress.url(text)?.absoluteString == url)
}

@Test(arguments: [
    ("swift", "swift"), ("погода в Тбилиси", "%D0%BF%D0%BE%D0%B3%D0%BE%D0%B4%D0%B0%20%D0%B2%20%D0%A2%D0%B1%D0%B8%D0%BB%D0%B8%D1%81%D0%B8"),
    ("c++ a&b=c#d", "c%2B%2B%20a%26b%3Dc%23d"), ("what is github.com", "what%20is%20github.com"), ("node.js", "node.js"), ("3.14", "3.14"),
    ("and/or", "and%2For"), ("me@example.com", "me%40example.com"), ("error: no such module", "error%3A%20no%20such%20module"),
    ("javascript:alert(1)", "javascript%3Aalert%281%29"), ("hm...", "hm..."), ("? github.com", "github.com"), ("256.1.1.1", "256.1.1.1"),
])
func browserSearchesTheRest(_ text: String, _ query: String) {
    #expect(BrowserAddress.url(text, engine: .google)?.absoluteString == "https://www.google.com/search?q=" + query)
}

@Test(arguments: [(SearchEngine.duckduckgo, "https://duckduckgo.com/?q=a%20b"), (.yandex, "https://yandex.com/search/?text=a%20b"),
                  (.bing, "https://www.bing.com/search?q=a%20b")])
func browserSearchesWithTheChosenEngine(_ engine: SearchEngine, _ url: String) {
    #expect(BrowserAddress.url("? a b", engine: engine)?.absoluteString == url)
    #expect(BrowserAddress.url("example.com", engine: engine)?.absoluteString == "https://example.com")
}

@Test(arguments: ["  ", "?", "ftp://example.com", "file:///etc/hosts", "https://"])
func browserIgnoresTheUnopenable(_ text: String) {
    #expect(BrowserAddress.url(text) == nil)
}

@Test func browseRejectsSubscriptionNamesThatAreNotNames() {
    // имя подписки идет в имя папки профиля Chrome
    #expect(parse("agentmeister://browse?via=..%2F..%2Fx") == nil)
    #expect(parse("agentmeister://browse?via=NL") == nil)
    #expect(parse("agentmeister://browse?via=nl-2")?.route == .subscription("nl-2"))
}
