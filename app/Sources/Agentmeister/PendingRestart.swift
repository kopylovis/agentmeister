import AppKit
import Foundation

/// Перезапуск вкладки с обновлением Claude Code. Обновление качается в общей очереди (AgentUpdateRunner), а агент
/// тем временем работает дальше. Когда новая версия стоит, вкладка перезапускается, как только агент свободен.
struct PendingRestart: Equatable {
    enum Phase: Equatable {
        case downloading
        /// Обновление закончилось, ждем агента.
        case ready
    }

    /// Почему вкладку пока не перезапустить: ответ прервался бы, вопрос пропал бы, workflow остановился бы, набранный
    /// текст стерся бы.
    enum Hold: Equatable { case answering, question, workflow, draft }

    let at = Date()
    var phase: Phase = .downloading
    var hold: Hold?
    /// Обновление поставила в очередь эта вкладка: отменяя перезапуск, она останавливает и его.
    var owns = false

    static func hold(running: Bool, busy: Bool, status: String?, workflow: Bool = false, promptEmpty: Bool) -> Hold? {
        guard running else { return nil }
        if busy { return .answering }
        if status == "waiting" { return .question }
        if workflow { return .workflow }
        return promptEmpty ? nil : .draft
    }
}

extension TerminalTab {
    /// Обновить Claude Code и перезапустить ту же сессию. Обновление идет маршрутом вкладки, если в настройках не
    /// выбран свой маршрут обновлений. Повторный ⌘R, пока вкладка уже ждет, ничего не делает.
    func restartWithUpdate(runner: AgentUpdateRunner = .shared) {
        guard spec.agent == .claude, spec.utility == nil else { return restart() }
        guard pendingRestart == nil else { return }
        updateFailed = nil
        let own: BrowserRoute = spec.direct ? .direct : BrowserRoute(via: spec.subscription)
        pendingRestart = PendingRestart(owns: runner.state(.claude)?.active != true)
        runner.wait(.claude, id: id) { [weak self] state in self?.updateFinished(state, runner: runner) }
        runner.enqueue(.claude, route: BrowserRoute.updates(Backend.main?.state.proxy, tab: own))
    }

    /// Перезапуск ничего не прервет: главный агент свободен, и workflow не идет.
    var free: Bool { status == "idle" && !flowing }

    /// Перезапустить, как только агент свободен. Занятая вкладка ждет с тем же баннером, что после обновления.
    func restartOnceFree() {
        guard !closed, pendingRestart == nil else { return }
        pendingRestart = PendingRestart(phase: .ready)
        restartWhenFree()
    }

    /// Передумали: сессия работает дальше на прежней версии. Скачивание, которого ждет еще кто-то, не трогаем.
    func cancelRestart(runner: AgentUpdateRunner = .shared) {
        guard let pending = pendingRestart else { return }
        pendingRestart = nil
        runner.stopWaiting(id)
        if pending.owns, pending.phase == .downloading, !runner.awaited(.claude) { runner.cancel(.claude) }
    }

    /// Не ждать, пока агент освободится.
    func restartNow() {
        guard pendingRestart != nil else { return }
        pendingRestart = nil
        restart()
    }

    private func updateFinished(_ state: AgentUpdateRunner.State, runner: AgentUpdateRunner) {
        guard pendingRestart != nil else { return }
        switch state {
        case .stopped, .queued, .running:
            // обновление остановили в карточке или листе: значит, и перезапуск ради него не нужен
            pendingRestart = nil
            return
        case .failed(let last):
            let report = runner.reports[.claude]
            reportUpdateFailure(code: report?.code ?? 1, log: report?.output ?? last)
        case .done:
            break
        }
        pendingRestart?.phase = .ready
        restartWhenFree()
    }

    /// Раз в полсекунды смотреть, свободен ли агент, и перезапустить вкладку, как только да.
    private func restartWhenFree() {
        Task { @MainActor [weak self] in
            while let self, self.pendingRestart?.phase == .ready {
                let hold = self.restartHold
                guard hold != nil else {
                    self.pendingRestart = nil
                    self.restart()
                    return
                }
                if self.pendingRestart?.hold != hold { self.pendingRestart?.hold = hold }
                try? await Task.sleep(for: .milliseconds(500))
            }
        }
    }

    private var restartHold: PendingRestart.Hold? {
        // черновик узнаем по строке ввода Claude Code, у других агентов она выглядит иначе
        let empty = spec.agent != .claude || view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1)).map(Self.promptEmpty) ?? true
        return PendingRestart.hold(running: running, busy: AppDelegate.isBusy(self), status: status, workflow: flowing, promptEmpty: empty)
    }

    /// Новая версия не встала. Сессия работает на прежней, ее номер показываем в баннере.
    private func reportUpdateFailure(code: Int32, log: String) {
        let at = Date()
        updateFailed = UpdateFailure(at: at, code: code, version: nil, log: log)
        Task.detached(priority: .utility) {
            let version = Self.shell("claude --version").1.split(whereSeparator: \.isWhitespace)
                .map(String.init).first { $0.first?.isNumber == true }
            await MainActor.run {
                if self.updateFailed?.at == at { self.updateFailed = UpdateFailure(at: at, code: code, version: version, log: log) }
            }
        }
    }
}
