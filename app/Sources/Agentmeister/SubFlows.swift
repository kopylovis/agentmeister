import Darwin
import Foundation

/// Запуск workflow (инструмент Workflow в Claude Code): скрипт, который ведет много агентов сразу. Главный агент в это
/// время свободен, поэтому без этого списка вкладка выглядела бы пустой. Агенты лежат на уровень глубже обычных:
/// <сессия>/subagents/workflows/wf_<id>/agent-<id>.jsonl, рядом journal.jsonl с началом и концом каждого.
struct SubFlow: Identifiable, Equatable {
    enum State: String { case running, done, failed, stopped }

    /// Id запуска, wf_….
    let id: String
    var name: String
    var state: State
    var started: Date
    /// Когда закончился, у идущего последняя запись.
    var at: Date
    /// Все, кто успел начать, в порядке начала. Закончившие остаются, пока workflow идет: иначе счет прыгал бы.
    var agents: [SubAgent]

    var working: Int { agents.count { !$0.finished } }
    var done: Int { agents.count - working }

    /// Агенты по фазам, фазы в порядке начала, без фазы первыми. Так они стоят в списке окна (FlowCard.groups), и в этом же
    /// порядке уходят телефону и другому Mac: там начало агентов не известно.
    var byPhase: [SubAgent] {
        var order: [String: Int] = ["": -1]
        for agent in agents where order[agent.phase ?? ""] == nil { order[agent.phase ?? ""] = order.count }
        return agents.enumerated().sorted { (order[$0.element.phase ?? ""] ?? 0, $0.offset) < (order[$1.element.phase ?? ""] ?? 0, $1.offset) }.map(\.element)
    }
}

/// Что идет в сессии помимо главного агента: один опрос (Workspace.trackSubtasks).
struct SessionSubtasks: Sendable {
    var agents: [SubAgent] = []
    var flows: [SubFlow] = []
    var shells: [BackgroundShell] = []
}

/// Файлы в папке сессии. Их пишет сессия в песочнице, поэтому по ссылкам внутри папки не ходим: за ссылкой мог бы стоять
/// файл, который самой сессии закрыт. Сама ~/.claude за ссылкой бывает (dotfiles), это место человек выбрал сам.
enum SessionFiles {
    struct Info {
        let size: UInt64
        let inode: UInt64
        let created: Date
        let modified: Date
    }

    /// Путь папки сессии, в котором ссылкой может быть только она сама и то, что в ней.
    static func root(_ folder: String) -> String {
        let folder = folder as NSString
        guard let real = realpath(folder.deletingLastPathComponent, nil) else { return folder as String }
        defer { free(real) }
        return (String(cString: real) as NSString).appendingPathComponent(folder.lastPathComponent)
    }

    static func file(_ path: String) -> Info? { info(path, S_IFREG) }
    static func folder(_ path: String) -> Info? { info(path, S_IFDIR) }

    private static func info(_ path: String, _ kind: mode_t) -> Info? {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == kind else { return nil }
        func date(_ t: timespec) -> Date { Date(timeIntervalSince1970: Double(t.tv_sec) + Double(t.tv_nsec) / 1e9) }
        return Info(size: UInt64(max(0, st.st_size)), inode: UInt64(st.st_ino), created: date(st.st_birthtimespec), modified: date(st.st_mtimespec))
    }

    /// Открыть обычный файл сессии. Ссылка на любом месте пути ниже папки сессии, канал и устройство не открываются.
    static func open(_ path: String) -> FileHandle? {
        let inner = path.range(of: "/subagents/", options: .backwards) ?? path.range(of: "/workflows/", options: .backwards)
        let plain = inner.map { root(String(path[..<$0.lowerBound])) + path[$0.lowerBound...] } ?? root(path)
        let fd = Darwin.open(plain, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Небольшой JSON из папки сессии: agent-<id>.meta.json. Файл больше limit не читается целиком и потому не разберется.
    static func object(_ path: String, limit: Int = 256 << 10) -> [String: Any]? {
        guard let handle = open(path), let data = try? handle.read(upToCount: limit) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

enum SubFlows {
    /// Столько молчит вся папка, прежде чем workflow без конца считается брошенным. Меньше нельзя: агент может ждать
    /// сброса лимита подписки или разрешения, которое спросил ночью.
    static let silence: TimeInterval = 24 * 3600
    /// Больше агентов за один запуск Claude Code не дает.
    static let maxAgents = 1000
    private static let maxRuns = 64
    /// Начало строки журнала, которого хватает, чтобы узнать агента. Строка с его ответом бывает в мегабайты.
    private static let maxLine = 64 << 10
    /// Сколько журнала читается за один опрос. Остаток дочитают следующие.
    private static let maxRead = 32 << 20
    private static let maxFinal: UInt64 = 32 << 20

    /// Что уже прочитано из журнала. Он растет с каждым ответом агента, поэтому опрос читает только дописанное.
    private final class Cursor {
        struct Entry {
            var label: String
            var phase: String?
            /// nil: идет. true: ответил, false: упал или его пропустили.
            var good: Bool?
        }

        let lock = NSLock()
        var inode: UInt64 = 0
        var offset: UInt64 = 0
        /// Недописанная строка с прошлого раза, не длиннее maxLine.
        var line = Data()
        var order: [String] = []
        var entries: [String: Entry] = [:]
        var name: String?
        var final: (info: SessionFiles.Info, name: String?, status: String?, started: Date?)?

        func reset() {
            offset = 0
            line = Data()
            order = []
            entries = [:]
        }
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cursors: [String: Cursor] = [:]

    private static func plainId(_ id: String) -> Bool {
        (1...64).contains(id.utf8.count) && id.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 }
    }

    /// Имя из файла сессии для показа: одной строкой, без управляющих и невидимых знаков.
    static func clean(_ text: Any?, _ limit: Int) -> String? {
        guard let text = text as? String else { return nil }
        let line = text.unicodeScalars.prefix(limit * 8).split { CharacterSet.whitespacesAndNewlines.contains($0) }
            .map { String(String.UnicodeScalarView($0.filter { !CharacterSet.controlCharacters.contains($0) })) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return line.isEmpty ? nil : String(String.UnicodeScalarView(line.unicodeScalars.prefix(limit)))
    }

    /// Идущие workflow сессии и закончившиеся недавно, в порядке запуска. since: с какого момента идет процесс сессии.
    /// Без него workflow не живет, поэтому тот, кто с тех пор ничего не записал, остановлен.
    static func list(_ sessionId: String, since: Date) -> [SubFlow] {
        SessionContext.file(sessionId).map { list(folder: String($0.dropLast(6)), since: since) } ?? []
    }

    static func list(folder: String, since: Date, now: Date = Date()) -> [SubFlow] {
        let root = SessionFiles.root(folder), runs = root + "/subagents/workflows"
        guard SessionFiles.folder(root) != nil, SessionFiles.folder(root + "/subagents") != nil, SessionFiles.folder(runs) != nil else { return [] }
        let keep = Double(SubAgentPrefs.keepMinutes) * 60
        let found = ((try? FileManager.default.contentsOfDirectory(atPath: runs)) ?? [])
            .filter { $0.hasPrefix("wf_") && plainId($0) }
            .compactMap { id in SessionFiles.folder(runs + "/" + id).map { (id: id, info: $0) } }
            .sorted { $0.info.modified > $1.info.modified }.prefix(maxRuns)
        var used: Set<String> = [], out: [SubFlow] = []
        for (id, folder) in found {
            let dir = runs + "/" + id, final = SessionFiles.file("\(root)/workflows/\(id).json")
            // давно закончился, и с тех пор папка не менялась
            if let final, now.timeIntervalSince(final.modified) >= keep, folder.modified <= final.modified { continue }
            used.insert(dir)
            let cursor = lock.withLock {
                let cursor = cursors[dir] ?? Cursor()
                cursors[dir] = cursor
                return cursor
            }
            let flow = cursor.lock.withLock { read(id, root: root, dir: dir, folder: folder, final: final, since: since, now: now, into: cursor) }
            // запуск убрали из ряда крестиком, а потом продолжили: когда закончится, о нем снова надо сказать
            if flow.state == .running { SubAgents.show(id) }
            guard flow.state == .running || now.timeIntervalSince(flow.at) < keep && !SubAgents.isHidden(id) else { continue }
            out.append(flow)
        }
        lock.withLock { cursors = cursors.filter { !$0.key.hasPrefix(runs + "/") || used.contains($0.key) } }
        return out.sorted { ($0.started, $0.id) < ($1.started, $1.id) }
    }

    private static func read(_ id: String, root: String, dir: String, folder: SessionFiles.Info, final: SessionFiles.Info?, since: Date, now: Date, into cursor: Cursor) -> SubFlow {
        let journal = SessionFiles.file(dir + "/journal.jsonl")
        if let journal { read(dir + "/journal.jsonl", journal, into: cursor) }
        if let final { read(final: "\(root)/workflows/\(id).json", final, into: cursor) } else { cursor.final = nil }
        let name = cursor.final?.name ?? cursor.name ?? scriptName(id, root: root)
        cursor.name = name

        var last = max(folder.modified, journal?.modified ?? folder.modified)
        var agents = cursor.order.compactMap { agent -> SubAgent? in
            guard let entry = cursor.entries[agent] else { return nil }
            let file = "\(dir)/agent-\(agent).jsonl", info = SessionFiles.file(file)
            // /slim пишет переписку заново, а соседний meta.json остается с начала работы агента
            let started = [info, SessionFiles.file("\(dir)/agent-\(agent).meta.json")].compactMap { $0?.created }.min() ?? folder.modified
            let modified = min(info?.modified ?? started, now)
            last = max(last, modified)
            return SubAgent(id: agent, description: entry.label, type: name ?? id, file: file, modified: modified, finished: entry.good != nil,
                            failed: entry.good == false, flow: id, phase: entry.phase, started: min(started, now))
        }
        last = min(last, now)
        // тот же запуск продолжили (resumeFromRunId): итог на диске от прошлого раза, а журнал и агенты новее него
        let resumed = final.map { end in
            let after = end.modified.addingTimeInterval(1)
            return journal.map { $0.modified > after } ?? false && agents.contains { $0.started ?? after > after }
        } ?? false
        let state: SubFlow.State
        if let final, !resumed, !["running", "paused", "pending"].contains(cursor.final?.status) {
            state = Self.state(cursor.final?.status, whole: agents.allSatisfy(\.finished))
            last = min(final.modified, now)
        } else if last < since || now.timeIntervalSince(last) > silence {
            state = .stopped
        } else {
            state = .running
            // агенты прошлого раза, которые тогда не закончили: их задачи начаты заново. У запуска на паузе итог тоже есть,
            // но его агенты никуда не делись
            let before = resumed ? final?.modified ?? .distantPast : .distantPast
            agents.removeAll { !$0.finished && ($0.modified < since || ($0.started ?? .distantPast) <= before) }
        }
        if state != .running {
            for i in agents.indices where !agents[i].finished {
                agents[i].finished = true
                agents[i].stopped = true
            }
        }
        // журнал продолженного запуска начат еще в прошлый раз, поэтому начало берем из итога, а пока его нет, по новым агентам
        let begun = resumed ? agents.compactMap(\.started).filter { $0 > final?.modified ?? .distantPast }.min() : cursor.final?.started
        return SubFlow(id: id, name: name ?? id, state: state, started: min(begun ?? journal?.created ?? folder.created, now), at: last, agents: agents)
    }

    /// Чем закончился, по status из итога. whole: все начатые агенты закончили.
    static func state(_ status: String?, whole: Bool) -> SubFlow.State {
        switch status {
        case "completed": .done
        case "killed", "stopped", "cancelled", "canceled", "aborted": .stopped
        case nil: whole ? .done : .stopped
        default: .failed
        }
    }

    /// Имя, пока итога нет: скрипт лежит в workflows/scripts/<имя>-wf_<id>.js.
    private static func scriptName(_ id: String, root: String) -> String? {
        let scripts = root + "/workflows/scripts", tail = "-\(id).js"
        guard SessionFiles.folder(root + "/workflows") != nil, SessionFiles.folder(scripts) != nil,
              let file = (try? FileManager.default.contentsOfDirectory(atPath: scripts))?.first(where: { $0.hasSuffix(tail) }) else { return nil }
        return clean(String(file.dropLast(tail.count)), 80)
    }

    private static func read(final path: String, _ info: SessionFiles.Info, into cursor: Cursor) {
        if let known = cursor.final?.info, known.inode == info.inode, known.size == info.size, known.modified == info.modified { return }
        var o: [String: Any] = [:]
        if info.size <= maxFinal, let handle = SessionFiles.open(path), let data = try? handle.read(upToCount: Int(maxFinal)) {
            o = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
        }
        // миллисекунды с 1970. Начало позже конца это мусор
        let begun = ((o["startTime"] as? Double) ?? 0) / 1000
        let started = begun > 0 && begun <= info.modified.timeIntervalSince1970 ? Date(timeIntervalSince1970: begun) : nil
        cursor.final = (info, clean(o["workflowName"], 80), o["status"] as? String, started)
    }

    private static func read(_ path: String, _ info: SessionFiles.Info, into cursor: Cursor) {
        // журнал переписали или завели заново: читаем с начала
        if info.inode != cursor.inode || info.size < cursor.offset { cursor.reset() }
        cursor.inode = info.inode
        guard info.size > cursor.offset, let handle = SessionFiles.open(path), (try? handle.seek(toOffset: cursor.offset)) != nil else { return }
        var left = maxRead
        while left > 0, autoreleasepool(invoking: {
            guard let part = try? handle.read(upToCount: min(left, 256 << 10)), !part.isEmpty else { return false }
            left -= part.count
            cursor.offset += UInt64(part.count)
            var rest = part[...]
            while let end = rest.firstIndex(of: UInt8(ascii: "\n")) {
                cursor.line.append(rest[..<end].prefix(max(0, maxLine - cursor.line.count)))
                parse(cursor.line, into: cursor)
                cursor.line = Data()
                rest = rest[(end + 1)...]
            }
            cursor.line.append(rest.prefix(max(0, maxLine - cursor.line.count)))
            return true
        }) {}
    }

    private static let typeRe = try! NSRegularExpression(pattern: #"^\{"type":"([a-z_]{1,32})""#)
    private static let agentRe = try! NSRegularExpression(pattern: #""agentId":"([A-Za-z0-9_-]{1,64})""#)

    private static func parse(_ line: Data, into cursor: Cursor) {
        guard !line.isEmpty else { return }
        // ответ агента длиннее maxLine обрезан, и JSON из него не выйдет: тип и id стоят в самом начале строки
        let o = line.count < maxLine ? (try? JSONSerialization.jsonObject(with: line) as? [String: Any]) ?? [:] : head(line)
        let type = o["type"] as? String
        if type == "launched" {
            // запустили еще раз: кто не закончил, начнет заново под другим id
            cursor.order.removeAll { cursor.entries[$0]?.good == nil }
            cursor.entries = cursor.entries.filter { $0.value.good != nil }
            return
        }
        guard let id = o["agentId"] as? String, plainId(id) else { return }
        switch type {
        case "started":
            if cursor.entries[id] == nil {
                guard cursor.order.count < maxAgents else { return }
                cursor.order.append(id)
            }
            cursor.entries[id] = .init(label: clean(o["label"], 160) ?? id, phase: clean(o["phase"], 80))
        case "result": cursor.entries[id]?.good = true
        case "failed", "error", "skipped": cursor.entries[id]?.good = false
        default: break
        }
    }

    private static func head(_ line: Data) -> [String: Any] {
        let text = String(decoding: line.prefix(1024), as: UTF8.self), all = NSRange(text.startIndex..., in: text)
        func first(_ re: NSRegularExpression) -> String? {
            re.firstMatch(in: text, range: all).flatMap { Range($0.range(at: 1), in: text) }.map { String(text[$0]) }
        }
        var o: [String: Any] = [:]
        o["type"] = first(typeRe)
        o["agentId"] = first(agentRe)
        return o
    }
}
