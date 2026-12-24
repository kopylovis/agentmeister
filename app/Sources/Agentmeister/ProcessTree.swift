import AppKit
import Darwin

/// Родитель процесса по sysctl. Нужен, чтобы понять, какая сессия из реестра Claude Code живет в нашей вкладке.
func parentPid(of pid: pid_t) -> pid_t? {
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.stride
    var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
    guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
    return info.kp_eproc.e_ppid
}

func isDescendant(_ pid: pid_t, of root: pid_t) -> Bool {
    guard root > 1 else { return false }
    var current = pid
    for _ in 0..<32 {
        if current == root { return true }
        guard let parent = parentPid(of: current), parent > 1 else { return false }
        current = parent
    }
    return false
}

/// Треды Codex, начатые недавно, прямо из ~/.codex/sessions. Codex не пишет реестр открытых сессий, как Claude
/// Code, поэтому вкладка узнает свой тред так: новый rollout в ее папке, начатый после запуска вкладки.
enum CodexThreads {
    struct Thread {
        let id: String
        let cwd: String
        let created: Date
        /// Файл rollout: по нему видно, какой процесс пишет тред.
        var path = ""
    }

    static var home: String {
        LoginEnvironment.codexHome
    }

    /// Треды с первой строкой session_meta, файлы которых менялись после since. Смотрим только папки дней
    /// от since до сегодня: Codex раскладывает rollout по sessions/ГГГГ/ММ/ДД.
    nonisolated static func recent(since: Date) -> [Thread] {
        let fm = FileManager.default
        let root = (home as NSString).appendingPathComponent("sessions")
        let calendar = Calendar.current
        var day = calendar.startOfDay(for: since.addingTimeInterval(-86400))
        var out: [Thread] = []
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        while day <= Date() {
            let c = calendar.dateComponents([.year, .month, .day], from: day)
            let dir = String(format: "%@/%04d/%02d/%02d", root, c.year ?? 0, c.month ?? 0, c.day ?? 0)
            for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where name.hasPrefix("rollout-") && name.hasSuffix(".jsonl") {
                let path = (dir as NSString).appendingPathComponent(name)
                guard let modified = (try? fm.attributesOfItem(atPath: path)[.modificationDate]) as? Date,
                      modified >= since.addingTimeInterval(-5),
                      var thread = firstLine(path, iso: iso) else { continue }
                thread.path = path
                out.append(thread)
            }
            day = calendar.date(byAdding: .day, value: 1, to: day) ?? Date.distantFuture
        }
        return out.sorted { $0.created < $1.created }
    }

    /// Треды открытых rollout-файлов.
    nonisolated static func at(_ paths: Set<String>) -> [Thread] {
        guard !paths.isEmpty else { return [] }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return paths.compactMap { firstLine($0, iso: iso) }
    }

    /// На какой тред перешла вкладка с тредом current. Codex может держать открытым и прежний rollout: тогда новый
    /// тот, что начат позже. Прежний закрыт, а открыт один другой: его продолжили через /resume. nil: остались в том же.
    nonisolated static func moved(from current: String, open: [Thread], claimed: Set<String>) -> String? {
        let others = open.filter { $0.id != current && !claimed.contains($0.id) }
        guard let next = others.max(by: { $0.created < $1.created }) else { return nil }
        if let mine = open.first(where: { $0.id == current }) { return next.created > mine.created ? next.id : nil }
        return others.count == 1 ? next.id : nil
    }

    private nonisolated static func firstLine(_ path: String, iso: ISO8601DateFormatter) -> Thread? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        // в первой строке лежат и инструкции модели, она бывает в десятки килобайт
        guard let data = try? handle.read(upToCount: 1 << 20),
              let end = data.firstIndex(of: UInt8(ascii: "\n")) ?? (data.isEmpty ? nil : data.endIndex),
              let row = try? JSONSerialization.jsonObject(with: data[..<end]) as? [String: Any],
              row["type"] as? String == "session_meta",
              let meta = row["payload"] as? [String: Any],
              let id = meta["id"] as? String, let cwd = meta["cwd"] as? String,
              let stamp = meta["timestamp"] as? String, let created = iso.date(from: stamp) else { return nil }
        // треды субагентов Codex заводит сам, это не разговор вкладки
        if meta["source"] is [String: Any] || meta["thread_source"] as? String == "subagent" { return nil }
        // codex exec и codex mcp-server внутри вкладки тоже не ее разговор
        if let source = meta["source"] as? String, ["exec", "mcp"].contains(source) { return nil }
        return Thread(id: id.lowercased(), cwd: cwd, created: created)
    }
}

/// Процессы вкладки через libproc: потомки shell, их открытые файлы и argv. Нужно, чтобы вкладка Codex взяла
/// свой тред, а не тред Codex из iTerm2 в той же папке. Приложение идет вне песочницы и видит процессы своего
/// пользователя, как lsof.
enum ProcessTree {
    /// Потомки root, открытые ими файлы и argv тех, кто похож на codex. Снимок делается вне главного потока.
    struct Snapshot {
        let root: pid_t
        /// Открытые потомками rollout-файлы, пути приведены через samePath.
        var openFiles: Set<String> = []
        /// argv потомков, у которых в пути программы или в argv есть codex.
        var codexArgv: [[String]] = []

        nonisolated init(root: pid_t) {
            self.root = root
            for pid in ProcessTree.descendants(of: root) {
                // нужны только rollout, остальные файлы node и codex не приводим
                for file in ProcessTree.openFiles(of: pid) where (file as NSString).lastPathComponent.hasPrefix("rollout-") {
                    openFiles.insert(ProcessTree.samePath(file))
                }
                if let argv = ProcessTree.arguments(of: pid), argv.contains(where: ProcessTree.isCodex) {
                    codexArgv.append(argv)
                }
            }
        }

        /// Тред принадлежит вкладке: его rollout открыт у потомка, а если закрыт между записями, id треда
        /// стоит в argv потомка codex (codex resume <id>).
        nonisolated func owns(_ thread: CodexThreads.Thread) -> Bool {
            if !thread.path.isEmpty, openFiles.contains(ProcessTree.samePath(thread.path)) { return true }
            return codexArgv.contains { argv in argv.contains { $0.lowercased().contains(thread.id) } }
        }
    }

    /// Один путь в одном виде: без симлинков и без /private, который macOS дописывает к /var и /tmp.
    nonisolated static func samePath(_ path: String) -> String {
        (path as NSString).resolvingSymlinksInPath
    }

    nonisolated static func isCodex(_ arg: String) -> Bool {
        (arg as NSString).lastPathComponent.lowercased().contains("codex")
    }

    /// Все потомки root обходом в ширину по PROC_PPID_ONLY. Предел на случай дерева, которое растет под нами.
    nonisolated static func descendants(of root: pid_t) -> [pid_t] {
        guard root > 1 else { return [] }
        var out: [pid_t] = []
        var queue = [root]
        var seen: Set<pid_t> = [root]
        while !queue.isEmpty, out.count < 1024 {
            let pid = queue.removeFirst()
            for child in children(of: pid) where seen.insert(child).inserted {
                out.append(child)
                queue.append(child)
            }
        }
        return out
    }

    nonisolated static func children(of pid: pid_t) -> [pid_t] {
        let estimate = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), nil, 0)
        guard estimate > 0 else { return [] }
        // запас: между двумя вызовами могли появиться новые дети
        var pids = [pid_t](repeating: 0, count: Int(estimate) / MemoryLayout<pid_t>.stride + 16)
        let bytes = pids.withUnsafeMutableBytes { buffer in
            proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), buffer.baseAddress, Int32(buffer.count))
        }
        guard bytes > 0 else { return [] }
        return pids.prefix(Int(bytes) / MemoryLayout<pid_t>.stride).filter { $0 > 0 }
    }

    /// Память процесса и всех его потомков в байтах: то же число, что «Память» в Мониторинге системы. Процессы других
    /// пользователей macOS не отдает, они не считаются.
    nonisolated static func memory(of root: pid_t) -> Int {
        guard root > 1 else { return 0 }
        return ([root] + descendants(of: root)).reduce(0) { sum, pid in
            var info = rusage_info_v2()
            let done = withUnsafeMutablePointer(to: &info) { pointer in
                pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V2, $0) }
            }
            return done == 0 ? sum + Int(clamping: info.ri_phys_footprint) : sum
        }
    }

    /// Пути файлов, открытых процессом: PROC_PIDLISTFDS, затем PROC_PIDFDVNODEPATHINFO по каждому vnode.
    nonisolated static func openFiles(of pid: pid_t) -> [String] {
        let estimate = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard estimate > 0 else { return [] }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(estimate) / stride + 16)
        let bytes = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard bytes > 0 else { return [] }
        var out: [String] = []
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for fd in fds.prefix(Int(bytes) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            let path = withUnsafeBytes(of: &info.pvip.vip_path) { raw in
                String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
            }
            if !path.isEmpty { out.append(path) }
        }
        return out
    }

    /// Программа процесса. Отвечает и о процессах других пользователей, а о завершившихся нет.
    nonisolated static func path(of pid: pid_t) -> String? {
        var buffer = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let size = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        return size > 0 ? String(decoding: buffer.prefix(Int(size)), as: UTF8.self) : nil
    }

    /// Когда процесс начался. nil: его уже нет.
    nonisolated static func started(_ pid: pid_t) -> Date? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return Date(timeIntervalSince1970: Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1e6)
    }

    /// argv процесса из KERN_PROCARGS2: argc, путь программы, нули выравнивания, затем argc строк.
    /// Первым элементом идет путь программы, чтобы узнать codex и тогда, когда argv[0] у него node.
    nonisolated static func arguments(of pid: pid_t) -> [String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        let data = buffer.prefix(size)
        let argc = data.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: Int32.self) }
        var index = data.startIndex + 4
        func next() -> String? {
            while index < data.endIndex, data[index] == 0 { index += 1 }
            guard index < data.endIndex else { return nil }
            let end = data[index...].firstIndex(of: 0) ?? data.endIndex
            defer { index = end }
            return String(decoding: data[index..<end], as: UTF8.self)
        }
        guard let exec = next() else { return nil }
        var out = [exec]
        for _ in 0..<max(0, Int(argc)) {
            guard let arg = next() else { break }
            out.append(arg)
        }
        return out
    }
}
