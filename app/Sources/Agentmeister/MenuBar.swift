import AppKit
import Combine
import SwiftUI

/// Значок Agentmeister в строке меню и его панель: открытые сессии, proxy, host-run и быстрые действия.
/// Показ включается в Настройках > Основные, по умолчанию включен.
enum MenuBarPrefs {
    static let showKey = "menuBar.show"
    /// Закрытое окно не завершает приложение, пока есть значок в строке меню: агенты работают дальше, значок
    /// в Dock пропадает до следующего открытия окна. По умолчанию включено.
    static let keepRunningKey = "app.keepRunningWhenClosed"

    static var keepsRunning: Bool {
        let d = UserDefaults.standard
        return (d.object(forKey: keepRunningKey) as? Bool ?? true) && (d.object(forKey: showKey) as? Bool ?? true)
    }
}

/// Сводное состояние сессий для значка: ждущая важнее работающей, работающая важнее простоя.
enum MenuBarStatus: Equatable {
    case idle, busy, waiting

    /// Этот Mac и тот, которым управляет окно: ждет любой из них, значок тоже ждет.
    static func sum(_ statuses: [String?]) -> MenuBarStatus {
        // оборвавшийся ход тоже ждет человека
        switch SessionDot.summary(statuses) {
        case "waiting", "failed": .waiting
        case "busy": .busy
        default: .idle
        }
    }

    @MainActor
    static func of(_ workspace: Workspace, other: MenuBarStatus = .idle) -> MenuBarStatus {
        let (tabs, others) = workspace.openSessions()
        // реестр Claude Code знает и наши вкладки, поэтому статусы берутся и из него: вкладка узнает свой статус
        // только после sync, а значок перерисовывается по новому состоянию сразу
        let statuses = tabs.map(\.shownStatus) + others.map(\.status) + LiveSessions.shared.list.map(\.status)
        let here = sum(statuses)
        return here == .waiting || other == .waiting ? .waiting : here == .busy || other == .busy ? .busy : .idle
    }

    /// Значок для строки меню, готовый для каждого статуса.
    var image: NSImage {
        switch self {
        case .idle: return MenuBarGlyph.idle
        case .busy: return MenuBarGlyph.busy
        case .waiting: return MenuBarGlyph.waiting
        }
    }
}

/// Глиф иконки приложения (буква "a" со стрелкой терминала) шаблоном для строки меню. Контур снят с
/// share/agentmeister/icon.png (1024 px, глиф в рамке 225...795 по x и 243...758 по y). В свободном срезанном
/// углу справа сверху точка статуса, кольцо, пока агент пишет, и залитая, когда агент ждет ответа.
enum MenuBarGlyph {
    static let idle = make(.idle)
    static let busy = make(.busy)
    static let waiting = make(.waiting)
    /// Кадры спиннера, пока агент пишет: дуга в 270 градусов поворачивается на 30 градусов за кадр.
    static let spinner = (0..<12).map { make(.busy, spin: CGFloat($0) * 30) }

    private static let outline: [CGPoint] = [
        (360, 243), (638, 243), (752, 378), (752, 683), (795, 683), (795, 757), (585, 757), (585, 712), (532, 758),
        (225, 758), (225, 547), (330, 445), (575, 445), (575, 390), (236, 390),
    ].map { CGPoint(x: $0.0, y: $0.1) }
    private static let chevron: [CGPoint] = [
        (371, 500), (434, 500), (518, 585), (434, 673), (371, 673), (450, 585),
    ].map { CGPoint(x: $0.0, y: $0.1) }

    private static func make(_ status: MenuBarStatus, spin: CGFloat? = nil) -> NSImage {
        // поля по бокам шире, чем у стандартных значков: глиф 15 pt в ширину внутри 24 pt
        let size = NSSize(width: 24, height: 18)
        let scale: CGFloat = 14 / 515
        let origin = CGPoint(x: (size.width - 570 * scale) / 2, y: (size.height - 515 * scale) / 2)
        func point(_ p: CGPoint) -> CGPoint {
            CGPoint(x: origin.x + (p.x - 225) * scale, y: origin.y + (p.y - 243) * scale)
        }
        let image = NSImage(size: size, flipped: true) { _ in
            let path = NSBezierPath()
            path.windingRule = .evenOdd
            for shape in [outline, chevron] {
                path.move(to: point(shape[0]))
                shape.dropFirst().forEach { path.line(to: point($0)) }
                path.close()
            }
            NSColor.black.setFill()
            path.fill()
            if status != .idle, let context = NSGraphicsContext.current {
                // правый верхний угол рамки, над срезом глифа: зазор вокруг точки глиф почти не задевает
                let center = CGPoint(x: size.width - 2.8, y: 2.9)
                let radius: CGFloat = 2.5, gap: CGFloat = 1
                context.compositingOperation = .clear
                NSBezierPath(ovalIn: NSRect(x: center.x - radius - gap, y: center.y - radius - gap,
                                            width: (radius + gap) * 2, height: (radius + gap) * 2)).fill()
                context.compositingOperation = .sourceOver
                let dot = NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)
                if status == .waiting {
                    NSBezierPath(ovalIn: dot).fill()
                } else if let spin {
                    // flipped: углы идут по часовой стрелке, поворот кадра тоже по часовой
                    let arc = NSBezierPath()
                    arc.appendArc(withCenter: center, radius: radius - 0.6, startAngle: spin, endAngle: spin + 270)
                    arc.lineWidth = 1.3
                    arc.lineCapStyle = .round
                    NSColor.black.setStroke()
                    arc.stroke()
                } else {
                    let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 0.6, dy: 0.6))
                    ring.lineWidth = 1.2
                    NSColor.black.setStroke()
                    ring.stroke()
                }
            }
            return true
        }
        image.isTemplate = true
        return image
    }
}

/// Экран включен и сессия пользователя активна. Пока дисплей спит или Mac заблокирован, значок никто не видит,
/// и спиннер в строке меню незачем крутить.
@MainActor
final class ScreenAwake: ObservableObject {
    static let shared = ScreenAwake()
    @Published private(set) var awake = true
    private var observers: [NSObjectProtocol] = []

    private init() {
        let center = NSWorkspace.shared.notificationCenter
        let pairs: [(Notification.Name, Bool)] = [(NSWorkspace.screensDidSleepNotification, false), (NSWorkspace.screensDidWakeNotification, true),
                                                  (NSWorkspace.sessionDidResignActiveNotification, false), (NSWorkspace.sessionDidBecomeActiveNotification, true)]
        for (name, value) in pairs {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated {
                    if ScreenAwake.shared.awake != value { ScreenAwake.shared.awake = value }
                }
            })
        }
    }
}

/// Значок в строке меню. Свой вид с наблюдаемыми объектами: метка MenuBarExtra иначе не узнает о смене статуса.
struct MenuBarLabel: View {
    @ObservedObject var backend: Backend
    @ObservedObject private var liveSessions = LiveSessions.shared
    @ObservedObject private var marks = TabMarks.shared
    @ObservedObject var workspace: Workspace
    /// Кадр спиннера. Таймер идет, только пока агент пишет, и 4 раза в секунду: каждый кадр AppKit перерисовывает
    /// значок на каждом мониторе, при 8 кадрах это было около 5% времени главного потока.
    @State private var frame = 0
    @State private var ticker: AnyCancellable?
    @ObservedObject private var screen = ScreenAwake.shared
    @ObservedObject private var mode = RemoteMacMode.shared
    @ObservedObject private var alerts = RemoteMacMode.shared.alerts
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        let status = MenuBarStatus.of(workspace, other: alerts.unseen.isEmpty ? mode.menuStatus : .waiting)
        let l = L(backend.state.lang)
        Image(nsImage: status == .busy ? MenuBarGlyph.spinner[frame % MenuBarGlyph.spinner.count] : status.image)
            .accessibilityLabel("Agentmeister, " + (status == .waiting ? l.waiting : status == .busy ? l.working : l.idle))
            .onAppear {
                spin(status == .busy && screen.awake)
                // значок живет и без окон: через него горячая клавиша открывает закрытое главное окно
                Workspace.openMainWindow = { [openWindow] in openWindow(id: "main") }
            }
            .onChange(of: status == .busy && screen.awake) { spin(status == .busy && screen.awake) }
    }

    private func spin(_ on: Bool) {
        if !on {
            ticker = nil
            return
        }
        guard ticker == nil else { return }
        // допуск дает системе объединить пробуждения с другими таймерами, кадр на 50 мс позже не заметен
        ticker = Timer.publish(every: 0.25, tolerance: 0.05, on: .main, in: .common).autoconnect().sink { _ in
            frame = (frame + 1) % MenuBarGlyph.spinner.count
        }
    }
}

/// Панель значка: шириной 300, сессии сверху (ждущие первыми), под ними proxy, host-run и кнопки. Показывает тот же Mac,
/// что и окно: пока оно управляет другим, сверху его вкладки, а этот Mac сжат в одну строку.
struct MenuBarPanel: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject private var liveSessions = LiveSessions.shared
    @ObservedObject private var marks = TabMarks.shared
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    @Environment(\.openWindow) private var openWindow
    @Environment(\.openSettings) private var openSettings
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var mode = RemoteMacMode.shared

    /// Агенты со свернутыми подзадачами и агенты, у которых показаны все подзадачи, а не первые три.
    @State private var collapsed: Set<UUID> = []
    @State private var showAll: Set<UUID> = []

    var l: L { L(backend.state.lang) }

    /// Подзадач под агентом видно сразу, остальные прячутся в строку "еще N".
    private static let subtaskLimit = 3

    /// Строка списка: вкладка этого окна или сессия из реестра, открытая в другом окне. У вкладки агента
    /// с подзадачами они идут следом, ждущие ответа первыми.
    private struct Entry: Identifiable {
        let id: String
        let tab: TerminalTab?
        let live: AppState.Live?
        let status: String?
        var subtasks: [TerminalTab] = []
    }

    private var entries: [Entry] {
        let (tabs, others) = workspace.openSessions()
        let open = Set(tabs.map(\.id))
        // подзадача, чей агент открыт, идет под ним; группа встает по самому важному статусу в ней
        let list = tabs.filter { tab in tab.spec.parent.map { !open.contains($0) } ?? true }.map { tab -> Entry in
            let subtasks = tabs.filter { $0.spec.parent == tab.id }.enumerated()
                .sorted { (SessionDot.rank($0.element.shownStatus), $0.offset) < (SessionDot.rank($1.element.shownStatus), $1.offset) }.map(\.element)
            let status = ([tab.shownStatus] + subtasks.map(\.shownStatus)).min { SessionDot.rank($0) < SessionDot.rank($1) } ?? nil
            return Entry(id: "tab-" + tab.id.uuidString, tab: tab, live: nil, status: status, subtasks: subtasks)
        }
            + others.enumerated().map { index, live in
                // одна сессия бывает открыта в двух окнах сразу: id из сессии и pid, без pid из номера
                Entry(id: "live-\(live.sessionId ?? "")-" + (live.pid.map { String($0) } ?? "n\(index)"),
                      tab: nil, live: live, status: live.status)
            }
        // сортировка устойчивая: внутри одного статуса порядок вкладок как в окне
        return list.enumerated().sorted { a, b in
            (SessionDot.rank(a.element.status), a.offset) < (SessionDot.rank(b.element.status), b.offset)
        }.map(\.element)
    }

    /// "открыто 3, ждет 1" справа в заголовке.
    static func summary(open: Int, waiting: Int, _ l: L) -> String {
        l.t("открыто \(open)", "\(open) open") + (waiting > 0 ? l.t(waiting == 1 ? ", ждет 1" : ", ждут \(waiting)", ", \(waiting) waiting") : "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let session = mode.session {
                RemoteMenuSessions(session: session, l: l) { tab in
                    if let tab { mode.select(tab) }
                    showMain()
                }
                VStack(spacing: 2) {
                    thisMacRow
                    OtherMacLines(l: l, enter: enter)
                }
            } else {
                thisMac
            }
            actions
        }
        .padding(12)
        .frame(width: 300)
    }

    private func enter(_ mac: RemoteMac) {
        showMain()
        mode.enter(mac)
    }

    /// Этот Mac одной строкой, клик возвращает к нему окно.
    private var thisMacRow: some View {
        let items = entries
        let all = items.flatMap { $0.tab == nil ? [$0.status] : [$0.tab?.shownStatus] + $0.subtasks.map(\.shownStatus) }
        let waiting = all.filter { $0 == "waiting" || $0 == "failed" }.count, busy = all.filter { $0 == "busy" }.count
        return MenuBarLine(dot: waiting > 0 ? Ink.amberDot : busy > 0 ? SessionDot.busy : Ink.dotOff, glow: waiting + busy > 0, icon: "laptopcomputer",
                           title: l.t("Этот Mac", "This Mac"),
                           trailing: waiting > 0 ? l.t("ждут ответа: \(waiting)", "\(waiting) waiting") : busy > 0 ? l.t("работают: \(busy)", "\(busy) working")
                               : items.isEmpty ? l.t("вкладок нет", "no tabs") : l.t("открыто \(items.count)", "\(items.count) open"),
                           tint: Ink.muted, trailingTint: waiting > 0 ? Ink.amber : Ink.faint,
                           help: l.t("Вернуть окно на этот Mac", "Switch the window back to this Mac")) {
            mode.leave()
            showMain()
        }
    }

    @ViewBuilder
    private var thisMac: some View {
        let items = entries
        // ждущие считаются вместе с подзадачами, а "открыто" считает только агентов
        let waiting = items.map { entry in
            (entry.tab.map { $0.needsYou ? 1 : 0 } ?? (entry.status == "waiting" ? 1 : 0)) + entry.subtasks.filter(\.needsYou).count
        }.reduce(0, +)
        HStack(spacing: 8) {
            Text("Agentmeister").font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text)
            Spacer()
            if !items.isEmpty {
                Text(Self.summary(open: items.count, waiting: waiting, l))
                    .font(.system(size: 11))
                    .foregroundStyle(waiting > 0 ? Ink.amber : Ink.faint)
            }
        }
        .padding(.horizontal, 4)

        sessions(items)

        VStack(spacing: 2) {
            OtherMacLines(l: l, enter: enter)
            proxyRow
            hostRunRow
            RemoteMenuRow(l: l) { openSettingsPane("remote") }
        }
    }

    // MARK: Сессии

    @ViewBuilder
    private func sessions(_ items: [Entry]) -> some View {
        if items.isEmpty {
            Text(l.noTabs)
                .font(.system(size: 12))
                .foregroundStyle(Ink.muted)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
        } else {
            let list = VStack(spacing: 2) {
                ForEach(items) { entry in
                    if let tab = entry.tab {
                        let open = !collapsed.contains(tab.id)
                        MenuBarTabRow(tab: tab, subtasks: entry.subtasks.count, expanded: open,
                                      toggle: { if open { collapsed.insert(tab.id) } else { collapsed.remove(tab.id) } }) { focus(tab) }
                        if open && !entry.subtasks.isEmpty {
                            let all = showAll.contains(tab.id) || entry.subtasks.count <= Self.subtaskLimit + 1
                            let shown = all ? entry.subtasks : Array(entry.subtasks.prefix(Self.subtaskLimit))
                            ForEach(Array(shown.enumerated()), id: \.element.id) { index, sub in
                                MenuBarSubtaskRow(tab: sub, last: all && index == shown.count - 1) { focus(sub) }
                            }
                            if !all {
                                MenuBarMoreRow(count: entry.subtasks.count - shown.count, l: l) { showAll.insert(tab.id) }
                            }
                        }
                    } else if let live = entry.live {
                        liveRow(live)
                    }
                }
            }
            .padding(4)
            .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
            let rows = items.count + items.map { $0.tab.map { collapsed.contains($0.id) } == true ? 0 : min($0.subtasks.count, Self.subtaskLimit + 1) }.reduce(0, +)
            if rows > 8 {
                ScrollView { list }.frame(height: 8 * 40 + 8)
            } else {
                list
            }
        }
    }

    /// Сессия в iTerm2, Terminal или другом окне: вкладки у нее здесь нет, клик открывает экран ее проекта.
    private func liveRow(_ live: AppState.Live) -> some View {
        let project = live.cwd.flatMap { backend.state.project(containing: $0) }
        let saved = backend.state.session(id: live.sessionId)
        let title = saved?.title.isEmpty == false ? saved!.title : (live.name?.isEmpty == false ? live.name! : l.untitled)
        return MenuBarRow(status: live.status, agent: .claude, title: title,
                          detail: [project?.name ?? live.cwd.map(tilde), l.statusTitle(live.status)].compactMap { $0 }.joined(separator: " · "),
                          elsewhere: true,
                          help: l.t("Открыта в другом окне", "Open in another window")) {
            showMain()
            if let project { ui.projectScreen = project.path }
        }
    }

    private func focus(_ tab: TerminalTab) {
        workspace.show(tab)
        showMain()
    }

    // MARK: Proxy и host-run

    private var proxyRow: some View {
        let p = backend.state.proxy
        let running = p?.running == true
        let route = [p?.exit, p?.protocol].compactMap { $0 }.joined(separator: " · ")
        let title = p?.configured != true ? l.proxyOff : route.isEmpty ? "proxy" : route
        let state = p?.configured != true ? l.t("настроить", "set up")
            : running ? l.t("работает", "running") : l.t("ждет сессию", "idle")
        return MenuBarLine(dot: running ? Ink.tealDot : p?.configured == true ? Ink.amberDot : Ink.dotOff, glow: p?.configured == true,
                           icon: "shield", title: title, trailing: state, tint: running ? Ink.teal : Ink.muted,
                           help: [p?.node, p?.ip].compactMap { $0 }.joined(separator: " · ")) {
            openSettingsPane("proxy")
        }
    }

    @ViewBuilder
    private var hostRunRow: some View {
        if let h = backend.state.hostRun {
            MenuBarLine(dot: h.dot, icon: "terminal",
                        title: h.status(l),
                        trailing: h.running ? l.commands(h.commands) : "", tint: h.running ? Ink.teal : Ink.muted,
                        help: h.log ?? "") {
                openSettingsPane("proxy")
            }
        }
    }

    // MARK: Кнопки

    /// Главное действие кнопкой на всю ширину, под линией тихая строка: окно и настройки слева, выход справа.
    private var actions: some View {
        VStack(spacing: 8) {
            Button {
                showMain()
                Workspace.openSheet {
                    if mode.active { return mode.askNewSession() }
                    ui.newSessionProject = workspace.projectInFront
                    ui.showNewSession = true
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "plus").font(.system(size: 11, weight: .semibold))
                    Text(mode.mac.map { l.t("Новая сессия на \($0.name)", "New session on \($0.name)") } ?? l.newSession)
                        .font(.system(size: 12, weight: .medium)).lineLimit(1).truncationMode(.middle)
                }
                .padding(.horizontal, 12)
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background(Capsule().fill(Color.accentColor).shadow(color: .black.opacity(0.25), radius: 4, y: 2))
                .contentShape(Capsule())
            }
            .buttonStyle(.hoverCapsule(.brighten))
            .disabled(mode.disabled(.newSession))
            .opacity(mode.disabled(.newSession) ? 0.5 : 1)
            .help(mode.connected && mode.disabled(.newSession) ? RemoteMacText.limited(l) : "")
            .padding(.top, 2)

            Rectangle().fill(Ink.hairline).frame(height: 1).padding(.horizontal, 4)

            // четыре кнопки поровну, значок над подписью: в одну строку подписи не помещались и обрезались
            HStack(spacing: 2) {
                MenuBarFooterButton(icon: "macwindow", title: l.t("Окно", "Window")) { showMain() }
                MenuBarFooterButton(icon: "gearshape", title: l.t("Настройки", "Settings")) { openSettingsPane(nil) }
                // окно браузера сразу на выбранном маршруте, без главного окна и листа
                let proxy = backend.state.proxy
                let routes = BrowserRoute.choices(proxy, chrome: false)
                if mode.active {
                    MenuBarFooterButton(icon: "globe", title: l.t("Браузер", "Browser")) {
                        showMain()
                        Workspace.openSheet { mode.askBrowser() }
                    }
                    .disabled(mode.disabled(.browser))
                    .opacity(mode.disabled(.browser) ? 0.5 : 1)
                } else if !routes.isEmpty {
                    Menu {
                        ForEach(routes, id: \.self) { route in
                            Button(route.label(l, proxy)) {
                                dismiss()
                                BrowserLauncher.open(nil, chrome: false, route: route, proxy: proxy)
                            }
                            .disabled(route.blocked(proxy))
                        }
                    } label: {
                        MenuBarFooterLabel(icon: "globe", title: l.t("Браузер", "Browser"), hover: false)
                    }
                    .menuStyle(.button)
                    .menuIndicator(.hidden)
                    .buttonStyle(.hover(8))
                    .frame(maxWidth: .infinity)
                    .help(l.t("Браузер через proxy", "Proxy browser"))
                }
                MenuBarFooterButton(icon: "power", title: l.t("Выйти", "Quit")) {
                    dismiss()
                    // вопрос "закрыть идущие сессии?" должен встать впереди, а не за другим приложением
                    NSApp.activate()
                    AppDelegate.quit()
                }
            }
        }
    }

    /// Главное окно вперед. openWindow на случай, если окно закрыли, а приложение живет ради Настроек.
    private func showMain() {
        dismiss()
        openWindow(id: "main")
        Workspace.bringMainWindowForward()
    }

    private func openSettingsPane(_ section: String?) {
        dismiss()
        if let section { UserDefaults.standard.set(section, forKey: "settingsSection") }
        openSettings()
        NSApp.activate()
    }
}

/// Строка вкладки: следит за самой вкладкой, чтобы статус и заголовок менялись на ходу. У агента
/// с подзадачами справа их число со стрелкой, клик по ней сворачивает и разворачивает группу.
private struct MenuBarTabRow: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var tab: TerminalTab
    var subtasks = 0
    var expanded = true
    var toggle: () -> Void = {}
    let action: () -> Void

    var body: some View {
        let l = L(backend.state.lang)
        let saved = backend.state.session(id: tab.sessionId)
        MenuBarRow(status: tab.shownStatus, agent: tab.spec.agent,
                   title: saved?.title.isEmpty == false ? saved!.title : tab.title,
                   detail: tab.spec.projectName + " · " + (tab.spec.agent != .claude && tab.shownStatus == nil ? l.t("открыта", "open")
                       : tab.cutOff?.reason(l) ?? l.statusTitle(tab.shownStatus)),
                   elsewhere: false, help: "", reserve: subtasks > 0 ? 44 : 0, action: action)
            .overlay(alignment: .trailing) {
                if subtasks > 0 {
                    Button(action: toggle) {
                        HStack(spacing: 4) {
                            Text("\(subtasks)").font(.system(size: 11, weight: .semibold)).monospacedDigit()
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                                .rotationEffect(.degrees(expanded ? 0 : -90))
                        }
                        .foregroundStyle(Ink.text2)
                        .padding(.horizontal, 8)
                        .frame(height: 22)
                        .background(Capsule().fill(Ink.chip))
                        .contentShape(Capsule())
                    }
                    .buttonStyle(.hoverCapsule())
                    .padding(.trailing, 8)
                    .help(expanded ? l.t("Свернуть подзадачи", "Collapse subtasks") : l.t("Показать подзадачи", "Show subtasks"))
                }
            }
    }
}

/// Подзадача под агентом: линия дерева, состояние, имя и "ветка · статус".
private struct MenuBarSubtaskRow: View {
    @Environment(\.appLang) private var lang
    @ObservedObject var tab: TerminalTab
    /// Последняя в группе: линия дерева заканчивается уголком.
    let last: Bool
    let action: () -> Void

    var body: some View {
        let l = L(lang)
        let parts = tab.spec.projectName.components(separatedBy: " · ")
        let branch = parts.count > 1 ? parts.last! : nil
        let status = tab.open ? l.statusTitle(tab.shownStatus) : l.t("готово", "done")
        MenuBarSubtask(title: tab.title, detail: [branch, status].compactMap { $0 }.joined(separator: " · "), status: tab.shownStatus,
                       running: tab.open, last: last, action: action)
    }
}

struct MenuBarSubtask: View {
    let title: String
    let detail: String
    let status: String?
    let running: Bool
    let last: Bool
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                TreeLine(last: last).frame(width: 14, height: 32)
                Group {
                    if !running {
                        Image(systemName: "checkmark").font(.system(size: 8, weight: .bold)).foregroundStyle(Ink.teal)
                    } else {
                        SessionDot(status: status, size: 6)
                    }
                }
                .frame(width: 8)
                VStack(alignment: .leading, spacing: 0) {
                    Text(title).font(.system(size: 12)).foregroundStyle(Ink.text).lineLimit(1)
                    Text(detail)
                        .font(.system(size: 10.5))
                        .foregroundStyle(Ink.status(status, Ink.muted))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
            }
            .padding(.leading, 14)
            .padding(.trailing, 8)
            .frame(height: 32)
            .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Ink.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityElement(children: .combine)
    }
}

/// "еще N" под тремя первыми подзадачами: раскрывает весь список.
struct MenuBarMoreRow: View {
    let count: Int
    let l: L
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                TreeLine(last: true).frame(width: 14, height: 24)
                Text(l.t("еще \(count)", "\(count) more")).font(.system(size: 11)).foregroundStyle(Ink.muted)
                Spacer()
            }
            .padding(.leading, 14)
            .frame(height: 24)
            .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Ink.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
    }
}

/// Линия дерева слева от подзадачи: вертикаль от агента и отвод вправо, у последней уголок.
private struct TreeLine: View {
    let last: Bool

    var body: some View {
        GeometryReader { geo in
            Path { p in
                let x: CGFloat = 4, mid = geo.size.height / 2
                p.move(to: CGPoint(x: x, y: 0))
                p.addLine(to: CGPoint(x: x, y: last ? mid - 4 : geo.size.height))
                if last {
                    p.addQuadCurve(to: CGPoint(x: x + 4, y: mid), control: CGPoint(x: x, y: mid))
                } else {
                    p.move(to: CGPoint(x: x, y: mid))
                }
                p.addLine(to: CGPoint(x: geo.size.width, y: mid))
            }
            .stroke(Ink.hairline, lineWidth: 1.2)
        }
    }
}

/// Строка сессии: точка статуса, значок агента, заголовок и "проект · статус". Подсветка под курсором.
struct MenuBarRow: View {
    let status: String?
    /// nil: терминал.
    let agent: LaunchSpec.Agent?
    let title: String
    let detail: String
    let elsewhere: Bool
    let help: String
    /// Место справа под кнопку поверх строки, например число подзадач: заголовок под нее не заходит.
    var reserve: CGFloat = 0
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                SessionDot(status: status, size: 7)
                AgentBadge(agent: agent, size: 16)
                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Ink.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Text(detail)
                        .font(.system(size: 11))
                        .foregroundStyle(Ink.status(status, Ink.muted))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 4)
                if elsewhere {
                    Image(systemName: "macwindow.on.rectangle").font(.system(size: 10)).foregroundStyle(Ink.faint)
                }
                if reserve > 0 { Color.clear.frame(width: reserve) }
            }
            .padding(.horizontal, 8)
            .frame(height: 38)
            .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Ink.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
        .accessibilityElement(children: .combine)
    }
}

/// Строка состояния под списком: точка, значок, текст и справа короткое состояние. Клик ведет в настройки.
struct MenuBarLine: View {
    let dot: Color
    var glow = true
    let icon: String
    let title: String
    let trailing: String
    let tint: Color
    var trailingTint = Ink.faint
    let help: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                GlowDot(color: dot, glow: glow, size: 6)
                Image(systemName: icon).font(.system(size: 11, weight: .medium)).foregroundStyle(tint)
                Text(title).font(.system(size: 12, weight: .medium)).foregroundStyle(tint).lineLimit(1)
                Spacer(minLength: 4)
                Text(trailing).font(.system(size: 11)).foregroundStyle(trailingTint).lineLimit(1)
                Image(systemName: "chevron.right").font(.system(size: 9, weight: .semibold)).foregroundStyle(Ink.faint)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 9).fill(hover ? Ink.hover : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(help)
    }
}

/// Тихая кнопка нижней строки панели: значок и подпись, подсветка под курсором.
private struct MenuBarFooterButton: View {
    let icon: String
    let title: String
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            MenuBarFooterLabel(icon: icon, title: title, hover: hover)
                .background(RoundedRectangle(cornerRadius: 8).fill(hover ? Ink.hover : .clear))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity)
        .onHover { hover = $0 }
    }
}

/// Значок над подписью, на всю долю строки.
private struct MenuBarFooterLabel: View {
    let icon: String
    let title: String
    let hover: Bool

    var body: some View {
        VStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 13, weight: .medium)).frame(height: 16)
            Text(title).font(.system(size: 11)).lineLimit(1).minimumScaleFactor(0.85)
        }
        .foregroundStyle(hover ? Ink.text : Ink.muted)
        .frame(maxWidth: .infinity)
        .frame(height: 44)
    }
}

/// Строка удаленного доступа в панели: видна, когда он включен. Нажатие открывает его раздел настроек, там же
/// выключатель.
private struct RemoteMenuRow: View {
    @ObservedObject private var bridge = RemoteBridge.shared
    let l: L
    let open: () -> Void

    var body: some View {
        if bridge.status != .off {
            let online = bridge.status == .online
            MenuBarLine(dot: online ? Ink.tealDot : Ink.amberDot, glow: true, icon: "iphone",
                        title: l.t("Телефон", "Phone"),
                        trailing: online ? (bridge.live > 0 ? l.t("на связи: \(bridge.live)", "connected: \(bridge.live)") : l.t("ждет", "ready"))
                            : l.t("нет связи", "offline"),
                        tint: online ? Ink.teal : Ink.muted, help: l.t("Удаленный доступ с телефона", "Remote access from the phone"),
                        action: open)
        }
    }
}
