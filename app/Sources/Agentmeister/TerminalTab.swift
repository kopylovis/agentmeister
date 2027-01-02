import AppKit
import Darwin
import notify
import SwiftTerm
import UniformTypeIdentifiers

/// Одна вкладка: терминал SwiftTerm и процесс в нем.
@MainActor
final class TerminalTab: NSObject, ObservableObject, Identifiable, FindTarget, LocalProcessTerminalViewDelegate {
    /// Id вкладки переживает перезапуск приложения (tabs.json): по нему клик по старому уведомлению находит
    /// вкладку, и AGENTMEISTER_TAB у идущего агента остается верным.
    let id: UUID
    @Published var spec: LaunchSpec
    /// Контекст сессии и ветка папки для заголовка окна (HeaderFacts.swift).
    @Published var header = HeaderFacts()
    /// Фоновые агенты внутри сессии вкладки, идущие и недавно законченные. Обновляет ряд подзадач.
    @Published var agents: [SubAgent] = []
    /// Workflow сессии со своими агентами, идущие и недавно закончившиеся.
    @Published var flows: [SubFlow] = []
    /// Фоновые команды сессии (Bash в фоне), идущие и недавно законченные. Тоже в ряду подзадач.
    @Published var shells: [BackgroundShell] = []
    /// Закрепленный запрос над терминалом и список запросов (Prompts.swift). Отдельный объект: он меняется с каждой
    /// строкой вывода, и за ним следят только полоса запроса и метки, а не все виды вкладки.
    let prompts = PromptModel()
    let pinnedInput = PinnedInputModel()
    @Published var title: String
    @Published var running = true { didSet { TabMarks.shared.note(oldValue, running) } }
    @Published var exitCode: Int32?
    /// Когда во вкладке набрали /exit или /quit (в терминале exit): если процесс вскоре завершится, вкладка
    /// закроется сама. Перезапуск через /quit (задание restart_job) процесс вкладки не завершает, его это не задевает.
    var exitAskedAt: Date?
    static let exitWindow: TimeInterval = 15
    /// Сессия Claude Code (или тред Codex) в этой вкладке и ее статус из реестра Claude Code (waiting, busy, idle).
    /// У Codex статуса нет, а id треда находит Workspace.trackCodexThreads. id сессии Ori Code задает сама вкладка,
    /// а статус берет Workspace.trackOri с сервера Ori.
    @Published var sessionId: String?
    /// Сокет сервера Ori Code, где сессия вкладки нашлась в прошлый раз (OriStatus.lookup).
    var oriSocket: String?
    /// Модель и стоимость сессии Ori Code с ее сервера, для чипа в панели вкладки.
    @Published var oriSession: OriStatus.Session?
    /// Вопрос, которого ждет сессия Ori (ask_user), и ответы на его части, уже данные с телефона.
    var oriWait: OriStatus.Wait?
    var oriAnswers: [String: String] = [:]
    /// Последний ответ Ori после хода: текст push о готовом ходе на телефон.
    var oriLastReply: String?
    /// Часть вопроса Ori, на которую еще не ответили: ее телефон показывает выбором с кнопками.
    var oriPendingQuestion: OriStatus.Wait.Question? { oriWait?.questions.first { oriAnswers[$0.id] == nil } }
    /// Ход Codex по его rollout (Workspace.trackCodexTurns).
    var codexTurn: CodexTurn?
    /// Вопрос Codex свернут над полем ввода: статус waiting, а набранное идет в поле, как обычно.
    var questionQueued = false
    @Published var status: String? {
        didSet {
            TabMarks.shared.note(oldValue, status)
            if status == "busy", oldValue != "busy" { workedAt = Date() }
            if status != oldValue { lastUsed = Date() }
            trackTodo(from: oldValue)
        }
    }
    /// Когда агент в последний раз взялся за работу: обрыв до этого уже прошел.
    private(set) var workedAt = Date.distantPast
    /// Ход оборвала ошибка или лимит (SessionSignals.swift).
    @Published var failure: SessionSignals.Failure? { didSet { TabMarks.shared.note(oldValue, failure) } }
    /// Чего сессия ждет после хода: фоновой работы и своих расписаний (SessionWaits.swift).
    @Published var waits: SessionSignals.Waits?
    /// «Повторить» не ушло: строка ввода занята.
    @Published var retryHeld = false
    /// Ход вкладки, начатой с задачи бэклога (spec.todo).
    @Published var todoTurn = TodoTurn.none
    /// Агент свободен. Claude Code пишет shell вместо idle, если ход кончился, а фоновая команда еще идет.
    var idle: Bool { status == "idle" || status == "shell" }
    /// Обычные фоновые агенты и агенты workflow вместе: для кольца, телефона и счета.
    var allAgents: [SubAgent] { agents + flows.flatMap(\.agents) }
    /// Идет workflow. Главный агент при этом свободен, но перезапуск остановил бы часы работы.
    var flowing: Bool { running && flows.contains { $0.state == .running } }
    /// Процесс Claude Code этой вкладки по его реестру (Workspace.sync).
    var agentPid: pid_t?
    /// С какого момента идет процесс сессии: /restart меняет его, а оболочка вкладки остается.
    var sessionSince: Date { running ? agentPid.flatMap(ProcessTree.started) ?? startedAt : .distantFuture }
    /// Сессия сейчас подключена к Remote Control: в реестре Claude Code у нее есть bridgeSessionId.
    /// spec.remoteControl это настройка запуска, а это то, что идет на самом деле.
    @Published var remoteConnected = false
    /// Ссылка на эту сессию в Remote Control (claude.ai/code), пока она подключена. Для QR-кода на телефон.
    @Published var remoteURL: URL?
    /// Вкладка закончила или прозвенела, пока ее не было видно. Сбрасывается, когда ее показали.
    @Published var rang = false { didSet { TabMarks.shared.note(oldValue, rang) } }
    private var completionToken: Int32 = -1

    /// Агент закончил или в терминале прозвенел звонок: если вкладки не видно, она подсвечивается (когда так выбрано в
    /// настройках звонка).
    func markCompletion() {
        if Workspace.main?.watchedTab !== self && TerminalPrefs.bell == "tab" { rang = true }
        // у Codex статуса нет, о конце хода говорит только это событие
        if status == nil, let todo = spec.todo {
            todoTurn = .ended
            askAboutTodo(todo)
        }
    }

    deinit {
        if completionToken >= 0 { notify_cancel(completionToken) }
    }

    /// Вызывается, когда процесс вкладки завершился. Мастер по нему перечитывает состояние.
    var onExit: (() -> Void)?
    /// Подсказка ⌘R после выхода. В мастере ее нет: там перезапуск этой клавишей не работает.
    var exitHint = true
    /// Когда запущен процесс вкладки. Панель сессии показывает, сколько она активна.
    @Published var startedAt = Date()
    /// caffeinate -w для режима "не спать". Живет, пока жив процесс вкладки.
    private var caffeinate: Process?
    /// Вкладку закрыли. Отложенный перезапуск (после claude update, slim или выхода процесса) ее уже не поднимает:
    /// иначе агент пошел бы в терминале, которого нет ни в одном окне.
    private(set) var closed = false
    /// Перезапуск уже идет: ждем выхода агента, claude update или команду sessions. Повторный запрос до нового
    /// старта ничего не делает, иначе второй claude update убил бы сессию, которую открыл первый.
    private var restarting = false
    /// С какого момента вкладка останавливается ради нового запуска.
    private var stoppingAt = Date()
    /// Запуск, который еще не дошел до поля ввода агента (remoteStarting). Дошел, и здесь снова nil.
    var boot: TabStarting?
    private var launched = false
    /// Прежний процесс выходит, чтобы вкладка запустилась снова. Засыпающая вкладка не запускается.
    var stopping: TabStarting? {
        restarting && !closed && (!asleep || waking) ? TabStarting(kind: waking ? .resume : .restart, step: .stop, at: stoppingAt) : nil
    }
    /// С какого момента вкладка спит (Sleep.swift): процесс агента остановлен, чтобы освободить память, а на экране
    /// остался его последний вывод. Снимает новый запуск.
    @Published private(set) var sleeping: Date? {
        didSet {
            guard asleep != (oldValue != nil) else { return }
            // на спящем экране мышь выделяет текст, а щелчок будит, даже если агент просил мышь себе
            view.allowMouseReporting = !asleep
            // боковая панель за самой вкладкой не следит
            Workspace.main?.objectWillChange.send()
            Workspace.main?.saveAsleep()
        }
    }
    var asleep: Bool { sleeping != nil }
    /// Агент во вкладке идет или спит: сессия на месте, даже если процесса сейчас нет.
    var open: Bool { running || asleep }
    /// Разбудили, и прежний процесс еще отпускает сессию.
    @Published private(set) var waking = false
    /// Память процессов вкладки, которую освободил сон, в байтах.
    private(set) var freed = 0
    /// Когда вкладкой пользовались: набрали что-то, выбрали ее, агент начал или закончил ход. Отсюда счет до сна.
    var lastUsed = Date()
    @Published var downloadedImage: URL?
    let view: AppTerminalView

    init(spec: LaunchSpec, id: UUID? = nil) {
        var spec = spec
        if spec.agent == .ori && spec.utility == nil && !spec.terminal && spec.resumeId == nil && spec.oriSession == nil {
            spec.oriSession = LaunchSpec.newOriSession()
        }
        self.id = id ?? UUID()
        self.spec = spec
        self.title = spec.terminal ? (LaunchSpec.loginShell as NSString).lastPathComponent
            : spec.utility.map { (spec.bare ? "" : "agentmeister ") + $0.joined(separator: " ") } ?? spec.projectName
        self.sessionId = spec.resumeId ?? spec.oriSession
        view = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 960, height: 640))
        super.init()
        let event = "com.agentmeister.tab.complete." + self.id.uuidString.lowercased()
        var token: Int32 = -1
        if notify_register_dispatch(event, &token, .main, { [weak self] _ in
            MainActor.assumeIsolated {
                self?.markCompletion()
                // хук записал, чем кончился ход, до этого события
                Workspace.main?.trackSignals(now: true)
            }
        }) == NOTIFY_STATUS_OK {
            completionToken = token
        }
        view.tab = self
        view.processDelegate = self
        view.registerForDraggedTypes([.fileURL])
        TerminalPrefs.apply(to: view)
        view.changeScrollback(TerminalPrefs.scrollback)
        start()
    }

    /// Окружение вкладки. TERM_PROGRAM=Agentmeister, FORCE_HYPERLINK оставляет ссылки OSC 8 в строке promptsill
    /// (Claude Code иначе вырезает их для незнакомого терминала). Картинки OSC 1337 в меню agentmeister
    /// SwiftTerm стирает, как только в строку пишется текст, поэтому меню показывает emoji.
    static func environment(tab: UUID, spec: LaunchSpec) -> [String] {
        var env = LoginEnvironment.shared
        let drop = ["TERM_PROGRAM", "TERM_PROGRAM_VERSION", "TERM_SESSION_ID", "ITERM_SESSION_ID", "ITERM_PROFILE",
                    "LC_TERMINAL", "LC_TERMINAL_VERSION", "COLORFGBG", "TMUX", "TMUX_PANE", "STY",
                    "ZELLIJ", "ZELLIJ_SESSION_NAME", "ZELLIJ_VERSION",
                    "HTTPS_PROXY", "HTTP_PROXY", "ALL_PROXY", "https_proxy", "http_proxy", "all_proxy", "NO_PROXY", "no_proxy",
                    "MNRH_PROXY", "MNRH_PROXY_SUB", "PROMPTSILL_PROXY_LABEL", "PROMPTSILL_PROXY_DETAIL", "PROMPTSILL_PROXY_URL", "PROMPTSILL_PROXY_FILE"]
        for key in drop { env.removeValue(forKey: key) }
        for key in env.keys where key.hasPrefix("CLAUDECODE") || key.hasPrefix("CLAUDE_CODE_") || key.hasPrefix("CODEX_") {
            env.removeValue(forKey: key)
        }
        env["TERM"] = "xterm-256color"
        env["COLORTERM"] = "truecolor"
        // Codex 0.172 selects inline graphics by a substring in TERM_PROGRAM. SwiftTerm renders Kitty placements.
        env["TERM_PROGRAM"] = spec.codexSession ? "Agentmeister (Kitty graphics)" : "Agentmeister"
        env["MNRH_ICONS"] = "emoji"
        env["FORCE_HYPERLINK"] = "1"
        // хук уведомлений узнает по нему вкладку: клик открывает ее, а если она впереди, уведомления нет
        env["AGENTMEISTER_TAB"] = tab.uuidString.lowercased()
        // просьбу сессии открыть вкладку приложение берет и у исполнителя host-run (claude_open.APP_ASKS)
        env["AGENTMEISTER_ASKS_HOST"] = "1"
        env["AGENTMEISTER_METER_AGENT"] = spec.utility == nil && !spec.terminal ? "1" : nil
        // классический режим Claude Code: переписка в прокрутке терминала, ⌘F по ней ищет (Settings > Terminal)
        if spec.agent == .claude && TerminalPrefs.classicRenderer { env["CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN"] = "1" }
        // ⌘⇧T: Ctrl+G открывает строку ввода в EDITOR (у Claude Code, Codex и Ori Code), а он переводит ее и сразу
        // выходит. Свой редактор пользователя остается в AGENTMEISTER_EDITOR, обычный Ctrl+G открывает его
        if spec.translatesInput, let editor = LoginEnvironment.translateEditor, !editor.contains(" ") {
            env["AGENTMEISTER_EDITOR"] = env["VISUAL"] ?? env["EDITOR"] ?? "vi"
            env["VISUAL"] = editor
            env["EDITOR"] = editor
        }
        if let job = LoginEnvironment.restartJob {
            // тот же признак, что ставит restart.zsh: claude_restart пишет задание для хука, а не ищет вкладку iTerm2
            env["MNRH_RESTART_HOOK"] = "2"
            env["MNRH_RESTART_JOB"] = job
        }
        // терминал через proxy: в строгой песочнице прямой ssh закрыт, git ходит по ssh через CONNECT mihomo.
        // MNRH_PROXY с портом ставит proxy run, git раскрывает переменную, когда запускает команду через sh
        // Свой GIT_SSH_COMMAND пользователя (ssh -i ключ, -F конфиг) остается, к нему добавляется только ProxyCommand.
        // Обертку не на ssh так не дополнить, тогда работает только наш вариант.
        if spec.terminal && spec.proxied {
            let viaProxy = "ssh -o ProxyCommand='/usr/bin/nc -X connect -x 127.0.0.1:$MNRH_PROXY %h %p'"
            let own = env["GIT_SSH_COMMAND"]?.trimmingCharacters(in: .whitespaces) ?? ""
            if own == "ssh" || own.hasPrefix("ssh ") {
                env["GIT_SSH_COMMAND"] = viaProxy + own.dropFirst(3)
            } else {
                env["GIT_SSH_COMMAND"] = viaProxy
            }
        }
        // страницы, которые агент открывает сам (вход, OAuth для MCP), идут во встроенный браузер через тот же proxy
        env.removeValue(forKey: "BROWSER")
        if (spec.proxied && BrowserSettings.forAgent) || spec.signInDialog, let helper = ProxyBrowser.helper {
            env["BROWSER"] = helper
        }
        if env["LANG"] == nil { env["LANG"] = "en_US.UTF-8" }
        return env.map { "\($0.key)=\($0.value)" }.sorted()
    }

    /// Первая строка вкладки: закрыть файлы, которые достались ей от приложения. Вкладку запускает forkpty, а Foundation
    /// открывает файлы без O_CLOEXEC, поэтому все, что приложение читало в эту миллисекунду, осталось бы открытым у
    /// агента: песочница уже открытый файл не закрывает, а «Остановить» у фоновой команды нашло бы вкладку среди тех,
    /// кто держит ее вывод.
    static let closeInherited = """
    () { emulate -L zsh -o nullglob; local fd; for fd in /dev/fd/<3->(:t); do { exec {fd}>&- } 2>/dev/null; done; true }

    """

    /// После agentmeister вкладка выполняет задания перезапуска, как хук share/agentmeister/restart.zsh в iTerm2.
    /// /restart, /forget, /fresh и /slim кладут задание в ~/.cache/agentmeister/restart/<tty>, restart_job.py take
    /// проверяет его поля, run строит argv сам. Без этого цикла вкладке после выхода Claude некуда вернуться.
    static let shellScript = closeInherited + """
    export MNRH_TTY=${TTY:-$(tty)}
    "$0" "$@"
    r=$?
    j=${MNRH_RESTART_JOB:-}
    [[ -n $j && -f $j ]] || exit $r
    t=${TTY:-$(tty)}
    c=${XDG_CONFIG_HOME:-$HOME/.config} d=$HOME/.cache/agentmeister
    if [[ ! -d $c/agentmeister ]]; then
      for m in claude-setup.json proxy host-run todo remote remote-answers; do [[ -e $c/mnrh/$m || -L $c/mnrh/$m ]] && { d=$HOME/.cache/mnrh; break; }; done
    fi
    f=$d/restart/${t:t}
    while [[ -e $f || -L $f ]]; do
      out=$(/usr/bin/python3 -I -B $j take $f) || break
      job=( "${(@0)out}" )
      (( $#job == 3 )) || break
      cd -- $job[1] || break
      /usr/bin/python3 -I -B $j run $job[3]
      r=$?
    done
    exit $r
    """

    #if DEBUG
    static let underTests = NSClassFromString("XCTestCase") != nil
    #endif

    func start() {
        restarting = false
        guard !closed else { return }
        // проснулась: для человека сессия продолжается, а не перезапускается
        let woke = asleep || waking
        sleeping = nil
        waking = false
        lastUsed = Date()
        if !edits.isEmpty {
            edits.forEach { $0(&spec) }
            edits = []
            Workspace.main?.save()
        }
        // вкладка ждала свободного агента, а перезапустилась раньше (сменили маршрут, сжали): второй раз не нужно
        if pendingRestart?.phase == .ready { pendingRestart = nil }
        exitCode = nil
        commandFailed = nil
        running = true
        status = nil
        // обрыв, фоновая работа и расписания были у прежнего процесса
        failure = nil
        waits = nil
        startedAt = Date()
        if let screen = spec.demoScreen {
            // без эха: нажатия в демо-вкладке не мусорят на экране, а тесты видят тот же экран после отправки стрелок
            view.startProcess(executable: "/bin/sh", args: ["-c", "stty -echo 2>/dev/null; cat \"$0\"; exec sleep 86400", screen],
                              environment: ["TERM=xterm-256color", "LANG=en_US.UTF-8"], execName: "sh",
                              currentDirectory: NSHomeDirectory())
            return
        }
        boot = TabStarting(kind: spec.resumeId == nil ? .new : launched && !woke ? .restart : .resume, at: startedAt)
        launched = true
        RemoteBridge.shared.tabStarting()
        #if DEBUG
        // тест, который забыл про demoScreen, не должен открыть настоящую сессию агента на этом Mac
        if Self.underTests, !spec.bare {
            view.startProcess(executable: "/bin/sh", args: ["-c", "exec sleep 86400"], environment: ["TERM=xterm-256color"], execName: "sh",
                              currentDirectory: NSHomeDirectory())
            return
        }
        #endif
        // "$0" в shellScript: agentmeister или, у вкладки bare, сама команда
        let program = spec.bare ? spec.arguments.first ?? "true" : LoginEnvironment.agentmeister
        let script = spec.agent == .agy && spec.utility == nil ? Self.closeInherited + #"exec "$0" "$@""# : Self.shellScript
        let args = ["-l", "-c", script, program] + (spec.bare ? Array(spec.arguments.dropFirst()) : spec.arguments)
        view.startProcess(executable: "/bin/zsh", args: args, environment: Self.environment(tab: id, spec: spec), execName: "-zsh",
                          currentDirectory: FileManager.default.fileExists(atPath: spec.projectPath) ? spec.projectPath : NSHomeDirectory())
        updateAwake()
        if spec.proxied { Backend.main?.proxiedTabStarted() }
    }

    /// Включить или выключить "не спать" прямо в идущей сессии, без перезапуска.
    // MARK: Поиск по выводу

    /// Своя панель поиска над терминалом (у SwiftTerm панель закрытая и без счетчика): открыта ли, что ищем,
    /// параметры и место текущего совпадения среди всех.
    @Published var finding = false
    @Published var findTerm = ""
    @Published var findOptions = SearchOptions()
    @Published var findPosition: (index: Int, total: Int) = (0, 0)
    /// Растет, когда полю поиска нужно снова взять фокус (⌘F при уже открытой панели).
    @Published var findFocus = 0

    /// Действия меню Правка: ⌘F, ⌘G, ⇧⌘G, ⌘E.
    func find(_ action: NSTextFinder.Action) {
        switch action {
        case .showFindInterface:
            // при открытой панели выделено само совпадение: ⌘F только возвращает фокус полю и не трогает поиск
            if finding {
                findFocus += 1
                return
            }
            if let selected = view.getSelection(), !selected.isEmpty, !selected.contains("\n") {
                findTerm = selected
            } else if findTerm.isEmpty, let last = NSPasteboard(name: .find).string(forType: .string) {
                findTerm = last
            }
            finding = true
            refreshPinnedInput()
            findFocus += 1
            restartSearch()
        case .nextMatch:
            step(forward: true)
        case .previousMatch:
            step(forward: false)
        case .setSearchString:
            guard let selected = view.getSelection(), !selected.isEmpty else { return }
            findTerm = selected
            remember(selected)
            restartSearch()
        case .hideFindInterface:
            closeFind()
        default:
            break
        }
    }

    /// Искать заново с начала: поменялся текст или параметры.
    func restartSearch() {
        view.clearSearch()
        guard !findTerm.isEmpty else {
            findPosition = (0, 0)
            return
        }
        // с конца: ближе всего к свежему выводу, а не к началу прокрутки на тысячи строк вверх
        view.findPrevious(findTerm, options: findOptions)
        findPosition = view.searchMatchSummary(findTerm, options: findOptions)
    }

    /// К следующему или предыдущему совпадению. Без текста в панели берет последний искомый, как ⌘G в macOS.
    func step(forward: Bool) {
        if findTerm.isEmpty, let last = NSPasteboard(name: .find).string(forType: .string) { findTerm = last }
        guard !findTerm.isEmpty else { return }
        if forward { view.findNext(findTerm, options: findOptions) } else { view.findPrevious(findTerm, options: findOptions) }
        findPosition = view.searchMatchSummary(findTerm, options: findOptions)
        remember(findTerm)
    }

    func closeFind() {
        if !findTerm.isEmpty { remember(findTerm) }
        finding = false
        view.clearSearch()
        findPosition = (0, 0)
        view.window?.makeFirstResponder(view)
    }

    /// Общий для приложений буфер поиска macOS: ⌘G в другом окне найдет то же.
    private func remember(_ term: String) {
        let board = NSPasteboard(name: .find)
        board.clearContents()
        board.setString(term, forType: .string)
    }

    /// until: «не спать до»: режим выключится сам (releaseAwake).
    func setAwake(_ on: Bool, until: Date? = nil) {
        spec.awake = on
        spec.awakeUntil = on ? until : nil
        updateAwake()
        // tabs.json пишется по изменению списка вкладок, а это изменение внутри вкладки
        Workspace.main?.save()
    }

    /// Включить или выключить Remote Control. Настройка сохраняется для следующих запусков, а идущую сессию
    /// Claude Code вкладка подключает или отключает командой /remote-control, если ее можно вписать, ничего не
    /// испортив (promptReady). При выключении Claude Code открывает свою панель Remote Control, где фокус стоит
    /// на Continue: отключает в ней сам человек, и настройка меняется, только когда сессия правда отключилась
    /// (Workspace.sync). Нажал Continue или Esc, и она остается включенной, как и сессия. false значит, что
    /// вписать команду нельзя и идущая сессия осталась как была: тогда спросить, перезапустить ли ее сейчас.
    @discardableResult
    func setRemoteControl(_ on: Bool) -> Bool {
        let live = running && spec.agent == .claude && spec.utility == nil && remoteConnected != on
        if live && promptReady {
            // включение видно сразу, пока сессия подключается
            if on { saveRemoteControl(true) }
            // имя то же, что у --remote-control при запуске
            submit(on ? "/remote-control " + spec.projectName : "/remote-control")
            view.window?.makeFirstResponder(view)
            return true
        }
        saveRemoteControl(on)
        return !live
    }

    /// Настройка Remote Control для следующих запусков.
    func saveRemoteControl(_ on: Bool) {
        guard spec.remoteControl != on else { return }
        spec.remoteControl = on
        // tabs.json пишется по изменению списка вкладок, а это изменение внутри вкладки
        Workspace.main?.save()
    }

    /// Кнопка Remote Control горит, пока он включен для запусков или идущая сессия подключена на самом деле.
    var remoteControlOn: Bool { spec.remoteControl || (running && remoteConnected) }

    /// Можно ли вписать /remote-control в идущий Claude Code и нажать Enter. Claude Code не ждет ответа в
    /// диалоге: статус idle или busy (эта команда выполняется и посреди ответа, не прерывая и не дожидаясь его).
    /// И строка ввода пуста, иначе команда дописалась бы к черновику и Enter отправил бы его.
    var promptReady: Bool {
        guard running, idle || status == "busy",
              let screen = view.terminalContentSnapshot(region: .history(maximumScrollbackRows: -1)) else { return false }
        return Self.promptEmpty(screen)
    }

    /// Пуста ли строка ввода Claude Code на живом экране. Это последняя строка, которая начинается с "❯" без
    /// подложки (запросы в прокрутке на подложке). После "❯" может стоять только серая подсказка (Try "..."),
    /// курсор терминала стоит сразу за "❯ ", а до черты под полем ввода нет строк с текстом. "❯" у пункта
    /// списка в диалоге стоит перед обычным текстом, такой экран пустым не считается.
    nonisolated static func promptEmpty(_ screen: TerminalContentSnapshot) -> Bool {
        func blank(_ cell: TerminalCellSnapshot) -> Bool { cell.isBlank || cell.text.allSatisfy(\.isWhitespace) }
        let rows = screen.rows
        for index in rows.indices.reversed() {
            let row = rows[index]
            guard let first = row.cells.firstIndex(where: { !blank($0) }), row.cells[first].text == "❯" else { continue }
            let bg = row.cells[first].attribute.bg
            guard bg == .defaultColor || bg == .defaultInvertedColor,
                  screen.cursorRow == row.absoluteRow, screen.cursorColumn == first + 2,
                  row.cells[(first + 1)...].allSatisfy({ blank($0) || $0.attribute.style.contains(.dim) }) else { return false }
            for below in rows[(index + 1)...] {
                guard let start = below.cells.firstIndex(where: { !blank($0) }) else { continue }
                return below.cells[start].text == "─"
            }
            return true
        }
        return false
    }

    private func updateAwake() {
        caffeinate?.terminate()
        caffeinate = nil
        guard spec.awake, running, shellPid > 0 else { return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        // -is, как у agentmeister -k: Mac не спит и от простоя, и от сети. Сторож lid узнает такой caffeinate
        // по родителю-приложению и держит Mac и с закрытой крышкой, если режим lid включен
        task.arguments = ["-is", "-w", String(shellPid)]
        if (try? task.run()) != nil {
            caffeinate = task
            Task.detached(priority: .utility) { _ = Backend.run(["lid", "keep"]) }
        }
    }

    /// Команда оболочки для обновления агента. agentmeister agent-update берет brew upgrade для установки из Homebrew
    /// и claude update или codex update для остальных, последней строкой печатает итог. Через proxy
    /// (agentmeister proxy run), если маршрут обновлений не прямой (BrowserRoute.updates).
    /// tail: false отдает весь вывод, а код выхода остается кодом обновления, а не tail.
    nonisolated static func updateCommand(route: BrowserRoute, agent: LaunchSpec.Agent = .claude, tail: Bool = true) -> String {
        let am = "'" + LoginEnvironment.agentmeister.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return updateProxy(route, am) + "\(am) agent-update \(agent.rawValue) 2>&1" + (tail ? " | tail -3" : "")
    }

    /// Через mihomo, но без песочницы: brew upgrade распаковывает в своей песочнице macOS, а вложенную macOS не дает.
    /// Имя подписки проверено при выборе: строчные латинские буквы, цифры и дефис, кавычки не нужны. Пусто у прямого.
    nonisolated private static func updateProxy(_ route: BrowserRoute) -> [String] {
        if route == .direct { return [] }
        let via = route.via.flatMap { $0.range(of: "^[a-z][a-z0-9-]{0,19}$", options: .regularExpression) != nil ? ["--via", $0] : nil } ?? []
        return ["proxy", "run", "--no-sandbox"] + via + ["--"]
    }

    nonisolated private static func updateProxy(_ route: BrowserRoute, _ am: String) -> String {
        let run = updateProxy(route)
        return run.isEmpty ? "" : am + " " + run.joined(separator: " ") + " "
    }

    /// Аргументы agentmeister для установки агента. Она качает с тех же адресов, что и обновление, поэтому идет тем же
    /// маршрутом (BrowserRoute.updates): напрямую curl и brew там, где сайт агента закрыт, ничего не скачают.
    nonisolated static func installArguments(_ agent: LaunchSpec.Agent, route: BrowserRoute) -> [String] {
        let install = ["--harness", agent.rawValue, "install"]
        return route == .direct ? install : updateProxy(route) + [LoginEnvironment.agentmeister] + install
    }

    /// Смена канала обновлений Claude Code (agentmeister agent-update --channel claude stable|latest). У Homebrew она
    /// заменяет пакет claude-code на claude-code@latest или обратно, поэтому тоже без песочницы, как обновление.
    nonisolated static func channelCommand(route: BrowserRoute, channel: String) -> String {
        let am = "'" + LoginEnvironment.agentmeister.replacingOccurrences(of: "'", with: "'\\''") + "'"
        let value = channel == "stable" ? "stable" : "latest"
        return updateProxy(route, am) + "\(am) agent-update --channel claude \(value) 2>&1"
    }

    /// Команда оболочки для проверки новой версии агента (agentmeister agent-update --check), JSON в stdout.
    nonisolated static func checkCommand(route: BrowserRoute, agent: LaunchSpec.Agent) -> String {
        let am = "'" + LoginEnvironment.agentmeister.replacingOccurrences(of: "'", with: "'\\''") + "'"
        return updateProxy(route, am) + "\(am) agent-update --check \(agent.rawValue) 2>/dev/null"
    }

    /// Чем кончился последний claude update перед перезапуском, если он не прошел. Баннер вкладки
    /// показывает его, сессия при этом открыта на прежней версии.
    struct UpdateFailure {
        let at: Date
        let code: Int32
        let version: String?
        let log: String
    }

    @Published var updateFailed: UpdateFailure?

    /// Баннеры, которые закрыли в этой вкладке (TabAlert.Item.id). Живут во вкладке, а не в баннере: он создается
    /// заново при каждой смене вкладки.
    @Published var dismissedAlerts: Set<String> = []

    /// Перезапуск так, как выбрано галочкой "Перезапускать с обновлением агента": одна настройка для меню,
    /// ⌘R, палитры и панели сессии.
    static var restartUpdates: Bool { UserDefaults.standard.object(forKey: "restartWithUpdate") as? Bool ?? true }

    /// Человека спрашивает askRestart (RestartQuestion.swift).
    func restartPreferred() {
        if Self.restartUpdates && spec.agent == .claude && spec.utility == nil {
            restartWithUpdate()
        } else {
            restart()
        }
    }

    /// Перезапуск, который ждет обновления агента (PendingRestart.swift). Nil: вкладка ничего не ждет.
    @Published var pendingRestart: PendingRestart?

    /// Команда zsh с окружением входа: код выхода и весь вывод вместе с ошибками.
    nonisolated static func shell(_ command: String) -> (Int32, String) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", command]
        task.environment = LoginEnvironment.shared
        return Subprocess.run(task, merge: true).map { ($0.status, $0.text) } ?? (127, "")
    }

    /// Вписать текст в строку ввода агента, не отправляя. Палитра так подставляет /ask, /shot и другие команды.
    func type(_ text: String) {
        view.send(txt: text)
    }

    /// Вставить заметку Heads up в строку ввода, как вставку из буфера: Claude Code включает bracketed paste,
    /// и переводы строк внутри не отправляют сообщение. Вкладка выходит вперед, фокус в терминале. Заметка, которая уже
    /// стоит в поле, второй раз не вставляется.
    func insertNote(_ note: HeadsUpData.Entry, workspace: Workspace) {
        workspace.show(self)
        Workspace.bringMainWindowForward()
        view.window?.makeFirstResponder(view)
        guard !RemoteInput.holds(workspace.remoteScreen(id.uuidString, from: nil, to: nil)?.draft, note: note.headline) else { return }
        view.pasteText(note.offerText)
    }

    /// Почему текст сейчас не вставить в строку ввода.
    enum InsertIssue: Equatable {
        case closed, waiting, notReady

        func text(_ l: L) -> String {
            switch self {
            case .closed: l.t("Агент в этой вкладке уже вышел", "The agent in this tab has exited")
            case .waiting: l.t("Агент ждет ответа на вопрос. Ответь ему и отправь замечания снова",
                               "The agent is waiting for an answer. Answer it, then send the notes again")
            case .notReady: l.t("Агент еще не принимает ввод. Подожди и отправь снова", "The agent isn't taking input yet. Wait a moment and send again")
            }
        }
    }

    /// Вставить в строку ввода текст в несколько строк, не отправляя: как вставку из буфера (bracketed paste). Без нее
    /// каждый перевод строки стал бы Enter, поэтому пока агент ее не включил, не вставляем ничего. Вкладка выходит вперед.
    func insertText(_ text: String, workspace: Workspace) -> InsertIssue? {
        guard running, !closed else { return .closed }
        guard !questionTakesInput else { return .waiting }
        guard view.terminalInputStateSnapshot()?.bracketedPasteMode == true else { return .notReady }
        workspace.show(self)
        Workspace.bringMainWindowForward()
        view.window?.makeFirstResponder(view)
        view.pasteText(text)
        return nil
    }

    // MARK: Перевод строки ввода (⌘⇧T)

    /// Идет перевод строки ввода. Claude Code на это время уходит в редактор и стирает экран, поэтому внутри
    /// терминала лежит его снимок, сделанный до Ctrl+G (AppTerminalView.freeze), а поверх карточка перевода.
    struct InputTranslation {
        enum Issue: Equatable {
            case notOpened, timeout, cancelled
            case failed(String)
        }
        let started = Date()
        var model: String?
        var provider: String?
        /// Текст строки ввода и перевод: карточка показывает, как один складывается в другой.
        var original: String?
        var english: String?
        var issue: Issue?
        var done = false
        var doneAt: Date?
    }
    @Published var inputTranslation: InputTranslation?
    /// ⌘⇧T без ключа переводчика: во вкладке карточка с полем для ключа (TranslateKeyCard).
    @Published var askingKey = false

    var canTranslateInput: Bool {
        spec.translatesInput && running && LoginEnvironment.translateEditor != nil && editorKey != nil
    }

    /// Чем агент открывает строку ввода во внешнем редакторе. Claude Code всегда Ctrl+G. Codex тоже, если клавишу
    /// не переназначили в ~/.codex/config.toml (open_external_editor), а переназначенную понимаем только ctrl-<буква>.
    var editorKey: String? {
        guard spec.codexSession else { return "\u{07}" }
        return Self.codexConfigEditorKey()
    }

    /// Клавиша из ~/.codex/config.toml и дата файла, по которой она прочитана. Меню спрашивает ее при каждой
    /// перерисовке, а файл меняется редко: перечитываем, только когда сменилась дата.
    private static var codexKeyCache: (modified: Date?, key: String?)?

    private static func codexConfigEditorKey() -> String? {
        let path = (LoginEnvironment.codexHome as NSString).appendingPathComponent("config.toml")
        let modified = (try? FileManager.default.attributesOfItem(atPath: path)[.modificationDate]) as? Date
        if let cache = codexKeyCache, cache.modified == modified { return cache.key }
        let key = codexEditorKey((try? String(contentsOfFile: path, encoding: .utf8)) ?? "")
        codexKeyCache = (modified, key)
        return key
    }

    nonisolated static func codexEditorKey(_ config: String) -> String? {
        guard let match = config.firstMatch(of: #/(?m)^\s*open_external_editor\s*=\s*"([^"]*)"/#) else { return "\u{07}" }
        guard let letter = String(match.output.1).lowercased().wholeMatch(of: #/ctrl-([a-z])/#)?.output.1.unicodeScalars.first
        else { return nil }
        return String(UnicodeScalar(UInt8(letter.value - 96)))
    }

    private func editFile(_ suffix: String) -> String {
        (Workspace.translateDir as NSString).appendingPathComponent("edit-" + id.uuidString.lowercased() + suffix)
    }

    /// Запрос для редактора editor/agentmeister, снимок терминала и Ctrl+G. Редактор переводит файл со строкой ввода
    /// и пишет ход работы в edit-<вкладка>.status.json.
    func translateInput() {
        guard canTranslateInput, !inputBusy else {
            NSSound.beep()
            return
        }
        guard TranslateKey.saved else {
            askingKey = true
            return
        }
        let fm = FileManager.default
        try? fm.createDirectory(atPath: Workspace.translateDir, withIntermediateDirectories: true)
        for suffix in [".status.json", ".cancel"] { try? fm.removeItem(atPath: editFile(suffix)) }
        guard fm.createFile(atPath: editFile(".json"), contents: Data("{}".utf8)) else {
            NSSound.beep()
            return
        }
        view.freeze()
        inputTranslation = InputTranslation()
        view.send(txt: editorKey ?? "\u{07}")
        watchInputTranslation(since: Date(), cancelSent: false)
    }

    /// Esc во время перевода: редактор выйдет, не трогая текст.
    func cancelInputTranslation() {
        guard inputTranslation?.done == false else { return }
        FileManager.default.createFile(atPath: editFile(".cancel"), contents: nil)
    }

    private func watchInputTranslation(since start: Date, cancelSent: Bool) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
            guard let self, var current = self.inputTranslation, !current.done else { return }
            let fm = FileManager.default
            let elapsed = Date().timeIntervalSince(start)
            // запрос так и лежит: Ctrl+G не открыл редактор, например на экране диалог или меню
            if elapsed > 1.5, fm.fileExists(atPath: self.editFile(".json")) {
                try? fm.removeItem(atPath: self.editFile(".json"))
                self.finishInputTranslation(.notOpened, redraw: false)
                return
            }
            if let data = fm.contents(atPath: self.editFile(".status.json")),
               let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if o["state"] as? String == "done" {
                    let issue: InputTranslation.Issue? = o["ok"] as? Bool == true ? nil
                        : o["cancelled"] as? Bool == true ? .cancelled : .failed(o["error"] as? String ?? "")
                    self.inputTranslation?.english = o["english"] as? String
                    self.finishInputTranslation(issue, redraw: true)
                    return
                }
                if current.model == nil, let model = o["model"] as? String {
                    current.model = model
                    current.provider = o["provider"] as? String
                    current.original = o["text"] as? String
                    self.inputTranslation = current
                }
            }
            var cancelSent = cancelSent
            if elapsed > 20, !cancelSent {
                self.cancelInputTranslation()
                cancelSent = true
            }
            if elapsed > 25 {
                self.finishInputTranslation(.timeout, redraw: true)
                return
            }
            self.watchInputTranslation(since: start, cancelSent: cancelSent)
        }
    }

    /// Снимок снимается, когда Claude Code вернулся из редактора и перерисовал экран, а карточка дописала
    /// перевод. Ошибку карточка показывает еще немного.
    private func finishInputTranslation(_ issue: InputTranslation.Issue?, redraw: Bool) {
        guard var current = inputTranslation else { return }
        current.done = true
        current.doneAt = Date()
        current.issue = issue
        inputTranslation = current
        for suffix in [".status.json", ".cancel"] { try? FileManager.default.removeItem(atPath: editFile(suffix)) }
        let wait = issue == nil ? (current.english == nil ? 0.3 : InputTranslationOverlay.reveal + 0.15)
            : issue == .cancelled ? (redraw ? 0.3 : 0) : (redraw ? 0.3 : 0) + 1.6
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) { [weak self] in
            // снимок уходит сразу, без растворения: под ним уже тот же экран, только с переводом
            self?.view.unfreeze()
            self?.inputTranslation = nil
        }
    }

    // MARK: Правка строки ввода в окне (⌘E)

    /// Идет короткий заход в редактор агента (Ctrl+G) за текстом ввода или с новым текстом. Claude Code ждет внешний
    /// редактор, ничего больше не делая (spawnSync): не стримит ответ и не запускает инструменты. Поэтому окно правки
    /// (InputEditorWindow) агента не держит: текст забираем и отдаем двумя заходами по доле секунды, а в окне его
    /// правят сколько угодно, пока агент работает. На время захода в терминале снимок экрана, как при переводе.
    @Published var inputEditorCall = false

    /// Строка ввода сейчас у редактора (перевод или заход окна правки): клавиши и вставка во вкладку не идут.
    var inputBusy: Bool { inputTranslation != nil || inputEditorCall }

    var canEditInput: Bool { canTranslateInput }

    /// ⌘E: окно правки этой вкладки, а если его нет, текст ввода из агента и новое окно с ним. Claude Code раскрывает
    /// в файле редактора вставки [Pasted text #N], поэтому в окне виден их полный текст.
    func editInput() {
        if InputEditorWindow.raise(self) { return }
        callInputEditor(["mode": "read"]) { [weak self] status in
            guard let self, status?["ok"] as? Bool == true, let text = status?["text"] as? String else {
                NSSound.beep()
                return
            }
            InputEditorWindow.open(self, text: text)
        }
    }

    /// Заход в редактор агента с запросом для editor/agentmeister (edit_window). Ответ это его статус, nil, когда
    /// Ctrl+G редактор не открыл: на экране диалог или меню, идет перевод или агент не запущен.
    func callInputEditor(_ request: [String: Any], done: @escaping ([String: Any]?) -> Void) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: Workspace.translateDir, withIntermediateDirectories: true)
        try? fm.removeItem(atPath: editFile(".status.json"))
        guard canEditInput, !inputBusy, let data = try? JSONSerialization.data(withJSONObject: request),
              fm.createFile(atPath: editFile(".json"), contents: data) else {
            done(nil)
            return
        }
        view.freeze()
        inputEditorCall = true
        view.send(txt: editorKey ?? "\u{07}")
        pollInputEditor(since: Date(), done: done)
    }

    private func pollInputEditor(since start: Date, done: @escaping ([String: Any]?) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self] in
            guard let self else { return }
            let fm = FileManager.default
            let elapsed = Date().timeIntervalSince(start)
            var finished = false
            var status: [String: Any]?
            if elapsed > 1.5, fm.fileExists(atPath: self.editFile(".json")) {
                // запрос так и лежит: Ctrl+G не открыл редактор
                try? fm.removeItem(atPath: self.editFile(".json"))
                finished = true
            } else if let data = fm.contents(atPath: self.editFile(".status.json")),
                      let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["state"] as? String == "done" {
                status = o
                finished = true
            } else if elapsed > 5 || !self.running {
                finished = true
            }
            guard finished else {
                self.pollInputEditor(since: start, done: done)
                return
            }
            try? fm.removeItem(atPath: self.editFile(".status.json"))
            // агенту нужно мгновение вернуться из редактора и перерисовать экран, потом снимок убираем
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self else { return }
                self.view.unfreeze()
                self.inputEditorCall = false
                done(status)
            }
        }
    }

    /// Согласованные смены маршрута и режима, которые возьмет следующий запуск, по порядку.
    private var edits: [(inout LaunchSpec) -> Void] = []

    /// Та же сессия с другим маршрутом или режимом. Значение передают целиком, а не переворачивают: пока на экране
    /// вопрос, то же самое могли сменить с телефона. Вкладка, которая уже перезапускается, второй раз не остановится,
    /// новое значение подхватит ее запуск (start).
    private func change(_ edit: @escaping (inout LaunchSpec) -> Void) {
        var now = spec
        edits.forEach { $0(&now) }
        var next = now
        edit(&next)
        if next != now { edits.append(edit) }
        // список не пуст и тогда, когда прежнюю смену никто не взял: сессию не вышло забыть, и вкладка осталась стоять
        if !edits.isEmpty { afterStop { self.relaunch() } }
    }

    /// Та же сессия через proxy, но через другую подписку: nil значит по очереди по всем.
    func switchSubscription(_ name: String?) {
        change {
            $0.direct = false
            $0.subscription = name
        }
    }

    /// Та же сессия через proxy, со строгим режимом или без. Строгость вкладки запоминается при открытии,
    /// и переключатель в настройках ее не меняет: снять или включить ее у открытой вкладки можно только здесь.
    func switchStrict(to on: Bool) { change { $0.strict = on } }

    /// Та же сессия, другой маршрут: через proxy или напрямую.
    func switchRoute(direct: Bool) { change { $0.direct = direct } }

    /// Команда agentmeister над сессией этой вкладки, когда агент уже остановлен, потом продолжение.
    /// Пока команда идет, во вкладке видно, что происходит.
    private func whileStopped(_ note: String, _ args: [String], then: @escaping @MainActor ((ok: Bool, text: String)) -> Void) {
        // команда идет только после выхода агента: иначе Claude Code еще дописывает переписку
        let started = afterStop {
            self.commandFailed = nil
            self.sleeping = nil
            self.view.feed(text: "\r\n\u{1b}[2m" + note + "\u{1b}[0m\r\n")
            let command = self.runCommand
            Task.detached(priority: .userInitiated) {
                let result = command(args)
                await MainActor.run {
                    // вкладку закрыли, пока шла команда: продолжать некуда
                    if self.closed { self.restarting = false } else { then(result) }
                }
            }
        }
        // вкладка в этот момент перезапускалась: молча это выглядело бы выполненным
        if !started { NSSound.beep() }
    }

    /// Команда над сессией вкладки не прошла: сессию не удалили или не сжали. Вкладка говорит об этом баннером.
    struct CommandFailure {
        enum Kind { case forget, slim }
        let kind: Kind
        let at = Date()
        let text: String
    }

    @Published var commandFailed: CommandFailure?

    /// Команда agentmeister и список живых сессий Claude Code. Тесты подставляют свои.
    var runCommand: @Sendable ([String]) -> (ok: Bool, text: String) = { Backend.runForText($0) }
    var liveSessions: @Sendable () -> Set<String> = { Set(Backend.readLive().compactMap(\.sessionId)) }
    /// Ответил ли агент в сессии хоть раз, см. sleepHold.
    var answered: (_ session: String, _ codex: Bool) -> Bool = { SessionContext.answered($0, codex: $1) }

    /// Сколько ждать, пока Claude Code закончит с сессией после выхода оболочки вкладки.
    nonisolated static let releaseTimeout: Double = 10

    /// Выполнить action, когда сессию вкладки больше никто не держит. Оболочка вкладки выходит сразу, а сам Claude Code
    /// закрывается еще несколько секунд и дописывает переписку: удалить или сжать ее в это время agentmeister
    /// откажется, а второй Claude на той же переписке перемешал бы ответы. Дольше releaseTimeout не ждем.
    private func whenReleased(_ action: @escaping @MainActor () -> Void) {
        guard spec.agent == .claude, spec.utility == nil, let sid = sessionId else { return action() }
        let live = liveSessions
        Task.detached(priority: .userInitiated) {
            let start = Date()
            while live().contains(sid), Date().timeIntervalSince(start) < Self.releaseTimeout {
                try? await Task.sleep(for: .milliseconds(200))
            }
            await MainActor.run {
                if self.closed { self.restarting = false } else { action() }
            }
        }
    }

    /// Что сделать, когда процесс вкладки завершится. SwiftTerm молча не запускает новый процесс, пока старый
    /// не завершился до конца, поэтому перезапуск ждет его выхода, а не стартует сразу после terminate().
    private var pendingAfterExit: (@MainActor () -> Void)?

    /// False: вкладка закрыта или уже перезапускается, и action не выполнится.
    /// keepsSession: action работает с той же сессией, поэтому ждет, пока прежний процесс ее отпустит.
    @discardableResult
    private func afterStop(keepsSession: Bool = true, _ action: @escaping @MainActor () -> Void) -> Bool {
        guard !closed else { return false }
        if restarting {
            // агент еще не вышел: повторяем сигнал, а действие остается первым
            if running, pendingAfterExit != nil { view.terminate() }
            // вкладка засыпала, а с ней хотят работать: slept сразу запустит ее снова
            if asleep { sleeping = nil }
            return false
        }
        // пока вкладка стояла, ее сессию продолжили в другой (/resume внутри агента): переходим туда. Живую сессию вне
        // вкладок здесь не ищем: ею может быть свой же агент, который еще не вышел
        if keepsSession, !running, let sid = sessionId,
           let other = Workspace.main?.tabs.first(where: { $0 !== self && $0.running && $0.sessionId == sid }) {
            Workspace.main?.show(other)
            return false
        }
        restarting = true
        stoppingAt = Date()
        RemoteBridge.shared.tabStarting()
        let step: @MainActor () -> Void = { keepsSession ? self.whenReleased(action) : action() }
        if running {
            pendingAfterExit = step
            view.terminate()
        } else {
            step()
        }
        return true
    }

    /// Сжать сессию (старые скриншоты и длинные выводы) и продолжить ее, как /slim.
    /// then: первый запрос сессии после сжатия, например /compact, чтобы сжать и сам разговор.
    func slim(note: String, then prompt: String = "") {
        guard let sid = sessionId, spec.agent == .claude else { return }
        whileStopped(note, ["sessions", "slim", sid, "-y"]) { result in
            // не сжалась: сессия все равно открывается, но без запроса, который рассчитывал на сжатую
            self.relaunch(prompt: result.ok ? prompt : "")
            if !result.ok { self.commandFailed = CommandFailure(kind: .slim, text: result.text) }
        }
    }

    /// Вписать команду агенту и отправить ее, как будто ее набрали и нажали Enter.
    func submit(_ text: String) {
        view.send(txt: text + "\r")
    }

    /// Удалить сессию без следа и открыть чистую в той же папке, как /forget.
    func forget(note: String) {
        guard let sid = sessionId, spec.agent == .claude else { fresh(); return }
        whileStopped(note, ["sessions", "rm", sid, "-y"]) { result in
            if result.ok { return self.startFresh() }
            // переписка осталась на диске: чистая сессия сделала бы вид, что она удалена. Вкладка стоит с прежней
            self.restarting = false
            self.commandFailed = CommandFailure(kind: .forget, text: result.text)
        }
    }

    /// Переименовать сессию, как /rename. Работает и на ходу: Claude Code дописывает название в конец переписки.
    /// Вкладка показывает новое название сразу, а если записать его не вышло, возвращает прежнее.
    /// С [quiet] об отказе говорит не Mac, а тот, кто просил: в ответе false.
    @discardableResult
    func rename(_ title: String, backend: Backend, quiet: Bool = false) -> Task<Bool, Never> {
        guard let sid = sessionId else { return Task { false } }
        let before = Self.splitTitle(self.title).name
        showRenamed(title, session: sid)
        return Task {
            guard await !backend.perform(["sessions", "rename", sid, title], quiet: quiet) else { return true }
            guard let r = renamed, r.session == sid, r.name == title else { return false }
            renamed = nil
            self.title = Self.splitTitle(self.title).mark + before
            return false
        }
    }

    /// Название есть только у сессии Claude Code.
    var canRename: Bool { spec.agent == .claude && !spec.terminal && spec.utility == nil && sessionId != nil }

    /// Название, которое дали из приложения, пока агент шлет в заголовке терминала прежнее (stale).
    private var renamed: (session: String, name: String, stale: Set<String>)?

    func showRenamed(_ name: String, session: String) {
        let now = Self.splitTitle(title)
        var stale = renamed?.session == session ? renamed!.stale : []
        stale.insert(now.name)
        stale.remove(name)
        renamed = (session, name, stale)
        title = now.mark + name
    }

    /// Заголовок для вкладки: прежнее название меняем на новое, а любое другое значит, что агент уже обновил свое.
    func titleAfterRename(_ next: String) -> String {
        guard let r = renamed else { return next }
        let (mark, name) = Self.splitTitle(next)
        if r.session == sessionId, r.stale.contains(name) { return mark + r.name }
        renamed = nil
        return next
    }

    /// Claude Code ставит перед названием значок состояния с пробелом ("✳ Название").
    nonisolated static func splitTitle(_ title: String) -> (mark: String, name: String) {
        guard let first = title.first, !first.isLetter, !first.isNumber, title.dropFirst().first == " " else { return ("", title) }
        return (String(title.prefix(2)), String(title.dropFirst(2)))
    }

    /// Новая сессия в той же вкладке. Нынешняя остается в списке сессий.
    func fresh() {
        if !afterStop(keepsSession: false, { self.startFresh() }) { NSSound.beep() }
    }

    private func startFresh() {
        spec.startOver()
        if spec.oriCode { spec.oriSession = LaunchSpec.newOriSession() }
        sessionId = spec.oriSession
        start()
    }

    /// Перезапуск продолжает ту же сессию, если ее id уже известен. У Codex так же, по id треда.
    func restart() {
        afterStop { self.relaunch() }
    }

    /// Остановить агента и оставить вкладку на месте. Можно ли это сейчас, решает sleepHold (Sleep.swift).
    func sleep() {
        guard running, !restarting, !closed else { return }
        freed = Demo.active ? 642_000_000 : ProcessTree.memory(of: shellPid)
        afterStop(keepsSession: false) { self.slept() }
        sleeping = Date()
    }

    /// Процесс вышел. Пока он выходил, вкладку могли разбудить или сменить ей маршрут.
    private func slept() {
        restarting = false
        if !asleep || !edits.isEmpty { restart() }
    }

    /// Продолжить сессию спящей вкладки с тем же маршрутом и строгостью. False, если она не просыпается: сессия идет в
    /// другом месте.
    @discardableResult
    func wake() -> Bool {
        guard asleep, !closed, !waking else { return waking }
        if restarting {
            sleeping = nil
            return true
        }
        // сессию тем временем продолжили в iTerm2: второй Claude перемешал бы ответы. Сразу после сна там еще свой же
        // процесс, который выходит
        if let sid = sessionId, !releasing, Workspace.main?.liveElsewhere.contains(sid) == true {
            Workspace.main?.notice = sid
            return false
        }
        // не результат afterStop: у Codex и Ori запуск идет сразу, внутри него, и start уже снял отметку
        waking = true
        let started = afterStop { self.relaunch() }
        if !started { waking = false }
        return started
    }

    /// Вкладка только что уснула: в реестре Claude Code еще может стоять ее же процесс.
    var releasing: Bool { sleeping.map { Date().timeIntervalSince($0) < Self.releaseTimeout } ?? false }

    /// Вкладка перезапускается или ждет обновления.
    var restartPending: Bool { restarting || pendingRestart != nil }

    /// Сессию этой завершившейся вкладки открыли снова: продолжаем ее здесь же, с маршрутом и режимом, которые
    /// выбрали теперь. remoteControl nil: его не выбирали, остается настройка вкладки.
    func reopen(_ asked: LaunchSpec, remoteControl: Bool? = nil) {
        edits.append {
            $0.projectName = asked.projectName
            $0.projectPath = asked.projectPath
            $0.direct = asked.direct
            $0.subscription = asked.subscription
            $0.strict = asked.strict
            $0.routeRemembered = asked.routeRemembered
            $0.remoteControl = remoteControl ?? ($0.remoteControl || asked.remoteControl)
            $0.awake = $0.awake || asked.awake
        }
        afterStop { self.relaunch(prompt: asked.firstPrompt) }
    }

    /// Запуск той же сессии, когда агент уже остановлен. Последний шаг любого перезапуска.
    private func relaunch(prompt: String = "") {
        if let sid = sessionId, spec.utility == nil {
            spec.resumeId = sid
            spec.firstPrompt = prompt
            spec.images = []
        }
        if spec.agent == .agy && sessionId == nil {
            spec.firstPrompt = ""
            spec.images = []
        }
        start()
        // запрос нужен один раз: иначе восстановленная после перезапуска приложения вкладка повторила бы его
        if !prompt.isEmpty { spec.firstPrompt = "" }
    }

    func terminate() {
        closed = true
        if pendingRestart != nil {
            pendingRestart = nil
            AgentUpdateRunner.shared.stopWaiting(id)
        }
        pendingAfterExit = nil
        caffeinate?.terminate()
        caffeinate = nil
        if running { view.terminate() }
    }

    var shellPid: pid_t { view.process?.shellPid ?? 0 }

    // MARK: LocalProcessTerminalViewDelegate

    func sizeChanged(source: LocalProcessTerminalView, newCols: Int, newRows: Int) {}

    func setTerminalTitle(source: LocalProcessTerminalView, title: String) {
        // программа может прислать заголовок любой длины, а он уходит в список вкладок телефона
        let trimmed = String(title.trimmingCharacters(in: .whitespaces).prefix(300))
        // агент может обновлять заголовок с каждым кадром спиннера: одинаковый не публикуем, иначе вкладка
        // перерисовывается впустую
        let next = titleAfterRename(trimmed.isEmpty ? spec.projectName : trimmed)
        if self.title != next { self.title = next }
    }

    func hostCurrentDirectoryUpdate(source: TerminalView, directory: String?) {}

    func processTerminated(source: TerminalView, exitCode: Int32?) {
        running = false
        caffeinate?.terminate()
        caffeinate = nil
        self.exitCode = exitCode
        status = nil
        if let action = pendingAfterExit {
            // перезапуск, о котором попросили: даем SwiftTerm вернуть сессию в покой и продолжаем
            pendingAfterExit = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { action() }
            return
        }
        if let asked = exitAskedAt, Date().timeIntervalSince(asked) < Self.exitWindow {
            exitAskedAt = nil
            onExit?()
            let id = self.id
            DispatchQueue.main.async { Workspace.main?.close(id) }
            return
        }
        showExit()
    }

    /// Процесс не создался: у системы кончились процессы, терминалы или открытые файлы. processTerminated тогда не
    /// приходит, и без этого вкладка считалась бы идущей, а перезапуск вечно ждал бы выхода. Причину SwiftTerm уже
    /// написал в терминал.
    func processFailedToStart(source: TerminalView, error: LocalProcessError) {
        running = false
        restarting = false
        pendingAfterExit = nil
        exitCode = nil
        status = nil
        showExit()
    }

    private func showExit() {
        let code = exitCode.map(String.init) ?? "?"
        let key = ShortcutStore.shared.label(.restart)
        view.feed(text: "\r\n\u{1b}[2m[exit \(code)" + (exitHint && !key.isEmpty ? ". " + key : "") + "]\u{1b}[0m\r\n")
        onExit?()
    }
}
