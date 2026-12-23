import Foundation
import Testing
@testable import Agentmeister

/// "Да, и больше не спрашивать": правило из файла запроса, его показ и подпись ответа (tests/test_remote_approve.py).
@MainActor
@Suite struct RemoteOfferTests {
    static let sid = "11111111-2222-3333-4444-555555555555"
    static let rid = "0123456789abcdef"
    let t = Date(timeIntervalSince1970: 1_765_500_000)

    func request(_ change: [String: Any] = [:]) -> [String: Any] {
        ["rid": Self.rid, "sid": Self.sid, "tool": "Bash", "text": "swift build", "note": "Сборка", "warning": "", "project": "app",
         "title": "Релиз", "agent": "", "cut": false, "at": t.timeIntervalSince1970,
         "offer": ["rules": ["Bash(swift build:*)", "Read(//private/tmp/**)"], "destinations": ["session", "localSettings"]]]
            .merging(change) { $1 }
    }

    func parse(_ change: [String: Any] = [:]) throws -> RemoteApproval {
        let data = try JSONSerialization.data(withJSONObject: request(change))
        return try #require(RemoteApproval.parse(data, name: Self.rid))
    }

    @Test func hashWithTheRuleMatchesTheHook() throws {
        let a = try parse()
        let offer = try #require(a.offer)
        #expect(offer.destinations == [.session, .project])
        #expect(a.hash3(offer, .session) == "0f55ca8b7e2befe5a8ccdec35ce724fde75b5c31f965952f3b96d74e720bdc51")
        #expect(a.hash3(offer, .project) != a.hash3(offer, .session))
        // телефону правило не уходит: он отвечает только да или нет
        #expect(a.json["offer"] == nil)
    }

    @Test func aRequestThatCannotCarryARuleKeepsYesAndNo() throws {
        func offer(_ rules: Any, _ places: Any = ["session"]) -> [String: Any] { ["offer": ["rules": rules, "destinations": places]] }
        for change: [String: Any] in [
            ["cut": true], ["warning": "ключи"], ["tool": "ExitPlanMode"], ["tool": "AskUserQuestion"], ["offer": "Bash"], ["offer": [String: Any]()],
            offer([String]()), offer([""]), offer([5]), offer(Array(repeating: "Bash(ls)", count: 6)), offer([String(repeating: "x", count: 301)]),
            offer(["Bash(ls\nrm:*)"]), offer(["Bash(\u{202E}ls)"]), offer(["Bash(ls\u{200B})"]), offer(["Bash(ls\u{A0}x)"]),
            offer(["Bash(ls)"], [String]()), offer(["Bash(ls)"], ["userSettings"]), offer(["Bash(ls)"], "session"),
        ] {
            #expect(try parse(change).offer == nil, "\(change)")
        }
        var old = request()
        old["offer"] = nil   // CLI старее
        #expect(try #require(RemoteApproval.parse(JSONSerialization.data(withJSONObject: old), name: Self.rid)).offer == nil)
        #expect(try parse(offer(["Bash(ls)"], ["localSettings", "userSettings"])).offer?.destinations == [.project])
    }

    @Test func theAnswerCarriesTheRuleOnlyWhenItWasChosen() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("am-offer-\(UUID().uuidString)").path
        defer { try? FileManager.default.removeItem(atPath: root) }
        let ap = RemoteApprovals()
        ap.requestsDir = root + "/req"
        ap.hostRunDir = root + "/host-run"
        ap.answersDir = root + "/ans"
        let now = t
        ap.now = { now }
        ap.tabFor = { _ in "TAB" }
        ap.hiddenTabs = { [] }
        try FileManager.default.createDirectory(atPath: ap.requestsDir, withIntermediateDirectories: true)
        func put(_ rid: String, _ change: [String: Any]) throws {
            try JSONSerialization.data(withJSONObject: request(change.merging(["rid": rid]) { $1 }))
                .write(to: URL(fileURLWithPath: ap.requestsDir + "/\(rid).json"))
        }
        func answer(_ rid: String) throws -> [String: Any] {
            try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: ap.answersDir + "/\(rid).json"))) as? [String: Any])
        }
        try put(Self.rid, [:])
        try put("aaaaaaaaaaaaaaaa", ["offer": ["rules": ["Read(//private/tmp/**)"], "destinations": ["session"]]])
        try put("bbbbbbbbbbbbbbbb", ["cut": true])
        #expect(ap.scan().added.count == 3)

        let a = try #require(ap.remoteApprovals().first { $0.rid == Self.rid })
        #expect(ap.allow(Self.rid, adding: .project))
        let yes = try answer(Self.rid)
        #expect(yes["decision"] as? String == "allow" && yes["hash2"] as? String == a.hash2)
        #expect(yes["hash3"] as? String == a.hash3(try #require(a.offer), .project))
        // простой ответ о правиле молчит
        #expect(ap.remoteAnswer(Self.rid, allow: true))
        #expect(try answer(Self.rid)["hash3"] == nil)
        // в проект Claude Code этого не предлагал, у обрезанного запроса правила нет
        #expect(!ap.allow("aaaaaaaaaaaaaaaa", adding: .project) && ap.allow("aaaaaaaaaaaaaaaa", adding: .session))
        #expect(!ap.allow("bbbbbbbbbbbbbbbb", adding: .session) && !ap.allow("cccccccccccccccc", adding: .session))
    }
}
