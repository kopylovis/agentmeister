import Foundation
import Testing
@testable import Agentmeister

struct WorktreesTests {
    private let l = L("en")

    private func tree(_ change: (inout Worktree) -> Void = { _ in }) -> Worktree {
        var tree = Worktree(path: "/work/app-fix", branch: "fix", base: "main", unmerged: 0, lost: 0, dirty: 0)
        change(&tree)
        return tree
    }

    @Test func listFromTheCommandIsRead() throws {
        let json = """
        {"root": "/work/app", "worktrees": [
          {"path": "/work/old", "branch": "old", "head": "1a2b3c4d", "main": false, "keep": false, "dirty": null, "lost": null, "changed": 5, "locked": null, "later": 1},
          {"path": "/work/new", "branch": null, "head": "1a2b3c4d", "main": false, "keep": true, "dirty": 2, "lost": 0, "changed": 9, "locked": ""},
          {"path": "/work/app", "branch": "main", "main": true, "keep": false, "dirty": 0, "size": 10, "build": [{"path": "dist", "size": 4}]}]}
        """
        let list = try JSONDecoder().decode(WorktreeList.self, from: Data(json.utf8))
        #expect(list.ordered.map(\.path) == ["/work/app", "/work/new", "/work/old"])
        #expect(list.ordered[0].buildSize == 4 && list.ordered[1].keep && list.ordered[1].locked == "" && list.ordered[2].dirty == nil)
        // agentmeister старше приложения отвечает на --all обычным текстом
        #expect((try? JSONDecoder().decode(WorktreeList.self, from: Data("Параллельных задач нет.".utf8))) == nil)
        #expect((try? JSONDecoder().decode(WorktreeList.self, from: Data(#"{"error": "x"}"#.utf8))) == nil)
    }

    @Test func removalIsRefusedWhileSomethingIsAtStake() {
        #expect(tree().refusal(removing: true, tabs: [], l) == nil)
        #expect(tree { $0.main = true }.refusal(removing: true, tabs: [], l) != nil)
        #expect(tree { $0.main = true }.refusal(removing: false, tabs: [], l) == nil)
        for removing in [true, false] {
            #expect(tree().refusal(removing: removing, tabs: ["Codex tab"], l)?.contains("Codex tab") == true)
            #expect(tree { $0.sessions = ["Fix"] }.refusal(removing: removing, tabs: [], l)?.contains("Fix") == true)
            #expect(tree { $0.keep = true }.refusal(removing: removing, tabs: [], l) != nil)
            #expect(tree { $0.foreign = true }.refusal(removing: removing, tabs: [], l) != nil)
            #expect(tree { $0.offline = true; $0.missing = true }.refusal(removing: removing, tabs: [], l) != nil)
        }
        let locked = tree { $0.locked = "agent 5" }.refusal(removing: true, tabs: [], l)
        #expect(locked?.contains("agent 5") == true && locked?.hasSuffix("git worktree unlock '/work/app-fix'") == true)
        #expect((tree { $0.locked = String(repeating: "x", count: 5000) }.refusal(removing: true, tabs: [], l)?.count ?? 0) < 200)
        // от папки, которой уже нет, осталась только запись
        #expect(tree { $0.missing = true }.refusal(removing: true, tabs: [], l) == nil)
    }

    @Test func questionNamesWhatIsLostAndTheCommandCarriesIt() {
        let clean = tree().removeQuestion(l)
        #expect(clean.destructive && clean.text.contains("Nothing in it is uncommitted") && clean.text.contains("The branch fix stays"))
        let work = tree { $0.dirty = 3; $0.unmerged = 2 }
        #expect(work.removeQuestion(l).text.contains("uncommitted files: 3") && work.removeQuestion(l).text.contains("2 commits not in main"))
        #expect(work.removeArgs("/work/app") == ["parallel", "remove", "/work/app-fix", "-p", "/work/app", "--force", "--seen", "3,0"])
        let unknown = tree { $0.dirty = nil; $0.lost = nil; $0.submodules = true }
        #expect(unknown.removeArgs("/work/app").last == "?,?")
        #expect(unknown.removeQuestion(l).text.contains("didn't say how many") && unknown.removeQuestion(l).text.contains("submodules"))
        #expect(tree { $0.branch = nil; $0.lost = 4 }.removeQuestion(l).text.contains("commits in no branch: 4"))
        #expect(tree { $0.task = true }.removeQuestion(l).text.contains("is deleted too"))
        #expect(tree { $0.missing = true }.removeQuestion(l).text.contains("only git's record"))
        let build = tree { $0.build = [.init(path: "dist", size: 10), .init(path: "node_modules", size: 9000)] }
        #expect(build.cleanQuestion(l).text.contains("node_modules") && build.cleanArgs("/work/app").contains("-y"))
    }

    @Test func unknownStateIsNotShownAsClean() {
        #expect(tree { $0.dirty = nil }.facts(l).contains("uncommitted\u{00A0}unknown"))
        #expect(tree { $0.dirty = 2; $0.unmerged = 1 }.facts(l) == "2 uncommitted · 1 commit not in main".replacingOccurrences(of: " ", with: "\u{00A0}").replacingOccurrences(of: "\u{00A0}·\u{00A0}", with: " · "))
        #expect(tree { $0.missing = true; $0.dirty = 0 }.facts(l) == "the folder is gone")
        #expect(tree { $0.missing = true; $0.branch = nil; $0.lost = 2 }.removeQuestion(l).text.contains("in no branch: 2"))
    }

    @Test func aCopyHoldsOnlyItsOwnFolders() {
        #expect(tree().holds("/work/app-fix") && tree().holds("/work/app-fix/src") && !tree().holds("/work/app-fix-2"))
        #expect(tree().holds("/Work/App-Fix/src"))
    }
}
