import SwiftUI

/// Лист восстановления по макету Restore.dc.html: после сбоя приложения или перезагрузки Mac спрашивает,
/// какие сессии открыть снова. После обычного выхода вкладки открываются без него.
struct RestoreSheet: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    let pending: Workspace.PendingRestore
    @State private var chosen: Set<Int> = []
    @AppStorage(Workspace.reopenSilentlyKey) private var silently = false

    var l: L { L(backend.state.lang) }

    /// Сколько строк видно без прокрутки. Строка 44 точки и 4 между строками.
    private static let visibleRows = 8

    private func count(_ n: Int) -> String { l.count(n, "сессия", "сессии", "сессий", "session", "sessions") }

    var body: some View {
        let n = pending.specs.count
        VStack(alignment: .leading, spacing: 16) {
            Text(pending.reason == .crash ? l.t("Agentmeister закрылся неожиданно", "Agentmeister quit unexpectedly")
                                          : l.t("После перезагрузки", "After the restart"))
                .font(.system(size: 17, weight: .semibold))
            Text(pending.reason == .crash
                 ? l.t("Были открыты \(count(n)). Агенты в них остановились вместе с приложением.",
                       "\(count(n)) \(n == 1 ? "was" : "were") open. Their agents stopped together with the app.")
                 : l.t("До перезагрузки Mac были открыты \(count(n)). Открыть их снова?",
                       "\(count(n)) \(n == 1 ? "was" : "were") open before the Mac restarted. Open \(n == 1 ? "it" : "them") again?"))
                .foregroundStyle(Ink.muted)
            let rows = VStack(spacing: 4) {
                ForEach(Array(pending.specs.enumerated()), id: \.offset) { index, item in
                    row(index, item.spec)
                }
            }
            // много вкладок: список прокручивается, а кнопки остаются на экране
            if n > Self.visibleRows {
                ScrollView { rows }.frame(height: CGFloat(Self.visibleRows) * 48)
            } else {
                rows
            }
            Note(text: l.t("Сессии продолжатся с того же места. Маршрут, режим \"не спать\" и флаги запуска возьмутся те же, что были.",
                           "Sessions resume where they left off, with the same route, stay-awake mode and launch flags."))
            HStack(spacing: 8) {
                Toggle(l.t("Открывать без вопроса", "Reopen without asking"), isOn: $silently)
                Spacer()
                PillButton(title: l.t("Не открывать", "Don't open")) { workspace.finishRestore([], skipped: pending.specs) }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Открыть \(chosen.count)", "Open \(chosen.count)"), prominent: true) {
                    let specs = Array(pending.specs.enumerated())
                    workspace.finishRestore(specs.filter { chosen.contains($0.offset) }.map(\.element),
                                            skipped: specs.filter { !chosen.contains($0.offset) }.map(\.element))
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 560)
        .onAppear { chosen = Set(pending.specs.indices) }
    }

    private func row(_ index: Int, _ spec: LaunchSpec) -> some View {
        let on = chosen.contains(index)
        let title = spec.resumeId.flatMap { id in backend.state.sessions.first { $0.id == id }?.title }.flatMap { $0.isEmpty ? nil : $0 }
            ?? spec.projectName
        return Button {
            if on { chosen.remove(index) } else { chosen.insert(index) }
        } label: {
            HStack(spacing: 10) {
                Image(systemName: on ? "checkmark.square.fill" : "square")
                    .foregroundStyle(on ? Color.accentColor : Ink.muted)
                AgentBadge(agent: spec.agent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title).lineLimit(1).foregroundStyle(on ? Ink.strong : Ink.muted)
                    Text(tilde(spec.projectPath)).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint).lineLimit(1)
                }
                Spacer()
                Text(spec.routeLabel(l))
                    .font(.system(size: 11))
                    .foregroundStyle(spec.direct ? Ink.direct : Ink.teal)
                    .padding(.horizontal, 8)
                    .frame(height: 20)
                    .background(Capsule().fill(spec.direct ? Ink.amberDot.opacity(0.14) : Ink.tealChip))
                if spec.awake {
                    Text(l.t("не спать", "stay awake"))
                        .font(.system(size: 11))
                        .foregroundStyle(Ink.modeOn)
                        .padding(.horizontal, 8)
                        .frame(height: 20)
                        .background(Capsule().fill(Ink.modeOnBg))
                }
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(RoundedRectangle(cornerRadius: 12).fill(on ? Ink.card : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(12))
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Пустое окно: прошлый набор вкладок, который не стали открывать, и кнопка вернуть его.
struct PreviousTabsRow: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace

    var l: L { L(backend.state.lang) }

    static func count(_ n: Int, _ l: L) -> String { l.count(n, "вкладка", "вкладки", "вкладок", "tab", "tabs") }

    var body: some View {
        let names = workspace.previousTabs.map(\.projectName).reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(l.t("Прошлый набор: ", "Previous set: ") + Self.count(workspace.previousTabs.count, l)).foregroundStyle(Ink.strong)
                Text(names.joined(separator: ", ")).font(.system(size: 11.5)).foregroundStyle(Ink.muted).lineLimit(1)
            }
            Spacer(minLength: 12)
            PillButton(title: l.t("Вернуть", "Reopen"), prominent: true, small: true) { workspace.reopenPrevious() }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .frame(width: 400)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Ink.card))
    }
}

extension Workspace.SavedTab {
    @MainActor static var previousURL: URL { Workspace.savedTabsURL.deletingLastPathComponent().appendingPathComponent("tabs-previous.json") }

    init(_ spec: LaunchSpec, sessionId: String?, selected: Bool, id: UUID?) {
        self.init(projectName: spec.projectName, projectPath: spec.projectPath, agent: spec.agent.rawValue, direct: spec.direct,
                  subscription: spec.subscription, sessionId: sessionId, selected: selected, awake: spec.awake,
                  remoteControl: spec.remoteControl, id: id?.uuidString.lowercased(), parent: spec.parent?.uuidString.lowercased(),
                  strict: spec.strict ? true : nil, terminal: spec.terminal ? true : nil)
    }

    /// Запуск этой вкладки. Маршрут сессии берется из закрытой записи (SessionRoutes), если она есть: tabs.json лежит
    /// там, куда сессия в песочнице может писать, и «напрямую» в нем могла поставить она сама.
    @MainActor
    func spec(resume: String?, routes: SessionRoutes? = nil) -> LaunchSpec {
        if terminal == true { return .terminal(name: projectName, path: projectPath, direct: direct, subscription: subscription) }
        var spec = LaunchSpec(projectName: projectName, projectPath: projectPath, agent: LaunchSpec.Agent(rawValue: agent) ?? .claude,
                              direct: direct, subscription: subscription)
        spec.awake = awake ?? false
        spec.remoteControl = remoteControl ?? false
        spec.strict = strict ?? false
        spec.parent = parent.flatMap(UUID.init(uuidString:))
        spec.resumeId = resume
        if let resume, let saved = (routes ?? .shared)[resume] {
            spec.direct = saved.direct
            spec.subscription = saved.subscription
            spec.strict = saved.strict
        }
        return spec
    }

    static func read(_ url: URL) -> [Self] {
        (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([Self].self, from: $0) } ?? []
    }

    static func write(_ tabs: [Self], to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(tabs) { try? data.write(to: url, options: .atomic) }
    }
}
