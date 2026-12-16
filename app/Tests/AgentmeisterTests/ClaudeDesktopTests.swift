import Foundation
import Testing
@testable import Agentmeister

private let tbilisi = BrowserIdentity(zone: "Asia/Tbilisi", language: "en-US")

@MainActor
@Test func claudeDesktopGetsTheProxyZoneAndLanguageOfTheExit() {
    let launch = ClaudeDesktop.Launch(port: 17892, identity: tbilisi, exit: "ge")
    #expect(launch.arguments.contains("--proxy-server=http://127.0.0.1:17892"))
    #expect(launch.arguments.contains("--force-webrtc-ip-handling-policy=disable_non_proxied_udp"))
    #expect(Array(launch.arguments.suffix(4)) == ["-AppleLanguages", "(en-US)", "-AppleLocale", "en_GE"])
    #expect(launch.environment["TZ"] == "Asia/Tbilisi")
    #expect(launch.environment["LANG"] == "en_US.UTF-8")
    // Claude Code внутри приложения берет proxy отсюда
    #expect(launch.environment["HTTPS_PROXY"] == "http://127.0.0.1:17892")
    #expect(launch.environment["NO_PROXY"] == "localhost,127.0.0.1,::1")
}

@MainActor
@Test func claudeDesktopKeepsTheMacLanguageAndZoneWhenTheyAreOff() {
    let launch = ClaudeDesktop.Launch(port: 17890, identity: BrowserIdentity(), exit: "GE")
    #expect(launch.arguments.count == 2)
    #expect(launch.environment["TZ"] == nil && launch.environment["LANG"] == nil)
}

@MainActor
@Test func onlyOurOwnClaudeDesktopWithTheSameSettingsIsKept() {
    let want = ClaudeDesktop.Launch(port: 17892, identity: tbilisi, exit: "GE")
    let stamp = ClaudeDesktop.Stamp(pid: 42, launch: want)
    #expect(ClaudeDesktop.keeps(stamp, pid: 42, want: want))
    // запущен из Dock, номер чужой, или сменилась подписка
    #expect(!ClaudeDesktop.keeps(nil, pid: 42, want: want))
    #expect(!ClaudeDesktop.keeps(stamp, pid: 43, want: want))
    #expect(!ClaudeDesktop.keeps(stamp, pid: 42, want: ClaudeDesktop.Launch(port: 17891, identity: tbilisi, exit: "GE")))
}

@MainActor
@Test func claudeDesktopNeedsAWorkingShield() throws {
    func shield(_ json: String) throws -> SettingsData.Proxy.Shield {
        try JSONDecoder().decode(SettingsData.Proxy.Shield.self, from: Data(json.utf8))
    }
    #expect(!ClaudeDesktop.shielded(nil))
    #expect(!ClaudeDesktop.shielded(try shield(#"{"on": false, "ok": false, "problem": null, "time": null}"#)))
    #expect(ClaudeDesktop.shielded(try shield(#"{"on": true, "ok": true, "problem": null, "time": 1}"#)))
    #expect(ClaudeDesktop.shielded(try shield(#"{"on": true, "ok": false, "problem": "outdated", "time": 1}"#)))
    for problem in ["off", "open", "stale"] {
        #expect(!ClaudeDesktop.shielded(try shield(#"{"on": true, "ok": false, "problem": "\#(problem)", "time": 1}"#)))
    }
}
