import Foundation
import Testing
@testable import Agentmeister

/// Вход в агента берет профиль того же маршрута, что и браузер: второй раз входить в Google и claude.ai не надо.
@MainActor
@Test func signInSharesTheBrowserProfileOfItsRoute() {
    let main = ProxyBrowser.store(.subscription("main")), kz = ProxyBrowser.store(.subscription("kz"))
    #expect(main.isPersistent && kz.isPersistent)
    #expect(main.identifier == ProxyBrowser.store(.subscription("main")).identifier)
    #expect(main.identifier != kz.identifier)
    #expect(ProxyBrowser.store(.cascade).identifier != main.identifier)
    #expect(ChromeProfile.profile(.cascade) == "chrome-links-proxy")
    #expect(ChromeProfile.profile(.subscription("kz")) == "chrome-links-proxy-kz")
}

/// Постоянные куки получены через proxy, окно мимо него их не берет. Чистое окно тоже без сохраненных входов.
@MainActor
@Test func directAndCleanSignInKeepNoCookies() {
    #expect(!ProxyBrowser.store(.direct).isPersistent)
    #expect(!ProxyBrowser.store(.subscription("main"), clean: true).isPersistent)
    #expect(ChromeProfile.profile(.direct) == "chrome-links-direct")
}

/// Токен агент получает тем же маршрутом, которым открыта страница.
@Test func signInCommandFollowsTheRoute() {
    let login = ["claude", "auth", "login"]
    #expect(AuthFlow.command(login, route: .cascade) == ["proxy", "run", "--claude", "--"] + login)
    #expect(AuthFlow.command(login, route: .subscription("kz")) == ["proxy", "run", "--claude", "--via", "kz", "--"] + login)
    #expect(AuthFlow.command(login, route: .direct) == login)
}
