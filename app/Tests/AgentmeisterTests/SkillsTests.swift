import Foundation
import Testing
@testable import Agentmeister

/// Ответ agentmeister app-state skills читается, и каждый скилл попадает ровно в одну группу раздела.
@Test func skillsFallIntoOneGroupEach() throws {
    let place = #"{"path": "/a", "real": "/b", "link": true, "broken": false}"#
    let json = """
    {"skills": [
      {"name": "shared", "state": "ok", "problems": [], "weight": 9, "agents": {"claude": \(place), "codex": \(place)}},
      {"name": "copied", "state": "copies", "problems": [], "weight": 9, "agents": {"claude": \(place), "codex": \(place)}},
      {"name": "drifted", "state": "differs", "differs": ["SKILL.md"], "newer": "codex", "problems": [], "weight": 9,
       "agents": {"claude": \(place), "codex": \(place)}},
      {"name": "mine", "state": "single", "description": "x", "problems": [], "weight": 9, "agents": {"claude": \(place)}},
      {"name": "stale", "state": "single", "problems": ["нет mnrh deps"], "weight": 9, "agents": {"codex": \(place)}},
      {"name": "gone", "state": "broken", "problems": ["x"], "weight": 9,
       "agents": {"codex": {"path": "/a", "real": "/b", "link": true, "broken": true}}}],
     "rules": {"claude": {"path": "/r", "real": "/r", "bytes": 100}}, "load": {"claude": 5, "codex": 6}, "shared": false}
    """
    let data = try JSONDecoder().decode(SkillsData.self, from: Data(json.utf8))
    #expect(data.group(.attention).map(\.name) == ["drifted", "stale", "gone"])
    #expect(data.group(.shared).map(\.name) == ["shared", "copied"])
    #expect(data.group(.claude).map(\.name) == ["mine"])
    #expect(data.group(.codex).isEmpty)
    #expect(SkillsData.Group.allCases.flatMap { data.group($0) }.count == data.skills.count)
}
