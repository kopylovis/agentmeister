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
