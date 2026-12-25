import Foundation
import Testing
@testable import Agentmeister

private func check(_ json: String) throws -> BrowserCheck { try JSONDecoder().decode(BrowserCheck.self, from: Data(json.utf8)) }

@Test func profileOpensSilentlyOnlyAfterAPassedCheck() throws {
    #expect(try BrowserCheck.stop(check(#"{"status": "ok", "rejected": [], "version": "159.0", "format": 1}"#)) == nil)
    let refused = try BrowserCheck.stop(check(#"{"status": "rejected", "rejected": ["webrtc"], "version": "160.0"}"#))
    #expect(refused == .refused(["webrtc"]) && refused?.canOpenAsIs == true)
    // без proxy страница ушла бы напрямую
    #expect(!BrowserCheck.Stop.refused(["proxy", "language"]).canOpenAsIs)
    // проверка сорвалась, ответ непонятный или его нет совсем: спросить
    #expect(try BrowserCheck.stop(check(#"{"status": "unknown", "rejected": [], "reason": "closed"}"#)) == .unchecked)
    #expect(try BrowserCheck.stop(check(#"{"status": "rejected"}"#)) == .unchecked)
    #expect(BrowserCheck.stop(nil) == .unchecked)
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
