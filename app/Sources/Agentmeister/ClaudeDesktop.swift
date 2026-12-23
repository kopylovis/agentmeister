import AppKit
import Foundation

/// Claude Desktop через mihomo, с поясом и языком страны выхода. Приложение на Electron: адрес proxy, языки и регион
/// оно берет из параметров запуска, пояс из TZ. Claude Code внутри него получает proxy из переменных окружения.
///
/// Автообновление Claude Desktop (Squirrel) параметр proxy не слушает и идет на api.anthropic.com напрямую, поэтому
/// без работающего щита (agentmeister proxy shield) кнопка приложение не открывает.
@MainActor
enum ClaudeDesktop {
    static let bundle = "com.anthropic.claudefordesktop"
    static var app: URL? { NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundle) }

    /// С чем запущен процесс: эти настройки он берет только при запуске.
    struct Launch: Codable, Equatable {
        var port: Int
        var zone: String?
        var language: String?
        /// Страна выхода, регион системы для приложения. Nil, если язык оставлен как у Mac.
        var country: String?

        init(port: Int, identity: BrowserIdentity, exit: String?) {
            self.port = port
            zone = identity.zone
            language = identity.language
            country = language == nil ? nil : exit.flatMap {
                $0.range(of: #"^[A-Za-z]{2}\z"#, options: .regularExpression) == nil ? nil : $0.uppercased()
            }
        }

        var arguments: [String] {
            var out = ["--proxy-server=http://127.0.0.1:\(port)",
                       // WebRTC иначе шлет UDP напрямую, мимо proxy
                       "--force-webrtc-ip-handling-policy=disable_non_proxied_udp"]
            if let language {
                let base = language.split(separator: "-").first.map(String.init) ?? language
                out += ["-AppleLanguages", "(\(language))",
                        "-AppleLocale", country.map { "\(base)_\($0)" } ?? language.replacingOccurrences(of: "-", with: "_")]
            }
            return out
        }

        var environment: [String: String] {
            let url = "http://127.0.0.1:\(port)", local = "localhost,127.0.0.1,::1"
            var out = ["HTTPS_PROXY": url, "HTTP_PROXY": url, "https_proxy": url, "http_proxy": url,
                       "NO_PROXY": local, "no_proxy": local]
            if let zone { out["TZ"] = zone }
            if let language {
                let name = language.replacingOccurrences(of: "-", with: "_") + ".UTF-8"
                out["LANG"] = name
                out["LC_ALL"] = name
            }
            return out
        }
    }

    /// Запись о процессе, который запустили мы.
    struct Stamp: Codable, Equatable {
        var pid: pid_t
        var launch: Launch
    }

    static let stampKey = "claudeDesktop.launch"

    /// Запущенный процесс можно оставить: его запустили мы и с теми же настройками.
    nonisolated static func keeps(_ stamp: Stamp?, pid: pid_t, want: Launch) -> Bool {
        stamp == Stamp(pid: pid, launch: want)
    }

    /// Щит держит правила. outdated это скрипт прежней версии, который работает.
    nonisolated static func shielded(_ shield: SettingsData.Proxy.Shield?) -> Bool {
        guard let shield, shield.on else { return false }
        return shield.ok || shield.problem == "outdated"
    }

    private static var busy = false
    private static var ticket: ProxyHold.Ticket?
    private static var watcher: NSObjectProtocol?
    private static var l: L { L(ProxyBrowser.shared.lang) }

    /// Открыть через маршрут сессий Claude: его подписку или каскад.
    static func open(_ state: AppState) {
        guard !Demo.active, !busy, let app, state.proxy?.configured == true else { return }
        busy = true
        let via = state.defaultSubscription(.claude)
        Task {
            defer { busy = false }
            guard await ensureShield() else { return }
            if let problem = await hold(via) {
                alert(l.t("Proxy не поднялся", "The proxy didn't start"), problem)
                return
            }
            // страна выхода могла стать известна только сейчас, когда mihomo поднялся
            let proxy = ProxyBrowser.shared.proxy ?? state.proxy, route = BrowserRoute(via: via)
            guard let port = route.port(proxy) else {
                drop()
                return
            }
            let want = Launch(port: port, identity: BrowserIdentity.of(route, proxy), exit: route.exit(proxy))
            guard await start(app, want) else {
                drop()
                return
            }
        }
    }

    // MARK: щит

    private static func shield() async -> SettingsData.Proxy.Shield? {
        await Backend.json(["proxy", "shield", "--json"])
    }

    private static func ensureShield() async -> Bool {
        if shielded(await shield()) { return true }
        let question = NSAlert()
        question.messageText = l.t("Сначала нужна блокировка", "The block comes first")
        question.informativeText = l.t(
            "Автообновление Claude Desktop не слушает proxy и подключается к Claude напрямую. Это закрывает переключатель \"Блокировать Claude без VPN и proxy\". Он действует на весь Mac, поэтому claude.ai в обычном браузере и прямые сессии без VPN тоже перестанут подключаться. Нужен пароль администратора.",
            "Claude Desktop's updater ignores the proxy and connects to Claude directly. The \"Block Claude without a VPN or proxy\" switch closes that. It covers the whole Mac, so claude.ai in a regular browser and direct sessions stop connecting without a VPN too. Needs the administrator password.")
        question.addButton(withTitle: l.t("Включить и открыть", "Turn on and open"))
        question.addButton(withTitle: l.cancel)
        guard await Question.answer(question) == .alertFirstButtonReturn else { return false }
        let result = await Task.detached { Backend.runForText(["proxy", "shield", "on", "--gui"]) }.value
        if shielded(await shield()) { return true }
        alert(l.t("Блокировка не включилась, Claude Desktop не открыт", "The block didn't turn on, Claude Desktop wasn't opened"), result.text)
        return false
    }

    // MARK: mihomo

    /// Держать mihomo, пока Claude Desktop открыт. Возвращает текст ошибки.
    private static func hold(_ via: String?) async -> String? {
        drop()
        return await withCheckedContinuation { done in
            // держатель умер: запросы приложения получают отказ, следующее нажатие возьмет маршрут снова
            ticket = ProxyHold.shared.acquire(via: via, done: { done.resume(returning: $0) }, lost: { _ in ticket = nil })
        }
    }

    private static func drop() {
        ProxyHold.shared.release(ticket)
        ticket = nil
    }

    // MARK: процесс

    private static func start(_ app: URL, _ want: Launch) async -> Bool {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundle).first {
            let stamp = UserDefaults.standard.data(forKey: stampKey).flatMap { try? JSONDecoder().decode(Stamp.self, from: $0) }
            if keeps(stamp, pid: running.processIdentifier, want: want) {
                running.activate()
                watch(running)
                return true
            }
            let question = NSAlert()
            question.messageText = l.t("Claude Desktop уже запущен с другими настройками", "Claude Desktop is already running with other settings")
            question.informativeText = l.t("Proxy, часовой пояс и язык он берет только при запуске. Задачи, которые в нем сейчас идут, прервутся.",
                                           "It takes the proxy, time zone and language only when it starts. Tasks running in it now will stop.")
            question.addButton(withTitle: l.t("Перезапустить через proxy", "Restart through the proxy"))
            question.addButton(withTitle: l.cancel)
            guard await Question.answer(question) == .alertFirstButtonReturn else { return false }
            running.terminate()
            for _ in 0..<75 where !running.isTerminated { try? await Task.sleep(for: .milliseconds(200)) }
            guard running.isTerminated else {
                alert(l.t("Claude Desktop не закрылся", "Claude Desktop didn't quit"),
                      l.t("Закрой его сам и нажми кнопку еще раз.", "Quit it yourself and press the button again."))
                return false
            }
        }
        let config = NSWorkspace.OpenConfiguration()
        config.arguments = want.arguments
        config.environment = want.environment
        do {
            let started = try await NSWorkspace.shared.openApplication(at: app, configuration: config)
            UserDefaults.standard.set(try? JSONEncoder().encode(Stamp(pid: started.processIdentifier, launch: want)), forKey: stampKey)
            watch(started)
            return true
        } catch {
            alert(l.t("Claude Desktop не открылся", "Claude Desktop didn't open"), error.localizedDescription)
            return false
        }
    }

    /// Отпустить mihomo, когда Claude Desktop закрыли.
    private static func watch(_ running: NSRunningApplication) {
        let center = NSWorkspace.shared.notificationCenter, pid = running.processIdentifier
        if let watcher { center.removeObserver(watcher) }
        watcher = center.addObserver(forName: NSWorkspace.didTerminateApplicationNotification, object: nil, queue: .main) { note in
            let ended = (note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            guard ended == pid else { return }
            MainActor.assumeIsolated {
                if let watcher { NSWorkspace.shared.notificationCenter.removeObserver(watcher) }
                watcher = nil
                drop()
            }
        }
    }

    private static func alert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        Question.later { alert.runModal() }
    }
}
