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
    @Environment(\.appLang) private var lang
    @EnvironmentObject var workspace: Workspace

    var l: L { L(lang) }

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

/// Файлы вкладок между запусками. Они лежат рядом с маршрутами сессий (SessionRoutes), в папке, закрытой на запись
/// сессиям в песочнице: иначе сессия дописала бы себе вкладку напрямую, и приложение открыло бы ее при запуске.
struct TabFiles {
    let folder: URL
    /// Папка прежних версий, открытая на запись всем. Читается один раз, при переезде. Файлы в ней остаются как были:
    /// если вернуться на прежнюю версию, она откроет вкладки, с которыми обновились.
    var old: URL?

    static var standard: TabFiles {
        TabFiles(folder: URL(fileURLWithPath: AppDirs.state + "/proxy"),
                 old: FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Agentmeister"))
    }

    var current: URL { Self.current(folder) }
    var previous: URL { Self.previous(folder) }
    /// Спящие вкладки этого приложения (AsleepTab), читает agentmeister ps.
    var asleep: URL { folder.appendingPathComponent("asleep.json") }
    private static func current(_ folder: URL) -> URL { folder.appendingPathComponent("tabs.json") }
    private static func previous(_ folder: URL) -> URL { folder.appendingPathComponent("tabs-previous.json") }

    /// Вкладки прошлого запуска, набор, который не стали открывать, и когда вкладки записаны.
    /// moved: что оставить от записи из старой папки. Файл в новой появляется сразу, даже пустой, поэтому подложенное в
    /// старую потом уже не прочитается.
    @MainActor
    func load(moved: (Workspace.SavedTab) -> Workspace.SavedTab) -> (tabs: [Workspace.SavedTab], previous: [Workspace.SavedTab], at: Date?) {
        func written(_ url: URL) -> Date? { (try? FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate]) as? Date }
        if FileManager.default.fileExists(atPath: current.path) {
            return (Workspace.SavedTab.read(current), Workspace.SavedTab.read(previous), written(current))
        }
        guard let old else { return ([], [], nil) }
        let tabs = Workspace.SavedTab.read(Self.current(old)).map(moved), skipped = Workspace.SavedTab.read(Self.previous(old)).map(moved)
        if !skipped.isEmpty { Workspace.SavedTab.write(skipped, to: previous) }
        Workspace.SavedTab.write(tabs, to: current)
        return (tabs, skipped, written(Self.current(old)))
    }
}

extension Workspace.SavedTab {
    init(_ spec: LaunchSpec, sessionId: String?, selected: Bool, id: UUID?) {
        self.init(projectName: spec.projectName, projectPath: spec.projectPath, agent: spec.agent.rawValue, direct: spec.direct,
                  subscription: spec.subscription, sessionId: sessionId, selected: selected, awake: spec.awake,
                  remoteControl: spec.remoteControl, id: id?.uuidString.lowercased(), parent: spec.parent?.uuidString.lowercased(),
                  strict: spec.strict ? true : nil, terminal: spec.terminal ? true : nil, todo: spec.todo,
                  awakeUntil: spec.awake ? spec.awakeUntil?.timeIntervalSince1970 : nil)
    }

    /// Запись из старой папки, куда могла писать и сессия в песочнице. «Напрямую» из нее не берем: маршрут либо из
    /// закрытой записи о сессии, либо по умолчанию из настроек. Без настроенного proxy другого маршрута и нет.
    /// Состояние могло не прийти (proxy nil): есть ли proxy, тогда видно по диску, а маршрут и строгость берем строже.
    @MainActor
    func moved(state: AppState, routes: SessionRoutes, proxyOnDisk: Bool = AppState.proxyOnDisk) -> Self {
        var out = self
        if terminal != true, let saved = sessionId.flatMap({ routes[$0] }) {
            (out.direct, out.subscription, out.strict) = (saved.direct, saved.subscription, saved.strict ? true : nil)
            return out
        }
        guard state.proxy?.configured ?? proxyOnDisk else { return out }
        if state.proxy == nil || state.proxy?.strict == true { out.strict = true }
        guard direct else { return out }
        let target = terminal == true ? .terminal : RouteTarget(LaunchSpec.Agent(rawValue: agent) ?? .claude)
        out.direct = state.proxy != nil && state.routeDirect(target)
        out.subscription = out.direct ? nil : state.defaultSubscription(target)
        return out
    }

    /// Запуск этой вкладки. Маршрут сессии берется из записи о ней (SessionRoutes), если она есть: последней сессию могла
    /// вести другая вкладка или прежняя версия приложения.
    @MainActor
    func spec(resume: String?, routes: SessionRoutes) -> LaunchSpec {
        if terminal == true { return .terminal(name: projectName, path: projectPath, direct: direct, subscription: subscription) }
        var spec = LaunchSpec(projectName: projectName, projectPath: projectPath, agent: LaunchSpec.Agent(rawValue: agent) ?? .claude,
                              direct: direct, subscription: subscription)
        // «не спать до» прошло, пока приложение было закрыто
        spec.awakeUntil = awakeUntil.map(Date.init(timeIntervalSince1970:))
        spec.awake = awake ?? false && spec.awakeUntil.map { $0 > Date() } != false
        if !spec.awake { spec.awakeUntil = nil }
        spec.remoteControl = remoteControl ?? false
        spec.strict = strict ?? false
        spec.parent = parent.flatMap(UUID.init(uuidString:))
        spec.todo = todo
        spec.resumeId = resume
        if let resume, let saved = routes[resume] {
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
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(tabs), (try? data.write(to: url, options: .atomic)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}
