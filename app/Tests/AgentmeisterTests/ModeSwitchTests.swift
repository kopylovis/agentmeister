import Testing
@testable import Agentmeister

/// Плитка lid на Mac без правила sudoers: пароль спрашивает окно macOS, терминала у приложения нет.
@Test func lidAsksForThePasswordInAWindow() {
    #expect(Backend.modeCommand("lid", on: true) == ["lid", "on", "--gui"])
    #expect(Backend.modeCommand("lid", on: false) == ["lid", "off"])
    #expect(Backend.modeCommand("guard", on: true) == ["guard", "on"])
}
