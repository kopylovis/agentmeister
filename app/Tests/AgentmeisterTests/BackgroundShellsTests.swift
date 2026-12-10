import Foundation
import Testing
@testable import Agentmeister

private func call(_ id: String, _ description: String, background: Bool, at time: String) -> String {
    let input: [String: Any] = background ? ["command": "sleep 9", "description": description, "run_in_background": true]
                                          : ["command": "sleep 9", "description": description]
    return line(["timestamp": time, "message": ["role": "assistant", "content": [
        ["type": "tool_use", "id": id, "name": "Bash", "input": input]]]])
}

private func result(_ id: String, _ text: String) -> String {
    line(["timestamp": "2026-12-10T19:20:32.077Z", "message": ["role": "user", "content": [
        ["type": "tool_result", "tool_use_id": id, "content": text]]]])
}

private func line(_ object: [String: Any]) -> String {
    String(decoding: try! JSONSerialization.data(withJSONObject: object), as: UTF8.self)
}

@Test func commandsMovedToTheBackgroundAreListedWithTheirCallTime() throws {
    let output = "Output is being written to: /tmp/tasks/X.output. You will be notified when it completes."
    let transcript = [
        call("a", "explicit", background: true, at: "2026-12-10T19:00:00.000Z"),
        result("a", "Command running in background with ID: b1. " + output.replacingOccurrences(of: "X", with: "b1")),
        call("b", "timed out", background: false, at: "2026-12-10T19:18:31.594Z"),
        result("b", "Command did not complete within its 120s timeout and was moved to the background (ID: b2). "
               + output.replacingOccurrences(of: "X", with: "b2")),
        call("c", "long", background: false, at: "2026-12-10T19:19:00.000Z"),
        result("c", "partial output\nCommand was moved to the background (ID: b3) after running for 180s. " + output),
        call("d", "finished", background: false, at: "2026-12-10T19:19:30.000Z"),
        result("d", "done"),
    ].joined(separator: "\n")
    let shells = BackgroundShells.parse(transcript: Data(transcript.utf8))
    #expect(shells.map(\.id) == ["b3", "b2", "b1"])
    let moved = try #require(shells.first { $0.id == "b2" })
    #expect(moved.description == "timed out")
    #expect(moved.output == "/tmp/tasks/b2.output")
    #expect(moved.status == nil)
    #expect(moved.started == ISO8601DateFormatter.withFraction.date(from: "2026-12-10T19:18:31.594Z"))
}

private extension ISO8601DateFormatter {
    static let withFraction: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
}
