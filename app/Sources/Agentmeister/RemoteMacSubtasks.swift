import SwiftUI

/// Подробности фонового агента или команды с другого Mac (`subtask`).
struct RemoteSubtaskDetail: Equatable {
    var text: String
    /// running, ok или failed.
    var state: String
    var code: Int?
    /// Агент: задание, последнее слово, шаги и расход.
    var type: String?
    var prompt: String?
    var report: String?
    var calls = 0
    var tokens = 0
    var seconds: Int?
    var model: String?
    /// Команда и хвост ее вывода.
    var command: String?
    var output: String?

    var running: Bool { state == "running" }
}

/// Подзадача в ряду под вкладками: одна форма для агентов и команд.
struct RemoteSubtask: Identifiable, Equatable {
    enum Kind: String { case agent, shell }
    var kind: Kind
    var id: String
    var text: String
    /// running, ok или failed.
    var state: String
    var code: Int?
    var at: Int

    static func all(_ s: RemoteSubtasks?) -> [RemoteSubtask] {
        guard let s else { return [] }
        return s.agents.map { .init(kind: .agent, id: $0.id, text: $0.text, state: $0.done ? "ok" : "running", at: $0.at) }
            + s.shells.map { .init(kind: .shell, id: $0.id, text: $0.text.isEmpty ? $0.command : $0.text, state: $0.state, code: $0.code, at: $0.at) }
    }
}

/// Ряд подзадач открытой вкладки другого Mac, как SubtaskRow у своих: параллельные задачи и то, что идет, лентой,
/// закончившееся за счетчиками. Остановить их отсюда нельзя, только посмотреть.
struct RemoteSubtaskRow: View {
    @ObservedObject var session: RemoteMacSession
    let tab: RemoteTab
    let subtasks: RemoteSubtasks
    let l: L
    @State private var opened: RemoteSubtask? = Demo.scene == "remote-mac-subtask" && Demo.active ? .init(kind: .agent, id: "1", text: "", state: "ok", at: 0) : nil
    @State private var list: String?

    var body: some View {
        let items = RemoteSubtask.all(subtasks)
        let running = items.filter { $0.state == "running" }
        let count = running.count + subtasks.tabs.filter { $0.running && $0.status != "idle" }.count
        HStack(spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.turn.down.right").font(.system(size: 10, weight: .medium))
                Text(l.t("подзадачи агента", "agent's subtasks"))
                if count > 0 { badge(count, Ink.amber, Ink.amberDot.opacity(0.16)).help(l.t("Идут", "Running")) }
            }
            .font(.system(size: 11)).foregroundStyle(Ink.faint)
            .padding(.leading, 18).padding(.trailing, 2)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 4) {
                    ForEach(subtasks.tabs, id: \.id) { t in tabChip(t) }
                    ForEach(running) { item in
                        chip(item.kind == .agent ? "sparkles" : "terminal", item.text, status: "busy",
                             help: item.kind == .agent ? l.t("Фоновый агент. Клик показывает, что он делает", "A background agent. Click to see what it's doing")
                                 : l.t("Фоновая команда. Клик показывает ее вывод", "A background command. Click to see its output")) { opened = item }
                    }
                }
            }
            counter("ok", items.filter { $0.state == "ok" })
            counter("failed", items.filter { $0.state == "failed" })
        }
        .padding(.trailing, 10)
        .frame(height: 26)
        .sheet(item: $opened) { RemoteSubtaskSheet(session: session, tab: tab.id, item: $0, l: l) }
    }

    private func tabChip(_ t: RemoteSubtasks.Tab) -> some View {
        chip("arrow.triangle.branch", t.branch ?? t.title, status: t.running ? t.status : nil,
             help: t.title + "\n" + l.t("Параллельная задача. Клик открывает ее вкладку", "A parallel task. Click to open its tab")) {
            RemoteMacMode.shared.select(t.id)
        }
    }

    private func chip(_ icon: String, _ text: String, status: String?, help: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                SessionDot(status: status, open: status != nil, size: 7).frame(width: 10)
                Image(systemName: icon).font(.system(size: 10)).foregroundStyle(Ink.faint)
                Text(text).lineLimit(1).foregroundStyle(Ink.text2)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(maxWidth: 280, minHeight: 26, maxHeight: 26)
            .contentShape(Capsule())
        }
        .buttonStyle(.hoverCapsule())
        .help(help)
    }

    private func badge(_ n: Int, _ fg: Color, _ bg: Color) -> some View {
        Text("\(n)").font(.system(size: 11, weight: .semibold).monospacedDigit()).foregroundStyle(fg)
            .padding(.horizontal, 7).frame(minWidth: 22, minHeight: 20).background(Capsule().fill(bg))
    }

    @ViewBuilder private func counter(_ state: String, _ items: [RemoteSubtask]) -> some View {
        let ok = state == "ok"
        let title = ok ? l.t("Закончились", "Finished") : l.t("Остановлены или упали", "Stopped or failed")
        if !items.isEmpty {
            Button { list = list == state ? nil : state } label: {
                badge(items.count, ok ? Ink.teal : Ink.red, ok ? Ink.tealChip : Ink.redChip)
            }
            .buttonStyle(.plain)
            .help(title)
            .accessibilityLabel(title + ": \(items.count)")
            .popover(isPresented: Binding(get: { list == state }, set: { if !$0, list == state { list = nil } }), arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 11)).foregroundStyle(Ink.faint).padding(.horizontal, 10).padding(.vertical, 4)
                    ForEach(items) { item in closedRow(item, ok: ok) }
                }
                .padding(8)
                .frame(width: 400)
            }
        }
    }

    private func closedRow(_ item: RemoteSubtask, ok: Bool) -> some View {
        Button {
            list = nil
            opened = item
        } label: {
            HStack(spacing: 8) {
                Circle().fill(ok ? Ink.teal : Ink.red).frame(width: 7, height: 7)
                Image(systemName: item.kind == .shell ? "terminal" : "sparkles").font(.system(size: 10)).foregroundStyle(Ink.faint)
                Text(item.text).lineLimit(1).foregroundStyle(Ink.text2)
                Spacer(minLength: 8)
                Text(ok ? l.ago(Double(item.at)) : item.code.map { l.t("код \($0)", "exit \($0)") } ?? l.t("остановлена", "stopped"))
                    .font(.system(size: 11)).foregroundStyle(ok ? Ink.faint : Ink.red)
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(height: 30)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(7))
    }
}

/// Чем занят фоновый агент или что вывела команда на том Mac. Пока она идет, обновляется раз в 2 секунды.
struct RemoteSubtaskSheet: View {
    @ObservedObject var session: RemoteMacSession
    let tab: String
    let item: RemoteSubtask
    let l: L
    @Environment(\.dismiss) private var dismiss
    @State private var detail: RemoteSubtaskDetail?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            HStack(alignment: .top, spacing: 8) {
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 22, height: 22) }
                    .buttonStyle(.hoverCircle())
                    .keyboardShortcut(.cancelAction)
                    .help(l.t("Закрыть (Esc)", "Close (Esc)"))
                    .accessibilityLabel(l.t("Закрыть", "Close"))
                Image(systemName: item.kind == .shell ? "terminal" : "sparkles").foregroundStyle(Ink.faint).padding(.top, 3)
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(detail?.text ?? item.text).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                        if let type = detail?.type { Text(type).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint) }
                    }
                    if let detail { stats(detail) }
                }
                Spacer()
            }
            .padding(14)
            if let error {
                Text(RemoteMacText.refusal(error, l)).font(.system(size: 12)).foregroundStyle(Ink.amber)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.bottom, 10)
            }
            Divider()
            if let detail { content(detail) } else if error == nil {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Spacer()
            }
        }
        .frame(minWidth: 680, idealWidth: 780, minHeight: 460, idealHeight: 620)
        .task {
            while !Task.isCancelled {
                do {
                    let next = try await session.subtask(tab, kind: item.kind.rawValue, item: item.id)
                    if next != detail { detail = next }
                    error = nil
                    if !next.running { return }
                } catch RemoteMacError.refused(let code) {
                    error = code
                    return
                } catch {
                    if Task.isCancelled { return }
                    self.error = "link"
                }
                try? await Task.sleep(for: .seconds(2))
            }
        }
    }

    private func stats(_ d: RemoteSubtaskDetail) -> some View {
        var parts: [String] = []
        if let s = d.seconds { parts.append(SubAgentSheet.elapsed(Double(s), l)) }
        if d.tokens > 0 { parts.append(l.t("\(l.tokens(d.tokens)) токенов", "\(l.tokens(d.tokens)) tokens")) }
        if d.calls > 0 { parts.append(l.count(d.calls, "вызов", "вызова", "вызовов", "tool call", "tool calls")) }
        if let model = d.model { parts.append(model) }
        let state = d.running ? l.t("Идет", "Running") : d.state == "ok" ? l.t("Готово", "Done")
            : d.code.map { l.t("Код \($0)", "Exit \($0)") } ?? l.t("Остановлена", "Stopped")
        return HStack(spacing: 6) {
            if d.running { SessionDot(status: "busy", size: 7) }
            Text(state).foregroundStyle(d.running ? Ink.text2 : d.state == "ok" ? Ink.teal : Ink.red)
            if !parts.isEmpty { Text("· " + parts.joined(separator: " · ")).foregroundStyle(Ink.faint) }
        }
        .font(.system(size: 11))
        .lineLimit(1)
    }

    @ViewBuilder private func content(_ d: RemoteSubtaskDetail) -> some View {
        if item.kind == .shell {
            Text(d.command ?? "").font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.muted)
                .lineLimit(3).truncationMode(.middle).textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 14).padding(.vertical, 10)
            Divider()
            if let output = d.output, !output.isEmpty {
                LogTextView(text: output)
            } else {
                Text(d.running ? l.t("Вывода пока нет", "No output yet") : l.t("Нет вывода", "No output"))
                    .font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.faint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading).padding(16)
            }
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if let prompt = d.prompt, !prompt.isEmpty {
                        block(l.t("Задача", "Task"), Ink.faint, Ink.card) {
                            Text(prompt).font(.system(size: 12)).foregroundStyle(Ink.text2).frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    if let report = d.report, !report.isEmpty {
                        block(d.running ? l.t("Последнее, что написал", "Latest message") : l.t("Отчет агента", "Agent report"),
                              Ink.teal, Ink.tealChip) { MarkdownText(text: report) }
                    }
                }
                .padding(16)
                .textSelection(.enabled)
            }
        }
    }

    private func block<V: View>(_ title: String, _ color: Color, _ fill: Color, @ViewBuilder _ body: () -> V) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(title).font(.system(size: 11, weight: .semibold)).foregroundStyle(color)
            body()
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 10).fill(fill))
    }
}
