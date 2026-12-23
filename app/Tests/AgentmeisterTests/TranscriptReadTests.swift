import Foundation
import Testing
@testable import Agentmeister

@Test func transcriptBytesFindsOnlyUnescapedKeys() {
    let line = Data(#"{"type":"user","message":{"content":"say \"tool_result\" please"}}"#.utf8)
    #expect(TranscriptBytes.contains(line, "\"user\""))
    // в тексте сообщения кавычки экранированы, и ключом это не считается
    #expect(!TranscriptBytes.contains(line, "\"tool_result\""))
    #expect(!TranscriptBytes.contains(Data(), "\"user\""))
}

@Test func lastMatchWidensTheTailWhenTheEndHasNothing() throws {
    let path = NSTemporaryDirectory() + "agentmeister-tail-\(UUID().uuidString).jsonl"
    defer { try? FileManager.default.removeItem(atPath: path) }
    // нужная строка в начале, за ней 400 КБ строк без нее: первых 256 КБ хвоста не хватит
    var text = #"{"usage":42}"# + "\n"
    let filler = String(repeating: "x", count: 1000)
    for _ in 0..<400 { text += #"{"other":""# + filler + "\"}\n" }
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    let match = { (raw: Data) -> Int? in
        TranscriptBytes.contains(raw, "\"usage\"") ? (try? JSONSerialization.jsonObject(with: raw) as? [String: Int])?["usage"] : nil
    }
    #expect(SessionContext.lastMatch(in: path, limit: 8 << 20, match) == 42)
    // предел меньше файла: до начала не дочитываем
    #expect(SessionContext.lastMatch(in: path, limit: 300 << 10, match) == nil)
}

private func transcript(_ text: String, _ body: (String) throws -> Void) throws {
    let path = NSTemporaryDirectory() + "agentmeister-lines-\(UUID().uuidString).jsonl"
    defer { try? FileManager.default.removeItem(atPath: path) }
    try text.write(toFile: path, atomically: true, encoding: .utf8)
    try body(path)
}

@Test func linesAreReadWholeWhateverTheChunk() throws {
    let lines = (0..<200).map { String(repeating: "я", count: $0 * 7 % 90) + "\($0)" }
    try transcript(lines.joined(separator: "\n") + "\nнедописанная") { path in
        for chunk in [1, 7, 64, 4096, 1 << 20] {
            var got: [String] = []
            let end = TranscriptLines.read(path, from: 0, chunk: chunk) { got.append(String(decoding: $0, as: UTF8.self)) }
            #expect(got == lines)
            // место стоит на начале недописанной строки: дописанная дочитается отсюда
            #expect(end == TranscriptLines.size(path)! - UInt64("недописанная".utf8.count))
        }
    }
    #expect(TranscriptLines.read("/nonexistent", from: 5) { _ in } == 5)
}

@Test func oldPartOfABigTranscriptIsSkipped() throws {
    let iso = ISO8601DateFormatter()
    iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    let start = Date(timeIntervalSince1970: 1_700_000_000), filler = String(repeating: "x", count: 2000)
    // 6000 записей по минуте, около 12 МБ, часть без времени
    let text = (0..<6000).map { i in
        i % 5 == 0 ? "{\"n\":\(i),\"x\":\"\(filler)\"}" : "{\"n\":\(i),\"timestamp\":\"\(iso.string(from: start.addingTimeInterval(Double(i) * 60)))\",\"x\":\"\(filler)\"}"
    }.joined(separator: "\n") + "\n"
    try transcript(text) { path in
        let offset = TranscriptLines.offset(path, since: start.addingTimeInterval(5000 * 60))
        var numbers: [Int] = []
        _ = TranscriptLines.read(path, from: offset) { line in
            if let n = (try? JSONSerialization.jsonObject(with: line) as? [String: Any])?["n"] as? Int { numbers.append(n) }
        }
        // ничего нужного не пропущено, а почти все старое пропущено
        #expect(numbers.first.map { $0 <= 5000 && $0 > 4000 } == true)
        #expect(numbers.last == 5999 && numbers.count == 6000 - numbers[0])
        #expect(TranscriptLines.offset(path, since: start.addingTimeInterval(-60)) == 0)
    }
}

/// Продолжить можно только сессию с ответом: переписка из одного запроса или из /clear вкладке не поможет.
@Test func sessionIsAnsweredOnceTheAgentReplied() throws {
    func answered(_ lines: [String], codex: Bool = false) throws -> Bool {
        var out = false
        try transcript(lines.joined(separator: "\n") + "\n") { out = SessionContext.answered(path: $0, codex: codex) }
        return out
    }
    let ask = #"{"type":"user","message":{"role":"user","content":"в ответе будет \"assistant\""}}"#
    let reply = #"{"type":"assistant","message":{"role":"assistant","content":[{"type":"text","text":"ok"}]}}"#
    #expect(try !answered([]) && !answered([ask]))
    #expect(try !answered([#"{"type":"user","message":{"content":[{"role":"assistant"}]}}"#]))
    #expect(try answered([ask, reply]) && answered(["битая \"assistant\" строка", reply, ask]))
    let meta = #"{"type":"session_meta","payload":{"id":"t"}}"#
    let raw = #"{"type":"response_item","payload":{"type":"message","role":"assistant","content":[]}}"#
    let done = #"{"type":"event_msg","payload":{"type":"item_completed","item":{"type":"AgentMessage"}}}"#
    let mine = #"{"type":"response_item","payload":{"type":"message","role":"user","content":[]}}"#
    #expect(try !answered([meta, mine], codex: true) && answered([meta, raw], codex: true) && answered([meta, mine, done], codex: true))
    #expect(!SessionContext.answered(path: "/nonexistent", codex: false))
    // огромный файл без ответа не читается до конца
    try transcript(String(repeating: "x", count: 600 << 10) + "\n" + reply + "\n") {
        #expect(SessionContext.answered(path: $0, codex: false) && !SessionContext.answered(path: $0, codex: false, parts: 2))
    }
}

/// Ответ нашелся в первом куске: остальные сотни мегабайт не читаются.
@Test func readingStopsWhenThereIsEnough() throws {
    try transcript((0..<1000).map { "\($0)" }.joined(separator: "\n") + "\n") { path in
        var seen = 0
        _ = TranscriptLines.read(path, from: 0, chunk: 64, enough: { seen > 0 }) { _ in seen += 1 }
        #expect(seen > 0 && seen < 64)
    }
}
