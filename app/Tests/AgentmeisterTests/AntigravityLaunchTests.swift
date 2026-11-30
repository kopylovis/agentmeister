import Testing
@testable import Agentmeister

@Test func antigravityTabStartsAnInteractivePromptInTheSelectedProject() {
    let spec = LaunchSpec(projectName: "sample", projectPath: "/tmp/My Project", agent: .agy,
                          subscription: "work", firstPrompt: "Show the project structure")
    #expect(spec.arguments.prefix(5) == ["--harness", "agy", "/tmp/My Project", "-n", "--proxy=work"])
    #expect(spec.arguments.suffix(2) == ["--prompt-interactive", "Show the project structure"])
}
