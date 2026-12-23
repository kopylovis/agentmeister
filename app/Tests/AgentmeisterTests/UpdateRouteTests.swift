import Foundation
import Testing
@testable import Agentmeister

private func proxy(_ updates: String?, configured: Bool = true) throws -> AppState.Proxy {
    let routes = updates.map { #"{"updates": "\#($0)", "codex": "vps:kz"}"# } ?? #"{"codex": "direct"}"#
    return try JSONDecoder().decode(AppState.Proxy.self, from: Data(#"{"configured": \#(configured), "port": 17890, "routes": \#(routes)}"#.utf8))
}

/// Без своего маршрута обновлений вкладка обновляет агента своим маршрутом, а карточка и лист идут каскадом.
@Test func updatesFollowTheTabUntilARouteIsPicked() throws {
    #expect(BrowserRoute.updates(try proxy(nil)) == .cascade)
    #expect(BrowserRoute.updates(try proxy(nil), tab: .direct) == .direct)
    #expect(BrowserRoute.updates(try proxy(nil), tab: .subscription("kz")) == .subscription("kz"))
    #expect(BrowserRoute.updates(nil) == .direct)
}

/// Выбранный маршрут важнее маршрута вкладки. Без настроенного proxy он не действует.
@Test func pickedUpdateRouteWinsOverTheTab() throws {
    #expect(BrowserRoute.updates(try proxy("vps:kz"), tab: .direct) == .subscription("kz"))
    #expect(BrowserRoute.updates(try proxy("direct"), tab: .subscription("main")) == .direct)
    #expect(BrowserRoute.updates(try proxy("vps"), tab: .direct) == .cascade)
    #expect(BrowserRoute.updates(try proxy("vps:kz", configured: false)) == .direct)
}

@Test func updateCommandCarriesTheRoute() {
    #expect(TerminalTab.updateCommand(route: .subscription("kz"), agent: .codex).contains("proxy run --no-sandbox --via kz -- "))
    #expect(TerminalTab.checkCommand(route: .cascade, agent: .claude).contains("proxy run --no-sandbox -- "))
    #expect(!TerminalTab.updateCommand(route: .direct).contains("proxy run"))
    #expect(!TerminalTab.checkCommand(route: .direct, agent: .agy).contains("proxy run"))
}

/// Смена канала Claude Code идет тем же маршрутом обновлений и без песочницы, значение только stable или latest.
@Test func channelCommandCarriesTheRouteAndAKnownChannel() throws {
    let kz = TerminalTab.channelCommand(route: .subscription("kz"), channel: "latest")
    #expect(kz.contains("proxy run --no-sandbox --via kz -- "))
    #expect(kz.hasSuffix("agent-update --channel claude latest 2>&1"))
    #expect(TerminalTab.channelCommand(route: .direct, channel: "stable").hasSuffix("agent-update --channel claude stable 2>&1"))
    #expect(TerminalTab.channelCommand(route: .direct, channel: "; rm -rf ~").hasSuffix("--channel claude latest 2>&1"))
    let agent = try JSONDecoder().decode(SettingsData.Agent.self, from: Data(#"{"installed": true, "channel": "stable"}"#.utf8))
    #expect(agent.channel == "stable")
    let old = try JSONDecoder().decode(SettingsData.Agent.self, from: Data(#"{"installed": true}"#.utf8))
    #expect(old.channel == nil)
}

/// Установка идет маршрутом обновлений. Напрямую она остается обычной командой без proxy run.
@Test func installFollowsTheUpdateRoute() throws {
    let am = LoginEnvironment.agentmeister, install = ["--harness", "claude", "install"]
    #expect(TerminalTab.installArguments(.claude, route: BrowserRoute.updates(try proxy(nil)))
            == ["proxy", "run", "--no-sandbox", "--", am] + install)
    #expect(TerminalTab.installArguments(.claude, route: BrowserRoute.updates(try proxy("vps:kz")))
            == ["proxy", "run", "--no-sandbox", "--via", "kz", "--", am] + install)
    #expect(TerminalTab.installArguments(.claude, route: BrowserRoute.updates(try proxy("direct"))) == install)
    #expect(TerminalTab.installArguments(.agy, route: BrowserRoute.updates(nil)) == ["--harness", "agy", "install"])
}
