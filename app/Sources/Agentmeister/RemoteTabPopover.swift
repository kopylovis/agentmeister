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
            Text(l.t("Телефон для этой вкладки", "Phone for this tab")).font(.system(size: 13, weight: .semibold))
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
                Button(configured ? l.t("Подключить телефон…", "Pair a phone…") : l.t("Настроить…", "Set up…")) {
                    openRemoteSettings()
                }
                .buttonStyle(PillStyle(small: true))
                if configured {
                    Button(hidden ? l.t("Показать на телефоне", "Show on phone") : l.t("Скрыть с телефона", "Hide from phone")) {
                        bridge.setHidden(tab.id, !hidden)
                    }
                    .buttonStyle(PillStyle(small: true))
                    .help(l.t("Скрытая переписка не видна телефону и другому Mac и после закрытия вкладки",
                              "A hidden conversation stays invisible to the phone and another Mac after the tab is closed"))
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
        if readOnly { parts.append(l.t("Терминал телефон только смотрит.", "The phone only views a terminal.")) }
        if !configured { parts.append(l.t("Удаленный доступ еще не настроен.", "Remote access isn't set up yet.")) }
        if hidden { parts.append(l.t("Сейчас вкладка скрыта с телефона.", "The tab is hidden from the phone now.")) }
        return parts.joined(separator: " ")
    }

    private var phonesText: String {
        if !configured { return l.t("Телефон не подключен", "No phone paired") }
        if hidden { return l.t("Телефоны эту вкладку не видят", "Phones don't see this tab") }
        return bridge.live > 0 ? l.t("Телефонов на связи: \(bridge.live)", "Phones online: \(bridge.live)")
                               : l.t("Телефоны сейчас не на связи", "No phone online right now")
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
