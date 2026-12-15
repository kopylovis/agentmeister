import AppKit
import Testing
@testable import Agentmeister

extension OriDefaults {
@Test func oriTabStartsItsOwnSessionWithTheFirstPrompt() {
    withOriDefaults {
    var spec = LaunchSpec(projectName: "sample", projectPath: "/tmp/My Project", agent: .ori,
                          subscription: "work", firstPrompt: "Show the project structure")
    spec.oriSession = "ses_am0123456789abcdef0123"
    #expect(spec.arguments.prefix(5) == ["--harness", "ori", "/tmp/My Project", "-n", "--proxy=work"])
    #expect(spec.arguments.contains("--new"))
    #expect(spec.arguments.suffix(5) == ["--", "--session", "ses_am0123456789abcdef0123",
                                         "--prompt", "Show the project structure"])
    }
}

@Test func oriRestartContinuesTheSameSessionWithoutTheFirstPrompt() {
    withOriDefaults {
        let spec = LaunchSpec(projectName: "sample", projectPath: "/tmp/app", agent: .ori, direct: true,
                              resumeId: "ses_am0123456789abcdef0123")
        #expect(spec.arguments == ["--harness", "ori", "/tmp/app", "-n", "-d", "--", "--session", "ses_am0123456789abcdef0123"])
    }
}
}

@Test func oriSessionIdLooksLikeOris() {
    let id = LaunchSpec.newOriSession()
    #expect(id.hasPrefix("ses_am") && id.count == 26)
    #expect(id.dropFirst(6).allSatisfy { $0.isHexDigit })
    #expect(LaunchSpec.newOriSession() != id)
}

@Test func oriHasItsOwnRoute() {
    #expect(RouteTarget(.ori) == .ori)
    #expect(LaunchSpec.Agent(rawValue: "ori")?.name == "Ori Code")
}

@MainActor @Test func oriHasAnIconLikeTheOtherAgents() {
    #expect(AgentLogos.image(AgentLogos.ori)?.size == NSSize(width: 128, height: 128))
    #expect(AgentIcons.icon(.ori)?.size == NSSize(width: 128, height: 128))
}

@Test func oriTabTranslatesItsInputLikeClaudeAndCodex() {
    #expect(LaunchSpec(projectName: "sample", projectPath: "/tmp/app", agent: .ori).translatesInput)
    #expect(LaunchSpec(projectName: "sample", projectPath: "/tmp/app", agent: .claude).translatesInput)
    var terminal = LaunchSpec(projectName: "sample", projectPath: "/tmp/app", agent: .ori)
    terminal.terminal = true
    #expect(!terminal.translatesInput)
}

@Test func typedExitCommandIsRecognized() {
    var line = TypedLine()
    #expect(line.feed(ArraySlice("/exti\u{7f}\u{7f}it\r".utf8)) == ["/exit"])
    #expect(TypedLine.asksToExit("/exit", terminal: false) && TypedLine.asksToExit(" /QUIT ", terminal: false))
    #expect(!TypedLine.asksToExit("/exit now", terminal: false) && !TypedLine.asksToExit("exit", terminal: false))
    #expect(TypedLine.asksToExit("exit", terminal: true))
    // стрелка в строке: что в поле, неизвестно до Enter
    #expect(line.feed(ArraySlice("/ex\u{1b}[Ait\r".utf8)).isEmpty)
    #expect(line.feed(ArraySlice("привет\u{7f}\r".utf8)) == ["приве"])
    // Ctrl+C очищает поле
    #expect(line.feed(ArraySlice("draft\u{03}/quit\r".utf8)) == ["/quit"])
}

@Test func theScreenLineShowsAnExitCommandToo() {
    #expect(TypedLine.asksToExit(prompt: "❯\u{a0}/exit", terminal: false) && TypedLine.asksToExit(prompt: "❯ /exit ", terminal: false))
    // Enter выбирает команду из списка под полем
    #expect(TypedLine.asksToExit(prompt: "❯ /ex", terminal: false))
    #expect(!TypedLine.asksToExit(prompt: "❯ /e", terminal: false) && !TypedLine.asksToExit(prompt: "❯ /export", terminal: false))
    #expect(!TypedLine.asksToExit(prompt: "❯ exit", terminal: false) && !TypedLine.asksToExit(prompt: "❯", terminal: false))
    #expect(TypedLine.asksToExit(prompt: "~/app % exit", terminal: true) && !TypedLine.asksToExit(prompt: "~/app % ex", terminal: true))
}
