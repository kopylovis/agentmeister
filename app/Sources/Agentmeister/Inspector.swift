import AppKit
import SwiftUI

/// Правая панель рассказывает о том, что в центре окна: о вкладке, об экране проекта или о проекте сессии, чье превью
/// открыто. Вкладку под превью не показывает: «Забыть» и «Перезапуск» достались бы сессии, которой не видно.
struct InspectorView: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState

    var l: L { L(lang) }

    var body: some View {
        if let path = ui.projectScreen {
            ProjectPanel(path: path).id(path)
        } else if let id = ui.sessionPreview {
            if let path = backend.state.project(ofSession: id)?.path {
                ProjectPanel(path: path).id(path)
                    // на экране проекта его данные берет сам экран, а превью их не читает
                    .task(id: path) { await ProjectInfo.shared.reload(path) }
            } else {
                ContentUnavailableView(l.t("Сессия не из папки проектов", "The session isn't from the projects folder"), systemImage: "sidebar.right")
            }
        } else if let tab = workspace.visibleTab {
            TabInspector(tab: tab)
        } else {
            ContentUnavailableView(l.noTabs, systemImage: "sidebar.right")
        }
    }
}

/// Панель сессии: заголовок со статусом, затем сворачиваемые секции. Маршрут цепочкой от агента до выхода,
/// действия плитками с подписями, изменения рабочей копии, бэклог и host-run.
struct TabInspector: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var tab: TerminalTab
    @ObservedObject private var backlog = Backlog.shared
    @AppStorage("restartWithUpdate") private var withUpdate = true
    /// Свернутые секции через запятую: route, actions, changes, backlog, hostrun.
    @AppStorage("inspector.collapsed") private var collapsed = ""
    /// Git и бэклог проекта вкладки из app-state project. Обновляются при смене вкладки и раз в минуту.
    @State private var project: ProjectData?
    /// Папка, для которой показан project. tab в замыкании остается вкладкой, с которой его создали, а это меняется.
    @State private var projectPath = ""
    /// Изменения рабочей копии: git status раз в 5 секунд, пока окно впереди и секция развернута.
    @State private var changes: GitChanges.Snapshot?
    /// Папка, для которой снят changes.
    @State private var changesPath = ""
    @Environment(\.appearsActive) private var appearsActive

    /// От чего зависит опрос: сменилось что-то одно, и он начинается заново.
    private struct ChangesPoll: Equatable {
        let path: String
        let active: Bool
        var open = true
        /// Бэклог поменяли из приложения (Backlog.revision).
        var revision = 0
    }

    private func folded(_ section: String) -> Bool { collapsed.split(separator: ",").contains(Substring(section)) }

    var l: L { L(backend.state.lang) }

    var body: some View {
        let saved = backend.state.session(id: tab.sessionId)
        let claude = tab.spec.utility == nil && tab.spec.agent == .claude
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                InspectorSection(title: l.route, open: open("route")) {
                    RouteChain(nodes: routeNodes, direct: !tab.spec.proxied)
                }

                InspectorSection(title: l.t("Действия", "Actions"), open: open("actions")) {
                    actionTiles(claude: claude)
                }

                if tab.spec.utility == nil, let changes {
                    let numbers = DiffColumns(changes.files)
                    InspectorSection(title: l.t("Изменения", "Changes"), open: open("changes")) {
                        if !changes.files.isEmpty {
                            Text("\(changes.files.count)").foregroundStyle(Ink.faint)
                            Spacer(minLength: 4)
                            numbers.cells(numbers.totalAdded, numbers.totalRemoved)
                        }
                    } content: {
                        ChangesList(snapshot: changes, numbers: numbers, l: l)
                    }
                }

                let todos = (project?.todos ?? []).filter { !$0.done }
                if tab.spec.utility == nil, !todos.isEmpty {
                    InspectorSection(title: l.t("Бэклог", "Backlog"), open: open("backlog")) {
                        Text("\(todos.count)").foregroundStyle(Ink.faint)
                    } content: {
                        VStack(alignment: .leading, spacing: 1) {
                            ForEach(todos.prefix(6), id: \.self) { BacklogRow(item: $0, path: tab.spec.projectPath) }
                        }
                        .padding(.horizontal, -4)
                    }
                }

                if let h = backend.state.hostRun {
                    let own = !backend.state.hostCommands(in: tab.spec.projectPath).isEmpty
                    InspectorSection(title: "host-run", open: open("hostrun")) {
                        Spacer(minLength: 4)
                        GlowDot(color: h.running ? Ink.tealDot : Ink.amberDot, size: 6)
                    } content: {
                        VStack(alignment: .leading, spacing: 6) {
                            HostRunRows(path: tab.spec.projectPath)
                            if !own || !h.running {
                                Text(h.running ? l.t("Исполнитель работает", "The runner is running") : l.t("Исполнитель не запущен", "The runner isn't running"))
                                    .foregroundStyle(h.running ? Ink.teal : Ink.amber)
                            }
                            HStack(spacing: 4) {
                                Text(own ? l.t("Всего в белом списке: \(h.commands).", "\(h.commands) in the allowlist in total.")
                                     : l.commands(h.commands) + l.t(" в белом списке.", " in the allowlist."))
                                    .foregroundStyle(Ink.muted)
                                SettingsLink {
                                    Text(l.t("Открыть", "Open")).foregroundStyle(Ink.link)
                                }
                                .buttonStyle(.textLink)
                                .simultaneousGesture(TapGesture().onEnded { UserDefaults.standard.set("proxy", forKey: "settingsSection") })
                            }
                        }
                    }
                }
                Rectangle().fill(Ink.hairline).frame(height: 1)
            }
            .font(.system(size: 12))
        }
        .scrollIndicators(.never)
        // демо inspector-scroll: панель прокручена до середины, секции видны и под шапкой, и под нижней полосой. В host-run
        // до конца, где эта секция
        .defaultScrollAnchor(!Demo.active ? .top : Demo.scene == "inspector-scroll" ? .center : Demo.scene == "host-run" ? .bottom : .top)
        // шапка стоит на месте, секции уходят под нее размытыми, как строки под шапкой проектов слева
        .safeAreaBar(edge: .top, spacing: 0) {
            header(title: saved?.title.isEmpty == false ? saved!.title : tab.title,
                   branch: project?.git?.branch ?? saved?.branch)
                .frame(maxWidth: .infinity, alignment: .leading)
                .blurBar(edge: .top)
        }
        // снизу полоса размытия: строки растворяются у скругленного края карточки, а не срезаются им
        .safeAreaBar(edge: .bottom, spacing: 0) {
            Color.clear.frame(height: 20).frame(maxWidth: .infinity).blurBar(edge: .bottom)
        }
        .task(id: ChangesPoll(path: tab.spec.projectPath, active: appearsActive, open: !folded("changes"))) {
            let path = tab.spec.projectPath
            if changesPath != path {
                changes = nil
                changesPath = path
            }
            guard tab.spec.utility == nil else { return }
            while !Task.isCancelled {
                let now = await Task.detached(priority: .utility) { GitChanges.snapshot(at: path) }.value
                if Task.isCancelled { return }
                if changes != now { changes = now }
                // окно позади: снимок есть, дальше опрос стоит до возврата окна вперед (task перезапустится)
                if !appearsActive { return }
                // секция свернута: в ее заголовке только итог, часто его считать незачем
                try? await Task.sleep(for: .seconds(folded("changes") ? 30 : 5))
            }
        }
        .task(id: ChangesPoll(path: tab.spec.projectPath, active: appearsActive, revision: backlog.revision)) {
            let path = tab.spec.projectPath
            // ветка и бэклог прошлого проекта не должны стоять под новой вкладкой, пока грузится ее проект
            if projectPath != path { project = nil }
            projectPath = path
            while !Task.isCancelled {
                if tab.spec.utility == nil {
                    let fresh: ProjectData? = await Backend.json(["app-state", "project", path])
                    if Task.isCancelled { return }
                    if let fresh { project = fresh }
                }
                if !appearsActive { return }
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    /// Заголовок сессии, под ним статус процесса и ветка.
    private func header(title: String, branch: String?) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .lineLimit(3)
                .textSelection(.enabled)
            HStack(spacing: 6) {
                if tab.asleep {
                    SessionDot(status: "asleep", size: 8)
                } else {
                    GlowDot(color: tab.running ? Ink.tealDot : Ink.amberDot, size: 6)
                }
                if let sleep = tab.sleepText(l, short: true) {
                    Text(sleep).foregroundStyle(Ink.muted).help(tab.sleepText(l) ?? "")
                } else if tab.running {
                    TimelineView(.periodic(from: .now, by: 30)) { context in
                        Text(l.t("Работает ", "Running ") + l.duration(context.date.timeIntervalSince(tab.startedAt)))
                    }
                    .foregroundStyle(Ink.teal)
                } else {
                    Text(l.exited.prefix(1).uppercased() + l.exited.dropFirst() + (tab.exitCode.map { ", \($0)" } ?? ""))
                        .foregroundStyle(Ink.direct)
                }
                Spacer(minLength: 6)
                if let branch, !branch.isEmpty {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.branch").font(.system(size: 10))
                        Text(branch).font(.system(size: 11, design: .monospaced)).lineLimit(1).truncationMode(.middle)
                    }
                    .foregroundStyle(Ink.faint)
                    .help(branch)
                }
            }
            .font(.system(size: 11.5))
        }
        .padding(.horizontal, 12)
        .padding(.top, 16)
        .padding(.bottom, 14)
    }

    /// Узлы маршрута: агент, затем песочница, mihomo и выход для proxy или одно прямое подключение.
    private var routeNodes: [RouteChain.Node] {
        let agent = RouteChain.Node(title: agentName, detail: agentModel ?? "")
        guard tab.spec.proxied else {
            return [agent, .init(title: l.t("Напрямую", "Direct connection"), detail: l.t("без песочницы", "no sandbox"), color: Ink.direct)]
        }
        let proxy = backend.state.proxy
        let exit = proxy?.exitHop(for: tab.spec.subscription)
        let port = proxy?.port(for: tab.spec.subscription) ?? proxy?.port ?? 17890
        // цепочка: подписка вкладки выходит в сеть через серверы другой, промежуточное звено перед выходом
        let relay = tab.spec.subscription.flatMap { name in proxy?.subscriptions?.first { $0.name == name }?.via }
        let relayNode: [RouteChain.Node] = relay.map { via in
            [.init(title: l.t("через \(via)", "via \(via)"), detail: proxy?.exitHop(for: via)?.title ?? "")]
        } ?? []
        return [agent,
                tab.spec.agent == .agy && tab.spec.utility == nil
                    // agy идет без sandbox-exec agentmeister: команды держит его песочница, в mihomo его ведут переменные
                    ? .init(title: l.t("песочница agy", "agy sandbox"), detail: l.t("proxy через переменные", "proxy via env"))
                    : tab.spec.strictSandbox
                    ? .init(title: l.t("sandbox-exec, строго", "sandbox-exec, strict"), detail: l.t("без прямой сети и DNS", "no direct network or DNS"))
                    : tab.spec.agent == .claude && tab.spec.utility == nil
                    ? .init(title: "sandbox-exec", detail: l.t("80 и 443 только через mihomo", "80 and 443 only via mihomo"))
                    : .init(title: "sandbox-exec", detail: l.t("без прямой сети", "no direct network")),
                .init(title: "mihomo", detail: "127.0.0.1:\(port)", mono: true)] + relayNode +
               [.init(title: exit?.title ?? "proxy", detail: exit?.ip ?? "", color: Ink.teal, mono: true)]
    }

    private func actionTiles(claude: Bool) -> some View {
        let tiles = tileList(claude: claude)
        let rows = stride(from: 0, to: tiles.count, by: 2).map { Array(tiles[$0..<min($0 + 2, tiles.count)]) }
        return Grid(horizontalSpacing: 6, verticalSpacing: 6) {
            ForEach(rows.indices, id: \.self) { i in
                GridRow {
                    ForEach(rows[i].indices, id: \.self) { j in rows[i][j] }
                    if rows[i].count == 1 { Color.clear.gridCellUnsizedAxes([.horizontal, .vertical]) }
                }
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    /// Плитки по виду вкладки: Slim только у сессии Claude с id, Forget только у Claude.
    private func tileList(claude: Bool) -> [ActionTile] {
        var tiles: [ActionTile] = [
            ActionTile(icon: "arrow.clockwise", title: l.t("Перезапуск", "Restart"),
                       hint: l.t("та же сессия, с того же места", "same session, picks up where it stopped"),
                       highlighted: !tab.open,
                       toggle: claude ? $withUpdate : nil, toggleTitle: l.t("сначала обновить", "update first")) {
                tab.askRestart()
            }
        ]
        if claude && tab.sessionId != nil {
            tiles.append(ActionTile(icon: "arrow.down.right.and.arrow.up.left", title: l.slim,
                                    hint: l.t("убрать старые скриншоты и длинные выводы", "drop old screenshots and long outputs")) {
                tab.askSlim()
            })
        }
        if tab.spec.utility == nil {
            tiles.append(ActionTile(icon: "sparkles", title: l.t("С чистого листа", "Fresh start"),
                                    hint: l.t("пустой контекст, эта сессия останется в /resume", "empty context, this one stays in /resume")) {
                tab.askFresh()
            })
        }
        if claude {
            tiles.append(ActionTile(icon: "trash", title: l.forget,
                                    hint: l.t("удалить без следа и открыть чистую", "delete without a trace, open a clean one"),
                                    destructive: true) {
                tab.askForget()
            })
        }
        return tiles
    }

    /// Привязка к свернутости секции, хранится в inspector.collapsed.
    private func open(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !folded(id) },
            set: { isOpen in
                var set = Set(collapsed.split(separator: ",").map(String.init))
                if isOpen { set.remove(id) } else { set.insert(id) }
                collapsed = set.sorted().joined(separator: ",")
            })
    }

    private var agentName: String {
        guard tab.spec.utility == nil else { return "agentmeister" }
        return tab.spec.agent.name
    }

    /// Модель из флагов вкладки, иначе из настроек агента.
    private var agentModel: String? {
        guard tab.spec.utility == nil else { return nil }
        return tab.spec.modelFlag ?? (backend.state.models?[tab.spec.agent.rawValue] ?? nil)
    }
}

/// Секция инспектора: строка с шевроном сворачивает ее, справа счетчик или статус. Сверху тонкая линия.
struct InspectorSection<Trailing: View, Content: View>: View {
    let title: String
    @Binding var open: Bool
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var content: () -> Content

    init(title: String, open: Binding<Bool>, @ViewBuilder trailing: @escaping () -> Trailing, @ViewBuilder content: @escaping () -> Content) {
        self.title = title
        self._open = open
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Rectangle().fill(Ink.hairline).frame(height: 1)
            Button {
                withAnimation(.snappy(duration: 0.2)) { open.toggle() }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(Ink.faint)
                        .rotationEffect(.degrees(open ? 90 : 0))
                        .frame(width: 10)
                    Text(title).font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.text)
                    trailing()
                }
                .font(.system(size: 11))
                .padding(.horizontal, 12)
                .padding(.vertical, 9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(0))
            if open {
                content()
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

extension InspectorSection where Trailing == EmptyView {
    init(title: String, open: Binding<Bool>, @ViewBuilder content: @escaping () -> Content) {
        self.init(title: title, open: open, trailing: { EmptyView() }, content: content)
    }
}

/// Маршрут цепочкой: точки на линии сверху вниз, последняя залита. Прямое подключение рисуется пунктиром.
struct RouteChain: View {
    struct Node: Hashable {
        var title: String
        var detail: String
        var color: Color = Ink.text
        var mono = false
    }
    let nodes: [Node]
    var direct = false

    var body: some View {
        let accent = direct ? Ink.direct : Ink.tealDot
        VStack(alignment: .leading, spacing: 0) {
            ForEach(nodes.indices, id: \.self) { i in
                let last = i == nodes.count - 1
                HStack(alignment: .top, spacing: 8) {
                    ZStack(alignment: .top) {
                        if !last {
                            VLine()
                                .stroke(accent.opacity(direct ? 1 : 0.55), style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: direct ? [3, 3] : []))
                                .frame(width: 2)
                                .padding(.top, 12)
                        }
                        Circle()
                            .strokeBorder(accent, lineWidth: 2)
                            .background(Circle().fill(last ? accent : Ink.card))
                            .frame(width: 10, height: 10)
                            .padding(.top, 2)
                    }
                    .frame(width: 14)
                    .frame(maxHeight: .infinity, alignment: .top)
                    (Text(nodes[i].title).fontWeight(.medium).foregroundColor(nodes[i].color)
                     + Text(nodes[i].detail.isEmpty ? "" : "  " + nodes[i].detail)
                        .font(nodes[i].mono ? .system(size: 11, design: .monospaced) : .system(size: 11))
                        .foregroundColor(Ink.faint))
                        .textSelection(.enabled)
                        .padding(.bottom, last ? 0 : 10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Ink.card))
    }
}

/// Вертикальная линия по центру рамки.
struct VLine: Shape {
    func path(in rect: CGRect) -> Path {
        Path { p in
            p.move(to: CGPoint(x: rect.midX, y: rect.minY))
            p.addLine(to: CGPoint(x: rect.midX, y: rect.maxY))
        }
    }
}

/// Плитка действия: значок и название, под ними что действие делает. Клик по плитке запускает действие,
/// переключатель внутри (у Restart) работает отдельно.
struct ActionTile: View {
    let icon: String
    let title: String
    let hint: String
    var destructive = false
    var highlighted = false
    var toggle: Binding<Bool>? = nil
    var toggleTitle = ""
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        VStack(alignment: .leading, spacing: 3) {
            // плитки в два столбца узкие: русское название переносится на вторую строку, а одно длинное слово
            // чуть сжимается, но не обрезается
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Image(systemName: icon).font(.system(size: 11, weight: .semibold)).frame(width: 14)
                Text(title).font(.system(size: 12, weight: .semibold))
                    .lineLimit(2)
                    .minimumScaleFactor(0.85)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .foregroundStyle(destructive ? Ink.red : Ink.text)
            Text(hint)
                .font(.system(size: 11))
                .foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
            if let toggle {
                Toggle(isOn: toggle) {
                    Text(toggleTitle).font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .padding(.top, 3)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(shape.fill(hover ? (destructive ? Ink.redChip : Ink.hover) : Ink.card))
        .overlay(shape.strokeBorder(highlighted ? Color.accentColor : hover ? (destructive ? Ink.redBorder : Ink.buttonBorder) : .clear))
        .contentShape(shape)
        .onTapGesture(perform: action)
        .onHover { hover = $0 }
        .pointerStyle(.link)
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isButton)
        .accessibilityAction(.default, action)
    }
}

// MARK: - Новая сессия
