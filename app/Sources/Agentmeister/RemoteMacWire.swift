import Foundation

// Разбор ответов другого Mac (PROTOCOL.md, раздел 8) в те же структуры, из которых он их собирает. Лишние поля
// пропускаются, кривые элементы списков отбрасываются: версия на том Mac может быть другой.

private func objects(_ value: Any?) -> [[String: Any]] { (value as? [Any] ?? []).compactMap { $0 as? [String: Any] } }

/// Целое из JSON. Дробное и вне диапазона Int не подходит.
private func int(_ value: Any?) -> Int? { (value as? NSNumber).flatMap { Int(exactly: $0.doubleValue) } }

private func filled(_ value: Any?) -> String? { (value as? String).flatMap { $0.isEmpty ? nil : $0 } }

extension RemoteTab {
    static let statuses: Set<String> = ["waiting", "busy", "idle", "exited"]

    init?(wire o: [String: Any]) {
        guard let id = filled(o["id"]) else { return nil }
        self.init(id: id, title: o["title"] as? String ?? "", project: o["project"] as? String ?? "",
                  agent: o["agent"] as? String ?? "terminal",
                  status: (o["status"] as? String).flatMap { Self.statuses.contains($0) ? $0 : nil } ?? "unknown",
                  direct: o["direct"] as? Bool ?? false, subscription: o["sub"] as? String, exit: o["exit"] as? String,
                  strict: o["strict"] as? Bool ?? false,
                  // без поля считаем вкладку закрытой для ввода: лишний запрет лучше лишнего разрешения
                  readOnly: o["readOnly"] as? Bool ?? true,
                  icon: filled(o["icon"]), parent: o["parent"] as? String, cascade: o["cascade"] as? Bool ?? false,
                  awake: o["awake"] as? Bool ?? false, canStrict: o["canStrict"] as? Bool ?? false,
                  working: max(0, int(o["working"]) ?? 0),
                  ring: objects(o["ring"]).prefix(40).compactMap { r in
                      guard let id = r["id"] as? String, let state = r["state"] as? String else { return nil }
                      return RingItem(id: id, state: state)
                  }, failed: (o["failed"] as? [String: Any]).flatMap(Failed.init(wire:)),
                  waits: (o["waits"] as? [String: Any]).flatMap(Waits.init(wire:)))
    }
}

extension RemoteTab.Waits {
    init?(wire o: [String: Any]) {
        guard let text = filled(o["text"]) else { return nil }
        self.init(text: SessionSignals.clean(text, 120), next: (o["next"] as? NSNumber)?.doubleValue)
    }
}

extension RemoteTab.Failed {
    init?(wire o: [String: Any]) {
        guard let at = (o["at"] as? NSNumber)?.doubleValue, let text = filled(o["text"]) else { return nil }
        self.init(at: at, kind: o["kind"] as? String ?? "other", text: SessionSignals.clean(text, 120), resets: (o["resets"] as? NSNumber)?.doubleValue)
    }
}

extension RemoteCard.Option {
    /// Кнопка карточки или вариант ответа: клавиша это одна цифра.
    init?(wire o: [String: Any]) {
        guard let key = o["key"] as? String, key.count == 1, "0"..."9" ~= key else { return nil }
        self.init(key: key, label: o["label"] as? String ?? "")
    }
}

extension RemoteCard {
    init?(wire o: [String: Any]) {
        guard let headline = filled(o["headline"]) else { return nil }
        self.init(tag: o["tag"] as? String ?? "Heads up", headline: headline, detail: filled(o["detail"]),
                  options: objects(o["options"]).compactMap(Option.init(wire:)))
    }
}

extension RemoteChoice {
    init?(wire o: [String: Any]) {
        guard let question = filled(o["question"]) else { return nil }
        self.init(kind: o["kind"] as? String ?? "dialog", title: filled(o["title"]), question: question,
                  options: objects(o["options"]).compactMap { item in
                      if o["kind"] as? String == "codex", let key = item["key"] as? String, CodexInteraction.keys[key] != nil {
                          return RemoteCard.Option(key: key, label: item["label"] as? String ?? "")
                      }
                      return RemoteCard.Option(wire: item)
                  }, sentMark: filled(o["mark"]), acceptsText: o["acceptsText"] as? Bool == true)
        if options.isEmpty { return nil }
    }
}

extension RemoteMeter {
    init?(wire o: [String: Any]) {
        self.init()
        if let c = o["context"] as? [String: Any], let used = int(c["used"]), used >= 0 {
            context = .init(used: used, size: int(c["size"]).flatMap { $0 > 0 ? $0 : nil })
        }
        limits = objects(o["limits"]).compactMap { l in
            guard let kind = l["kind"] as? String, Self.windows.contains(kind),
                  let used = (l["used"] as? NSNumber)?.doubleValue, (0...100).contains(used) else { return nil }
            return Limit(kind: kind, used: used, resets: max(0, int(l["resets"]) ?? 0))
        }
        if isEmpty { return nil }
    }
}

extension RemoteSubtasks {
    init?(wire o: [String: Any]) {
        self.init()
        tabs = objects(o["tabs"]).compactMap { t in
            guard let id = t["id"] as? String else { return nil }
            return Tab(id: id, title: t["title"] as? String ?? "", branch: t["branch"] as? String,
                       running: t["running"] as? Bool ?? false, status: t["status"] as? String ?? "unknown")
        }
        agents = objects(o["agents"]).compactMap { a in
            guard let id = a["id"] as? String else { return nil }
            return Agent(id: id, text: a["text"] as? String ?? "", type: a["type"] as? String ?? "",
                         done: a["done"] as? Bool ?? false, at: int(a["at"]) ?? 0, stopped: a["stopped"] as? Bool ?? false,
                         flow: filled(a["flow"]), phase: filled(a["phase"]))
        }
        flows = objects(o["flows"]).compactMap { f in
            guard let id = filled(f["id"]) else { return nil }
            // состояние из будущей версии считается идущим, как и в приложениях телефона
            let state = SubFlow.State(rawValue: f["state"] as? String ?? "") ?? .running
            let total = max(0, int(f["total"]) ?? 0)
            return Flow(id: id, name: f["name"] as? String ?? id, done: min(total, max(0, int(f["done"]) ?? 0)), total: total,
                        at: int(f["at"]) ?? 0, state: state)
        }
        shells = objects(o["shells"]).compactMap { s in
            guard let id = s["id"] as? String else { return nil }
            return Shell(id: id, text: s["text"] as? String ?? "", command: s["command"] as? String ?? "",
                         state: s["state"] as? String ?? "running", code: int(s["code"]), at: int(s["at"]) ?? 0,
                         stopped: s["stopped"] as? Bool ?? false)
        }
        if isEmpty { return nil }
    }
}

extension RemoteScreen {
    init(wire o: [String: Any]) {
        let lines = (o["lines"] as? [Any] ?? []).map { $0 as? String ?? "" }
        let raw = o["runs"] as? [Any] ?? []
        // отрезки за краем строки отбрасываются: по ним потом режут текст
        let runs = lines.enumerated().map { i, line -> [Run] in
            let length = line.utf16.count
            return (i < raw.count ? raw[i] as? [Any] ?? [] : []).compactMap { r in
                guard let a = r as? [Any], a.count >= 4, let start = int(a[0]), let count = int(a[1]),
                      start >= 0, count > 0, start <= length, count <= length - start else { return nil }
                return Run(start: start, length: count, color: filled(a[2]), flags: int(a[3]) ?? 0,
                           link: a.count > 4 ? (RemoteLinks.web(a[4] as? String) ?? CodexFiles.previewLink(a[4] as? String)) : nil)
            }
        }
        self.init(lines: lines, runs: runs, suggestion: filled(o["suggestion"]),
                  meter: (o["meter"] as? [String: Any]).flatMap(RemoteMeter.init(wire:)))
        draft = filled(o["draft"])
        // номера и фон только целиком: по неполному списку строки разъехались бы
        let rows = (o["rows"] as? [Any] ?? []).compactMap(int)
        if rows.count == lines.count { self.rows = rows }
        let fills = o["fills"] as? [Any] ?? []
        if fills.count == lines.count { self.fills = fills.map(filled) }
        oldest = int(o["oldest"])
        cols = int(o["cols"]).flatMap { (10...2000).contains($0) ? $0 : nil }
        card = (o["card"] as? [String: Any]).flatMap(RemoteCard.init(wire:))
        choice = (o["choice"] as? [String: Any]).flatMap(RemoteChoice.init(wire:))
        prompts = (o["prompts"] as? [Any] ?? []).compactMap { p in
            guard let a = p as? [Any], a.count >= 2, let row = int(a[0]), let text = filled(a[1]) else { return nil }
            return PromptMark(row: row, text: text)
        }
        model = (o["model"] as? [String: Any]).flatMap(RemoteModel.init(wire:))
        subtasks = (o["subtasks"] as? [String: Any]).flatMap(RemoteSubtasks.init(wire:))
    }
}

extension RemoteApproval {
    /// Запрос с другого Mac. id сессии он не присылает, поэтому sid пуст, а hash отсюда ничего не значит.
    init?(wire o: [String: Any]) {
        guard let rid = filled(o["rid"]), let tool = o["tool"] as? String, let text = o["text"] as? String else { return nil }
        self.init(rid: rid, sid: "", tool: tool, text: text, note: o["note"] as? String ?? "", cut: o["cut"] as? Bool ?? false,
                  warning: o["warning"] as? String ?? "", project: o["project"] as? String ?? "", title: o["title"] as? String ?? "",
                  agent: o["agent"] as? String ?? "", at: (o["at"] as? NSNumber)?.doubleValue ?? 0, tab: o["tab"] as? String)
    }
}

extension RemoteNote {
    init?(wire o: [String: Any]) {
        guard let id = filled(o["id"]), let headline = filled(o["headline"]) else { return nil }
        self.init(id: id, tag: o["tag"] as? String ?? "Heads up", headline: headline, project: o["project"] as? String ?? "",
                  tab: filled(o["tab"]), at: max(0, int(o["at"]) ?? 0), detail: filled(o["detail"]), read: o["read"] as? Bool ?? false,
                  times: max(1, int(o["times"]) ?? 1))
    }

    /// Та же заметка для строки листа: ее рисует HeadsUpRow, а offerText дает текст для агента.
    var entry: HeadsUpData.Entry {
        .init(ts: at > 0 ? Double(at) : nil, headline: headline, project: project.isEmpty ? nil : project, cwd: nil, session: nil,
              tag: tag, times: times, detail: detail, read: read)
    }
}

extension RemoteProject {
    init?(wire o: [String: Any]) {
        guard let id = filled(o["id"]) else { return nil }
        self.init(id: id, name: o["name"] as? String ?? "", icon: filled(o["icon"]))
    }
}

extension RemoteRoutes {
    init(wire o: [String: Any]) {
        self.init(subs: objects(o["subs"]).compactMap { s in filled(s["name"]).map { Sub(name: $0, exit: s["exit"] as? String) } },
                  cascadeExit: o["cascadeExit"] as? String,
                  defaults: (o["defaults"] as? [String: Any] ?? [:]).compactMapValues { v in
                      guard let d = v as? [String: Any], let mode = d["mode"] as? String else { return nil }
                      return Default(mode: mode, via: d["via"] as? String)
                  })
    }
}

extension RemoteSession {
    init?(wire o: [String: Any]) {
        guard let id = filled(o["id"]), id.count <= 64, let agent = o["agent"] as? String else { return nil }
        self.init(id: id, title: o["title"] as? String ?? "", agent: agent, at: int(o["at"]) ?? 0,
                  branch: filled(o["branch"]), tab: filled(o["tab"]), elsewhere: o["elsewhere"] as? Bool ?? false)
    }
}

extension RemoteCommand {
    init?(wire o: [String: Any]) {
        guard let name = filled(o["name"]), !name.contains(where: \.isWhitespace) else { return nil }
        self.init(name: name, description: o["description"] as? String ?? "", source: o["source"] as? String ?? "builtin")
    }
}

extension RemoteProjectInfo {
    init?(wire o: [String: Any]) {
        guard let id = filled(o["project"]) else { return nil }
        self.init(id: id, name: o["name"] as? String ?? "", icon: filled(o["icon"]), branch: filled(o["branch"]),
                  isGit: o["git"] as? Bool ?? false, dirty: max(0, int(o["dirty"]) ?? 0))
        commits = objects(o["commits"]).compactMap { c in
            filled(c["sha"]).map { Commit(sha: $0, at: int(c["at"]) ?? 0, subject: c["subject"] as? String ?? "") }
        }
        todos = objects(o["todos"]).compactMap { t in filled(t["text"]).map { Todo(text: $0, done: t["done"] as? Bool ?? false) } }
        parallel = objects(o["parallel"]).compactMap { p in
            filled(p["branch"]).map {
                Parallel(branch: $0, task: p["task"] as? String ?? "", ahead: max(0, int(p["ahead"]) ?? 0), dirty: max(0, int(p["dirty"]) ?? 0),
                         running: p["running"] as? Bool ?? false, tab: filled(p["tab"]))
            }
        }
    }
}

extension RemoteParallelRun {
    init?(wire o: [String: Any]) {
        guard let branch = filled(o["branch"]), let phase = filled(o["phase"]) else { return nil }
        self.init(branch: branch, action: o["action"] as? String ?? "", phase: phase, text: o["text"] as? String ?? "")
    }
}

extension RemoteSearchResults {
    init(wire o: [String: Any]) {
        var seen = Set<String>()
        items = objects(o["items"]).compactMap { r in
            guard let id = filled(r["id"]), seen.insert(id).inserted else { return nil }
            return RemoteFound(id: id, title: r["title"] as? String ?? "", agent: r["agent"] as? String ?? "claude", folder: r["folder"] as? String ?? "",
                               project: filled(r["project"]), at: int(r["at"]) ?? 0, count: int(r["count"]) ?? 0,
                               hits: objects(r["hits"]).map { .init(role: $0["role"] as? String ?? "", text: $0["text"] as? String ?? "") },
                               tab: filled(r["tab"]), elsewhere: r["elsewhere"] as? Bool ?? false)
        }
        exact = o["exact"] as? Bool ?? true
    }
}

extension RemoteTranscript {
    init(wire o: [String: Any]) {
        var seen = Set<Int>()
        messages = objects(o["messages"]).compactMap { m in
            guard let n = int(m["n"]), let text = m["text"] as? String, seen.insert(n).inserted else { return nil }
            return Message(n: n, role: m["role"] as? String ?? "", at: int(m["at"]), text: text)
        }
        title = o["title"] as? String ?? ""
        total = max(messages.count, int(o["total"]) ?? 0)
    }
}

extension RemoteChanges {
    init(wire o: [String: Any]) {
        var seen = Set<String>()
        let files = objects(o["files"]).compactMap { f -> File? in
            // путь это и id строки в списке: повтор сломал бы его
            guard let path = filled(f["path"]), let key = filled(f["key"]), seen.insert(path).inserted else { return nil }
            return File(change: GitChange(path: path, code: f["code"] as? String ?? " M", added: int(f["added"]), removed: int(f["removed"])), key: key)
        }
        self.init(branch: filled(o["branch"]), files: files, total: max(files.count, int(o["total"]) ?? 0))
    }
}

extension RemoteDiff {
    init?(wire o: [String: Any]) {
        guard let key = filled(o["key"]), let text = o["text"] as? String else { return nil }
        self.init(key: key, text: text, next: int(o["next"]), cut: o["cut"] as? Bool ?? false)
    }
}

extension RemoteSubtaskDetail {
    init?(wire o: [String: Any]) {
        guard let kind = o["kind"] as? String else { return nil }
        self.init(text: o["text"] as? String ?? "",
                  state: o["stopped"] as? Bool == true ? "failed" : kind == "agent" ? (o["done"] as? Bool == true ? "ok" : "running") : o["state"] as? String ?? "running",
                  code: int(o["code"]), type: filled(o["type"]), prompt: filled(o["prompt"]), report: filled(o["report"]),
                  calls: max(0, int(o["calls"]) ?? 0), tokens: max(0, int(o["tokens"]) ?? 0), seconds: int(o["seconds"]).map { max(0, $0) },
                  model: filled(o["model"]), command: filled(o["command"]), output: o["output"] as? String,
                  flow: filled(o["flow"]))
    }
}

enum RemoteMacWire {
    static func tabs(_ o: [String: Any]) -> [RemoteTab] { objects(o["tabs"]).compactMap(RemoteTab.init(wire:)) }
    static func approvals(_ o: [String: Any]) -> [RemoteApproval] { objects(o["approvals"]).compactMap(RemoteApproval.init(wire:)) }
    static func projects(_ o: [String: Any]) -> [RemoteProject] { objects(o["projects"]).compactMap(RemoteProject.init(wire:)) }
    static func routes(_ o: [String: Any]) -> RemoteRoutes? { (o["routes"] as? [String: Any]).map(RemoteRoutes.init(wire:)) }
    static func sessions(_ o: [String: Any]) -> [RemoteSession] { objects(o["items"]).compactMap(RemoteSession.init(wire:)) }
    static func commands(_ o: [String: Any]) -> [RemoteCommand] { objects(o["items"]).compactMap(RemoteCommand.init(wire:)) }
    static func notes(_ o: [String: Any]) -> [RemoteNote] { objects(o["items"]).compactMap(RemoteNote.init(wire:)) }
    static func history(_ o: [String: Any]) -> [String] { (o["items"] as? [Any] ?? []).compactMap(filled) }
}
