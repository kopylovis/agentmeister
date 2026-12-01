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
