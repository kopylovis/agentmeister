import SwiftUI

/// Ответ agentmeister review --json. С --size в нем только размер, при неудаче только error.
struct ReviewReport: Decodable, Equatable {
    struct Skipped: Decodable, Equatable {
        let file: String
        /// secret, size или binary.
        let why: String
    }

    struct Finding: Decodable, Equatable {
        let file: String
        var line: Int?
        var end: Int?
        /// Номер удаленной строки в старом файле.
        var old: Int?
        let text: String
    }

    var files: Int?
    var added: Int?
    var removed: Int?
    var tokens: Int?
    var skipped: [Skipped]?
    var findings: [Finding]?
    var error: String?
}

/// Кто и каким маршрутом проверит изменения.
struct ReviewPlan: Equatable {
    var agent: LaunchSpec.Agent
    /// Модель Claude Code. У Codex она из его собственных настроек.
    var model: String?
    var direct: Bool
    var subscription: String?
    var strict: Bool

    /// Маршрут всегда назван явно: по умолчанию CLI взял бы маршрут новых сессий, а не этой вкладки.
    func arguments(_ root: String) -> [String] {
        ["review", root, "--agent", agent.rawValue, "--json"]
            + (agent == .claude ? model.map { ["--model", $0] } ?? [] : [])
            + (direct ? ["--direct"] : subscription.map { ["--via", $0] } ?? ["--proxy"])
            + (agent == .claude && !direct ? [strict ? "--strict" : "--no-strict"] : [])
    }
}

/// Проверка изменений вторым агентом: одна на репозиторий. Живет дольше окна, поэтому окно можно закрыть и вернуться.
@MainActor
final class Reviews: ObservableObject {
    static let shared = Reviews()

    enum Phase: Equatable, Sendable {
        case running(since: Date)
        case done(Int)
        case failed(String)
    }

    struct Run: Equatable {
        let agent: LaunchSpec.Agent
        var phase: Phase
    }

    typealias Ask = @Sendable ([String], Backend.RunHandle?) -> ReviewReport?

    /// При неудаче review выходит с кодом 1, а причину пишет в том же JSON.
    nonisolated static let ask: Ask = { args, handle in
        guard case .success(let data) = Backend.run(args, handle: handle, anyStatus: true) else { return nil }
        return try? JSONDecoder().decode(ReviewReport.self, from: data)
    }

    /// Не в Task.detached: проверка идет минуты и заняла бы поток из общего пула async.
    nonisolated private static func background<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: work()) }
        }
    }

    /// Сколько уйдет агенту. Никого не запускает.
    static func size(_ root: String) async -> ReviewReport? {
        if Demo.active { return Demo.reviewSize }
        return await background { ask(["review", root, "--size", "--json"], nil) }
    }

    @Published private(set) var runs: [String: Run] = [:]
    private var handles: [String: Backend.RunHandle] = [:]

    func running(_ root: String) -> Bool {
        if case .running = runs[root]?.phase { return true }
        return false
    }

    /// Запустить. Диффы читаются до старта: пока агент думает, другой правит файлы дальше, и номера из ответа
    /// относятся к тому, что было.
    @discardableResult
    func start(_ plan: ReviewPlan, root: String, store: DiffNoteStore? = nil, l: L,
               ask: @escaping Ask = Reviews.ask) -> Task<Void, Never>? {
        guard !running(root) else { return nil }
        let handle = Backend.RunHandle()
        handles[root] = handle
        runs[root] = Run(agent: plan.agent, phase: .running(since: Date()))
        return Task {
            let (phase, notes) = await Self.background { () -> (Phase, [DiffNote]) in
                let before = Self.diffs(root)
                guard let report = ask(plan.arguments(root), handle) else {
                    return (.failed(l.t("agentmeister не ответил на команду review", "agentmeister didn't answer the review command")), [])
                }
                // ответ без списка это не "замечаний нет"
                guard let findings = report.findings else {
                    return (.failed(report.error ?? l.t("agentmeister не прислал список замечаний", "agentmeister sent no list of notes")), [])
                }
                let notes = Self.notes(findings, agent: plan.agent, before: before, now: { Self.diff($0, root, context: nil) },
                                       source: { Self.source($0, root) })
                return (.done(notes.count), notes)
            }
            // остановили: ответ уже не нужен
            guard handles[root] === handle else { return }
            handles[root] = nil
            (store ?? .shared).add(notes, to: root)
            runs[root]?.phase = phase
            if let app = NSApp, !app.isActive { app.requestUserAttention(.informationalRequest) }
        }
    }

    func stop(_ root: String) {
        handles.removeValue(forKey: root)?.cancel()
        runs[root] = nil
    }

    /// Убрать итог из полосы. Идущую проверку не трогает.
    func forget(_ root: String) {
        if !running(root) { runs[root] = nil }
    }

    #if DEBUG
    /// Для сцен демо.
    func show(_ run: Run?, _ root: String) { runs[root] = run }
    #endif

    // MARK: Замечания из ответа

    /// Столько строк вокруг правок видит проверяющий (CONTEXT в review.py).
    nonisolated static let context = 12

    nonisolated private static func diffs(_ root: String) -> [String: [DiffLine]] {
        let files = GitChanges.snapshot(at: root)?.files ?? []
        return Dictionary(files.prefix(300).map { ($0.path, DiffParser.parse(GitChanges.diff($0, root: root, context: context))) },
                          uniquingKeysWith: { a, _ in a })
    }

    nonisolated private static func diff(_ path: String, _ root: String, context: Int?) -> [DiffLine] {
        guard let change = GitChanges.snapshot(at: root)?.files.first(where: { $0.path == path }) else { return [] }
        return DiffParser.parse(GitChanges.diff(change, root: root, context: context))
    }

    nonisolated private static func source(_ path: String, _ root: String) -> [String] {
        let url = URL(fileURLWithPath: root).appendingPathComponent(path)
        // только обычный файл разумного размера: на месте файла из репозитория бывает ссылка или канал
        guard let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]), info.isRegularFile == true,
              (info.fileSize ?? .max) < 2_000_000, let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return text.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n")
    }

    /// Замечания проверки как обычные замечания к строкам. before: диффы к началу проверки, по ним берется кусок кода.
    /// Строка вне диффа берется из файла, а замечание без номера относится ко всему файлу.
    nonisolated static func notes(_ findings: [ReviewReport.Finding], agent: LaunchSpec.Agent, before: [String: [DiffLine]],
                                  now: (String) -> [DiffLine], source: (String) -> [String]) -> [DiffNote] {
        var shown: [String: [DiffLine]] = [:]
        return findings.map { found in
            let lines = before[found.file] ?? []
            var note: DiffNote
            if let range = range(found, in: lines) {
                note = DiffNotes.note(range, in: lines, file: found.file, text: found.text)
            } else if let line = found.line, line > 0 {
                let file = source(found.file), last = min(max(found.end ?? line, line), line + 20, file.count)
                note = DiffNote(file: found.file, new: line, code: line <= last ? file[(line - 1)..<last].map { " " + $0.prefix(1000) } : [],
                                text: found.text)
            } else {
                note = DiffNote(file: found.file, code: [], text: found.text)
            }
            note.review = agent.rawValue
            if !note.code.isEmpty {
                let current = shown[found.file] ?? now(found.file)
                shown[found.file] = current
                note.outside = DiffNotes.place(note, in: current) == nil
            }
            return note
        }
    }

    nonisolated private static func range(_ found: ReviewReport.Finding, in lines: [DiffLine]) -> ClosedRange<Int>? {
        if let old = found.old {
            return lines.first { $0.kind == .del && $0.old == old }.map { $0.id...$0.id }
        }
        guard let line = found.line, let first = lines.first(where: { $0.new == line }) else { return nil }
        let last = lines.last { $0.new.map { $0 > line && $0 <= found.end ?? line } ?? false }
        return DiffNotes.range(from: first.id, to: last?.id ?? first.id, in: lines)
    }
}

// MARK: Лист

/// Кто проверит, чем, каким маршрутом и сколько для этого уйдет. Без нажатия здесь ничего не запускается.
struct ReviewSheet: View {
    let root: String
    /// Вкладки агентов этой папки: проверка идет маршрутом вкладки.
    let tabs: [TerminalTab]
    let l: L
    @EnvironmentObject private var backend: Backend
    @Environment(\.dismiss) private var dismiss
    @State private var chosen: LaunchSpec.Agent?
    @State private var chosenModel: String?
    @State private var way: Way?
    /// Маршрут в режиме "спрашивать каждый раз", nil пока не выбран.
    @State private var asked: String?
    @State private var size: ReviewReport?

    /// Маршрут одной или нескольких вкладок папки.
    struct Way: Hashable {
        let direct: Bool
        let subscription: String?
        let strict: Bool

        /// Свой строгий режим есть только у вкладки Claude Code, а у остальных решает настройка. always: она включена.
        init(_ spec: LaunchSpec, for agent: LaunchSpec.Agent, always: Bool) {
            let strict = spec.agent == .claude ? spec.strict : spec.strict || always
            (direct, subscription) = (spec.direct, spec.direct ? nil : spec.subscription)
            self.strict = agent == .claude && !spec.direct && strict
        }

        /// Выбранный маршрут среди нынешних. Сменили проверяющего, и строгость стала другой: остается тот же маршрут, а не
        /// первый попавшийся, который бывает и прямым.
        static func pick(_ chosen: Way?, _ ways: [Way]) -> Way? {
            guard let chosen else { return ways.first }
            return ways.first { $0 == chosen } ?? ways.first { $0.direct == chosen.direct && $0.subscription == chosen.subscription } ?? ways.first
        }
    }

    static func agents(_ state: AppState) -> [LaunchSpec.Agent] { [.claude, .codex].filter(state.hasAgent) }

    private var state: AppState { backend.state }

    /// Пока не выбран, предлагаем не того, кто писал: второй взгляд полезнее от другого агента.
    private var agent: LaunchSpec.Agent {
        let agents = Self.agents(state), author = tabs.first?.spec.agent
        return chosen ?? agents.first { $0 != author } ?? agents.first ?? .claude
    }

    private var model: String { chosenModel ?? state.sessionDefaults?.askModel ?? "sonnet" }

    /// Разные маршруты вкладок с подписью для выбора.
    private var ways: [(Way, String)] {
        var out: [(Way, String)] = []
        for tab in tabs {
            let way = Way(tab.spec, for: agent, always: state.proxy?.strict == true)
            guard !out.contains(where: { $0.0 == way }) else { continue }
            out.append((way, tab.spec.routeLabel(l, proxy: state.proxy) + (way.strict ? l.t(", строго", ", strict") : "")))
        }
        return out
    }

    private var chosenWay: Way? { Way.pick(way, ways.map(\.0)) }

    private var plan: ReviewPlan? {
        let model = agent == .claude ? model : nil
        if let way = chosenWay {
            return ReviewPlan(agent: agent, model: model, direct: way.direct, subscription: way.subscription, strict: way.strict)
        }
        let target = RouteTarget(agent), strict = state.proxy?.strict == true
        if state.askRoute(target) {
            guard let asked else { return nil }
            return ReviewPlan(agent: agent, model: model, direct: AskRoute.direct(asked), subscription: AskRoute.subscription(asked), strict: strict)
        }
        let direct = state.routeDirect(target)
        return ReviewPlan(agent: agent, model: model, direct: direct, subscription: direct ? nil : state.defaultSubscription(target), strict: strict)
    }

    var body: some View {
        let ready = size.map { $0.error == nil && ($0.files ?? 0) > 0 } ?? false
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 4) {
                Text(l.t("Проверка другим агентом", "Review by another agent")).font(.system(size: 17, weight: .semibold))
                Text(l.t("Агент прочитает изменения и оставит замечания к строкам. Править файлы он не сможет.",
                         "The agent reads the changes and leaves notes on the lines. It can't edit files."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 14) {
                GridRow {
                    label(l.t("Кто проверит", "Reviewer"))
                    SegmentedCapsule(selection: Binding(get: { agent }, set: { chosen = $0 }), options: Self.agents(state).map { ($0, $0.name, nil) },
                                     icon: { AgentBadge(agent: $0, size: 16) })
                }
                GridRow {
                    label(l.t("Модель", "Model"))
                    if agent == .claude {
                        SegmentedCapsule(selection: Binding(get: { model }, set: { chosenModel = $0 }),
                                         options: [("sonnet", "Sonnet", nil), ("opus", "Opus", nil), ("haiku", "Haiku", nil)])
                    } else {
                        value((state.models?["codex"] ?? nil) ?? l.t("из настроек Codex", "from Codex's settings"))
                    }
                }
                GridRow {
                    label(l.route)
                    route
                }
                GridRow(alignment: .top) {
                    label(l.t("Объем", "Size"))
                    amount
                }
            }
            if plan?.direct == true, state.proxy?.configured == true { DirectWarning(text: l.directWarning) }
            HStack(spacing: 8) {
                Text(l.t("Тратит лимит подписки агента", "Uses the agent's subscription limit"))
                    .font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(2)
                Spacer(minLength: 8)
                PillButton(title: l.cancel) { dismiss() }.keyboardShortcut(.cancelAction).fixedSize()
                PillButton(title: l.t("Проверить  ⌘↩", "Review  ⌘↩"), prominent: true) { start() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(!ready || plan == nil)
                    .fixedSize()
            }
        }
        .font(.system(size: 13))
        .padding(24)
        .frame(width: 520)
        .task {
            size = await Reviews.size(root) ?? ReviewReport(error: l.t("Не удалось посчитать изменения", "Couldn't measure the changes"))
        }
    }

    @ViewBuilder
    private var route: some View {
        let ways = ways
        if ways.count > 1 {
            Picker(l.route, selection: Binding(get: { chosenWay ?? ways[0].0 }, set: { way = $0 })) {
                ForEach(ways, id: \.0) { Text($0.1).tag($0.0) }
            }
            .labelsHidden().fixedSize()
            .help(l.t("Маршруты вкладок этой папки", "Routes of this folder's tabs"))
        } else if let only = ways.first {
            value(only.1 + l.t(", как у вкладки", ", same as the tab"))
        } else if state.askRoute(RouteTarget(agent)) {
            AskRouteCapsule(route: $asked)
        } else if let plan {
            value(label(plan))
        }
    }

    private func label(_ plan: ReviewPlan) -> String {
        var spec = LaunchSpec(projectName: "", projectPath: root, agent: agent, direct: plan.direct, subscription: plan.subscription)
        spec.strict = plan.strict
        return spec.routeLabel(l, proxy: state.proxy) + (spec.strictSandbox ? l.t(", строго", ", strict") : "")
    }

    @ViewBuilder
    private var amount: some View {
        if let size {
            if let error = size.error {
                value(error).foregroundStyle(Ink.red)
            } else {
                VStack(alignment: .leading, spacing: 4) {
                    value((size.files ?? 0) == 0 ? l.t("Проверять нечего", "Nothing to review") : Self.amount(size, l))
                    if let skipped = size.skipped, !skipped.isEmpty {
                        Text(Self.skipped(skipped, l)).font(.system(size: 11)).foregroundStyle(Ink.faint)
                            .lineLimit(3).fixedSize(horizontal: false, vertical: true)
                            .help(skipped.map(\.file).joined(separator: "\n"))
                    }
                }
            }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    static func amount(_ size: ReviewReport, _ l: L) -> String {
        let thousands = max(1, Int((Double(size.tokens ?? 0) / 1000).rounded()))
        return l.count(size.files ?? 0, "файл", "файла", "файлов", "file", "files") + ", +\(size.added ?? 0) −\(size.removed ?? 0), "
            + l.t("около \(thousands) тыс. токенов", "about \(thousands)k tokens")
    }

    static func skipped(_ all: [ReviewReport.Skipped], _ l: L) -> String {
        let names = all.prefix(3).map { item in
            let why = item.why == "secret" ? l.t("секреты", "secrets") : item.why == "size" ? l.t("слишком большой", "too large") : l.t("не текст", "not text")
            return "\((item.file as NSString).lastPathComponent) (\(why))"
        }
        return l.t("Не войдут: ", "Left out: ") + names.joined(separator: ", ")
            + (all.count > 3 ? l.t(" и еще \(all.count - 3)", " and \(all.count - 3) more") : "")
    }

    private func label(_ text: String) -> some View { Text(text).foregroundStyle(Ink.muted).frame(width: 96, alignment: .leading) }

    private func value(_ text: String) -> some View {
        Text(text).foregroundStyle(Ink.text).fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
    }

    private func start() {
        guard let plan else { return }
        Reviews.shared.start(plan, root: root, l: l)
        dismiss()
    }
}

// MARK: Полоса

/// Как идет проверка или чем кончилась, в полосе под диффами.
struct ReviewStatus: View {
    let root: String
    let run: Reviews.Run
    let narrow: Bool
    let l: L

    var body: some View {
        HStack(spacing: 8) {
            switch run.phase {
            case .running(let since):
                ProgressView().controlSize(.small)
                TimelineView(.periodic(from: since, by: 1)) { time in
                    let clock = Self.clock(time.date.timeIntervalSince(since))
                    Text(narrow ? clock : l.t("\(run.agent.name) проверяет изменения, \(clock)", "\(run.agent.name) is reviewing the changes, \(clock)"))
                        .foregroundStyle(Ink.muted).monospacedDigit().lineLimit(1)
                }
                Button(l.t("Остановить", "Stop")) { Reviews.shared.stop(root) }.buttonStyle(.textLink).lineLimit(1).fixedSize()
            case .done(let count):
                let result = count == 0 ? l.t("замечаний нет", "no notes") : l.count(count, "замечание", "замечания", "замечаний", "note", "notes")
                HStack(spacing: 6) {
                    // в узком окне имя агента не помещается, а его значок виден всегда
                    AgentBadge(agent: run.agent, size: 14)
                    Text(!narrow ? "\(run.agent.name): \(result)" : count == 0 ? l.t("чисто", "clean") : l.t("нашел \(count)", "found \(count)"))
                        .foregroundStyle(count == 0 ? Ink.teal : Ink.text2).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                close
            case .failed(let why):
                Text(why).foregroundStyle(Ink.amber).lineLimit(2).textSelection(.enabled).help(why)
                    .fixedSize(horizontal: false, vertical: true)
                close
            }
        }
    }

    private var close: some View {
        Button { Reviews.shared.forget(root) } label: {
            Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Ink.muted).frame(width: 20, height: 20)
        }
        .buttonStyle(.hoverCircle())
        .accessibilityLabel(l.t("Скрыть итог проверки", "Hide the review result"))
    }

    static func clock(_ seconds: TimeInterval) -> String {
        let s = max(0, Int(seconds))
        return "\(s / 60):" + String(format: "%02d", s % 60)
    }
}
