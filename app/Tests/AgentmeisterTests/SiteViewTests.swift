import Foundation
import Testing
@testable import Agentmeister

struct SiteViewTests {
    private let l = L("en")

    private func proxy(zone: Bool = true) throws -> AppState.Proxy {
        let own = zone ? #""timezoneZone": "Asia/Almaty", "localeName": "kk_KZ.UTF-8","# : ""
        return try JSONDecoder().decode(AppState.Proxy.self, from: Data("""
        {"configured": true, "exit": "KZ", "ip": "203.0.113.24", \(own)
         "subscriptions": [{"name": "work", "port": 1, "exit": "SE", "ip": "198.51.100.12", "zone": "Europe/Stockholm", "locale": "sv_SE.UTF-8"}]}
        """.utf8))
    }

    private func rows(_ check: BrowserCheck?, _ route: BrowserRoute = .cascade, zone: Bool = true) throws -> [SiteView.Row] {
        SiteView.rows(route, try proxy(zone: zone), check: check, mac: "ru-RU", l: l)
    }

    @Test func acceptedProfileHidesEverythingAndTheWindowKeepsTheMacLanguage() throws {
        let rows = try rows(BrowserCheck(status: "ok", version: "1", installed: "1", accepted: ["proxy", "webrtc", "language"]))
        #expect(rows.map(\.profile.text) == ["203.0.113.24 · KZ", "only through the proxy", "Asia/Almaty", "kk-KZ"])
        #expect(rows.allSatisfy { $0.profile.real == false })
        #expect(rows.map(\.window.real) == [false, false, false, true] && rows[3].window.text.hasPrefix("ru-RU"))
        #expect(rows[2].window.text.contains("Web Workers"))
    }

    @Test func refusedKeysAreShownAsLeaks() throws {
        let rows = try rows(BrowserCheck(status: "rejected", accepted: ["language"], rejected: ["proxy", "webrtc"]))
        #expect(rows.map(\.profile.real) == [true, true, false, false])
        #expect(rows[0].profile.text == "the real one" && rows[0].window.real == false)
    }

    /// Без ответа браузера таблица не обещает, что все скрыто.
    @Test(arguments: [nil, BrowserCheck(status: "unknown"), BrowserCheck(status: "ok", version: "1", installed: "2", accepted: ["proxy", "webrtc", "language"])])
    func uncheckedProfileIsNotPromised(_ check: BrowserCheck?) throws {
        let rows = try rows(check)
        #expect([rows[0], rows[1], rows[3]].allSatisfy { $0.profile.real == nil && $0.profile.text.hasSuffix("not checked") })
    }

    @Test func subscriptionHasItsOwnExitAndNoZoneMeansTheMac() throws {
        let work = try rows(nil, .subscription("work"))
        #expect(work[0].window.text == "198.51.100.12 · SE" && work[2].profile.text == "Europe/Stockholm")
        let bare = try rows(nil, zone: false)
        #expect(bare[2].window.real == true && bare[2].profile.real == true && bare[3].profile.real == true)
    }
}
