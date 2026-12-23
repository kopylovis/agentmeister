import Testing
@testable import Agentmeister

/// У каждого действия ровно одна строка в разделе "Горячие клавиши": без строки его сочетание занято навсегда.
@MainActor
@Test func everyShortcutActionHasARow() {
    let shown = ShortcutsPane.groups(L("en")).flatMap(\.rows).compactMap(\.action)
    #expect(shown.count == ShortcutAction.allCases.count)
    #expect(Set(shown) == Set(ShortcutAction.allCases))
}
