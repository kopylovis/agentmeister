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

/// Страница от BROWSER открывается там же, где ссылки по клику, но мимо proxy не уходит и вход не трогает.
@Test func browseFromAgentFollowsLinkPlace() throws {
    let auto = try #require(parse("agentmeister://browse?url=https%3A%2F%2Fexample.com&place=auto"))
    #expect(auto.auto && !auto.chrome)
    #expect(auto.inChrome(linkPlace: .chrome, signIn: false))
    #expect(!auto.inChrome(linkPlace: .chrome, signIn: true))
    for place in [LinkPlace.ask, .builtin, .system] { #expect(!auto.inChrome(linkPlace: place, signIn: false)) }
    // agentmeister browse без --chrome просит встроенное окно, с ним Chrome при любой настройке
    #expect(!BrowseRequest().inChrome(linkPlace: .chrome, signIn: false))
    #expect(BrowseRequest(chrome: true).inChrome(linkPlace: .builtin, signIn: false))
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
    #expect(BrowserAddress.url(text)?.absoluteString == "https://www.google.com/search?q=" + query)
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
