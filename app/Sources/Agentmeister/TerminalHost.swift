import AppKit
import SwiftTerm
import SwiftUI

struct DetailView: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var workspace: Workspace

    var l: L { L(lang) }

    @EnvironmentObject var ui: UIState

    var body: some View {
        if let path = ui.projectScreen {
            ProjectView(path: path)
        } else if let id = ui.sessionPreview {
            SessionPreviewScreen(id: id)
        } else if workspace.tabs.isEmpty {
            ContentUnavailableView {
                Label(l.noTabs, systemImage: "terminal")
            } description: {
                Text(l.noTabsHint(ShortcutStore.shared.label(.newSession)))
            } actions: {
                if !workspace.previousTabs.isEmpty { PreviousTabsRow() }
            }
        } else {
            VStack(spacing: 10) {
                TabStrip()
                if let tab = workspace.current {
                    let root = workspace.root(of: tab)
                    let subtasks = workspace.subtasks(of: root)
                    SubtaskRowHost(root: root, subtasks: subtasks)
                    TabAlert(tab: tab)
                        .id(tab.id)
                }
                TerminalHost(tab: workspace.current)
                    .clipShape(.windowCard)
                    .overlay {
                        // под полосой запроса: ее метки у полосы прокрутки остаются сверху
                        if let tab = workspace.current, tab.spec.claudeSession || tab.spec.codexSession {
                            PinnedInputBar(tab: tab).clipShape(.windowCard)
                        }
                    }
                    .overlay {
                        if let tab = workspace.current, tab.spec.claudeSession || tab.spec.codexSession {
                            StickyPromptBar(tab: tab).clipShape(.windowCard)
                        }
                    }
                    .overlay(alignment: .topTrailing) {
                        if let tab = workspace.current { TerminalFindOverlay(tab: tab) }
                    }
                    .overlay {
                        if let tab = workspace.current { SleepOverlay(tab: tab).clipShape(.windowCard) }
                    }
                    .overlay {
                        if let tab = workspace.current { InputTranslationOverlay(tab: tab).clipShape(.windowCard) }
                    }

                    .overlay {
                        if let tab = workspace.current { TranslateKeyCard(tab: tab).clipShape(.windowCard) }
                    }
            }
        }
    }
}

/// Превью закрытой сессии вместо терминала. Продолжить открывает ее во вкладке, Esc и ⌘W возвращают к вкладкам.
struct SessionPreviewScreen: View {
    @EnvironmentObject var ui: UIState
    let id: String

    var body: some View {
        SessionDetail(id: id, onOpened: { ui.sessionPreview = nil }, onDeleted: { ui.sessionPreview = nil })
            .id(id)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.regularMaterial))
            .clipShape(.windowCard)
            .background {
                Button("") { ui.sessionPreview = nil }
                    .keyboardShortcut(.cancelAction)
                    .hidden()
                    .accessibilityHidden(true)
            }
    }
}

/// Меню "+" в полосе вкладок и у проекта в боковой панели: Claude Code, Codex и терминал по маршруту по умолчанию
/// из настроек proxy. Пока зажат ⌥, те же пункты открывают другим маршрутом. Без настроенного proxy только напрямую.
struct ProjectLaunchActions: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    let project: AppState.Project?

    var body: some View {
        let l = L(backend.state.lang)
        let state = backend.state
        let proxyReady = state.proxy?.configured == true
        // у каждого агента и терминала свой маршрут по умолчанию: он написан после названия
        let routes = AskRoute.options(state, l)
        Section(l.t("Новая вкладка", "New tab")) {
            ForEach(state.availableAgents.map { Optional($0) } + [nil], id: \.self) { agent in
                let target = agent.map(RouteTarget.init) ?? .terminal
                let title = agent?.name ?? l.t("Терминал", "Terminal")
                let direct = state.routeDirect(target)
                if !proxyReady {
                    Button { openNew(agent, direct: true) } label: { label(title, agent) }
                } else if state.askRoute(target) {
                    // "спрашивать каждый раз": подменю с маршрутами, по очереди, подписки, напрямую
                    Menu {
                        ForEach(Array(routes.enumerated()), id: \.offset) { i, route in
                            if i == routes.count - 1 || i == 1 && routes.count > 2 { Divider() }
                            Button(route.1) { openNew(agent, route: route.0) }
                        }
                    } label: { label(title, agent) }
                } else {
                    let via = direct ? l.t("напрямую", "direct")
                        : state.defaultSubscription(target) ?? l.t("через proxy", "via proxy")
                    Button { openNew(agent, direct: direct) } label: { label(title + " · " + via, agent) }
                        .modifierKeyAlternate(.option) {
                            Button { openNew(agent, direct: !direct) } label: {
                                label(title + " · " + (direct ? l.t("через proxy", "via proxy") : l.t("напрямую", "direct")), agent)
                            }
                        }
                }
            }
        }
        if proxyReady {
            Divider()
            // Подсказка без запасной версии и длиннее любого пункта с ⌥: NSMenu расширяется под пункт, который
            // появился при зажатом ⌥, и после отпускания уже не сужается. Так ширина известна с открытия
            Button(l.t("Удерживайте ⌥, чтобы открыть другим маршрутом: через proxy или напрямую",
                       "Hold ⌥ to open with the other route: through the proxy or direct")) {}
                .disabled(true)
        }
    }

    private func label(_ title: String, _ agent: LaunchSpec.Agent?) -> some View {
        Label {
            Text(title)
        } icon: {
            if let icon = AgentIcons.menuIcon(agent) {
                Image(nsImage: icon)
            } else {
                Image(systemName: agent == nil ? "terminal" : agent == .codex ? "hexagon" : agent == .agy ? "airplane" : agent == .ori ? "circle.hexagongrid" : "sparkle")
            }
        }
    }

    /// Маршрут из подменю режима "спрашивать": vps, vps:<имя> или direct.
    private func openNew(_ agent: LaunchSpec.Agent?, route: String?) {
        openNew(agent, direct: AskRoute.direct(route), subscription: AskRoute.subscription(route))
    }

    private func openNew(_ agent: LaunchSpec.Agent?, direct: Bool) {
        let target = agent.map(RouteTarget.init) ?? .terminal
        openNew(agent, direct: direct, subscription: direct ? nil : backend.state.defaultSubscription(target))
    }

    private func openNew(_ agent: LaunchSpec.Agent?, direct: Bool, subscription: String?) {
        guard let project else {
            ui.showNewSession = true
            return
        }
        let state = backend.state
        if let agent {
            var spec = LaunchSpec(projectName: project.name, projectPath: project.path, agent: agent,
                                  direct: direct, subscription: subscription)
            // Remote Control как в настройке на карточке Claude Code, так же, как в листе новой сессии и на экране проекта
            spec.remoteControl = agent == .claude && state.remoteControlDefault
            if spec.needsOriModel { return workspace.askOriModel(project: spec.projectPath, ui: ui) }
            workspace.open(spec)
        } else {
            workspace.openTerminal(name: project.name, path: project.path, direct: direct,
                                   state: state, subscription: subscription)
        }
    }
}

/// Показывает терминал выбранной вкладки. NSView терминала не пересоздается, только меняется местами.
struct TerminalHost: NSViewRepresentable {
    let tab: TerminalTab?
    /// Выбранная тема. SwiftUI зовет updateNSView, только когда меняется вход вида, поэтому тема входит в него:
    /// иначе открытая вкладка брала новую тему лишь при следующей перерисовке по другому поводу.
    var theme = TerminalPrefs.themeSelection

    /// Терминал занимает все, что ему дали, и не диктует высоту сам: иначе баннер над ним выталкивал бы
    /// полосу вкладок за верх окна.
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions(by: CGSize(width: 400, height: 200))
    }

    func makeNSView(context: Context) -> NSView {
        let container = NSView()
        container.wantsLayer = true
        // Без обрезки SwiftTerm дорисовывает символ за левым краем
        container.layer?.masksToBounds = true
        return container
    }

    func updateNSView(_ container: NSView, context: Context) {
        let colors = TerminalThemes.resolve(TerminalPrefs.colors, windowDark: context.environment.colorScheme == .dark)
        container.layer?.backgroundColor = colors.background.cgColor
        guard let term = tab?.view else {
            container.subviews.forEach { $0.removeFromSuperview() }
            return
        }
        TerminalThemes.apply(colors, to: term)
        if term.superview !== container {
            container.subviews.forEach { $0.removeFromSuperview() }
            term.translatesAutoresizingMaskIntoConstraints = false
            container.addSubview(term)
            NSLayoutConstraint.activate([
                term.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: TerminalTab.terminalLeadingInset),
                term.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -8),
                term.topAnchor.constraint(equalTo: container.topAnchor, constant: 14),
                term.bottomAnchor.constraint(equalTo: container.bottomAnchor, constant: -TerminalTab.terminalBottomInset),
            ])
        }
        // пока открыта панель поиска, фокус у ее поля, а не у терминала
        if tab?.finding != true {
            // updateNSView идет на каждую перерисовку родителя: фокус ставим, только если его у терминала нет
            DispatchQueue.main.async { if term.window?.firstResponder !== term { term.window?.makeFirstResponder(term) } }
        }
    }
}

/// Панель поиска над терминалом, когда она открыта у этой вкладки.
struct TerminalFindOverlay: View {
    @ObservedObject var tab: TerminalTab

    var body: some View {
        if tab.finding {
            TerminalFindBar(target: tab)
                .padding(.top, 12)
                .padding(.trailing, 16)
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}

/// Поиск по выводу вкладки: поле, "номер из всего", регистр, слово целиком, регулярное выражение, стрелки и
/// закрытие. Enter ищет дальше, Shift+Enter назад, Esc закрывает.
struct TerminalFindBar<Target: FindTarget>: View {
    @Environment(\.appLang) private var lang
    @ObservedObject var target: Target
    @FocusState private var focused: Bool

    var l: L { L(lang) }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "magnifyingglass").font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.muted)
            TextField(l.t("Найти в выводе", "Find in output"), text: $target.findTerm)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .frame(width: 190)
                .focused($focused)
                .onSubmit { target.step(forward: !NSEvent.modifierFlags.contains(.shift)) }
                .onKeyPress(.escape) {
                    target.closeFind()
                    return .handled
                }
            Text(counter)
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(!target.findTerm.isEmpty && target.findPosition.total == 0 ? Ink.amber : Ink.muted)
                .frame(minWidth: 56, alignment: .trailing)
            Rectangle().fill(Ink.hairline).frame(width: 1, height: 16)
            option("Aa", on: target.findOptions.caseSensitive, help: l.t("С учетом регистра", "Match case")) {
                target.findOptions.caseSensitive.toggle()
            }
            option("W", on: target.findOptions.wholeWord, help: l.t("Слово целиком", "Whole word")) {
                target.findOptions.wholeWord.toggle()
            }
            option(".*", on: target.findOptions.regex, help: l.t("Регулярное выражение", "Regular expression")) {
                target.findOptions.regex.toggle()
            }
            Rectangle().fill(Ink.hairline).frame(width: 1, height: 16)
            icon("chevron.up", help: l.t("Предыдущее (⇧⌘G)", "Previous (⇧⌘G)")) { target.step(forward: false) }
            icon("chevron.down", help: l.t("Следующее (⌘G)", "Next (⌘G)")) { target.step(forward: true) }
            icon("xmark", help: l.t("Закрыть (Esc)", "Close (Esc)")) { target.closeFind() }
        }
        .padding(.leading, 14)
        .padding(.trailing, 8)
        .frame(height: 38)
        .glassEffect(.regular, in: Capsule())
        .onAppear { focused = true }
        .onChange(of: target.findFocus) { focused = true }
        .onChange(of: target.findTerm) { target.restartSearch() }
    }

    /// "3/14", "нет совпадений" или пусто, пока ничего не введено. Больше тысячи совпадений SwiftTerm не считает.
    private var counter: String {
        guard !target.findTerm.isEmpty else { return "" }
        let (index, total) = target.findPosition
        if total == 0 { return l.t("нет", "none") }
        return "\(index)/" + (total >= 1000 ? "1000+" : "\(total)")
    }

    private func option(_ title: String, on: Bool, help: String, action: @escaping () -> Void) -> some View {
        Button {
            action()
            target.restartSearch()
        } label: {
            Text(title)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(on ? Ink.modeOn : Ink.muted)
                .frame(width: 26, height: 22)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous).fill(on ? Ink.modeOnBg : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(6))
        .help(help)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func icon(_ name: String, help: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: name)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(Ink.text2)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(.hover(6))
        .help(help)
    }
}

// MARK: - Панель сессии
