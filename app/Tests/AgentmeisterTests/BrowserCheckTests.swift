import Foundation
import Testing
@testable import Agentmeister

private func check(_ json: String) throws -> BrowserCheck { try JSONDecoder().decode(BrowserCheck.self, from: Data(json.utf8)) }

@Test func onlyARefusedSwitchStopsTheProfile() throws {
    #expect(try check(#"{"status": "ok", "rejected": [], "version": "159.0", "format": 1}"#).refusal == nil)
    #expect(try check(#"{"status": "rejected", "rejected": ["webrtc"], "version": "160.0"}"#).refusal == ["webrtc"])
    // проверить не вышло: профиль открывается как раньше
    #expect(try check(#"{"status": "unknown", "rejected": [], "reason": "closed"}"#).refusal == nil)
}

@Test func checkOfAnEarlierVersionIsOutdated() throws {
    #expect(try check(#"{"status": "ok", "version": "159.0", "installed": "160.0"}"#).outdated)
    #expect(try !check(#"{"status": "ok", "version": "159.0", "installed": "159.0"}"#).outdated)
}

@Test func checkCommandKeepsTheSwitchesApart() {
    let args = BrowserCheck.command(app: "/Applications/Google Chrome.app", profile: "/p", switches: ["--proxy-server=http://127.0.0.1:1"])
    #expect(args == ["browser-check", "--json", "--profile", "/p", "--app", "/Applications/Google Chrome.app", "--",
                     "--proxy-server=http://127.0.0.1:1"])
}
