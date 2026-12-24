import AppKit
import SwiftUI

/// ⌘T: новая вкладка в проекте текущей. Агент или терминал плитками, маршрут переключателем. Сначала выбраны
/// агент и маршрут текущей вкладки, поэтому ⌘T и сразу ↩ открывают такую же вкладку, как раньше.
/// ←→ меняют агента, ⇥ маршрут, ↩ открывает, esc закрывает.
/// В режиме "спрашивать каждый раз" маршрут не выбран: подписка или напрямую, пока не выбрано, открыть нельзя.
/// Тот же лист спрашивает маршрут для запуска в один клик (ui.pendingLaunch): тогда открывает именно его.
struct NewTabSheet: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.dismiss) private var dismiss

    /// nil значит терминал.
    @State private var agent: LaunchSpec.Agent? = .claude
    @State private var direct = false
    /// Маршрут в режиме "спрашивать": vps, vps:<имя> или direct, nil пока не выбран.
    @State private var asked: String?
    @State private var ready = false
    /// Запуск, для которого спрашиваем маршрут. Запоминаем при открытии: ui.pendingLaunch сбрасывается при закрытии.
    @State private var pending: LaunchSpec?
    /// Маршрут попросили выбрать явно («Продолжить с другим маршрутом»): показать все, что бы ни стояло в настройках.
    @State private var choosing = false

    var l: L { L(backend.state.lang) }

    /// Вкладка, от которой открываем: для подзадачи ее агент. Для запуска в один клик сам этот запуск.
    private var base: LaunchSpec? { pending ?? workspace.current.map { workspace.root(of: $0).spec } }
    /// Обычная вкладка агента или терминал, а не служебная команда: ее можно повторить как есть.
    private var baseRepeatable: Bool { base.map { $0.utility == nil || $0.terminal } ?? false }
    /// Чей маршрут по умолчанию: выбранного агента или терминала.
    private var target: RouteTarget { agent.map(RouteTarget.init) ?? .terminal }
    private var asking: Bool { choosing && proxyReady || backend.state.askRoute(target) }
    /// Выбран тот же агент, что у вкладки, от которой открываем: тогда и маршрут ее.
    private var repeatsBase: Bool { pending == nil && baseRepeatable && baseAgent == agent }
    /// Продолжение сессии или запуск с готовым запросом (перенос треда Codex, запрос с экрана проекта): агент
    /// у них уже выбран, меняется только маршрут.
    private var agentLocked: Bool {
        guard let pending else { return false }
        return pending.resumeId != nil || !pending.firstPrompt.isEmpty || !pending.images.isEmpty
    }
    private var routeDirect: Bool { asking ? AskRoute.direct(asked) : direct }
    private var routeSubscription: String? { asking ? AskRoute.subscription(asked) : subscription }
    private var baseAgent: LaunchSpec.Agent? { base.flatMap { $0.terminal ? nil : $0.agent } }
    private var proxyReady: Bool { backend.state.proxy?.configured == true }
    /// Установленные агенты и терминал: неустановленного агента в плитках нет, как и в меню.
    private var choices: [LaunchSpec.Agent?] { backend.state.availableAgents.map(Optional.some) + [nil] }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline) {
                Text(l.newTab).font(.system(size: 17, weight: .semibold))
                Spacer()
                if let base { Text(projectName(base)).foregroundStyle(Ink.muted) }
            }
            HStack(spacing: 12) {
                ForEach(choices, id: \.self) { choice in tile(choice) }
            }
            VStack(alignment: .leading, spacing: 8) {
                if asking {
                    AskRouteCapsule(route: $asked)
                } else if proxyReady {
                    SegmentedCapsule(selection: $direct, options: [
                        (false, l.t("Через proxy", "Via proxy") + (backend.state.proxy?.exit.map { " " + $0 } ?? ""), Ink.teal),
                        (true, l.directly, Ink.direct),
                    ])
                }
                Text((rememberedRoute ? l.t("Как в прошлый раз. ", "Same as last time. ") : "") + routeNote)
                    .font(.system(size: 12))
                    .foregroundStyle(routeDirect || asking && asked == nil ? Ink.amber : Ink.teal)
                    .padding(.horizontal, 4)
            }
            HStack(spacing: 16) {
                Text("←→ " + l.t("агент", "agent"))
                if proxyReady { Text("⇥ " + l.route.lowercased()) }
                Button("esc " + l.t("закрыть", "close")) { dismiss() }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.cancelAction)
                Spacer()
                PillButton(title: l.t("Открыть  ↩", "Open  ↩"), prominent: true) { open() }
                    .keyboardShortcut(.defaultAction)
                    .disabled(asking && asked == nil)
            }
            .font(.system(size: 11))
            .foregroundStyle(Ink.faint)
        }
        .padding(24)
        .frame(width: 560)
        .background(OutsideClickMonitor { dismiss() })
        // стрелки и ⇥ как сочетания клавиш, а не onKeyPress: так они работают, где бы ни был фокус в листе
        .background {
            Group {
                Button("") { step(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("") { step(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("") {
                    if asking { asked = AskRoute.next(after: asked, backend.state, l) } else if proxyReady { direct.toggle() }
                }.keyboardShortcut(.tab, modifiers: [])
            }
            .opacity(0)
            .accessibilityHidden(true)
        }
        .onAppear(perform: preselect)
        // у агентов свои маршруты по умолчанию: другой агент берет свой
        .onChange(of: agent) { if ready && pending == nil { defaultRoute() } }
        .onDisappear { ui.pendingLaunch = nil }
    }

    private func tile(_ choice: LaunchSpec.Agent?) -> some View {
        let on = choice == agent
        let same = baseRepeatable && choice == baseAgent
        let locked = agentLocked && choice != agent
        return Button { if !agentLocked { agent = choice } } label: {
            VStack(spacing: 6) {
                AgentBadge(agent: choice, size: 30)
                    .padding(.bottom, 2)
                Text(choice.map(name) ?? l.t("Терминал", "Terminal"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Ink.text)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                if let choice, choice.experimental {
                    ExperimentalMark(agent: choice, l: l)
                } else {
                    Text(detail(choice))
                        .font(.system(size: 11))
                        .foregroundStyle(Ink.muted)
                        .multilineTextAlignment(.center)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity)
            .frame(height: 132)
            .background(RoundedRectangle(cornerRadius: 16).fill(on ? Color.accentColor.opacity(0.22) : Ink.card))
            .overlay(RoundedRectangle(cornerRadius: 16)
                .strokeBorder(on ? Color.accentColor : Ink.buttonBorder, lineWidth: on ? 2 : 1))
            // агент текущей вкладки помечен в углу: ⌘T и ↩ откроют такую же вкладку
            .overlay(alignment: .topTrailing) {
                if same {
                    Text(l.t("текущая", "current"))
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(Ink.muted)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(Ink.chip))
                        .padding(8)
                }
            }
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .opacity(locked ? 0.35 : 1)
        .disabled(locked)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Вторая строка плитки: что откроется.
    private func detail(_ choice: LaunchSpec.Agent?) -> String {
        switch choice {
        case .claude?: return claudeRemote ? l.t("с Remote Control", "with Remote Control") : l.t("новая сессия", "new session")
        case .codex?: return l.t("новый тред Codex CLI", "new Codex CLI thread")
        case .agy?: return l.t("новая сессия Antigravity CLI", "new Antigravity CLI session")
        case .ori?: return l.t("новая сессия Ori Code, OpenRouter", "new Ori Code session, OpenRouter")
        case nil:
            let shell = (LaunchSpec.loginShell as NSString).lastPathComponent
            return l.t("\(shell) в папке проекта", "\(shell) in the project folder")
        }
    }

    private func name(_ agent: LaunchSpec.Agent) -> String { agent.name }

    /// Выбран тот маршрут, с которым продолжаемая сессия шла раньше.
    private var rememberedRoute: Bool {
        guard let pending, pending.routeRemembered, routeDirect == pending.direct else { return false }
        return routeDirect || routeSubscription == pending.subscription
    }

    private var routeNote: String {
        if asking && asked == nil {
            return pending?.resumeId != nil ? l.t("Выбери маршрут, чтобы продолжить сессию", "Pick a route to resume the session")
                : l.t("Выбери маршрут: подписку или напрямую", "Pick a route: a subscription or direct")
        }
        if routeDirect { return l.directWarning }
        let proxy = backend.state.proxy
        // важнее, через какой сервер выйдет вкладка, чем локальный порт mihomo. Порт только пока выход неизвестен
        if let exit = proxy?.exitShort(for: routeSubscription) {
            let out = l.t("выход \(exit)", "exit \(exit)")
            switch agent {
            case .codex?, .ori?: return l.t("строгий профиль, ", "strict profile, ") + out
            case .agy?: return l.t("песочница agy, ", "agy sandbox, ") + out
            case nil: return l.t("Выход \(exit)", "Exit \(exit)")
            default: return "sandbox-exec, " + out
            }
        }
        let port = proxy?.port(for: routeSubscription) ?? proxy?.port ?? 17890
        if agent == .codex || agent == .ori {
            return l.t("строгий профиль, сеть только через mihomo", "strict profile, network only through mihomo")
        }
        if agent == .agy { return l.t("песочница agy, proxy 127.0.0.1:\(port)", "agy sandbox, proxy 127.0.0.1:\(port)") }
        if agent == nil { return l.t("сеть через 127.0.0.1:\(port)", "network via 127.0.0.1:\(port)") }
        return l.t("sandbox-exec, сеть через 127.0.0.1:\(port)", "sandbox-exec, network via 127.0.0.1:\(port)")
    }

    /// Remote Control нового Claude всегда из настройки на карточке Claude Code, даже когда вкладка повторяет текущую.
    private var claudeRemote: Bool { backend.state.remoteControlDefault }

    /// Подписка текущей вкладки, если она шла через proxy и агент тот же, иначе подписка агента по умолчанию.
    private var subscription: String? {
        Self.subscription(repeating: repeatsBase ? base : pending.flatMap { $0.routeRemembered ? $0 : nil },
                          otherwise: backend.state.defaultSubscription(target))
    }

    /// nil у вкладки через proxy значит «по очереди», а не «не выбрано»: повторяется и он.
    static func subscription(repeating base: LaunchSpec?, otherwise: String?) -> String? {
        guard let base, base.proxied else { return otherwise }
        return base.subscription
    }

    private func projectName(_ spec: LaunchSpec) -> String {
        backend.state.project(containing: spec.projectPath)?.name ?? spec.projectName
    }

    private func step(_ delta: Int) {
        guard !agentLocked else { return }
        let choices = self.choices
        let index = choices.firstIndex(of: agent) ?? 0
        agent = choices[(index + delta + choices.count) % choices.count]
    }

    private func preselect() {
        guard !ready else { return }
        ready = true
        pending = ui.pendingLaunch
        choosing = pending != nil && ui.choosingRoute
        if let pending {
            agent = pending.terminal ? nil : pending.agent
            if !asking { direct = !pending.proxied }
            // прежний маршрут сессии уже выбран: ↩ продолжает ее так же, другой выбирают явно
            if asking, pending.routeRemembered {
                asked = AskRoute.key(direct: pending.direct, subscription: pending.subscription)
            }
            if !proxyReady { direct = true; asked = "direct" }
            return
        }
        agent = baseRepeatable && baseAgent.map(backend.state.hasAgent) != false ? baseAgent : backend.state.preferredAgent
        defaultRoute()
    }

    /// Маршрут вкладки, от которой открываем, если агент тот же, иначе маршрут агента по умолчанию.
    private func defaultRoute() {
        if repeatsBase, let base {
            direct = !base.proxied
        } else {
            direct = backend.state.routeDirect(target)
        }
        if !proxyReady { direct = true; asked = "direct" }
    }

    private func open() {
        guard let base, !(asking && asked == nil) else { return }
        let state = backend.state
        let direct = routeDirect, subscription = routeSubscription
        dismiss()
        // запуск в один клик: его запрос, картинки и продолжение сессии остаются, меняются маршрут и, если выбран
        // другой, агент
        if let pending, pending.terminal == (agent == nil), agent == nil || pending.agent == agent {
            if pending.terminal {
                workspace.open(.terminal(name: pending.projectName, path: pending.projectPath, direct: direct,
                                         subscription: subscription))
            } else {
                var spec = pending
                spec.direct = direct
                spec.subscription = direct ? nil : subscription
                workspace.open(spec)
            }
            return
        }
        guard let agent else {
            workspace.openTerminal(name: base.projectName, path: base.projectPath, direct: direct, state: state,
                                   subscription: subscription)
            return
        }
        // та же вкладка, что текущая: повторяем ее с подпиской и флагами, а Remote Control берем из настройки
        if pending == nil, baseRepeatable, !base.terminal, base.agent == agent, base.proxied == !direct,
           asking ? base.subscription == subscription : true {
            var spec = base
            spec.startOver()
            spec.remoteControl = agent == .claude && claudeRemote
            workspace.open(spec)
            return
        }
        var spec = LaunchSpec(projectName: base.projectName, projectPath: base.projectPath, agent: agent,
                              direct: direct, subscription: direct ? nil : subscription)
        spec.remoteControl = agent == .claude && claudeRemote
        // Ori без модели: лист New session с выбором модели, когда этот лист закроется
        if spec.needsOriModel {
            let path = base.projectPath
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { workspace.askOriModel(project: path, ui: ui) }
            return
        }
        workspace.open(spec)
    }
}
