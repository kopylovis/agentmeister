import Testing
@testable import Agentmeister

private func tab(_ id: String, _ status: String, parent: String? = nil, agent: String = "claude", working: Int = 0) -> RemoteTab {
    var t = RemoteTab(id: id, title: id, project: "ledger", agent: agent, status: status, direct: false, subscription: nil, exit: nil, strict: false, readOnly: false)
    t.parent = parent
    t.working = working
    return t
}

@Test func remoteMenuPutsWaitingTabsFirst() {
    let groups = RemoteMenuSessions.groups([tab("a", "idle"), tab("b", "busy"), tab("gone", "exited"), tab("c", "idle"),
                                            tab("c1", "busy", parent: "c"), tab("c2", "waiting", parent: "c1"), tab("sh", "unknown", agent: "terminal")])
    // у c ждет подзадача, поэтому вся группа наверху; порядок остальных как в окне
    #expect(groups.map(\.tab.id) == ["c", "b", "a", "sh"])
    #expect(groups[0].subtasks.map(\.id) == ["c2", "c1"])
    // родитель закрыт или записан по кругу: вкладка не пропадает и не зацикливает меню
    #expect(RemoteMenuSessions.groups([tab("x", "idle", parent: "gone")]).map(\.tab.id) == ["x"])
    #expect(RemoteMenuSessions.groups([tab("x", "idle", parent: "y"), tab("y", "idle", parent: "x")]).flatMap { [$0.tab] + $0.subtasks }.count == 2)
}

@Test func menuIconKnowsAboutTheOtherMac() {
    #expect(MenuBarStatus.sum([nil, "idle"]) == .idle)
    #expect(MenuBarStatus.sum(["busy", "waiting"]) == .waiting)
    #expect(RemoteMenuSessions.status(tab("a", "idle", working: 2)) == "busy")
    #expect(RemoteMenuSessions.status(tab("a", "unknown")) == nil)
}
