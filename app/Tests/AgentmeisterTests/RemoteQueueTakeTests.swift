import Testing
@testable import Agentmeister

@Test func queuedMessageIsTakenOnlyWhenThePromptIsEmpty() {
    let clear = RemoteQueueTake.Act.press(RemoteInput.clearLine)
    var q = RemoteQueueTake()
    #expect(q.next(draft: nil, selecting: false) == .wait)
    #expect(q.next(draft: nil, selecting: true) == .press("\r"))
    #expect(q.next(draft: nil, selecting: true) == .wait)  // Enter один раз
    #expect(q.next(draft: "раз\nдва", selecting: false) == clear)
    // стирается по строке, пока в поле что-то есть
    #expect(q.next(draft: "раз\nдва", selecting: false) == .wait)
    #expect(q.next(draft: "раз", selecting: false) == clear)
    #expect(q.next(draft: nil, selecting: false) == .wait)
    #expect(q.next(draft: "р", selecting: false) == clear)  // пустой кадр был посреди перерисовки
    #expect(q.next(draft: nil, selecting: false) == .wait)
    #expect(q.next(draft: nil, selecting: false) == .taken("раз\nдва"))
}

@Test func queuedMessageThatStaysInThePromptIsNotTaken() {
    var q = RemoteQueueTake(), last = RemoteQueueTake.Act.wait, n = 0
    while n < 100 {
        last = q.next(draft: "тест", selecting: false)
        n += 1
        if case .failed = last { break }
    }
    #expect(last == .failed(.draft) && n == 42)
    var none = RemoteQueueTake()
    for _ in 0..<25 { #expect(none.next(draft: nil, selecting: false) == .wait) }
    #expect(none.next(draft: nil, selecting: false) == .failed(.gone))
}
