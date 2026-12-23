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

private func account(_ email: String?, plan: String = "Max") throws -> SettingsData.Agent {
    let signedIn = email.map { #""signedIn": true, "email": "\#($0)", "plan": "\#(plan)""# } ?? #""signedIn": false"#
    return try JSONDecoder().decode(SettingsData.Agent.self, from: Data(#"{"installed": true, \#(signedIn)}"#.utf8))
}

/// "Другой аккаунт" после удачного входа: пока новый вход не прошел, прежний аккаунт за него не сходит.
@Test func anotherAccountIsComparedWithTheOneBeforeThisAttempt() throws {
    let nobody = try account(nil), first = try account("first@example.com"), second = try account("second@example.com")
    var attempt = AuthFlow.Attempt()
    attempt.start(from: nobody)
    #expect(!attempt.passed(nobody))
    #expect(attempt.passed(first))
    attempt.start(from: first)
    #expect(!attempt.passed(first))
    #expect(attempt.passed(second))
    // тот же аккаунт заново: вход прошел, когда команда входа вышла с 0
    attempt.finished = true
    #expect(attempt.passed(first))
    #expect(!attempt.passed(nobody))
    #expect(!attempt.passed(nil))
    attempt.start(from: first)
    #expect(!attempt.passed(first))
}

/// Состояние не прочиталось: сравнивать не с чем, и аккаунт, который мог быть и раньше, входом не считается.
@Test func anUnreadStateDoesNotPassForASignIn() throws {
    let first = try account("first@example.com")
    var attempt = AuthFlow.Attempt()
    attempt.start(from: nil)
    #expect(!attempt.passed(first))
    attempt.finished = true
    #expect(attempt.passed(first))
    // прежний аккаунт из-за одного неудачного чтения не забывается
    attempt.start(from: first)
    attempt.start(from: nil)
    #expect(!attempt.passed(first))
}
