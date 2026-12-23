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

/// Держатели mihomo понарошку: журнал, кого взяли и отпустили, и сколько их осталось.
@MainActor
private final class FakeHolds {
    var log: [String] = []
    var open: [ProxyHold.Ticket: String] = [:]
    var waiting: ((String?) -> Void)?
    var lost: [ProxyHold.Ticket: (String) -> Void] = [:]
    /// Не отвечать сразу: mihomo еще поднимается.
    var slow = false
    private var counter = 0

    lazy var hold = ClaudeDesktop.Hold(acquire: { [unowned self] via, done, gone in
        counter += 1
        let ticket = ProxyHold.Ticket(key: via ?? "", generation: counter, id: counter)
        log.append("+" + (via ?? ""))
        open[ticket] = via ?? ""
        lost[ticket] = gone
        if slow { waiting = done } else { done(nil) }
        return ticket
    }, release: { [unowned self] ticket in
        log.append("-" + ticket.key)
        open[ticket] = nil
    }, alive: { [unowned self] ticket, via in open[ticket] != nil && ticket.key == via ?? "" })
}

/// Повторное "Открыть" тем же маршрутом держателя не трогает: mihomo не останавливается.
@MainActor
@Test func openingClaudeDesktopAgainKeepsItsRoute() async {
    let fake = FakeHolds(), hold = fake.hold
    #expect(await hold.take("main") == nil)
    hold.keep()
    #expect(await hold.take("main") == nil)
    hold.keep()
    #expect(fake.log == ["+main"])
    hold.closed()
    #expect(fake.log == ["+main", "-main"] && fake.open.isEmpty && hold.held == nil)
}

/// Маршрут сменился: новый берется раньше, чем отпущен прежний. Передумали перезапускать: остается прежний.
@MainActor
@Test func claudeDesktopTakesTheNewRouteBeforeLettingGoOfTheOldOne() async {
    let fake = FakeHolds(), hold = fake.hold
    _ = await hold.take("main")
    hold.keep()
    _ = await hold.take("kz")
    hold.cancel()
    #expect(fake.log == ["+main", "+kz", "-kz"] && hold.held?.key == "main")
    _ = await hold.take("kz")
    hold.keep()
    #expect(fake.log.suffix(2) == ["+kz", "-main"] && hold.held?.key == "kz" && fake.open.count == 1)
}

/// Приложение закрыли, пока новое открытие ждет mihomo: новый маршрут остается, и ожидание кончается.
@MainActor
@Test func closingClaudeDesktopDoesNotDropTheRouteBeingTaken() async throws {
    let fake = FakeHolds(), hold = fake.hold
    _ = await hold.take("main")
    hold.keep()
    fake.slow = true
    let opening = Task { await hold.take("kz") }
    for _ in 0..<1000 where fake.waiting == nil { await Task.yield() }
    let ready = try #require(fake.waiting)
    fake.slow = false
    hold.closed()
    ready(nil)
    #expect(await opening.value == nil)
    hold.keep()
    #expect(fake.log == ["+main", "+kz", "-main"] && hold.held?.key == "kz")
    // то же с одним маршрутом на оба открытия
    _ = await hold.take("kz")
    hold.closed()
    hold.keep()
    #expect(hold.held?.key == "kz" && fake.open.count == 1)
}

/// Держатель умер: билет забыт, следующее открытие берет маршрут снова. Смерть прежнего держателя новый не задевает.
@MainActor
@Test func aDeadHolderOfClaudeDesktopIsTakenAgain() async throws {
    let fake = FakeHolds(), hold = fake.hold
    _ = await hold.take("main")
    hold.keep()
    let first = try #require(hold.held)
    fake.open[first] = nil
    _ = await hold.take("main")
    fake.lost[first]?("exit 1")
    hold.keep()
    #expect(fake.log.filter { $0 == "+main" }.count == 2 && hold.held != nil && hold.held != first)
}
