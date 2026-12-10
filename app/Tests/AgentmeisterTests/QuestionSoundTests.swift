import Testing
@testable import Agentmeister

@Test func codexTabsAskCodexToRingOnQuestions() {
    let spec = LaunchSpec(projectName: "p", projectPath: "/tmp/p", agent: .codex, direct: true)
    let args = spec.arguments
    let tail = Array(args.drop { $0 != "--" }.dropFirst())
    #expect(Array(tail.prefix(4)) == LaunchSpec.codexQuestionFlags)
    #expect(LaunchSpec.codexQuestionFlags.contains(#"tui.notification_method="bel""#))
    // продолжение треда: флаги до id, после подкоманды resume
    var resumed = spec
    resumed.resumeId = "01a24b8b-a00f-78d2-adde-efaed2bf01a0"
    let args2 = resumed.arguments
    #expect(args2.last == resumed.resumeId)
    let start = args2.firstIndex(of: "resume").map { $0 + 1 } ?? 0
    #expect(args2[start...].starts(with: ["-C", "/tmp/p"] + LaunchSpec.codexQuestionFlags))
    // Claude и терминал без них
    let claude = LaunchSpec(projectName: "p", projectPath: "/tmp/p", agent: .claude, direct: true)
    #expect(!claude.arguments.contains(#"tui.notification_method="bel""#))
}
