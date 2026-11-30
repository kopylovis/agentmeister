import Testing
@testable import Agentmeister

private func item(_ id: String, _ group: PaletteItem.Group, _ title: String, _ detail: String = "",
                  remember: Bool = false) -> PaletteItem {
    PaletteItem(id: id, group: group, title: title, detail: detail, remember: remember, run: {})
}

private func ids(_ query: String, _ items: [PaletteItem], recent: [String] = []) -> [String] {
    PaletteView.ranked(items, words: PaletteSearch.words(query), recent: recent).map(\.id)
}

@Test func everyQueryWordHasToMatch() {
    let rows = [item("a", .tools, "Outdated dependencies", "Gradle"), item("b", .tools, "Usage", "tokens and time")]
    #expect(ids("outdated gradle", rows) == ["a"])
    #expect(ids("outdated tokens", rows).isEmpty)
}

@Test func titleStartBeatsAWordStartAndTheMiddle() {
    let rows = [item("mid", .tools, "Unchanged"), item("word", .tools, "Git changes"), item("start", .tools, "Changes view")]
    #expect(ids("chang", rows) == ["start", "word", "mid"])
}

@Test func initialsFindATitle() {
    let rows = [item("gc", .thisSession, "Git changes"), item("x", .thisSession, "Close tab")]
    #expect(ids("gc", rows) == ["gc"])
}

@Test func lettersInOrderFindATitleLast() {
    let rows = [item("fuzzy", .app, "Session library"), item("word", .app, "Library tools")]
    #expect(ids("sesslib", rows) == ["fuzzy"])
    #expect(ids("lib", rows) == ["word", "fuzzy"])
}

@Test func lettersScatteredOverTheTitleDoNotMatch() {
    let rows = [item("scattered", .sessions, "Snapshot tests for the launch list"), item("plan", .sessions, "Postgres 17 upgrade plan")]
    #expect(ids("plan", rows) == ["plan"])
}

@Test func theWrongKeyboardLayoutStillFinds() {
    let rows = [item("ru", .app, "Настройки"), item("en", .app, "Settings")]
    #expect(ids("yfcnhjqrb", rows) == ["ru"])
    #expect(ids("ыуеештпы", rows) == ["en"])
}

@Test func theGroupWithTheBestMatchComesFirst() {
    let rows = [item("s", .sessions, "Fix the proxy test", "ledger-api"), item("b", .app, "Proxy browser")]
    #expect(ids("proxy", rows) == ["b", "s"])
}

@Test func aRecentCommandMovesUpWithinItsGroup() {
    let rows = [item("a", .app, "Modes", "settings", remember: true), item("b", .app, "Agents", "settings", remember: true)]
    #expect(ids("settings", rows) == ["a", "b"])
    #expect(ids("settings", rows, recent: ["b"]) == ["b", "a"])
}

@Test func aCommandThatChangesStateGetsNoRecentBonus() {
    let rows = [item("modes", .app, "Modes", "settings", remember: true), item("guard", .app, "Guard", "settings")]
    #expect(ids("settings", rows, recent: ["guard"]) == ["modes", "guard"])
}
