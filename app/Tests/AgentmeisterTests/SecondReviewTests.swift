import Foundation
import Testing
@testable import Agentmeister

/// Проверка вторым агентом: с какими флагами она идет и куда встают ее замечания. Агента тесты не запускают.
struct SecondReviewTests {
    private let wide = """
    @@ -1,9 +1,9 @@
     one
     two
     three
     four
     five
    -six
    +SIX
     seven
     eight
     nine
    """
    private let narrow = """
    @@ -3,7 +3,7 @@
     three
     four
     five
    -six
    +SIX
     seven
     eight
     nine
    """

    private func notes(_ findings: [ReviewReport.Finding], now: String? = nil, source: [String] = []) -> [DiffNote] {
        Reviews.notes(findings, agent: .codex, before: ["a.txt": DiffParser.parse(wide)], now: { _ in DiffParser.parse(now ?? narrow) },
                      source: { _ in source })
    }

    @Test func routeIsAlwaysNamed() {
        func args(_ agent: LaunchSpec.Agent, _ direct: Bool, _ sub: String?, _ strict: Bool) -> [String] {
            Array(ReviewPlan(agent: agent, model: agent == .claude ? "opus" : nil, direct: direct, subscription: sub, strict: strict)
                .arguments("/p").dropFirst(5))
        }
        #expect(ReviewPlan(agent: .claude, direct: true, strict: false).arguments("/p") == ["review", "/p", "--agent", "claude", "--json", "--direct"])
        #expect(args(.claude, false, nil, true) == ["--model", "opus", "--proxy", "--strict"])
        #expect(args(.claude, false, "kz", false) == ["--model", "opus", "--via", "kz", "--no-strict"])
        // строгий режим есть только у Claude Code, а у прямой проверки его нет вовсе
        #expect(args(.codex, false, "kz", true) == ["--via", "kz"])
        #expect(args(.claude, true, "kz", true) == ["--model", "opus", "--direct"])
    }

    /// Проверка не слабее вкладки: у вкладки Codex своего строгого режима нет, и Claude Code берет его из настройки.
    @MainActor @Test func strictnessComesFromTheTabOrTheSetting() {
        func way(_ tab: LaunchSpec.Agent, _ on: Bool, always: Bool, direct: Bool = false, reviewer: LaunchSpec.Agent = .claude) -> ReviewSheet.Way {
            var spec = LaunchSpec(projectName: "", projectPath: "/p", agent: tab, direct: direct, subscription: nil)
            spec.strict = on
            return ReviewSheet.Way(spec, for: reviewer, always: always)
        }
        func strict(_ tab: LaunchSpec.Agent, _ on: Bool, always: Bool, direct: Bool = false, reviewer: LaunchSpec.Agent = .claude) -> Bool {
            way(tab, on, always: always, direct: direct, reviewer: reviewer).strict
        }
        #expect(strict(.claude, true, always: false) && !strict(.claude, false, always: true))
        #expect(strict(.codex, false, always: true) && !strict(.codex, false, always: false))
        // у прямого маршрута и у проверки Codex его нет, и два одинаковых маршрута не стоят в выборе дважды
        #expect(!strict(.claude, true, always: true, direct: true) && !strict(.claude, true, always: true, reviewer: .codex))
        // выбрали строгий proxy для Claude Code и сменили проверяющего на Codex: маршрут прежний, а не прямой первой вкладки
        let ways = [way(.claude, false, always: false, direct: true, reviewer: .codex), way(.claude, true, always: false, reviewer: .codex)]
        #expect(ReviewSheet.Way.pick(way(.claude, true, always: false), ways)?.direct == false && ReviewSheet.Way.pick(nil, ways)?.direct == true)
    }

    @Test func findingsStandOnTheirLines() {
        let found = notes([.init(file: "a.txt", line: 6, end: 7, text: "x"), .init(file: "a.txt", old: 6, text: "y")])
        #expect(found[0].code == ["+SIX", " seven"] && found[0].new == 6 && found[0].outside == false)
        #expect(found[1].code == ["-six"] && found[1].old == 6)
        #expect(found.allSatisfy { $0.reviewer == .codex && !$0.sent })
    }

    @Test func lineNextToTheChangeKeepsItsCode() {
        // проверяющий видит больше строк вокруг правки, чем окно
        let near = notes([.init(file: "a.txt", line: 1, text: "x")])[0]
        #expect(near.code == [" one"] && near.outside == true)
        let far = notes([.init(file: "a.txt", line: 40, end: 41, text: "x")], source: (1...41).map { "line \($0)" })[0]
        #expect(far.code == [" line 40", " line 41"] && far.outside == true && DiffNotes.title(far, L("en")) == "Lines 40-41")
        // такой строки в файле нет: остается номер
        let gone = notes([.init(file: "a.txt", line: 90, text: "x")])[0]
        #expect(gone.code.isEmpty && DiffNotes.title(gone, L("ru")) == "Строка 90" && !gone.wholeFile)
        let whole = notes([.init(file: "a.txt", text: "x")])[0]
        #expect(whole.wholeFile && DiffNotes.title(whole, L("en")) == "The whole file")
    }

    @Test func messageNamesTheReviewer() {
        let text = DiffNotes.message(notes([.init(file: "a.txt", line: 6, text: "wrong"), .init(file: "a.txt", text: "add a test")]), L("en"))
        #expect(text.contains("1. a.txt, line 6 (note by Codex)\n```\nSIX\n```\nwrong"))
        #expect(text.hasSuffix("2. a.txt, the whole file (note by Codex)\nadd a test"))
    }

    @MainActor @Test func sentNoteOutsideTheDiffStays() {
        let store = DiffNoteStore(url: nil)
        store.add(notes([.init(file: "a.txt", line: 1, text: "x"), .init(file: "a.txt", text: "y"), .init(file: "a.txt", line: 6, text: "z")]), to: "/p")
        store.markSent(Set(store.list("/p").map(\.id)), in: "/p")
        store.dropSettled("/p", files: ["a.txt"], diffs: ["a.txt": DiffParser.parse("@@ -1,1 +1,1 @@\n-a\n+b")])
        #expect(store.list("/p").map(\.text) == ["x", "y"])
        store.dropSettled("/p", files: [], diffs: [:])
        #expect(store.list("/p").isEmpty)
    }

    @Test func notesOfTheOldFormatStillOpen() throws {
        let old = #"{"id":"5A1F8A8E-0B0E-4B52-9E0C-0B6B3C1E7D11","file":"a","new":1,"code":["+x"],"before":[],"after":[],"text":"t","sent":false,"created":1}"#
        let note = try JSONDecoder().decode(DiffNote.self, from: Data(old.utf8))
        #expect(note.review == nil && note.outside == nil && note.reviewer == nil)
    }

    @MainActor @Test func answerBecomesNotesAndFailureIsShown() async throws {
        let reviews = Reviews(), store = DiffNoteStore(url: nil), plan = ReviewPlan(agent: .claude, direct: true, strict: false)
        let root = NSTemporaryDirectory() + "no-such-repo-\(UUID())"
        await reviews.start(plan, root: root, store: store, l: L("en"), ask: { args, _ in
            args.contains("--direct") ? ReviewReport(findings: [.init(file: "a.txt", text: "x")]) : nil
        })?.value
        #expect(reviews.runs[root]?.phase == .done(1) && store.list(root).map(\.text) == ["x"])
        await reviews.start(plan, root: root, store: store, l: L("en"), ask: { _, _ in ReviewReport(error: "limit") })?.value
        #expect(reviews.runs[root]?.phase == .failed("limit") && store.list(root).count == 1)
        // ответ без списка не выдаем за чистую проверку
        await reviews.start(plan, root: root, store: store, l: L("en"), ask: { _, _ in ReviewReport(files: 3) })?.value
        guard case .failed = reviews.runs[root]?.phase else { Issue.record("\(String(describing: reviews.runs[root]))"); return }
        reviews.forget(root)
        #expect(reviews.runs[root] == nil)
    }

    @MainActor @Test func stoppedReviewLeavesNothing() async {
        let reviews = Reviews(), store = DiffNoteStore(url: nil), plan = ReviewPlan(agent: .codex, direct: true, strict: false)
        let gate = DispatchSemaphore(value: 0)
        let task = reviews.start(plan, root: "/none", store: store, l: L("en"), ask: { _, handle in
            gate.wait()
            return handle?.isCancelled == true ? ReviewReport(findings: [.init(file: "a.txt", text: "late")]) : nil
        })
        #expect(reviews.running("/none"))
        #expect(reviews.start(plan, root: "/none", store: store, l: L("en"), ask: { _, _ in nil }) == nil)
        reviews.stop("/none")
        gate.signal()
        await task?.value
        #expect(reviews.runs["/none"] == nil && store.list("/none").isEmpty)
    }
}
