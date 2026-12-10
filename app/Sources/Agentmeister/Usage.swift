import SwiftUI

struct UsageData: Decodable {
    struct Project: Decodable, Identifiable {
        let name: String
        let home: String
        let sessions: Int
        let active: Double
        let tokens: [Int]
        var id: String { name }
    }

    struct Model: Decodable, Identifiable {
        let agent: String?
        let name: String
        let sessions: Int
        let tokens: [Int]
        var id: String { name }
    }

    struct Heavy: Decodable, Identifiable {
        let agent: String?
        let cwd: String?
        let id: String
        let title: String
        let project: String
        let active: Double
        let last: Double?
        let total: Int
        let output: Int
    }

    struct Day: Decodable {
        let day: String
        let active: Double
    }

    let days: Int
    let since: Double?
    let sessions: Int
    let active: Double
    let requests: Int
    let tokens: [Int]
    let projects: [Project]
    let models: [Model]
    let heavy: [Heavy]
    let daily: [Day]
}

extension Backend {
    func usage(days: Int) async -> UsageData? {
        await Self.json(["app-state", "usage", String(days)])
    }
}

extension L {
    /// 1.4 млрд, 552 тыс., 1.4B, 552K.
    func tokens(_ n: Int) -> String {
        let v = Double(n)
        if v >= 1e9 { return String(format: "%.1f", v / 1e9) + t(" млрд", "B") }
        if v >= 1e6 { return String(format: v >= 1e8 ? "%.0f" : "%.1f", v / 1e6) + t(" млн", "M") }
        if v >= 1e3 { return String(format: "%.0f", v / 1e3) + t(" тыс.", "K") }
        return "\(n)"
    }

    /// 10 ч 23 мин, 10 h 23 min.
    func duration(_ seconds: Double) -> String {
        let m = Int(seconds / 60)
        if m < 60 { return t("\(m) мин", "\(m) min") }
        return t("\(m / 60) ч \(m % 60) мин", "\(m / 60) h \(m % 60) min")
    }
}

/// Окно "Статистика" по макету Usage.dc.html.
struct UsageView: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.openWindow) private var openWindow
    @AppStorage("usageDays") private var days = 7
    @State private var data: UsageData?
    @State private var loading = false

    var l: L { L(backend.state.lang) }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let data {
                    tiles(data)
                    UsageTokens(models: data.models, l: l)
                }
                ClaudeWeeklyUsage(l: l)
                TrafficUsage(days: days, l: l)
                if let data {
                    HStack(alignment: .top, spacing: 16) {
                        projectBars(data)
                        heavyList(data)
                    }
                    projectTable(data)
                } else if loading {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    ContentUnavailableView(l.t("Нет данных", "No data"), systemImage: "chart.bar")
                }
            }
            .padding(24)
        }
        .navigationTitle(l.t("Статистика", "Usage"))
        .task(id: days) {
            loading = true
            let fresh = await backend.usage(days: days)
            guard !Task.isCancelled else { return }
            data = fresh
            loading = false
        }
        .onAppear { WindowMemory.set("usage", open: true) }
        .onDisappear { WindowMemory.set("usage", open: false) }
        .frame(minWidth: 900, minHeight: 600)
    }

    private var header: some View {
        HStack(spacing: 12) {
            Text(l.t("Статистика", "Usage")).font(.system(size: 22, weight: .semibold))
            if let range = rangeText { Text(range).foregroundStyle(Ink.muted) }
            Spacer()
            SegmentedCapsule(selection: $days, options: [(7, l.t("7 дней", "7 days"), nil), (30, l.t("30 дней", "30 days"), nil),
                                                         (0, l.t("Все время", "All time"), nil)])
                .frame(width: 320)
                .accessibilityLabel(l.t("Период", "Period"))
        }
    }

    /// "с 18 по 24 ноября" / "Nov 18 to 24".
    private var rangeText: String? {
        guard let since = data?.since else { return nil }
        let start = Date(timeIntervalSince1970: since), end = Date()
        let cal = Calendar.current
        let sameMonth = cal.component(.month, from: start) == cal.component(.month, from: end)
        let f = DateFormatter()
        f.locale = l.locale
        if l.en {
            f.dateFormat = "MMM d"
            let a = f.string(from: start)
            f.dateFormat = sameMonth ? "d" : "MMM d"
            return a + " to " + f.string(from: end)
        }
        f.dateFormat = sameMonth ? "d" : "d MMMM"
        let a = f.string(from: start)
        f.dateFormat = "d MMMM"
        return "с " + a + " по " + f.string(from: end)
    }

    private func grouped(_ n: Int) -> String {
        n.formatted(.number.locale(l.locale))
    }

    private func tiles(_ d: UsageData) -> some View {
        let total = d.tokens.reduce(0, +)
        let output = d.tokens.count > 1 ? d.tokens[1] : 0
        let cacheRead = d.tokens.count > 2 ? d.tokens[2] : 0
        let tokenNote = total > 0 && Double(cacheRead) / Double(total) > 0.9
            ? l.t("почти все из кэша, выход ", "almost all cache reads, ") + l.tokens(output) + l.t("", " output")
            : l.t("выход ", "output ") + l.tokens(output)
        let items: [(String, String, String)] = [
            (l.t("Активное время", "Active time"), l.duration(d.active), l.t("паузы дольше 5 мин не считаются", "gaps over 5 min don't count")),
            (l.t("Сессий", "Sessions"), "\(d.sessions)", l.t("в \(d.projects.count) проектах", "in \(d.projects.count) projects")),
            (l.t("Запросов к модели", "Model requests"), grouped(d.requests), Set(d.models.map { $0.agent == "codex" ? "Codex" : "Claude Code" }).sorted().joined(separator: ", ")),
            (l.t("Токенов", "Tokens"), l.tokens(total), tokenNote),
        ]
        return HStack(spacing: 12) {
            ForEach(items, id: \.0) { title, value, sub in
                VStack(alignment: .leading, spacing: 4) {
                    Text(title).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    Text(value).font(.system(size: 26, weight: .semibold)).monospacedDigit()
                    Text(sub).font(.system(size: 12)).foregroundStyle(Ink.faint).lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .glassEffect(.regular, in: .rect(cornerRadius: 18))
            }
        }
    }

    /// Активное время по проектам горизонтальными полосами: имя, дорожка с полосой, время. Подсказка на строке.
    private func projectBars(_ d: UsageData) -> some View {
        let top = Array(d.projects.prefix(8))
        let maxActive = max(top.map(\.active).max() ?? 1, 1)
        return VStack(alignment: .leading, spacing: 12) {
            Text(l.t("Активное время по проектам", "Active time by project")).font(.system(size: 15, weight: .semibold))
            VStack(spacing: 10) {
                ForEach(top) { p in
                    HStack(spacing: 10) {
                        Text(p.name).font(.system(size: 12)).lineLimit(1).frame(width: 116, alignment: .leading)
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule().fill(Ink.chip)
                                Capsule().fill(Color.accentColor).frame(width: max(6, geo.size.width * p.active / maxActive))
                            }
                        }
                        .frame(height: 10)
                        Text(l.duration(p.active)).font(.system(size: 12)).monospacedDigit().foregroundStyle(Ink.muted)
                            .frame(width: 84, alignment: .trailing)
                    }
                    .contentShape(Rectangle())
                    .help(p.name + l.t(" · сессий ", " · sessions ") + "\(p.sessions)" + l.t(" · запросов ", " · requests ")
                          + grouped(p.tokens.count > 4 ? p.tokens[4] : 0))
                }
            }
            Text(l.t("Наведи на строку, чтобы увидеть сессии и запросы. Точные числа в таблице ниже.",
                     "Hover a row for sessions and requests. Exact numbers are in the table below."))
                .font(.system(size: 11)).foregroundStyle(Ink.faint)
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }

    private func heavyList(_ d: UsageData) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(l.t("Самые тяжелые сессии", "Heaviest sessions")).font(.system(size: 15, weight: .semibold)).padding(.bottom, 4)
            ForEach(d.heavy) { h in
                Button {
                    resume(h)
                } label: {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.title.isEmpty ? l.untitled : h.title).fontWeight(.medium).lineLimit(1)
                            Text([h.project, h.last.map { shortDate($0) }, l.duration(h.active)].compactMap { $0 }.joined(separator: " · "))
                                .font(.system(size: 11)).foregroundStyle(Ink.muted)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(l.tokens(h.total)).monospacedDigit()
                            Text(l.t("выход ", "output ") + l.tokens(h.output)).font(.system(size: 11)).foregroundStyle(Ink.muted)
                        }
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(RoundedRectangle(cornerRadius: 10).fill(Ink.card))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.hover(10, .overlay))
                .help(l.t("Продолжить во вкладке", "Resume in a tab"))
            }
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }

    /// "24.11" / "Nov 24".
    private func shortDate(_ t: Double) -> String {
        Self.shortFormatter(l).string(from: Date(timeIntervalSince1970: t))
    }

    /// Форматтер на язык: строка таблицы зовет shortDate на каждой перерисовке, а DateFormatter создавать дорого.
    private static var shortFormatters: [String: DateFormatter] = [:]

    private static func shortFormatter(_ l: L) -> DateFormatter {
        let key = l.en ? "en" : "ru"
        if let known = shortFormatters[key] { return known }
        let f = DateFormatter()
        f.locale = l.locale
        f.dateFormat = l.en ? "MMM d" : "dd.MM"
        shortFormatters[key] = f
        return f
    }

    private func projectTable(_ d: UsageData) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(l.t("По проектам", "By project")).font(.system(size: 15, weight: .semibold))
            VStack(spacing: 0) {
                tableRow([l.project, l.t("Сессий", "Sessions"), l.t("Время", "Time"), l.t("Запросов", "Requests"), l.t("Выход", "Output"),
                          l.t("Чтение кэша", "Cache read"), l.t("Запись в кэш", "Cache write")], header: true)
                ForEach(d.projects) { p in
                    Rectangle().fill(Ink.hairline).frame(height: 1)
                    tableRow([p.name, "\(p.sessions)", l.duration(p.active), grouped(p.tokens.count > 4 ? p.tokens[4] : 0),
                              l.tokens(p.tokens.count > 1 ? p.tokens[1] : 0), l.tokens(p.tokens.count > 2 ? p.tokens[2] : 0),
                              l.tokens(p.tokens.count > 3 ? p.tokens[3] : 0)], header: false)
                }
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
            .clipShape(RoundedRectangle(cornerRadius: 12))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }

    private func tableRow(_ cells: [String], header: Bool) -> some View {
        HStack(spacing: 12) {
            ForEach(Array(cells.enumerated()), id: \.offset) { index, cell in
                Text(cell)
                    .fontWeight(!header && index == 0 ? .medium : .regular)
                    .frame(maxWidth: .infinity, alignment: index == 0 ? .leading : .trailing)
                    .lineLimit(1)
            }
        }
        .font(.system(size: header ? 11 : 12))
        .foregroundStyle(header ? Ink.faint : Ink.text)
        .monospacedDigit()
        .padding(.horizontal, 12)
        .padding(.vertical, header ? 8 : 9)
    }

    private func resume(_ h: UsageData.Heavy) {
        let session = backend.state.session(id: h.id)
        let home = h.cwd ?? session?.cwd ?? ""
        let project = backend.state.projects.first { $0.name == h.project || (!home.isEmpty && $0.contains(home)) }
        guard let project else { return }
        workspace.launch(LaunchSpec.resume(h.id, cwd: home, project: project, agent: h.agent == "codex" ? .codex : .claude, state: backend.state), state: backend.state, ui: ui)
        openWindow(id: "main")
    }
}

private struct UsageTokens: View {
    let models: [UsageData.Model]
    let l: L
    @State private var expanded: Set<LaunchSpec.Agent> = [.claude, .codex]

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(l.t("Токены по агентам и моделям", "Tokens by agent and model"))
                .font(.system(size: 15, weight: .semibold))
            Grid(alignment: .leading, horizontalSpacing: 18, verticalSpacing: 7) {
                GridRow {
                    Text(l.t("Агент / модель", "Agent / model")).frame(maxWidth: .infinity, alignment: .leading)
                    Text(l.t("Вход без кэша", "Uncached input"))
                    Text(l.t("Кэш", "Cache"))
                    Text(l.t("Выход", "Output"))
                    Text(l.t("Всего", "Total"))
                }.font(.system(size: 11)).foregroundStyle(Ink.faint)
                Divider()
                ForEach([LaunchSpec.Agent.claude, .codex], id: \.self) { agent in
                    let rows = models.filter { ($0.agent ?? "claude") == agent.rawValue }
                    let totals = (0..<4).map { i in rows.reduce(0) { $0 + ($1.tokens.indices.contains(i) ? $1.tokens[i] : 0) } }
                    GridRow {
                        Button {
                            if expanded.contains(agent) { expanded.remove(agent) } else { expanded.insert(agent) }
                        } label: {
                            HStack {
                                Image(systemName: expanded.contains(agent) ? "chevron.down" : "chevron.right").font(.caption2).frame(width: 12)
                                AgentBadge(agent: agent, size: 19)
                                Text(agent.name)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.hover(7))
                        numbers(totals)
                    }.font(.system(size: 13, weight: .semibold))
                    if expanded.contains(agent) {
                        ForEach(rows) { model in
                            GridRow {
                                Text(model.name).padding(.leading, 44).lineLimit(1)
                                numbers(model.tokens)
                            }
                                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                        }
                    }
                }
            }
        }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
    }

    @ViewBuilder private func numbers(_ t: [Int]) -> some View {
        let v = Array((t + [0, 0, 0, 0]).prefix(4))
        ForEach(Array([v[0], v[2] + v[3], v[1], v.reduce(0, +)].enumerated()), id: \.offset) { _, n in
            Text(l.tokens(n)).monospacedDigit().gridColumnAlignment(.trailing).help(n.formatted(.number.locale(l.locale)))
        }
    }
}

struct OpenUsageButton: View {
    @Environment(\.openWindow) private var openWindow
    let title: String

    var body: some View {
        Button(title) { openWindow(id: "usage") }
            .shortcut(.usage)
    }
}

private struct ClaudeWeeklyUsage: View {
    private struct Limits: Decodable {
        struct Window: Decodable {
            let used_percentage: Double
            let resets_at: Double
        }
        let seven_day: Window?
        let seven_day_fable: Window?
        let fetched_at: Double?
    }

    let l: L
    @State private var limits: Limits?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(l.t("Недельные лимиты Claude", "Claude weekly limits")).font(.system(size: 15, weight: .semibold))
                Spacer()
                if let fetched = limits?.fetched_at {
                    Text(l.t("Данные на ", "As of ") + timestamp(fetched)).foregroundStyle(Ink.faint)
                }
            }
            if let all = limits?.seven_day { row(l.t("Все модели", "All models"), all) }
            if let fable = limits?.seven_day_fable { row("Fable", fable) }
            if limits?.seven_day == nil && limits?.seven_day_fable == nil {
                Text(l.t("Открой /usage в Claude Code, чтобы обновить лимиты.", "Open /usage in Claude Code to refresh your limits."))
                    .foregroundStyle(Ink.muted)
            }
        }
        .font(.system(size: 12))
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .task {
            while !Task.isCancelled {
                let snapshot: Limits? = await Backend.json(["app-state", "claude-limits"])
                guard !Task.isCancelled else { return }
                limits = snapshot
                try? await Task.sleep(for: .seconds(30))
            }
        }
    }

    private func timestamp(_ seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(.dateTime.locale(l.locale).day().month(.abbreviated).hour().minute())
    }

    private func row(_ label: String, _ window: Limits.Window) -> some View {
        HStack(spacing: 12) {
            Text(label).frame(width: 100, alignment: .leading)
            ProgressView(value: window.used_percentage, total: 100)
            Text((window.used_percentage / 100).formatted(.percent.locale(l.locale))).monospacedDigit()
                .frame(width: 54, alignment: .trailing)
            Text(l.t("Сброс ", "Resets ") + timestamp(window.resets_at)).foregroundStyle(Ink.muted)
        }
        .accessibilityElement(children: .combine)
    }
}
