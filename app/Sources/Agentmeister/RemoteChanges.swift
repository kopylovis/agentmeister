import CryptoKit
import Foundation

// Экран проекта для другого Mac: git, бэклог и параллельные задачи (`project`), незакоммиченные изменения (`changes`) и
// дифф одного файла частями (`diff`). Только чтение. git и agentmeister работают вне главного потока.

/// Что на экране проекта того Mac, кроме изменений. Без путей на диске.
struct RemoteProjectInfo: Equatable {
    struct Commit: Equatable {
        var sha: String
        var at: Int
        var subject: String
    }

    struct Todo: Equatable {
        var text: String
        var done: Bool
    }

    struct Parallel: Equatable {
        var branch: String
        var task: String
        var ahead: Int
        var dirty: Int
        var running: Bool
        /// Вкладка задачи, если она открыта и видна.
        var tab: String?
    }

    var id: String
    var name: String
    var icon: String?
    /// nil: папка не в git.
    var branch: String?
    var isGit = false
    var dirty = 0
    var commits: [Commit] = []
    var todos: [Todo] = []
    var parallel: [Parallel] = []

    static func of(_ d: ProjectData, id: String, name: String, icon: String?, tab: (String) -> String?) -> RemoteProjectInfo {
        func short(_ s: String, _ n: Int = 300) -> String { String(s.prefix(n)) }
        var out = RemoteProjectInfo(id: id, name: name, icon: icon)
        if let git = d.git {
            out.isGit = true
            out.branch = git.branch
            out.dirty = git.dirty
            out.commits = git.commits.prefix(10).map { .init(sha: $0.sha, at: $0.time ?? 0, subject: short($0.subject)) }
        }
        out.todos = (d.todos ?? []).prefix(40).map { .init(text: short($0.text), done: $0.done) }
        out.parallel = (d.parallel ?? []).prefix(30).map {
            .init(branch: $0.branch, task: short($0.task), ahead: Int($0.ahead ?? "") ?? 0, dirty: $0.dirty, running: $0.running, tab: tab($0.path))
        }
        return out
    }

    var json: [String: Any] {
        var out: [String: Any] = ["project": id, "name": name, "git": isGit, "dirty": dirty,
                                  "commits": commits.map { ["sha": $0.sha, "at": $0.at, "subject": $0.subject] as [String: Any] },
                                  "todos": todos.map { ["text": $0.text, "done": $0.done] as [String: Any] },
                                  "parallel": parallel.map { p -> [String: Any] in
                                      var o: [String: Any] = ["branch": p.branch, "task": p.task, "ahead": p.ahead, "dirty": p.dirty, "running": p.running]
                                      if let tab = p.tab { o["tab"] = tab }
                                      return o
                                  }]
        if let icon { out["icon"] = icon }
        if let branch { out["branch"] = branch }
        return out
    }
}

/// Незакоммиченные изменения рабочей копии.
struct RemoteChanges: Equatable {
    struct File: Equatable, Identifiable {
        var change: GitChange
        /// Состояние файла: сменилось, и дифф надо взять заново.
        var key: String
        var id: String { change.path }
    }

    var branch: String?
    var files: [File]
    /// Сколько их всего: список в ответе ограничен.
    var total: Int

    static let maxFiles = 400

    /// Список под предел сообщения канала.
    func fit(limit: Int = RemoteHost.screenLimit) -> RemoteChanges {
        var out = self, size = 0
        let kept = files.prefix(Self.maxFiles).prefix { f in
            size += RemoteDiff.cost(f.change.path) + 100
            return size <= limit
        }
        out.files = Array(kept)
        return out
    }

    var json: [String: Any] {
        var out: [String: Any] = ["total": total, "files": files.map { f -> [String: Any] in
            var o: [String: Any] = ["path": f.change.path, "code": f.change.code, "key": f.key]
            if let n = f.change.added { o["added"] = n }
            if let n = f.change.removed { o["removed"] = n }
            return o
        }]
        if let branch { out["branch"] = branch }
        return out
    }
}

/// Кусок диффа файла: строки с from, и с какой просить дальше.
struct RemoteDiff: Equatable {
    var key: String
    var text: String
    var next: Int?
    /// Показано не все: дифф длиннее предела или файл слишком большой, чтобы его считать.
    var cut = false

    /// Столько строк показывает и окно изменений на самом Mac.
    static let maxLines = 4000
    static let maxLine = 4000
    static let maxFile = 4_000_000

    var json: [String: Any] {
        var out: [String: Any] = ["key": key, "text": text]
        if let next { out["next"] = next }
        if cut { out["cut"] = true }
        return out
    }

    /// Сколько байт строка займет в JSON: кавычки, косые и управляющие символы экранируются.
    static func cost(_ s: String) -> Int {
        s.utf8.reduce(0) { $0 + ($1 < 0x20 ? 6 : $1 == 0x22 || $1 == 0x5c || $1 == 0x2f ? 2 : 1) }
    }

    /// Строки [from, …), сколько влезет в сообщение. Минифицированная строка обрезается, а не рвет список на куски.
    static func part(_ lines: [String], key: String, from: Int, cut: Bool, limit: Int = RemoteHost.screenLimit) -> RemoteDiff {
        var out: [String] = [], size = 0, i = max(0, from)
        while i < lines.count {
            let line = lines[i].utf8.count > maxLine ? String(lines[i].prefix(maxLine / 4)) + "…" : lines[i]
            size += cost(line) + 2
            if size > limit, !out.isEmpty { break }
            out.append(line)
            i += 1
        }
        return RemoteDiff(key: key, text: out.joined(separator: "\n"), next: i < lines.count ? i : nil, cut: cut)
    }
}

/// git для другого Mac, по одному вызову за раз: список просят раз в несколько секунд, а диффов на экране десятки.
actor RemoteChangesReader {
    static let shared = RemoteChangesReader()

    private var snapshots: [String: (at: Date, value: GitChanges.Snapshot)] = [:]
    /// Последний дифф: длинный просят несколькими запросами подряд.
    private var last: (root: String, path: String, key: String, lines: [String], cut: Bool)?

    static func key(_ change: GitChange, root: String) -> String {
        SHA256.hash(data: Data(GitChanges.changeKey(change, root: root).utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
    }

    /// nil: папка не в git.
    func list(_ dir: String) -> RemoteChanges? {
        guard let snapshot = GitChanges.snapshot(at: dir) else { return nil }
        snapshots[dir] = (Date(), snapshot)
        if snapshots.count > 20 { snapshots = snapshots.filter { Date().timeIntervalSince($0.value.at) < 60 } }
        return RemoteChanges(branch: GitChanges.branch(at: snapshot.root),
                             files: snapshot.files.prefix(RemoteChanges.maxFiles).map { .init(change: $0, key: Self.key($0, root: snapshot.root)) },
                             total: snapshot.files.count).fit()
    }

    /// Только файлы, которые есть в списке изменений: путь с той стороны сам по себе ничего не открывает.
    func diff(_ dir: String, path: String, from: Int) -> Result<RemoteDiff, RemoteRefusal> {
        if snapshots[dir].map({ Date().timeIntervalSince($0.at) > 15 }) ?? true { _ = list(dir) }
        guard let snapshot = snapshots[dir]?.value else { return .failure(.noGit) }
        guard let change = snapshot.files.first(where: { $0.path == path }) else { return .failure(.gone) }
        let root = snapshot.root, key = Self.key(change, root: root)
        if let last, last.root == root, last.path == path, last.key == key {
            return .success(.part(last.lines, key: key, from: from, cut: last.cut))
        }
        let size = (try? FileManager.default.attributesOfItem(atPath: (root as NSString).appendingPathComponent(path)))?[.size] as? Int ?? 0
        guard size <= RemoteDiff.maxFile else { return .success(.init(key: key, text: "", cut: true)) }
        let all = GitChanges.diff(change, root: root).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        let lines = Array(all.prefix(RemoteDiff.maxLines))
        last = (root, path, key, lines, all.count > lines.count)
        return .success(.part(lines, key: key, from: from, cut: all.count > lines.count))
    }
}

extension Workspace {
    /// Папка, о которой спрашивают: проект из списка или видимая вкладка (у параллельной задачи свой worktree).
    private func remoteFolder(project: String?, tab id: String?) -> Result<String, RemoteRefusal> {
        if let id {
            guard let t = visibleTab(id), t.spec.utility == nil else { return .failure(.noTab) }
            return .success(t.spec.projectPath)
        }
        guard let p = Backend.main?.state.projects.first(where: { RemoteProject.id($0.path) == project }) else { return .failure(.noProject) }
        return .success(p.path)
    }

    func remoteProject(_ id: String) async -> Result<RemoteProjectInfo, RemoteRefusal> {
        guard let p = Backend.main?.state.projects.first(where: { RemoteProject.id($0.path) == id }) else { return .failure(.noProject) }
        guard let data: ProjectData = await Backend.json(["app-state", "project", p.path]) else { return .failure(.failed) }
        return .success(.of(data, id: id, name: p.name, icon: RemoteIcons.id(forProject: p.path)) { path in
            self.tabs.first { $0.spec.projectPath == path && $0.running && self.visibleTab($0.id.uuidString) != nil }?.id.uuidString
        })
    }

    func remoteChanges(project: String?, tab: String?) async -> Result<RemoteChanges, RemoteRefusal> {
        switch remoteFolder(project: project, tab: tab) {
        case .failure(let r): return .failure(r)
        case .success(let dir): return await RemoteChangesReader.shared.list(dir).map { .success($0) } ?? .failure(.noGit)
        }
    }

    func remoteDiff(project: String?, tab: String?, path: String, from: Int) async -> Result<RemoteDiff, RemoteRefusal> {
        switch remoteFolder(project: project, tab: tab) {
        case .failure(let r): return .failure(r)
        case .success(let dir): return await RemoteChangesReader.shared.diff(dir, path: path, from: from)
        }
    }
}
