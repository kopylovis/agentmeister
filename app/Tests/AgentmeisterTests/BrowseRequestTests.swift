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

@MainActor
@Test func browserAddressAddsScheme() {
    #expect(BrowserLauncher.address("github.com/login") == URL(string: "https://github.com/login"))
    #expect(BrowserLauncher.address("  ") == nil)
    #expect(BrowserLauncher.address("ftp://example.com") == nil)
}

@Test func browseRejectsSubscriptionNamesThatAreNotNames() {
    // имя подписки идет в имя папки профиля Chrome
    #expect(parse("agentmeister://browse?via=..%2F..%2Fx") == nil)
    #expect(parse("agentmeister://browse?via=NL") == nil)
    #expect(parse("agentmeister://browse?via=nl-2")?.route == .subscription("nl-2"))
}
