import AppKit
import SwiftUI

/// ⌘T: новая вкладка в проекте текущей. Агент или терминал плитками, маршрут переключателем. Сначала выбраны
/// агент и маршрут текущей вкладки, поэтому ⌘T и сразу ↩ открывают такую же вкладку, как раньше.
/// ←→ меняют агента, ⇥ маршрут, ↩ открывает, esc закрывает.
struct NewTabSheet: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss

    /// nil значит терминал.
    @State private var agent: LaunchSpec.Agent? = .claude
    @State private var direct = false
    @State private var ready = false

    var l: L { L(backend.state.lang) }

    /// Вкладка, от которой открываем: для подзадачи ее агент.
    private var base: LaunchSpec? { workspace.current.map { workspace.root(of: $0).spec } }
    /// Обычная вкладка агента или терминал, а не служебная команда: ее можно повторить как есть.
    private var baseRepeatable: Bool { base.map { $0.utility == nil || $0.terminal } ?? false }
    private var baseAgent: LaunchSpec.Agent? { base.flatMap { $0.terminal ? nil : $0.agent } }
    private var proxyReady: Bool { backend.state.proxy?.configured == true }
    private static let choices: [LaunchSpec.Agent?] = [.claude, .codex, .agy, nil]

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            HStack(alignment: .firstTextBaseline) {
                Text(l.newTab).font(.system(size: 17, weight: .semibold))
                Spacer()
                if let base { Text(projectName(base)).foregroundStyle(Ink.muted) }
            }
            HStack(spacing: 12) {
                ForEach(Self.choices, id: \.self) { choice in tile(choice) }
            }
            VStack(alignment: .leading, spacing: 8) {
                if proxyReady {
                    SegmentedCapsule(selection: $direct, options: [
                        (false, l.t("Через proxy", "Via proxy") + (backend.state.proxy?.exit.map { " " + $0 } ?? ""), Ink.teal),
                        (true, l.directly, Ink.direct),
                    ])
                }
                Text(routeNote)
                    .font(.system(size: 12))
                    .foregroundStyle(direct ? Ink.amber : Ink.teal)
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
            }
            .font(.system(size: 11))
            .foregroundStyle(Ink.faint)
        }
        .padding(24)
        .frame(width: 560)
        // стрелки и ⇥ как сочетания клавиш, а не onKeyPress: так они работают, где бы ни был фокус в листе
        .background {
            Group {
                Button("") { step(-1) }.keyboardShortcut(.leftArrow, modifiers: [])
                Button("") { step(1) }.keyboardShortcut(.rightArrow, modifiers: [])
                Button("") { if proxyReady { direct.toggle() } }.keyboardShortcut(.tab, modifiers: [])
            }
            .opacity(0)
            .accessibilityHidden(true)
        }
        .onAppear(perform: preselect)
    }

    private func tile(_ choice: LaunchSpec.Agent?) -> some View {
        let on = choice == agent
        let same = baseRepeatable && choice == baseAgent
        return Button { agent = choice } label: {
            VStack(spacing: 6) {
                AgentBadge(agent: choice, size: 30)
                    .padding(.bottom, 2)
                Text(choice.map(name) ?? l.t("Терминал", "Terminal"))
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(Ink.text)
                Text(detail(choice))
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.muted)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 12)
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
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    /// Вторая строка плитки: что откроется.
    private func detail(_ choice: LaunchSpec.Agent?) -> String {
        switch choice {
        case .claude?: return claudeRemote ? l.t("с Remote Control", "with Remote Control") : l.t("новая сессия", "new session")
        case .codex?: return l.t("новый тред Codex CLI", "new Codex CLI thread")
        case .agy?: return l.t("новая сессия Antigravity CLI", "new Antigravity CLI session")
        case nil:
            let shell = (LaunchSpec.loginShell as NSString).lastPathComponent
            return l.t("\(shell) в папке проекта", "\(shell) in the project folder")
        }
    }

    private func name(_ agent: LaunchSpec.Agent) -> String { agent.name }

    private var routeNote: String {
        if direct { return l.directWarning }
        let proxy = backend.state.proxy
        let port = proxy?.port(for: subscription) ?? proxy?.port ?? 17890
        if agent == .codex { return l.t("строгий профиль, сеть только через mihomo", "strict profile, network only through mihomo") }
        if agent == .agy { return l.t("песочница agy, proxy 127.0.0.1:\(port)", "agy sandbox, proxy 127.0.0.1:\(port)") }
        if agent == nil { return l.t("сеть через 127.0.0.1:\(port)", "network via 127.0.0.1:\(port)") }
        return l.t("sandbox-exec, сеть через 127.0.0.1:\(port)", "sandbox-exec, network via 127.0.0.1:\(port)")
    }

    /// Remote Control нового Claude как у текущей вкладки Claude, а без нее включен, как в листе новой сессии.
    private var claudeRemote: Bool { base.map { $0.claudeSession ? $0.remoteControl : true } ?? true }

    /// Подписка текущей вкладки, если она шла через proxy, иначе подписка по умолчанию.
    private var subscription: String? {
        if let base, base.proxied, let sub = base.subscription { return sub }
        return backend.state.defaultSubscription
    }

    private func projectName(_ spec: LaunchSpec) -> String {
        backend.state.project(containing: spec.projectPath)?.name ?? spec.projectName
    }

    private func step(_ delta: Int) {
        let index = Self.choices.firstIndex(of: agent) ?? 0
        agent = Self.choices[(index + delta + Self.choices.count) % Self.choices.count]
    }

    private func preselect() {
        guard !ready else { return }
        ready = true
        if let base, baseRepeatable {
            agent = baseAgent
            direct = !base.proxied
        } else {
            agent = AgentPrefs.preferredAgent
            direct = backend.state.proxy?.defaultRoute == "direct"
        }
        if !proxyReady { direct = true }
    }

    private func open() {
        guard let base else { return }
        let state = backend.state
        dismiss()
        guard let agent else {
            workspace.openTerminal(name: base.projectName, path: base.projectPath, direct: direct, state: state,
                                   subscription: subscription)
            return
        }
        // та же вкладка, что текущая: повторяем ее целиком, с подпиской, Remote Control и флагами
        if baseRepeatable, !base.terminal, base.agent == agent, base.proxied == !direct {
            var spec = base
            spec.resumeId = nil
            spec.firstPrompt = ""
            spec.images = []
            workspace.open(spec)
            return
        }
        var spec = LaunchSpec(projectName: base.projectName, projectPath: base.projectPath, agent: agent,
                              direct: direct, subscription: direct ? nil : subscription)
        spec.remoteControl = agent == .claude && claudeRemote
        workspace.open(spec)
    }
}
