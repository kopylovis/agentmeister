import SwiftUI

/// Новые версии агентов при запуске. Когда состояние загружено, приложение спрашивает agentmeister agent-update --check
/// у каждого агента, через proxy, если он настроен, и показывает лист в главном окне, если у кого-то вышла версия,
/// которую не пропускали. Один раз за запуск. Ответы ложатся в UpdateCheck.cache, и карточки в Настройки › Агенты
/// второй раз не спрашивают. Ошибка проверки или нет сети: молчим, карточка сама покажет "Не удалось проверить".
@MainActor
final class AgentUpdates: ObservableObject {
    static let shared = AgentUpdates()
    static let atLaunchKey = "agentUpdates.atLaunch"
    static func skippedKey(_ agent: LaunchSpec.Agent) -> String { "agentUpdates.skipped." + agent.rawValue }

    struct Item: Identifiable, Equatable {
        let agent: LaunchSpec.Agent
        let current: String
        let latest: String
        let via: String?
        var id: String { agent.rawValue }
    }

    /// Агенты с новой версией, по порядку LaunchSpec.Agent.
    @Published private(set) var offer: [Item] = []
    /// Установленные агенты без новой версии, для строки "уже последняя".
    @Published private(set) var current: [Item] = []
    @Published var chosen: Set<String> = []
    /// Обновление запущено из листа: галочки сменились состояниями, внизу одна кнопка "Готово".
    @Published private(set) var begun = false
    @Published var showing = false
    private var started = false

    /// Проверять при запуске. Переключатель в Настройки › Основные и флажок в самом листе.
    static var atLaunch: Bool { UserDefaults.standard.object(forKey: atLaunchKey) as? Bool ?? true }

    static func skipped(_ agent: LaunchSpec.Agent) -> String? { UserDefaults.standard.string(forKey: skippedKey(agent)) }

    var updating: Bool { offer.contains { AgentUpdateRunner.shared.state($0.agent)?.active == true } }

    func start(proxied: Bool) {
        guard !started, !Demo.active, Self.atLaunch else { return }
        started = true
        Task.detached(priority: .utility) {
            // окно и вкладки сначала, проверка потом: она запускает до трех процессов через proxy
            try? await Task.sleep(for: .seconds(4))
            var found: [Item] = [], fine: [Item] = []
            for agent in LaunchSpec.Agent.allCases {
                let out = TerminalTab.shell(TerminalTab.checkCommand(direct: !proxied, agent: agent)).1
                guard let line = out.split(separator: "\n").last(where: { $0.hasPrefix("{") }),
                      let check = try? JSONDecoder().decode(UpdateCheck.self, from: Data(line.utf8)),
                      check.error == nil, check.installed != false, let version = check.current else { continue }
                await MainActor.run { UpdateCheck.cache[agent.rawValue] = (Date(), check) }
                let item = Item(agent: agent, current: version, latest: check.latest ?? version, via: check.via)
                if check.update, let latest = check.latest, await Self.skipped(agent) != latest {
                    found.append(item)
                } else {
                    fine.append(item)
                }
            }
            await MainActor.run { [found, fine] in self.present(found, fine) }
        }
    }

    private func present(_ found: [Item], _ fine: [Item]) {
        guard !found.isEmpty else { return }
        offer = found
        current = fine
        chosen = Set(found.map(\.id))
        begun = false
        showing = true
    }

    /// Демо-сцена agent-updates: лист с выдуманными версиями, без проверки.
    func demo(updating: Bool) {
        present([Item(agent: .claude, current: "2.1.326", latest: "2.1.330", via: "homebrew"),
                 Item(agent: .agy, current: "1.5.20", latest: "1.5.21", via: "homebrew")],
                [Item(agent: .codex, current: "0.172.0", latest: "0.172.0", via: "homebrew")])
        if updating {
            begun = true
            AgentUpdateRunner.shared.demo()
        }
    }

    /// Обновить отмеченных: очередь у AgentUpdateRunner общая с карточками, агенты идут по одному.
    func update(proxied: Bool) {
        let items = offer.filter { chosen.contains($0.id) }
        guard !items.isEmpty else { return }
        begun = true
        for item in items { AgentUpdateRunner.shared.enqueue(item.agent, proxied: proxied) }
    }

    /// Пропустить показанные версии: лист вернется со следующей версией.
    func skip() {
        for item in offer { UserDefaults.standard.set(item.latest, forKey: Self.skippedKey(item.agent)) }
        showing = false
    }

    static func forgetSkipped() {
        for agent in LaunchSpec.Agent.allCases { UserDefaults.standard.removeObject(forKey: skippedKey(agent)) }
    }
}

/// Лист "Вышли обновления агентов" по макету: строка на агента с галочкой, версиями и способом установки.
/// Во время обновления галочку сменяет состояние, после него кнопка перезапуска простаивающих вкладок.
struct AgentUpdatesSheet: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var model = AgentUpdates.shared
    @ObservedObject private var runner = AgentUpdateRunner.shared
    @AppStorage(AgentUpdates.atLaunchKey) private var atLaunch = true

    private var l: L { L(backend.state.lang) }
    private var proxied: Bool { backend.state.proxy?.configured == true }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.begun ? l.t("Агенты обновляются", "Updating agents") : l.t("Вышли обновления агентов", "Agent updates are available"))
                    .font(.system(size: 17, weight: .semibold))
                Text(model.begun
                     ? l.t("Лист можно закрыть, обновление не прервется. Итог будет и в Настройки › Агенты.",
                           "You can close this sheet, the update keeps going. The result shows up in Settings › Agents too.")
                     : l.t("Ставятся так же, как в Настройки › Агенты" + (proxied ? ", через proxy" : "") + ". Открытые вкладки остаются на старой версии до /restart.",
                           "They install the same way as in Settings › Agents" + (proxied ? ", through the proxy" : "") + ". Open tabs keep their version until /restart."))
                    .font(.system(size: 13))
                    .foregroundStyle(Ink.text2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            VStack(spacing: 8) {
                ForEach(model.offer) { row($0) }
            }
            if !model.current.isEmpty {
                Text(model.current.map { "\($0.agent.name) \($0.current)" }.joined(separator: ", ")
                     + l.t(model.current.count == 1 ? ", последняя версия." : ", последние версии.", model.current.count == 1 ? " is up to date." : " are up to date."))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.faint)
                    .padding(.horizontal, 4)
            }
            footer
        }
        .padding(24)
        .frame(width: 600)
    }

    private func tabs(_ agent: LaunchSpec.Agent) -> [TerminalTab] {
        workspace.tabs.filter { $0.spec.agent == agent && $0.spec.utility == nil && $0.running }
    }

    private func viaName(_ item: AgentUpdates.Item) -> String {
        switch item.via {
        case "homebrew": return "Homebrew"
        case "npm": return "npm"
        case "installer": return item.agent == .agy ? l.t("установщик Google", "Google installer") : l.t("установщик Anthropic", "Anthropic installer")
        default: return l.t("свой путь", "custom path")
        }
    }

    private func tabsNote(_ count: Int) -> String {
        count == 0 ? l.t("открытых вкладок нет", "no open tabs")
            : l.t("\(l.count(count, "вкладка", "вкладки", "вкладок", "tab", "tabs")) " + (count == 1 ? "подхватит" : "подхватят") + " после /restart",
                  "\(l.count(count, "вкладка", "вкладки", "вкладок", "tab", "tabs")) " + (count == 1 ? "picks" : "pick") + " it up after /restart")
    }

    @ViewBuilder
    private func row(_ item: AgentUpdates.Item) -> some View {
        let state = runner.state(item.agent)
        let open = tabs(item.agent)
        HStack(spacing: 12) {
            switch state {
            case .running:
                ProgressView().controlSize(.small).frame(width: 16)
            case .queued:
                Image(systemName: "clock").foregroundStyle(Ink.muted).frame(width: 16)
            case .done:
                Image(systemName: "checkmark.circle").foregroundStyle(Ink.tealDot).frame(width: 16)
            case .failed, .stopped:
                Image(systemName: "exclamationmark.circle").foregroundStyle(Ink.amberDot).frame(width: 16)
            case nil:
                Toggle(item.agent.name, isOn: Binding(get: { model.chosen.contains(item.id) },
                                                      set: { if $0 { model.chosen.insert(item.id) } else { model.chosen.remove(item.id) } }))
                    .toggleStyle(.checkbox)
                    .labelsHidden()
                    .disabled(model.begun)
            }
            AgentBadge(agent: item.agent, size: 32)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Text(item.agent.name).font(.system(size: 13, weight: .semibold))
                    if case .done = state {
                        Text(item.latest).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.teal)
                    } else {
                        (Text(item.current + " → ").foregroundStyle(Ink.muted) + Text(item.latest).foregroundStyle(Ink.amber))
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
                switch state {
                case .running:
                    AgentUpdateBar(progress: runner.progress[item.agent])
                    Text(runner.progress[item.agent].map { AgentUpdateRunner.describe($0, l: l) } ?? l.t("Обновляется…", "Updating…"))
                        .font(.system(size: 11.5)).foregroundStyle(Ink.text2).lineLimit(1)
                case .queued:
                    Text(runner.running.map { l.t("Ждет, пока обновится \($0.name)", "Waits for \($0.name) to finish") }
                         ?? l.t("Следующий в очереди", "Next in line"))
                        .font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                case .some(let finished) where AgentUpdateRunner.outcome(finished, l: l) != nil:
                    let text = AgentUpdateRunner.outcome(finished, l: l) ?? ""
                    let ok = { if case .done = finished { return true }; return false }()
                    Text(ok ? text + " · " + tabsNote(open.count) : text)
                        .font(.system(size: 11.5)).foregroundStyle(ok ? Ink.teal : Ink.amber).lineLimit(2)
                        .help(text)
                case nil:
                    Text(viaName(item) + " · " + tabsNote(open.count)).font(.system(size: 11.5)).foregroundStyle(Ink.muted)
                default:
                    EmptyView()
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            if case .done = state {
                let idle = open.filter { $0.status == "idle" }
                if !idle.isEmpty {
                    PillButton(title: l.t("Перезапустить \(idle.count)", "Restart \(idle.count)"), small: true) {
                        idle.forEach { $0.restart() }
                    }
                    .help(l.t("Перезапустить ту же сессию во вкладках, где агент сейчас свободен", "Restart the same session in tabs where the agent is idle"))
                }
            } else if state.map(AgentUpdateRunner.canRetry) == true {
                PillButton(title: l.t("Повторить", "Try again"), small: true) { runner.enqueue(item.agent, proxied: proxied) }
            } else if runner.canStop(item.agent) {
                PillButton(title: l.t("Остановить", "Stop"), small: true) { runner.cancel(item.agent) }
            } else if state == .queued {
                PillButton(title: l.t("Убрать", "Remove"), small: true) { runner.cancel(item.agent) }
            }
        }
        .padding(12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Ink.card))
    }

    private var footer: some View {
        HStack(spacing: 8) {
            if model.begun {
                Spacer()
                PillButton(title: l.t("Готово", "Done"), prominent: !model.updating) { model.showing = false }
            } else {
                Toggle(l.t("Не проверять при запуске", "Don't check at launch"), isOn: Binding(get: { !atLaunch }, set: { atLaunch = !$0 }))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .fixedSize()
                Spacer(minLength: 8)
                PillButton(title: l.t("Пропустить", "Skip")) { model.skip() }
                    .help(l.t("Не спрашивать про эти версии, следующая покажет лист снова", "Don't ask about these versions, the next one shows the sheet again"))
                PillButton(title: l.t("Позже", "Later")) { model.showing = false }
                PillButton(title: l.t("Обновить", "Update") + (model.chosen.count > 1 ? " \(model.chosen.count)" : ""), prominent: true) {
                    model.update(proxied: proxied)
                }
                .disabled(model.chosen.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// Полоса хода обновления: с процентом, когда известен размер файла, иначе бегущая.
struct AgentUpdateBar: View {
    let progress: AgentUpdateRunner.Progress?

    var body: some View {
        Group {
            if let fraction = progress?.fraction, progress?.phase == .downloading {
                ProgressView(value: fraction)
            } else {
                ProgressView()
            }
        }
        .progressViewStyle(.linear)
        .controlSize(.small)
        .tint(Color.accentColor)
    }
}
