import Foundation
import Testing
@testable import Agentmeister

/// Приложение и CLI отвечают на одни и те же просьбы одинаково: примеры общие, tests/fixtures/launch_policy.json.
@Test func openFlagsMatchTheSharedPolicy() throws {
    struct Cases: Decodable {
        struct Case: Decodable {
            let flags: [String]
            let ok: Bool
            /// Ответ приложения, если он другой.
            var app: Bool?
        }

        let openFlags: [Case]
    }
    var root = URL(fileURLWithPath: #filePath)
    for _ in 0..<4 { root.deleteLastPathComponent() }
    let data = try Data(contentsOf: root.appendingPathComponent("tests/fixtures/launch_policy.json"))
    let cases = try JSONDecoder().decode(Cases.self, from: data).openFlags
    #expect(cases.count > 20)
    for one in cases {
        #expect((OpenFlags.refused(one.flags) == nil) == (one.app ?? one.ok), "\(one.flags)")
    }
}
