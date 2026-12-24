import SwiftUI

/// Чего сессия Claude Code ждет после хода: фоновой работы и своих расписаний. Ход закончен, вкладка свободна, но агент
/// проснется сам. Запись делает хук Stop (session_signals.py), она такая же недоверенная, как и обрыв: только показ.
extension SessionSignals {
    struct Waits: Equatable {
        struct Task: Equatable {
            /// Виды background_tasks. Неизвестные зовутся задачами.
            enum Kind: String { case shell, subagent, teammate, workflow, monitor, task }
            var kind: Kind
            var name = ""
        }

        struct Wakeup: Equatable {
            /// Запрос, с которым агент проснется.
            var name = ""
            /// Ближайший запуск.
            var next: Date
            /// Повторяющийся Claude Code сдвигает на случайное время, поэтому "около".
            var recurring = false
        }

        var at: Date
        var tasks: [Task] = []
        /// По времени, ближайшее первым.
        var wakeups: [Wakeup] = []
    }

    /// Разовый запуск, чье время прошло, ждем еще столько: Claude Code мог быть занят.
    static let lateWakeup: TimeInterval = 300

    static func waits(_ value: Any?, now: Date) -> Waits? {
        guard let o = value as? [String: Any], let at = time(o["at"]), at <= now.addingTimeInterval(60) else { return nil }
        func rows(_ key: String) -> [[String: Any]] { (o[key] as? [Any] ?? []).prefix(50).compactMap { $0 as? [String: Any] } }
        var out = Waits(at: at)
        out.tasks = rows("tasks").compactMap { t in
            (t["type"] as? String).flatMap(Waits.Task.Kind.init(rawValue:)).map { .init(kind: $0, name: clean(t["name"] as? String ?? "", 80)) }
        }
        out.wakeups = rows("crons").compactMap { c in
            let recurring = c["recurring"] as? Bool ?? true
            let from = recurring ? now : now.addingTimeInterval(-lateWakeup), to = at.addingTimeInterval(367 * 86400)
            let times = (c["times"] as? [Any] ?? []).prefix(10).compactMap(time)
            return times.filter { $0 > from && $0 < to }.min().map { .init(name: clean(c["name"] as? String ?? "", 80), next: $0, recurring: recurring) }
        }.sorted { $0.next < $1.next }
        return out.tasks.isEmpty && out.wakeups.isEmpty ? nil : out
    }
}

extension SessionSignals.Waits.Task {
    /// Агенты, команды и workflow есть в ряду подзадач и без записи, их ведет Workspace.trackSubtasks.
    var elsewhere: Bool { [.shell, .subagent, .workflow].contains(kind) }

    func title(_ l: L) -> String {
        if !name.isEmpty { return name }
        switch kind {
        case .shell: return l.t("команда", "command")
        case .subagent, .teammate: return l.t("агент", "agent")
        case .workflow: return "workflow"
        case .monitor: return l.t("наблюдение", "monitor")
        case .task: return l.t("задача", "task")
        }
    }
}

extension SessionSignals.Waits.Wakeup {
    /// "в 14:30" или "около 14:30".
    func when(_ l: L, now: Date = Date()) -> String {
        (recurring ? l.t("около ", "about ") : l.t("в ", "at ")) + SessionSignals.clock(next, l, now: now)
    }

    /// Для вопроса: "в 14:30 (проверить сборку)".
    func phrase(_ l: L, now: Date = Date()) -> String {
        when(l, now: now) + (name.isEmpty ? "" : " (" + (name.count > 26 ? String(name.prefix(25)) + "…" : name) + ")")
    }

    /// Для чипа: "проснется в 14:30: проверить сборку".
    func title(_ l: L, now: Date = Date()) -> String {
        l.t("проснется ", "wakes up ") + when(l, now: now) + (name.isEmpty ? "" : ": " + name)
    }
}

extension SessionSignals.Waits {
    /// "ждет 1 команду и 2 агентов, проснется в 14:30": те же слова, что у agentmeister ps и в уведомлении.
    func words(_ l: L, now: Date = Date()) -> String {
        var groups: [(kind: Task.Kind, n: Int)] = [], parts: [String] = []
        for task in tasks {
            let kind = task.kind == .teammate ? .subagent : task.kind
            if let i = groups.firstIndex(where: { $0.kind == kind }) { groups[i].n += 1 } else { groups.append((kind, 1)) }
        }
        let names = groups.map { kind, n in
            switch kind {
            case .shell: l.count(n, "команду", "команды", "команд", "command", "commands")
            case .subagent, .teammate: l.count(n, "агента", "агентов", "агентов", "agent", "agents")
            case .workflow: l.count(n, "workflow", "workflow", "workflow", "workflow", "workflows")
            case .monitor: l.count(n, "наблюдение", "наблюдения", "наблюдений", "monitor", "monitors")
            case .task: l.count(n, "задачу", "задачи", "задач", "task", "tasks")
            }
        }
        if let last = names.last {
            let first = names.dropLast().joined(separator: ", ")
            parts.append(l.t("ждет ", "waits for ") + (first.isEmpty ? last : first + l.t(" и ", " and ") + last))
        }
        if let next = wakeups.first { parts.append(l.t("проснется ", "wakes up ") + next.when(l, now: now)) }
        return parts.joined(separator: ", ")
    }
}

extension TerminalTab {
    /// Ход закончен, но сессия проснется сама. Пока агент занят или ждет ответа, важнее это.
    var pendingWaits: SessionSignals.Waits? { running && idle && cutOff == nil ? waits : nil }
}

/// Часы вместо точки свободного агента: он еще ждет фоновую работу или проснется по расписанию.
struct WaitsClock: View {
    var size: CGFloat = 11
    @Environment(\.appLang) private var lang

    var body: some View {
        Image(systemName: "clock").font(.system(size: size, weight: .medium)).foregroundStyle(Ink.teal)
            .accessibilityLabel(L(lang).t("проснется сам", "will wake up by itself"))
    }
}

/// Расписание или фоновая задача сессии в ряду подзадач. Нажимать нечего: ими управляет сам агент.
struct WaitChip: View {
    let icon: String
    let text: String
    let help: String

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 10, weight: .medium)).foregroundStyle(Ink.teal).frame(width: 12)
            Text(text).lineLimit(1).truncationMode(.tail).foregroundStyle(Ink.text2)
        }
        .font(.system(size: 12))
        .padding(.horizontal, 10)
        .frame(maxWidth: 320, minHeight: 26, maxHeight: 26)
        .contentShape(Capsule())
        .help(help)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(text)
    }

    init(_ wakeup: SessionSignals.Waits.Wakeup, _ l: L) {
        icon = "clock"
        text = wakeup.title(l)
        help = (wakeup.recurring ? l.t("Сессия просыпается сама по расписанию.", "The session wakes up by itself on a schedule.")
                                 : l.t("Сессия проснется сама.", "The session will wake up by itself.")) + (wakeup.name.isEmpty ? "" : "\n" + wakeup.name)
    }

    init(_ task: SessionSignals.Waits.Task, _ l: L) {
        icon = task.kind == .monitor ? "eye" : "hourglass"
        text = task.title(l)
        help = l.t("Сессия ждет этого в фоне и продолжит сама.", "The session waits for this in the background and goes on by itself.")
    }
}
