import AppKit
import Foundation

/// Обновления агентов из приложения: очередь по одному агенту, как у листа при запуске и у карточек в Настройки ›
/// Агенты. Два brew upgrade сразу спорили бы за блокировку Homebrew, и второй молча висел бы. Пока агент обновляется,
/// раз в секунду читается agent-update/<агент>.json, который пишет agentmeister agent-update, и размер файла, который
/// скачивает Homebrew. Отсюда процент, скорость и сколько осталось.
@MainActor
final class AgentUpdateRunner: ObservableObject {
    static let shared = AgentUpdateRunner()

    enum State: Equatable {
        case queued
        case running
        /// Последняя строка вывода, пустая, если команда ничего не напечатала.
        case done(String)
        case failed(String)
        /// Остановили кнопкой: Homebrew докачает скачанное в следующий раз.
        case stopped

        var active: Bool { self == .queued || self == .running }
    }

    struct Progress: Equatable {
        enum Phase: Equatable { case preparing, downloading, installing, working }
        var phase: Phase = .preparing
        var started: Date = Date()
        var bytes: Int64?
        var total: Int64?
        /// Байт в секунду за последние секунды скачивания.
        var speed: Double?
        var command: String?

        var fraction: Double? {
            guard let bytes, let total, total > 0 else { return nil }
            return min(1, Double(bytes) / Double(total))
        }
    }

    @Published private(set) var states: [LaunchSpec.Agent: State] = [:]
    @Published private(set) var progress: [LaunchSpec.Agent: Progress] = [:]
    /// Агенты текущей пачки по порядку очереди: индикатор в шапке пишет "1 из 2". Новая пачка начинается, когда
    /// ставят в очередь при пустой очереди.
    @Published private(set) var batch: [LaunchSpec.Agent] = []
    /// channel: смена канала Claude Code вместо обычного обновления, у нее тот же ход и та же очередь.
    private var queue: [(agent: LaunchSpec.Agent, route: BrowserRoute, channel: String?)] = []
    private var current: (agent: LaunchSpec.Agent, process: Process, launched: Date)?
    private var stopped: Set<LaunchSpec.Agent> = []
    private var timer: Timer?
    private var samples: [(Date, Int64)] = []

    /// Код выхода и весь вывод последнего обновления агента: баннер вкладки показывает его в журнале.
    private(set) var reports: [LaunchSpec.Agent: (code: Int32, output: String)] = [:]
    /// Кто ждет конца обновления: вкладки, которые перезапустятся после него.
    private var waiters: [(id: UUID, agent: LaunchSpec.Agent, done: (State) -> Void)] = []

    /// Позвать done один раз, когда обновление агента закончится, не удастся или его остановят.
    func wait(_ agent: LaunchSpec.Agent, id: UUID, done: @escaping (State) -> Void) {
        waiters.removeAll { $0.id == id }
        waiters.append((id, agent, done))
    }

    func stopWaiting(_ id: UUID) { waiters.removeAll { $0.id == id } }

    func awaited(_ agent: LaunchSpec.Agent) -> Bool { waiters.contains { $0.agent == agent } }

    func tellWaiters(_ agent: LaunchSpec.Agent, _ state: State) {
        let ready = waiters.filter { $0.agent == agent }
        waiters.removeAll { $0.agent == agent }
        ready.forEach { $0.done(state) }
    }

    static let statusDir = (Workspace.appDir as NSString).appendingPathComponent("agent-update")

    func state(_ agent: LaunchSpec.Agent) -> State? { states[agent] }

    /// Идет ли обновление сейчас: кто-то качается или ждет в очереди.
    var busy: Bool { states.values.contains(where: \.active) }

    /// Агент, который обновляется сейчас: его имя видно в строке "ждет, пока обновится".
    var running: LaunchSpec.Agent? { states.first { $0.value == .running }?.key }

    func enqueue(_ agent: LaunchSpec.Agent, route: BrowserRoute, channel: String? = nil) {
        guard states[agent]?.active != true else { return }
        if !states.values.contains(where: \.active) { batch = [] }
        batch.append(agent)
        states[agent] = .queued
        progress[agent] = nil
        queue.append((agent, route, channel))
        next()
    }

    /// Остановить можно, только пока файл готовится или качается. Когда Homebrew уже заменяет файлы, обрыв
    /// может оставить агента без старой версии и без новой, и он перестанет запускаться во всех вкладках.
    /// У установщика без размера (claude update, npm) фазу не видно, его тоже не прерываем.
    func canStop(_ agent: LaunchSpec.Agent) -> Bool {
        guard states[agent] == .running, let phase = progress[agent]?.phase else { return false }
        return phase == .preparing || phase == .downloading
    }

    /// В очереди: убрать. Идет и еще качает: остановить процесс со всеми потомками, кеш Homebrew докачает в другой раз.
    func cancel(_ agent: LaunchSpec.Agent) {
        if let index = queue.firstIndex(where: { $0.agent == agent }) {
            queue.remove(at: index)
            states[agent] = nil
            tellWaiters(agent, .stopped)
            return
        }
        guard let current, current.agent == agent, canStop(agent) else { return }
        stopped.insert(agent)
        let pid = current.process.processIdentifier
        Task.detached { Self.killTree(pid) }
    }

    /// Итог показан, строка больше не нужна: карточка снова показывает версию.
    func forget(_ agent: LaunchSpec.Agent) {
        guard states[agent]?.active != true else { return }
        states[agent] = nil
        progress[agent] = nil
    }

    private func next() {
        guard current == nil, !queue.isEmpty else { return }
        let (agent, route, channel) = queue.removeFirst()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        // весь вывод, чтобы код выхода был кодом обновления, а не tail
        task.arguments = ["-c", channel.map { TerminalTab.channelCommand(route: route, channel: $0) }
                                ?? TerminalTab.updateCommand(route: route, agent: agent, tail: false)]
        task.environment = LoginEnvironment.shared
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = pipe
        task.standardInput = FileHandle.nullDevice
        let launched = Date()
        guard (try? task.run()) != nil else {
            states[agent] = .failed("")
            tellWaiters(agent, .failed(""))
            next()
            return
        }
        current = (agent, task, launched)
        states[agent] = .running
        progress[agent] = Progress(started: launched)
        samples = []
        startTimer()
        Task.detached {
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            task.waitUntilExit()
            let out = (String(data: data, encoding: .utf8) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let code = task.terminationStatus
            await MainActor.run { self.finish(agent, code: code, output: out) }
        }
    }

    private func finish(_ agent: LaunchSpec.Agent, code: Int32, output: String) {
        let last = output.split(separator: "\n").last.map(String.init) ?? ""
        if stopped.remove(agent) != nil {
            states[agent] = .stopped
        } else {
            states[agent] = code == 0 ? .done(last) : .failed(last)
        }
        reports[agent] = (code, output)
        progress[agent] = nil
        UpdateCheck.cache[agent.rawValue] = nil
        current = nil
        timer?.invalidate()
        timer = nil
        if let state = states[agent] { tellWaiters(agent, state) }
        next()
    }

    private func startTimer() {
        timer?.invalidate()
        let t = Timer(timeInterval: 1, repeats: true) { _ in
            MainActor.assumeIsolated { AgentUpdateRunner.shared.poll() }
        }
        t.tolerance = 0.2
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    private func poll() {
        guard let current else { return }
        let agent = current.agent, launched = current.launched, dir = Self.statusDir
        Task.detached(priority: .utility) {
            let sample = Self.read(agent: agent, since: launched, dir: dir)
            await MainActor.run { self.apply(agent, sample) }
        }
    }

    private func apply(_ agent: LaunchSpec.Agent, _ sample: Progress?) {
        guard current?.agent == agent, var p = progress[agent] else { return }
        if let sample {
            p.phase = sample.phase
            p.command = sample.command ?? p.command
            p.total = sample.total ?? p.total
            p.bytes = sample.bytes
            if let bytes = sample.bytes, sample.phase == .downloading {
                let now = Date()
                samples.append((now, bytes))
                samples.removeAll { now.timeIntervalSince($0.0) > 6 }
                if let first = samples.first, now.timeIntervalSince(first.0) >= 2 {
                    p.speed = Double(bytes - first.1) / now.timeIntervalSince(first.0)
                }
            }
        }
        if p != progress[agent] { progress[agent] = p }
    }

    /// Ход обновления по файлу agent-update и кешу Homebrew. Файл от прошлого запуска не считается.
    nonisolated static func read(agent: LaunchSpec.Agent, since: Date, dir statusDir: String) -> Progress? {
        let path = (statusDir as NSString).appendingPathComponent(agent.rawValue + ".json")
        guard let data = FileManager.default.contents(atPath: path),
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let started = o["started"] as? Double, started >= since.timeIntervalSince1970 - 5 else { return nil }
        var p = Progress(started: Date(timeIntervalSince1970: started))
        p.command = o["command"] as? String
        p.total = (o["total"] as? NSNumber)?.int64Value
        let phase = o["phase"] as? String
        if phase == "preparing" { p.phase = .preparing; return p }
        let fm = FileManager.default
        let download = o["download"] as? String
        if let download {
            if let size = fileSize(download + ".incomplete") {
                p.phase = .downloading
                p.bytes = size
                return p
            }
            if let size = fileSize(download), let mtime = modified(download), mtime.timeIntervalSince1970 >= started - 1 {
                p.phase = .installing
                p.bytes = size
                return p
            }
        }
        // адрес мог смениться, если brew upgrade сам обновил свои данные: самый свежий .incomplete после старта
        let dir = download.map { ($0 as NSString).deletingLastPathComponent }
            ?? (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/Homebrew/downloads")
        if (o["command"] as? String)?.hasPrefix("brew") == true,
           let names = try? fm.contentsOfDirectory(atPath: dir) {
            let fresh = names.filter { $0.hasSuffix(".incomplete") }
                .map { (dir as NSString).appendingPathComponent($0) }
                .compactMap { file in modified(file).map { (file, $0) } }
                .filter { $0.1.timeIntervalSince1970 >= started - 1 }
                .max { $0.1 < $1.1 }
            if let fresh, let size = fileSize(fresh.0) {
                p.phase = .downloading
                p.bytes = size
                if download.map({ fresh.0 != $0 + ".incomplete" }) ?? true { p.total = nil }
                return p
            }
        }
        p.phase = .working
        return p
    }

    nonisolated private static func fileSize(_ path: String) -> Int64? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.size].flatMap { ($0 as? NSNumber)?.int64Value }
    }

    nonisolated private static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    /// Процесс обновления запущен через zsh и proxy run, brew и curl его потомки: остановить надо всех.
    nonisolated static func killTree(_ pid: pid_t) {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-P", String(pid)]
        let pipe = Pipe()
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        if (try? task.run()) != nil {
            let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            task.waitUntilExit()
            for child in out.split(separator: "\n").compactMap({ pid_t($0) }) { killTree(child) }
        }
        kill(pid, SIGTERM)
    }

    static func canRetry(_ state: State) -> Bool {
        switch state {
        case .failed, .stopped: return true
        default: return false
        }
    }

    /// Итог обновления одной строкой: вывод команды или запасной текст, если он пустой.
    static func outcome(_ state: State, l: L) -> String? {
        switch state {
        case .done(let line): return line.isEmpty ? l.t("Обновлен", "Updated") : line
        case .failed(let line): return line.isEmpty ? l.t("Обновление не удалось", "The update failed") : line
        case .stopped: return l.t("Остановлено, Homebrew докачает в следующий раз", "Stopped, Homebrew resumes the download next time")
        default: return nil
        }
    }

    /// Строка состояния под именем агента: "343 из 364 МБ · 0,7 МБ/с · около 30 с" и подобные.
    static func describe(_ p: Progress, l: L) -> String {
        let elapsed = l.t("идет ", "running ") + duration(Date().timeIntervalSince(p.started), l)
        switch p.phase {
        case .preparing:
            return l.t("Готовится, ", "Getting ready, ") + elapsed
        case .installing:
            return l.t("Скачан, Homebrew ставит новую версию", "Downloaded, Homebrew is installing it")
        case .working:
            return (p.command.map { $0 + " · " } ?? "") + elapsed
        case .downloading:
            var parts: [String] = []
            if let bytes = p.bytes, let total = p.total, total > 0 {
                parts.append(l.t("\(mb(bytes, l)) из \(mb(total, l)) МБ", "\(mb(bytes, l)) of \(mb(total, l)) MB"))
            } else if let bytes = p.bytes {
                parts.append(l.t("скачано \(mb(bytes, l)) МБ", "\(mb(bytes, l)) MB downloaded"))
            }
            if let speed = p.speed, speed > 0 {
                parts.append(l.t("\(mb(Int64(speed), l, decimals: 1)) МБ/с", "\(mb(Int64(speed), l, decimals: 1)) MB/s"))
                if let bytes = p.bytes, let total = p.total, total > bytes {
                    parts.append(l.t("около ", "about ") + duration(Double(total - bytes) / speed, l))
                }
            }
            return parts.isEmpty ? elapsed : parts.joined(separator: " · ")
        }
    }

    static func mb(_ bytes: Int64, _ l: L, decimals: Int? = nil) -> String {
        let value = Double(bytes) / 1_048_576
        let digits = decimals ?? (value < 10 ? 1 : 0)
        let text = String(format: "%.\(digits)f", value)
        return l.en ? text : text.replacingOccurrences(of: ".", with: ",")
    }

    static func duration(_ seconds: Double, _ l: L) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 60 { return l.t("\(s) с", "\(s) s") }
        if s < 3600 { return l.t("\(s / 60) мин \(s % 60) с", "\(s / 60) min \(s % 60) s") }
        return l.t("\(s / 3600) ч \(s % 3600 / 60) мин", "\(s / 3600) h \(s % 3600 / 60) min")
    }

    /// Демо: Claude Code скачивается, Antigravity ждет очереди.
    func demo() {
        states = [.claude: .running, .agy: .queued]
        batch = [.claude, .agy]
        progress = [.claude: Progress(phase: .downloading, started: Date().addingTimeInterval(-492), bytes: 359_661_568,
                                      total: 381_681_664, speed: 734_003, command: "brew upgrade --cask claude-code")]
    }
}
