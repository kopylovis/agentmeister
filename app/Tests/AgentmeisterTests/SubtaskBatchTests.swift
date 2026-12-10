import Foundation
import Testing
@testable import Agentmeister

private func item(_ id: String, _ running: Bool) -> SubtaskBatch.Item { .init(id: id, running: running) }

@Test func subtaskBatchSkipsAgentsFinishedBeforeIt() {
    var batch = SubtaskBatch()
    batch.update([item("old", false)])
    #expect(batch.isEmpty)
    batch.update([item("old", false), item("a", true)])
    #expect(batch.segments([item("old", false), item("a", true)]) == [.running])
}

@Test func subtaskBatchKeepsStartOrderAndMarksDone() {
    var batch = SubtaskBatch()
    batch.update([item("a", true)])
    batch.update([item("a", true), item("b", true)])
    let now = [item("a", false), item("b", true), item("c", true)]
    batch.update(now)
    #expect(batch.segments(now) == [.done, .running, .running])
    // пропавшая из списка подзадача считается законченной
    #expect(batch.segments([item("b", true)]) == [.done, .running, .done])
}

@Test func subtaskBatchHoldsFullRingThenHides() {
    var batch = SubtaskBatch()
    let start = Date()
    batch.update([item("a", true)], now: start)
    #expect(batch.hideAt == nil)
    batch.update([item("a", false)], now: start, hold: 10)
    #expect(batch.hideAt == start.addingTimeInterval(10))
    batch.expire(now: start.addingTimeInterval(5))
    #expect(!batch.isEmpty)
    batch.expire(now: start.addingTimeInterval(10))
    #expect(batch.isEmpty)
    #expect(batch.hideAt == nil)
}

@Test func subtaskBatchNewRunCancelsHide() {
    var batch = SubtaskBatch()
    let start = Date()
    batch.update([item("a", true)], now: start)
    batch.update([item("a", false)], now: start)
    batch.update([item("a", false), item("b", true)], now: start.addingTimeInterval(3))
    #expect(batch.hideAt == nil)
    #expect(batch.segments([item("a", false), item("b", true)]) == [.done, .running])
}

@Test func subtaskBatchShowsAtMostLimitSegments() {
    var batch = SubtaskBatch()
    let live = (0..<12).map { item("a\($0)", true) }
    batch.update(live)
    #expect(batch.segments(live).count == SubtaskBatch.limit)
}

@Test func subtaskBatchMarksFailedCommands() {
    var batch = SubtaskBatch()
    batch.update([item("a", true), item("b", true)])
    let now = [SubtaskBatch.Item(id: "a", running: false, failed: true), item("b", false)]
    #expect(batch.segments(now) == [.failed, .done])
}
