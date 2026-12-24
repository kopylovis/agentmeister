import SwiftUI

/// Считает смены того, по чему видно, кто ждет и кто закончил: у какой-то вкладки сменился статус, звонок или кончился
/// процесс. Чип вкладки следит за своей, а кнопке «Ждут» и значку в строке меню нужны все. Счетчик отдельно от Workspace:
/// с ним статус одной фоновой вкладки перерисовывал бы все окно и меню.
@MainActor
final class TabMarks: ObservableObject {
    static let shared = TabMarks()
    @Published private(set) var changes = 0

    func note<T: Equatable>(_ old: T, _ new: T) {
        if old != new { changes &+= 1 }
    }
}

extension Workspace {
    /// Вкладки, которым нужен пользователь: сначала ждущие ответа, за ними с оборвавшимся ходом, потом закончившие,
    /// которые еще не открывали.
    var attention: [TerminalTab] {
        tabs.filter { $0.needsYou && $0.cutOff == nil } + tabs.filter { $0.cutOff != nil } + tabs.filter { $0.rang && !$0.needsYou }
    }

    /// Куда ведет ⌘J: следующая ждущая после выбранной, по кругу. Кроме открытой никто не ждет: следующая закончившая, ведь
    /// вкладка с лимитом стоит оборванной часами. Выбранную, но закрытую экраном проекта или вместе с окном, тоже надо
    /// показать, и она первая.
    func nextWaiting() -> TerminalTab? {
        let shown = watchedTab
        let waiting = tabs.filter { $0.needsYou && $0 !== shown }
        let list = waiting.isEmpty ? tabs.filter(\.rang) : waiting
        guard let i = tabs.firstIndex(where: { $0.id == selected }) else { return list.first }
        let after = Set(tabs[(shown == nil ? i : i + 1)...].map(\.id))
        return list.first { after.contains($0.id) } ?? list.first { $0 !== shown }
    }
}

/// Кнопка в заголовке окна "Ждут 2": кто ждет ответа или уже закончил, на этом Mac и на других. Пока никто не ждет,
/// кнопки нет. На запрос разрешения отвечают прямо в списке, если агент спросил и телефон: ответ идет тем же путем.
struct WaitingButton: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var workspace: Workspace
    @ObservedObject private var liveSessions = LiveSessions.shared
    @ObservedObject private var marks = TabMarks.shared
    @ObservedObject private var mode = RemoteMacMode.shared
    @ObservedObject private var alerts = RemoteMacMode.shared.alerts
    @State private var open = Demo.active && Demo.scene.hasPrefix("waiting-")

    private var l: L { L(lang) }

    var body: some View {
        let tabs = workspace.attention
        let elsewhere = workspace.openSessions().others.filter { $0.status == "waiting" }
        let macs = mode.macs.filter { $0.id != mode.mac?.id && alerts.unseen.contains($0.id) }
        let waiting = tabs.filter(\.needsYou).count + elsewhere.count
        let cut = tabs.contains { $0.cutOff != nil } && !tabs.contains { $0.needsYou && $0.cutOff == nil } && elsewhere.isEmpty
        let all = tabs.count + elsewhere.count + macs.count
        if all > 0 || open {
            Button { open.toggle() } label: {
                HStack(spacing: 6) {
                    if waiting > 0 {
                        Circle().fill(cut ? SessionDot.failed : Ink.amberDot).frame(width: 7, height: 7)
                        Text(l.t(waiting == 1 ? "Ждет 1" : "Ждут \(waiting)", "\(waiting) waiting")).fontWeight(.medium)
                    } else {
                        Image(systemName: "bell").font(.system(size: 12, weight: .medium))
                        Text("\(all)").fontWeight(.medium).monospacedDigit()
                    }
                }
                .foregroundStyle(cut ? Ink.red : waiting > 0 ? Ink.amber : Ink.text2)
                .padding(.horizontal, 12)
                .frame(height: 34)
                .contentShape(Capsule())
            }
            .buttonStyle(.hoverCapsule())
            .glassEffect(waiting > 0 ? .regular.tint((cut ? SessionDot.failed : Ink.amberDot).opacity(0.18)).interactive() : .regular.interactive(), in: .capsule)
            .help(l.t("Кто ждет ответа, у кого оборвался ход и кто закончил", "Who is waiting for you, whose turn was cut off and who has finished"))
            .accessibilityLabel(l.t("Ждут ответа: \(waiting), закончили: \(all - waiting)", "Waiting for you: \(waiting), finished: \(all - waiting)"))
            .popover(isPresented: $open, arrowEdge: .bottom) {
                WaitingList(tabs: tabs, elsewhere: elsewhere, macs: macs, l: l) { open = false }
            }
        }
    }
}

private struct WaitingList: View {
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    let tabs: [TerminalTab]
    let elsewhere: [AppState.Live]
    let macs: [RemoteMac]
    let l: L
    let close: () -> Void

    var body: some View {
        // запросы разрешения приходят файлами: пока список открыт, перечитываем их раз в секунду
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let asks = RemoteBridge.shared.approvals.remoteApprovals()
            VStack(alignment: .leading, spacing: 2) {
                ForEach(tabs) { tab in
                    WaitingRow(tab: tab, ask: asks.first { $0.tab == tab.id.uuidString && $0.kind == "permission" }, l: l) {
                        workspace.show(tab)
                        close()
                    }
                }
                ForEach(Array(elsewhere.enumerated()), id: \.offset) { _, live in
                    let project = live.cwd.flatMap { backend.state.project(containing: $0) }
                    let saved = backend.state.session(id: live.sessionId)?.title ?? ""
                    MenuBarRow(status: live.status, agent: .claude, title: saved.isEmpty ? live.name ?? l.untitled : saved,
                               detail: [project?.name ?? live.cwd.map(tilde), l.t("в другом окне", "in another window")].compactMap { $0 }.joined(separator: " · "),
                               elsewhere: true, help: l.t("Открыта в другом окне", "Open in another window")) {
                        if let project { ui.projectScreen = project.path }
                        close()
                    }
                }
                ForEach(macs) { mac in
                    MenuBarLine(dot: Ink.amberDot, glow: true, icon: "display", title: mac.name, trailing: l.t("есть новое", "new activity"),
                                tint: Ink.text, trailingTint: Ink.amber,
                                help: l.t("Перевести окно на \(mac.name)", "Switch the window to \(mac.name)")) {
                        close()
                        RemoteMacMode.shared.enter(mac)
                    }
                }
                if tabs.isEmpty && elsewhere.isEmpty && macs.isEmpty {
                    Text(l.t("Никто не ждет", "No one is waiting")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .frame(maxWidth: .infinity, minHeight: 38)
                }
                let key = ShortcutStore.shared.label(.waitingTab)
                if !key.isEmpty {
                    Text(l.t("\(key) переходит к следующей вкладке, которая ждет", "\(key) goes to the next waiting tab"))
                        .font(.system(size: 11)).foregroundStyle(Ink.faint)
                        .padding(.horizontal, 8).padding(.top, 6)
                }
            }
        }
        .padding(10)
        .frame(width: 380)
    }
}

/// Вкладка в списке. Под ней команда, на которую просят разрешения, и кнопки ответа.
private struct WaitingRow: View {
    @ObservedObject var tab: TerminalTab
    let ask: RemoteApproval?
    let l: L
    let open: () -> Void
    /// Ответ уже записан: кнопки гаснут, пока агент его не прочтет.
    @State private var answered: String?

    var body: some View {
        let waiting = tab.running && tab.status == "waiting"
        let state = tab.cutOff.map { l.t("ход оборвался: ", "turn cut off: ") + $0.reason(l) }
            ?? (waiting ? l.t("ждет ответа", "waiting for you")
                : tab.pendingWaits.map { l.t("ход закончен, ", "turn finished, ") + $0.words(l) } ?? l.t("закончил", "finished"))
        VStack(alignment: .leading, spacing: 6) {
            MenuBarRow(status: tab.shownStatus, agent: tab.spec.utility == nil && !tab.spec.terminal ? tab.spec.agent : nil,
                       title: tab.title,
                       detail: tab.spec.projectName + " · " + state,
                       elsewhere: false, help: l.t("Открыть вкладку", "Open the tab"), action: open)
            if let ask {
                // разрешить отсюда можно только то, что видно целиком; остальное открывается во вкладке
                let long = ask.cut || ask.text.split(separator: "\n").count > 6 || ask.text.count > 400
                VStack(alignment: .leading, spacing: 6) {
                    Text(ask.tool).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.text2)
                    Text(ask.text)
                        .font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.text)
                        .lineLimit(long ? 6 : nil).truncationMode(.middle).textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if !ask.warning.isEmpty {
                        Text(ask.warning).font(.system(size: 11)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
                    }
                    // правило Claude Code: Codex таких не понимает
                    let offer = long || tab.spec.agent != .claude ? nil : ask.offer
                    if let offer {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(l.t("Правило для «Больше не спрашивать»:", "Rule for “Don't ask again”:"))
                                .font(.system(size: 11)).foregroundStyle(Ink.muted)
                            Text(offer.rules.joined(separator: "\n"))
                                .font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.text2)
                                .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    HStack(spacing: 8) {
                        if let offer { dontAsk(ask, offer) }
                        Spacer(minLength: 0)
                        if long {
                            PillButton(title: l.t("Посмотреть целиком", "See all of it"), prominent: true, small: true, action: open)
                        } else {
                            PillButton(title: l.t("Нет", "No"), small: true) { answer(ask, false) }
                            PillButton(title: l.t("Да", "Yes"), prominent: true, small: true) { answer(ask, true) }
                        }
                    }
                    .disabled(answered == ask.rid)
                    .opacity(answered == ask.rid ? 0.5 : 1)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 9).fill(Ink.card))
                .padding(.leading, 24)
                // пришел другой запрос: меню, открытое на прежнем, к нему не относится
                .id(ask.rid)
            }
        }
    }

    /// Третий ответ: разрешить и записать правило, которое показано над кнопками.
    private func dontAsk(_ ask: RemoteApproval, _ offer: RemoteApproval.Offer) -> some View {
        Menu {
            ForEach(offer.destinations, id: \.self) { place in
                Button(place == .session ? l.t("Да, до конца сессии", "Yes, until the session ends")
                                         : l.t("Да, всегда в этом проекте", "Yes, always in this project")) {
                    if RemoteBridge.shared.approvals.allow(ask.rid, adding: place) { answered = ask.rid }
                }
            }
        } label: {
            HStack(spacing: 5) {
                Text(l.t("Больше не спрашивать", "Don't ask again"))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Ink.muted)
            }
        }
        .menuStyle(.button)
        .buttonStyle(PillStyle(small: true))
        .menuIndicator(.hidden)
        .fixedSize()
        .help(l.t("Разрешить и записать правило в Claude Code. Правило предложил он сам, убрать его можно командой /permissions",
                  "Allow and save the rule in Claude Code. Claude Code suggested it, /permissions removes it"))
    }

    private func answer(_ ask: RemoteApproval, _ allow: Bool) {
        // ответили во вкладке или с телефона раньше: ответа ждать уже некому
        if RemoteBridge.shared.approvals.remoteAnswer(ask.rid, allow: allow) { answered = ask.rid }
    }
}
