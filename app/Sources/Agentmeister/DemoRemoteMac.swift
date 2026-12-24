import Foundation

/// Сцены remote-mac*: окно управляет другим Mac. Данные выдуманы, сети нет.
extension RemoteMacMode {
    func demo(scene: String, l: L) {
        func tab(_ id: String, _ title: String, _ project: String, _ agent: String, _ status: String, sub: String? = nil) -> RemoteTab {
            RemoteTab(id: id, title: title, project: project, agent: agent, status: status, direct: false, subscription: sub,
                      exit: "KZ", strict: false, readOnly: agent == "terminal", cascade: sub == nil)
        }
        let mac = RemoteMac(name: "Mac mini", relay: "https://relay.example.com", mailbox: "demo", macKey: "", token: "", phoneId: "demo",
                            pairedAt: Date().timeIntervalSince1970 - 86_400 * 9, key: .init(kind: "demo", data: ""), alertKey: .init(kind: "demo", data: ""))
        var tabs = [tab("a", l.t("Повтор вебхуков при 5xx", "Retry webhooks on 5xx"), "ledger-api", "claude", "busy"),
                    tab("b", l.t("Миграция схемы счетов", "Invoice schema migration"), "ledger-api", "codex", "idle"),
                    tab("c", l.t("Экран оплаты", "Checkout screen"), "storefront", "claude", "waiting"),
                    tab("d", "zsh", "storefront", "terminal", "unknown")]
        let icons = ["storefront": "atlas-web"]
        for i in tabs.indices { tabs[i].icon = icons[tabs[i].project] ?? tabs[i].project }
        tabs[0].awake = true
        tabs[0].canStrict = true
        tabs[0].ring = [.init(id: "1", state: "running"), .init(id: "2", state: "done")]
        // первое подключение: вкладок с прошлого раза еще нет
        let first = ["remote-mac-connecting", "remote-mac-silent", "remote-mac-no-relay"].contains(scene)
        if first { tabs = [] }
        let connection: RemoteMacSession.Connection = scene == "remote-mac-connecting" ? .connecting
            : scene == "remote-mac-no-relay" ? .offline(retryIn: 8, noAccess: false)
            : scene == "remote-mac-offline" || scene == "remote-mac-silent" ? .offline(retryIn: 8, noAccess: true)
            : scene == "remote-mac-locked" ? .locked : scene == "remote-mac-alerts-only" ? .alertsOnly : .online
        var approvals: [RemoteApproval] = []
        if scene == "remote-mac-question" {
            let options = [["label": l.t("Экспоненциальная пауза", "Exponential backoff"),
                            "description": l.t("1, 2, 4, 8 секунд, до пяти попыток, с ключом идемпотентности, чтобы банк не списал дважды",
                                               "1, 2, 4, 8 seconds, up to five tries, with an idempotency key so the bank doesn't charge twice")],
                           ["label": l.t("Каждые 30 секунд", "Every 30 seconds"),
                            "description": l.t("Проще, но медленнее, и банк дольше видит одни и те же запросы",
                                               "Simpler but slower, and the bank sees the same requests for longer")]]
            let alerts = [["label": l.t("В журнал", "Log")], ["label": "Slack", "description": l.t("Канал #payments-alerts", "The #payments-alerts channel")],
                          ["label": l.t("Почта", "Email")]]
            let question: [[String: Any]] = [["question": l.t("Вебхук платежей падает с 502, когда банк отвечает дольше 10 секунд, и сейчас мы его просто теряем. "
                                                     + "Как повторять доставку, чтобы не задвоить списание у клиента и не завалить банк повторами?",
                                                     "The payments webhook fails with 502 when the bank takes longer than 10 seconds, and right now we "
                                                     + "just drop it. How should delivery retry without charging a customer twice or flooding the bank?"), "options": options],
                                             ["question": l.t("Куда сообщать о неудаче?", "Where should failures go?"), "options": alerts, "multiSelect": true]]
            let text = (try? JSONSerialization.data(withJSONObject: question)).map { String(decoding: $0, as: UTF8.self) } ?? "[]"
            approvals = [RemoteApproval(rid: "1", sid: "", tool: "AskUserQuestion", text: text, note: "", cut: false, warning: "",
                                        project: "ledger-api", title: tabs[0].title, agent: "claude", at: 0, tab: "a")]
        } else if scene == "remote-mac" {
            approvals = [RemoteApproval(rid: "2", sid: "", tool: "Bash", text: "npm run test -- webhooks", note: "", cut: false, warning: "",
                                        project: "storefront", title: tabs[2].title, agent: "claude", at: 0, tab: "c")]
        }
        var hello = RemoteMacHello()
        hello.agents = scene == "remote-mac-new-direct" ? LaunchSpec.Agent.allCases.map(\.rawValue) : ["claude", "codex"]
        hello.canTranslate = true
        hello.canDirect = true
        hello.canNewFiles = true
        hello.canMoveToClaude = true
        hello.canQueueEdit = true
        hello.canModels = true
        hello.keys = Set(RemoteInput.extraKeys)
        hello.canStopSubtasks = true
        hello.canReview = true
        hello.canParallel = true
        hello.canSearch = true
        if scene == "remote-mac-answer" { hello = RemoteMacHello(RemoteAccess.answer.hello(["translate": true, "changes": true, "search": true])) }
        demo(mac: mac, connection: connection, hello: hello, tabs: tabs, approvals: approvals,
             projects: [.init(id: "1", name: "ledger-api", icon: "ledger-api"), .init(id: "2", name: "storefront", icon: "atlas-web"), .init(id: "3", name: "infra", icon: "infra")],
             notes: [
                .init(id: "1", tag: "Heads up", headline: l.t("Повтор без ключа идемпотентности спишет деньги дважды, если первый ответ потерялся",
                                                              "A retry without an idempotency key charges twice if the first answer was lost"),
                      project: "ledger-api", tab: "a", at: 1_765_500_600,
                      detail: l.t("**Сервер мог провести платеж до обрыва.**\n- Добавь ключ в заголовок\n- Повторяй с тем же ключом",
                                  "**The server may have charged before the drop.**\n- Add a key to the header\n- Retry with the same key"), read: true, times: 2),
                .init(id: "2", tag: "You should know", headline: l.t("Миграция берет блокировку на всю таблицу счетов", "The migration locks the whole invoices table"),
                      project: "ledger-api", tab: nil, at: 1_765_400_000, detail: nil, read: false, times: 1),
                .init(id: "3", tag: "Heads up", headline: l.t("Снимок экрана оплаты снят до смены шрифта", "The checkout snapshot predates the font change"),
                      project: "storefront", tab: "c", at: 1_764_900_000, detail: nil, read: false, times: 1),
             ],
             screen: Self.demoScreen(l, queued: scene == "remote-mac-composer", long: scene == "remote-mac-prompts", full: scene == "remote-mac", draft: scene == "remote-mac-draft",
                                     transcript: scene == "remote-mac-transcript"))
        if !first { session?.status = RemoteStatus(modes: ["humanize": true, "translate": true, "guard": true, "notify": true, "buildlog": false, "lid": false],
                                       update: .init(version: "1.75.0", state: .current)) }
        session?.demoSubtask = RemoteSubtaskDetail(
            text: l.t("Найти все вызовы send без повтора", "Find every send without a retry"), state: "running", type: "Explore",
            prompt: l.t("Найди в src/ все места, где send(event) вызывается без withRetry. Верни файл и строку.",
                        "Find every place in src/ that calls send(event) without withRetry. Return file and line."),
            report: l.t("Нашел три места:\n- `src/webhooks/retry.ts:12`\n- `src/webhooks/replay.ts:48`\n- `src/billing/notify.ts:31`\n\nВ **notify.ts** повтор опасен: у запроса нет ключа идемпотентности.",
                        "Found three places:\n- `src/webhooks/retry.ts:12`\n- `src/webhooks/replay.ts:48`\n- `src/billing/notify.ts:31`\n\nA retry in **notify.ts** is risky: that request has no idempotency key."),
            calls: 14, tokens: 48_200, seconds: 95, model: "claude-haiku-5-5")
        var project = RemoteProjectInfo(id: "1", name: "ledger-api", icon: "ledger-api", branch: "main", isGit: true, dirty: 4)
        project.commits = [.init(sha: "4f2c9ab", at: 0, subject: "webhooks: keep the delivery id across retries"),
                           .init(sha: "91d07e3", at: 0, subject: "billing: round totals once, at the end"),
                           .init(sha: "c5b1f60", at: 0, subject: "ci: cache the test database")]
        project.todos = [.init(text: l.t("Ключ идемпотентности для платежей", "Idempotency key for payments"), done: false),
                         .init(text: l.t("Лимит попыток в настройки", "Move the retry limit to settings"), done: false),
                         .init(text: l.t("Описать повторы в docs", "Describe retries in docs"), done: true)]
        project.parallel = [.init(branch: "par/retry-tests", task: l.t("Тесты на повторы вебхуков", "Tests for webhook retries"), ahead: 2, dirty: 1, running: true, tab: "a"),
                            .init(branch: "par/openapi", task: l.t("Описать вебхуки в OpenAPI", "Describe webhooks in OpenAPI"), ahead: 3, dirty: 0, running: false, tab: nil)]
        session?.demoRuns = [.init(branch: "par/openapi", action: "merge", phase: "failed",
                                   text: l.t("Основная папка сейчас на ветке fix-rates, а задача ответвлена от main. Переключись на нее.",
                                             "The main folder is on the branch fix-rates, but the task branched from main. Switch to it."))]
        session?.demoProject = project
        func changed(_ path: String, _ code: String, _ added: Int?, _ removed: Int?) -> RemoteChanges.File {
            .init(change: GitChange(path: path, code: code, added: added, removed: removed), key: path)
        }
        session?.demoChanges = RemoteChanges(branch: "main", files: [changed("src/webhooks/retry.ts", " M", 4, 2), changed("docs/retries.md", "??", 24, 0),
                                                                     changed("src/webhooks/deliver.ts", " M", 100, 2), changed("test/fixtures/old.json", " D", 0, 31)], total: 4)
        session?.demoDiff = RemoteDiff(key: "1", text: """
        @@ -10,8 +10,10 @@ export async function deliver(event: Event) {
           const started = Date.now()
        -  await send(event)
        +  await withRetry(() => send(event), { tries: 5 })
           metrics.timing("webhook", Date.now() - started)
         }
         
        -export const tries = 1
        +export const tries = 5
        +
        +/** Doubles the pause after each failure, up to a minute. */
        +export const pause = (n: number) => Math.min(60_000, 500 * 2 ** n)
        """)
        switch scene {
        case "remote-mac-search":
            session?.demoFound = RemoteSearchResults(items: [
                .init(id: "s1", title: l.t("Повторы платежных вебхуков", "Payment webhook retries"), agent: "claude", folder: "ledger-api", project: "1",
                      at: Int(Date().timeIntervalSince1970) - 86_400 * 2, count: 6,
                      hits: [.init(role: "claude", text: l.t("таймаут доставки 30 секунд, после него повтор с той же подписью", "the delivery timeout is 30 seconds, then a retry with the same signature"))]),
                .init(id: "s2", title: l.t("Экран оплаты падает на медленной сети", "Checkout breaks on a slow network"), agent: "codex", folder: "storefront", project: "2",
                      at: Int(Date().timeIntervalSince1970) - 3600, count: 2,
                      hits: [.init(role: "codex", text: l.t("таймаут клиента меньше серверного, поэтому запрос уходит дважды", "the client timeout is shorter than the server's, so the request goes out twice"))], tab: "c")])
            session?.demoTranscript = RemoteTranscript(title: "", total: 48, messages: [
                .init(n: 45, role: "user", at: nil, text: l.t("Почему вебхук приходит дважды?", "Why does the webhook arrive twice?")),
                .init(n: 46, role: "tool", at: nil, text: "rg -n \"timeout\" src/webhooks"),
                .init(n: 47, role: "claude", at: nil, text: l.t("Таймаут доставки **30 секунд**, а обработчик отвечает за 34. Поставил ответ `202` до обработки и ключ `delivery_id`, чтобы повтор ничего не менял.",
                                                                "The delivery timeout is **30 seconds** and the handler takes 34. It now answers `202` before processing and keeps a `delivery_id` key, so a repeat changes nothing."))])
            askSearch(l.t("таймаут", "timeout"))
        case "remote-mac-slash":
            session?.demoCommands = RemoteCommands.claudeBuiltins.map { .init(name: $0.0, description: $0.1, source: "builtin") }
                + [.init(name: "release-notes", description: l.t("Что нового для магазинов приложений", "What's new for the app stores"), source: "user"),
                   .init(name: "replay-webhook", description: l.t("Повторить доставку вебхука по его id", "Deliver a webhook again by its id"), source: "project")]
            insert("/re", into: "a")
        case "remote-mac-move":
            select("b")
            moving = self.tab
        case "remote-mac-translate": insert("Проверь повтор вебхуков", into: "a")
        case "remote-mac-browser": askBrowser()
        case "remote-mac-project": review = .project("1")
        case "remote-mac-parallel":
            review = .project("1")
            askParallel()
        case "remote-mac-composer":
            insert(l.t("Сверь с логом и снимком", "Check it against the log and the screenshot"), into: "a")
            func file(_ name: String, _ state: RemoteAttachments.State) -> RemoteAttachments.Item {
                .init(url: URL(fileURLWithPath: NSTemporaryDirectory() + name), state: state)
            }
            for (icon, name) in [("ledger-api", "checkout.png"), ("orbit-ios", "error.png"), ("atlas-web", "cart.png")] {
                guard let from = Demo.file("icons/\(icon).png") else { continue }
                try? FileManager.default.removeItem(atPath: NSTemporaryDirectory() + name)
                try? FileManager.default.copyItem(atPath: from, toPath: NSTemporaryDirectory() + name)
            }
            if let session {
                attachments("a", session).demo([file("webhooks.log", .ready("/x")), file("checkout.png", .ready("/y")), file("error.png", .sending(0.4)), file("cart.png", .failed("cut-off")),
                                                file("crash.ips", .failed("cut-off"))])
            }
        case "remote-mac-pair":
            leave()
            showPairing = true
        case "remote-mac-new", "remote-mac-new-direct", "remote-mac-new-resume": askNewSession()
        case "remote-mac-notes": showNotes = true
        case "remote-mac-palette": showPalette = true
        case "remote-mac-find":
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                self.feed?.find.findTerm = "send"
                self.feed?.find.find(.showFindInterface)
            }
        case "remote-mac-prompts":
            // от низа два раза вверх: к началу последнего ответа и к запросу перед ним
            for delay in [1.5, 2.0] { DispatchQueue.main.asyncAfter(deadline: .now() + delay) { self.feed?.prompts.jump(forward: false) } }
        case "remote-mac-return": DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { self.leave() }
        case "remote-mac-alert":
            alerts.demo(states: [mac.id: .listening], unseen: [mac.id])
            leave()
        default: break
        }
    }

    private static func demoScreen(_ l: L, queued: Bool, long: Bool, full: Bool = false, draft: Bool = false, transcript: Bool = false) -> RemoteScreen {
        func run(_ text: String, _ part: String, _ color: String?, _ flags: Int = 0) -> RemoteScreen.Run {
            let r = (text as NSString).range(of: part)
            return .init(start: r.location, length: r.length, color: color, flags: flags)
        }
        let ask = "> " + l.t("Повторяй вебхук, если сервер ответил 5xx", "Retry the webhook when the server answers 5xx")
        let say = "⏺ " + l.t("Добавлю паузу между попытками и тест на нее.", "I'll add a pause between tries and a test for it.")
        let named = l.t("задача WEB-214", "issue WEB-214")
        let see = "  " + l.t("Подробности: \(named) и https://example.com/webhooks/retry", "Details: \(named) and https://example.com/webhooks/retry")
        var link = run(see, named, nil)
        link.link = "https://example.com/issues/WEB-214"
        let edit = "⏺ Update(src/webhooks/retry.ts)"
        let old = "  12 -  await send(event)"
        let new = "  12 +  await withRetry(() => send(event), { tries: 5 })"
        let work = "✻ " + l.t("Проверяю…", "Testing…") + " (12s · esc to interrupt)"
        let rule = String(repeating: "─", count: 220)
        let lines = [ask, "", say, see, "", edit, "  ⎿  Updated with 1 addition and 1 removal", old, new, "", work, "", rule]
        var s = RemoteScreen(lines: lines, runs: [
            [run(ask, ask, nil, 1)], [], [run(say, "⏺", "a15")], [link], [], [run(edit, "⏺", "a2"), run(edit, "Update", nil, 1)], [], [], [], [],
            [run(work, work, "#d77757")], [], [run(rule, rule, nil, 2)],
        ], suggestion: nil, meter: nil)
        s.fills = [nil, nil, nil, nil, nil, nil, nil, "#5a2a30", "#234a30", nil, nil, nil, nil]
        if UserDefaults.standard.string(forKey: "appearance") == "light" { s.fills = s.fills.map { $0.map { $0 == "#5a2a30" ? "#ffdfe1" : "#d3f2db" } } }
        if full {
            // снимок для README: разговор до правки и тесты после нее
            let first = "> " + l.t("Где у нас отправка вебхуков?", "Where do we send webhooks?")
            let search = "⏺ Search(pattern: \"send\\(event\\)\", path: \"src\")"
            let found = "⏺ " + l.t("Вебхуки отправляет deliver() в src/webhooks/retry.ts. Ответ 500 только пишется в журнал,", "deliver() in src/webhooks/retry.ts sends them. A 500 is only written to the log,")
            let before = [first, "", search, "  ⎿  Found 3 files", "", found,
                          "  " + l.t("и событие теряется. Так же отправляют еще два места:", "so the event is lost. Two more places send the same way:"), "",
                          "  - src/webhooks/replay.ts, " + l.t("повторная доставка из админки", "redelivery from the admin page"),
                          "  - src/billing/notify.ts, " + l.t("ему без ключа идемпотентности повтор опасен", "where a retry is risky without an idempotency key"), ""]
            let bash = "⏺ Bash(npm run test -- webhooks)"
            let after = [bash, "  ⎿  ✓ retries five times, then gives up (41 ms)", "     ✓ doubles the pause after each failure (12 ms)",
                         "     ✓ keeps the delivery id across retries (9 ms)", ""]
            let at = s.lines.count - 3
            s.lines.insert(contentsOf: after, at: at)
            s.runs.insert(contentsOf: [[run(bash, "⏺", "a2"), run(bash, "Bash", nil, 1)]] + after.dropFirst().map { $0.contains("✓") ? [run($0, "✓", "a2")] : [] }, at: at)
            s.fills.insert(contentsOf: after.map { _ in nil }, at: at)
            s.lines = before + s.lines
            s.runs = before.map { line in
                line == first ? [run(line, line, nil, 1)] : line == search ? [run(line, "⏺", "a2"), run(line, "Search", nil, 1)] : line == found ? [run(line, "⏺", "a15")] : []
            } + s.runs
            s.fills = before.map { _ in nil } + s.fills
        }
        if long {
            let asks = [l.t("Где у нас отправка вебхуков?", "Where do we send webhooks?"), l.t("Покажи, что сейчас при ответе 500", "Show what happens on a 500 now"),
                        l.t("Напиши план повторов", "Write a plan for the retries")]
            for (i, text) in asks.enumerated().reversed() {
                let answer = (1...18).map { "  \($0). " + l.t("Шаг ответа номер \(i + 1)", "A step of answer \(i + 1)") }
                let block = ["> " + text, ""] + answer + [""]
                s.lines = block + s.lines
                s.runs = [[run(block[0], block[0], nil, 1)]] + block.dropFirst().map { _ in [] } + s.runs
                s.fills = block.map { _ in nil } + s.fills
            }
            s.prompts = s.lines.indices.filter { s.lines[$0].hasPrefix("> ") }.map { PromptMark(row: $0, text: String(s.lines[$0].dropFirst(2))) }
        }
        if draft { s.draft = l.t("Заметка от второго агента: повтор без ключа спишет деньги дважды", "Here is a note offered by a side agent: a retry without a key charges twice") }
        if transcript {
            let hint = "  Showing detailed transcript · ctrl+o to toggle · ctrl+e to show all"
            s.lines.append(hint)
            s.runs.append([run(hint, hint, nil, 2)])
            s.fills.append(nil)
        }
        s.rows = Array(0..<s.lines.count)
        s.oldest = 0
        s.subtasks = RemoteSubtasks(
            tabs: [.init(id: "p", title: l.t("Тесты на повторы", "Retry tests"), branch: "par/retry-tests", running: true, status: "busy")],
            agents: [.init(id: "1", text: l.t("Найти все вызовы send без повтора", "Find every send without a retry"), type: "Explore", done: false, at: 1_765_500_600),
                     .init(id: "2", text: l.t("Проверить лимиты провайдера", "Check the provider's limits"), type: "general-purpose", done: true, at: 1_765_500_000)],
            shells: [.init(id: "3", text: "npm run test -- --watch webhooks", command: "npm run test -- --watch webhooks", state: "running", code: nil, at: 1_765_500_500),
                     .init(id: "4", text: "npm run lint", command: "npm run lint", state: "failed", code: 1, at: 1_765_500_400)])
        if Demo.scene.hasPrefix("remote-mac-flow") {
            let now = Int(Date().timeIntervalSince1970)
            func agent(_ label: String, _ phase: String, _ flow: String, _ name: String, done: Bool = false, ago: Int = 0) -> RemoteSubtasks.Agent {
                .init(id: flow + label, text: label, type: name, done: done, at: now - ago * 60, flow: flow, phase: phase)
            }
            s.subtasks = RemoteSubtasks(
                agents: [agent("build:retry", "Build", "wf_demo-1", "webhook-fixes"), agent("build:ledger", "Build", "wf_demo-1", "webhook-fixes", ago: 1),
                         agent("build:docs", "Build", "wf_demo-1", "webhook-fixes", ago: 3), agent("build:limits", "Build", "wf_demo-1", "webhook-fixes", done: true, ago: 14),
                         agent("check:limits", "Check", "wf_demo-1", "webhook-fixes"),
                         agent("read:handlers", "Read", "wf_demo-2", "api-review"), agent("read:schema", "Read", "wf_demo-2", "api-review", ago: 2),
                         agent("scan:logs", "Scan", "wf_demo-3", "flaky-tests", done: true, ago: 21), agent("fix:clock", "Fix", "wf_demo-3", "flaky-tests", done: true, ago: 9)],
                flows: [.init(id: "wf_demo-1", name: "webhook-fixes", done: 1, total: 5, at: now - 55 * 60, state: .running),
                        .init(id: "wf_demo-2", name: "api-review", done: 0, total: 2, at: now - 34 * 60, state: .running),
                        .init(id: "wf_demo-3", name: "flaky-tests", done: 2, total: 2, at: now - 9 * 60, state: .done)],
                shells: [.init(id: "3", text: "npm run test -- --watch webhooks", command: "npm run test -- --watch webhooks", state: "running", code: nil, at: now)])
        }
        if queued {
            let more = ["", "❯ " + l.t("Потом прогони весь набор тестов", "Then run the whole test suite"), "  ⎿  Queued · ctrl+x ctrl+s to send now"]
            s.lines += more
            s.runs += more.map { _ in [] }
            s.fills += more.map { _ in nil }
            s.rows = Array(0..<s.lines.count)
        }
        var meter = RemoteMeter()
        meter.context = .init(used: 84_000, size: 200_000)
        let now = Int(Date().timeIntervalSince1970)
        meter.limits = [.init(kind: "five_hour", used: 41, resets: now + 7_200), .init(kind: "seven_day", used: 78, resets: now + 86_400 * 3)]
        s.meter = meter
        s.model = RemoteModel(name: "Opus 5.6", effort: "high")
        return s
    }
}
