import AppKit
import SwiftUI

/// Команда host-run, чей лист открыт.
struct HostRunTarget: Identifiable, Equatable {
    let name: String
    var id: String { name }
}

private extension HostRunShown {
    var tint: Color {
        switch phase {
        case .running: return Ink.link
        case .passed: return Ink.teal
        case .failed: return Ink.red
        case .stopped, .lost: return Ink.muted
        }
    }

    var icon: String {
        switch phase {
        case .running, .passed: return "checkmark"
        case .failed: return "xmark"
        case .stopped, .lost: return "stop.fill"
        }
    }

    /// Кто запустил: вкладка по имени, сессия, чьей вкладки в этом окне нет, или nil, если это было окно или терминал.
    func who(_ workspace: Workspace, _ l: L) -> String? {
        if let id = record?.tab, let tab = workspace.tabs.first(where: { $0.id.uuidString.lowercased() == id }) {
            return l.t("вкладка «\(tab.title)»", "tab \"\(tab.title)\"")
        }
        return record?.session == true ? l.t("запустил агент", "started by an agent") : nil
    }
}

/// Команда в разделе host-run: имя, чем кончился последний запуск и кнопка запуска. Клик по строке открывает вывод.
struct HostRunRow: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let command: AppState.HostRun.Command
    @ObservedObject private var runs = HostRuns.shared
    @ObservedObject private var started = CommandRuns.shared

    var l: L { L(backend.state.lang) }

    var body: some View {
        let shown = runs.shown(command.name)
        let waking = runs.waking.contains(command.name)
        HStack(spacing: 6) {
            Button { ui.hostRunOutput = HostRunTarget(name: command.name) } label: {
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    mark(shown).frame(width: 12)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(command.name).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.text)
                            .lineLimit(1).truncationMode(.middle)
                        state(shown, waking: waking).font(.system(size: 11)).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 4)
                .contentShape(Rectangle())
            }
            .buttonStyle(.hover(6))
            .help(l.t("Показать вывод", "Show the output") + "\n" + command.line + "\n" + tilde(command.cwd))
            if waking || shown?.phase == .running {
                ProgressView().controlSize(.small).frame(width: 26, height: 26)
            } else {
                Button { runs.start(command.name, backend: backend) } label: { Label(l.t("Запустить", "Run"), systemImage: "play.fill") }
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .help(l.t("Запустить вне песочницы:", "Run outside the sandbox:") + "\n" + command.line + "\n" + tilde(command.cwd))
                    .accessibilityLabel(l.t("Запустить ", "Run ") + command.name)
            }
        }
    }

    @ViewBuilder private func mark(_ shown: HostRunShown?) -> some View {
        if let shown, shown.phase != .running {
            Image(systemName: shown.icon).font(.system(size: 9, weight: .bold)).foregroundStyle(shown.tint)
        } else {
            Circle().fill(shown == nil ? Ink.savedDot : SessionDot.busy).frame(width: 7, height: 7)
        }
    }

    @ViewBuilder private func state(_ shown: HostRunShown?, waking: Bool) -> some View {
        if waking {
            Text(l.t("запускается исполнитель…", "starting the runner…")).foregroundStyle(Ink.muted)
        } else if let shown {
            TimelineView(.periodic(from: shown.start, by: shown.phase == .running ? 1 : 30)) { context in
                Text([shown.line(l, now: context.date), shown.phase == .running ? shown.who(workspace, l) : nil]
                    .compactMap { $0 }.joined(separator: " · "))
            }
            .foregroundStyle(shown.phase == .passed ? Ink.muted : shown.tint)
        } else {
            Text(command.line).foregroundStyle(Ink.faint).truncationMode(.tail)
        }
    }
}

/// Команды host-run этого проекта. Нет команд или agentmeister их еще не отдает: пусто.
struct HostRunRows: View {
    @EnvironmentObject var backend: Backend
    @Environment(\.appearsActive) private var appearsActive
    let path: String

    var body: some View {
        let commands = backend.state.hostCommands(in: path)
        if !commands.isEmpty {
            VStack(alignment: .leading, spacing: 1) {
                ForEach(commands, id: \.name) { HostRunRow(command: $0) }
            }
            .padding(.horizontal, -4)
            .task(id: appearsActive) { await HostRuns.shared.watch(active: appearsActive) }
        }
    }
}

/// То же на экране проекта, со своим заголовком.
struct HostRunSection: View {
    @EnvironmentObject var backend: Backend
    let path: String

    var body: some View {
        let l = L(backend.state.lang)
        if let host = backend.state.hostRun, !backend.state.hostCommands(in: path).isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text("host-run").font(.system(size: 14, weight: .semibold))
                    Spacer()
                    if !host.running { Text(host.status(l)).font(.system(size: 12)).foregroundStyle(Ink.faint) }
                }
                .help(l.t("Команды из белого списка для этой папки. Они идут вне песочницы, с прямой сетью.",
                          "Allowlisted commands for this folder. They run outside the sandbox with direct network access."))
                HostRunRows(path: path)
            }
        }
    }
}

/// Вывод команды host-run: идущей, кто бы ее ни запустил, или одной из последних.
struct HostRunSheet: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.dismiss) private var dismiss
    let name: String
    @ObservedObject private var runs = HostRuns.shared
    @ObservedObject private var started = CommandRuns.shared
    /// Прошлый запуск, выбранный в меню. Nil: последний.
    @State private var picked: String?
    @State private var text = ""
    /// Чей вывод в text: у другого запуска он начинается с пустого.
    @State private var textOf: String?
    @State private var copied = false

    var l: L { L(backend.state.lang) }

    private var shown: HostRunShown? {
        runs.records.first { $0.id == picked }.map { HostRunShown($0) } ?? runs.shown(name)
    }

    private struct Reading: Equatable {
        let id: String?
        let running: Bool
    }

    var body: some View {
        let shown = self.shown
        let command = backend.state.hostRun?.list?.first { $0.name == name }
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "play.rectangle")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(shown?.tint ?? Ink.muted)
                    .frame(width: 32, height: 32)
                    .background(Circle().fill((shown?.tint ?? Ink.muted).opacity(0.14)))
                VStack(alignment: .leading, spacing: 3) {
                    Text(name).font(.system(size: 15, weight: .semibold))
                    Text(shown?.record?.run?.joined(separator: " ") ?? command?.line ?? "")
                        .font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.faint)
                        .lineLimit(1).truncationMode(.middle)
                        .textSelection(.enabled)
                }
                Spacer(minLength: 0)
                history
            }
            status(shown)
            if let run = shown?.window {
                WindowOutput(run: run, empty: empty(shown))
            } else {
                CommandLog(lines: HostRunLog.lines(text).suffix(2000), empty: empty(shown))
            }
            footer(shown, command: command)
            Text(note(shown, command: command))
                .font(.system(size: 11)).foregroundStyle(Ink.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 22)
        .frame(width: 620)
        .task { await runs.watch(active: true) }
        .task(id: Reading(id: shown?.record?.id, running: shown?.phase == .running)) {
            guard let record = shown?.record else { return }
            if textOf != record.id {
                text = ""
                textOf = record.id
            }
            while !Task.isCancelled {
                let fresh = Demo.active ? HostRuns.demoRuns.first { $0.record.id == record.id }?.log ?? ""
                    : await Task.detached(priority: .utility) { HostRuns.output(record) }.value
                if Task.isCancelled { return }
                if fresh != text { text = fresh }
                // законченная команда перечитана после своего конца, дальше вывод не меняется
                guard record.running, !Demo.active else { return }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// Прошлые запуски этой команды, пока их записи хранятся.
    @ViewBuilder private var history: some View {
        let past = runs.records.filter { $0.name == name }
        if past.count > 1 {
            Menu {
                ForEach(past) { record in
                    Button(HostRunShown(record).line(l)) { picked = record.id == past.first?.id ? nil : record.id }
                }
            } label: {
                Label(l.t("Прошлые запуски", "Past runs"), systemImage: "clock.arrow.circlepath")
            }
            .menuStyle(.button)
            .buttonStyle(ChipStyle(iconOnly: true))
            .menuIndicator(.hidden)
            .fixedSize()
            .help(l.t("Прошлые запуски", "Past runs"))
        }
    }

    private func status(_ shown: HostRunShown?) -> some View {
        HStack(spacing: 8) {
            if runs.waking.contains(name) {
                ProgressView().controlSize(.small)
                Text(l.t("Запускается исполнитель", "Starting the runner"))
            } else if let shown {
                if shown.phase == .running {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: shown.icon).font(.system(size: 12, weight: .bold))
                }
                TimelineView(.periodic(from: shown.start, by: shown.phase == .running ? 1 : 30)) { context in
                    let line = shown.line(l, now: context.date)
                    Text(line.prefix(1).uppercased() + line.dropFirst())
                }
                if let who = shown.who(workspace, l) { Text(who).foregroundStyle(Ink.muted).lineLimit(1) }
            } else {
                Text(l.t("За последние три дня не запускалась", "Not run in the last three days"))
            }
            Spacer(minLength: 0)
        }
        .font(.system(size: 13))
        .foregroundStyle(shown?.tint ?? Ink.muted)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 10).fill((shown?.tint ?? Ink.muted).opacity(0.12)))
    }

    /// Кому отдать конец вывода: вкладке, которая запустила команду, иначе агенту этого проекта.
    private func agent(_ shown: HostRunShown?, command: AppState.HostRun.Command?) -> TerminalTab? {
        let path = shown?.record?.cwd ?? command?.cwd
        if let id = shown?.record?.tab, let tab = workspace.tabs.first(where: { $0.id.uuidString.lowercased() == id }), workspace.takesPrompt(tab) {
            return tab
        }
        return path.flatMap { workspace.promptTarget(in: $0, state: backend.state) }
    }

    private func note(_ shown: HostRunShown?, command: AppState.HostRun.Command?) -> String {
        let kept = l.t("Вывод хранится три дня, сессии через proxy его не видят.", "The output is kept for three days, proxied sessions can't see it.")
        guard let tab = agent(shown, command: command) else {
            return kept + " " + l.t("Отдать его можно агенту, чья вкладка открыта в этом проекте.", "It can be given to an agent with a tab open in this project.")
        }
        return l.t("Конец лога встанет в строку ввода вкладки «\(tab.title)», отправишь его сам. ",
                   "The end of the log goes to the prompt of the tab \"\(tab.title)\", you send it yourself. ") + kept
    }

    private func empty(_ shown: HostRunShown?) -> String {
        guard let shown else { return l.t("Здесь будет вывод команды.", "The output of the command will be here.") }
        return shown.phase == .running ? "" : l.t("Команда ничего не вывела.", "The command printed nothing.")
    }

    /// Вывод команды, которую запустило окно, пока записи исполнителя нет.
    private struct WindowOutput: View {
        @ObservedObject var run: CommandRun
        let empty: String

        var body: some View { CommandLog(lines: run.lines.suffix(2000), empty: empty) }
    }

    private func footer(_ shown: HostRunShown?, command: AppState.HostRun.Command?) -> some View {
        HStack(spacing: 10) {
            let tab = agent(shown, command: command)
            let output = shown?.window?.output ?? text
            Button(l.t("Отдать конец лога агенту", "Give the end of the log to the agent")) {
                guard let tab, let shown, let excerpt = HostRunLog.excerpt(output, title: title(shown)) else { return }
                dismiss()
                workspace.paste(excerpt, into: tab, ui: ui)
            }
            .buttonStyle(PillStyle())
            .disabled(tab == nil || output.isEmpty)
            Button(copied ? l.t("Скопировано", "Copied") : l.t("Скопировать", "Copy")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(HostRunLog.lines(output).joined(separator: "\n"), forType: .string)
                copied = true
            }
            .buttonStyle(.link).font(.system(size: 12))
            .disabled(output.isEmpty)
            Spacer()
            if let shown, shown.phase == .running {
                Button(role: .destructive) { runs.stop(shown, backend: backend) } label: { Text(l.t("Остановить", "Stop")).foregroundStyle(Ink.red) }
                    .buttonStyle(PillStyle())
            } else if command != nil {
                // без клавиши по умолчанию: команду вне песочницы запускает только клик
                Button(shown == nil ? l.t("Запустить", "Run") : l.t("Запустить снова", "Run again")) {
                    picked = nil
                    copied = false
                    runs.start(name, backend: backend)
                }
                .buttonStyle(PillStyle())
                .disabled(runs.waking.contains(name))
            }
            Button(l.t("Закрыть", "Close")) { dismiss() }
                .buttonStyle(PillStyle(prominent: true))
                .keyboardShortcut(.cancelAction)
        }
    }

    /// Первая строка того, что уходит агенту: какая команда и чем кончилась.
    private func title(_ shown: HostRunShown) -> String {
        let state: String
        switch shown.phase {
        case .running: state = l.t("еще идет", "still running")
        case .passed: state = l.t("прошла", "passed")
        case .failed: state = l.t("не прошла, код \(shown.code ?? 1)", "failed, exit code \(shown.code ?? 1)")
        case .stopped: state = l.t("остановлена", "stopped")
        case .lost: state = l.t("прервана", "cut off")
        }
        return l.t("Конец вывода host-run \(name), \(state):", "The end of the output of host-run \(name), \(state):")
    }
}
