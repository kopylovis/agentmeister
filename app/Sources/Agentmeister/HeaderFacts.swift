import Foundation

/// Что заголовок окна прочитал о вкладке из файлов: контекст сессии и ветку папки. Живет во вкладке, а не в самом
/// заголовке: он один на все вкладки, и при каждом переходе полоска контекста пропадала бы, пока файлы читаются.
struct HeaderFacts: Equatable {
    /// Для какой сессии прочитан контекст и для какой папки ветка. Для других они не годятся.
    private(set) var session: String?
    private(set) var path: String?
    private var usage: SessionContext.Usage?
    private var branch: String?

    func usage(for session: String?) -> SessionContext.Usage? { session != nil && session == self.session ? usage : nil }
    func branch(for path: String) -> String? { path == self.path ? branch : nil }

    mutating func set(_ usage: SessionContext.Usage?, session: String) { (self.usage, self.session) = (usage, session) }
    mutating func set(_ branch: String?, path: String) { (self.branch, self.path) = (branch, path) }
}

extension TerminalTab {
    /// Перечитать контекст сессии вне главного потока.
    func readContext() async {
        // у Ori контекста в файлах нет: модель и стоимость приходят с его сервера (Workspace.trackOri)
        guard !Demo.active, let sid = sessionId, spec.utility == nil, spec.agent != .ori else { return }
        let codex = spec.agent == .codex
        let now = await Task.detached(priority: .utility) { codex ? SessionContext.codex(sid) : SessionContext.claude(sid) }.value
        keep { $0.set(now, session: sid) }
    }

    /// Перечитать ветку папки вне главного потока.
    func readBranch() async {
        let path = spec.projectPath
        let now = await Task.detached(priority: .utility) { GitHead.branch(at: path) }.value
        keep { $0.set(now, path: path) }
    }

    /// Вкладка перерисовывается, только когда прочитанное изменилось.
    private func keep(_ change: (inout HeaderFacts) -> Void) {
        var facts = header
        change(&facts)
        if facts != header { header = facts }
    }
}
