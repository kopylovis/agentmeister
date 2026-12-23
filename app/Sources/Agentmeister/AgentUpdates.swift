import SwiftUI

/// Новые версии агентов при запуске и потом раз в несколько часов (по умолчанию 6): приложение часто не
/// перезапускают неделями. Когда состояние загружено, приложение спрашивает agentmeister agent-update --check
/// у каждого агента, маршрутом обновлений из настроек, и показывает лист в главном окне, если у кого-то вышла версия,
/// которую не пропускали. Ответы ложатся в UpdateCheck.cache, и карточки в Настройки › Агенты
/// второй раз не спрашивают. Ошибка проверки или нет сети: молчим, карточка сама покажет "Не удалось проверить".
@MainActor
final class AgentUpdates: ObservableObject {
    static let shared = AgentUpdates()
    static let atLaunchKey = "agentUpdates.atLaunch"
    /// Как часто проверять, в часах. 0: только при запуске.
    static let intervalKey = "agentUpdates.intervalHours"
    static let intervals = [0, 3, 6, 12, 24]
    static var intervalHours: Int { UserDefaults.standard.object(forKey: intervalKey) as? Int ?? 6 }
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
    /// Когда проверяли в последний раз: для строки в листе и следующей проверки по расписанию.
    @Published private(set) var lastCheck: Date?
    private var started = false
    private var checking = false
    /// Версии, отложенные кнопкой "Позже": до перезапуска приложения о них не спрашиваем, как и до расписания.
    private var postponed: [String: String] = [:]
    private var timer: Timer?

    /// Проверять при запуске. Переключатель в Настройки › Основные и флажок в самом листе.
    static var atLaunch: Bool { UserDefaults.standard.object(forKey: atLaunchKey) as? Bool ?? true }

    static func skipped(_ agent: LaunchSpec.Agent) -> String? { UserDefaults.standard.string(forKey: skippedKey(agent)) }

    var updating: Bool { offer.contains { AgentUpdateRunner.shared.state($0.agent)?.active == true } }

    /// Проверка при запуске и часы для проверок по расписанию. Часы тикают раз в 10 минут и сами смотрят, пора ли:
    /// так проверка переживает сон Mac и сразу следует за сменой интервала в настройках.
    func start() {
        guard !started, !Demo.active else { return }
        started = true
        if Self.atLaunch { check(delay: 4) }
        let t = Timer(timeInterval: 600, repeats: true) { _ in
            MainActor.assumeIsolated { AgentUpdates.shared.tick() }
        }
        t.tolerance = 60
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// Следующая проверка по расписанию или nil, если ее не будет.
    var nextCheck: Date? {
        guard Self.atLaunch, Self.intervalHours > 0, let lastCheck else { return nil }
        return lastCheck.addingTimeInterval(TimeInterval(Self.intervalHours) * 3600)
    }

    /// Пора ли проверять по расписанию. Без прошлой проверки (при запуске ее не было: выключена или шел мастер)
    /// пора сразу.
    private var due: Bool {
        guard Self.atLaunch, Self.intervalHours > 0 else { return false }
        guard let next = nextCheck else { return true }
        return Date() >= next
    }

    private func tick() {
        guard due else { return }
        // лист уже открыт или агенты обновляются: спрашивать снова незачем
        guard !showing, !AgentUpdateRunner.shared.busy else { return }
        check(delay: 0)
    }

    private func check(delay: Double) {
        guard !checking, let state = Backend.main?.state else { return }
        checking = true
        let route = BrowserRoute.updates(state.proxy)
        Task.detached(priority: .utility) {
            // окно и вкладки сначала, проверка потом: она запускает до трех процессов через proxy
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            var found: [Item] = [], fine: [Item] = []
            for agent in LaunchSpec.Agent.allCases {
                let out = TerminalTab.shell(TerminalTab.checkCommand(route: route, agent: agent)).1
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
            await MainActor.run { [found, fine] in
                self.checking = false
                self.lastCheck = Date()
                self.present(found, fine)
            }
        }
    }

    private func present(_ found: [Item], _ fine: [Item]) {
        let found = found.filter { postponed[$0.id] != $0.latest }
        guard !found.isEmpty, !showing, !AgentUpdateRunner.shared.busy else { return }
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
    func update(route: BrowserRoute) {
        let items = offer.filter { chosen.contains($0.id) }
        guard !items.isEmpty else { return }
        begun = true
        for item in items { AgentUpdateRunner.shared.enqueue(item.agent, route: route) }
    }

    /// Отложить показанные версии до перезапуска приложения: проверка по расписанию о них не напомнит.
    func later() {
        for item in offer { postponed[item.id] = item.latest }
        showing = false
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
    private var route: BrowserRoute { BrowserRoute.updates(backend.state.proxy) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text(model.begun ? l.t("Агенты обновляются", "Updating agents") : l.t("Вышли обновления агентов", "Agent updates are available"))
                    .font(.system(size: 17, weight: .semibold))
                Text(model.begun
                     ? l.t("Лист можно закрыть, обновление не прервется: ход виден в верхней панели, итог и в Настройки › Агенты.",
                           "You can close this sheet, the update keeps going: progress shows in the top bar, the result in Settings › Agents too.")
                     : l.t("Ставятся так же, как в Настройки › Агенты. Открытые вкладки остаются на старой версии до /restart.",
                           "They install the same way as in Settings › Agents. Open tabs keep their version until /restart."))
                    .font(.system(size: 13))
                    .foregroundStyle(Ink.text2)
                    .fixedSize(horizontal: false, vertical: true)
                if !model.begun, let checked = model.lastCheck {
                    Text(l.t("Проверено в ", "Checked at ") + checked.formatted(date: .omitted, time: .shortened)
                         + (model.nextCheck.map { l.t(" · следующая проверка в ", " · next check at ") + $0.formatted(date: .omitted, time: .shortened) } ?? ""))
                        .font(.system(size: 12))
                        .foregroundStyle(Ink.faint)
                }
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
            if !model.begun, backend.state.proxy?.configured == true {
                HStack(spacing: 10) {
                    Text(l.t("Маршрут обновлений", "Update route")).font(.system(size: 12.5)).foregroundStyle(Ink.text2)
                    UpdateRouteMenu(proxy: backend.state.proxy, l: l)
                }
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
        case "installer":
            return item.agent == .agy ? l.t("установщик Google", "Google installer")
                : item.agent == .ori ? l.t("установщик OpenRouter", "OpenRouter installer")
                : l.t("установщик Anthropic", "Anthropic installer")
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
                        guard TerminalTab.confirm(.several(idle.map(\.title), l)) else { return }
                        idle.forEach { $0.restart() }
                    }
                    .help(l.t("Перезапустить ту же сессию во вкладках, где агент сейчас свободен", "Restart the same session in tabs where the agent is idle"))
                }
            } else if state.map(AgentUpdateRunner.canRetry) == true {
                PillButton(title: l.t("Повторить", "Try again"), small: true) { runner.enqueue(item.agent, route: route) }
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
                Toggle(l.t("Не проверять обновления", "Don't check for updates"), isOn: Binding(get: { !atLaunch }, set: { atLaunch = !$0 }))
                    .toggleStyle(.checkbox)
                    .font(.system(size: 12))
                    .fixedSize()
                Spacer(minLength: 8)
                PillButton(title: l.t("Пропустить", "Skip")) { model.skip() }
                    .help(l.t("Не спрашивать про эти версии, следующая покажет лист снова", "Don't ask about these versions, the next one shows the sheet again"))
                PillButton(title: l.t("Позже", "Later")) { model.later() }
                PillButton(title: l.t("Обновить", "Update") + (model.chosen.count > 1 ? " \(model.chosen.count)" : ""), prominent: true) {
                    model.update(route: route)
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

/// Индикатор в верхней панели, пока обновляются агенты: кто качается, процент, "1 из 2" и полоска снизу.
/// Лист обновлений можно закрыть "Готово", а ход остается виден. Клик показывает каждого агента пачки.
struct AgentUpdateBadge: View {
    @Environment(\.appLang) private var lang
    @ObservedObject private var runner = AgentUpdateRunner.shared
    @State private var open = false

    private var l: L { L(lang) }

    var body: some View {
        if runner.busy, let agent = runner.running ?? runner.batch.first(where: { runner.state($0) == .queued }) {
            let p = runner.progress[agent]
            let index = (runner.batch.firstIndex(of: agent) ?? 0) + 1
            Button { open.toggle() } label: {
                HStack(spacing: 7) {
                    ProgressView().controlSize(.small).scaleEffect(0.7).frame(width: 14, height: 14)
                    Text(agent.name + " · " + Self.short(p, l)).fontWeight(.medium).monospacedDigit()
                    if runner.batch.count > 1 {
                        Text(l.t("\(index) из \(runner.batch.count)", "\(index) of \(runner.batch.count)"))
                            .foregroundStyle(Ink.muted)
                    }
                }
                .foregroundStyle(Ink.link)
                .padding(.horizontal, 14)
                .frame(height: 34)
                .overlay(alignment: .bottomLeading) {
                    if let fraction = p?.fraction {
                        GeometryReader { geo in
                            Capsule().fill(Ink.link.opacity(0.8))
                                .frame(width: max(6, geo.size.width * fraction), height: 2.5)
                                .frame(maxHeight: .infinity, alignment: .bottom)
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 3)
                    }
                }
                .contentShape(Capsule())
            }
            .buttonStyle(.hoverCapsule())
            .glassEffect(.regular.tint(Ink.link.opacity(0.18)).interactive(), in: .capsule)
            .help(l.t("Агенты обновляются, нажмите, чтобы увидеть ход", "Agents are updating, click to see progress"))
            .accessibilityLabel(l.t("Обновление агентов: ", "Updating agents: ") + agent.name + " " + Self.short(p, l))
            .popover(isPresented: $open, arrowEdge: .bottom) { AgentUpdatePopover() }
        }
    }

    /// Коротко для чипа: процент скачивания или фаза.
    static func short(_ p: AgentUpdateRunner.Progress?, _ l: L) -> String {
        guard let p else { return l.t("в очереди", "queued") }
        switch p.phase {
        case .downloading: return p.fraction.map { "\(Int($0 * 100))%" } ?? l.t("скачивается", "downloading")
        case .installing: return l.t("ставится", "installing")
        case .preparing: return l.t("готовится", "getting ready")
        case .working: return l.t("обновляется", "updating")
        }
    }
}

/// Ход обновления по агентам пачки: версия качается, ждет очереди или уже готова.
struct AgentUpdatePopover: View {
    @Environment(\.appLang) private var lang
    @ObservedObject private var runner = AgentUpdateRunner.shared
    @ObservedObject private var model = AgentUpdates.shared

    private var l: L { L(lang) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Обновление агентов", "Updating agents")).font(.system(size: 14, weight: .semibold))
            ForEach(runner.batch, id: \.self) { agent in
                let state = runner.state(agent)
                let p = runner.progress[agent]
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        AgentBadge(agent: agent, size: 18)
                        Text(agent.name).font(.system(size: 13, weight: .medium))
                        Spacer(minLength: 8)
                        // свежая проверка (карточка в Настройки › Агенты) важнее листа, показанного часы назад
                        if let check = UpdateCheck.cache[agent.rawValue]?.result, let from = check.current, let to = check.latest {
                            Text("\(from) → \(to)").font(.system(size: 12)).foregroundStyle(Ink.muted).monospacedDigit()
                        } else if let item = model.offer.first(where: { $0.agent == agent }) {
                            Text("\(item.current) → \(item.latest)").font(.system(size: 12)).foregroundStyle(Ink.muted).monospacedDigit()
                        }
                    }
                    if state == .running {
                        ProgressView(value: p?.fraction ?? 0).progressViewStyle(.linear).opacity(p?.fraction == nil ? 0.35 : 1)
                    }
                    Text(line(state, p)).font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
            }
            HStack {
                Spacer()
                SettingsLink { Text(l.t("Настройки агентов", "Agent settings")) }
                    .simultaneousGesture(TapGesture().onEnded { UserDefaults.standard.set("agents", forKey: "settingsSection") })
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    private func line(_ state: AgentUpdateRunner.State?, _ p: AgentUpdateRunner.Progress?) -> String {
        switch state {
        case .running: return p.map { AgentUpdateRunner.describe($0, l: l) } ?? l.t("Обновляется…", "Updating…")
        case .queued: return l.t("В очереди", "Queued")
        case .none: return ""
        case .some(let s): return AgentUpdateRunner.outcome(s, l: l) ?? ""
        }
    }
}
