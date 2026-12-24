import AppKit
import SwiftUI

/// Строка над терминалом: папка, ветка, песочница, Remote Control, "не спать" и смена маршрута.
/// Подменю смены подписки у открытой вкладки: перезапуск той же сессии через выбранную подписку.
/// inline рисует пункты без своего подменю, для меню, которое уже открыто кнопкой.
struct SubscriptionSwitchMenu: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var tab: TerminalTab
    var inline = false

    var body: some View {
        let l = L(backend.state.lang)
        if tab.spec.utility == nil, !Self.options(tab: tab, proxy: backend.state.proxy).isEmpty {
            if inline {
                items(l)
            } else {
                Menu(l.t("Подписка proxy", "Proxy subscription")) { items(l) }
            }
        }
    }

    /// Из чего выбирать: подписки, когда их больше одной, и все оставшиеся, если подписку вкладки удалили.
    /// Иначе вкладка с удаленной подпиской не запустилась бы, а сменить подписку было бы негде.
    static func options(tab: TerminalTab, proxy: AppState.Proxy?) -> [AppState.Proxy.Subscription] {
        let all = proxy?.subscriptions ?? []
        if all.count > 1 { return all }
        if let mine = tab.spec.subscription, !all.contains(where: { $0.name == mine }) { return all }
        return []
    }

    @ViewBuilder private func items(_ l: L) -> some View {
        let subs = Self.options(tab: tab, proxy: backend.state.proxy)
        let cascade = subs.filter { $0.inCascade != false }.map(\.name)
        // напрямую не отмечен ни один пункт
        let current: String?? = tab.spec.proxied ? .some(tab.spec.subscription) : .none
        Toggle(l.t("По очереди: ", "In order: ") + cascade.joined(separator: ", "), isOn: Binding(
            get: { current == .some(nil) }, set: { if $0 && current != .some(nil) { tab.askSubscription(nil) } }))
        ForEach(subs, id: \.name) { s in
            Toggle(l.t("Только ", "Only ") + s.name + ((s.exit ?? s.country).map { " " + $0 } ?? ""), isOn: Binding(
                get: { current == .some(s.name) }, set: { if $0 && current != .some(s.name) { tab.askSubscription(s.name) } }))
        }
        Divider()
        Text(tab.spec.agent == .agy ? l.t("новая сессия Antigravity", "new Antigravity session")
                     : l.t("перезапуск той же сессии", "restarts the same session"))
    }
}

/// Меню маршрута вкладки: через какую подписку proxy она идет или напрямую. Любой выбор сначала спрашивает.
struct TabRouteMenu: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var tab: TerminalTab

    /// Менять есть что: вкладка агента или терминала, а proxy настроен или вкладка уже через него.
    static func available(_ tab: TerminalTab, proxy: AppState.Proxy?) -> Bool {
        tab.spec.utility == nil && (tab.spec.proxied || proxy?.configured == true)
    }

    var body: some View {
        let l = L(backend.state.lang)
        Text(l.t("Сейчас ", "Now ") + tab.spec.routeLabel(l, proxy: backend.state.proxy))
        if !SubscriptionSwitchMenu.options(tab: tab, proxy: backend.state.proxy).isEmpty {
            SubscriptionSwitchMenu(tab: tab, inline: true)
        } else if !tab.spec.proxied {
            Button(l.t("Через proxy…", "Through the proxy…")) { tab.askProxy() }
        }
        if tab.spec.proxied {
            Button(l.t("Напрямую, без proxy…", "Direct, without the proxy…")) { tab.askDirect() }
        }
    }
}

/// QR-код и ссылка на сессию Remote Control: открыть ее на телефоне, не ища в списке сессий.
/// proxied: вкладка идет через proxy. Тогда окно предупреждает, что телефон откроет claude.ai со своего адреса.
struct RemoteControlQR: View {
    let url: URL
    let l: L
    var proxied = false
    @State private var copied = false

    /// Сессия на Mac идет к Anthropic через выход proxy, а телефон откроет claude.ai напрямую, со своего адреса
    /// и под тем же аккаунтом. Тогда Anthropic видит у аккаунта и выход proxy, и настоящий регион.
    static func regionWarning(_ l: L) -> String {
        l.t("Телефон откроет claude.ai со своего адреса, а эта сессия идет через proxy. Anthropic увидит у аккаунта и выход proxy, и твой настоящий регион. Открывай, когда на телефоне VPN с тем же выходом.",
            "The phone opens claude.ai from its own address, while this session goes through the proxy. Anthropic will see both the proxy exit and your real region on the account. Open it while the phone is on a VPN with the same exit.")
    }

    var body: some View {
        VStack(spacing: 12) {
            Text(l.t("Открыть на телефоне", "Open on the phone")).font(.system(size: 13, weight: .semibold))
            QRCode(text: url.absoluteString)
                .frame(width: 200, height: 200)
            Text(url.absoluteString)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Ink.muted)
                .textSelection(.enabled)
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: 240)
            if proxied {
                Label(Self.regionWarning(l), systemImage: "exclamationmark.triangle")
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 240, alignment: .leading)
            }
            HStack(spacing: 8) {
                Button(copied ? l.t("Скопировано", "Copied") : l.t("Скопировать ссылку", "Copy link")) {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(url.absoluteString, forType: .string)
                    copied = true
                }
                .buttonStyle(PillStyle(small: true))
                Button(l.t("Открыть", "Open")) { NSWorkspace.shared.open(url) }
                    .buttonStyle(PillStyle(small: true))
            }
        }
        .padding(16)
    }
}

/// Значок и текст в мелкой строке под названием вкладки.
private struct HeaderLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon.font(.system(size: 9, weight: .medium))
            configuration.title.lineLimit(1)
        }
    }
}

/// Активная вкладка в заголовке окна: название, папка, ветка и маршрут, справа ее кнопки. Раньше это был отдельный ряд
/// чипов под вкладками.
/// Сколько места у шапки. Шире своей колонки она быть не должна: иначе вся средняя часть окна уезжает под боковую панель.
enum HeaderDensity {
    case full
    /// Поиск, новая сессия и Heads up без слов.
    case compact
    /// Еще и редкие кнопки вкладки в меню «…», а от контекста только процент.
    case tight

    /// Ширина названия вкладки, при которой ступень еще годится.
    var title: CGFloat { self == .full ? 190 : self == .compact ? 140 : 70 }
}

struct InfoBar: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @ObservedObject var tab: TerminalTab
    var density = HeaderDensity.full
    @Environment(\.openSettings) private var openSettings
    /// Процент на полоске контекста, переключатель в ее меню.
    @AppStorage("contextPercent") private var showPercent = true
    /// Ветку только что скопировали: чип полторы секунды показывает "Скопировано".
    @State private var copied = false
    /// Ветка папки сейчас, из .git/HEAD. Читается вне главного потока раз в 5 секунд, пока строка видна,
    /// а не в body при каждой перерисовке. Хранится во вкладке (HeaderFacts): при смене вкладки кнопки не прыгают.
    private var head: String? { tab.header.branch(for: tab.spec.projectPath) }
    /// Токены в контексте сессии Claude Code, из ее переписки. Читается раз в 10 секунд, как и ветка.
    var context: SessionContext.Usage? {
        // демо без файлов сессии: контекст как в его строке состояния (62k из 200k)
        if Demo.active, tab.spec.utility == nil, !tab.spec.terminal { return SessionContext.Usage(used: 62_000, size: 200_000) }
        return tab.header.usage(for: tab.sessionId)
    }
    @State private var contextOpen = Demo.active && Demo.scene == "context-menu"
    @Environment(\.appearsActive) private var appearsActive
    @State private var qrOpen = Demo.active && Demo.scene == "remote-qr"
    @State private var phoneOpen = Demo.active && Demo.scene == "remote-choice"
    @State private var proxyOpen = false
    @ObservedObject private var remote = RemoteBridge.shared
    @ObservedObject private var pulls = PullRequests.shared

    private func revealFolder() {
        NSWorkspace.shared.open(URL(fileURLWithPath: tab.spec.projectPath, isDirectory: true))
    }

    /// Кнопка телефона горит, когда вкладку видит телефон: через свой ретранслятор (он включен, вкладка не
    /// скрыта) или через Claude Remote Control.
    private var phoneOn: Bool {
        if tab.remoteControlOn { return true }
        switch remote.status {
        case .online, .connecting, .offline: return !remote.hidden(tab.id)
        default: return false
        }
    }

    /// Подсказка кнопки Remote Control: что включено для запусков и что идет в сессии сейчас.
    private var remoteControlHelp: String {
        switch (tab.spec.remoteControl, tab.running && tab.remoteConnected) {
        case (true, false) where tab.running:
            return l.t("Remote Control включен, но эта сессия пока не подключена. Подключится после /remote-control или перезапуска",
                       "Remote Control is on, but this session is not connected yet. It connects after /remote-control or a restart")
        case (true, _):
            return l.t("Вопросы сессии приходят в приложение Claude на телефоне. Нажмите, чтобы выключить",
                       "Session questions go to the Claude app on your phone. Click to turn it off")
        case (false, true):
            return l.t("Remote Control выключен для следующих запусков. Эта сессия подключена, пока ее не отключат в панели /remote-control или не перезапустят",
                       "Remote Control is off for the next starts. This session stays connected until you disconnect it in the /remote-control panel or restart it")
        case (false, false):
            return l.t("Подключить сессию к Remote Control и отвечать из приложения Claude на телефоне",
                       "Connect the session to Remote Control and answer from the Claude app on your phone")
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func copyBranch(_ branch: String) {
        copy(branch)
        copied = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
    }

    var l: L { L(backend.state.lang) }

    /// Маршрут вкладки словами: чем закрыта и через какой порт и сервер выходит. В заголовке только короткая подпись.
    private var routeHelp: String {
        // порт этой вкладки: у вкладки только через одну подписку он свой
        let port = backend.state.proxy?.port(for: tab.spec.subscription) ?? backend.state.proxy?.port ?? 17890
        // куда вкладка выходит в конце маршрута: " → KZ, vless 203.0.113.24", пусто, если выход неизвестен
        let exitHop = backend.state.proxy?.exitHop(for: tab.spec.subscription)
        let exit = exitHop.map { " → " + ([$0.title, $0.ip].compactMap { $0 }.joined(separator: " ")) } ?? ""
        if tab.spec.utility != nil {
            return tab.spec.proxied ? l.t("proxy run, сеть через 127.0.0.1:\(port)", "proxy run, network via 127.0.0.1:\(port)") + exit
                : l.t("команда agentmeister", "agentmeister command")
        }
        guard tab.spec.proxied else { return l.t("напрямую, без sandbox-exec", "direct, no sandbox-exec") }
        if tab.spec.agent == .agy {
            return l.t("песочница agy, proxy 127.0.0.1:\(port)", "agy sandbox, proxy 127.0.0.1:\(port)") + exit
        }
        if tab.spec.agent != .claude {
            return l.t("строгий профиль, сеть только через mihomo", "strict profile, network only through mihomo") + exit
        }
        return (tab.spec.strictSandbox
            ? l.t("строгий режим: без прямой сети и DNS, кроме localhost, сеть через 127.0.0.1:\(port)",
                  "strict mode: no direct network or DNS except localhost, network via 127.0.0.1:\(port)")
            : l.t("sandbox-exec, сеть через 127.0.0.1:\(port)", "sandbox-exec, network via 127.0.0.1:\(port)")) + exit
    }

    /// О каком PR спрашивать для этой вкладки. Только ветка из .git/HEAD: в истории сессии она могла устареть. В демо
    /// папок нет, и ветка берется из сессии.
    private func pullKey(_ shown: String) -> PullRequests.Key? {
        guard tab.spec.utility == nil || tab.spec.terminal, let branch = Demo.active ? shown : head, !branch.isEmpty else { return nil }
        return .init(path: tab.spec.projectPath, branch: branch)
    }

    /// Сколько места в строке под названием досталось ветке и ее PR. В самом узком окне остаются папка и маршрут.
    private enum BranchRoom { case full, short, pull, hidden }

    /// Строка под названием: откуда вкладка, папка, ветка, ее PR и маршрут.
    @ViewBuilder private func line(_ branch: String, _ room: BranchRoom) -> some View {
        let folder = (tab.spec.projectPath as NSString).lastPathComponent
        // имя проекта уже стоит на самой вкладке: папка здесь, только если она называется иначе (worktree)
        let named = folder != tab.spec.projectName || branch.isEmpty
        let shown = !branch.isEmpty && (room == .full || room == .short)
        let pull = branch.isEmpty || room == .hidden ? nil : pulls.pull(tab.spec.projectPath, branch: branch)
        HStack(spacing: 5) {
            if let parent = tab.spec.parent, workspace.tabs.contains(where: { $0.id == parent }) {
                Button { workspace.selected = parent } label: {
                    Label(l.t("к агенту", "to the agent"), systemImage: "arrow.up").labelStyle(HeaderLabelStyle())
                }
                .buttonStyle(.textLink(Ink.text2))
                .help(l.t("Вернуться к вкладке агента", "Back to the agent's tab"))
                .fixedSize()
                Text("·").foregroundStyle(Ink.faint)
            }
            if named {
                Button { revealFolder() } label: {
                    Text(folder).lineLimit(1).truncationMode(.middle)
                }
                .buttonStyle(.textLink(Ink.muted))
                .help(tilde(tab.spec.projectPath) + "\n" + l.t("Открыть папку в Finder", "Open the folder in Finder"))
            }
            if shown {
                if named { Text("·").foregroundStyle(Ink.faint) }
                Button { copyBranch(branch) } label: {
                    Label(copied ? l.t("скопировано", "copied") : branch, systemImage: "arrow.triangle.branch")
                        .labelStyle(HeaderLabelStyle())
                        .truncationMode(.middle)
                }
                .buttonStyle(.textLink(Ink.muted))
                .help(l.t("Ветка \(branch). Клик копирует имя", "Branch \(branch). Click to copy the name"))
                .frame(idealWidth: room == .short ? 52 : nil, maxWidth: room == .short ? .infinity : nil, alignment: .leading)
            }
            FolderMatesLabel(tab: tab, short: room != .full, first: !named && !shown)
            if let pull {
                if named || shown { Text("·").foregroundStyle(Ink.faint) }
                PullRequestChip(pull: pull, tab: tab, l: l)
            }
            if named || shown || pull != nil { Text("·").foregroundStyle(Ink.faint) }
            route
            if !tab.running {
                Text("·").foregroundStyle(Ink.faint)
                Text(tab.asleep ? l.asleep : l.exited + (tab.exitCode.map { ", \($0)" } ?? "")).foregroundStyle(Ink.faint).fixedSize()
            }
        }
    }

    /// Маршрут под названием: "proxy KZ", у строгой вкладки с замком. Клик открывает состояние proxy.
    private var route: some View {
        let strict = tab.spec.proxied && tab.spec.utility == nil && (tab.spec.agent != .claude || tab.spec.strictSandbox)
        let command = tab.spec.utility != nil && !tab.spec.proxied
        return Button { proxyOpen.toggle() } label: {
            if command {
                Text(l.t("команда", "command"))
            } else {
                Label(tab.spec.routeLabel(l, proxy: backend.state.proxy), systemImage: !tab.spec.proxied ? "shield.slash" : strict ? "lock.shield" : "shield")
                    .labelStyle(HeaderLabelStyle())
            }
        }
        .buttonStyle(.textLink(command ? Ink.muted : tab.spec.proxied ? Ink.teal : Ink.direct))
        .fixedSize()
        .help(routeHelp)
        .accessibilityValue(routeHelp)
        .popover(isPresented: $proxyOpen, arrowEdge: .bottom) { ProxyPopover() }
    }

    var body: some View {
        // ветка из истории сессии осталась бы той, на которой она началась, поэтому сначала .git/HEAD
        let branch = head ?? backend.state.session(id: tab.sessionId)?.branch ?? ""
        let asked = pullKey(branch)
        // слева название вкладки и под ним мелко папка, ветка и маршрут, справа кнопки одной группой значков. В узком
        // окне сокращается текст, а кнопки стоят на своих местах
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 1) {
                Text(tab.title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                // тесно (узкое окно, «Ждет 1» рядом): ветка сначала сокращается, а меньше чем на полслова уходит совсем
                ViewThatFits(in: .horizontal) {
                    line(branch, .full)
                    line(branch, .short)
                    line(branch, .pull)
                    line(branch, .hidden)
                }
                .font(.system(size: 11))
            }
            .padding(.horizontal, 6)
            .contextMenu {
                Button(l.t("Открыть папку в Finder", "Open the folder in Finder")) { revealFolder() }
                Button(l.t("Скопировать путь", "Copy path")) { copy(tab.spec.projectPath) }
            }
            .frame(idealWidth: density.title, maxWidth: .infinity, alignment: .leading)
            .layoutPriority(1)
            SessionHeadsUpChip(tab: tab, compact: density != .full)
                .fixedSize()
            controls
                .fixedSize()
        }
        .task(id: "\(tab.id)|\(tab.sessionId ?? "")|\(appearsActive)") {
            while !Task.isCancelled {
                await tab.readContext()
                if !appearsActive { return }
                try? await Task.sleep(for: .seconds(10))
            }
        }
        .task(id: "\(tab.id)|\(tab.spec.projectPath)|\(appearsActive)") {
            while !Task.isCancelled {
                await tab.readBranch()
                if !appearsActive { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
        // PR ветки и его проверки: и пока окно не впереди, иначе упавшую проверку заметили бы, только вернувшись в него
        // id вкладки тоже: уведомление ведет на ту, что на экране, а не на соседнюю с той же веткой
        .task(id: "\(tab.id)|\(asked?.path ?? "")|\(asked?.branch ?? "")") {
            if let asked { await pulls.watch(asked, tab: tab.id) }
        }
        // остальные вкладки читаем заранее, по одной: иначе при первом переходе полоска контекста появлялась бы
        // чуть позже и сдвигала кнопки
        .task(id: workspace.tabs.map { "\($0.id)\($0.sessionId ?? "")" }) {
            for other in workspace.tabs where other !== tab {
                if Task.isCancelled { return }
                if other.header.session != other.sessionId { await other.readContext() }
                if other.header.path != other.spec.projectPath { await other.readBranch() }
            }
        }
    }
}

extension InfoBar {
    /// Кнопки справа, только значки. Подписи в подсказках и для VoiceOver.
    @ViewBuilder
    var controls: some View {
        HStack(spacing: 8) {
            if tab.spec.agent == .codex && tab.spec.utility == nil {
                Button { workspace.moveToClaude(tab, state: backend.state) } label: { Label(l.moveToClaude, systemImage: "arrow.right.circle") }
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .accessibilityLabel(l.moveToClaude)
                    .disabled(tab.sessionId == nil)
                    .help(l.moveToClaude + " " + (tab.sessionId == nil
                          ? l.t("Тред Codex появится после первого запроса", "The Codex thread appears after the first request")
                          : l.moveToClaudeHint))
            }
            if tab.spec.utility == nil {
                Button { phoneOpen.toggle() } label: {
                    Label(l.t("Телефон", "Phone"), systemImage: "iphone")
                }
                .buttonStyle(ChipStyle(on: phoneOn, iconOnly: true))
                .accessibilityLabel(l.t("Телефон", "Phone"))
                .help(l.t("Телефон или другой Mac для этой вкладки: Agentmeister или Claude Remote Control", "Phone or another Mac for this tab: Agentmeister or Claude Remote Control")
                      + (tab.spec.agent == .claude && !tab.spec.terminal ? ". Remote Control. " + remoteControlHelp : ""))
                .accessibilityAddTraits(phoneOn ? .isSelected : [])
                .popover(isPresented: $phoneOpen, arrowEdge: .bottom) {
                    RemoteTabPopover(tab: tab, l: l, openRemoteSettings: {
                        phoneOpen = false
                        UserDefaults.standard.set("remote", forKey: "settingsSection")
                        openSettings()
                        NSApp.activate()
                    }, confirmRestart: { $0.askRemoteControl() })
                }
            }
            if tab.spec.utility == nil && tab.spec.agent == .claude && !tab.spec.terminal {
                if let url = tab.remoteURL {
                    Button { qrOpen.toggle() } label: {
                        Label(l.t("QR-код для телефона", "QR code for the phone"), systemImage: "qrcode")
                    }
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .accessibilityLabel(l.t("QR-код для телефона", "QR code for the phone"))
                    .help(l.t("QR-код этой сессии в Remote Control: наведите камеру телефона, и сессия откроется в Claude",
                              "QR code of this session in Remote Control: point the phone camera at it to open the session in Claude"))
                    .popover(isPresented: $qrOpen, arrowEdge: .bottom) {
                        RemoteControlQR(url: url, l: l, proxied: tab.spec.proxied)
                    }
                }
            }
            if tab.spec.utility == nil, density != .tight {
                Button {
                    tab.setAwake(!tab.spec.awake)
                } label: {
                    Label(l.t("Не спать", "Stay awake"), systemImage: tab.spec.awake ? "cup.and.saucer.fill" : "cup.and.saucer")
                }
                .buttonStyle(ChipStyle(on: tab.spec.awake, iconOnly: true))
                .accessibilityLabel(l.t("Не спать", "Stay awake"))
                .help(tab.spec.awakeUntil.map { l.t("Не спать до \(SessionSignals.clock($0, l))", "Stay awake until \(SessionSignals.clock($0, l))") }
                      ?? l.t("Не спать. Mac не уснет, пока идет эта сессия", "Stay awake. The Mac stays awake while this session runs"))
                .accessibilityAddTraits(tab.spec.awake ? .isSelected : [])
            }
            if tab.spec.utility == nil, let usage = context {
                contextChip(usage)
            }
            if tab.spec.agent == .ori, tab.spec.utility == nil, let session = tab.oriSession {
                oriChip(session)
            }
            if density == .tight {
                moreMenu
            } else {
                Button { tab.askRestart() } label: { Label(l.restart, systemImage: "arrow.clockwise") }
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .accessibilityLabel(l.restart)
                    .help(restartHelp)
                if TabRouteMenu.available(tab, proxy: backend.state.proxy) {
                    let route = tab.spec.routeLabel(l, proxy: backend.state.proxy)
                    Menu {
                        TabRouteMenu(tab: tab)
                    } label: {
                        Label(l.t("Сменить маршрут", "Change the route"), systemImage: "arrow.left.arrow.right")
                    }
                    .menuStyle(.button)
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel(l.t("Сменить маршрут", "Change the route"))
                    .accessibilityValue(route)
                    .help(l.t("Сменить маршрут. Сейчас ", "Change the route. Now ") + route)
                }
            }
        }
    }

    /// В тесном окне сюда уходят «не спать», перезапуск и маршрут.
    private var moreMenu: some View {
        Menu {
            if tab.spec.utility == nil {
                Toggle(l.t("Не спать", "Stay awake"), isOn: Binding(get: { tab.spec.awake }, set: { tab.setAwake($0) }))
            }
            Button(l.restart + "…") { tab.askRestart() }
            SleepMenuItem(tab: tab, l: l)
            if TabRouteMenu.available(tab, proxy: backend.state.proxy) {
                Menu(l.t("Маршрут", "Route")) { TabRouteMenu(tab: tab) }
            }
        } label: {
            Label(l.t("Еще", "More"), systemImage: "ellipsis")
        }
        .menuStyle(.button)
        .buttonStyle(ChipStyle(on: tab.spec.awake, iconOnly: true))
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel(l.t("Еще", "More"))
        .help(l.t("Не спать, перезапуск и маршрут", "Stay awake, restart and route"))
    }

    /// Полоска заполнения окна модели, цифры в подсказке. Если окно неизвестно, вместо полоски число токенов.
    /// С 200 тыс. (или 80% окна поменьше) желтая. Клик открывает выбор, чем сжать.
    /// Подсказка кнопки перезапуска: что именно произойдет у этой вкладки.
    private var restartHelp: String {
        guard tab.spec.utility == nil else { return l.restart }
        // у Antigravity без id сессии перезапуск открывает новую
        let what = tab.spec.agent == .agy && tab.sessionId == nil
            ? l.t("Новая сессия Antigravity", "A new Antigravity session")
            : l.t("Та же сессия", "The same session")
        let route = tab.spec.proxied ? l.t(", снова через proxy", ", again through the proxy") : l.t(", снова напрямую", ", again without the proxy")
        let update = TerminalTab.restartUpdates && tab.spec.agent == .claude
            ? l.t(". Сначала claude update", ". Runs claude update first") : ""
        return l.restart + ". " + what + route + update
    }

    /// Модель сессии Ori и сколько она уже стоила: Ori платит кредитами OpenRouter, а не подпиской.
    func oriChip(_ session: OriStatus.Session) -> some View {
        let model = session.model.map { $0.split(separator: "/").last.map(String.init) ?? $0 }
        let cost = session.cost.map { $0 == 0 ? l.t("бесплатно", "free") : $0 < 0.01 ? String(format: "$%.4f", $0) : String(format: "$%.2f", $0) }
        return Chip(foreground: Ink.text2, mono: true) {
            Text([model, cost].compactMap { $0 }.joined(separator: " · ")).monospacedDigit().lineLimit(1)
        }
        .help(l.t("Модель сессии Ori Code и сколько сессия уже стоила в кредитах OpenRouter",
                  "The Ori Code session's model and what the session has cost so far in OpenRouter credits")
              + (session.model.map { ": " + $0 } ?? ""))
        .accessibilityLabel(l.t("Ori Code: ", "Ori Code: ") + [session.model, cost].compactMap { $0 }.joined(separator: ", "))
    }

    func contextChip(_ usage: SessionContext.Usage) -> some View {
        let over = usage.over
        let numbers = SessionContext.short(usage.used) + (usage.size.map { " / " + SessionContext.short($0) } ?? "")
        return Chip(foreground: over ? Ink.amber : Ink.text2, action: tab.running && tab.sessionId != nil ? { contextOpen = true } : nil) {
            if let size = usage.size, let percent = usage.percent {
                if density != .tight || !showPercent {
                    Capsule().fill(Ink.hairline)
                        .frame(width: 36, height: 4)
                        .overlay(alignment: .leading) {
                            Capsule().fill(over ? Ink.amberDot : Ink.text2.opacity(0.6))
                                .frame(width: 36 * min(1, Double(usage.used) / Double(size)), height: 4)
                        }
                }
                if showPercent { Text("\(percent)%").monospacedDigit() }
            } else {
                Text(numbers).monospacedDigit()
            }
        }
        .help(l.t("Контекст \(numbers). Токенов в контексте сессии" + (usage.size == nil ? "" : " из окна модели") + ". Клик предлагает сжать разговор.",
                  "Context \(numbers). Tokens in this session's context" + (usage.size == nil ? "" : " out of the model's window") + ". Click to condense the conversation."))
        .accessibilityLabel(l.t("Контекст \(numbers)", "Context \(numbers)"))
        .popover(isPresented: $contextOpen, arrowEdge: .bottom) { CompactPopover(tab: tab, usage: usage, l: l) { contextOpen = false } }
    }
}

/// Выбор под чипом контекста. /compact пересказывает разговор и уменьшает контекст, /slim убирает из переписки
/// скриншоты и длинные выводы и уменьшает файл. "Оба" сначала сжимает файл, затем открывает сессию с /compact.
struct CompactPopover: View {
    @ObservedObject var tab: TerminalTab
    let usage: SessionContext.Usage
    let l: L
    let close: () -> Void
    @AppStorage("contextPercent") private var showPercent = true
    @State private var facts = ContextFacts()

    /// "Autocompact около 367k · файл сессии 202 МБ"
    private var details: String {
        var parts: [String] = []
        switch facts.compact {
        case .at(let mark): parts.append(l.t("Autocompact около \(SessionContext.short(mark))", "Autocompact at about \(SessionContext.short(mark))"))
        case .off: parts.append(l.t("Autocompact выключен", "Autocompact is off"))
        case nil: break
        }
        if let file = facts.file { parts.append(l.t("файл сессии ", "session file ") + l.bytes(file)) }
        return parts.joined(separator: " · ")
    }

    var body: some View {
        let used = SessionContext.short(usage.used)
        let window = usage.size.map { SessionContext.short($0) }
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(window.map { l.t("В контексте \(used) из \($0)", "\(used) of \($0) in context") }
                     ?? l.t("В контексте \(used) токенов", "\(used) tokens in context"))
                    .font(.system(size: 13, weight: .semibold))
                if !details.isEmpty {
                    Text(details).foregroundStyle(Ink.muted).monospacedDigit()
                        .fixedSize(horizontal: false, vertical: true)
                }
                if usage.over {
                    Text(l.t("Разговор пора сжать: длинный контекст дороже и хуже держит детали.",
                             "Time to condense: a long context costs more and keeps details worse."))
                        .foregroundStyle(Ink.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            option(l.t("Сжать разговор", "Condense the conversation"), "/compact",
                   l.t("Claude перескажет разговор, контекст станет меньше. Ранние подробности останутся только в пересказе.",
                       "Claude summarizes the conversation and the context shrinks. Early details survive only in the summary.")) {
                tab.submit("/compact")
            }
            if tab.spec.agent == .claude {
                option(l.t("Сжать переписку", "Slim the transcript"), "/slim",
                       l.t("Убирает старые скриншоты и длинные выводы из файла сессии, разговор не меняется. Сессия перезапустится.",
                           "Removes old screenshots and long outputs from the session file, the conversation stays. The session restarts.")) {
                    tab.askSlim()
                }
                option(l.t("Все вместе", "Both"), "/slim + /compact",
                       l.t("Сначала /slim, потом сессия откроется и сразу выполнит /compact.",
                           "First /slim, then the session reopens and runs /compact right away.")) {
                    tab.askSlim(compact: true)
                }
            }
            if usage.percent != nil {
                Divider()
                Toggle(isOn: $showPercent) {
                    Text(l.t("Отображать проценты", "Show percentage")).frame(maxWidth: .infinity, alignment: .leading)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
            }
        }
        .font(.system(size: 12))
        .padding(14)
        .frame(width: 340)
        .task {
            if Demo.active {
                facts = ContextFacts(compact: .at(167_000), file: 5_100_000)
                return
            }
            guard let session = tab.sessionId else { return }
            let (spec, size) = (tab.spec, usage.size)
            facts = await Task.detached(priority: .userInitiated) { ContextFacts.read(spec, session: session, size: size) }.value
        }
    }

    private func option(_ title: String, _ command: String, _ detail: String, action: @escaping () -> Void) -> some View {
        Button {
            close()
            action()
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title).fontWeight(.medium).foregroundStyle(Ink.text)
                    Text(command).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint)
                }
                Text(detail).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(8))
    }
}
