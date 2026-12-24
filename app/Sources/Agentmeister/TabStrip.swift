import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

/// Полоса вкладок: одна стеклянная капсула, выбранная вкладка светлее, в конце "+". Когда вкладки не помещаются,
/// края ленты затухают, а по бокам стоят счетчики вкладок за краем. Счетчик открывает их список, желтая точка на
/// нем значит, что за краем вкладка ждет ответа.
struct TabStrip: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    /// Вкладка, которую сейчас тащат, и ее сдвиг от своего места в ряду. Вкладка едет под курсором сама, без
    /// системной копии: системный drag and drop отставал от курсора, после отпускания доигрывал анимацию и
    /// зависал, если вкладку бросали мимо полосы.
    @State private var dragged: UUID?
    /// Поднятая вкладка: стекло и тень. Снимается сразу при отпускании, а не вместе с возвратом на место,
    /// иначе тень отставала от вкладки.
    @State private var lifted: UUID?
    @State private var dragOffset: CGFloat = 0
    /// Сколько ряд уже сдвинул вкладку под курсором перестановками: вычитается из пути курсора.
    @State private var dragShift: CGFloat = 0
    /// Рамки вкладок в координатах полосы, без сдвига перетаскивания.
    @State private var frames: [UUID: CGRect] = [:]
    /// Левый край перетаскиваемой вкладки до последней перестановки. Пока рамка его не сменила, рамки старые,
    /// и новая перестановка по ним вернула бы вкладку назад.
    @State private var staleX: CGFloat?
    @State private var position = ScrollPosition(idType: UUID.self)
    @State private var scroll = StripScroll()
    /// Край, у которого открыт список скрытых вкладок.
    @State private var hiddenList: HorizontalEdge? = Demo.active && Demo.scene == "tabs-list" ? .trailing : nil

    var l: L { L(backend.state.lang) }

    private static let spacing: CGFloat = 2

    struct StripScroll: Equatable {
        var offset: CGFloat = 0
        var content: CGFloat = 0
        var width: CGFloat = 0
        var overflows: Bool { content > width + 1 }
        var left: Bool { offset > 1 }
        var right: Bool { offset + width < content - 1 }
        /// Вкладка видна целиком. Без рамки она только что открыта, ее место еще неизвестно.
        func shows(_ frame: CGRect?) -> Bool {
            guard let frame else { return false }
            return frame.minX >= offset - 1 && frame.maxX <= offset + width + 1
        }
    }

    /// Вкладки за краем ленты: больше половины вкладки не видно.
    private func hidden(_ edge: HorizontalEdge) -> [TerminalTab] {
        workspace.roots.filter { tab in
            guard let frame = frames[tab.id] else { return false }
            return edge == .leading ? frame.midX < scroll.offset : frame.midX > scroll.offset + scroll.width
        }
    }

    var body: some View {
        HStack(spacing: 2) {
            if scroll.overflows { hiddenCounter(.leading) }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Self.spacing) {
                    // подзадачи живут в своем ряду под агентом, здесь только агенты
                    let current = workspace.current.map { workspace.root(of: $0).id }
                    ForEach(workspace.roots) { tab in
                        let isDragged = tab.id == dragged
                        TabChip(tab: tab, selected: tab.id == current, lifted: tab.id == lifted)
                            .background(GeometryReader { proxy in
                                Color.clear.preference(key: TabFramesKey.self, value: [tab.id: proxy.frame(in: .named("tabstrip"))])
                            })
                            .background { DemoSubtasks(root: tab, selected: tab.id == current) }
                            .offset(x: isDragged ? dragOffset : 0)
                            .zIndex(isDragged ? 1 : 0)
                            // место под курсором вкладка меняет без анимации, иначе она уезжала бы из-под него
                            .transaction { if isDragged { $0.animation = nil } }
                            .highPriorityGesture(
                                DragGesture(minimumDistance: 5, coordinateSpace: .named("tabstrip"))
                                    .onChanged { drag(tab.id, by: $0.translation.width) }
                                    .onEnded { _ in endDrag() }
                            )
                    }
                }
                .scrollTargetLayout()
                .coordinateSpace(name: "tabstrip")
                .onPreferenceChange(TabFramesKey.self) { frames = $0 }
            }
            .scrollPosition($position)
            // вкладку выбрали с клавиатуры, из палитры или по уведомлению, а она за краем: показать ее
            .onChange(of: workspace.selected) {
                guard dragged == nil, let root = workspace.current.map({ workspace.root(of: $0).id }), !scroll.shows(frames[root]) else { return }
                withAnimation(.easeOut(duration: 0.25)) { position.scrollTo(id: root, anchor: .center) }
            }
            .onScrollGeometryChange(for: StripScroll.self) { geo in
                StripScroll(offset: geo.contentOffset.x, content: geo.contentSize.width, width: geo.containerSize.width)
            } action: { _, now in
                scroll = now
            }
            // край затухает, только когда за ним есть вкладки
            .mask {
                HStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .leading, endPoint: .trailing)
                        .frame(width: scroll.left ? 40 : 0)
                    Rectangle()
                    LinearGradient(colors: [.black, .clear], startPoint: .leading, endPoint: .trailing)
                        .frame(width: scroll.right ? 40 : 0)
                }
            }
            .animation(.easeOut(duration: 0.15), value: scroll.left)
            .animation(.easeOut(duration: 0.15), value: scroll.right)
            if scroll.overflows {
                hiddenCounter(.trailing)
                Rectangle().fill(Ink.hairline).frame(width: 1, height: 22).padding(.horizontal, 3)
            }
            // "+" спрашивает, что открыть в проекте текущей вкладки и как: через proxy (подписка по умолчанию) или
            // напрямую. Первым идет маршрут по умолчанию из настроек proxy. Без настроенного proxy только напрямую
            Menu {
                ProjectLaunchActions(project: currentProject)
                Divider()
                Button(l.t("Браузер через proxy…", "Proxy browser…")) { ui.showBrowser = true }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(Ink.text2)
                    .frame(width: 32, height: 32)
                    .contentShape(Circle())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.hoverCircle())
            .fixedSize()
            .help(l.newTab)
            .accessibilityLabel(l.newTab)
        }
        .padding(4)
        // капсула вокруг капсул вкладок: радиус 22 + отступ 4, углы идут параллельно
        .glassEffect(.regular, in: Capsule())
    }

    /// Число вкладок за краем со стрелкой в его сторону. Клик открывает их список. Без скрытых вкладок у этого края
    /// счетчик остается бледной стрелкой, чтобы лента не меняла ширину при прокрутке.
    private func hiddenCounter(_ edge: HorizontalEdge) -> some View {
        let tabs = hidden(edge)
        let shown = Binding(get: { hiddenList == edge }, set: { if !$0 && hiddenList == edge { hiddenList = nil } })
        return Button { hiddenList = hiddenList == edge ? nil : edge } label: {
            // точка ожидания: статус вкладок меняется без перерисовки полосы, поэтому раз в 2 секунды
            TimelineView(.periodic(from: .now, by: 2)) { _ in
                let waiting = tabs.contains { $0.needsYou || $0.rang }, failed = tabs.contains { $0.cutOff != nil }
                HStack(spacing: 4) {
                    if edge == .leading { Image(systemName: "chevron.left").font(.system(size: 8, weight: .bold)) }
                    if waiting { Circle().fill(failed ? SessionDot.failed : Ink.amberDot).frame(width: 6, height: 6) }
                    if !tabs.isEmpty { Text("\(tabs.count)").font(.system(size: 11, weight: .semibold).monospacedDigit()) }
                    if edge == .trailing { Image(systemName: "chevron.right").font(.system(size: 8, weight: .bold)) }
                }
                .foregroundStyle(Ink.text2)
                .padding(.horizontal, 8)
                .frame(minWidth: 30, minHeight: 26)
                .background(Capsule().fill(Ink.chip))
                .contentShape(Capsule())
            }
        }
        .buttonStyle(.hoverCapsule())
        .disabled(tabs.isEmpty)
        .opacity(tabs.isEmpty ? 0.35 : 1)
        .help(edge == .leading ? l.t("Вкладки слева за краем", "Tabs hidden on the left") : l.t("Вкладки справа за краем", "Tabs hidden on the right"))
        .accessibilityLabel(edge == .leading ? l.t("Вкладки слева за краем", "Tabs hidden on the left") : l.t("Вкладки справа за краем", "Tabs hidden on the right"))
        .popover(isPresented: shown, arrowEdge: .bottom) {
            HiddenTabsList(tabs: tabs) { tab in
                hiddenList = nil
                workspace.selected = tab.id
                tab.rang = false
                withAnimation(.easeOut(duration: 0.25)) { position.scrollTo(id: tab.id, anchor: .center) }
            }
        }
    }

    /// Вкладка идет за курсором. Когда ее середина заходит за середину соседа, они меняются местами, а сдвиг
    /// уменьшается на ширину соседа, чтобы вкладка осталась под курсором.
    private func drag(_ id: UUID, by translation: CGFloat) {
        if dragged != id {
            dragged = id
            lifted = id
            dragShift = 0
            staleX = nil
        }
        dragOffset = translation - dragShift
        let order = workspace.roots.map(\.id)
        guard let i = order.firstIndex(of: id), let frame = frames[id], frame.minX != staleX else { return }
        staleX = nil
        let center = frame.midX + dragOffset
        if dragOffset > 0, i + 1 < order.count, let next = frames[order[i + 1]], center > next.midX {
            staleX = frame.minX
            withAnimation(.snappy(duration: 0.18)) { workspace.move(id, to: order[i + 1]) }
            dragShift += next.width + Self.spacing
        } else if dragOffset < 0, i > 0, let prev = frames[order[i - 1]], center < prev.midX {
            staleX = frame.minX
            withAnimation(.snappy(duration: 0.18)) { workspace.move(id, to: order[i - 1]) }
            dragShift -= prev.width + Self.spacing
        }
        dragOffset = translation - dragShift
    }

    private var currentProject: AppState.Project? {
        guard let tab = workspace.current else { return nil }
        let spec = workspace.root(of: tab).spec
        return backend.state.project(containing: spec.projectPath)
            ?? AppState.Project(name: spec.projectName, path: spec.projectPath)
    }

    /// Отпустили: вкладка сразу встает на свое место в ряду.
    private func endDrag() {
        lifted = nil
        withAnimation(.snappy(duration: 0.15)) {
            dragOffset = 0
            dragged = nil
        }
        dragShift = 0
        staleX = nil
    }
}

private struct TabFramesKey: PreferenceKey {
    static let defaultValue: [UUID: CGRect] = [:]
    static func reduce(value: inout [UUID: CGRect], nextValue: () -> [UUID: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

/// Список вкладок за краем полосы: состояние, имя и проект, клик переключает на вкладку.
private struct HiddenTabsList: View {
    let tabs: [TerminalTab]
    let pick: (TerminalTab) -> Void

    var body: some View {
        let list = VStack(alignment: .leading, spacing: 2) {
            ForEach(tabs) { tab in
                HiddenTabRow(tab: tab) { pick(tab) }
            }
        }
        .padding(8)
        // много скрытых вкладок: поповер прокручивается, как список в строке меню, а не уходит за экран
        if tabs.count > 10 {
            ScrollView { list }.frame(width: 360, height: 10 * 42 + 16)
        } else {
            list.frame(width: 360)
        }
    }
}

private struct HiddenTabRow: View {
    @ObservedObject var tab: TerminalTab
    let pick: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: pick) {
            HStack(spacing: 10) {
                SessionDot(status: tab.cutOff == nil && tab.rang ? "waiting" : tab.shownStatus, size: 7).frame(width: 10)
                VStack(alignment: .leading, spacing: 1) {
                    Text(tab.title).font(.system(size: 13)).foregroundStyle(Ink.text).lineLimit(1)
                    Text(tab.spec.projectName).font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(1)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .frame(height: 40)
            .background(RoundedRectangle(cornerRadius: 8).fill(hover ? Ink.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

struct TabChip: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    @ObservedObject var tab: TerminalTab
    let selected: Bool
    /// Вкладку тащат: она идет поверх соседей на стекле, как в Finder, и их текст под ней размыт.
    var lifted = false
    @State private var hover = false
    @Environment(\.colorScheme) private var scheme
    /// Подзадачи, которые сейчас на кольце вокруг точки.
    @State private var batch = SubtaskBatch()
    /// Статус дочерней вкладки меняется в ней самой, а не в Workspace: по ее objectWillChange вкладка
    /// пересчитывает кольцо.
    @State private var childTick = 0

    var l: L { L(backend.state.lang) }

    /// Подзадачи агента для кольца, те же, что в ряду под полосой: дочерние вкладки, фоновые агенты и фоновые
    /// команды сессии. Дочерняя вкладка идет, пока процесс жив и агент в ней не свободен.
    private func live(_ children: [TerminalTab]) -> [SubtaskBatch.Item] {
        children.map { .init(id: $0.id.uuidString, running: $0.running && $0.status != "idle") }
            + tab.allAgents.map { .init(id: "agent-" + $0.id, running: !$0.finished, failed: $0.failed) }
            + tab.shells.map { .init(id: "shell-" + $0.id, running: $0.status == nil, failed: $0.failed) }
    }

    /// Точка в центре кольца: состояние самого агента, звонок или ничего.
    @ViewBuilder private var ringCenter: some View {
        // агент снова работает или ждет ответа: это важнее звонка о прошлом ходе
        if tab.running && ["waiting", "failed", "busy"].contains(tab.shownStatus) {
            SessionDot(status: tab.shownStatus, size: 6)
        } else if tab.rang && !selected {
            Image(systemName: "bell.fill").font(.system(size: 7)).foregroundStyle(Ink.amber)
        } else if tab.pendingWaits?.wakeups.isEmpty == false {
            // о фоновой работе говорит само кольцо, а расписания в нем нет
            WaitsClock(size: 8)
        } else if tab.asleep || tab.running && tab.idle {
            SessionDot(status: tab.shownStatus, size: 6)
        }
    }

    /// Полное имя сессии, если в вкладку оно не влезло, под ним проект и маршрут.
    private var tooltip: [String] {
        var lines = [tab.title, tab.spec.projectName]
        if let cut = tab.cutOff { lines.append(cut.title(l)) }
        if let waits = tab.pendingWaits { lines.append(l.t("Ход закончен, ", "Turn finished, ") + waits.words(l)) }
        if tab.spec.utility == nil || tab.spec.terminal || tab.spec.proxied {
            lines.append(tab.spec.routeLabel(l, proxy: backend.state.proxy))
        }
        return lines
    }

    var body: some View {
        // смена статуса дочерней вкладки пересчитывает кольцо
        let _ = childTick
        let children = workspace.subtasks(of: tab)
        let subtasks = children.count
        let live = live(children)
        let ring = batch.segments(live)
        Button {
            // первый щелчок показывает последний экран спящей вкладки, второй будит
            if selected { tab.wake() }
            workspace.selected = tab.id
            tab.rang = false
        } label: {
            HStack(spacing: 9) {
                // крестик при наведении встает на место значка агента того же размера, как в Safari: ширина
                // вкладки не меняется, и соседние вкладки не прыгают. Значок и крестик плавно сменяют друг друга,
                // как в Finder
                ZStack {
                    AgentBadge(agent: tab.spec.utility == nil ? tab.spec.agent : nil, size: 20)
                        .opacity(hover ? 0 : 1)
                        .scaleEffect(hover ? 0.8 : 1)
                    Button {
                        workspace.closeAsking(tab.id)
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 9, weight: .bold))
                            .frame(width: 20, height: 20)
                            .background(Circle().fill(Ink.chip))
                    }
                    .buttonStyle(.hoverCircle(.overlay))
                    .shortcutHelp(l.closeTab, .closeTab)
                    .accessibilityLabel(l.closeTab)
                    .opacity(hover ? 1 : 0)
                    .scaleEffect(hover ? 1 : 0.8)
                    .allowsHitTesting(hover)
                    .accessibilityHidden(!hover)
                }
                .frame(width: 20, height: 20)
                // название сессии, под ним мелко проект с иконкой и маршрут, как в варианте B макета вкладок
                VStack(alignment: .leading, spacing: 2) {
                    Text(tab.title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    HStack(spacing: 5) {
                        ProjectIconView(path: backend.state.project(containing: tab.spec.projectPath)?.path ?? tab.spec.projectPath, size: 12)
                        Text(tab.spec.projectName)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .layoutPriority(-1)
                        // маршрут коротко, полный в подсказке и в заголовке окна
                        if tab.spec.proxied || tab.spec.utility == nil || tab.spec.terminal {
                            Text("·").foregroundStyle(Ink.faint)
                            Text(tab.spec.routeCode(l, proxy: backend.state.proxy))
                                .foregroundStyle(tab.spec.proxied ? Ink.teal : Ink.direct).fixedSize()
                        }
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(selected ? Ink.label : Ink.faint)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if ring.isEmpty && subtasks > 0 {
                    Text("\(subtasks)")
                        .font(.system(size: 10, weight: .semibold))
                        .monospacedDigit()
                        .foregroundStyle(Ink.text2)
                        .padding(.horizontal, 5)
                        .frame(minWidth: 16, minHeight: 16)
                        .background(Capsule().fill(Ink.chip))
                        .help(l.t("Подзадач у агента: \(subtasks)", "Agent's subtasks: \(subtasks)"))
                }
                // место под кольцо есть всегда: когда оно появляется вокруг точки, название не сдвигается
                ZStack {
                    if !ring.isEmpty {
                        let (done, total) = batch.progress(live)
                        ZStack {
                            SubtaskRing(segments: ring, scheme: scheme)
                            ringCenter
                        }
                        .help(l.t("Подзадачи агента: готово \(done) из \(total)", "Agent's subtasks: \(done) of \(total) done"))
                        .accessibilityElement()
                        .accessibilityLabel(l.t("подзадачи, готово \(done) из \(total)", "subtasks, \(done) of \(total) done"))
                    } else if tab.running && ["waiting", "failed", "busy"].contains(tab.shownStatus) {
                        SessionDot(status: tab.shownStatus)
                    } else if tab.rang && !selected {
                        Image(systemName: "bell.fill").font(.system(size: 9)).foregroundStyle(Ink.amber)
                    } else if tab.asleep {
                        SessionDot(status: "asleep", size: 9)
                    } else if !tab.running {
                        Image(systemName: "stop.circle").font(.system(size: 11)).foregroundStyle(Ink.faint)
                    } else if tab.pendingWaits != nil {
                        WaitsClock()
                    } else if tab.idle {
                        // свободный агент тоже с точкой, зеленой, как в боковой панели
                        SessionDot(status: "idle")
                    }
                }
                .frame(width: 20, height: 20)
            }
            .font(.system(size: 12))
            .foregroundStyle(selected ? Ink.strong : Ink.muted)
            .padding(.leading, 12)
            .padding(.trailing, 14)
            .frame(minWidth: 160, maxWidth: 240, minHeight: 44, maxHeight: 44)
            // невыбранная вкладка под курсором получает светлую подложку, как в Finder
            // выбранная без тени: полоса вкладок обрезала ее снизу, в светлой теме это было видно. Вместо тени
            // тонкая обводка, чтобы белая капсула не сливалась со светлым фоном. Тень только у поднятой вкладки
            .background {
                Capsule().fill(selected || lifted ? Ink.thumb : hover ? Ink.chip : .clear)
                    .overlay { if selected && !lifted { Capsule().strokeBorder(Ink.hairline) } }
                    .shadow(color: .black.opacity(lifted ? 0.35 : 0), radius: 8, y: 2)
            }
            // идет перевод строки ввода: по ярлыку вкладки проходит блик, видно и с другой вкладки
            .overlay {
                if tab.inputTranslation?.done == false {
                    TimelineView(.animation) { context in
                        let p = context.date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: 1.4) / 1.4 * 1.6 - 0.3
                        LinearGradient(stops: [.init(color: .clear, location: min(1, max(0, p - 0.25))),
                                               .init(color: Ink.teal.opacity(0.22), location: min(1, max(0, p))),
                                               .init(color: .clear, location: min(1, max(0, p + 0.25)))],
                                       startPoint: .leading, endPoint: .trailing)
                            .clipShape(Capsule())
                    }
                    .allowsHitTesting(false)
                }
            }
            // поднятая вкладка на стекле, как в Finder: соседняя под ней видна размытой, а не просвечивает
            .glassEffect(lifted ? .regular : .identity, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { inside in withAnimation(.easeOut(duration: 0.15)) { hover = inside } }
        .modifier(TabHelp(tab: tab, lines: tooltip, hover: hover, l: l))
        .contextMenu { TabMenu(tab: tab) }
        .onChange(of: live, initial: true) { _, now in batch.update(now) }
        .onReceive(Publishers.MergeMany(children.map(\.objectWillChange))) { _ in childTick &+= 1 }
        // все подзадачи пачки закончились: кольцо стоит залитым и гаснет
        .task(id: batch.hideAt) {
            guard let at = batch.hideAt else { return }
            guard (try? await Task.sleep(for: .seconds(max(0, at.timeIntervalSinceNow)))) != nil else { return }
            batch.expire()
        }
    }
}

/// Ряд подзадач, пока у агента есть подзадачи-вкладки, фоновая работа в сессии или расписания.
struct SubtaskRowHost: View {
    @ObservedObject var root: TerminalTab
    let subtasks: [TerminalTab]

    var body: some View {
        if !subtasks.isEmpty || !root.agents.isEmpty || !root.flows.isEmpty || !root.shells.isEmpty || SubtaskRow.waits(root) {
            SubtaskRow(root: root, subtasks: subtasks)
        }
    }
}

/// Выдуманные фоновые агенты и команды для снимков, только у выбранной вкладки. Настоящие ведет
/// Workspace.trackSubtasks: они нужны и без полосы вкладок на экране.
struct DemoSubtasks: View {
    @ObservedObject var root: TerminalTab
    let selected: Bool

    var body: some View {
        Color.clear.task(id: root.sessionId) {
            guard Demo.subtasks else { return }
            root.agents = selected ? Demo.subAgents() : []
            root.flows = selected ? Demo.flows() : []
            root.shells = selected ? Demo.shells() : []
        }
    }
}

/// Подзадача в ряду: состояние, имя и ветка worktree.
struct SubtaskChip: View {
    @EnvironmentObject var workspace: Workspace
    @Environment(\.appLang) private var lang
    @ObservedObject var tab: TerminalTab
    let selected: Bool
    @State private var hover = false

    var l: L { L(lang) }

    /// Ветка из имени вкладки параллельной задачи: "agentmeister · par/drop-files".
    private var branch: String? {
        let parts = tab.spec.projectName.components(separatedBy: " · ")
        return parts.count > 1 ? parts.last : nil
    }

    var body: some View {
        Button {
            // как у вкладки полосы: первый щелчок показывает последний экран, второй будит
            if selected { tab.wake() }
            workspace.selected = tab.id
            tab.rang = false
        } label: {
            HStack(spacing: 6) {
                Group {
                    if !tab.open {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Ink.teal)
                    } else {
                        SessionDot(status: tab.shownStatus, size: 7)
                    }
                }
                .frame(width: 10)
                Text(tab.title).lineLimit(1).foregroundStyle(selected ? Ink.strong : Ink.text2)
                if let branch {
                    Text(branch).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint).lineLimit(1)
                }
                if hover {
                    Button { workspace.closeAsking(tab.id) } label: {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14)
                    }
                    .buttonStyle(.hoverCircle(.overlay))
                    .accessibilityLabel(l.closeTab)
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(maxWidth: 280, minHeight: 26, maxHeight: 26)
            .background(Capsule().fill(selected ? Ink.thumb : hover ? Ink.hover : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .modifier(TabHelp(tab: tab, lines: [tab.title] + [branch].compactMap(\.self), hover: hover, l: l))
        .contextMenu { TabMenu(tab: tab) }
    }
}

/// Действия вкладки из макета: в меню по правому клику и в палитре.
struct TabMenu: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    @ObservedObject var tab: TerminalTab

    var l: L { L(backend.state.lang) }

    var body: some View {
        let claude = tab.spec.utility == nil && tab.spec.agent == .claude
        Button(l.restart) { tab.askRestart() }
        SleepMenuItem(tab: tab, l: l)
        if claude && tab.sessionId != nil {
            Button(l.slim) { tab.askSlim() }
            Button(l.rename + "…") { ui.renaming = tab }
        }
        // без настроенного proxy менять нечего: агент остановился бы, а новый запуск вышел бы с ошибкой
        if TabRouteMenu.available(tab, proxy: backend.state.proxy) {
            Button {
                // напрямую только после вопроса: proxy снимается с той же сессии
                if tab.spec.proxied { tab.askDirect() } else { tab.askProxy() }
            } label: {
                Text(tab.spec.proxied ? l.t("Перейти напрямую", "Switch to direct") : l.t("Перейти на proxy", "Switch to proxy"))
                Text(tab.spec.agent == .agy ? l.t("новая сессия Antigravity", "new Antigravity session")
                     : l.t("перезапуск той же сессии", "restarts the same session"))
            }
            SubscriptionSwitchMenu(tab: tab)
            if tab.spec.proxied && tab.spec.agent == .claude && !tab.spec.terminal {
                Toggle(isOn: Binding(get: { tab.spec.strict }, set: { _ in tab.askStrict() })) {
                    Text(l.t("Строгий режим", "Strict mode"))
                    Text(l.t("перезапуск той же сессии", "restarts the same session"))
                }
            }
        }
        if tab.spec.agent == .codex && tab.spec.utility == nil {
            Button {
                workspace.moveToClaude(tab, state: backend.state)
            } label: {
                Text(l.moveToClaude)
                Text(tab.sessionId == nil ? l.t("тред Codex еще не сохранен", "the Codex thread isn't saved yet")
                                          : l.moveToClaudeHint)
            }
            .disabled(tab.sessionId == nil)
        }
        if workspace.movesToCodex(tab, state: backend.state) {
            Button { workspace.moveToCodex(tab, state: backend.state) } label: {
                Text(l.moveToCodex)
                Text(l.moveToCodexHint)
            }
        }
        if let sid = tab.sessionId {
            Button(l.t("Скопировать id сессии", "Copy session id")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(sid, forType: .string)
            }
        }
        if claude {
            Divider()
            Button(role: .destructive) {
                tab.askForget()
            } label: {
                Text(l.forget)
                Text(l.t("удалить без следа", "delete without a trace"))
            }
        }
        Button(l.openTerminalHere) {
            workspace.openTerminal(name: tab.spec.projectName, path: tab.spec.projectPath, direct: !tab.spec.proxied, state: backend.state,
                                   subscription: tab.spec.subscription)
        }
        Divider()
        Button(l.closeTab) { workspace.closeAsking(tab.id) }
            .shortcut(.closeTab)
    }
}

/// Переименование сессии вкладки, как /rename.
struct RenameSheet: View {
    @EnvironmentObject var backend: Backend
    @Environment(\.dismiss) private var dismiss
    let tab: TerminalTab
    @State private var title = ""

    var l: L { L(backend.state.lang) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Переименовать сессию", "Rename the session")).font(.title3.weight(.semibold))
            TextField(l.t("Название", "Title"), text: $title)
                .textFieldStyle(.roundedBorder)
                .onSubmit(save)
            HStack {
                Spacer()
                PillButton(title: l.cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.rename, prominent: true, action: save)
                    .keyboardShortcut(.defaultAction)
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(22)
        .frame(width: 420)
        .onAppear {
            title = backend.state.session(id: tab.sessionId)?.title ?? tab.title
        }
    }

    private func save() {
        let clean = title.trimmingCharacters(in: .whitespaces)
        guard !clean.isEmpty else { return }
        tab.rename(clean, backend: backend)
        dismiss()
    }
}

/// Перестановка перетаскиванием: тащимый элемент встает на место того, над которым оказался, сразу, без
/// ожидания отпускания. Тащимый id живет в общем состоянии ряда, потому что onDrag его иначе не отдает.
struct ReorderDrop: DropDelegate {
    let target: String
    @Binding var dragging: String?
    let move: (String, String) -> Void

    /// Когда начали тащить проект. Перетаскивание, брошенное мимо списка, performDrop не получает, и dragging
    /// оставался бы: чужой текст, протащенный над строкой позже, переставил бы проект. Через минуту он не в счет.
    nonisolated(unsafe) static var began = Date.distantPast

    func dropEntered(info: DropInfo) {
        guard let from = dragging, from != target, Date().timeIntervalSince(Self.began) < 60 else { return }
        withAnimation(.snappy(duration: 0.2)) { move(from, target) }
    }

    func dropUpdated(info: DropInfo) -> DropProposal? { DropProposal(operation: .move) }

    func performDrop(info: DropInfo) -> Bool {
        dragging = nil
        return true
    }
}
