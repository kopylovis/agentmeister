import Foundation
import Testing
@testable import Agentmeister

@Test(arguments: [("github.com", "github.com"), ("https://www.GitHub.com/a?b=1", "github.com"), ("gist.github.com:443/x", "gist.github.com"),
                  ("www.com", "www.com"), ("localhost:3000", "localhost"), ("example.com.", "example.com")])
func siteNameIsTakenFromTheAddress(_ text: String, _ site: String) {
    #expect(SiteRules.site(text) == site)
}

@Test(arguments: ["", "  ", "two words", "file:///etc/hosts", "javascript://github.com/"])
func siteNameNeedsASite(_ text: String) {
    #expect(SiteRules.site(text) == nil)
}

@Test func siteRuleCoversSubdomainsAndTheClosestWins() throws {
    var rules = SiteRules()
    rules.set("github.com", .system)
    rules.set("gist.github.com", .builtin)
    func place(_ url: String) -> LinkPlace? { rules.place(for: URL(string: url)!) }
    #expect(place("https://github.com/a") == .system)
    #expect(place("http://www.github.com") == .system)
    #expect(place("https://api.github.com/x") == .system)
    #expect(place("https://gist.github.com/x") == .builtin)
    #expect(place("https://a.gist.github.com/x") == .builtin)
    // похожее имя и имя сайта в другом месте адреса это другие сайты
    for other in ["https://notgithub.com", "https://github.com.evil.example/", "https://github.com@evil.example/", "https://evil.example/github.com"] {
        #expect(place(other) == nil, "\(other)")
    }
    rules.set("github.com", .chrome)
    #expect(rules.rules.count == 2 && place("https://github.com") == .chrome)
    rules.remove("github.com")
    #expect(place("https://api.github.com") == nil && place("https://gist.github.com") == .builtin)
}

@Test func siteRulesSurviveSavingAndSkipWhatTheyDontKnow() {
    var rules = SiteRules()
    rules.set("github.com", .system)
    #expect(SiteRules(text: rules.text) == rules)
    #expect(SiteRules(text: "").rules.isEmpty && SiteRules(text: "{").rules.isEmpty)
    let mixed = #"[{"site":"a.com","place":"moon"},{"site":"https://b.com/x","place":"system"},{"site":"c.com","place":"ask"}]"#
    #expect(SiteRules(text: mixed).rules == [.init(site: "c.com", place: "ask")])
}
