import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct Sidebar: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var liveSessions = LiveSessions.shared
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @State private var expanded: Set<String> = []
    /// Проект, который сейчас тащат. Тащить можно только проект с вкладками.
    @State private var dragging: String?
    @AppStorage("layout.projectsOpen") private var projectsOpen = true

    var l: L { L(backend.state.lang) }

    var body: some View {
        // список проектов во всю высоту карточки, шапка и режимы лежат поверх него барами: строки уходят под них
        // и размываются краевым эффектом, а у режимов свой стеклянный фон
        Group {
            if projectsOpen {
                projectList
                    .transition(.opacity.combined(with: .move(edge: .top)))
            } else {
                Color.clear
            }
        }
        // без .clipped(): обрезка по краю шапки убирала строки из-под нее, и размывать там было нечего
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // флаг хранится в UserDefaults, и withAnimation у заголовка до него не доходит: анимация по значению
        .animation(.snappy(duration: 0.28), value: projectsOpen)
        .safeAreaBar(edge: .top, spacing: 0) {
            VStack(spacing: 0) {
                // место под светофор, кнопка свертывания теперь в шапке средней карточки
                Color.clear
                    .frame(height: 40)
                    .frame(maxWidth: .infinity)
                    .background(WindowDragArea())
                MacSwitcher().padding(.horizontal, 10).padding(.bottom, 8)
                HStack(spacing: 6) {
                    CollapsibleHeader(title: l.projects, open: $projectsOpen, summary: openSummary, alwaysShowSummary: true)
                    Button(action: backend.refreshProjects) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(Ink.muted)
                            .frame(width: 22, height: 22)
                    }
                    .buttonStyle(.hover(6))
                    .help(l.t("Обновить проекты", "Refresh projects"))
                    .accessibilityLabel(l.t("Обновить проекты", "Refresh projects"))
                }
                .padding(.horizontal, 18)
                .padding(.bottom, 4)
            }
            // строки под светофором и заголовком размыты
            .blurBar(edge: .top)
        }
        .safeAreaBar(edge: .bottom, spacing: 0) { SidebarFooter() }
        .onAppear { expandOpenProjects() }
        .onChange(of: workspace.selected) { expandOpenProjects() }
    }

    /// "3 open, 1 waiting": вкладки этого окна и сессии из реестра Claude Code, открытые где угодно, в iTerm2
    /// тоже. Реестр знает и наши вкладки, поэтому вкладка с известной сессией считается один раз.
    /// В раскрытой группе ноль не показываем.
    private var openSummary: String {
        let (tabs, others) = workspace.openSessions()
        let open = tabs.count + others.count
        let waiting = tabs.filter { $0.status == "waiting" }.count + others.filter { $0.status == "waiting" }.count
        if open == 0 && projectsOpen { return "" }
        var text = l.t("открыто \(open)", "\(open) open")
        if waiting > 0 { text += l.t(waiting == 1 ? ", ждет 1" : ", ждут \(waiting)", ", \(waiting) waiting") }
        return text
    }

    /// Список проектов на ScrollView, а не на List: List на Mac построен на NSTableView, и на macOS 26.6 его строки
    /// уходили в бесконечный пересчет ограничений (NSTableCellView setFrameSize -> NSHostingView setNeedsUpdate),
    /// AppKit бросал исключение и приложение падало при запуске. Рельса на ScrollView при этом работала.
    private var projectList: some View {
        // порядок проектов считается один раз за перерисовку: он нужен и списку, и анимации перестановки
        let projects = workspace.sidebarProjects(backend.state)
        return ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                ForEach(projects) { project in
                    let sessions = backend.state.sessions(in: project).prefix(6)
                    VStack(alignment: .leading, spacing: 2) {
                        ProjectRow(project: project, disclosure: sessions.isEmpty ? nil : binding(for: project))
                        if !sessions.isEmpty && expanded.contains(project.path) {
                            ForEach(sessions) { session in
                                // точка статуса сессии под иконкой проекта, как было в List
                                SessionRow(session: session, project: project)
                                    .padding(.leading, 26)
                            }
                        }
                    }
                    // двигаются только проекты с вкладками: порядок повторяет полосу вкладок
                    .onDrag {
                        ReorderDrop.began = Date()
                        dragging = workspace.hasTabs(in: project, state: backend.state) ? project.path : nil
                        return NSItemProvider(object: project.path as NSString)
                    }
                    .onDrop(of: [.text], delegate: ReorderDrop(target: project.path, dragging: $dragging) { from, to in
                        workspace.moveProject(from, to: to, state: backend.state)
                    })
                }
                if let error = backend.lastError {
                    Label(error, systemImage: "exclamationmark.triangle")
                        .foregroundStyle(Ink.amber)
                        .font(.caption)
                        .padding(.horizontal, 8)
                        .padding(.top, 8)
                }
            }
            .padding(.horizontal, 4)
            .padding(.vertical, 4)
            .animation(.snappy, value: projects.map(\.path))
        }
        .scrollIndicators(.automatic)
    }

    private func binding(for project: AppState.Project) -> Binding<Bool> {
        Binding(get: { expanded.contains(project.path) },
                set: { if $0 { expanded.insert(project.path) } else { expanded.remove(project.path) } })
    }

    private func expandOpenProjects() {
        // продолжение открывается в папке сессии, это бывает подпапка проекта
        if let path = workspace.current?.spec.projectPath { expanded.insert(backend.state.project(containing: path)?.path ?? path) }
    }
}

/// Режимы в боковой панели сеткой в две колонки: переключают их редко, а место нужно проектам.
struct ModeGrid<Tile: View>: View {
    let keys: [String]
    @ViewBuilder let tile: (String) -> Tile

    var body: some View {
        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 2), spacing: 4) {
            ForEach(keys, id: \.self) { tile($0) }
        }
    }
}

/// Режим в сетке: точка состояния и имя, описание в подсказке. Нажимается вся плитка.
struct ModeTile: View {
    let name: String
    let on: Bool
    let hint: String
    let l: L
    /// Включен, но работать не может: переводу не дали ключ.
    var warning = false
    let toggle: () -> Void
    @Environment(\.isEnabled) private var enabled

    var body: some View {
        Button(action: toggle) {
            HStack(spacing: 7) {
                Circle()
                    .fill(dot)
                    .frame(width: 7, height: 7)
                Text(name)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(on ? Ink.modeOn : Ink.text2)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 9).fill(on ? Ink.modeOnBg : Ink.modeOffBg))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(on ? Ink.modeOnBorder : Ink.modeOffBorder))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(9, .overlay))
        .help(tooltip)
        .accessibilityLabel("\(name), \(hint)")
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private var dot: Color {
        guard on else { return Ink.dotOff }
        return warning ? Ink.amberDot : Color.accentColor
    }

    private var tooltip: String {
        let state = !enabled ? (on ? l.t("Включен", "On") : l.t("Выключен", "Off"))
            : on ? l.t("Включен, клик выключает", "On, click to turn off") : l.t("Выключен, клик включает", "Off, click to turn on")
        return [l.modeTitle(name), hint, state].joined(separator: "\n")
    }
}

/// Строка под режимами: значок, текст и стрелка, нажимается целиком.
struct FooterRow<Content: View>: View {
    var arrow = true
    @ViewBuilder let content: () -> Content

    var body: some View {
        HStack(spacing: 8) {
            content()
            Spacer(minLength: 4)
            if arrow { Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.faint) }
        }
        .font(.system(size: 12))
        .foregroundStyle(Ink.muted)
        .lineLimit(1)
        .padding(.horizontal, 6)
        .frame(height: 28)
        .contentShape(Rectangle())
    }
}

/// Низ боковой панели: режимы капсулами и состояние host-run.
struct SidebarFooter: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var updates = Updates.shared
    /// Список режимов проявляется после того, как встал на место.
    @State private var listShown = false
    @AppStorage("layout.modesOpen") private var modesOpen = true

    var l: L { L(backend.state.lang) }

    private func footerRow<Content: View>(@ViewBuilder _ content: @escaping () -> Content) -> some View { FooterRow(content: content) }

    /// То же описание для узкой панели проектов (RailStatusButton).
    /// translateKey: есть ли ключ перевода на том Mac, чьи это режимы.
    static func hint(_ key: String, _ l: L, translateKey: Bool? = nil) -> String {
        switch key {
        case "humanize": return l.t("текст без примет ИИ", "writing without AI tells")
        case "translate":
            let key = ShortcutStore.shared.label(.translateInput)
            return translateKey ?? TranslateKey.saved ? l.t("\(key) переводит ввод", "\(key) translates the input") : l.t("\(key), нет ключа", "\(key), no key")
        case "guard": return l.t("спросит об опасном", "asks if it looks risky")
        case "notify": return l.t("скажет, что агент ждет", "pings when an agent waits")
        case "buildlog": return l.t("выжимка длинных сборок", "digest of long builds")
        case "lid": return l.t("не уснет под крышкой", "awake with the lid closed")
        default: return ""
        }
    }

    /// Порядок из макета. Режимы, которых нет в ответе app-state, не показываются.
    static let order = ["humanize", "translate", "guard", "notify", "buildlog", "lid"]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CollapsibleHeader(title: l.modes, open: $modesOpen,
                              summary: Self.order.filter { backend.state.modes[$0] == true }.joined(separator: " · "),
                              animated: false)
            if modesOpen {
            ModeGrid(keys: Self.order.filter { backend.state.modes[$0] != nil }) { key in
                let on = backend.state.modes[key] ?? false
                ModeTile(name: key, on: on, hint: Self.hint(key, l), l: l, warning: key == "translate" && !TranslateKey.saved) { backend.setMode(key, on: !on) }
            }
            // проявляется сам, раскладка вокруг меняется сразу (см. transaction ниже)
            .opacity(listShown ? 1 : 0)
            .onAppear { withAnimation(.easeOut(duration: 0.18)) { listShown = true } }
            .onDisappear { listShown = false }
            }
            VStack(spacing: 0) {
                if let h = backend.state.hostRun {
                    // вся строка ведет в настройки host-run со списком команд
                    SettingsLink {
                        footerRow {
                            GlowDot(color: h.dot)
                            Text(h.running ? h.status(l) + " · " + l.commands(h.commands) : h.status(l))
                        }
                    }
                    .buttonStyle(.hover(8, .overlay))
                    .simultaneousGesture(TapGesture().onEnded { UserDefaults.standard.set("proxy", forKey: "settingsSection") })
                    .help(l.t("Настройки host-run и список команд", "host-run settings and its command list"))
                }
                // в демо Sparkle не запущен, строка обновлений там все равно видна для снимка
                if updates.available || Demo.active {
                    if let version = updates.ready {
                        Button { updates.installNow() } label: {
                            footerRow {
                                Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                                Text(l.t("Перезапустить и обновить до \(version)", "Restart to update to \(version)"))
                            }
                        }
                        .buttonStyle(.hover(8, .overlay))
                    } else {
                        Button { updates.check() } label: {
                            footerRow {
                                Image(systemName: "arrow.triangle.2.circlepath")
                                Text(l.t("Проверить обновления…", "Check for Updates…"))
                            }
                        }
                        .buttonStyle(.hover(8, .overlay))
                    }
                }
            }
            .padding(.top, 2)
            .padding(.horizontal, -6)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        // блок живет в нижней полосе боковой панели: ее высота меняется сразу, без анимации. Если анимировать
        // раскладку внутри, строки host-run и обновлений сначала налезали на режимы, а в конце прыгали
        .transaction(value: modesOpen) { $0.animation = nil }
        .task {
            // демо modes-toggle: режимы сами сворачиваются и разворачиваются, чтобы записать анимацию
            guard Demo.active && Demo.scene == "modes-toggle" else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                modesOpen.toggle()
            }
        }
        .padding(12)
        // жидкое стекло: проекты, уехавшие под режимы, просвечивают размытыми
        .glassEffect(.regular, in: .windowCard)
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
    }
}

/// Заголовок группы в боковой панели: имя, стрелка, справа сводка, пока группа свернута. Клик сворачивает.
struct CollapsibleHeader: View {
    let title: String
    @Binding var open: Bool
    var summary = ""
    /// Сводка и в раскрытой группе: у проектов она говорит то, чего не видно в списке, сколько сессий открыто.
    var alwaysShowSummary = false
    /// false для групп в нижней полосе панели: ее высота меняется без анимации, и анимация внутри дергалась.
    var animated = true

    var body: some View {
        Button {
            if animated {
                withAnimation(.snappy(duration: 0.2)) { open.toggle() }
            } else {
                open.toggle()
            }
        } label: {
            HStack(spacing: 6) {
                SectionCaption(text: title)
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Ink.faint)
                    .rotationEffect(.degrees(open ? 90 : 0))
                Spacer()
                if (!open || alwaysShowSummary) && !summary.isEmpty {
                    Text(summary).font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(1)
                }
            }
            .frame(height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityValue(open ? "expanded" : "collapsed")
    }
}

/// Раскладка в строку с переносом, как flex-wrap в макете.
struct FlowLayout: Layout {
    var spacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = arrange(width: proposal.width ?? .infinity, subviews: subviews)
        let height = rows.last.map { $0.y + $0.height } ?? 0
        return CGSize(width: proposal.width ?? rows.map(\.width).max() ?? 0, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = arrange(width: bounds.width, subviews: subviews)
        for row in rows {
            var x = bounds.minX
            for index in row.items {
                let size = subviews[index].sizeThatFits(.unspecified)
                subviews[index].place(at: CGPoint(x: x, y: bounds.minY + row.y), proposal: ProposedViewSize(size))
                x += size.width + spacing
            }
        }
    }

    private struct Row { var items: [Int] = []; var y: CGFloat = 0; var width: CGFloat = 0; var height: CGFloat = 0 }

    private func arrange(width: CGFloat, subviews: Subviews) -> [Row] {
        var rows: [Row] = []
        var row = Row()
        for (index, view) in subviews.enumerated() {
            let size = view.sizeThatFits(.unspecified)
            if !row.items.isEmpty && row.width + spacing + size.width > width {
                rows.append(row)
                row = Row(y: row.y + row.height + spacing)
            }
            row.width += (row.items.isEmpty ? 0 : spacing) + size.width
            row.height = max(row.height, size.height)
            row.items.append(index)
        }
        if !row.items.isEmpty { rows.append(row) }
        return rows
    }
}

struct ProjectRow: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var liveSessions = LiveSessions.shared
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let project: AppState.Project
    /// Раскрыты ли сессии проекта. Nil у проекта без сессий: стрелки нет, но место под нее остается.
    var disclosure: Binding<Bool>? = nil
    @State private var hover = false

    var l: L { L(backend.state.lang) }

    var body: some View {
        // вкладки этого окна и сессии в других окнах, без двойного счета
        let (tabs, others) = workspace.openSessions(in: project, state: backend.state)
        let count = tabs.count + others.count
        let statuses = tabs.map(\.status) + others.map(\.status)
        let waiting = statuses.contains("waiting")
        // как на свернутой рельсе: ждет ответа важнее, чем работает
        let status = waiting ? "waiting" : statuses.contains("busy") ? "busy" : nil
        HStack(spacing: 8) {
            // клик открывает экран проекта, повторный клик закрывает его. Жест висит на всем, кроме "+":
            // simultaneousGesture на всей строке срабатывал и вместе с кнопкой новой сессии
            HStack(spacing: 6) {
                Group {
                    if let disclosure {
                        Button { withAnimation(.snappy(duration: 0.2)) { disclosure.wrappedValue.toggle() } } label: {
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Ink.faint)
                                .rotationEffect(.degrees(disclosure.wrappedValue ? 90 : 0))
                                .frame(width: 12, height: 22)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        // VoiceOver слышит этот шеврон у каждого проекта: имя проекта и состояние в подписи
                        .accessibilityLabel(l.t("Сессии \(project.name)", "\(project.name) sessions"))
                        .accessibilityValue(disclosure.wrappedValue ? l.t("развернуто", "expanded") : l.t("свернуто", "collapsed"))
                        .accessibilityHint(disclosure.wrappedValue ? l.t("Свернуть сессии", "Collapse sessions")
                                                                   : l.t("Показать сессии", "Show sessions"))
                    } else {
                        Color.clear.frame(width: 12, height: 22)
                    }
                }
                ProjectIconView(path: project.path, size: 18)
                    .overlay(alignment: .bottomTrailing) {
                        if count > 0 {
                            SessionDot(status: status, size: 7)
                                .padding(1.5)
                                .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                                .offset(x: 3, y: 3)
                        }
                    }
                Text(project.name)
                    .fontWeight(.medium)
                    .lineLimit(1)
                Spacer()
                if !hover && count > 0 {
                    Text("\(count)")
                        .font(.system(size: 11))
                        .foregroundStyle(waiting ? Ink.amber : Ink.faint)
                }
            }
            .frame(minHeight: 28)
            .padding(.leading, 4)
            .contentShape(Rectangle())
            .simultaneousGesture(TapGesture().onEnded { ui.projectScreen = ui.projectScreen == project.path ? nil : project.path })
            if hover {
                Menu {
                    ProjectLaunchActions(project: project)
                } label: {
                    Image(systemName: "plus").frame(width: 22, height: 22)
                }
                .menuStyle(.button)
                .menuIndicator(.hidden)
                .buttonStyle(.hover(6))
                .help(l.newSession)
                .accessibilityLabel(l.newSession)
            }
        }
        .frame(minHeight: 28)
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
        // выбранный проект на подложке, под курсором легкая подсветка; развернутый проект без своей подложки
        .background {
            if ui.projectScreen == project.path {
                RoundedRectangle(cornerRadius: 10).fill(Ink.selection)
            } else if hover {
                RoundedRectangle(cornerRadius: 10).fill(Ink.hover)
            }
        }
        .contextMenu {
            Button(l.newSession) {
                workspace.launch(LaunchSpec.quick(project, state: backend.state), state: backend.state, ui: ui)
            }
            Button(l.t("Новая сессия…", "New session…")) {
                ui.newSessionProject = project.path
                ui.showNewSession = true
            }
            if let last = backend.state.sessions(in: project).first {
                Button(l.resumeLast) {
                    workspace.launch(LaunchSpec.resume(last, project: project, state: backend.state), state: backend.state, ui: ui)
                }
            }
            Button(l.t("Обзор проекта", "Project overview")) { ui.projectScreen = project.path }
            Button(l.openTerminalHere) {
                workspace.launchTerminal(name: project.name, path: project.path, state: backend.state, ui: ui)
            }
            Divider()
            Button(l.t("Показать в Finder", "Show in Finder")) {
                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: project.path)])
            }
        }
    }
}

struct SessionRow: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var liveSessions = LiveSessions.shared
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let session: AppState.Session
    let project: AppState.Project
    @State private var hover = false

    var l: L { L(backend.state.lang) }

    var body: some View {
        let tab = workspace.tabs.first { $0.sessionId == session.id && $0.running }
        let live = liveSessions.list.first { $0.sessionId == session.id }
        let status = tab?.status ?? live?.status
        // пока открыт экран проекта, выделен он, а не вкладка
        let current = ui.sessionPreview == session.id
            || (tab != nil && tab?.id == workspace.selected && !ui.screenOpen)
        Button {
            // открытая во вкладке сессия сразу переключает на вкладку, закрытая сначала показывает превью
            if tab != nil {
                ui.projectScreen = nil
                workspace.launch(LaunchSpec.resume(session, project: project, state: backend.state), state: backend.state, ui: ui)
            } else {
                ui.sessionPreview = ui.sessionPreview == session.id ? nil : session.id
            }
        } label: {
            HStack(spacing: 8) {
                SessionDot(status: status, open: status != nil || tab != nil, size: 7)
                AgentBadge(agent: session.kind == .codex ? .codex : .claude, size: 14)
                Text(session.title.isEmpty ? l.untitled : session.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(current ? Ink.strong : Ink.text2)
                Spacer(minLength: 4)
                if live != nil && tab == nil {
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.caption)
                        .foregroundStyle(Ink.faint)
                }
                Text(status.map { l.shortStatus($0) } ?? l.ago(session.mtime))
                    .font(.system(size: 11))
                    .foregroundStyle(status == "waiting" ? Ink.amber : Ink.faint)
            }
            .frame(minHeight: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .padding(.vertical, 3)
        .onHover { hover = $0 }
        .background {
            if current {
                RoundedRectangle(cornerRadius: 10).fill(Ink.selection)
            } else if hover {
                RoundedRectangle(cornerRadius: 10).fill(Ink.hover)
            }
        }
        .contextMenu {
            Button(l.resume) {
                ui.projectScreen = nil
                workspace.launch(LaunchSpec.resume(session, project: project, state: backend.state), state: backend.state, ui: ui)
            }
            if backend.state.proxy?.configured == true, tab == nil {
                Button(l.t("Продолжить с другим маршрутом…", "Resume on another route…")) {
                    ui.projectScreen = nil
                    workspace.launch(LaunchSpec.resume(session, project: project, state: backend.state), state: backend.state,
                                     ui: ui, choose: true)
                }
            }
            Button(l.t("Показать переписку", "Show the conversation")) { ui.sessionPreview = session.id }
        }
        .help(live != nil && tab == nil
              ? l.t("Открыта в другом окне", "Open in another window")
              : tab != nil ? l.t("Перейти к вкладке", "Go to the tab")
              : l.t("Показать переписку, продолжить оттуда", "Show the conversation and resume from there"))
    }
}

// MARK: - Вкладки и терминал
