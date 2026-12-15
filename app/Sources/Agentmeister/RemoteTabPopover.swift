import SwiftUI

/// Окно у кнопки телефона на вкладке: через что телефон видит эту вкладку. Agentmeister (свой ретранслятор,
/// любой агент) или Claude Remote Control (claude.ai, только Claude Code, телефон светит свой регион).
/// Здесь же вкладку можно скрыть с телефона.
struct RemoteTabPopover: View {
    @ObservedObject var tab: TerminalTab
    @ObservedObject private var bridge = RemoteBridge.shared
    let l: L
    /// Открыть Настройки > Удаленный доступ: подключить телефон или настроить ретранслятор.
    let openRemoteSettings: () -> Void
    /// Идущую сессию нельзя переключить командой: спросить, перезапустить ли ее.
    let confirmRestart: (TerminalTab) -> Void

    private var claudeTab: Bool { tab.spec.agent == .claude && tab.spec.utility == nil && !tab.spec.terminal }
    private var hidden: Bool { bridge.hidden(tab.id) }
    private var readOnly: Bool { tab.spec.terminal || tab.spec.utility != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(l.t("Телефон или другой Mac для этой вкладки", "Phone or another Mac for this tab")).font(.system(size: 13, weight: .semibold))
            option(selected: !tab.remoteControlOn,
                   title: "Agentmeister", badge: l.t("рекомендуется", "recommended"),
                   text: agentmeisterText, warning: nil) {
                if tab.remoteControlOn, !tab.setRemoteControl(false) { confirmRestart(tab) }
            }
            if claudeTab {
                option(selected: tab.remoteControlOn, title: "Claude Remote Control", badge: nil,
                       text: l.t("Через claude.ai и приложение Claude. Только Claude Code.",
                                 "Through claude.ai and the Claude app. Claude Code only."),
                       warning: tab.spec.proxied ? RemoteControlQR.regionWarning(l) : nil) {
                    if !tab.remoteControlOn, !tab.setRemoteControl(true) { confirmRestart(tab) }
                }
            }
            Divider()
            HStack(spacing: 8) {
                Circle().fill(bridge.live > 0 ? Ink.tealDot : Ink.savedDot).frame(width: 7, height: 7)
                Text(phonesText).font(.system(size: 12)).foregroundStyle(Ink.text2)
            }
            HStack(spacing: 8) {
                Button(configured ? l.t("Подключить телефон или Mac…", "Pair a phone or a Mac…") : l.t("Настроить…", "Set up…")) {
                    openRemoteSettings()
                }
                .buttonStyle(PillStyle(small: true))
                if configured {
                    Button(hidden ? l.t("Показать", "Show") : l.t("Скрыть", "Hide")) {
                        bridge.setHidden(tab.id, !hidden)
                    }
                    .buttonStyle(PillStyle(small: true))
                    .help(l.t("Скрыть вкладку с телефона и другого Mac. Ее переписка не видна им и после закрытия вкладки",
                              "Hide the tab from the phone and another Mac. Its conversation stays invisible to them after the tab is closed"))
                }
            }
        }
        .padding(16)
        .frame(width: 360, alignment: .leading)
    }

    private var configured: Bool {
        switch bridge.status {
        case .online, .connecting, .offline: return true
        case .off, .incomplete, .keyError: return false
        }
    }

    private var agentmeisterText: String {
        var parts = [l.t("Через твой ретранслятор. Телефон к Anthropic не ходит, регион не виден. Работает для Claude, Codex и Antigravity.",
                         "Through your relay. The phone never talks to Anthropic, the region stays hidden. Works for Claude, Codex and Antigravity.")]
        if readOnly { parts.append(l.t("Терминал оттуда можно только смотреть.", "A terminal is view-only from there.")) }
        if !configured { parts.append(l.t("Удаленный доступ еще не настроен.", "Remote access isn't set up yet.")) }
        if hidden { parts.append(l.t("Сейчас вкладка скрыта с телефона и другого Mac.", "The tab is hidden from the phone and another Mac now.")) }
        return parts.joined(separator: " ")
    }

    private var phonesText: String {
        if !configured { return l.t("Ничего не подключено", "Nothing paired") }
        if hidden { return l.t("Телефон и другой Mac эту вкладку не видят", "The phone and another Mac don't see this tab") }
        return bridge.live > 0 ? l.t("Устройств на связи: \(bridge.live)", "Devices online: \(bridge.live)")
                               : l.t("Сейчас никого на связи", "No device online right now")
    }

    private func option(selected: Bool, title: String, badge: String?, text: String, warning: String?,
                        action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: selected ? "largecircle.fill.circle" : "circle")
                    .foregroundStyle(selected ? Ink.link : Ink.muted)
                    .font(.system(size: 14))
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text)
                        if let badge { Text(badge).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.teal) }
                    }
                    Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if let warning {
                        Text(warning).font(.system(size: 12)).foregroundStyle(Ink.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(12)
            .background(RoundedRectangle(cornerRadius: 12).fill(selected ? Ink.chip.opacity(2) : Ink.card))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(selected ? Ink.link.opacity(0.45) : Color.clear))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
