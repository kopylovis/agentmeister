import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Какие карточки помещаются в окно такой ширины. Сначала прячется панель сессии, потом проекты сворачиваются в рельсу.
struct CardsFit: Equatable {
    /// Есть ли место панели сессии, а если нет, что для нее сделать.
    enum Room {
        case fits, collapseProjects, widen

        /// Подсказка на кнопке панели, пока та не помещается.
        func hint(_ l: L) -> String? {
            switch self {
            case .fits: nil
            case .collapseProjects: l.t("Панель сессии не помещается: расширь окно или сверни проекты",
                                        "The session panel doesn't fit: widen the window or collapse the projects")
            case .widen: l.t("Панель сессии не помещается: расширь окно", "The session panel doesn't fit: widen the window")
            }
        }
    }

    let room: Room
    let inspector: Bool
    let sidebar: Bool

    init(width: Double, sidebarWidth: Double, inspectorWidth: Double, wantSidebar: Bool, wantInspector: Bool) {
        typealias Cards = CardsLayout<EmptyView>
        let full = width - Cards.gap * 2
        let main = Cards.mainMin + Cards.gap
        let withRail = full >= Cards.railWidth + main + Cards.gap + inspectorWidth
        let withProjects = full >= sidebarWidth + main + Cards.gap + inspectorWidth
        room = (wantSidebar ? withProjects : withRail) ? .fits : wantSidebar && withRail ? .collapseProjects : .widen
        inspector = wantInspector && room == .fits
        sidebar = wantSidebar && full >= sidebarWidth + main
    }
}

/// Раскладка главного окна по макету: три стеклянные карточки с зазором 8. Слева проекты (сворачиваются в рельсу),
/// посередине шапка, вкладки и терминал, справа панель сессии (прячется). Ширины тянутся мышью и запоминаются.
/// В узком окне сначала прячется панель сессии, потом проекты сворачиваются в рельсу.
struct CardsLayout<Main: View>: View {
    @EnvironmentObject var ui: UIState
    @AppStorage("layout.sidebarWidth") private var savedSidebarWidth = 250.0
    @AppStorage("layout.inspectorWidth") private var savedInspectorWidth = 290.0
    /// Ширины, пока полосу тянут. В @AppStorage они пишутся один раз, когда полосу отпустили: запись на каждое
    /// движение мыши шла в UserDefaults и будила всех, кто следит за настройками.
    @State private var draggedSidebar: Double?
    @State private var draggedInspector: Double?
    @ViewBuilder var main: () -> Main

    private var sidebarWidth: Double { draggedSidebar ?? savedSidebarWidth }
    private var inspectorWidth: Double { draggedInspector ?? savedInspectorWidth }

    static var gap: CGFloat { 8 }
    static var railWidth: CGFloat { 76 }
    static var mainMin: CGFloat { 560 }

    var body: some View {
        GeometryReader { geo in
            let fit = CardsFit(width: geo.size.width, sidebarWidth: sidebarWidth, inspectorWidth: inspectorWidth,
                               wantSidebar: !ui.sidebarCollapsed, wantInspector: ui.showInspector)
            let (showSidebar, showInspector) = (fit.sidebar, fit.inspector)
            HStack(spacing: 0) {
                // обе панели живут все время, переключается только видимость: при пересоздании панели размытие
                // под ее барами пропадало. Прозрачность меняется сразу, анимируется только ширина карточки.
                ZStack(alignment: .topLeading) {
                    Sidebar()
                        .environment(\.sidebarHidden, !showSidebar)
                        .frame(width: sidebarWidth)
                        .opacity(showSidebar ? 1 : 0)
                        .animation(nil, value: showSidebar)
                        .allowsHitTesting(showSidebar)
                        .accessibilityHidden(!showSidebar)
                    SidebarRail()
                        .environment(\.sidebarHidden, showSidebar)
                        .frame(width: Self.railWidth)
                        .opacity(showSidebar ? 0 : 1)
                        .animation(nil, value: showSidebar)
                        .allowsHitTesting(!showSidebar)
                        .accessibilityHidden(showSidebar)
                }
                .frame(width: showSidebar ? sidebarWidth : Self.railWidth, alignment: .topLeading)
                // список прокручивается под шапкой и режимами, но за рамку карточки не выходит
                .clipShape(.windowCard)
                .glassEffect(.regular, in: .windowCard)
                if showSidebar {
                    ResizeHandle(width: sidebarWidth, range: 200...380, sign: 1) { width, done in
                        if done { savedSidebarWidth = width; draggedSidebar = nil } else { draggedSidebar = width }
                    }
                } else {
                    Color.clear.frame(width: Self.gap)
                }
                main()
                    .environment(\.inspectorShown, showInspector)
                    .frame(minWidth: Self.mainMin, maxWidth: .infinity, maxHeight: .infinity)
                if showInspector {
                    ResizeHandle(width: inspectorWidth, range: 240...400, sign: -1) { width, done in
                        if done { savedInspectorWidth = width; draggedInspector = nil } else { draggedInspector = width }
                    }
                    InspectorView()
                        .frame(width: inspectorWidth)
                        .frame(maxHeight: .infinity)
                        // секции прокручиваются под шапкой и нижней полосой, но за рамку карточки не выходят
                        .clipShape(.windowCard)
                        .glassEffect(.regular, in: .windowCard)
                        .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .padding(Self.gap)
            .animation(.snappy(duration: 0.25), value: showSidebar)
            .animation(.snappy(duration: 0.25), value: showInspector)
            .onChange(of: fit.room, initial: true) { if ui.inspectorRoom != fit.room { ui.inspectorRoom = fit.room } }
        }
    }
}

/// Невидимая полоса 8 точек между карточками: тянется мышью и меняет ширину соседней карточки.
struct ResizeHandle: View {
    let width: Double
    let range: ClosedRange<Double>
    /// 1 для карточки слева от полосы, -1 для карточки справа.
    let sign: Double
    /// Новая ширина. done приходит один раз, когда полосу отпустили.
    let resize: (_ width: Double, _ done: Bool) -> Void
    @State private var start: Double?
    @State private var hovering = false
    /// Курсор-стрелки положен в стек NSCursor и ждет pop.
    @State private var pushed = false

    var body: some View {
        Color.clear
            .frame(width: CardsLayout<EmptyView>.gap)
            .contentShape(Rectangle())
            .onHover { inside in
                hovering = inside
                // пока тянут, курсор остается стрелками, даже если мышь ушла с полосы (ширина уперлась в предел)
                if inside { push() } else if start == nil { pop() }
            }
            // полоса пропала под курсором (карточка спряталась): без этого курсор остался бы стрелками
            .onDisappear { hovering = false; pop() }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let base = start ?? width
                        if start == nil { start = width }
                        // терминал под мышью ставит свой курсор: стрелки возвращаются на каждом шаге
                        NSCursor.resizeLeftRight.set()
                        resize(clamped(base + sign * value.translation.width), false)
                    }
                    .onEnded { value in
                        let base = start ?? width
                        start = nil
                        if !hovering { pop() }
                        resize(clamped(base + sign * value.translation.width), true)
                    }
            )
    }

    private func push() {
        guard !pushed else { return }
        NSCursor.resizeLeftRight.push()
        pushed = true
    }

    private func pop() {
        guard pushed else { return }
        NSCursor.pop()
        pushed = false
    }

    private func clamped(_ value: Double) -> Double { min(max(value, range.lowerBound), range.upperBound) }
}

/// Шапка средней карточки: активная вкладка с ее кнопками, поиск, новая сессия и панель сессии. Пока вкладки на экране
/// нет (пустое окно, экран проекта, просмотр сессии), вместо нее название приложения и состояние proxy.
/// За пустое место шапки окно можно таскать.
struct MainHeader: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState

    var l: L { L(lang) }

    var body: some View {
        // шапка берет самую просторную ступень, которая помещается, и никогда не раздвигает колонку под собой
        ViewThatFits(in: .horizontal) {
            row(.full)
            row(.compact)
            row(.tight)
        }
        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
        .frame(height: 40)
        .padding(.top, 2)
        .background(WindowDragArea())
    }

    private func row(_ density: HeaderDensity) -> some View {
        HStack(spacing: density == .tight ? 8 : 10) {
            SidebarToggle()
                .padding(3)
                .glassEffect(.regular, in: .capsule)
            let tab = workspace.visibleTab
            if let tab {
                InfoBar(tab: tab, density: density)
            } else {
                VStack(alignment: .leading, spacing: 1) {
                    Text("Agentmeister").font(.system(size: 15, weight: .semibold))
                    Text(l.tabs(workspace.tabs.count)).font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
                .fixedSize()
                .padding(.horizontal, 6)
                Spacer(minLength: 12)
            }
            WaitingButton().fixedSize()
            SearchCapsule(compact: tab != nil, iconOnly: density == .tight || (tab != nil && density == .compact))
            AgentUpdateBadge().fixedSize()
            if tab == nil { ProxyBadge().fixedSize() }
            HStack(spacing: 0) {
                Button {
                    // на экране проекта новая сессия сразу в этом проекте
                    ui.newSessionProject = workspace.projectInFront
                    ui.showNewSession = true
                } label: {
                    // в узком окне от кнопки остается только плюс
                    Group {
                        if density == .full {
                            Label(l.newSession, systemImage: "plus").labelStyle(.titleAndIcon).fixedSize()
                        } else {
                            Image(systemName: "plus")
                        }
                    }
                    .fontWeight(.medium)
                    // на экране проекта главная кнопка в поле запроса, эта рядом с ней тихая
                    .foregroundStyle(ui.projectScreen == nil ? .white : Ink.text2)
                    .padding(.horizontal, 14)
                    .frame(height: 28)
                    .background(Capsule().fill(ui.projectScreen == nil ? Color.accentColor : .clear))
                    .contentShape(Capsule())
                }
                .buttonStyle(.hoverCapsule(.brighten))
                .shortcutHelp(l.newSession, .newSession)
                Button {
                    withAnimation(.snappy(duration: 0.25)) { ui.showInspector.toggle() }
                } label: {
                    Image(systemName: "sidebar.right")
                        .foregroundStyle(Ink.text2)
                        .frame(width: 34, height: 28)
                        .contentShape(Capsule())
                }
                .buttonStyle(.hoverCapsule())
                // места под панель нет: раньше кнопка молча меняла настройку, и панель выскакивала, когда окно растянут
                .disabled(ui.inspectorRoom != .fits)
                .opacity(ui.inspectorRoom == .fits ? 1 : 0.35)
                .shortcutHelp(ui.inspectorRoom.hint(l) ?? l.t("Показать или скрыть панель сессии", "Show or hide the session panel"), .inspector)
                .accessibilityHint(ui.inspectorRoom.hint(l) ?? "")
                .accessibilityLabel(l.t("Показать или скрыть панель сессии", "Show or hide the session panel"))
            }
            .padding(3)
            .glassEffect(.regular, in: .capsule)
        }
    }
}

/// Пустое место, за которое тянется окно без заголовка.
struct WindowDragArea: NSViewRepresentable {
    final class DragView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
        override func mouseDown(with event: NSEvent) {
            // двойной щелчок как по заголовку обычного окна: развернуть или вернуть (zoom), либо свернуть в Dock,
            // если так выбрано в Системных настройках
            if event.clickCount == 2 {
                let action = UserDefaults.standard.string(forKey: "AppleActionOnDoubleClick") ?? "Maximize"
                switch action {
                case "Minimize": window?.miniaturize(nil)
                case "None": break
                default: window?.zoom(nil)
                }
                return
            }
            window?.performDrag(with: event)
        }
    }
    func makeNSView(context: Context) -> NSView { DragView() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Делает окно растягиваемым и разворачиваемым: кнопка zoom в светофоре и двойной клик по WindowDragArea.
/// Окну Settings из SwiftUI эти флаги не даются.
struct ZoomableWindow: NSViewRepresentable {
    final class Probe: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.styleMask.formUnion([.resizable, .miniaturizable])
            window.collectionBehavior.insert(.fullScreenPrimary)
            window.standardWindowButton(.zoomButton)?.isEnabled = true
            // заголовок прозрачный и без черты: иначе под курсором над разделом проступает полоса заголовка
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
            window.toolbar?.showsBaselineSeparator = false
        }
    }
    func makeNSView(context: Context) -> NSView { Probe() }
    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Кнопка свернуть или развернуть проекты, у светофора.
struct SidebarToggle: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var ui: UIState
    var l: L { L(lang) }

    var body: some View {
        Button {
            withAnimation(.snappy(duration: 0.25)) { ui.sidebarCollapsed.toggle() }
        } label: {
            Image(systemName: "sidebar.left")
                .foregroundStyle(Ink.text2)
                .frame(width: 34, height: 28)
                .contentShape(Capsule())
        }
        .buttonStyle(.hoverCapsule())
        .shortcutHelp(l.t("Свернуть или развернуть проекты", "Collapse or expand projects"), .sidebar)
        .accessibilityLabel(l.t("Свернуть или развернуть проекты", "Collapse or expand projects"))
    }
}

/// Проекты, свернутые в рельсу: только проекты с открытыми сессиями, цветной кружок с буквами и точка статуса,
/// янтарная, если сессия ждет. Остальные проекты в меню под папкой. Клик открывает экран проекта.
struct SidebarRail: View {
    @ObservedObject private var icons = ProjectIcons.shared
    @ObservedObject private var liveSessions = LiveSessions.shared
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState

    /// Проект, который сейчас тащат в рельсе.
    @State private var dragging: String?

    var l: L { L(backend.state.lang) }

    /// Сколько сессий проекта открыто и в каком они состоянии: ждущая важнее работающей, работающая важнее простоя.
    private func state(_ p: AppState.Project) -> (count: Int, status: String?) {
        let (tabs, others) = workspace.openSessions(in: p, state: backend.state)
        let statuses = tabs.map(\.status) + others.map(\.status)
        let status = statuses.contains("waiting") ? "waiting" : statuses.contains("busy") ? "busy" : nil
        return (tabs.count + others.count, status)
    }

    /// Две буквы проекта: "Ag" для agentmeister, "OI" для orbit-ios.
    private func initials(_ name: String) -> String {
        let parts = name.split(whereSeparator: { $0 == "-" || $0 == "_" || $0 == "." || $0 == " " })
        if parts.count >= 2, let a = parts[0].first, let b = parts[1].first { return (String(a) + String(b)).uppercased() }
        return String(name.prefix(2)).capitalized
    }

    /// Свой постоянный оттенок у каждого проекта, по имени.
    private func hue(_ name: String) -> Double {
        Double(name.unicodeScalars.reduce(UInt32(7)) { ($0 &* 31) &+ $1.value } % 360) / 360
    }

    var body: some View {
        // проекты прокручиваются во всю высоту рельсы, под место светофора и под закрепленный внизу host-run
        ScrollView {
                VStack(spacing: 8) {
                    ForEach(workspace.sidebarProjects(backend.state)) { project in
                        let s = state(project)
                        // выделен один проект: открытый экран проекта, а без него проект текущей вкладки
                        let current = ui.projectScreen.map { $0 == project.path } ?? (workspace.current?.spec.projectPath == project.path)
                        Button {
                            if ui.projectScreen == project.path {
                                // повторный клик закрывает экран проекта и возвращает к вкладке
                                ui.projectScreen = nil
                            } else if let tab = workspace.tabs.first(where: { $0.spec.projectPath == project.path }) {
                                workspace.selected = tab.id
                                ui.projectScreen = nil
                            } else {
                                ui.projectScreen = project.path
                            }
                        } label: {
                            Group {
                                if project.isHome {
                                    // та же иконка домашней папки, что в развернутом списке и на экране проекта
                                    HomeIcon()
                                        .frame(width: 32, height: 32)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                } else if let image = icons.icon(for: project.path) {
                                    Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                                        .frame(width: 32, height: 32)
                                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                } else {
                                    Text(initials(project.name))
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .frame(width: 32, height: 32)
                                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .fill(Color(hue: hue(project.name), saturation: 0.45, brightness: 0.62)))
                                }
                            }
                            .frame(width: 46, height: 44)
                            // выбранный проект на мягкой подложке, как выбранная строка в развернутом списке,
                            // под курсором легкая подсветка
                            .modifier(HoverFill(selected: current, radius: 12))
                            .overlay(alignment: .bottomTrailing) {
                                if s.count > 0 {
                                    SessionDot(status: s.status, size: 9)
                                        .padding(2)
                                        .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                                        .offset(x: -1, y: -1)
                                }
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .help(project.name + (s.count == 0 ? "" : " · " + (s.status == "waiting" ? l.t("ждет ответа", "waiting for you")
                              : s.status == "busy" ? l.t("работает", "working") : l.t("открыто \(s.count)", "\(s.count) open"))))
                        .contextMenu {
                            Button(l.newSession) {
                                workspace.launch(LaunchSpec.quick(project, state: backend.state), state: backend.state, ui: ui)
                            }
                            Button(l.t("Обзор проекта", "Project overview")) { ui.projectScreen = project.path }
                            Button(l.openTerminalHere) {
                                workspace.launchTerminal(name: project.name, path: project.path, state: backend.state, ui: ui)
                            }
                        }
                        // перетаскивание двигает вкладки проекта, поэтому тащить можно только проект с вкладками
                        .onDrag {
                            ReorderDrop.began = Date()
                            dragging = workspace.hasTabs(in: project, state: backend.state) ? project.path : nil
                            return NSItemProvider(object: project.path as NSString)
                        }
                        .onDrop(of: [.text], delegate: ReorderDrop(target: project.path, dragging: $dragging) { from, to in
                            workspace.moveProject(from, to: to, state: backend.state)
                        })
                    }
                }
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity)
                .animation(.snappy, value: workspace.sidebarProjects(backend.state).map(\.path))
            }
            .scrollIndicators(.never)
            .safeAreaBar(edge: .top, spacing: 0) {
                // место светофора: ровное размытие и линия на всю ширину рельсы, как у host-run снизу
                VStack(spacing: 0) {
                    Color.clear.frame(height: 40).frame(maxWidth: .infinity).background(WindowDragArea())
                    MacSwitcher(compact: true).padding(.bottom, 8)
                }
                    .overlay(alignment: .bottom) { Rectangle().fill(Ink.hairline).frame(height: 1) }
                    .blurBar(edge: .top, fade: false)
            }
            .safeAreaBar(edge: .bottom, spacing: 0) {
                // режимы и host-run одной кнопкой: точки режимов, сколько включено, точка host-run в углу
                RailStatusButton()
                    .frame(maxWidth: .infinity)
                    .padding(.top, 10)
                    .padding(.bottom, 14)
                    .overlay(alignment: .top) {
                        Rectangle().fill(Ink.hairline).frame(height: 1)
                    }
                    .blurBar(edge: .bottom, fade: false)
            }
        .frame(maxHeight: .infinity)
    }
}

/// Низ узкой панели проектов: одна кнопка на режимы и host-run. На ней точка на каждый режим (залитая, если
/// включен), "включено / всего" и точка состояния host-run в углу. Клик открывает окошко, где режимы
/// переключаются плитками, а ниже строка host-run со ссылкой в его настройки.
struct RailStatusButton: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var updates = Updates.shared
    @State private var open = false

    var l: L { L(backend.state.lang) }
    private var keys: [String] { SidebarFooter.order.filter { backend.state.modes[$0] != nil } }
    private func on(_ key: String) -> Bool { backend.state.modes[key] ?? false }

    var body: some View {
        let count = keys.filter(on).count
        let host = backend.state.hostRun
        Button { open.toggle() } label: {
            VStack(spacing: 4) {
                HStack(spacing: 3) {
                    ForEach(keys, id: \.self) { key in
                        Circle()
                            .fill(on(key) ? Color.accentColor : .clear)
                            .overlay(Circle().strokeBorder(on(key) ? .clear : Ink.muted, lineWidth: 1))
                            .frame(width: 5, height: 5)
                    }
                }
                Text("\(count) / \(keys.count)")
                    .font(.system(size: 11, weight: .semibold))
                    .monospacedDigit()
            }
            .foregroundStyle(open ? Ink.modeOn : Ink.text2)
            .frame(width: 52, height: 44)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(open ? Ink.modeOnBg : Ink.chip))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(open ? Ink.modeOnBorder : .clear))
            .overlay(alignment: .bottomTrailing) {
                if let host {
                    Circle().fill(host.running ? SessionDot.idle : Ink.amberDot)
                        .frame(width: 8, height: 8)
                        .padding(2)
                        .background(Circle().fill(Color(nsColor: .windowBackgroundColor)))
                        .offset(x: 3, y: 3)
                }
            }
        }
        .buttonStyle(.hover(10, .overlay))
        .help(l.t("Режимы: включено \(count) из \(keys.count)", "Modes: \(count) of \(keys.count) on")
              + (host.map { " · " + $0.status(l) } ?? ""))
        .accessibilityLabel(l.t("Режимы, включено \(count) из \(keys.count)", "Modes, \(count) of \(keys.count) on"))
        .popover(isPresented: $open, arrowEdge: .trailing) { popover }
        .task {
            // демо rail для скриншота: окошко открыто. Сразу при появлении кнопки popover не показывается
            guard Demo.active && Demo.scene == "rail" else { return }
            try? await Task.sleep(for: .seconds(3))
            open = true
        }
    }

    private var popover: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(l.modes).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text2)
                Spacer()
                SettingsLink { Text(l.t("Настройки", "Settings")).font(.system(size: 12)) }
                    .buttonStyle(.link)
                    .simultaneousGesture(TapGesture().onEnded {
                        UserDefaults.standard.set("modes", forKey: "settingsSection")
                        open = false
                    })
            }
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(keys, id: \.self) { key in
                    let isOn = on(key)
                    Button { backend.setMode(key, on: !isOn) } label: {
                        HStack(spacing: 8) {
                            Circle()
                                .fill(isOn ? Color.accentColor : .clear)
                                .overlay(Circle().strokeBorder(isOn ? .clear : Ink.muted, lineWidth: 1))
                                .frame(width: 7, height: 7)
                            Text(key).font(.system(size: 13, weight: isOn ? .semibold : .regular))
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(isOn ? Ink.modeOn : Ink.muted)
                        .padding(.horizontal, 10)
                        .frame(height: 36)
                        .background(RoundedRectangle(cornerRadius: 9).fill(isOn ? Ink.modeOnBg : .clear))
                        .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(isOn ? Ink.modeOnBorder : Ink.modeOffBorder))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(l.modeTitle(key) + ". " + SidebarFooter.hint(key, l))
                    .accessibilityLabel(key + ", " + SidebarFooter.hint(key, l))
                    .accessibilityAddTraits(isOn ? .isSelected : [])
                }
            }
            Text(l.t("Клик переключает режим, подсказка при наведении объясняет его.",
                     "Click a mode to switch it, hover to see what it does."))
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
            // в демо Sparkle не запущен, строка обновлений там все равно видна для снимка
            let canUpdate = updates.available || Demo.active
            if backend.state.hostRun != nil || canUpdate {
                Divider()
                VStack(spacing: 2) {
                    if let h = backend.state.hostRun {
                        // вся строка ведет в настройки host-run со списком команд
                        SettingsLink {
                            row {
                                GlowDot(color: h.dot)
                                Text(h.running ? h.status(l) + " · " + l.commands(h.commands) : h.status(l))
                            }
                        }
                        .buttonStyle(.hover(8, .overlay))
                        .simultaneousGesture(TapGesture().onEnded {
                            UserDefaults.standard.set("proxy", forKey: "settingsSection")
                            open = false
                        })
                        .help(l.t("Настройки host-run и список команд", "host-run settings and its command list"))
                    }
                    if canUpdate {
                        if let version = updates.ready {
                            Button { open = false; updates.installNow() } label: {
                                row {
                                    Image(systemName: "arrow.down.circle.fill").foregroundStyle(Color.accentColor)
                                    Text(l.t("Перезапустить и обновить до \(version)", "Restart to update to \(version)"))
                                }
                            }
                            .buttonStyle(.hover(8, .overlay))
                        } else {
                            Button { open = false; updates.check() } label: {
                                row {
                                    Image(systemName: "arrow.triangle.2.circlepath").foregroundStyle(Ink.muted)
                                    Text(l.t("Проверить обновления…", "Check for Updates…"))
                                }
                            }
                            .buttonStyle(.hover(8, .overlay))
                        }
                    }
                }
                .padding(.horizontal, -8)
            }
        }
        .padding(14)
        .frame(width: 320)
    }

    /// Строка окошка на всю ширину: значок, текст и стрелка, нажимается целиком.
    private func row<Content: View>(@ViewBuilder _ content: () -> Content) -> some View {
        HStack(spacing: 8) {
            content()
            Spacer(minLength: 4)
            Image(systemName: "chevron.right").font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.faint)
        }
        .font(.system(size: 13))
        .foregroundStyle(Ink.text)
        .padding(.horizontal, 8)
        .frame(height: 32)
        .contentShape(Rectangle())
    }
}

/// Сдвигает светофор окна внутрь карточки проектов, чтобы кнопки не касались ее скругленной рамки.
/// AppKit возвращает кнопки на место при каждой раскладке заголовка, поэтому сдвиг повторяется.
struct TrafficLightsInset: NSViewRepresentable {
    var dx: CGFloat = 14
    var dy: CGFloat = 9

    final class Probe: NSView {
        var dx: CGFloat = 0, dy: CGFloat = 0
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard let window else { return }
            for name in [NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
                         NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification] {
                observers.append(NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.place() }
                })
            }
            DispatchQueue.main.async { self.place() }
        }

        /// Смена светлой и темной темы тоже раскладывает заголовок заново и возвращает кнопки на место.
        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            DispatchQueue.main.async { self.place() }
        }

        func place() {
            guard let window, !window.styleMask.contains(.fullScreen) else { return }
            let kinds: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
            for (i, kind) in kinds.enumerated() {
                guard let button = window.standardWindowButton(kind), let bar = button.superview else { continue }
                let x = 7 + CGFloat(i) * 20 + dx
                let y = (bar.bounds.height - button.frame.height) / 2 - dy
                button.setFrameOrigin(NSPoint(x: x, y: y))
            }
        }

        deinit { observers.forEach(NotificationCenter.default.removeObserver) }
    }

    func makeNSView(context: Context) -> Probe {
        let v = Probe()
        v.dx = dx
        v.dy = dy
        return v
    }

    func updateNSView(_ nsView: Probe, context: Context) {
        DispatchQueue.main.async { nsView.place() }
    }
}
