import SwiftUI

/// Workflow для показа. Своя вкладка собирает его из SubFlow, окно другого Mac из того, что тот прислал.
struct FlowCard: Identifiable, Equatable {
    struct Row: Identifiable, Equatable {
        enum Mark { case running, done, bad }
        let id: String
        let title: String
        let phase: String?
        let mark: Mark
        let note: String
    }

    let id: String
    let name: String
    let state: SubFlow.State
    let done: Int
    let total: Int
    /// Справа от имени: идет 55 мин, закончен за 1 ч 5 мин, остановлен.
    let time: String
    let at: Date
    let rows: [Row]

    /// Агенты по фазам, фазы в порядке начала. Агенты без фазы идут первыми и без заголовка.
    var groups: [(phase: String, rows: [Row])] {
        var order: [String] = [], found: [String: [Row]] = [:]
        for row in rows {
            let phase = row.phase ?? ""
            if found[phase] == nil { order.append(phase) }
            found[phase, default: []].append(row)
        }
        if let i = order.firstIndex(of: ""), i > 0 { order.insert(order.remove(at: i), at: 0) }
        return order.map { ($0, found[$0] ?? []) }
    }

    var share: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }

    func count(_ l: L) -> String { l.t("\(done) из \(total)", "\(done) of \(total)") }

    static func outcome(_ state: SubFlow.State, _ l: L) -> String {
        switch state {
        case .running: l.t("идет", "running")
        case .done: l.t("закончен", "finished")
        case .failed: l.t("упал", "failed")
        case .stopped: l.t("остановлен", "stopped")
        }
    }

    init(_ flow: SubFlow, now: Date = Date(), l: L) {
        id = flow.id
        name = flow.name
        state = flow.state
        done = flow.done
        total = flow.agents.count
        at = flow.at
        func span(_ from: Date?, _ to: Date) -> String { Self.span(to.timeIntervalSince(from ?? to), l) }
        time = switch flow.state {
        case .running: l.t("идет \(span(flow.started, now))", "running for \(span(flow.started, now))")
        case .done: l.t("закончен за \(span(flow.started, flow.at))", "finished in \(span(flow.started, flow.at))")
        case .failed, .stopped: Self.outcome(flow.state, l)
        }
        rows = flow.agents.map { a in
            let note = if !a.finished {
                span(a.started, now)
            } else if a.stopped {
                l.t("остановлен", "stopped")
            } else if a.failed {
                l.t("не закончил", "didn't finish")
            } else {
                l.t("готов за \(span(a.started, a.modified))", "done in \(span(a.started, a.modified))")
            }
            return Row(id: a.id, title: a.description, phase: a.phase, mark: !a.finished ? .running : a.stopped || a.failed ? .bad : .done, note: note)
        }
    }

    init(_ flow: RemoteSubtasks.Flow, agents: [RemoteSubtasks.Agent], now: Date = Date(), l: L) {
        id = flow.id
        name = flow.name
        state = flow.state
        done = flow.done
        total = flow.total
        at = Date(timeIntervalSince1970: Double(flow.at))
        time = switch flow.state {
        case .running: l.t("идет \(Self.span(now.timeIntervalSince(at), l))", "running for \(Self.span(now.timeIntervalSince(at), l))")
        case .done, .failed, .stopped: Self.outcome(flow.state, l)
        }
        // начало агента не приходит, только последняя запись, но тот Mac уже поставил их по фазам (SubFlow.byPhase)
        rows = agents.filter { $0.flow == flow.id }.map { a in
            Row(id: a.id, title: a.text, phase: a.phase, mark: !a.done ? .running : a.stopped ? .bad : .done,
                note: a.done && a.stopped ? l.t("остановлен", "stopped") : l.agoLong(Double(a.at)))
        }
    }

    /// 40 с, 55 мин, 1 ч 5 мин.
    static func span(_ seconds: TimeInterval, _ l: L) -> String {
        seconds < 60 ? l.t("\(max(0, Int(seconds))) с", "\(max(0, Int(seconds))) s") : l.duration(seconds)
    }
}

/// Идущий workflow в ряду подзадач. Клик открывает список его агентов.
struct FlowChip<Popover: View>: View {
    let flow: FlowCard
    let l: L
    @Binding var open: String?
    @ViewBuilder let popover: () -> Popover
    @State private var hover = false

    var body: some View {
        let on = open == flow.id
        Button { open = on ? nil : flow.id } label: {
            HStack(spacing: 6) {
                SessionDot(status: "busy", size: 7).frame(width: 10)
                Image(systemName: "square.stack.3d.up").font(.system(size: 10)).foregroundStyle(Ink.faint)
                Text(flow.name).lineLimit(1).foregroundStyle(Ink.text2)
                Text(flow.count(l)).monospacedDigit().foregroundStyle(Ink.faint).fixedSize()
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(maxWidth: 280, minHeight: 26, maxHeight: 26)
            .background(Capsule().fill(on ? Ink.selection : hover ? Ink.hover : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(l.t("Workflow этой сессии: закончили \(flow.done) из \(flow.total) начатых агентов. Клик показывает их.",
                  "A workflow of this session: \(flow.done) of \(flow.total) started agents are done. Click to see them."))
        .accessibilityLabel(l.t("Workflow \(flow.name), готово \(flow.count(l))", "Workflow \(flow.name), \(flow.count(l)) done"))
        .popover(isPresented: Binding(get: { open == flow.id }, set: { if !$0, open == flow.id { open = nil } }), arrowEdge: .bottom, content: popover)
    }
}

/// Агенты одного workflow по фазам: общий ход сверху, строка открывает переписку агента.
struct FlowList: View {
    /// Собирается заново, пока список открыт: время идет, даже когда агенты молчат.
    let card: () -> FlowCard
    let l: L
    /// Назад к списку закончившихся, если открыли оттуда.
    var back: (() -> Void)?
    let open: (String) -> Void

    private static var title: CGFloat { 24 }
    private static var row: CGFloat { 30 }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 10)) { _ in list(card()) }
    }

    private func list(_ flow: FlowCard) -> some View {
        let groups = flow.groups
        // у прокрутки в поповере своей высоты нет: считаем ее по строкам, длинный список прокручивается
        let height = groups.reduce(0) { $0 + ($1.phase.isEmpty ? 0 : Self.title) + CGFloat($1.rows.count) * Self.row }
        return VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                if let back {
                    Button(action: back) { Image(systemName: "chevron.left").font(.system(size: 10, weight: .semibold)).frame(width: 18, height: 18) }
                        .buttonStyle(.hoverCircle(.overlay))
                        .help(l.t("Назад к списку", "Back to the list"))
                        .accessibilityLabel(l.t("Назад к списку", "Back to the list"))
                }
                Text(flow.name).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text).lineLimit(1).truncationMode(.middle).help(flow.name)
                Spacer(minLength: 8)
                Text(flow.time).font(.system(size: 11)).foregroundStyle(flow.state == .failed || flow.state == .stopped ? Ink.red : Ink.faint).fixedSize()
            }
            .padding(.horizontal, 10)
            .padding(.top, 6)
            .padding(.bottom, 2)
            HStack(spacing: 10) {
                Capsule().fill(Ink.ringTrack)
                    .overlay(alignment: .leading) {
                        GeometryReader { geo in Capsule().fill(Ink.tealDot).frame(width: geo.size.width * flow.share) }
                    }
                    .frame(height: 4)
                Text(l.t("готово \(flow.count(l))", "\(flow.count(l)) done")).font(.system(size: 11).monospacedDigit()).foregroundStyle(Ink.muted).fixedSize()
            }
            .padding(.horizontal, 10)
            .padding(.top, 4)
            .padding(.bottom, 8)
            .accessibilityElement(children: .combine)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    ForEach(groups, id: \.phase) { group in
                        if !group.phase.isEmpty {
                            Text(group.phase).font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(1)
                                .padding(.horizontal, 10)
                                .padding(.bottom, 3)
                                .frame(height: Self.title, alignment: .bottomLeading)
                        }
                        ForEach(group.rows) { row in FlowAgentRow(row: row, l: l) { open(row.id) } }
                    }
                }
            }
            .frame(height: min(height, 420))
            .scrollBounceBehavior(.basedOnSize)
        }
        .padding(8)
        .frame(width: 400)
    }
}

private struct FlowAgentRow: View {
    let row: FlowCard.Row
    let l: L
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 9) {
                Group {
                    switch row.mark {
                    case .running: SessionDot(status: "busy", size: 7)
                    case .done: Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Ink.teal)
                    case .bad: Circle().fill(Ink.red).frame(width: 7, height: 7)
                    }
                }
                .frame(width: 10)
                Text(row.title).font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(1).truncationMode(.tail)
                Spacer(minLength: 8)
                Text(row.note).font(.system(size: 11)).foregroundStyle(row.mark == .bad ? Ink.red : Ink.faint).fixedSize()
                Image(systemName: "chevron.right").font(.system(size: 8, weight: .semibold)).foregroundStyle(Ink.faint)
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(7))
        .help(l.t("Показать переписку агента", "Show the agent's transcript"))
    }
}
