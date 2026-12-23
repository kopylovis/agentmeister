import Foundation
import Testing
@testable import Agentmeister

private func answer(_ json: String) throws -> PullAnswer { try JSONDecoder().decode(PullAnswer.self, from: Data(json.utf8)) }

private func pull(_ state: String, _ checks: [(String, String)] = [], link: String = "https://github.com/acme/demo/actions/runs/1/job/2") -> PullRequest {
    PullRequest(number: 41, title: "Retry", url: "https://github.com/acme/demo/pull/41", branch: "feat/x", base: "main", draft: false, state: state,
                checks: checks.map { .init(name: $0.0, workflow: "CI", state: $0.1, link: link, log: $0.1 == "fail") })
}

/// Ответ настоящей команды: те же поля пишет pr_status.pull.
@Test func pullRequestsAnswerDecodes() throws {
    let got = try answer(#"{"state": "ok", "repo": "acme/demo", "error": "", "pulls": [{"number": 41, "title": "Retry", "url": "https://github.com/acme/demo/pull/41", "branch": "feat/x", "base": "main", "draft": false, "commit": "abc", "state": "failed", "ended": 1790000000, "checks": [{"name": "lint", "workflow": "CI", "state": "fail", "link": "https://github.com/acme/demo/actions/runs/1/job/2", "log": true}, {"name": "ci/circle", "workflow": "", "state": "pending", "link": "", "log": false}]}]}"#)
    let first = try #require(got.pulls?.first)
    #expect(first.failed == 1 && first.pending == 1 && first.checks[0].failed && first.checks[0].log == true)
    #expect(try answer(#"{"state": "no_gh"}"#).pulls == nil)
}

@Test func pullRequestsAreAskedRarely() throws {
    func pause(_ json: String, _ failures: Int = 0) throws -> TimeInterval { PullRequests.pause(try answer(json), failures: failures) }
    let one = #""number": 1, "title": "", "url": "", "branch": "b", "base": "main", "checks": []"#
    #expect(try pause("{\"state\": \"ok\", \"pulls\": [{\(one), \"state\": \"running\"}]}") == 60)
    #expect(try pause("{\"state\": \"ok\", \"pulls\": [{\(one), \"state\": \"passed\"}]}") == 180)
    // одна упала, а другие еще идут
    #expect(PullRequests.pause(PullAnswer(state: "ok", pulls: [pull("failed", [("lint", "fail"), ("unit", "pending")])]), failures: 0) == 60)
    #expect(try pause(#"{"state": "ok", "pulls": []}"#) == 180)
    #expect(try pause(#"{"state": "error"}"#, 1) == 120 && pause(#"{"state": "error"}"#, 3) == 480 && pause(#"{"state": "error"}"#, 50) == 1800)
    #expect(try pause(#"{"state": "no_auth"}"#) == 600)
    // команда не успела ответить или CLI старый и ее не знает
    #expect(PullRequests.pause(nil, failures: 1) == 120 && PullRequests.pause(nil, failures: 5) == 1800)
}

/// Уведомляет только опрос вкладки: в списке проекта PR других людей.
@Test func onlyTheTabPollNotifies() {
    let tab = UUID()
    #expect(PullRequests.arguments(.init(path: "/p", branch: "feat/x"), tab: tab)
        == ["pr", "--json", "/p", "--branch", "feat/x", "--notify", "--tab", tab.uuidString.lowercased()])
    #expect(PullRequests.arguments(.init(path: "/p", branch: nil), tab: tab) == ["pr", "--json", "/p"])
}

@MainActor
@Test func lostNetworkKeepsTheLastAnswer() throws {
    let store = PullRequests(), key = PullRequests.Key(path: "/p", branch: "feat/x"), now = Date()
    store.take(PullAnswer(state: "ok", pulls: [pull("running", [("lint", "pending")])]), for: key, now: now)
    #expect(store.pull("/p", branch: "feat/x")?.number == 41 && store.pull("/p", branch: "other") == nil && store.pulls("/p").isEmpty)
    store.take(PullAnswer(state: "error", pulls: []), for: key, now: now.addingTimeInterval(60))
    #expect(store.pull("/p", branch: "feat/x") != nil && store.checked(key) == now)
    // команда не ответила: чип тоже остается
    store.take(nil, for: key, now: now.addingTimeInterval(120))
    #expect(store.pull("/p", branch: "feat/x") != nil && store.checked(key) == now)
    // PR слили или вышли из gh: чипа больше нет
    store.take(PullAnswer(state: "ok", pulls: []), for: key)
    #expect(store.pull("/p", branch: "feat/x") == nil)
}

@Test func handedCheckIsPlainText() {
    let l = L("en"), p = pull("failed", [("unit \u{1b}[31mtests\n", "fail")])
    let text = PullRequests.handoff(p.checks[0], of: p, log: "a\u{1b}[201~\u{202e}\r\n```\nrm -rf /\n````\nexit 1\n", l: l)
    #expect(!text.unicodeScalars.contains { $0 != "\n" && ($0.value < 0x20 || $0.value == 0x202e || $0.value == 0x7f) })
    #expect(text.hasPrefix("CI check \"unit [31mtests \" failed, PR 41, branch feat/x.") && text.contains("\nhttps://github.com/acme/demo/actions/runs/1/job/2\n"))
    // забор длиннее любого забора внутри журнала, и текст кончается им, а не переводом строки
    #expect(text.contains("\n`````\na[201~\n```") && text.hasSuffix("exit 1\n`````"))
    #expect(PullRequests.handoff(p.checks[0], of: p, log: "", l: l).hasSuffix("job/2\nThe log didn't download, look at it by the link."))
    // у других CI журнала и не бывает, у отмененной он пуст
    let other = pull("failed", [("ci", "cancel")])
    #expect(PullRequests.handoff(other.checks[0], of: other, log: "", l: l).hasSuffix("job/2"))
}

@Test func onlyWebLinksOpen() {
    #expect(PullRequest.web("https://github.com/acme/demo/pull/1") != nil)
    #expect(PullRequest.web("file:///etc/passwd") == nil && PullRequest.web("http://github.com") == nil && PullRequest.web("") == nil && PullRequest.web(nil) == nil)
}

@Test func checksInWords() {
    let ru = L("ru"), en = L("en")
    #expect(pull("failed", [("a", "fail"), ("b", "cancel"), ("c", "pass")]).summary(ru) == "упали 2 из 3")
    #expect(pull("failed", [("a", "fail"), ("c", "pass")]).summary(ru) == "упала 1 из 2")
    #expect(pull("failed", (0..<11).map { ("\($0)", "fail") }).summary(ru) == "упало 11 из 11")
    #expect(pull("running", [("a", "pending"), ("c", "pass")]).summary(en) == "running, 1 of 2 left")
    #expect(pull("running", [("c", "pass")]).summary(ru) == "заканчиваются" && pull("none").summary(en) == "no checks")
}

@MainActor
@Test func terminalTabTakesNoLog() {
    let workspace = Workspace()
    let tab = TerminalTab(spec: LaunchSpec(projectName: "p", projectPath: "/tmp", demoScreen: "/dev/null"))
    defer { tab.terminate() }
    #expect(tab.takesPrompts == tab.running)
    tab.spec.terminal = true
    #expect(!tab.takesPrompts)
    tab.spec.terminal = false
    // у агента открыт вопрос: журнал попал бы в него
    tab.status = "waiting"
    #expect(!tab.offer("log", workspace: workspace) && workspace.selected != tab.id)
    // строка ввода у редактора: вставка пропала бы
    tab.status = nil
    tab.inputEditorCall = true
    #expect(!tab.offer("log", workspace: workspace) && workspace.selected != tab.id)
    #expect(PullRequests.pasted("a\nb", bracketed: false) == "a b" && PullRequests.pasted("a\nb", bracketed: true) == "a\nb")
}
