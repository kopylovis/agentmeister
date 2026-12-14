import Foundation
import Testing
@testable import Agentmeister

@Test func highlightMarksJsonXmlAndAgentReferences() {
    let text = """
    Почему 2 запроса? Смотри @app/Api.kt и [Image #1]
    {"id": 1042, "ok": true, "name": "a: b", "list": [null, 2.5]}
    <activity android:name=".Main"/>
    ```json
    /review `make test`
    """
    let ns = text as NSString
    let found = InputHighlight.tokens(in: text).map { (ns.substring(with: $0.0), $0.1) }
    func kind(_ s: String) -> InputHighlight.Kind? { found.first { $0.0 == s }?.1 }
    #expect(kind("\"id\"") == .key)
    #expect(kind("\"a: b\"") == .string)
    #expect(kind("1042") == .literal)
    #expect(kind("true") == .literal)
    #expect(kind("null") == .literal)
    #expect(kind("2.5") == .literal)
    #expect(kind("<activity android:name=\".Main\"/>") == .tag)
    #expect(kind("@app/Api.kt") == .reference)
    #expect(kind("[Image #1]") == .reference)
    #expect(kind("/review") == .reference)
    #expect(kind("```json") == .code)
    #expect(kind("`make test`") == .code)
    // a number in prose and the quotes inside a tag stay as they are
    #expect(kind("2") == nil)
    #expect(kind("\".Main\"") == nil)
}

@Test func highlightModesPickTheirOwnRules() {
    func kinds(_ text: String, _ mode: InputHighlight.Mode) -> [String: InputHighlight.Kind] {
        let ns = text as NSString
        return Dictionary(InputHighlight.tokens(in: text, mode: mode).map { (ns.substring(with: $0.0), $0.1) },
                          uniquingKeysWith: { a, _ in a })
    }
    let md = kinds("# Заголовок\n- пункт **важно**\n> цитата\n[ссылка](http://x)", .markdown)
    #expect(md["# Заголовок"] == .heading)
    #expect(md["-"] == .list)
    #expect(md["**важно**"] == .emphasis)
    #expect(md["> цитата"] == .comment)
    #expect(md["[ссылка](http://x)"] == .key)
    let yaml = kinds("name: app # comment\nenabled: true\nitems:\n  - one", .yaml)
    #expect(yaml["name"] == .key)
    #expect(yaml["# comment"] == .comment)
    #expect(yaml["true"] == .literal)
    let sql = kinds("SELECT id FROM users WHERE name = 'a' -- note", .sql)
    #expect(sql["SELECT"] == .keyword)
    #expect(sql["'a'"] == .string)
    #expect(sql["-- note"] == .comment)
    #expect(InputHighlight.tokens(in: "{\"a\": 1}", mode: .plain).isEmpty)
}

@Test func markdownPreviewSplitsHeadingsListsCodeAndQuotes() {
    let blocks = MarkdownPreview.blocks("# Title\n\nText with **bold**.\n\n1. first\n2. second\n\n- dot\n\n> quote\n\n```\ncode\n```")
    #expect(blocks.map(\.kind) == [.heading(1), .paragraph, .item(1, depth: 0), .item(2, depth: 0), .item(nil, depth: 0), .quote, .code])
    #expect(String(blocks[1].content.characters) == "Text with bold.")
    #expect(String(blocks[6].content.characters) == "code")
}

@Test func previewShowsUnfencedJsonAndXmlAsCode() {
    let json = "{\n  \"id\": 1042,\n  \"roles\": [\"editor\"]\n}"
    let text = "Вот ответ:\n" + json + "\nи манифест\n<activity android:name=\".Main\"/>\n\n```\n{\"fenced\": true}\n```"
    let blocks = MarkdownPreview.blocks(text)
    #expect(blocks.map(\.kind) == [.paragraph, .code, .paragraph, .code, .code])
    #expect(String(blocks[1].content.characters) == json)
    #expect(String(blocks[3].content.characters) == "<activity android:name=\".Main\"/>")
    // the code keeps the field's colors
    #expect(blocks[1].content.runs.contains { $0.foregroundColor != nil })
}
