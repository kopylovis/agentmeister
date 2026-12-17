import Foundation
import Testing
@testable import Agentmeister

@Test func codexAnswersRoundTripAndSwitchBetweenQuestions() throws {
    let queue = ["• Queued follow-up inputs"]
    let hints = ["enter submit   ⌃] skip   ⇧→ main prompt   ⇧← next question"]
    let lines = queue + ["1 of 2", "Choose a color?", "› 1. Red", "2. Blue", "3. Other"] + hints
    let active = try #require(CodexInteraction.read(lines))
    #expect(RemoteInput.composerStart(lines, agent: "codex") == lines.count)
    #expect(!active.acceptsText)
    #expect(active.choice.options.map(\.key) == ["1", "2", "3", "shift-left", "shift-right", "ctrl-]"])
    #expect(RemoteChoice(wire: active.choice.json) == active.choice)
    #expect(CodexInteraction.read(queue + ["Choose a color?", "1. Red", "2. Blue", "› 3. Other"] + hints)?.acceptsText == true)
    #expect(CodexInteraction.read(queue + ["Choose a size?", "Type your answer"] + hints)?.acceptsText == true)
    #expect(CodexInteraction.read(["› show ⇧← to answer", "? for shortcuts"]) == nil)
    #expect(CodexInteraction.read(queue + ["? 1 question", "⇧← to answer", "› draft"])?.expanded == false)
}

@Test func codexPreviewChecksTheMessageProjectAndFile() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let files = CodexFiles(project: dir)
    let path = dir.appendingPathComponent("source.swift")
    try Data("func example() {}".utf8).write(to: path)
    func log(_ target: String, role: String = "assistant") throws -> Data {
        try JSONSerialization.data(withJSONObject: ["type": "response_item", "payload": ["role": role, "content": [
            ["type": "output_text", "text": "[code](\(target))"]]]])
    }
    var screen = RemoteScreen(lines: ["👋 код (source.swift:12) · фото (build/screenshots/test.png)"])
    files.annotate(&screen)
    let wire = RemoteScreen(wire: ["lines": screen.lines, "runs": screen.runs.map { $0.map(\.json) }])
    let links = RemoteLinks.all(wire.lines[0], wire.runs[0])
    #expect(links.count == 2)
    let link = try #require(links.first)
    #expect((wire.lines[0] as NSString).substring(with: link.range) == "source.swift")
    let token = link.url.absoluteString
    #expect(files.resolve("source.swift:12")?.path == path.path)
    #expect(files.preview(token, log: try log("source.swift"))?.data == Data("func example() {}".utf8))
    #expect(files.preview(token, log: try log(path.path + "#L12"))?.name == "source.swift")
    #expect(files.preview(token, log: try log("source.swift", role: "user")) == nil)
    #expect(files.preview(token, log: try log("https://example.com/source.swift")) == nil)
    #expect(files.token(dir.appendingPathComponent(".private/file.swift")) == nil)
    #expect(files.token(dir.deletingLastPathComponent().appendingPathComponent("test.png")) == nil)
    let symlink = dir.appendingPathComponent("link.swift")
    try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: path)
    #expect(CodexPreview.read(symlink, project: dir) == nil)
    // граница в 32 КБ попала внутрь русской буквы
    let long = dir.appendingPathComponent("long.md")
    try Data(("a" + String(repeating: "я", count: 20_000)).utf8).write(to: long)
    let shown = String(decoding: try #require(CodexPreview.read(long, project: dir)).data, as: UTF8.self)
    #expect(shown.hasSuffix("я\n…") && !shown.contains("\u{FFFD}"))
    #expect(CodexFiles.previewLink("file:///tmp/x") == nil)
}

@Test func codexPreviewSendsOnlyCompleteBoundedParts() {
    let file = CodexPreview(name: "test.jpg", data: Data(repeating: 1, count: 32770))
    #expect(file.part(-1) == nil)
    #expect(file.part(1) == nil)
    #expect(file.part(Int.max) == nil)
    #expect(file.part(32768)?["data"] as? String == "AQE=")
}
