import AppKit
import Foundation
import Testing
@testable import Agentmeister

/// Вкладка по просьбе агента: чья она, решает исполнитель host-run, а не id из самой просьбы.
@MainActor struct OpenRequestTests {
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)

    private func state() throws -> AppState {
        try FileManager.default.createDirectory(at: root.appendingPathComponent("app"), withIntermediateDirectories: true)
        var state = AppState()
        state.projectsDir = root.path
        state.proxy = try JSONDecoder().decode(AppState.Proxy.self, from: Data("""
        {"configured": true, "defaultRoute": "proxy", "subscriptions": [{"name": "main"}, {"name": "work"}]}
        """.utf8))
        return state
    }

    private func tab(_ agent: LaunchSpec.Agent = .claude, strict: Bool = false, subscription: String? = nil) -> TerminalTab {
        var spec = LaunchSpec(projectName: "p", projectPath: "/tmp", agent: agent, subscription: subscription, demoScreen: "/dev/null")
        spec.strict = strict
        return TerminalTab(spec: spec)
    }

    /// Просьба, в которой сессия назвала себя вкладкой from. Возвращает открытую вкладку.
    private func open(_ tabs: [TerminalTab], from: TerminalTab, asker: [String: Any]? = nil, vouched: Bool = true, more: [String: Any] = [:]) throws -> LaunchSpec? {
        let workspace = Workspace(files: TabFiles(folder: root), routes: SessionRoutes(url: nil))
        workspace.tabs = tabs
        defer {
            workspace.tabs.forEach { $0.terminate() }
            try? FileManager.default.removeItem(at: root)
        }
        var request: [String: Any] = ["path": root.appendingPathComponent("app").path, "from": from.id.uuidString.lowercased(),
                                      "prompt": "сделай", "at": Date().timeIntervalSince1970]
        request["asker"] = asker
        request.merge(more) { $1 }
        let result = workspace.openRequest(try JSONSerialization.data(withJSONObject: request), vouched: vouched, state: try state()) { _ in }
        guard case .success(let opened)? = result else { return nil }
        return opened.spec
    }

    /// Строгая сессия назвала id соседней нестрогой вкладки.
    @Test func borrowedTabIdDoesNotLoosenTheNewTab() throws {
        _ = NSApplication.shared
        let strict = tab(strict: true, subscription: "work"), loose = tab()
        let spec = try #require(try open([loose, strict], from: loose, asker: ["pid": Int(strict.shellPid), "strict": true]))
        #expect(spec.strictSandbox && spec.subscription == "work" && spec.firstPrompt == "сделай")
        // процесс отвязался от вкладки: исполнитель его сессии не нашел
        let (one, two) = (tab(strict: true), tab())
        #expect(try open([two, one], from: two, asker: ["pid": 1, "strict": true])?.strictSandbox == true)
    }

    @Test func ordinarySessionOpensAnOrdinaryTabNextToAStrictOne() throws {
        _ = NSApplication.shared
        let strict = tab(strict: true), loose = tab(subscription: "main")
        let spec = try #require(try open([strict, loose], from: loose, asker: ["pid": Int(loose.shellPid), "strict": false]))
        #expect(!spec.strict && spec.subscription == "main")
    }

    /// Просящая вкладка не спит только до сброса лимита: в новой это не должно стать «не спать» насовсем.
    @Test func awakeUntilComesWithItsTime() throws {
        _ = NSApplication.shared
        let until = Date().addingTimeInterval(3600)
        for (more, awake, expected) in [(["inherit": true], true, until), (["inherit": true, "awake": true], true, nil), ([:], false, nil)] as [([String: Any], Bool, Date?)] {
            let from = tab()
            from.keepAwake(until: until)
            let spec = try #require(try open([from], from: from, more: more))
            #expect(spec.awake == awake && spec.awakeUntil == expected, "\(more)")
        }
    }

    /// Просьба файлом из открытой папки: прежний agentmeister в идущей сессии, Codex или Ori Code. asker в ней не читается.
    @Test func requestNobodyVouchedForIsStrictWhileAStrictTabIsOpen() throws {
        _ = NSApplication.shared
        let strict = tab(strict: true), loose = tab()
        #expect(try open([strict, loose], from: loose, asker: ["pid": Int(loose.shellPid), "strict": false], vouched: false)?.strictSandbox == true)
        // строгих вкладок Claude нет, а у Codex строгость ничего не значит
        let (codex, other) = (tab(.codex, strict: true), tab())
        #expect(try open([codex, other], from: other, vouched: false)?.strict == false)
        let (stopped, last) = (tab(strict: true), tab())
        stopped.processTerminated(source: stopped.view, exitCode: 0)
        #expect(try open([stopped, last], from: last, vouched: false)?.strict == false)
    }
}
