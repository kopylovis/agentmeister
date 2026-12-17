import AppKit
import Testing
@testable import Agentmeister

@MainActor
@Test func codexTransferCancelAndStaleTabNeverLaunchClaude() {
    _ = NSApplication.shared
    let workspace = Workspace()
    let source = LaunchSpec(projectName: "test", projectPath: "/tmp", agent: .codex, direct: true,
                            resumeId: "thread", demoScreen: "/dev/null")
    let tab = TerminalTab(spec: source)
    defer { tab.terminate() }
    workspace.tabs = [tab]
    workspace.selected = tab.id
    var prompts = 0
    workspace.moveToClaude(tab, state: AppState()) { alert in
        prompts += 1
        alert.layout()
        #expect(alert.alertStyle == .warning)
        #expect(alert.buttons.first?.title == "Cancel")
        #expect(alert.buttons.first?.keyEquivalent == "\u{1b}")
        #expect(alert.buttons.last?.keyEquivalent == "")
        #expect(alert.informativeText.contains("Codex tab"))
        #expect(alert.informativeText.contains("without sandbox-exec"))
        #expect(alert.informativeText.contains("/tmp"))
        return .alertFirstButtonReturn
    }
    workspace.moveToClaude(tab, state: AppState()) { _ in
        prompts += 1
        tab.sessionId = "different"
        return .alertSecondButtonReturn
    }
    tab.sessionId = nil
    workspace.moveToClaude(tab, state: AppState()) { _ in
        prompts += 1
        return .cancel
    }
    #expect(prompts == 2)
    #expect(workspace.tabs.count == 1 && workspace.current === tab)
}

@MainActor
@Test func codexTransferConfirmsExactClaudeRouteAndFolder() throws {
    _ = NSApplication.shared
    var state = AppState()
    state.lang = "ru"
    let folder = "/tmp/Проект 1"
    let spec = LaunchSpec(projectName: "test", projectPath: folder, subscription: "work", strict: false)
    let approved = try #require(CodexTransfer.tab.confirmed(spec, sessionID: "thread", state: state) { alert in
        #expect(alert.informativeText.contains(folder))
        #expect(alert.informativeText.contains("маршрут этой вкладки Codex"))
        #expect(alert.informativeText.contains("proxy work"))
        #expect(alert.informativeText.contains("SSH"))
        #expect(alert.buttons.last?.title == "Передать в Claude Code")
        return .alertSecondButtonReturn
    })
    #expect(approved.firstPrompt == "/import-codex thread")
    #expect(approved.arguments.starts(with: [folder, "-n", "--proxy=work", "--no-strict"]))
    #expect(spec.firstPrompt.isEmpty)
}

@MainActor
@Test func codexTransferLibraryDistinguishesCascadeAndRoutePicker() throws {
    _ = NSApplication.shared
    var state = AppState()
    let json = #"{"configured":true,"current":"work","subscriptions":[{"name":"work","exit":"GE"},{"name":"other"}]}"#
    state.proxy = try JSONDecoder().decode(AppState.Proxy.self, from: Data(json.utf8))
    let spec = LaunchSpec(projectName: "test", projectPath: "/tmp", strict: true)
    let approved = try #require(CodexTransfer.library.confirmed(spec, sessionID: "thread", state: state) { alert in
        #expect(alert.informativeText.contains("default route"))
        #expect(alert.informativeText.contains("cascade (currently proxy work GE)"))
        #expect(alert.informativeText.contains("strict mode is on"))
        return .alertSecondButtonReturn
    })
    #expect(approved.arguments.starts(with: ["/tmp", "-n", "-x", "--strict"]))
    let cancelled = CodexTransfer.chooseRoute.confirmed(spec, sessionID: "thread", state: state) { alert in
        #expect(alert.buttons.last?.title == "Choose Route…")
        #expect(!alert.informativeText.contains("cascade"))
        return .cancel
    }
    #expect(cancelled == nil)
}
