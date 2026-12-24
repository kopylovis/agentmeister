import AppKit
import SwiftUI

/// Баннер над терминалом вкладки, как в макете Errors.dc.html: цветная плашка, круглый значок, заголовок,
/// пояснение и кнопки. Показывает первое, что сейчас мешает вкладке.
struct TabAlert: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @ObservedObject var tab: TerminalTab
    @ObservedObject private var updates = AgentUpdateRunner.shared
    @State private var busy = false

    var l: L { L(backend.state.lang) }

    enum Tone { case red, amber, teal }

    typealias Action = (String, () -> Void)

    struct Item {
        let id: String
        let tone: Tone
        let icon: String
        let title: String
        let body: String
        let primary: Action?
        let secondary: Action?
        var onDismiss: (() -> Void)? = nil
    }

    private var agentName: String { tab.spec.agent.name }

    private var item: Item? {
        let proxy = backend.state.proxy
        var items: [Item] = []
        if let failed = tab.commandFailed {
            let why = failed.text.isEmpty ? "" : DoctorPane.tail(failed.text, lines: 2)
            let id = "command-\(failed.at.timeIntervalSince1970)"
            switch failed.kind {
            case .forget:
                items.append(Item(id: id, tone: .red, icon: "exclamationmark.triangle",
                                  title: l.t("Сессия не удалена", "The session was not deleted"),
                                  body: l.t("Переписка осталась на диске. ", "The transcript is still on disk. ") + why,
                                  primary: (l.t("Удалить еще раз", "Delete again"), { tab.forget(note: l.forgetting) }),
                                  secondary: (l.t("Продолжить сессию", "Resume the session"), { tab.restart() })))
            case .slim:
                items.append(Item(id: id, tone: .amber, icon: "exclamationmark.triangle",
                                  title: l.t("Сессия не сжалась", "The session was not slimmed"),
                                  body: l.t("Она открыта как была. ", "It is open as it was. ") + why,
                                  primary: (l.t("Сжать еще раз", "Slim again"), { tab.askSlim() }), secondary: nil))
            }
        }
        if !tab.running, let code = tab.exitCode, code != 0, tab.spec.utility == nil {
            items.append(Item(id: "exit-\(code)-\(tab.startedAt.timeIntervalSince1970)", tone: .red, icon: "exclamationmark.triangle",
                              title: l.t("\(agentName) завершился с кодом \(code)", "\(agentName) exited with code \(code)"),
                              body: tab.spec.agent == .agy
                                  ? l.t("Перезапуск откроет новую сессию Antigravity с тем же маршрутом.",
                                        "Restart opens a new Antigravity session with the same route.")
                                  : tab.spec.agent == .codex && tab.sessionId == nil
                                  ? l.t("Тред Codex еще не сохранился. Перезапуск откроет новую сессию Codex с тем же маршрутом.",
                                        "The Codex thread wasn't saved yet. Restart opens a new Codex session with the same route.")
                                  : tab.spec.agent == .codex
                                  ? l.t("Тред Codex сохранен. Перезапуск продолжит его с тем же маршрутом.",
                                        "The Codex thread is saved. Restart continues it with the same route.")
                                  : l.t("Переписка сохранена. Перезапуск откроет ту же сессию с тем же маршрутом.",
                                        "The conversation is saved. Restart opens the same session with the same route."),
                              primary: (l.restart, { tab.restart() }),
                              secondary: tab.sessionId != nil && tab.spec.agent == .claude
                                  ? (l.t("Сжать и перезапустить", "Slim and restart"), { tab.slim(note: l.slimming) }) : nil))
        }
        // mihomo останавливается с последней сессией через proxy и поднимается лаунчером новой вкладки:
        // первые 20 секунд вкладки он может еще стартовать, это не поломка
        if tab.running, tab.spec.proxied, proxy?.configured == true, backend.proxyDown,
           Date().timeIntervalSince(tab.startedAt) > 20 {
            items.append(Item(id: "mihomo", tone: .red, icon: "exclamationmark.triangle",
                              title: l.t("mihomo не отвечает, сессия без сети", "mihomo is not responding, the session has no network"),
                              body: l.t("Песочница не пустит агента в сеть мимо proxy. Агент ждет, его ход не потерян.",
                                        "The sandbox keeps the agent off the network without the proxy. The agent is waiting, its turn is not lost."),
                              primary: (l.t("Перезапустить mihomo", "Restart mihomo"), { perform(["proxy", "restart"]) }),
                              secondary: tab.spec.utility == nil ? (l.t("Продолжить напрямую", "Continue without proxy"), { tab.askDirect() }) : nil))
        }
        if let pending = tab.pendingRestart { items.append(restartItem(pending)) }
        if let failed = tab.updateFailed {
            items.append(Item(id: "update-\(failed.at.timeIntervalSince1970)", tone: .red, icon: "exclamationmark.triangle",
                              title: l.t("Обновление Claude Code не прошло", "Claude Code update failed"),
                              body: failed.version.map { v in
                                  l.t("Новая версия не скачалась. Сессия открыта на \(v), работать можно.",
                                      "The new version didn't download. The session is open on \(v) and usable.")
                              } ?? l.t("Новая версия не скачалась. Сессия открыта, работать можно.",
                                       "The new version didn't download. The session is open and usable."),
                              primary: (l.t("Повторить", "Retry"), {
                                  tab.updateFailed = nil
                                  tab.askRestart()
                              }),
                              secondary: (l.t("Журнал", "Log"), { showUpdateLog(failed) })))
        }
        // proxy закрыт: причина ошибки сервера в нем, о нем баннер ниже
        if tab.cutOff?.kind != .server || proxy?.isBlocked(tab.spec.subscription) != true || !tab.spec.proxied,
           let cut = tab.failureItem(l, ui: ui) { items.append(cut) }
        if tab.spec.agent == .codex, tab.spec.utility == nil, backend.state.signedIn?["codex"] == false {
            items.append(Item(id: "codex-signin", tone: .amber, icon: "key",
                              title: l.t("Codex просит войти снова", "Codex wants you to sign in again"),
                              body: l.t("Вход в ChatGPT истек. Вход откроется через тот же proxy, сессия продолжится после него.",
                                        "The ChatGPT sign-in expired. Sign-in opens through the same proxy, the session continues afterwards."),
                              primary: (l.t("Войти", "Sign in"), { ui.signingIn = .codex }),
                              secondary: nil))
        }
        if tab.spec.proxied, tab.spec.utility == nil, let h = backend.state.hostRun, h.isStarting {
            items.append(Item(id: "hostrun-starting", tone: .teal, icon: "hourglass",
                              title: l.t("host-run запускается", "host-run is starting"),
                              body: l.t("Сессия только что подняла исполнитель. Команды вне песочницы пойдут через пару секунд.",
                                        "The session has just started the runner. Commands outside the sandbox will work in a couple of seconds."),
                              primary: nil, secondary: nil))
        } else if tab.spec.proxied, tab.spec.utility == nil, let h = backend.state.hostRun, !h.running {
            items.append(Item(id: "hostrun", tone: .amber, icon: "stop.circle",
                              title: l.t("Исполнитель host-run не запущен", "The host-run runner is not running"),
                              body: l.t("Команды вне песочницы не пройдут, пока он не запущен.", "Commands outside the sandbox will fail until it runs."),
                              primary: (l.t("Запустить", "Start"), { startHostRun() }),
                              secondary: h.log.map { log in (l.t("Журнал", "Log"), { NSWorkspace.shared.open(URL(fileURLWithPath: log)) }) }))
        }
        if tab.spec.proxied, tab.spec.utility == nil || tab.spec.terminal, backend.state.proxy?.isBlocked(tab.spec.subscription) == true {
            let who = tab.spec.subscription ?? l.t("очередь подписок", "the subscription order")
            items.append(Item(id: "blocked-\(who)", tone: .amber, icon: "lock",
                              title: l.t("Proxy закрыт: \(who)", "Proxy closed: \(who)"),
                              body: l.t("Сервер вывел бы не в ту страну, а живого сервера нужной страны в подписке нет. Запросы отклоняются, пока такой сервер не появится, сторож проверяет раз в 5 минут.",
                                        "A server would exit in the wrong country and the subscription has no live server in the right one. Requests are refused until one shows up; the watcher checks every 5 minutes."),
                              primary: (l.t("Подробнее", "Details"), { proxyReport() }),
                              secondary: nil))
        }
        // exit в app-state это выход каскада: вкладку со своей подпиской его смена не касается
        if tab.spec.proxied, tab.spec.subscription == nil, let change = backend.exitChange {
            items.append(Item(id: "exit-\(change.from)-\(change.to)", tone: .teal, icon: "info.circle",
                              title: l.t("Выход сменился с \(change.from) на \(change.to)", "Exit switched from \(change.from) to \(change.to)"),
                              body: l.t("Сервер \(change.from) перестал отвечать, mihomo переключился на следующий из подписки. Сессии работают дальше.",
                                        "The \(change.from) server stopped answering, mihomo moved to the next one in the subscription. Sessions keep working."),
                              primary: (l.t("Подробнее", "Details"), { proxyReport() }),
                              secondary: (l.t("Скрыть", "Dismiss"), { backend.exitChange = nil })))
        }
        if let file = tab.downloadedImage {
            let dismiss = {
                if tab.downloadedImage == file { tab.downloadedImage = nil }
            }
            items.append(Item(id: "download-" + file.path, tone: .teal, icon: "arrow.down.circle",
                              title: l.t("Копия сохранена в Загрузках", "Saved to Downloads"),
                              body: file.lastPathComponent, primary: (l.t("Показать в Finder", "Show in Finder"), {
                                  dismiss()
                                  NSWorkspace.shared.activateFileViewerSelecting([file])
                              }), secondary: nil, onDismiss: dismiss))
        }
        if let todo = tab.spec.todo, tab.running, tab.todoTurn == .asked {
            items.append(Item(id: tab.todoAlert, tone: .teal, icon: "checklist",
                              title: l.t("Задача из бэклога сделана?", "Is the backlog task done?"), body: todo.text,
                              primary: (l.t("Отметить сделанной", "Mark done"), {
                                  Task { await Backlog.shared.markDone(todo.text, in: todo.project, backend: backend, workspace: workspace) }
                              }),
                              // спросим снова после следующего хода, а крестик убирает вопрос совсем
                              secondary: (l.t("Еще нет", "Not yet"), { tab.todoTurn = .none })))
        }
        return items.first { !tab.dismissedAlerts.contains($0.id) }
    }

    var body: some View {
        if let item {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: item.icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(color(item.tone))
                    .frame(width: 28, height: 28)
                    .background(Circle().fill(color(item.tone).opacity(0.2)))
                VStack(alignment: .leading, spacing: 4) {
                    Text(item.title).fontWeight(.semibold).foregroundStyle(color(item.tone))
                    Text(item.body).font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(3)
                    HStack(spacing: 6) {
                        if let primary = item.primary {
                            Button(primary.0, action: primary.1).buttonStyle(PillStyle(prominent: true, small: true)).disabled(busy)
                        }
                        if let secondary = item.secondary {
                            Button(secondary.0, action: secondary.1).buttonStyle(PillStyle(small: true))
                        }
                    }
                    .padding(.top, 6)
                }
                Spacer(minLength: 0)
                Button {
                    if let onDismiss = item.onDismiss {
                        onDismiss()
                    } else {
                        tab.dismissedAlerts.insert(item.id)
                    }
                } label: {
                    Image(systemName: "xmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.muted)
                        .frame(width: 20, height: 20)
                }
                .buttonStyle(.hoverCircle())
                .help(l.t("Скрыть", "Dismiss"))
                .accessibilityLabel(l.t("Скрыть", "Dismiss"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 16).fill(color(item.tone).opacity(0.12)))
            .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(color(item.tone).opacity(0.35)))
            .accessibilityElement(children: .contain)
            .accessibilityAddTraits(.isStaticText)
        }
    }

    /// Перезапуск ждет обновления или агента: видно ход, можно не ждать или отменить.
    private func restartItem(_ pending: PendingRestart) -> Item {
        let id = "restart-\(pending.at.timeIntervalSince1970)-\(pending.phase)", cancel = (l.t("Отменить", "Cancel"), { tab.cancelRestart() })
        switch pending.phase {
        case .downloading:
            let progress = updates.state(.claude) == .queued
                ? updates.running.map { l.t("Ждет, пока обновится \($0.name).", "Waits for \($0.name) to finish.") }
                : updates.progress[.claude].map { AgentUpdateRunner.describe($0, l: l) + "." }
            return Item(id: id, tone: .teal, icon: "arrow.down.circle",
                        title: l.t("Обновляется Claude Code", "Updating Claude Code"),
                        body: [progress, l.t("Агент работает дальше. Сессия перезапустится сама, когда обновление встанет и агент закончит.",
                                             "The agent keeps working. The session restarts by itself once the update is in and the agent is done.")]
                            .compactMap { $0 }.joined(separator: " "),
                        primary: nil, secondary: cancel)
        case .ready:
            let why: String
            switch pending.hold {
            case .question: why = l.t("Агент ждет ответа. Вкладка перезапустится после него.", "The agent is waiting for an answer. The tab restarts after it.")
            case .workflow:
                let flows = RunningWork(tab).flows, names = RunningWork.names(flows, l)
                why = flows.count > 1
                    ? l.t("Идут workflow: \(names). Вкладка перезапустится, когда они закончатся, а «Перезапустить сейчас» их остановит.",
                          "Workflows are running: \(names). The tab restarts when they end, and “Restart now” stops them.")
                    : l.t("Идет workflow: \(names). Вкладка перезапустится, когда он закончится, а «Перезапустить сейчас» его остановит.",
                          "A workflow is running: \(names). The tab restarts when it ends, and “Restart now” stops it.")
            case .draft: why = l.t("В строке ввода есть текст, перезапуск его сотрет.", "The prompt has text in it, and a restart would erase it.")
            case .answering, nil: why = l.t("Вкладка перезапустится, когда агент закончит ответ.", "The tab restarts when the agent finishes its answer.")
            }
            return Item(id: id, tone: .teal, icon: "arrow.clockwise",
                        title: l.t("Готово к перезапуску", "Ready to restart"), body: why,
                        primary: (l.t("Перезапустить сейчас", "Restart now"), { tab.restartNow() }), secondary: cancel)
        }
    }

    private func color(_ tone: Tone) -> Color {
        switch tone {
        case .red: return Ink.red
        case .amber: return Ink.amber
        case .teal: return Ink.teal
        }
    }

    private func perform(_ args: [String]) {
        busy = true
        Task {
            _ = await backend.perform(args)
            busy = false
        }
    }

    /// Отчет agentmeister proxy в листе главного окна.
    private func proxyReport() {
        CommandRuns.shared.start(["proxy"], title: l.t("Сервер и протокол", "Server and protocol"),
                                 icon: "list.bullet.rectangle", host: .main, sheet: true)
    }

    /// Вывод обновления Claude Code в окне с прокруткой: в баннер он не влезает, а причина обычно в нем.
    private func showUpdateLog(_ failed: TerminalTab.UpdateFailure) {
        let alert = NSAlert()
        alert.messageText = l.t("Обновление Claude Code, код \(failed.code)", "Claude Code update, exit code \(failed.code)")
        alert.informativeText = failed.log.isEmpty ? l.t("Команда ничего не вывела.", "The command printed nothing.") : ""
        if !failed.log.isEmpty {
            let scroll = NSTextView.scrollableTextView()
            scroll.frame = NSRect(x: 0, y: 0, width: 480, height: 220)
            scroll.hasVerticalScroller = true
            if let text = scroll.documentView as? NSTextView {
                text.string = failed.log
                text.isEditable = false
                text.font = .monospacedSystemFont(ofSize: 11, weight: .regular)
            }
            alert.accessoryView = scroll
        }
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: l.t("Скопировать", "Copy"))
        if alert.runModal() == .alertSecondButtonReturn {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(failed.log, forType: .string)
        }
    }

    /// Исполнитель host-run в фоне, как (agentmeister host-run serve &) в обычном терминале.
    private func startHostRun() {
        busy = true
        Backend.startHostRunner()
        Task {
            try? await Task.sleep(for: .seconds(2))
            backend.refresh()
            busy = false
        }
    }
}
