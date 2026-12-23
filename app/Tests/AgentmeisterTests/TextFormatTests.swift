import Foundation
import Testing
@testable import Agentmeister

@Test func jsonKeepsKeyOrderNumbersAndStringsWhileReindenting() {
    let source = #"{"z":1.50,"a":{"b":[],"c":{}},"s":"a \"q\" {x}, [y]: z","n":null}"#
    #expect(TextFormat.json(source, pretty: true) == """
    {
      "z": 1.50,
      "a": {
        "b": [],
        "c": {}
      },
      "s": "a \\"q\\" {x}, [y]: z",
      "n": null
    }
    """)
    #expect(TextFormat.json(TextFormat.json(source, pretty: true)!, pretty: false) == source)
    #expect(TextFormat.json("{\"a\" 1}", pretty: true) == nil)
    #expect(TextFormat.json("просто текст", pretty: true) == nil)
}

@Test func theJsonBlockIsFoundAroundTheCursor() {
    let text = "Вот ответ сервера: {\"a\":1,\"b\":[1,2]}\nи еще\n{\n  \"c\": true\n}\nконец"
    let ns = text as NSString
    let inline = TextFormat.block(text, around: ns.range(of: "\"b\"").location, kind: .json)
    #expect(inline.map { ns.substring(with: $0) } == "{\"a\":1,\"b\":[1,2]}")
    let below = TextFormat.block(text, around: ns.range(of: "true").location, kind: .json)
    #expect(below.map { ns.substring(with: $0) } == "{\n  \"c\": true\n}")
    #expect(TextFormat.block(text, around: ns.range(of: "конец").location, kind: .json) == nil)
    #expect(TextFormat.block(text, around: ns.range(of: "и еще").location, kind: .json) == nil)
}

@Test func xmlFragmentsFromAManifestAreFormatted() {
    let manifest = #"<activity android:name=".Main" android:exported="true"/><activity android:name=".Settings"><intent-filter><action android:name="VIEW"/></intent-filter></activity>"#
    #expect(TextFormat.xml(manifest) == """
    <activity android:name=".Main" android:exported="true"/>
    <activity android:name=".Settings">
        <intent-filter>
            <action android:name="VIEW"/>
        </intent-filter>
    </activity>
    """)
    #expect(TextFormat.xml("<a><b></a>") == nil)
    let text = "Манифест:\n<application android:label=\"T\"><activity android:name=\".M\"/></application>\nвсё"
    let ns = text as NSString
    let block = TextFormat.block(text, around: ns.range(of: "activity").location, kind: .xml)
    #expect(block.map { ns.substring(with: $0) } == "<application android:label=\"T\"><activity android:name=\".M\"/></application>")
}

@Test func codeFencesGuessTheLanguageAndWrapTheParagraph() {
    #expect(TextFormat.fenced("{\"a\":1}") == "```json\n{\"a\":1}\n```")
    #expect(TextFormat.fenced("<a/>") == "```xml\n<a/>\n```")
    #expect(TextFormat.fenced("ls -la\n") == "```\nls -la\n```")
    let text = "Сделай так:\n\nnpm run build\nnpm test\n\nи все"
    let ns = text as NSString
    let r = TextFormat.fenceTarget(text, selection: NSRange(location: ns.range(of: "npm test").location, length: 0))
    #expect(r.map { ns.substring(with: $0) } == "npm run build\nnpm test")
}

/// Страница, где <meta>, <link>, <p> и <br> не закрыты: целым XML она не станет, и раньше это проверяли на каждой строке.
private func page(_ rows: Int) -> String {
    let head = "<!DOCTYPE html>\n<html>\n<head>\n<meta charset=\"utf-8\">\n<link rel=\"stylesheet\" href=\"a.css\">\n</head>\n<body>\n"
    let body = (0..<rows).map { $0 % 2 == 0 ? "<p>Row \($0)<br>\n" : "<div>cell \($0)</div>\n" }.joined()
    return head + body + "</body>\n</html>\n"
}

/// Окно ⌘E замирало: 58 строк HTML разбирались 23 секунды, 1000 строк лога 2,6 секунды. Сейчас это миллисекунды, запас
/// большой ради отладочной сборки и занятой машины.
@Test func aPastedPageOrLogDoesNotFreezeTheEditor() {
    let log = (0..<1000).map { "[2026-01-01 10:00:00] INFO worker \($0) done" }.joined(separator: "\n")
    let clock = ContinuousClock()
    // <div>…</div> целый сам по себе и становится блоком кода, остальная страница остается текстом
    for (text, blocks) in [(page(50), 25), (page(240), 120), (log, 0)] {
        let took = clock.measure {
            #expect(MarkdownPreview.fencingData(text).components(separatedBy: "```xml\n").count - 1 == blocks)
            let end = NSRange(location: (text as NSString).length, length: 0)
            #expect(TextFormat.target(text, selection: end, kind: .json) == nil)
            #expect(TextFormat.target(text, selection: end, kind: .xml) == nil)
        }
        #expect(took < .seconds(3))
    }
}

/// На строке «[1] смотри доку» превью ходило по кругу без конца: [1] это целый JSON, а строка потом бралась заново.
@Test func textAfterAJsonBlockStaysText() {
    for text in ["[1] see the docs\n[2] and this", "{\"a\": 1} text", "<b>word</b> text", "[1] [2]"] {
        #expect(MarkdownPreview.fencingData(text) == text)
    }
    #expect(MarkdownPreview.fencingData("[1]  \r\ntext") == "```json\n[1]\n```\ntext")
    #expect(MarkdownPreview.fencingData("<a/> \ntext") == "```xml\n<a/>\n```\ntext")
}

@Test func theXmlBlockEndsWhereItsTagsClose() {
    func end(_ text: String) -> String? {
        var finder = BlockFinder(text)
        return finder.end(from: 0, kind: .xml).map { (text as NSString).substring(to: $0) }
    }
    #expect(end("<?xml version=\"1.0\"?>\n<a>\n  <b x='>'/>\n  <!-- </a> -->\n</a>\nдальше") == "<?xml version=\"1.0\"?>\n<a>\n  <b x='>'/>\n  <!-- </a> -->\n</a>")
    #expect(end("<a><![CDATA[</a>]]></a>") == "<a><![CDATA[</a>]]></a>")
    #expect(end("<a>\n<br>\n</a>") == nil)
    #expect(end("<a x=1></a>") == nil)
    #expect(end("<a>") == nil)
}

/// Запас работы один на текст: кончился, и поиск останавливается, а не идет дальше.
@Test func theBlockSearchStopsWhenItsBudgetIsSpent() {
    let text = String(repeating: "[1, 2\n", count: 200)
    var finder = BlockFinder(text, steps: 1000)
    #expect(finder.block(around: (text as NSString).length, kind: .json) == nil)
    #expect(finder.steps <= 0)
    // у <!-- и кавычки конца нет: просмотр до низа тоже в счет
    for open in ["<!-- \n", "<a b=\"\n", "<![CDATA[\n"] {
        let text = String(repeating: open, count: 200)
        var finder = BlockFinder(text, steps: 1000)
        #expect(finder.block(around: (text as NSString).length, kind: .xml) == nil)
        #expect(finder.steps <= 0)
    }
}
