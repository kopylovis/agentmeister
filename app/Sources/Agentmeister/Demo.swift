import AppKit
import Foundation

/// Демо для скриншотов README: Agentmeister --demo <папка> [--scene main|new-session|project|settings]
/// [--demo-lang ru]. С --demo-lang файлы сначала ищутся в подпапке языка (ru/app-state.json и т. п.).
/// В отладочной сборке, а в release только собранной с -Xswiftc -DDEMO_IN_RELEASE (для замеров
/// производительности, host-run agentmeister-app-bench-build). Вместо agentmeister ответы берутся из JSON в папке: app-state.json (проекты,
/// сессии, proxy с выдуманными данными), app-state-settings.json и т. п. по первым двум аргументам команды.
/// Вкладки описаны в tabs.json, вместо агента в каждой печатается текст из своего файла. Настоящие ~/.claude и
/// ~/.config/agentmeister не читаются, tabs.json, front.json и focus.json настоящего приложения не пишутся, обновления,
/// горячая клавиша и мастер первого запуска выключены. Снимки делает docs/screenshots/shoot.py.
enum Demo {
    #if DEBUG || DEMO_IN_RELEASE
    static let dir: String? = argument("--demo").map { ($0 as NSString).expandingTildeInPath }
    #else
    static let dir: String? = nil
    #endif
    static var active: Bool { dir != nil }

    /// --demo у сборки, где демо нет: выходим сразу. Иначе приложение пошло бы как настоящее, прочитало и
    /// переписало бы tabs.json и открыло бы сессии, которые идут в настоящем окне рядом.
    static func refuseIfUnavailable() {
        guard dir == nil, CommandLine.arguments.contains("--demo") else { return }
        FileHandle.standardError.write(Data("Agentmeister: --demo works only in a Debug build or one built with -DDEMO_IN_RELEASE\n".utf8))
        exit(2)
    }
    static let scene = argument("--scene") ?? "main"
    static let lang = argument("--demo-lang")
    /// --demo-churn: статусы сессий вкладок Claude меняются раз в 2 секунды, как у работающих агентов. Для замеров
    /// производительности: без этого в демо Backend ничего не публикует, и перерисовки от смены статусов не видны.
    static let churn = active && CommandLine.arguments.contains("--demo-churn")

    private static func argument(_ name: String) -> String? {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: name), i + 1 < args.count else { return nil }
        return args[i + 1]
    }

    /// Ответ вместо agentmeister <args>: файл по первым двум аргументам, app-state-settings.json для
    /// "app-state settings". Остальные команды в демо ничего не делают.
    static func response(_ args: [String]) -> Result<Data, Error> {
        guard let dir else { return .failure(CocoaError(.featureUnsupported)) }
        let name = args.prefix(2).filter { !$0.hasPrefix("-") }.joined(separator: "-") + ".json"
        guard let path = file(name), let data = FileManager.default.contents(atPath: path) else {
            return .failure(CocoaError(.fileNoSuchFile))
        }
        return .success(scene.hasPrefix("onboarding") && scene.hasSuffix("-new") ? newMac(data) : data)
    }

    /// Сцены onboarding-…-new: Mac, на котором еще нет ни proxy, ни Codex с Antigravity.
    private static func newMac(_ data: Data) -> Data {
        guard var state = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return data }
        if var proxy = state["proxy"] as? [String: Any] {
            proxy["configured"] = false
            state["proxy"] = proxy
        }
        for agent in ["codex", "agy"] where state[agent] is [String: Any] { state[agent] = ["installed": false] }
        return (try? JSONSerialization.data(withJSONObject: state)) ?? data
    }

    /// Вывод команды для листа CommandSheet: сцены command-running, command-done (proxy test) и
    /// command-failed (установка Codex). Текст на языке демо.
    static func commandOutput(_ args: [String]) -> (String, Int32) {
        let ru = lang == "ru"
        if args == ["proxy", "test", "--strict"] {
            return (ru ? "✓ прямой TCP на :443 закрыт\n✓ прямой TCP на :22 закрыт\n✓ прямой DNS по UDP закрыт\n✓ DNS системы закрыт, имена разрешает сервер proxy\n✓ localhost разрешается\n✓ выход через proxy: 203.0.113.24 (KZ)\n✓ ssh идет через обертку strict-bin\n✓ SSH через SOCKS mihomo доходит до github.com\nСтрогий режим работает.\n"
                       : "✓ direct TCP to :443 is closed\n✓ direct TCP to :22 is closed\n✓ direct DNS over UDP is closed\n✓ the system DNS is closed, the proxy server resolves names\n✓ localhost resolves\n✓ exit via proxy: 203.0.113.24 (KZ)\n✓ ssh goes through the strict-bin wrapper\n✓ SSH via mihomo's SOCKS reaches github.com\nStrict mode works.\n", 0)
        }
        if args.starts(with: ["proxy", "test"]) {
            let head = ru
                ? "✓ настроен: ~/.config/agentmeister/proxy/config.yaml, порт 17890\n✓ mihomo 1.19.34 из Homebrew\n✓ mihomo запущен (pid 81091), сессий через proxy 2\n✓ сторож сети запущен\n  При запуске mihomo взял сервер kz-almaty-1, протокол vless\n"
                : "✓ set up: ~/.config/agentmeister/proxy/config.yaml, port 17890\n✓ mihomo 1.19.34 from Homebrew\n✓ mihomo is running (pid 81091), proxied sessions 2\n✓ the network watcher is running\n  At start mihomo used server kz-almaty-1, protocol vless\n"
            if scene == "command-running" { return (head, 0) }
            return (head + (ru ? "✓ напрямую не открылось, через proxy 203.0.113.24 (KZ)\n"
                               : "✓ direct didn't open, via proxy 203.0.113.24 (KZ)\n"), 0)
        }
        if args.starts(with: ["notify", "telegram", "setup"]) {
            if scene == "telegram-shared" && !args.contains("--force") {
                return (ru ? "! Этот же бот настроен в плагине Telegram для Claude Code\nНе подключил. Подключить все равно: --force\n"
                           : "! The same bot is set up in the Telegram plugin for Claude Code\nNot connected. To connect anyway: --force\n", 3)
            }
            return ((ru ? "Подключаю уведомления в Telegram.\n✓ бот @mnrh_alerts_bot\n  3. Открываю https://t.me/mnrh_alerts_bot?start=7f3a9c21\n"
                        : "Connecting Telegram notifications.\n✓ bot @mnrh_alerts_bot\n  3. Opening https://t.me/mnrh_alerts_bot?start=7f3a9c21\n"), 0)
        }
        if args.last == "install" {
            return ("brew install codex\n==> Fetching downloads for: codex\n==> Downloading https://ghcr.io/v2/homebrew/core/codex/manifests/0.63.0\ncurl: (28) Failed to connect to ghcr.io port 443 after 15002 ms\nError: codex: Failed to download resource \"codex_bottle_manifest\"\n"
                    + (ru ? "✗ brew install codex не сработал\n" : "✗ brew install codex failed\n"), 1)
        }
        return ("", 0)
    }

    struct Tab: Decodable {
        let project: String
        let path: String
        let agent: String?
        let direct: Bool?
        let subscription: String?
        /// Строгий режим proxy вкладки (-x --strict).
        var strict: Bool? = nil
        let terminal: Bool?
        let remoteControl: Bool?
        /// Файл с текстом, который печатается во вкладке, относительно папки демо.
        let screen: String
        let selected: Bool?
        /// Сессия Claude Code вкладки: по ней чип Heads up находит заметки этой сессии.
        let session: String?
    }

    static func tabs() -> [Tab] {
        // сцены busy-folder: в папке ledger-api работают два агента
        guard let path = file(scene.hasPrefix("busy-folder") ? "tabs-busy.json" : "tabs.json"), let data = FileManager.default.contents(atPath: path) else {
            return []
        }
        return (try? JSONDecoder().decode([Tab].self, from: data)) ?? []
    }

    /// Изменения рабочей копии для инспектора: папки демо не в git, поэтому файлы выдуманы. Есть файл
    /// с большими числами, новый файл и двоичный без чисел (+0 −0), чтобы проверить столбцы цифр.
    static func changes(at path: String) -> GitChanges.Snapshot {
        func file(_ path: String, _ code: String, _ added: Int?, _ removed: Int?) -> GitChange {
            var change = GitChange(path: path, code: code)
            change.added = added
            change.removed = removed
            return change
        }
        return GitChanges.Snapshot(root: path, files: [
            file("docs/retries.md", "??", 24, 0),
            file("docs/retry-flow.png", " M", nil, nil),
            file("src/webhooks/deliver.ts", " M", 100, 2),
            file("src/webhooks/retry.ts", " M", 7, 31),
        ])
    }

    /// Дифф файла из changes(at:), написанный в make_demo.py.
    static func diff(_ path: String) -> String {
        file("diffs/" + path.replacingOccurrences(of: "/", with: "-") + ".diff").flatMap { try? String(contentsOfFile: $0, encoding: .utf8) } ?? ""
    }

    /// Сколько уйдет проверяющему в сцене changes-review-sheet.
    static var reviewSize: ReviewReport {
        ReviewReport(files: 3, added: 131, removed: 33, tokens: 4200, skipped: [.init(file: "docs/retry-flow.png", why: "binary")])
    }

    /// Сцены changes-review: замечания, которые оставил Codex, и итог проверки в полосе.
    @MainActor static func fillReview(_ root: String, store: DiffNoteStore, l: L) {
        let path = "src/webhooks/retry.ts", lines = DiffParser.parse(diff(path))
        func line(_ text: String) -> Int? { lines.first { $0.new != nil && $0.text.contains(text) }?.new }
        store.add(Reviews.notes([
            .init(file: path, line: line("const POLICY"), text: l.t("Пауза растет до минуты, а попыток пять: вебхук сдастся через 7,5 секунды. Раньше ждали 36.",
                                                                  "The delay can grow to a minute, but with five attempts the webhook gives up after 7.5 seconds. It used to wait 36.")),
            .init(file: path, line: line("export async function retry"), text: l.t("Ответ 429 раньше ждал минуту, теперь он уходит в общие повторы и быстро тратит попытки.",
                                                                                  "A 429 used to wait a minute. Now it goes through the common retries and burns the attempts quickly.")),
        ], agent: .codex, before: [path: lines], now: { _ in lines }, source: { _ in [] }), to: root)
        #if DEBUG
        Reviews.shared.show(.init(agent: .codex, phase: scene == "changes-review-running" ? .running(since: Date().addingTimeInterval(-72)) : .done(2)), root)
        #endif
    }

    /// Замечания к диффу для сцен changes: одно ждет отправки, одно отправлено, и поле открыто для третьего.
    @MainActor static func fillChanges(_ root: String, store: DiffNoteStore, l: L) {
        let path = "src/webhooks/retry.ts", lines = DiffParser.parse(diff(path))
        func note(_ from: String, _ to: String, _ text: String) -> DiffNote? {
            guard let a = lines.firstIndex(where: { $0.text.contains(from) }), let b = lines.firstIndex(where: { $0.text.contains(to) }),
                  let range = DiffNotes.range(from: a, to: b, in: lines) else { return nil }
            return DiffNotes.note(range, in: lines, file: path, text: text)
        }
        var sent = note("import { log }", "import { log }", l.t("log здесь больше не нужен", "log isn't needed here anymore"))
        sent?.sent = true
        store.add([sent, note("const POLICY", "const POLICY", l.t("Вынеси числа в конфиг: на стенде паузы другие", "Move the numbers to the config: staging uses other delays"))]
            .compactMap(\.self), to: root)
        store.keepDraft(note("import { backoff", "import type", l.t("p-retry уже есть в зависимостях, свой backoff не нужен", "p-retry is already a dependency, our own backoff isn't needed")), in: root)
    }

    /// Сцена subtasks (и subtasks-list с открытым списком закончившихся): у выбранной вкладки фоновые агенты
    /// и команды, идущие и закончившиеся, чтобы проверить ряд подзадач без настоящей сессии. Сцены subtasks-flows,
    /// subtasks-flow-list, subtasks-flow-closed и subtasks-flow-narrow показывают workflow.
    static var subtasks: Bool { active && scene.hasPrefix("subtasks") }

    static func subAgents() -> [SubAgent] {
        let now = Date()
        if showsFlows { return [] }
        return [
            SubAgent(id: "demo-a1", description: "Audit the webhook retry policy", type: "Explore", file: "", modified: now, finished: false),
            SubAgent(id: "demo-a2", description: "Find callers of the old ledger API", type: "Explore", file: "",
                     modified: now.addingTimeInterval(-240), finished: true),
        ]
    }

    static var showsFlows: Bool { active && scene.hasPrefix("subtasks-flow") }

    static func flows() -> [SubFlow] {
        guard showsFlows else { return [] }
        let now = Date()
        /// ran и ago в минутах: сколько работал и сколько назад закончил, nil у идущего.
        func agent(_ flow: String, _ name: String, _ label: String, _ phase: String, ran: Double, ago: Double?) -> SubAgent {
            let end = now.addingTimeInterval(-(ago ?? 0) * 60)
            return SubAgent(id: flow + label, description: label, type: name, file: "", modified: end, finished: ago != nil,
                            flow: flow, phase: phase, started: end.addingTimeInterval(-ran * 60))
        }
        func flow(_ id: String, _ name: String, _ state: SubFlow.State, ran: Double, ago: Double, _ agents: [(label: String, phase: String, ran: Double, ago: Double?)]) -> SubFlow {
            let end = now.addingTimeInterval(-ago * 60)
            return SubFlow(id: id, name: name, state: state, started: end.addingTimeInterval(-ran * 60), at: end,
                           agents: agents.map { agent(id, name, $0.label, $0.phase, ran: $0.ran, ago: $0.ago) })
        }
        return [
            flow("wf_demo-1", "webhook-fixes", .running, ran: 55, ago: 0, [
                ("build:retry", "Build", 55, nil), ("build:ledger", "Build", 55, nil), ("build:docs", "Build", 55, nil),
                ("build:limits", "Build", 41, 14), ("check:limits", "Check", 14, nil)]),
            flow("wf_demo-2", "api-review", .running, ran: 34, ago: 0, [
                ("read:handlers", "Read", 34, nil), ("read:schema", "Read", 34, nil), ("read:tests", "Read", 34, nil)]),
            flow("wf_demo-3", "flaky-tests", .done, ran: 26, ago: 4, [
                ("scan:logs", "Scan", 9, 21), ("fix:clock", "Fix", 12, 9), ("fix:queue", "Fix", 17, 4)]),
        ]
    }

    static func shells() -> [BackgroundShell] {
        let now = Date()
        func shell(_ id: String, _ text: String, _ status: String?, _ code: Int?, _ ago: Double) -> BackgroundShell {
            // у законченной проверки есть вывод: сцена subtasks-shell открывает его листом
            BackgroundShell(id: id, description: text, command: text, output: id == "demo-s7" ? file("terminal.txt") : nil,
                            started: now.addingTimeInterval(-ago - 600),
                            status: status, exitCode: code, finishedAt: status == nil ? nil : now.addingTimeInterval(-ago))
        }
        if showsFlows {
            return [shell("demo-s1", "Merge PR 460 when its new CI is green", nil, nil, 0),
                    shell("demo-s8", "Merge PR 462 when its CI is green", "completed", 0, 120)]
        }
        return [
            shell("demo-s1", "Merge PR 460 when its new CI is green", nil, nil, 0),
            shell("demo-s2", "Merge PRs 464 and 465 when green", nil, nil, 0),
            shell("demo-s3", "Merge PR 459 when its CI is green", nil, nil, 0),
            shell("demo-s4", "Resume merging remaining mobile and monitoring PRs", nil, nil, 0),
            shell("demo-s5", "Merge PR 425 when its CI is green", nil, nil, 0),
            shell("demo-s6", "Merge security, scripts, generator and pipeline PRs", nil, nil, 0),
            shell("demo-s7", "Run check.sh and full pytest on current master", "completed", 0, 660),
            shell("demo-s8", "Merge PR 462 when its CI is green", "completed", 0, 120),
            shell("demo-s9", "Merge orphaned PRs as their CI turns green", "killed", nil, 300),
            shell("demo-s10", "Merge mobile and monitoring PRs as CI turns green", "failed", 1, 420),
        ]
    }

    /// Сцены turn-failed: ход выбранной вкладки оборвали лимит (turn-failed), ошибка сервера (-error) или вход (-login).
    /// В waiting-failed оборвался ход соседней вкладки. В wakeups выбранная вкладка ждет команду и проснется сама.
    @MainActor static func fillSignals(_ workspace: Workspace) {
        let day = Calendar.current.startOfDay(for: Date())
        func cut(_ kind: SessionSignals.Failure.Kind, _ code: String, _ text: String = "") -> SessionSignals.Failure {
            .init(at: Date(), kind: kind, code: code, text: text, resets: kind == .limit ? day.addingTimeInterval(86400 - 900) : nil)
        }
        switch scene {
        case "turn-failed", "turn-failed-narrow": workspace.current?.failure = cut(.limit, "rate_limit")
        case "turn-failed-error": workspace.current?.failure = cut(.server, "server_error", "API Error: Connection lost mid-response. The response above may be incomplete.")
        case "turn-failed-login": workspace.current?.failure = cut(.login, "authentication_failed")
        case "waiting-failed":
            workspace.tabs.first { $0.spec.agent == .codex }?.status = "waiting"
            workspace.tabs.last { $0.spec.claudeSession }?.failure = cut(.limit, "rate_limit")
        case "wakeups", "wakeups-narrow":
            let l = L(Backend.main?.state.lang ?? "en")
            workspace.current?.status = "idle"
            workspace.current?.waits = .init(at: Date(), tasks: [.init(kind: .monitor, name: l.t("логи тестового сервера", "staging server logs"))], wakeups: [
                .init(name: l.t("проверить сборку", "check the build"), next: day.addingTimeInterval(86400 - 1800)),
                .init(name: l.t("посмотреть новые ошибки вебхуков", "look for new webhook errors"), next: day.addingTimeInterval(86400 - 900), recurring: true),
            ])
            let other = workspace.tabs.last { $0.spec.claudeSession && $0.id != workspace.current?.id }
            other?.status = "idle"
            other?.waits = .init(at: Date(), tasks: [.init(kind: .shell, name: "npm run build")])
        default: break
        }
    }

    /// Файл с текстом вкладки. В светлом окне берется вариант с цветами светлой темы Claude Code (claude-light.txt
    /// рядом с claude.txt), если он есть.
    /// Длинный вывод выбранной вкладки для сцен pinned-*: короткий с экрана не прокрутить.
    static func pinnedScreen(_ item: Tab) -> String? {
        guard scene.hasPrefix("pinned-"), item.selected == true else { return nil }
        return scene == "pinned-question" ? "pinned-question.txt" : "pinned-input.txt"
    }

    static func screenPath(_ name: String) -> String? {
        guard let path = file(name) else { return nil }
        let light = file((name as NSString).deletingPathExtension + "-light." + (name as NSString).pathExtension) ?? ""
        // тема из настройки: окно в момент открытия вкладок может еще не успеть ее принять
        let isLight = switch Appearance(rawValue: UserDefaults.standard.string(forKey: Appearance.key) ?? "") ?? .system {
        case .light: true
        case .dark: false
        case .system: NSApp.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .aqua
        }
        return isLight && FileManager.default.fileExists(atPath: light) ? light : path
    }

    /// Файл демо: из подпапки --demo-lang, если там есть, иначе из самой папки демо.
    static func file(_ name: String) -> String? {
        guard let dir else { return nil }
        if let lang {
            let local = ((dir as NSString).appendingPathComponent(lang) as NSString).appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: local) { return local }
        }
        return (dir as NSString).appendingPathComponent(name)
    }
}
