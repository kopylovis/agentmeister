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
