import Foundation
import Testing
@testable import Agentmeister

@Test func numbersAndSizesFollowTheAppLanguage() {
    let ru = L("ru"), en = L("en")
    // запятая или точка зависит и от региона системы: у английского с регионом «Россия» тоже запятая
    let comma = ru.locale.decimalSeparator ?? ",", dot = en.locale.decimalSeparator ?? "."
    #expect(ru.tokens(1_600_000_000) == "1\(comma)6 млрд" && en.tokens(1_600_000_000) == "1\(dot)6B")
    #expect(ru.bytes(3_500_000).contains("МБ") && ru.bytes(3_500_000).contains(comma))
    #expect(en.bytes(3_500_000).contains("MB"))
    #expect(SessionDot.label(nil, ru) == "сохранена" && SessionDot.label("waiting", en) == "waiting for you")
}
