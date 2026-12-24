import AppKit
import Foundation

/// Запуск команды host-run, как его записал исполнитель (libexec/agentmeister/lib/host_runs.py). Записи лежат в его
/// закрытой папке: сессия в песочнице не может ни писать туда, ни читать оттуда.
struct HostRunRecord: Decodable, Hashable, Identifiable {
    let id: String
    let name: String
    var cwd: String?
    var run: [String]?
    var runner: Int32?
    /// Вкладка, которая запустила команду. Назвал ее сам клиент, поэтому это только подпись.
    var tab: String?
    var session: Bool?
    var start: Double
    var end: Double?
    var code: Int32?
    var stopped: Bool?
    var cut: Bool?
    var lost: Bool?

    var running: Bool { end == nil && lost != true }
}

/// Последний запуск команды для строки и листа. Записи еще нет или ее не будет (исполнитель старой версии, отказ):
/// тогда это команда, которую запустило окно, и вывод у нее самой.
@MainActor
struct HostRunShown {
    enum Phase { case running, passed, failed, stopped, lost }

    let phase: Phase
    let start: Date
    let end: Date?
    let code: Int32?
    let record: HostRunRecord?
    var window: CommandRun?

    init(_ record: HostRunRecord) {
        phase = record.running ? .running : record.lost == true ? .lost : record.stopped == true ? .stopped
            : record.code == 0 ? .passed : .failed
        start = Date(timeIntervalSince1970: record.start)
        end = record.end.map { Date(timeIntervalSince1970: $0) }
        code = record.code
        self.record = record
    }

    init(_ run: CommandRun) {
        phase = run.phase == .running ? .running : run.stopped ? .stopped : run.phase == .done ? .passed : .failed
        start = run.started
        end = run.finished
        code = run.code
        record = nil
        window = run
    }

    /// Запись новее запуска из окна это он и есть или команда, запущенная после него.
    init?(record: HostRunRecord?, window: CommandRun?) {
        if let window, (record?.start ?? 0) < window.started.timeIntervalSince1970 {
            self.init(window)
        } else if let record {
            self.init(record)
        } else {
            return nil
        }
    }

    func line(_ l: L, now: Date = Date()) -> String {
        let took = CommandSheet.clock((end ?? now).timeIntervalSince(start), l)
        let ago = end.map { " · " + l.agoLong($0.timeIntervalSince1970) } ?? ""
        switch phase {
        case .running: return l.t("идет ", "running ") + took
        case .passed: return l.t("прошла за ", "passed in ") + took + ago
        case .failed: return l.t("не прошла, код \(code ?? 1)", "failed, exit code \(code ?? 1)") + ago
        case .stopped: return l.t("остановлена", "stopped") + ago
        case .lost: return l.t("прервана", "cut off") + ago
        }
    }
}

/// Вывод команды: разбор для показа и хвост для агента.
enum HostRunLog {
    /// Больше этого в лист не читаем: важен конец.
    static let limit = 400_000

    /// Строки без цветов и управления терминалом; от прогресса, который переписывает строку через \r, последний вид.
    static func lines(_ text: String) -> [String] {
        let plain = text.replacingOccurrences(of: "\u{1b}\\][^\u{07}\u{1b}]*(\u{07}|\u{1b}\\\\)|\u{1b}\\[[0-9;?]*[ -/]*[@-~]", with: "",
                                              options: .regularExpression)
            .replacingOccurrences(of: "\r\n", with: "\n")
        var out = plain.split(separator: "\n", omittingEmptySubsequences: false).map { line in
            String(line.split(separator: "\r").last ?? "")
        }
        while out.last?.isEmpty == true { out.removeLast() }
        return out
    }

    /// Конец вывода одним сообщением для строки ввода агента, или nil, если отдавать нечего. Управляющие символы
    /// уходят: вывод чужой программы не должен закончить вставку раньше и нажать Enter.
    static func excerpt(_ text: String, title: String, count: Int = 60, bytes: Int = 8000) -> String? {
        var tail: [String] = [], size = 0
        for line in lines(text).reversed() where tail.count < count {
            let short = line.count > 500 ? line.prefix(500) + "…" : line
            size += short.utf8.count + 1
            if size > bytes { break }
            tail.append(short.replacingOccurrences(of: "\t", with: "    "))
        }
        while tail.last?.allSatisfy(\.isWhitespace) == true { tail.removeLast() }
        guard !tail.isEmpty else { return nil }
        return RemoteInput.clean(title + "\n```\n" + tail.reversed().joined(separator: "\n") + "\n```")
    }
}

/// Команды host-run из окна: запуск, остановка и записи исполнителя. Запускает и останавливает только человек кликом:
/// ни запрос файлом от сессии, ни телефон, ни ссылка сюда не ведут. Выполняет команду исполнитель, и только ту, что
/// уже есть в белом списке.
@MainActor
final class HostRuns: ObservableObject {
    static let shared = HostRuns()

    /// Новые первыми.
    @Published private(set) var records: [HostRunRecord] = []
    /// Исполнитель поднимается ради этой команды.
    @Published private(set) var waking: Set<String> = []

    nonisolated static var folder: String { (AppDirs.state as NSString).appendingPathComponent("host-run/runs") }
    nonisolated static let keep: TimeInterval = 3 * 86400

    static func args(_ name: String) -> [String] { ["host-run", name] }

    func shown(_ name: String) -> HostRunShown? {
        HostRunShown(record: records.first { $0.name == name }, window: CommandRuns.shared.latest(Self.args(name)))
    }

    func refresh() async {
        if Demo.active {
            records = Self.demoRuns.map(\.record)
            return
        }
        let fresh = await Task.detached(priority: .utility) { Self.read(Self.folder) }.value
        if fresh != records { records = fresh }
    }

    /// Пока команды на экране: чаще, если одна идет, и один раз, если окно позади.
    func watch(active: Bool) async {
        while !Task.isCancelled {
            await refresh()
            if !active { return }
            try? await Task.sleep(for: .seconds(records.contains(where: \.running) ? 1 : 3))
        }
    }

    nonisolated static func read(_ folder: String, now: Date = Date(), alive: (Int32) -> Bool = { kill($0, 0) == 0 || errno == EPERM }) -> [HostRunRecord] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder)) ?? []
        return names.filter { $0.range(of: #"^[0-9]{13}-[0-9a-f]{8}\.json$"#, options: .regularExpression) != nil }
            .sorted(by: >).prefix(100).compactMap { name in
                guard let data = FileManager.default.contents(atPath: (folder as NSString).appendingPathComponent(name)),
                      var record = try? JSONDecoder().decode(HostRunRecord.self, from: data), record.id + ".json" == name,
                      now.timeIntervalSince1970 - (record.end ?? record.start) < keep || record.end == nil else { return nil }
                // исполнителя нет, а итог он не записал: чем кончилась команда, уже не узнать
                if record.end == nil, !(record.runner.map(alive) ?? false) { record.lost = true }
                return record
            }
    }

    /// Конец вывода. Если прочитан не с начала, первая строка могла быть неполной, ее нет.
    nonisolated static func output(_ record: HostRunRecord, in folder: String = folder, limit: Int = HostRunLog.limit) -> String {
        guard let file = FileHandle(forReadingAtPath: (folder as NSString).appendingPathComponent(record.id + ".log")) else { return "" }
        defer { try? file.close() }
        let size = (try? file.seekToEnd()) ?? 0
        let from = size > UInt64(limit) ? size - UInt64(limit) : 0
        guard (try? file.seek(toOffset: from)) != nil, let data = try? file.readToEnd() else { return "" }
        let text = String(decoding: data, as: UTF8.self)
        guard from > 0, let line = text.firstIndex(where: \.isNewline) else { return text }
        return String(text[text.index(after: line)...])
    }

    /// Запустить команду из белого списка. Идущая второй раз не запускается. Исполнитель не запущен: сначала он.
    func start(_ name: String, backend: Backend) {
        guard shown(name)?.phase != .running, !waking.contains(name) else { return }
        waking.insert(name)
        Task {
            if !Demo.active { await wake(backend) }
            waking.remove(name)
            CommandRuns.shared.start(Self.args(name), title: name, icon: "play.rectangle", host: .main, sheet: false) {
                await self.refresh()
            }
            // запись появляется, как только исполнитель начал команду
            for _ in 0..<5 where !Demo.active {
                try? await Task.sleep(for: .milliseconds(300))
                await refresh()
            }
        }
    }

    private func wake(_ backend: Backend) async {
        let socket = (AppDirs.state as NSString).appendingPathComponent("host-run/host-run.sock")
        func listening() async -> Bool {
            await Task.detached {
                guard let fd = OriStatus.connect(socket, timeout: 1) else { return false }
                close(fd)
                return true
            }.value
        }
        if await listening() { return }
        Backend.startHostRunner()
        for _ in 0..<20 {
            try? await Task.sleep(for: .milliseconds(300))
            if await listening() { break }
        }
        backend.refresh()
    }

    /// Остановить. Команду агента останавливает исполнитель по id записи, а без записи есть только свой клиент.
    func stop(_ shown: HostRunShown, backend: Backend) {
        guard let record = shown.record else {
            shown.window?.stop()
            return
        }
        Task {
            _ = await backend.perform(["host-run", "stop", record.id])
            await refresh()
        }
    }
}

extension AppState {
    /// Команды host-run, чья папка лежит в этом проекте. Домашней папке принадлежит только она сама, как у сессий: иначе
    /// в ней стояли бы команды всех проектов. Пусто и у agentmeister, который списка еще не отдает.
    func hostCommands(in path: String) -> [HostRun.Command] {
        let owner = backlogOwner(path), home = path == NSHomeDirectory()
        return (hostRun?.list ?? []).filter { backlogOwner($0.cwd) == owner || !home && $0.cwd.hasPrefix(path + "/") }
    }
}

/// Демо для скриншотов: запуски из host-runs.json, время в них отсчитано назад от сейчас.
extension HostRuns {
    struct DemoRun: Decodable {
        var record: HostRunRecord
        let log: String
    }

    static var demoRuns: [DemoRun] = {
        guard let path = Demo.file("host-runs.json"), let data = FileManager.default.contents(atPath: path),
              var runs = try? JSONDecoder().decode([DemoRun].self, from: data) else { return [] }
        let now = Date().timeIntervalSince1970
        for i in runs.indices {
            runs[i].record.start += now
            runs[i].record.end? += now
        }
        return runs
    }()

    /// Сцены host-run…: команда агента идет, вывод упавшей, экран проекта.
    func demo(_ scene: String, workspace: Workspace, ui: UIState) {
        for i in Self.demoRuns.indices where Self.demoRuns[i].record.session == true {
            Self.demoRuns[i].record.tab = workspace.current?.id.uuidString.lowercased()
        }
        records = Self.demoRuns.map(\.record)
        switch scene {
        case "host-run-log": ui.hostRunOutput = HostRunTarget(name: Self.demoRuns.last?.record.name ?? "")
        case "host-run-running": ui.hostRunOutput = HostRunTarget(name: Self.demoRuns.first?.record.name ?? "")
        case "host-run": break
        default: ui.projectScreen = workspace.current?.spec.projectPath
        }
    }
}
