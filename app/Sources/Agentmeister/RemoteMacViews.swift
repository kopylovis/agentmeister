import SwiftUI

// Второе лицо главного окна: управление другим Mac. Отдельное дерево видов, а не подмена локальных вкладок: локальная
// вкладка владеет процессом и терминалом, и команда, попавшая не туда, остановила бы агента, которого не видно.

enum RemoteMacText {
    /// Почему действие не прошло: код отказа того Mac, too-long или link.
    static func refusal(_ code: String, _ l: L) -> String {
        switch code {
        case "no-tab": l.t("Этой вкладки на том Mac уже нет", "That tab is gone on the other Mac")
        case "read-only": l.t("Эту вкладку отсюда можно только смотреть", "This tab is view only from here")
        case "exited": l.t("Процесс во вкладке завершился", "The process in the tab has exited")
        case "bad-text": l.t("Запрос пустой или длиннее 16 000 знаков", "The prompt is empty or longer than 16,000 characters")
        case "too-long": l.t("Запрос слишком длинный для одного сообщения", "The prompt is too long for one message")
        case "gone": l.t("Этого на том Mac уже нет", "That's already gone on the other Mac")
        case "live": l.t("Эта сессия уже идет в другом окне того Mac", "That session is already running in another window of that Mac")
        case "waiting": l.t("Агент ждет ответа. Ответь ему и повтори", "The agent is waiting for an answer. Answer it and try again")
        case "no-git": l.t("Папка не в git", "The folder isn't in git")
        case "failed": l.t("Тот Mac не смог это сделать", "The other Mac couldn't do that")
        case "running": l.t("В этой ветке еще работает агент, сначала закрой его вкладку", "An agent is still running in this branch, close its tab first")
        case "busy": l.t("Тот Mac еще занят прошлыми запросами", "The other Mac is still busy with earlier requests")
        case "no-project": l.t("Этого проекта на том Mac нет", "That project isn't on the other Mac")
        case "bad-agent": l.t("Такого агента на том Mac нет", "That agent isn't on the other Mac")
        case "route": l.t("Этот маршрут на том Mac недоступен, выбери другой", "That route isn't available on the other Mac, pick another one")
        case "no-model": l.t("На том Mac не выбрана модель для Ori", "No Ori model is chosen on the other Mac")
        case "no-effort": l.t("У этой модели нет такого уровня усилия", "This model has no such effort level")
        case "no-key": l.t("На том Mac нет ключа для перевода", "The other Mac has no translation key")
        case "web-off": l.t("На том Mac выключен браузер для телефона и другого Mac. Включи его там: Настройки → Удаленный доступ",
                            "The browser for the phone and another Mac is off on that Mac. Turn it on there: Settings → Remote access")
        case "no-proxy": l.t("На том Mac не настроен proxy, страницу открыть не через что", "That Mac has no proxy set up, so there's nothing to open the page through")
        case "proxy-starting": l.t("На том Mac еще запускается proxy, повтори через несколько секунд", "The proxy on that Mac is still starting, try again in a few seconds")
        case "proxy-down": l.t("На том Mac не поднялся proxy", "The proxy on that Mac didn't start")
        case "away": l.t("Окно больше не управляет тем Mac. Перейди к нему и нажми «Повторить»", "The window no longer controls that Mac. Switch to it and press Retry")
        case "draft": l.t("На том Mac в поле стоит текст. Сотри его там или нажми ⌃C в поле запроса и повтори", "The prompt on that Mac has text in it. Clear it there or press ⌃C in the prompt field and try again")
        case "bad-file": l.t("Тот Mac не принял файл: передача прервалась или файл для него велик",
                             "The other Mac didn't take the file: the transfer broke off or the file is too big for it")
        case "too-big": l.t("Файл больше 100 МБ", "The file is larger than 100 MB")
        case "empty-file": l.t("Файл пустой", "The file is empty")
        case "folder": l.t("Это папка, а передать можно только файлы", "That's a folder, only files can be sent")
        case "cut-off": l.t("Связь с тем Mac прервалась, файл не дошел", "The link to the other Mac dropped, the file didn't get there")
        case "unreadable": l.t("Файл не читается", "The file can't be read")
        case "not-allowed": l.t("Тот Mac этому компьютеру такого не разрешает. Права меняют там: Настройки → Удаленный доступ",
                                "The other Mac doesn't allow this computer to do that. Change it there: Settings → Remote access")
        case "link": l.t("Нет связи с тем Mac, запрос не подтвержден", "No link to the other Mac, the request isn't confirmed")
        case "unsupported": l.t("На том Mac старая версия Agentmeister, она этого не умеет",
                                "The other Mac runs an older Agentmeister that can't do this")
        default: l.t("Тот Mac отказал: \(code)", "The other Mac refused: \(code)")
        }
    }

    /// Почему здесь нет новой сессии, браузера и закрытия вкладок.
    static func limited(_ l: L) -> String {
        l.t("Тот Mac разрешил этому только смотреть и отвечать. Права меняют там: Настройки → Удаленный доступ",
            "The other Mac lets this one only view and answer. Change it there: Settings → Remote access")
    }

    static func status(_ c: RemoteMacSession.Connection, _ l: L) -> String {
        switch c {
        case .paused: l.t("отключен", "disconnected")
        case .connecting: l.t("подключается", "connecting")
        case .online: l.t("на связи", "online")
        case .offline: l.t("нет связи", "offline")
        case .locked: l.t("заперто", "locked")
        case .keyLost: l.t("нужно сопрячь заново", "needs pairing again")
        case .alertsOnly: l.t("только уведомления", "notifications only")
        }
    }

    static func route(_ t: RemoteTab, _ l: L) -> String {
        if t.direct { return l.direct }
        let via = t.cascade ? l.t("каскад", "cascade") : t.subscription
        return ["proxy", via, t.exit].compactMap { $0 }.joined(separator: " ")
    }

    /// Маршрут для вкладки в ленте, как LaunchSpec.routeCode: страна выхода или direct.
    static func routeCode(_ t: RemoteTab) -> String {
        t.direct ? "direct" : [t.exit, t.subscription].compactMap { $0 }.first { !$0.isEmpty } ?? "proxy"
    }
}

/// Каким Mac управляет окно. Стоит вверху боковой панели в обоих режимах, поэтому место возврата всегда одно.
struct MacSwitcher: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var mode = RemoteMacMode.shared
    @ObservedObject private var alerts = RemoteMacMode.shared.alerts
    /// В узкой рельсе только значок.
    var compact = false
    var l: L { L(backend.state.lang) }

    private var name: String { mode.mac?.name ?? l.t("Этот Mac", "This Mac") }
    /// На Mac, который окно сейчас не показывает, что-то случилось.
    private var fresh: Bool { mode.macs.contains { $0.id != mode.mac?.id && alerts.unseen.contains($0.id) } }

    var body: some View {
        Menu {
            Toggle(l.t("Этот Mac", "This Mac"), isOn: Binding(get: { !mode.active }, set: { _ in mode.leave() }))
            ForEach(mode.macs) { mac in
                Toggle(alerts.unseen.contains(mac.id) ? l.t("\(mac.name) · есть новое", "\(mac.name) · new activity") : mac.name, isOn: Binding(get: { mode.mac?.id == mac.id }, set: { _ in mode.enter(mac) }))
            }
            Divider()
            if let mac = mode.mac, mode.session?.hello.canRestart == true {
                Button(l.t("Перезапустить Agentmeister на \(mac.name)…", "Restart Agentmeister on \(mac.name)…")) { mode.confirmingRestart = true }
                    .disabled(!mode.connected)
            }
            Button(l.t("Подключить другой Mac…", "Connect another Mac…")) { mode.showPairing = true }
        } label: {
            if compact {
                Image(systemName: mode.active ? "display" : "laptopcomputer")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(mode.active ? Ink.modeOn : Ink.text2)
                    .frame(width: 46, height: 36)
                    .background(RoundedRectangle(cornerRadius: 10).fill(mode.active ? Ink.modeOnBg : Ink.modeOffBg))
                    .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(mode.active ? Ink.modeOnBorder : Ink.modeOffBorder))
                    .overlay(alignment: .bottomTrailing) {
                        if let s = mode.session { RemoteLinkDot(session: s, size: 8).offset(x: 2, y: 2) }
                    }
                    .overlay(alignment: .topTrailing) { if fresh { GlowDot(color: Ink.amberDot, size: 8).offset(x: 2, y: -2) } }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: mode.active ? "display" : "laptopcomputer").font(.system(size: 12, weight: .medium))
                        .frame(width: 18)
                    Text(name).font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                    Spacer(minLength: 4)
                    if mode.active { LocalWaitingDot() }
                    if fresh { GlowDot(color: Ink.amberDot, size: 7) }
                    if let s = mode.session { RemoteLinkDot(session: s) }
                    Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Ink.faint)
                }
                .foregroundStyle(mode.active ? Ink.modeOn : Ink.text2)
                .padding(.horizontal, 10)
                .frame(height: 32)
                .background(RoundedRectangle(cornerRadius: 10).fill(mode.active ? Ink.modeOnBg : Ink.modeOffBg))
                .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(mode.active ? Ink.modeOnBorder : Ink.modeOffBorder))
                .contentShape(Rectangle())
            }
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.hover(10, .overlay))
        .help(mode.active ? l.t("Окно управляет \(name). Агенты этого Mac работают дальше", "The window controls \(name). This Mac's agents keep running")
              : l.t("Каким Mac управляет окно", "Which Mac this window controls"))
        .accessibilityLabel(l.t("Окно управляет: \(name)", "The window controls: \(name)") + (fresh ? l.t(", на другом Mac есть новое", ", new activity on another Mac") : ""))
    }
}

/// Окно занято другим Mac, а на этом агент ждет ответа.
private struct LocalWaitingDot: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace

    var body: some View {
        // статус вкладки меняется в ней самой, а не в Workspace, поэтому раз в две секунды
        TimelineView(.periodic(from: .now, by: 2)) { _ in
            if workspace.tabs.contains(where: { $0.spec.utility == nil && $0.needsYou }) {
                Image(systemName: "laptopcomputer").font(.system(size: 10)).foregroundStyle(Ink.amber)
                    .help(L(backend.state.lang).t("На этом Mac агент ждет ответа", "An agent on this Mac is waiting for you"))
            }
        }
    }
}

private struct RemoteLinkDot: View {
    @ObservedObject var session: RemoteMacSession
    var size: CGFloat = 7

    var body: some View {
        let c = session.connection
        GlowDot(color: c == .online ? SessionDot.idle : c == .connecting ? SessionDot.busy : Ink.amberDot, size: size)
    }
}

extension RemoteMacSession {
    /// Вкладки для показа. Заперто: названия сессий тоже скрыты.
    var shownTabs: [RemoteTab] { hidden ? [] : RemoteMacMode.ordered(tabs) }
    var shownNotes: [RemoteNote] { hidden ? [] : notes }
    var shownStatus: RemoteStatus? { hidden ? nil : status }
    /// Того, что было на том Mac, здесь сейчас видеть нельзя.
    fileprivate var hidden: Bool { [.locked, .keyLost, .alertsOnly].contains(connection) }
}

/// Раскладка окна, которое управляет другим Mac: те же карточки, что у CardsLayout, без панели сессии.
struct RemoteMacLayout: View {
    @EnvironmentObject var ui: UIState
    @ObservedObject var session: RemoteMacSession
    @AppStorage("layout.sidebarWidth") private var savedWidth = 250.0
    @State private var dragged: Double?

    private static let gap = CardsLayout<EmptyView>.gap

    var body: some View {
        GeometryReader { geo in
            let width = dragged ?? savedWidth
            let wide = !ui.sidebarCollapsed && geo.size.width - Self.gap * 2 >= width + CardsLayout<EmptyView>.mainMin + Self.gap
            HStack(spacing: 0) {
                Group {
                    if wide { RemoteMacSidebar(session: session) } else { RemoteMacRail(session: session) }
                }
                .frame(width: wide ? width : CardsLayout<EmptyView>.railWidth)
                .clipShape(.windowCard)
                .glassEffect(.regular, in: .windowCard)
                if wide {
                    ResizeHandle(width: width, range: 200...380, sign: 1) { w, done in
                        if done { savedWidth = w; dragged = nil } else { dragged = w }
                    }
                } else {
                    Color.clear.frame(width: Self.gap)
                }
                VStack(spacing: 10) {
                    RemoteMacHeader(session: session)
                    RemoteMacDetail(session: session)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
                .padding(.horizontal, 4)
                .frame(minWidth: CardsLayout<EmptyView>.mainMin, maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            }
            .padding(Self.gap)
            .animation(.snappy(duration: 0.25), value: wide)
        }
    }
}

struct RemoteMacHeader: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var session: RemoteMacSession
    var l: L { L(backend.state.lang) }

    private var subtitle: String {
        guard session.connection == .online else { return RemoteMacText.status(session.connection, l) }
        let waiting = session.tabs.filter { ["waiting", "failed"].contains(RemoteMenuSessions.status($0)) }.count
        let count = l.tabs(session.tabs.count)
        return waiting > 0 ? count + ", " + l.count(waiting, "ждет ответа", "ждут ответа", "ждут ответа", "waiting for you", "waiting for you") : count
    }

    var body: some View {
        HStack(spacing: 10) {
            SidebarToggle()
                .padding(3)
                .glassEffect(.regular, in: .capsule)
            VStack(alignment: .leading, spacing: 1) {
                Text(session.mac.name).font(.system(size: 15, weight: .semibold)).lineLimit(1)
                Text(subtitle).font(.system(size: 11)).foregroundStyle(Ink.muted)
            }
            .fixedSize()
            .padding(.horizontal, 6)
            Spacer(minLength: 12)
            if session.hello.canSearch {
                Chip(height: 28, action: { RemoteMacMode.shared.askSearch() }) { Image(systemName: "magnifyingglass") }
                    .fixedSize()
                    .help(l.t("Найти в переписках на \(session.mac.name)", "Search conversations on \(session.mac.name)"))
                    .accessibilityLabel(l.t("Найти в переписках", "Search conversations"))
                    .disabled(session.connection != .online)
            }
            if session.hello.canManage {
                Chip(height: 28, action: { RemoteMacMode.shared.askBrowser() }) { Image(systemName: "globe") }
                    .fixedSize()
                    .accessibilityLabel(l.t("Браузер", "Browser"))
                    .help(l.t("Браузер через proxy на \(session.mac.name)", "Browser through the proxy on \(session.mac.name)"))
                    .disabled(session.connection != .online)
            }
            if !session.shownNotes.isEmpty { RemoteNotesChip(session: session) }
            if session.hello.access == .answer {
                Chip(height: 28) {
                    Image(systemName: "eye")
                    Text(RemoteAccess.answer.title(l))
                }
                .fixedSize()
                .help(RemoteMacText.limited(l))
            }
            Button(l.t("Вернуться на этот Mac", "Back to this Mac")) { RemoteMacMode.shared.leave() }
                .buttonStyle(PillStyle(small: true))
            if session.hello.canManage {
                Button {
                    RemoteMacMode.shared.askNewSession(project: nil)
                } label: {
                    Label(l.newSession, systemImage: "plus").labelStyle(.titleAndIcon).fixedSize()
                        .fontWeight(.medium)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 14)
                        .frame(height: 28)
                        .background(Capsule().fill(Color.accentColor))
                        .contentShape(Capsule())
                }
                .buttonStyle(.hoverCapsule(.brighten))
                .shortcutHelp(l.t("Новая сессия на \(session.mac.name)", "New session on \(session.mac.name)"), .newSession)
                .disabled(session.connection != .online)
                .opacity(session.connection == .online ? 1 : 0.5)
            }
        }
        .frame(height: 40)
        .padding(.top, 2)
        .background(WindowDragArea())
    }
}

// MARK: - Боковая панель

/// Вкладки того Mac по проектам, внизу сколько агентов работает на этом.
struct RemoteMacSidebar: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var mode = RemoteMacMode.shared
    /// Проекты без вкладок, для новой сессии в один клик.
    @State private var projects: [RemoteProject] = []
    var l: L { L(backend.state.lang) }

    private var groups: [(name: String, tabs: [RemoteTab])] {
        var out: [(name: String, tabs: [RemoteTab])] = []
        for t in session.shownTabs {
            if let i = out.firstIndex(where: { $0.name == t.project }) { out[i].tabs.append(t) } else { out.append((t.project, [t])) }
        }
        return out
    }

    var body: some View {
        let groups = self.groups
        let idle = session.hidden ? [] : projects.filter { p in !groups.contains { $0.name == p.name } }
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(groups, id: \.name) { group in
                    projectRow(group.name, icon: group.tabs.first?.icon, count: group.tabs.count)
                    ForEach(group.tabs, id: \.id) { t in tabRow(t) }
                }
                if !idle.isEmpty {
                    SectionCaption(text: l.t("Без вкладок", "No tabs open")).padding(.horizontal, 10).padding(.top, 12).padding(.bottom, 2)
                    ForEach(idle, id: \.id) { p in projectRow(p.name, icon: p.icon, count: 0, id: p.id) }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .safeAreaBar(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                Color.clear.frame(height: 40).frame(maxWidth: .infinity).background(WindowDragArea())
                MacSwitcher().padding(.horizontal, 10).padding(.bottom, 8)
            }
            .blurBar(edge: .top)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { RemoteMacFooter(session: session) }
        .task(id: session.connection == .online) {
            guard session.connection == .online else { return }
            if let found = try? await session.projects() { projects = found.projects }
        }
    }

    private func projectRow(_ name: String, icon: String?, count: Int, id: String? = nil) -> some View {
        let id = id ?? projects.first { $0.name == name }?.id
        // у того Mac прежней версии экрана проекта нет: клик сразу открывает новую сессию
        let place = session.hello.canReview ? id.map { RemotePlace.project($0) } : nil
        let fresh = l.t("Новая сессия в \(name)", "New session in \(name)")
        return Button {
            if let place { mode.review = place } else { mode.askNewSession(project: id) }
        } label: {
            HStack(spacing: 8) {
                RemoteProjectIcon(session: session, icon: icon).frame(width: 18)
                Text(name).font(.system(size: 13)).foregroundStyle(count > 0 ? Ink.text : Ink.muted).lineLimit(1)
                Spacer(minLength: 28)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .modifier(HoverFill(selected: place != nil && mode.review == place, radius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(place != nil ? l.t("Изменения, задачи и коммиты \(name)", "Changes, tasks and commits of \(name)") : session.hello.canManage ? fresh : "")
        .overlay(alignment: .trailing) {
            if session.hello.canManage {
                Button { mode.askNewSession(project: id) } label: {
                    Image(systemName: "plus").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.faint).frame(width: 22, height: 22)
                }
                .buttonStyle(.hoverCircle())
                .help(fresh)
                .accessibilityLabel(fresh)
                .padding(.trailing, 4)
            }
        }
    }

    private func tabRow(_ t: RemoteTab) -> some View {
        Button { mode.select(t.id) } label: {
            HStack(spacing: 8) {
                RemoteTabDot(tab: t).frame(width: 18)
                AgentBadge(agent: LaunchSpec.Agent(rawValue: t.agent), size: 14)
                Text(t.title.isEmpty ? l.untitled : t.title).font(.system(size: 12)).foregroundStyle(Ink.text2)
                    .lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 4)
            }
            .padding(.horizontal, 10)
            .padding(.leading, t.parent == nil ? 16 : 30)
            .frame(height: 26)
            .modifier(HoverFill(selected: mode.review == nil && t.id == mode.selected, radius: 8))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(t.title)
    }
}

/// Узкая рельса: переключатель и вкладки значками своих проектов.
struct RemoteMacRail: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var mode = RemoteMacMode.shared

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                ForEach(session.shownTabs, id: \.id) { t in
                    Button { mode.select(t.id) } label: {
                        RemoteProjectIcon(session: session, icon: t.icon, size: 26)
                            .frame(width: 46, height: 44)
                            .modifier(HoverFill(selected: t.id == mode.selected, radius: 12))
                            .overlay(alignment: .bottomTrailing) {
                                RemoteTabDot(tab: t).padding(2)
                                    .background(Circle().fill(Color(nsColor: .windowBackgroundColor))).offset(x: -1, y: -1)
                            }
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(t.title + "\n" + t.project)
                    .accessibilityLabel(t.project + ", " + t.title)
                }
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity)
        }
        .scrollIndicators(.never)
        .frame(maxHeight: .infinity)
        .safeAreaBar(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                Color.clear.frame(height: 40).frame(maxWidth: .infinity).background(WindowDragArea())
                MacSwitcher(compact: true).padding(.bottom, 8)
            }
            .overlay(alignment: .bottom) { Rectangle().fill(Ink.hairline).frame(height: 1) }
            .blurBar(edge: .top, fade: false)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { RemoteRailStatus(session: session) }
    }
}

struct RemoteTabDot: View {
    let tab: RemoteTab

    var body: some View {
        if tab.status == "exited" {
            Image(systemName: "stop.circle").font(.system(size: 10)).foregroundStyle(Ink.faint)
        } else if tab.status == "unknown" || tab.agent == "terminal" {
            SessionDot(status: nil, open: false)
        } else if RemoteMenuSessions.status(tab) == "idle", let waits = tab.waits {
            WaitsClock(size: 10).help(waits.text)
        } else {
            // подзадачи в работе: сам агент свободен, но дело еще идет
            SessionDot(status: RemoteMenuSessions.status(tab))
        }
    }
}

/// Низ боковой панели: режимы и обновление того Mac, на тех же местах, что у этого.
struct RemoteMacFooter: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var session: RemoteMacSession
    @AppStorage("layout.modesOpen") private var modesOpen = true
    var l: L { L(backend.state.lang) }

    var body: some View {
        if let status = session.shownStatus {
            VStack(alignment: .leading, spacing: 10) {
                // без имени режимы и версию принимают за свои
                Label {
                    Text(l.t("Удаленный Mac · \(session.mac.name)", "Remote Mac · \(session.mac.name)"))
                } icon: {
                    Image(systemName: "laptopcomputer")
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(Ink.teal)
                .lineLimit(1)
                .help(l.t("Режимы и обновление здесь относятся к \(session.mac.name)", "The modes and the update here belong to \(session.mac.name)"))
                if !status.modes.isEmpty {
                    CollapsibleHeader(title: l.modes, open: $modesOpen,
                                      summary: SidebarFooter.order.filter { status.modes[$0] == true }.joined(separator: " · "), animated: false)
                    if modesOpen { RemoteModes(session: session, status: status, l: l) }
                }
                if let update = status.update {
                    RemoteUpdateRow(session: session, update: update, l: l).padding(.top, 2).padding(.horizontal, -6)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .transaction(value: modesOpen) { $0.animation = nil }
            .padding(12)
            .glassEffect(.regular, in: .windowCard)
            .padding(.horizontal, 8)
            .padding(.bottom, 8)
        }
    }
}

struct RemoteModes: View {
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var mode = RemoteMacMode.shared
    let status: RemoteStatus
    let l: L

    var body: some View {
        let canManage = session.hello.canManage
        ModeGrid(keys: SidebarFooter.order.filter { status.modes[$0] != nil }) { key in
            let on = status.modes[key] ?? false, switching = mode.switching.contains(key)
            let off = switching || session.connection != .online || !canManage
            // пока тот Mac переключает, плитка уже показывает новое положение
            ModeTile(name: key, on: switching ? !on : on,
                     hint: canManage ? SidebarFooter.hint(key, l, translateKey: session.hello.canTranslate) : RemoteMacText.limited(l), l: l,
                     warning: key == "translate" && !session.hello.canTranslate) {
                mode.setMode(key, on: !on)
            }
            .disabled(off)
            .opacity(off ? 0.6 : 1)
        }
    }
}

/// Обновление Agentmeister на том Mac: проверка идет там, без окон.
struct RemoteUpdateRow: View {
    @ObservedObject var session: RemoteMacSession
    let update: RemoteStatus.Update
    let l: L

    /// Подпись и можно ли нажать.
    static func text(_ u: RemoteStatus.Update, _ l: L) -> (String, Bool) {
        if let ready = u.ready { return (l.t("Перезапустить и обновить до \(ready)", "Restart to update to \(ready)"), true) }
        switch u.state {
        case .checking: return (l.t("Проверяю обновления…", "Checking for updates…"), false)
        case .current: return (l.t("Стоит последняя версия, \(u.version)", "\(u.version) is the latest version"), true)
        case .found where u.auto: return (l.t("Скачивается \(u.found ?? "")…", "Downloading \(u.found ?? "")…"), false)
        case .found: return (l.t("Есть \(u.found ?? ""), ставится на том Mac", "\(u.found ?? "") is out, install it there"), true)
        case .failed: return (l.t("Проверка не удалась, повторить", "The check failed, try again"), true)
        case .idle: return (l.t("Проверить обновления…", "Check for Updates…"), true)
        }
    }

    var body: some View {
        let (text, ready) = Self.text(update, l), active = ready && session.hello.canManage
        Button {
            if let ready = update.ready { RemoteMacMode.shared.confirmingUpdate = ready } else { RemoteMacMode.shared.perform { try await $0.update(install: false) } }
        } label: {
            FooterRow(arrow: active) {
                if update.ready != nil {
                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                } else if !ready {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: update.state == .current ? "checkmark.circle" : "arrow.triangle.2.circlepath")
                }
                Text(text)
            }
        }
        .buttonStyle(.hover(8, .overlay))
        .disabled(!active || session.connection != .online)
        .help(l.t("На \(session.mac.name) стоит Agentmeister \(update.version)", "\(session.mac.name) runs Agentmeister \(update.version)")
            + (session.hello.canManage ? "" : "\n" + RemoteMacText.limited(l)))
    }
}

/// То же в узкой рельсе: кнопка с числом включенных режимов и окошко.
struct RemoteRailStatus: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var session: RemoteMacSession
    @State private var open = false
    var l: L { L(backend.state.lang) }

    var body: some View {
        if let status = session.shownStatus, !status.modes.isEmpty || status.update != nil {
            let count = status.modes.values.filter { $0 }.count
            Button { open.toggle() } label: {
                VStack(spacing: 3) {
                    Image(systemName: status.update?.ready == nil ? "switch.2" : "arrow.down.circle.fill").font(.system(size: 12))
                    Text("\(count) / \(status.modes.count)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(open ? Ink.modeOn : Ink.text2)
                .frame(width: 52, height: 44)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(open ? Ink.modeOnBg : Ink.chip))
            }
            .buttonStyle(.hover(10, .overlay))
            .help(l.t("Режимы: включено \(count) из \(status.modes.count)", "Modes: \(count) of \(status.modes.count) on"))
            .popover(isPresented: $open, arrowEdge: .trailing) {
                VStack(alignment: .leading, spacing: 10) {
                    Text(l.t("Режимы на \(session.mac.name)", "Modes on \(session.mac.name)")).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text2)
                    RemoteModes(session: session, status: status, l: l)
                    if let update = status.update { RemoteUpdateRow(session: session, update: update, l: l).padding(.horizontal, -6) }
                }
                .padding(14)
                .frame(width: 280)
            }
            .padding(.bottom, 8)
        }
    }
}

// MARK: - Вкладки и экран

struct RemoteMacDetail: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var mode = RemoteMacMode.shared
    var l: L { L(backend.state.lang) }

    var body: some View {
        switch session.connection {
        // после блокировки переписка с экрана уходит: ее видно только после проверки
        case .locked: locked
        case .keyLost: keyLost
        case .alertsOnly: alertsOnly
        default:
            if let review = mode.review {
                RemoteReviewView(session: session, place: review, l: l).id("\(review)")
            } else if let tab = mode.tab, let feed = mode.feed {
                VStack(spacing: 10) {
                    RemoteTabStrip(session: session)
                    if session.connection != .online { RemoteOfflineBar(session: session) }
                    RemoteSubtaskSlot(session: session, tab: tab, feed: feed, l: l)
                    RemoteTabBody(session: session, tab: tab, feed: feed).id(tab.id)
                }
                .environment(\.textOrigin, tab.origin(session.mac))
            } else if session.connection == .online {
                ContentUnavailableView {
                    Label(l.noTabs, systemImage: "terminal")
                } description: {
                    Text(l.t("На \(session.mac.name) вкладок нет или они скрыты от подключений.", "No tabs on \(session.mac.name), or they are hidden from connections."))
                } actions: {
                    if session.hello.canManage { Button(l.newSession) { mode.askNewSession() }.buttonStyle(PillStyle(prominent: true)) }
                }
            } else {
                RemoteConnectingView(session: session, l: l)
            }
        }
    }

    private var locked: some View {
        ContentUnavailableView {
            Label(l.t("Управление заперто", "Control is locked"), systemImage: "touchid")
        } description: {
            Text(l.t("Чтобы управлять \(session.mac.name), подтверди, что это ты: Touch ID или пароль этого Mac.",
                     "To control \(session.mac.name), confirm it's you with Touch ID or this Mac's password."))
        } actions: {
            HStack {
                Button(l.t("Вернуться на этот Mac", "Back to this Mac")) { mode.leave() }.buttonStyle(PillStyle())
                Button(l.t("Открыть", "Unlock")) { session.start() }.buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }
        }
    }

    private var alertsOnly: some View {
        ContentUnavailableView {
            Label(l.t("Только уведомления", "Notifications only"), systemImage: "bell")
        } description: {
            Text(l.t("\(session.mac.name) разрешил этому Mac только уведомления, они приходят как обычно. Чтобы открыть вкладки, поменяй права на том Mac: Настройки → Удаленный доступ.",
                     "\(session.mac.name) allows this Mac notifications only, and they arrive as usual. To open the tabs, change the access on that Mac: Settings → Remote access."))
        } actions: {
            HStack {
                Button(l.t("Вернуться на этот Mac", "Back to this Mac")) { mode.leave() }.buttonStyle(PillStyle())
                Button(l.t("Повторить", "Retry")) { session.start() }.buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }
        }
    }

    private var keyLost: some View {
        ContentUnavailableView {
            Label(l.t("Ключ не открывается", "The key can't be opened"), systemImage: "key.slash")
        } description: {
            Text(l.t("Ключ для \(session.mac.name) работает только на том Mac, где его создали. Подключи \(session.mac.name) заново.",
                     "The key for \(session.mac.name) works only on the Mac it was created on. Pair \(session.mac.name) again."))
        } actions: {
            HStack {
                Button(l.t("Вернуться на этот Mac", "Back to this Mac")) { mode.leave() }.buttonStyle(PillStyle())
                Button(l.t("Подключить заново…", "Pair again…")) { mode.showPairing = true }.buttonStyle(PillStyle(prominent: true))
            }
        }
    }
}

/// Ряд подзадач приходит вместе с экраном вкладки.
private struct RemoteSubtaskSlot: View {
    @ObservedObject var session: RemoteMacSession
    let tab: RemoteTab
    @ObservedObject var feed: RemoteMacFeed
    let l: L

    var body: some View {
        if let subtasks = feed.screen?.subtasks { RemoteSubtaskRow(session: session, tab: tab, subtasks: subtasks, l: l).id(tab.id) }
    }
}

/// Нет связи: что известно и когда следующая попытка.
struct RemoteOfflineBar: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var network = NetworkWatch.shared
    var l: L { L(backend.state.lang) }

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(RemoteLinkText.title(session, network: network.online, l)).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.warn)
                if let detail = RemoteLinkText.detail(session, network: network.online, l) { Text(detail).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 8)
            if case .offline = session.connection {
                Button(l.t("Повторить", "Retry")) { session.retryNow() }.buttonStyle(PillStyle(small: true))
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 14).fill(Ink.warnChip))
    }
}

struct RemoteTabStrip: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var mode = RemoteMacMode.shared
    var l: L { L(backend.state.lang) }

    var body: some View {
        HStack(spacing: 2) {
            ScrollViewReader { proxy in
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 2) {
                        ForEach(session.shownTabs, id: \.id) { t in
                            RemoteTabChip(session: session, tab: t, selected: t.id == mode.selected, online: session.connection == .online)
                        }
                    }
                }
                .onChange(of: mode.selected, initial: true) { _, id in
                    if let id { withAnimation(.easeOut(duration: 0.25)) { proxy.scrollTo(id) } }
                }
            }
            if session.hello.canManage {
                Button { mode.askNewSession() } label: {
                    Image(systemName: "plus").font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.text2)
                        .frame(width: 32, height: 32).contentShape(Circle())
                }
                .buttonStyle(.hoverCircle())
                .disabled(session.connection != .online)
                .help(l.newSession)
                .accessibilityLabel(l.newSession)
            }
        }
        .padding(4)
        .glassEffect(.regular, in: Capsule())
    }
}

struct RemoteTabChip: View {
    @EnvironmentObject var backend: Backend
    @Environment(\.colorScheme) private var scheme
    let session: RemoteMacSession
    let tab: RemoteTab
    let selected: Bool
    let online: Bool
    @State private var hover = false
    @State private var batch = SubtaskBatch()
    var l: L { L(backend.state.lang) }

    private var live: [SubtaskBatch.Item] {
        tab.ring.map { .init(id: $0.id, running: $0.state == "running", failed: $0.state == "failed") }
    }

    var body: some View {
        // терминалы тот Mac отсюда закрыть не даст
        let closable = hover && online && !tab.readOnly && session.hello.canManage
        let ring = batch.segments(live)
        Button { RemoteMacMode.shared.select(tab.id) } label: {
            HStack(spacing: 9) {
                ZStack {
                    AgentBadge(agent: LaunchSpec.Agent(rawValue: tab.agent), size: 20).opacity(closable ? 0 : 1)
                    Button { RemoteMacMode.shared.closing = tab } label: {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).frame(width: 20, height: 20)
                            .background(Circle().fill(Ink.chip))
                    }
                    .buttonStyle(.hoverCircle(.overlay))
                    .accessibilityLabel(l.closeTab)
                    .opacity(closable ? 1 : 0)
                    .allowsHitTesting(closable)
                    .accessibilityHidden(!closable)
                }
                .frame(width: 20, height: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(tab.title.isEmpty ? l.untitled : tab.title).lineLimit(1)
                    HStack(spacing: 5) {
                        RemoteProjectIcon(session: session, icon: tab.icon, size: 12)
                        Text(tab.project).lineLimit(1).layoutPriority(-1)
                        Text("·").foregroundStyle(Ink.faint)
                        Text(tab.readOnly ? l.t("только просмотр", "view only") : RemoteMacText.routeCode(tab))
                            .foregroundStyle(tab.readOnly ? Ink.faint : tab.direct ? Ink.direct : Ink.teal).fixedSize()
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(selected ? Ink.label : Ink.faint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                ZStack {
                    if ring.isEmpty {
                        RemoteTabDot(tab: tab)
                    } else {
                        SubtaskRing(segments: ring, scheme: scheme)
                        // свободный агент с идущими подзадачами тоже с точкой, как в полосе вкладок этого Mac
                        if ["waiting", "busy", "idle"].contains(tab.status) { SessionDot(status: tab.failed != nil && tab.status == "idle" ? "failed" : tab.status, size: 6) }
                    }
                }
                .frame(width: 20, height: 20)
            }
            .font(.system(size: 12))
            .foregroundStyle(selected ? Ink.strong : Ink.muted)
            .padding(.leading, 12)
            .padding(.trailing, 14)
            // с иконкой проекта его имя и маршрут вместе в 240 не помещаются
            .frame(minWidth: 160, maxWidth: 264, minHeight: 44, maxHeight: 44)
            .background {
                Capsule().fill(selected ? Ink.thumb : hover ? Ink.chip : .clear)
                    .overlay { if selected { Capsule().strokeBorder(Ink.hairline) } }
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(([tab.title, tab.project] + [tab.failed?.text, tab.waits?.text].compactMap(\.self)).joined(separator: "\n"))
        .contextMenu {
            if RemoteMacMode.shared.session?.hello.canReview == true {
                Button(l.t("Изменения", "Changes")) {
                    RemoteMacMode.shared.select(tab.id)
                    RemoteMacMode.shared.review = .tab(tab.id)
                }
                .disabled(!online)
            }
            if tab.agent == "codex", !tab.readOnly, RemoteMacMode.shared.session?.hello.canMoveToClaude == true {
                Button(l.moveToClaude) { RemoteMacMode.shared.moving = tab }.disabled(!online)
            }
            if session.hello.canManage {
                if !tab.readOnly {
                    RemoteTabToggles(tab: tab, l: l).disabled(!online || tab.status == "exited")
                    Divider()
                }
                Button(l.closeTab + "…") { RemoteMacMode.shared.closing = tab }.disabled(!online || tab.readOnly)
            }
        }
        .onChange(of: live, initial: true) { _, now in batch.update(now) }
        .task(id: batch.hideAt) {
            guard let at = batch.hideAt else { return }
            guard (try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))) != nil else { return }
            batch.expire()
        }
    }
}

/// «Не спать» и строгий режим вкладки того Mac.
struct RemoteTabToggles: View {
    let tab: RemoteTab
    let l: L

    /// Строгий режим перезапускает сессию, поэтому сначала вопрос, когда меню или палитра уже закрылись.
    static func askStrict(_ tab: RemoteTab, _ l: L) {
        Question.later {
            guard TerminalTab.confirm(.remoteStrict(tab, l)) else { return }
            RemoteMacMode.shared.perform { try await $0.set(tab.id, strict: !tab.strict) }
        }
    }

    var body: some View {
        Toggle(isOn: Binding(get: { tab.awake }, set: { on in RemoteMacMode.shared.perform { try await $0.set(tab.id, awake: on) } })) {
            Text(l.t("Не спать", "Stay awake"))
            Text(l.t("тот Mac не уснет, пока идет сессия", "that Mac stays awake while the session runs"))
        }
        if tab.canStrict {
            Toggle(isOn: Binding(get: { tab.strict }, set: { _ in Self.askStrict(tab, l) })) {
                Text(l.t("Строгий режим", "Strict mode"))
                Text(l.t("перезапуск той же сессии", "restarts the same session"))
            }
        }
    }
}

/// Открытая вкладка: сведения, экран, то, что ждет ответа, и поле запроса.
struct RemoteTabBody: View {
    @EnvironmentObject var backend: Backend
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var session: RemoteMacSession
    let tab: RemoteTab
    @ObservedObject var feed: RemoteMacFeed
    @AppStorage(TerminalPrefs.fontKey) private var fontName = "SF Mono"
    @AppStorage(TerminalPrefs.sizeKey) private var fontSize = 13.0
    @State private var dropping = false
    @State private var preview: CodexPreview?
    @State private var previewLink: String?
    @State private var previewError = false
    var l: L { L(backend.state.lang) }

    private var online: Bool { session.connection == .online }

    var body: some View {
        // запрос без вкладки (host-run, сессия в терминале) показываем в любой: иначе его никто не увидит
        let mine = session.approvals.filter { $0.tab == tab.id || $0.tab == nil }
        let elsewhere = session.approvals.filter { $0.tab != nil && $0.tab != tab.id }
        let dark = scheme == .dark
        VStack(spacing: 10) {
            info
            ZStack {
                let theme = TerminalThemes.resolve(TerminalPrefs.colors, windowDark: dark)
                Color(nsColor: theme.background)
                if let error = feed.error {
                    Text(RemoteMacText.refusal(error, l)).font(.system(size: 13)).foregroundStyle(Color(nsColor: theme.foreground))
                } else if feed.screen == nil {
                    if online { ProgressView() }
                } else {
                    RemoteScreenView(lines: feed.lines, dark: dark,
                                     style: [theme.key, fontName, String(fontSize), TerminalPrefs.themeSelection].joined(separator: "|"),
                                     canLoadEarlier: feed.canLoadEarlier, find: feed.find, prompts: feed.prompts,
                                     onLink: openLink) { feed.loadEarlier() }
                        .opacity(online ? 1 : 0.55)
                }
            }
            .overlay(alignment: .top) {
                if feed.loadingEarlier { ProgressView().controlSize(.small).padding(8).padding(.top, feed.prompts.pinned == nil ? 0 : TerminalTab.stickyHeight) }
            }
            .overlay(alignment: .top) { if feed.error == nil { RemotePromptBar(prompts: feed.prompts, codex: tab.agent == "codex", l: l) } }
            .overlay(alignment: .topTrailing) { RemoteFindOverlay(find: feed.find) }
            .clipShape(.windowCard)
            ForEach(elsewhere, id: \.rid) { a in otherTab(a) }
            ForEach(mine, id: \.rid) { a in RemoteApprovalCard(approval: a, session: session, l: l).id(a.rid) }
            if online, let choice = feed.screen?.choice { choiceCard(choice) }
            if online, let card = feed.screen?.card { noteCard(card) }
            if tab.readOnly {
                Text(l.t("Терминал: отсюда его можно только смотреть", "A terminal: view only from here"))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.bottom, 6)
            } else {
                RemoteComposer(session: session, tab: tab, feed: feed, files: RemoteMacMode.shared.attachments(tab.id, session), l: l)
            }
        }
        .sheet(isPresented: Binding(get: { previewLink != nil }, set: { if !$0 { previewLink = nil } })) {
            VStack(alignment: .leading, spacing: 14) {
                if let preview {
                    Text(preview.name).font(.system(size: 17, weight: .semibold)).lineLimit(1).truncationMode(.middle)
                    if let image = NSImage(data: preview.data) {
                        Image(nsImage: image).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        ScrollView {
                            Text(String(decoding: preview.data, as: UTF8.self)).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                        }
                        .background(RoundedRectangle(cornerRadius: 16).fill(Ink.card))
                        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Ink.buttonBorder))
                    }
                } else if previewError {
                    Text(l.t("Файл не открылся. Отсюда видны только файлы проекта, на которые Codex сослался в ответе.",
                             "The file didn't open. Only project files that Codex linked in a reply can be viewed from here."))
                        .foregroundStyle(Ink.text2).frame(maxWidth: .infinity, maxHeight: .infinity)
                } else { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
                PillButton(title: l.t("Закрыть", "Close")) { previewLink = nil }.keyboardShortcut(.cancelAction)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }.padding(24).frame(width: 720, height: 560)
            .task(id: previewLink) {
                guard let link = previewLink else { return }
                do {
                    let result = try await session.preview(tab.id, link: link)
                    if !Task.isCancelled { preview = result }
                } catch { if !Task.isCancelled { previewError = true } }
            }
            .onDisappear { preview = nil }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let urls = urls.filter(\.isFileURL)
            guard !tab.readOnly, !urls.isEmpty else { return false }
            RemoteMacMode.shared.attachments(tab.id, session).add(urls)
            return true
        } isTargeted: { dropping = $0 }
        .overlay {
            if dropping && !tab.readOnly {
                RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.accentColor, lineWidth: 2).allowsHitTesting(false)
            }
        }
    }

    private var info: some View {
        HStack(spacing: 8) {
            if !tab.readOnly {
                Chip(background: tab.direct ? Ink.warnChip : Ink.tealChip, foreground: tab.direct ? Ink.direct : Ink.teal) {
                    Text(RemoteMacText.route(tab, l) + (tab.strict ? " · " + l.t("строго", "strict") : "")).lineLimit(1)
                }
            }
            if tab.awake {
                Chip { Image(systemName: "timer"); Text(l.t("не спит", "stays awake")) }
                    .help(l.t("\(session.mac.name) не уснет, пока идет эта сессия", "\(session.mac.name) stays awake while this session runs"))
            }
            if session.hello.canReview {
                Chip(action: { RemoteMacMode.shared.review = .tab(tab.id) }) {
                    Image(systemName: "plus.forwardslash.minus")
                    Text(l.t("изменения", "changes"))
                }
                .help(l.t("Дифф рабочей копии, в которой работает эта вкладка", "Diff of the working copy this tab works in"))
            }
            if tab.agent == "codex", !tab.readOnly, session.hello.canMoveToClaude {
                Chip(action: { RemoteMacMode.shared.moving = tab }) {
                    Image(systemName: "arrow.right.circle")
                    Text(l.t("в Claude Code", "to Claude Code"))
                }
                .fixedSize()
                .disabled(!online)
                .help(l.moveToClaude + " " + l.moveToClaudeHint)
                .accessibilityLabel(l.moveToClaude)
            }
            // место сначала чипам слева, капсула подстраивается под остаток
            Group {
                if let gauges = feed.screen?.meter.map({ RemoteGauge.all($0, l) }), !gauges.isEmpty {
                    RemoteMeterChip(gauges: gauges, l: l, compact: canCompact ? { Task { await feed.act { try await $0.send(tab.id, text: "/compact", now: false) } } } : nil)
                } else {
                    Color.clear.frame(height: 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
            .layoutPriority(-1)
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 4)
    }

    /// Текст в поле на том Mac ушел бы вместе с командой, и она перестала бы быть командой.
    private var canCompact: Bool {
        session.connection == .online && !tab.readOnly && tab.status != "exited" && ["claude", "codex", "ori"].contains(tab.agent)
            && feed.screen?.meter?.context != nil && feed.screen?.draft == nil && !feed.sending
    }

    private func otherTab(_ a: RemoteApproval) -> some View {
        Button { RemoteMacMode.shared.select(a.tab) } label: {
            HStack(spacing: 8) {
                SessionDot(status: "waiting")
                Text(l.t("Ждет ответа в другой вкладке: ", "Waiting in another tab: ") + [a.project, a.tool].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.faint)
            }
            .padding(.horizontal, 14)
            .frame(height: 34)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(12, .overlay))
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
    }

    private func openLink(_ url: URL) {
        guard let link = CodexFiles.previewLink(url.absoluteString) else {
            ProxyBrowser.shared.open(url, tab: tab, mac: session.mac)
            return
        }
        previewError = false
        preview = nil
        previewLink = link
    }

    private func choiceCard(_ c: RemoteChoice) -> some View {
        RemoteCardFrame {
            if let title = c.title { Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.muted) }
            Text(c.question).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text).textSelection(.enabled)
            FlowLayout {
                ForEach(c.options, id: \.key) { o in
                    Button(o.label.isEmpty ? o.key : o.label) { Task { await feed.act { try await $0.choose(tab.id, c, key: o.key) } } }
                        .buttonStyle(PillStyle(small: true)).disabled(feed.sending)
                }
            }
        }
    }

    private func noteCard(_ c: RemoteCard) -> some View {
        RemoteCardFrame {
            Text(c.tag).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.amber)
            Text(c.headline).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text).textSelection(.enabled)
            if let detail = c.detail { ScrollView { MarkdownText(text: detail, size: 12).frame(maxWidth: .infinity, alignment: .leading) }.frame(maxHeight: 160) }
            FlowLayout {
                ForEach(c.options, id: \.key) { o in
                    Button(o.label.isEmpty ? o.key : o.label) { Task { await feed.act { try await $0.press(tab.id, c, key: o.key) } } }
                        .buttonStyle(PillStyle(small: true)).disabled(feed.sending)
                }
            }
        }
    }
}

/// Карточка под экраном: то, на что агент ждет ответа.
struct RemoteCardFrame<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8, content: content)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Ink.card))
            .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(Ink.modeOnBorder))
    }
}

/// Запрос разрешения, вопрос или план с того Mac. Сочетаний клавиш у кнопок нет: Enter в поле запроса рядом, и случайное
/// нажатие разрешило бы команду.
struct RemoteApprovalCard: View {
    let approval: RemoteApproval
    @ObservedObject var session: RemoteMacSession
    let l: L
    @State private var busy = false
    @State private var error: String?
    /// Выбранные варианты по номеру вопроса и свой текст.
    @State private var picked: [Int: Set<String>] = [:]
    @State private var own: [Int: String] = [:]
    @State private var note = ""

    private var questions: [RemoteQuestion] { RemoteQuestion.parse(approval.text) }

    var body: some View {
        card.onAppear {
            guard Demo.active else { return }
            for (i, q) in questions.enumerated() { picked[i] = Set(q.options.prefix(q.multiSelect ? 2 : 1).map(\.label)) }
        }
    }

    private var card: some View {
        RemoteCardFrame {
            HStack(spacing: 8) {
                SessionDot(status: "waiting")
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text)
                Spacer(minLength: 8)
                Text([approval.project, approval.title].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(1)
            }
            switch approval.kind {
            case "question" where !questions.isEmpty: questionBody
            case "plan":
                scrolling(height: 260) { MarkdownText(text: approval.text, size: 12) }
                TextField(l.t("Что поправить, если отклоняешь", "What to change, if you reject it"), text: $note).textFieldStyle(.roundedBorder)
                buttons(allow: l.t("Принять план", "Approve plan"), message: note)
            default:
                if !approval.note.isEmpty { Text(approval.note).font(.system(size: 12)).foregroundStyle(Ink.text2) }
                scrolling(height: 140) {
                    Text(approval.text).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.text).textSelection(.enabled)
                }
                buttons(allow: l.t("Разрешить", "Allow"), message: nil)
            }
            if approval.cut {
                Text(l.t("Показано не все: целиком запрос виден на том Mac", "Not everything is shown: the full request is on the other Mac"))
                    .font(.system(size: 12)).foregroundStyle(Ink.amber)
            }
            if !approval.warning.isEmpty { Text(approval.warning).font(.system(size: 12)).foregroundStyle(Ink.red) }
            if let error { Text(RemoteMacText.refusal(error, l)).font(.system(size: 12)).foregroundStyle(Ink.red) }
        }
    }

    private var title: String {
        switch approval.kind {
        case "question": l.t("Агент спрашивает", "The agent asks")
        case "plan": l.t("План на проверку", "A plan to review")
        default: l.t("Нужно разрешение: ", "Permission needed: ") + approval.tool
        }
    }

    private func scrolling<V: View>(height: CGFloat, @ViewBuilder _ content: () -> V) -> some View {
        ViewThatFits(in: .vertical) {
            content().frame(maxWidth: .infinity, alignment: .leading)
            ScrollView { content().frame(maxWidth: .infinity, alignment: .leading) }
        }
        .frame(maxHeight: height)
        .fixedSize(horizontal: false, vertical: true)
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Ink.field))
    }

    private func buttons(allow: String, message: String?) -> some View {
        HStack(spacing: 8) {
            Spacer()
            Button(l.t("Отклонить", "Deny")) { send(allow: false, message: message) }.buttonStyle(PillStyle(small: true))
            Button(allow) { send(allow: true) }.buttonStyle(PillStyle(prominent: true, small: true))
        }
        .disabled(busy || session.connection != .online)
    }

    @ViewBuilder private var questionBody: some View {
        let answers = RemoteQuestion.answers(questions, picked: picked, own: own)
        // вопросы целиком: терминал над карточкой иначе сжимает текст в одну строку с многоточием. Не влезают
        // в окно: прокрутка внутри карточки, а поле ввода и кнопки остаются на месте
        ViewThatFits(in: .vertical) {
            questionList.frame(maxWidth: .infinity, alignment: .leading)
            ScrollView { questionList.frame(maxWidth: .infinity, alignment: .leading) }
        }
        .frame(maxHeight: 420)
        .fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 8) {
            Spacer()
            Button(l.t("Не отвечать", "Dismiss")) { send(allow: false) }.buttonStyle(PillStyle(small: true))
            Button(l.t("Ответить", "Answer")) { send(allow: true, answers: answers) }
                .buttonStyle(PillStyle(prominent: true, small: true)).disabled(answers == nil)
        }
        .disabled(busy || session.connection != .online)
    }

    private var questionList: some View {
        VStack(alignment: .leading, spacing: 8) {
            ForEach(Array(questions.enumerated()), id: \.offset) { i, q in
                VStack(alignment: .leading, spacing: 6) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(q.question).font(.system(size: 13)).foregroundStyle(Ink.text).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        if q.multiSelect, q.options.count > 1 {
                            Text(l.t("Можно выбрать несколько", "You can pick several")).font(.system(size: 11)).foregroundStyle(Ink.muted)
                        }
                    }
                    FlowLayout {
                        ForEach(q.options, id: \.label) { o in
                            let on = picked[i]?.contains(o.label) == true
                            Button {
                                if q.multiSelect {
                                    picked[i, default: []].formSymmetricDifference([o.label])
                                } else {
                                    picked[i] = on ? [] : [o.label]
                                    own[i] = nil
                                }
                            } label: {
                                // квадрат с галочкой: можно несколько, круг: один
                                Label(o.label, systemImage: q.multiSelect ? (on ? "checkmark.square.fill" : "square")
                                                                          : (on ? "largecircle.fill.circle" : "circle"))
                            }
                            .buttonStyle(ChipStyle(on: on))
                            .help(o.description)
                            .accessibilityAddTraits(on ? .isSelected : [])
                        }
                    }
                    // пояснения вариантов под кнопками, как в самом Claude Code: без них выбор только по названию
                    let explained = q.options.filter { !$0.description.isEmpty }
                    if !explained.isEmpty {
                        VStack(alignment: .leading, spacing: 3) {
                            ForEach(explained, id: \.label) { o in
                                (Text(o.label).foregroundStyle(Ink.text2).fontWeight(.medium) + Text(" — " + o.description))
                                    .font(.system(size: 12)).foregroundStyle(Ink.muted).textSelection(.enabled)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    TextField(l.t("Свой ответ", "Your own answer"), text: Binding(get: { own[i] ?? "" }, set: { text in
                        own[i] = text
                        if !q.multiSelect && !text.isEmpty { picked[i] = [] }
                    }))
                    .textFieldStyle(.roundedBorder)
                }
            }
        }
    }

    private func send(allow: Bool, answers: [String: String]? = nil, message: String? = nil) {
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                try await session.answer(approval.rid, allow: allow, answers: answers, message: message)
            } catch RemoteMacError.refused("gone") {
                // ответили в другом месте, карточка уже ушла
            } catch RemoteMacError.refused(let code) {
                error = code
            } catch {
                self.error = "link"
            }
        }
    }
}

/// Вопрос AskUserQuestion из текста запроса.
struct RemoteQuestion: Equatable {
    struct Option: Equatable {
        var label: String
        var description: String
    }
    var question: String
    var options: [Option]
    var multiSelect: Bool

    static func parse(_ text: String) -> [RemoteQuestion] {
        let raw = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [[String: Any]] ?? []
        return raw.compactMap { o in
            guard let q = o["question"] as? String, !q.isEmpty else { return nil }
            let options = (o["options"] as? [[String: Any]] ?? []).compactMap { x in
                (x["label"] as? String).map { Option(label: $0, description: x["description"] as? String ?? "") }
            }
            return RemoteQuestion(question: q, options: options, multiSelect: o["multiSelect"] as? Bool ?? false)
        }
    }

    /// Ответы в порядке вариантов, свой текст в конце. nil: ответили не на все.
    static func answers(_ questions: [RemoteQuestion], picked: [Int: Set<String>], own: [Int: String]) -> [String: String]? {
        var out: [String: String] = [:]
        for (i, q) in questions.enumerated() {
            let chosen = q.options.map(\.label).filter { picked[i]?.contains($0) == true }
            let text = (own[i] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let all = chosen + (text.isEmpty ? [] : [text])
            guard !all.isEmpty else { return nil }
            out[q.question] = all.joined(separator: ", ")
        }
        return out
    }
}
