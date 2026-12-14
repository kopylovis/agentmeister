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
