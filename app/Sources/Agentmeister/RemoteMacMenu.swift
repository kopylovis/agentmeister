import SwiftUI

/// Верх меню в строке меню, пока окно управляет другим Mac: его имя, связь и вкладки.
struct RemoteMenuSessions: View {
    @ObservedObject var session: RemoteMacSession
    let l: L
    /// Открыть вкладку в окне, nil: просто показать окно.
    let open: (String?) -> Void
    /// Вкладки, у которых показаны все подзадачи, а не первые.
    @State private var showAll: Set<String> = []

    static let subtaskLimit = 3

    /// Вкладка и ее подзадачи, ждущие ответа первыми.
    struct Family: Equatable {
        let tab: RemoteTab
        var subtasks: [RemoteTab] = []
    }

    /// Статус строки: свободный агент, чьи подзадачи идут, тоже работает, а оборвавшийся ход важнее их.
    static func status(_ t: RemoteTab) -> String? {
        if t.status == "unknown" || t.agent == "terminal" { return nil }
        if t.status == "idle", t.failed != nil { return "failed" }
        return t.status == "idle" && t.working > 0 ? "busy" : t.status
    }

    static func rank(_ status: String?) -> Int { SessionDot.rank(status) }

    /// Завершенных вкладок в меню нет, как и у этого Mac.
    static func groups(_ tabs: [RemoteTab]) -> [Family] {
        let tabs = tabs.filter { $0.status != "exited" }, ids = Set(tabs.map(\.id))
        func sorted<T>(_ list: [T], _ rank: (T) -> Int) -> [T] {
            list.enumerated().sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }.map(\.element)
        }
        // родители по кругу: такого быть не должно, тогда каждая вкладка сама по себе
        func top(_ tab: RemoteTab) -> String {
            var t = tab, seen: Set<String> = [tab.id]
            while let p = t.parent, ids.contains(p), let next = tabs.first(where: { $0.id == p }) {
                guard seen.insert(p).inserted else { return tab.id }
                t = next
            }
            return t.id
        }
        let byTop = Dictionary(grouping: tabs, by: top)
        let all = tabs.compactMap { t in
            byTop[t.id].map { group in Family(tab: t, subtasks: sorted(group.filter { $0.id != t.id }) { rank(status($0)) }) }
        }
        return sorted(all) { g in ([g.tab] + g.subtasks).map { rank(status($0)) }.min() ?? 2 }
    }

    var body: some View {
        let online = session.connection == .online
        let groups = Self.groups(session.shownTabs)
        let waiting = session.shownTabs.filter { ["waiting", "failed"].contains(Self.status($0)) }.count
        HStack(spacing: 8) {
            GlowDot(color: online ? Ink.tealDot : session.connection == .locked ? Ink.dotOff : Ink.amberDot, glow: online, size: 7)
            Text(session.mac.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 4)
            Group {
                if online {
                    Text(MenuBarPanel.summary(open: groups.count, waiting: waiting, l)).foregroundStyle(waiting > 0 ? Ink.amber : Ink.faint)
                } else {
                    Text(RemoteMacText.status(session.connection, l)).foregroundStyle(session.connection == .locked ? Ink.faint : Ink.amber)
                }
            }
            .font(.system(size: 11)).fixedSize()
        }
        .padding(.horizontal, 4)

        if let n = notice {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(n.title).font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.text)
                    if let detail = n.detail { Text(detail).font(.system(size: 11)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true) }
                }
                Spacer(minLength: 4)
                if let action = n.action { Button(action, action: n.run).buttonStyle(PillStyle(small: true)) }
            }
            .padding(.leading, 12).padding(.trailing, 10).padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
        }

        if !groups.isEmpty {
            let list = VStack(spacing: 2) {
                ForEach(groups, id: \.tab.id) { group in
                    MenuBarRow(status: Self.status(group.tab), agent: LaunchSpec.Agent(rawValue: group.tab.agent), title: title(group.tab),
                               detail: [group.tab.project, text(group.tab)].filter { !$0.isEmpty }.joined(separator: " · "),
                               elsewhere: false, help: "") { open(group.tab.id) }
                    let all = showAll.contains(group.tab.id) || group.subtasks.count <= Self.subtaskLimit + 1
                    let shown = all ? group.subtasks : Array(group.subtasks.prefix(Self.subtaskLimit))
                    ForEach(Array(shown.enumerated()), id: \.element.id) { index, sub in
                        MenuBarSubtask(title: title(sub), detail: text(sub), status: Self.status(sub), running: true,
                                       last: all && index == shown.count - 1) { open(sub.id) }
                    }
                    if !all { MenuBarMoreRow(count: group.subtasks.count - shown.count, l: l) { showAll.insert(group.tab.id) } }
                }
            }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
            .opacity(online ? 1 : 0.55)
            let rows = groups.map { 1 + min($0.subtasks.count, Self.subtaskLimit + 1) }.reduce(0, +)
            if rows > 8 { ScrollView { list }.frame(height: 8 * 40 + 8) } else { list }
        } else if online {
            Text(l.noTabs).font(.system(size: 12)).foregroundStyle(Ink.muted)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
        }
    }

    private func title(_ t: RemoteTab) -> String { t.title.isEmpty ? l.untitled : t.title }

    private func text(_ t: RemoteTab) -> String { t.failed?.text ?? Self.status(t).map { l.statusTitle($0) } ?? l.t("открыта", "open") }

    /// Почему вкладок нет или они старые и что с этим сделать.
    private var notice: (title: String, detail: String?, action: String?, run: () -> Void)? {
        switch session.connection {
        case .online: nil
        case .paused, .connecting: (l.t("Подключаюсь", "Connecting"), nil, nil, {})
        case .offline(let n, let noAccess):
            (noAccess ? l.t("Не отвечает", "Not responding") : l.t("Нет связи с ретранслятором", "Can't reach the relay"),
             l.t("Следующая попытка через \(n) с", "Next try in \(n) s"), l.t("Повторить", "Retry"), { session.retryNow() })
        case .locked:
            (l.t("Заперто", "Locked"), l.t("Вкладки появятся после Touch ID или пароля", "Tabs show up after Touch ID or the password"),
             l.t("Открыть", "Unlock"), { session.start() })
        case .keyLost:
            (l.t("Ключ не открывается", "The key can't be opened"), l.t("Этот Mac нужно подключить заново", "This Mac needs pairing again"),
             l.t("В окне", "In the window"), { open(nil) })
        case .alertsOnly:
            (l.t("Только уведомления", "Notifications only"), l.t("Права для вкладок меняют на том Mac", "Access to tabs is changed on that Mac"),
             l.t("Повторить", "Retry"), { session.start() })
        }
    }
}

/// Другие Mac в меню, пока окно показывает этот: клик переводит окно на выбранный.
struct OtherMacLines: View {
    @ObservedObject private var mode = RemoteMacMode.shared
    @ObservedObject private var alerts = RemoteMacMode.shared.alerts
    let l: L
    let enter: (RemoteMac) -> Void

    var body: some View {
        ForEach(mode.macs.filter { $0.id != mode.mac?.id }) { mac in
            let fresh = alerts.unseen.contains(mac.id)
            MenuBarLine(dot: fresh ? Ink.amberDot : Ink.dotOff, glow: fresh, icon: "display", title: mac.name,
                        trailing: fresh ? l.t("есть новое", "new activity") : "", tint: fresh ? Ink.text : Ink.muted,
                        trailingTint: fresh ? Ink.amber : Ink.faint,
                        help: l.t("Перевести окно на \(mac.name)", "Switch the window to \(mac.name)")) { enter(mac) }
        }
    }
}
