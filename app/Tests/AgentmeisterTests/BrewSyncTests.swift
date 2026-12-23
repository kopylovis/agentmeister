import Testing
@testable import Agentmeister

/// Пока приложение ждало Homebrew, мог выйти следующий релиз: brew ставит сразу его, и повторять больше нечего.
@Test func brewIsDoneWhenItsVersionIsNotOlderThanTheApp() {
    #expect(BrewSync.caughtUp("agentmeister 1.86.1", "1.86.1"))
    #expect(BrewSync.caughtUp("agentmeister 1.86.1", "1.86.0"))
    #expect(BrewSync.caughtUp("agentmeister 1.85.0 1.86.0", "1.86.0"))
    #expect(BrewSync.caughtUp("agentmeister 1.100.0", "1.99.2"))
    #expect(BrewSync.caughtUp("agentmeister 1.86.0_1", "1.86.0"))
    #expect(!BrewSync.caughtUp("agentmeister 1.86.0", "1.86.1"))
    #expect(!BrewSync.caughtUp("agentmeister 1.9.0", "1.10.0"))
    #expect(!BrewSync.caughtUp("", "1.86.0"))
}
