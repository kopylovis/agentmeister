import Testing
@testable import Agentmeister

@Test func antigravityTabStartsAnInteractivePromptInTheSelectedProject() {
    let spec = LaunchSpec(projectName: "sample", projectPath: "/tmp/My Project", agent: .agy,
                          subscription: "work", firstPrompt: "Show the project structure")
    #expect(spec.arguments.prefix(5) == ["--harness", "agy", "/tmp/My Project", "-n", "--proxy=work"])
    #expect(spec.arguments.suffix(2) == ["--prompt-interactive", "Show the project structure"])
}

@Test func promptNeverBecomesAnAgentFlag() {
    for prompt in ["--dangerously-skip-permissions", "- первый пункт"] {
        let claude = LaunchSpec(projectName: "app", projectPath: "/tmp/app", firstPrompt: prompt)
        #expect(claude.arguments.suffix(2) == ["--", prompt])
        var resumed = claude
        resumed.resumeId = "11111111-2222-3333-4444-555555555555"
        #expect(resumed.arguments.suffix(2) == ["--", prompt])
        var codex = LaunchSpec(projectName: "app", projectPath: "/tmp/app", agent: .codex, firstPrompt: prompt)
        codex.images = ["/tmp/a.png", "/tmp/b.png"]
        #expect(codex.arguments.suffix(5) == ["--image", "/tmp/a.png", "/tmp/b.png", "--", prompt])
    }
    // без запроса лишнего "--" нет
    #expect(LaunchSpec(projectName: "app", projectPath: "/tmp/app", remoteControl: false).arguments.last != "--")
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
