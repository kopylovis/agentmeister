import Charts
import SwiftUI

struct UsageData: Decodable {
    struct Project: Decodable, Identifiable {
        let name: String
        let home: String
        let sessions: Int
        let active: Double
        /// Вход, выход, чтение кэша, запись в кэш, запросы.
        let tokens: [Int]
        var id: String { name }

        func token(_ i: Int) -> Int { tokens.indices.contains(i) ? tokens[i] : 0 }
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
        /// Вход, выход и запись в кэш, без чтения кэша. У старого CLI поля нет.
        let work: Int?
    }

    struct Day: Decodable {
        let day: String
        let active: Double
        /// Активное время дня по проектам. У старого CLI поля нет.
        let projects: [String: Double]?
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

    func token(_ i: Int) -> Int { tokens.indices.contains(i) ? tokens[i] : 0 }
}

extension Backend {
    func usage(days: Int) async -> UsageData? {
        await Self.json(["app-state", "usage", String(days)])
    }
}

extension L {
    /// 1,4 млрд, 552 тыс., 1.4B, 552K.
    func tokens(_ n: Int) -> String {
        let v = Double(n)
        if v >= 1e9 { return String(format: "%.1f", locale: locale, v / 1e9) + t(" млрд", "B") }
        if v >= 1e6 { return String(format: v >= 1e8 ? "%.0f" : "%.1f", locale: locale, v / 1e6) + t(" млн", "M") }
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

/// Открывает раздел "Статистика" в настройках: из меню, палитры и по горячей клавише.
enum UsageOpener {
    static func open(_ openSettings: OpenSettingsAction) {
        UserDefaults.standard.set(SettingsSection.usage.rawValue, forKey: "settingsSection")
        openSettings()
        NSApp.activate()
    }
}

struct OpenUsageButton: View {
    @Environment(\.openSettings) private var openSettings
    let title: String

    var body: some View {
        Button(title) { UsageOpener.open(openSettings) }
            .shortcut(.usage)
    }
}

/// Раздел настроек "Статистика": лимиты, активность по дням, проекты, тяжелые сессии, трафик и токены по моделям.
/// Раньше это было отдельное окно. Раздел не подписан на вкладки и рабочее пространство: их изменения шли
/// каждые пару секунд и пересчитывали весь экран.
struct UsagePane: View {
    @EnvironmentObject var settings: SettingsState
    @AppStorage("usageDays") private var days = 7
    @State private var data: UsageData?
    @State private var loading = false
    /// Растет после сброса: статистика загружается заново.
    @State private var generation = 0

    var l: L { L(settings.state.lang) }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            header
            ClaudeWeeklyUsage(l: l)
            if let data {
                UsageActivity(data: data, l: l)
                UsageProjects(projects: data.projects, l: l)
                if !data.heavy.isEmpty { UsageSessions(heavy: data.heavy, l: l) }
            } else if loading {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity, minHeight: 200)
            } else {
                ContentUnavailableView(l.t("Нет данных", "No data"), systemImage: "chart.bar")
            }
            TrafficUsage(days: days, l: l)
            if let data, !data.models.isEmpty { UsageTokens(models: data.models, l: l) }
            HStack {
                Spacer()
                Button(l.t("Сбросить статистику…", "Reset Usage…")) { askReset() }
                    .buttonStyle(.borderless)
                    .foregroundStyle(Ink.muted)
                    .font(.system(size: 12))
            }
        }
        .task(id: "\(days)/\(generation)") {
            loading = true
            let fresh = await Backend.main?.usage(days: days)
            guard !Task.isCancelled else { return }
            data = fresh
            loading = false
        }
    }

    /// Итоги копятся, пока их не сбросят: они переживают удаление переписок и очистку кэша.
    private func askReset() {
        let alert = NSAlert()
        alert.messageText = l.t("Сбросить статистику?", "Reset usage?")
        alert.informativeText = l.t("Итоги Claude Code и Codex за все время сотрутся. Переписки, которые Claude Code уже удалил, посчитать заново будет нельзя.",
                                    "All-time Claude Code and Codex totals are erased. Sessions whose transcripts Claude Code has already deleted can't be counted again.")
        alert.alertStyle = .warning
        alert.addButton(withTitle: l.t("Сбросить", "Reset"))
        alert.addButton(withTitle: l.t("Отмена", "Cancel"))
        alert.buttons.first?.hasDestructiveAction = true
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task.detached {
            _ = Backend.runForText(["usage", "reset", "-y"])
            await MainActor.run {
                data = nil
                generation += 1
            }
        }
    }

    private var header: some View {
        HStack(spacing: 12) {
            PaneTitle(l.t("Статистика", "Usage"))
            if let range = rangeText { Text(range).font(.system(size: 12)).foregroundStyle(Ink.muted) }
            Spacer()
            SegmentedCapsule(selection: $days, options: [(7, l.t("7 дней", "7 days"), nil), (30, l.t("30 дней", "30 days"), nil),
                                                         (0, l.t("Все время", "All time"), nil)])
                .frame(width: 280)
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
}

/// Четыре числа периода и активное время по дням столбиками с разбивкой на главные проекты.
private struct UsageActivity: View {
    struct Bar: Identifiable {
        let day: Date
        let project: String
        let hours: Double
        var id: String { "\(day.timeIntervalSince1970)|\(project)" }
    }

    let data: UsageData
    let l: L
    @State private var picked: Date?

    /// Цвета проверены валидатором палитры (dataviz): четыре категории и серый для остальных.
    private static let colors: [Color] = [
        Color(light: NSColor(hex: 0x257DE0), dark: NSColor(hex: 0x338CED)),
        Color(light: NSColor(hex: 0xF47230), dark: NSColor(hex: 0xE76624)),
        Color(light: NSColor(hex: 0x00B894), dark: NSColor(hex: 0x00A888)),
        Color(light: NSColor(hex: 0xF2A600), dark: NSColor(hex: 0xD28E05)),
    ]
    private static let other = Color(light: NSColor(hex: 0xA3A7B0), dark: NSColor(hex: 0x6E727C))

    private static let dayParser: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    private var otherName: String { l.t("Остальные", "Other") }

    /// Главные проекты периода, не больше четырех: больше цветов на графике не различить.
    private var top: [String] { Array(data.projects.prefix(4).map(\.name)) }

    /// По неделям, когда дней больше двух месяцев: иначе столбики тоньше пикселя.
    private var weekly: Bool { data.daily.count > 62 }

    private var bars: [Bar] {
        let cal = Calendar.current
        let names = Set(top)
        var sums: [Date: [String: Double]] = [:]
        for day in data.daily {
            guard var date = Self.dayParser.date(from: day.day) else { continue }
            if weekly { date = cal.dateInterval(of: .weekOfYear, for: date)?.start ?? date }
            for (project, seconds) in day.projects ?? [otherName: day.active] {
                let key = names.contains(project) ? project : otherName
                sums[date, default: [:]][key, default: 0] += seconds
            }
        }
        let order = top + [otherName]
        return sums.keys.sorted().flatMap { day in
            order.compactMap { name in sums[day]?[name].map { Bar(day: day, project: name, hours: $0 / 3600) } }
        }
    }

    var body: some View {
        let bars = bars
        let names = top + (bars.contains { $0.project == otherName } ? [otherName] : [])
        GlassSection {
            tiles
            if !bars.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text(weekly ? l.t("Активное время по неделям", "Active time by week")
                                    : l.t("Активное время по дням", "Active time by day"))
                            .font(.system(size: 13, weight: .semibold))
                        Spacer()
                        legend(names)
                    }
                    chart(bars, names: names)
                }
            }
        }
    }

    private var tiles: some View {
        let output = data.token(1)
        let work = data.token(0) + output + data.token(3)
        let items: [(String, String, String)] = [
            (l.t("Активное время", "Active time"), l.duration(data.active), l.t("паузы дольше 5 мин не в счет", "gaps over 5 min don't count")),
            (l.t("Сессий", "Sessions"), "\(data.sessions)", l.t("в ", "in ") + l.count(data.projects.count, "проекте", "проектах", "проектах", "project", "projects")),
            (l.t("Запросов", "Requests"), data.requests.formatted(.number.locale(l.locale)),
             Set(data.models.map { $0.agent == "codex" ? "Codex" : "Claude Code" }).sorted().joined(separator: ", ")),
            (l.t("Токенов", "Tokens"), l.tokens(work), l.t("выход ", "output ") + l.tokens(output)
                + l.t(", из кэша ", ", cache reads ") + l.tokens(data.token(2))),
        ]
        return HStack(spacing: 10) {
            ForEach(items, id: \.0) { title, value, sub in
                Tile {
                    Text(title).font(.system(size: 11)).foregroundStyle(Ink.muted)
                    Text(value).font(.system(size: 22, weight: .semibold)).monospacedDigit().lineLimit(1).minimumScaleFactor(0.7)
                    Text(sub).font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(2)
                }
                .help(title == l.t("Токенов", "Tokens") ? tokensHelp : "")
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var tokensHelp: String {
        l.t("Вход, выход и запись в кэш. Чтение кэша дешевое и раздувает счет, поэтому оно отдельно.",
            "Input, output and cache writes. Cache reads are cheap and inflate the count, so they are listed apart.")
    }

    private func legend(_ names: [String]) -> some View {
        HStack(spacing: 12) {
            ForEach(Array(names.enumerated()), id: \.offset) { index, name in
                HStack(spacing: 5) {
                    RoundedRectangle(cornerRadius: 2).fill(color(index, of: names)).frame(width: 9, height: 9)
                    Text(name).lineLimit(1)
                }
            }
        }
        .font(.system(size: 11))
        .foregroundStyle(Ink.muted)
    }

    private func color(_ index: Int, of names: [String]) -> Color {
        names[index] == otherName ? Self.other : Self.colors[index % Self.colors.count]
    }

    private func chart(_ bars: [Bar], names: [String]) -> some View {
        let unit: Calendar.Component = weekly ? .weekOfYear : .day
        return Chart {
            ForEach(bars) { bar in
                BarMark(x: .value(l.t("День", "Day"), bar.day, unit: unit),
                        y: .value(l.t("Часы", "Hours"), bar.hours))
                    .foregroundStyle(by: .value(l.t("Проект", "Project"), bar.project))
                    .cornerRadius(2)
            }
            if let picked, let day = bars.map(\.day).first(where: { Calendar.current.isDate($0, equalTo: picked, toGranularity: unit) }) {
                RuleMark(x: .value(l.t("День", "Day"), day, unit: unit))
                    .foregroundStyle(Ink.hairline)
                    .annotation(position: .top, overflowResolution: .init(x: .fit(to: .chart), y: .disabled)) {
                        tooltip(day, bars.filter { $0.day == day })
                    }
            }
        }
        .chartForegroundStyleScale(domain: names, range: names.indices.map { color($0, of: names) })
        .chartLegend(.hidden)
        .chartXSelection(value: $picked)
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 4)) { value in
                AxisGridLine().foregroundStyle(Ink.hairline)
                AxisValueLabel { if let h = value.as(Double.self) { Text(l.t("\(Int(h)) ч", "\(Int(h)) h")) } }
            }
        }
        .chartXAxis {
            AxisMarks(values: .automatic(desiredCount: 7)) { _ in
                AxisValueLabel(format: .dateTime.locale(l.locale).day().month(.abbreviated))
            }
        }
        .frame(height: 150)
        .accessibilityLabel(l.t("Активное время по дням и проектам", "Active time by day and project"))
    }

    private func tooltip(_ day: Date, _ parts: [Bar]) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(day.formatted(.dateTime.locale(l.locale).day().month(.wide))).font(.system(size: 11, weight: .semibold))
            ForEach(parts.sorted { $0.hours > $1.hours }) { part in
                HStack {
                    Text(part.project)
                    Spacer(minLength: 12)
                    Text(l.duration(part.hours * 3600)).monospacedDigit()
                }
            }
            Divider()
            HStack {
                Text(l.t("Всего", "Total"))
                Spacer(minLength: 12)
                Text(l.duration(parts.reduce(0) { $0 + $1.hours } * 3600)).monospacedDigit()
            }.fontWeight(.medium)
        }
        .font(.system(size: 11))
        .padding(8)
        .frame(minWidth: 170)
        .background(RoundedRectangle(cornerRadius: 8).fill(.regularMaterial))
    }
}

/// Одна таблица проектов: время полосой и числом, сессии, запросы, выход. Восемь первых, остальные по кнопке.
private struct UsageProjects: View {
    let projects: [UsageData.Project]
    let l: L
    @State private var all = false

    var body: some View {
        let maxActive = max(projects.map(\.active).max() ?? 1, 1)
        let shown = all ? projects : Array(projects.prefix(8))
        GlassSection(spacing: 10) {
            Text(l.t("Проекты", "Projects")).font(.system(size: 15, weight: .semibold))
            VStack(spacing: 0) {
                row(l.project, nil, l.t("Время", "Time"), l.t("Сессий", "Sessions"), l.t("Запросов", "Requests"),
                    l.t("Выход", "Output"), header: true)
                ForEach(shown) { p in
                    Rectangle().fill(Ink.hairline).frame(height: 1)
                    row(p.name, p.active / maxActive, l.duration(p.active), "\(p.sessions)",
                        p.token(4).formatted(.number.locale(l.locale)), l.tokens(p.token(1)), header: false)
                }
            }
            .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
            if projects.count > 8 {
                Button(all ? l.t("Свернуть", "Show less") : l.t("Все проекты (\(projects.count))", "All projects (\(projects.count))")) {
                    all.toggle()
                }
                .buttonStyle(.link)
                .font(.system(size: 12))
            }
        }
    }

    private func row(_ name: String, _ share: Double?, _ time: String, _ sessions: String, _ requests: String,
                     _ output: String, header: Bool) -> some View {
        HStack(spacing: 12) {
            Text(name).fontWeight(header ? .regular : .medium).lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
            ZStack(alignment: .leading) {
                if let share {
                    Capsule().fill(Ink.chip).frame(width: 90, height: 6)
                    Capsule().fill(Color.accentColor.opacity(0.85)).frame(width: max(4, 90 * share), height: 6)
                }
            }.frame(width: 90, alignment: .leading)
            Text(time).frame(width: 92, alignment: .trailing)
            Text(sessions).frame(width: 64, alignment: .trailing)
            Text(requests).frame(width: 80, alignment: .trailing)
            Text(output).frame(width: 70, alignment: .trailing)
        }
        .font(.system(size: header ? 11 : 12))
        .foregroundStyle(header ? Ink.faint : Ink.text)
        .monospacedDigit()
        .padding(.horizontal, 12)
        .padding(.vertical, header ? 7 : 8)
    }
}

/// Самые тяжелые сессии по входу, выходу и записи в кэш. Клик продолжает сессию во вкладке.
private struct UsageSessions: View {
    let heavy: [UsageData.Heavy]
    let l: L
    @Environment(\.openWindow) private var openWindow
    /// Меняется редко, в отличие от вкладок: Workspace берется без подписки, только по клику.
    @EnvironmentObject var ui: UIState

    var body: some View {
        GlassSection(spacing: 8) {
            Text(l.t("Самые тяжелые сессии", "Heaviest sessions")).font(.system(size: 15, weight: .semibold))
                .id("usage-sessions")
            ForEach(heavy.prefix(6)) { h in
                Button { resume(h) } label: {
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(h.title.isEmpty ? l.untitled : h.title).fontWeight(.medium).lineLimit(1)
                            Text([h.project, h.last.map { shortDate($0) }, l.duration(h.active)].compactMap { $0 }.joined(separator: " · "))
                                .font(.system(size: 11)).foregroundStyle(Ink.muted)
                        }
                        Spacer()
                        VStack(alignment: .trailing, spacing: 2) {
                            Text(l.tokens(h.work ?? h.total)).monospacedDigit()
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
    }

    private func shortDate(_ t: Double) -> String {
        Date(timeIntervalSince1970: t).formatted(.dateTime.locale(l.locale).day().month(.abbreviated))
    }

    private func resume(_ h: UsageData.Heavy) {
        guard let backend = Backend.main, let workspace = Workspace.main else { return }
        let session = backend.state.session(id: h.id)
        let home = (h.cwd?.isEmpty == false ? h.cwd : nil) ?? session?.cwd ?? ""
        let agent: LaunchSpec.Agent = h.agent == "codex" ? .codex : .claude
        // сначала папка: проектов с одним именем бывает несколько. Сессия вне списка проектов открывается в своей папке
        let project = home.isEmpty ? backend.state.projects.first { $0.name == h.project } : backend.state.project(containing: home)
        guard project != nil || !home.isEmpty else { return }
        let spec = project.map { LaunchSpec.resume(h.id, cwd: home, project: $0, agent: agent, state: backend.state) }
            ?? LaunchSpec(projectName: (home as NSString).lastPathComponent, projectPath: home, agent: agent,
                          subscription: backend.state.defaultSubscription(RouteTarget(agent)), resumeId: h.id)
        workspace.launch(spec, state: backend.state, ui: ui)
        openWindow(id: "main")
    }
}

/// Токены по агентам и моделям. Свернуто: подробности нужны редко, а таблица длинная.
private struct UsageTokens: View {
    let models: [UsageData.Model]
    let l: L
    @AppStorage("usageModelsOpen") private var open = false

    var body: some View {
        GlassSection(spacing: 10) {
            Button { withAnimation(.snappy) { open.toggle() } } label: {
                HStack {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold))
                        .rotationEffect(.degrees(open ? 90 : 0))
                    Text(l.t("Токены по агентам и моделям", "Tokens by agent and model")).font(.system(size: 15, weight: .semibold))
                    Spacer()
                }.contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open { grid }
        }
    }

    private var grid: some View {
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
                if !rows.isEmpty {
                    let totals = (0..<4).map { i in rows.reduce(0) { $0 + ($1.tokens.indices.contains(i) ? $1.tokens[i] : 0) } }
                    GridRow {
                        HStack {
                            AgentBadge(agent: agent, size: 19)
                            Text(agent.name)
                        }
                        numbers(totals)
                    }.font(.system(size: 13, weight: .semibold))
                    ForEach(rows) { model in
                        GridRow {
                            Text(model.name).padding(.leading, 27).lineLimit(1)
                            numbers(model.tokens)
                        }
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    }
                }
            }
        }
    }

    @ViewBuilder private func numbers(_ t: [Int]) -> some View {
        let v = Array((t + [0, 0, 0, 0]).prefix(4))
        ForEach(Array([v[0], v[2] + v[3], v[1], v.reduce(0, +)].enumerated()), id: \.offset) { _, n in
            Text(l.tokens(n)).monospacedDigit().gridColumnAlignment(.trailing)
        }
    }
}

/// Недельные лимиты Claude из последнего /usage. promptsill спрашивается раз в минуту, пока раздел открыт.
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
        GlassSection(spacing: 10) {
            HStack {
                Text(l.t("Недельные лимиты Claude", "Claude weekly limits")).font(.system(size: 15, weight: .semibold))
                Spacer()
                if let fetched = limits?.fetched_at {
                    Text(l.t("данные на ", "as of ") + timestamp(fetched)).font(.system(size: 11)).foregroundStyle(Ink.faint)
                }
            }
            if let all = limits?.seven_day { row(l.t("Все модели", "All models"), all) }
            if let fable = limits?.seven_day_fable { row("Fable", fable) }
            if limits?.seven_day == nil && limits?.seven_day_fable == nil {
                Text(l.t("Открой /usage в Claude Code, чтобы обновить лимиты.", "Open /usage in Claude Code to refresh your limits."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
        }
        .task {
            while !Task.isCancelled {
                let snapshot: Limits? = await Backend.json(["app-state", "claude-limits"])
                guard !Task.isCancelled else { return }
                limits = snapshot
                try? await Task.sleep(for: .seconds(60))
            }
        }
    }

    private func timestamp(_ seconds: Double) -> String {
        Date(timeIntervalSince1970: seconds).formatted(.dateTime.locale(l.locale).day().month(.abbreviated).hour().minute())
    }

    private func row(_ label: String, _ window: Limits.Window) -> some View {
        let used = window.used_percentage
        let tint = used >= 90 ? Ink.red : used >= 70 ? Ink.amber : Color.accentColor
        return HStack(spacing: 12) {
            Text(label).font(.system(size: 12, weight: .medium)).frame(width: 90, alignment: .leading)
            ProgressView(value: min(used, 100), total: 100).tint(tint)
            Text((used / 100).formatted(.percent.locale(l.locale))).font(.system(size: 12, weight: .semibold)).monospacedDigit()
                .frame(width: 48, alignment: .trailing)
            Text(l.t("сброс ", "resets ") + timestamp(window.resets_at)).font(.system(size: 11)).foregroundStyle(Ink.muted)
                .frame(width: 130, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
    }
}
