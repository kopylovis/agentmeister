import Testing
@testable import Agentmeister

@Test func antigravityTabStartsAnInteractivePromptInTheSelectedProject() {
    let spec = LaunchSpec(projectName: "sample", projectPath: "/tmp/My Project", agent: .agy,
                          subscription: "work", firstPrompt: "Show the project structure")
    #expect(spec.arguments.prefix(5) == ["--harness", "agy", "/tmp/My Project", "-n", "--proxy=work"])
    #expect(spec.arguments.suffix(2) == ["--prompt-interactive", "Show the project structure"])
}

@Test func newTabsFollowStrictForEverySession() {
    defer { LaunchSpec.strictForNewTabs = false }
    LaunchSpec.strictForNewTabs = false
    #expect(LaunchSpec(projectName: "app", projectPath: "/tmp/app").arguments.contains("--no-strict"))
    // включен строгий режим для всех: вкладка из экрана проекта или с телефона строгая, без --no-strict
    LaunchSpec.strictForNewTabs = true
    let spec = LaunchSpec(projectName: "app", projectPath: "/tmp/app", agent: .claude, direct: false, subscription: "main")
    #expect(spec.strict && spec.arguments.contains("--strict") && !spec.arguments.contains("--no-strict"))
    // снятая в меню строгость остается снятой
    var off = spec
    off.strict = false
    #expect(off.arguments.contains("--no-strict"))
    // напрямую строгого режима не бывает
    #expect(!LaunchSpec(projectName: "app", projectPath: "/tmp/app", direct: true).strictSandbox)
}
