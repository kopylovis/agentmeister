import Foundation
import Testing
@testable import Agentmeister

private func session(_ id: String, _ cwd: String) -> AppState.Session {
    AppState.Session(id: id, cwd: cwd, title: id, branch: "", mtime: 0, size: 0, running: false, cwdExists: true)
}

@Test func projectContainsOnlyItsOwnSubfolders() {
    let project = AppState.Project(name: "app", path: "/dev/app")
    #expect(project.contains("/dev/app"))
    #expect(project.contains("/dev/app/src"))
    #expect(!project.contains("/dev/app2"))
    #expect(!project.contains("/dev"))
    let home = AppState.Project(name: "Home", path: NSHomeDirectory())
    #expect(home.contains(NSHomeDirectory()))
    #expect(!home.contains(NSHomeDirectory() + "/Developer"))
}

@Test func indexAnswersLikeTheFullScan() {
    var state = AppState()
    state.projects = [AppState.Project(name: "app", path: "/dev/app"), AppState.Project(name: "lib", path: "/dev/app/lib"),
                      AppState.Project(name: "web", path: "/dev/web")]
    state.sessions = [session("a", "/dev/app"), session("b", "/dev/app/lib/x"), session("c", "/dev/web"), session("d", "/tmp")]
    let scan = state
    state.buildIndex()
    for project in state.projects {
        #expect(state.sessions(in: project).map(\.id) == scan.sessions(in: project).map(\.id))
    }
    for path in ["/dev/app/lib/x", "/dev/app", "/dev/web", "/tmp", "/dev/app/other"] {
        #expect(state.project(containing: path)?.path == scan.project(containing: path)?.path)
    }
    #expect(state.project(containing: "/dev/app/lib/x")?.name == "lib")
    #expect(state.session(id: "c")?.cwd == "/dev/web")
    #expect(state.session(id: "zzz") == nil)
    // индекс в сравнении не участвует: тот же ответ app-state дает равное состояние, и Backend его не публикует
    var again = scan
    again.buildIndex()
    #expect(state == again)
    var changed = scan
    changed.sessions[0] = session("a", "/dev/web")
    changed.buildIndex()
    #expect(state != changed)
}
