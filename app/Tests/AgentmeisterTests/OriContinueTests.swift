import Foundation
import Testing
@testable import Agentmeister

extension OriDefaults {
@MainActor @Test func continueTheLastOriSessionOfTheProject() {
    func ori(_ id: String, _ cwd: String, _ mtime: Double) -> AppState.Session {
        AppState.Session(id: id, cwd: cwd, title: id, branch: "", mtime: mtime, size: 0, running: false, cwdExists: true,
                         agent: "ori")
    }
    var state = AppState()
    let project = AppState.Project(name: "app", path: "/dev/app")
    #expect(state.lastOriSession(in: project) == nil)
    state.oriSessions = [ori("ses_amold", "/dev/app", 10), ori("ses_amsub", "/dev/app/web", 30), ori("ses_amother", "/dev/other", 50)]
    // сессия в подпапке проекта тоже его, чужой проект нет
    #expect(state.lastOriSession(in: project)?.id == "ses_amsub")
    #expect(state.lastOriSession(in: project)?.kind == .ori)
    // в общий список сессий Ori не попадает
    #expect(state.sessions(in: project, agent: .ori).isEmpty)
    let spec = LaunchSpec.resume(state.lastOriSession(in: project)!, project: project)
    #expect(spec.agent == .ori && spec.resumeId == "ses_amsub")
    withOriDefaults { #expect(spec.arguments.suffix(3) == ["--", "--session", "ses_amsub"]) }
}
}

@Test func oriSessionsDecodeFromAppState() throws {
    let json = #"{"id":"ses_am1","agent":"ori","cwd":"/w","title":"fix","branch":"","mtime":1,"size":0,"running":false,"cwdExists":true}"#
    let session = try JSONDecoder().decode(AppState.Session.self, from: Data(json.utf8))
    #expect(session.kind == .ori)
}

@Test func phoneOriModelIdsAreChecked() {
    #expect(Workspace.validOriModel("nvidia/nemotron-3-ultra-550b-a55b:free"))
    #expect(Workspace.validOriModel("~anthropic/claude-fable-latest"))
    #expect(!Workspace.validOriModel("x/y --theme ayu"))
    #expect(!Workspace.validOriModel("--model"))
    #expect(!Workspace.validOriModel(""))
}
