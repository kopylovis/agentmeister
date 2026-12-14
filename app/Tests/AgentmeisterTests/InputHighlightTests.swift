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
