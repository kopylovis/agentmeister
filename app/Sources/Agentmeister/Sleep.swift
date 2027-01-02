import AppKit
import SwiftUI

/// Сон вкладок: агент, с которым давно ничего не делают, останавливается и отдает память, а вкладка стоит на месте с
/// последним экраном. Enter или щелчок продолжает ту же сессию. Сон ничего не должен стоить человеку, поэтому вкладка
/// засыпает, только если точно известно, что терять в ней нечего.
enum SleepPrefs {
    static let key = "sleep.idleHours"
    /// 0: сама вкладка не засыпает никогда.
    static let hours = [0, 2, 8]

    static var after: TimeInterval? {
        let hours = UserDefaults.standard.integer(forKey: key)
        return hours > 0 ? Double(hours) * 3600 : nil
    }

    static func title(_ hours: Int, _ l: L) -> String {
        hours == 0 ? l.t("Никогда", "Never") : l.count(hours, "час", "часа", "часов", "hour", "hours")
    }
}

/// Почему вкладку сейчас не усыпить.
enum SleepHold: Equatable {
    /// Агент отвечает, или в сессии что-то идет.
    case work(RunningWork)
    case question
    /// Ход оборвался. resumes: Claude Code ждет сброса лимита и продолжит сам, если его не остановить.
    case cut(resumes: Bool)
    /// Агент не сказал, что свободен: еще запускается, или ход кончился, а в фоне что-то идет (shell).
    case unknown
    /// В строке ввода есть текст, или ее не видно на экране.
    case draft
    case restart
    /// Продолжить будет нечего: ответа еще нет, или сессия открыта с -i и не сохраняется.
    case unsaved

    /// empty: пуста ли строка ввода, nil, если ее не узнать.
    static func check(work: RunningWork, question: Bool, idle: Bool, restart: Bool, editing: Bool, empty: Bool?, saved: () -> Bool) -> SleepHold? {
        if !work.isEmpty { return .work(work) }
        if restart { return .restart }
        if question { return .question }
        if !idle { return .unknown }
        if editing || empty != true { return .draft }
        return saved() ? nil : .unsaved
    }

    func text(_ l: L) -> String {
        switch self {
        case .work(let work): work.text(l)
        case .question: l.t("агент ждет ответа на вопрос", "the agent is waiting for an answer")
        case .cut(resumes: true): l.t("агент ждет сброса лимита, чтобы продолжить самому", "the agent is waiting for the limit to reset to continue by itself")
        case .cut: l.t("ход оборвался, сначала повтори запрос или закрой сообщение", "the turn was cut off, retry it or close the notice first")
        case .unknown: l.t("агент еще занят или не запустился", "the agent is still busy or starting")
        case .draft: l.t("в строке ввода есть текст, или ее не видно", "the prompt has text or isn't on the screen")
        case .restart: l.t("вкладка перезапускается", "the tab is restarting")
        case .unsaved: l.t("сессию потом не продолжить: ответа еще нет или она открыта с -i",
                           "the session couldn't be resumed: no answer yet, or it was started with -i")
        }
    }
}

extension TerminalTab {
    /// Агент, чью сессию можно остановить и продолжить. Antigravity продолжает не сессию вкладки, а начинает новую.
    var canSleep: Bool {
        running && !asleep && !closed && spec.utility == nil && !spec.terminal && [.claude, .codex, .ori].contains(spec.agent)
    }

    /// Что мешает усыпить вкладку. Работу называет только RunningWork: все, что приложение умеет считать работой, держит
    /// вкладку и здесь.
    var sleepHold: SleepHold? {
        guard canSleep else { return .unknown }
        if let failure, failure.resumes() || cutOff != nil { return .cut(resumes: failure.resumes()) }
        let codex = spec.agent == .codex
        let screen = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1))
        let lines = screen?.rows.map(\.text) ?? []
        var work = RunningWork(self)
        // команды, которые Codex оставил в фоне, видны только строкой под полем ввода
        if codex, let line = lines.last(where: { $0.contains("background terminal") }) {
            work.commands.append(line.trimmingCharacters(in: .whitespaces))
        }
        return SleepHold.check(
            work: work,
            question: status == "waiting" || oriWait != nil || codex && CodexInteraction.read(lines) != nil,
            // shell: ход кончился, а фоновая команда идет. У Codex статуса может еще не быть, о работе говорит его экран
            idle: codex ? status == nil || idle : status == "idle",
            restart: restartPending,
            editing: inputBusy || InputEditorWindow.isOpen(self),
            empty: codex ? screen.flatMap { PromptMouseLine($0, agent: .codex, tokens: true) }.map { $0.length == 0 } : screen.map(Self.promptEmpty),
            saved: { [self] in
                guard let sid = sessionId else { return false }
                // переписки Ori у нас нет: ответ был, если он пришел при нас или за него уже что-то списали
                return spec.agent == .ori ? oriLastReply != nil || (oriSession?.cost ?? 0) > 0 : answered(sid, codex)
            })
    }

    /// «Спит с 14:05», для подсказки и карточки еще и «, освободилось 612 МБ».
    func sleepText(_ l: L, short: Bool = false) -> String? {
        guard let sleeping else { return nil }
        let today = Calendar.current.isDateInToday(sleeping)
        let at = sleeping.formatted((today ? Date.FormatStyle.dateTime : .dateTime.day().month(.abbreviated)).hour().minute().locale(l.locale))
        return l.t("Спит с \(at)", "Asleep since \(at)") + (freed > 0 && !short ? l.t(", освободилось ", ", freed ") + l.bytes(freed) : "")
    }
}

extension Workspace {
    /// Усыпить вкладки, которыми не пользовались дольше настройки. Зовется раз в секунду, смотрит раз в полминуты.
    /// here: человек сейчас работает в окне, и вкладка перед ним занята, даже если он в ней только читает.
    func sleepIdle(now: Date = Date(), after: TimeInterval? = SleepPrefs.after, here: Bool? = nil) {
        guard !Demo.active, now.timeIntervalSince(sleepCheckedAt) >= 30 else { return }
        sleepCheckedAt = now
        if here ?? Self.personHere { current?.lastUsed = now }
        for tab in tabs where tab.canSleep {
            // отсчет идет от конца работы, а не от запроса
            guard RunningWork(tab).isEmpty, tab.status != "waiting" else {
                tab.lastUsed = now
                continue
            }
            // к Remote Control подключаются, чтобы писать агенту не от Mac: спящую вкладку оттуда не разбудить. А «Не спать»
            // обещает, что Mac не уснет, пока идет сессия
            guard let after, now.timeIntervalSince(tab.lastUsed) >= after, !tab.remoteConnected, !tab.spec.awake,
                  tab.sleepHold == nil else { continue }
            tab.sleep()
        }
    }

    /// Спящая вкладка этой сессии. Открывать сессию заново не нужно: вкладка просыпается такой, какой заснула.
    func sleeping(session: String?) -> TerminalTab? {
        session.flatMap { sid in tabs.first { $0.asleep && $0.sessionId == sid } }
    }

    private static var personHere: Bool {
        guard NSApp.isActive, !RemoteMacMode.shared.active, let any = CGEventType(rawValue: ~0) else { return false }
        return CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: any) < 60
    }

    /// Общее состояние сессий проекта: ждущая важнее работающей, а если все вкладки спят, проект тоже спит.
    static func summary(_ tabs: [TerminalTab], _ others: [AppState.Live]) -> String? {
        SessionDot.summary(tabs.map(\.shownStatus) + others.map(\.status))
            ?? (others.isEmpty && !tabs.isEmpty && tabs.allSatisfy(\.asleep) ? "asleep" : nil)
    }
}

/// Спящая вкладка Claude Code для agentmeister ps (claude_live.asleep). Другие агенты туда не попадают и когда идут.
struct AsleepTab: Codable, Equatable {
    let tab: String
    let session: String
    let title: String
    let cwd: String
    /// Секунды с 1970 года.
    let since: Double

    @MainActor init?(_ tab: TerminalTab) {
        guard let since = tab.sleeping, let session = tab.sessionId, tab.spec.agent == .claude else { return nil }
        self.tab = tab.id.uuidString.lowercased()
        self.session = session
        title = TerminalTab.splitTitle(tab.title).name
        cwd = tab.spec.projectPath
        self.since = since.timeIntervalSince1970
    }

    private struct File: Encodable {
        /// Приложение, которому эти вкладки принадлежат: после сбоя файл остается, а вкладок уже нет.
        let app: Int32
        let tabs: [AsleepTab]
    }

    static func write(_ tabs: [AsleepTab], to url: URL) {
        let fm = FileManager.default
        guard !tabs.isEmpty else {
            try? fm.removeItem(at: url)
            return
        }
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(File(app: getpid(), tabs: tabs)), (try? data.write(to: url, options: .atomic)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Спящая вкладка: последний экран приглушен, внизу карточка с тем, как продолжить. Щелчок по терминалу ловит
/// AppTerminalView.mouseUp, поэтому приглушение нажатия пропускает, и текст на экране можно выделить.
struct SleepOverlay: View {
    @Environment(\.appLang) private var lang
    @Environment(\.colorScheme) private var scheme
    @ObservedObject var tab: TerminalTab

    var body: some View {
        if tab.asleep {
            let l = L(lang)
            let colors = TerminalThemes.resolve(TerminalPrefs.colors, windowDark: scheme == .dark)
            ZStack(alignment: .bottom) {
                Rectangle().fill(Color(nsColor: colors.background).opacity(0.5)).allowsHitTesting(false)
                HStack(spacing: 14) {
                    Image(systemName: "moon.fill").font(.system(size: 16)).foregroundStyle(Ink.asleep)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(tab.waking ? l.t("Просыпается…", "Waking up…") : tab.sleepText(l) ?? "")
                            .font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.strong)
                        Text(l.t("Enter или щелчок по терминалу продолжит сессию. После долгого сна первый запрос заново читает контекст.",
                                 "Enter or a click in the terminal resumes the session. After a long sleep the first request reads the context again."))
                            .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                    }
                    .frame(maxWidth: 400, alignment: .leading)
                    PillButton(title: l.wake, prominent: true, small: true, busy: tab.waking) { tab.wake() }
                        .fixedSize()
                }
                .padding(.leading, 18)
                .padding(.trailing, 14)
                .padding(.vertical, 12)
                .glassEffect(.regular, in: .rect(cornerRadius: 18))
                .padding(.horizontal, 24)
                .padding(.bottom, 24)
            }
            .transition(.opacity)
        }
    }
}

/// Подсказка вкладки: к ее строкам добавляется память агента и всего, что он запустил, а у спящей сколько освободилось.
/// Память считается, только пока вкладка под курсором.
struct TabHelp: ViewModifier {
    @ObservedObject var tab: TerminalTab
    let lines: [String]
    let hover: Bool
    let l: L
    @State private var memory = 0

    func body(content: Content) -> some View {
        content
            .help((lines + [tab.sleepText(l) ?? (tab.running && memory > 0 ? l.t("Память процессов: ", "Process memory: ") + l.bytes(memory) : nil)]
                    .compactMap(\.self)).joined(separator: "\n"))
            .task(id: hover) {
                while hover, !Demo.active, !Task.isCancelled {
                    let pid = tab.running ? tab.shellPid : 0
                    memory = await Task.detached(priority: .utility) { ProcessTree.memory(of: pid) }.value
                    try? await Task.sleep(for: .seconds(5))
                }
            }
    }
}

/// «Усыпить» в меню вкладки. Пока нельзя, пункт серый и говорит почему.
struct SleepMenuItem: View {
    @ObservedObject var tab: TerminalTab
    let l: L

    var body: some View {
        if tab.asleep {
            Button(l.wake) { tab.wake() }
        } else if tab.canSleep {
            let hold = tab.sleepHold
            Button { tab.askSleep() } label: {
                Text(l.putToSleep)
                Text(hold?.text(l) ?? l.t("освободить память, вкладка останется", "free its memory and keep the tab"))
            }
            .disabled(hold != nil)
        }
    }
}
