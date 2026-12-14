import Foundation

/// Команда через "/" для строки ввода телефона (remote/PROTOCOL.md, `commands`).
struct RemoteCommand: Equatable {
    /// Без "/": compact, review, prompts:fix.
    var name: String
    var description: String
    /// builtin, user или project.
    var source: String

    var json: [String: Any] { ["name": name, "description": description, "source": source] }
}

/// Список команд вкладки: встроенные, которые работают текстом (без меню со стрелками, их телефон не листает), и
/// свои: команды и скиллы Claude Code из ~/.claude и папки проекта, prompts Codex.
enum RemoteCommands {
    static let claudeBuiltins: [(String, String)] = [
        ("compact", "Summarize the conversation to free the context; instructions may follow"),
        ("clear", "Start a new conversation in this tab"),
        ("context", "Show what fills the context"),
        ("usage", "Plan usage and limits"),
        ("model", "Switch the model: a name after it"),
        ("btw", "Ask a side question without interrupting"),
        ("review", "Review a pull request"),
        ("init", "Write CLAUDE.md for this project"),
        ("add-dir", "Add a working directory"),
        ("export", "Export the conversation"),
        ("status", "Version, model and account"),
    ]

    static let codexBuiltins: [(String, String)] = [
        ("compact", "Summarize the conversation to free the context"),
        ("new", "Start a new chat in this tab"),
        ("diff", "Show the git diff, including new files"),
        ("review", "Review the current changes"),
        ("status", "Session settings and token usage"),
        ("init", "Write AGENTS.md for this project"),
        ("mention", "Mention a file"),
    ]

    /// Команды Ori Code, которые работают текстом. Меню (resume, rewind, threads, mcp, skills, config, theme) телефон
    /// не листает, их здесь нет.
    static let oriBuiltins: [(String, String)] = [
        ("compact", "Summarize the thread to free the context; a focus may follow"),
        ("clear", "Clear this thread"),
        ("new", "Start a new session in this workspace"),
        ("model", "Switch the model: a slug after it"),
        ("effort", "Set how hard the model thinks: a level after it"),
        ("fast", "Fast mode on or off"),
        ("btw", "Ask a side question while the main thread keeps running"),
        ("fork", "Start a side chat from here"),
        ("title", "Rename this session"),
        ("context", "Show what fills the context"),
        ("status", "Connection, server, session and model"),
    ]

    /// Скиллы Ori Code: он читает папки skills в .ori, .agents и .claude, в проекте и в домашней папке.
    static func ori(project: String, home: String = NSHomeDirectory()) -> [RemoteCommand] {
        var out = oriBuiltins.map { RemoteCommand(name: $0.0, description: $0.1, source: "builtin") }
        var seen = Set(out.map(\.name))
        for (root, source) in [(project, "project"), (home, "user")] {
            for dir in [".ori", ".agents", ".claude"] {
                for c in skills(in: root + "/" + dir + "/skills", source: source) where seen.insert(c.name).inserted {
                    out.append(c)
                }
            }
        }
        return Array(out.prefix(300))
    }

    static func claude(project: String, claudeHome: String = LoginEnvironment.claudeHome) -> [RemoteCommand] {
        var out = claudeBuiltins.map { RemoteCommand(name: $0.0, description: $0.1, source: "builtin") }
        let sources = [(project + "/.claude", "project"), (claudeHome, "user")]
        var seen = Set(out.map(\.name))
        for (root, source) in sources {
            for c in commands(in: root + "/commands", source: source) + skills(in: root + "/skills", source: source) where seen.insert(c.name).inserted {
                out.append(c)
            }
        }
        return Array(out.prefix(300))
    }

    static func codex(codexHome: String = LoginEnvironment.codexHome) -> [RemoteCommand] {
        var out = codexBuiltins.map { RemoteCommand(name: $0.0, description: $0.1, source: "builtin") }
        let dir = codexHome + "/prompts"
        for file in ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted() where file.hasSuffix(".md") {
            let meta = frontmatter(dir + "/" + file)
            out.append(RemoteCommand(name: "prompts:" + (file as NSString).deletingPathExtension, description: clip(meta["description"] ?? ""), source: "user"))
        }
        return Array(out.prefix(300))
    }

    /// .md в папке commands, вложенные папки через двоеточие (как в Claude Code: frontend/test.md это frontend:test).
    static func commands(in dir: String, source: String) -> [RemoteCommand] {
        guard let walker = FileManager.default.enumerator(atPath: dir) else { return [] }
        var out: [RemoteCommand] = []
        while let rel = walker.nextObject() as? String {
            guard rel.hasSuffix(".md"), rel.split(separator: "/").count <= 3 else { continue }
            let name = (rel as NSString).deletingPathExtension.replacingOccurrences(of: "/", with: ":")
            let meta = frontmatter(dir + "/" + rel)
            out.append(RemoteCommand(name: name, description: clip(meta["description"] ?? ""), source: source))
        }
        return out.sorted { $0.name < $1.name }
    }

    /// Скиллы: папка с SKILL.md. Скилл с user-invocable: false пользователь не вызывает, его нет в списке.
    static func skills(in dir: String, source: String) -> [RemoteCommand] {
        var out: [RemoteCommand] = []
        for name in ((try? FileManager.default.contentsOfDirectory(atPath: dir)) ?? []).sorted() {
            let file = dir + "/" + name + "/SKILL.md"
            guard FileManager.default.fileExists(atPath: file) else { continue }
            let meta = frontmatter(file)
            if ["user-invocable", "user_invocable"].contains(where: { meta[$0] == "false" }) { continue }
            out.append(RemoteCommand(name: meta["name"].flatMap { $0.isEmpty ? nil : $0 } ?? name, description: clip(meta["description"] ?? ""), source: source))
        }
        return out
    }

    /// Простые поля "ключ: значение" из шапки --- markdown-файла (первые 8 КБ). Кавычки вокруг значения снимаются.
    static func frontmatter(_ path: String) -> [String: String] {
        guard let h = FileHandle(forReadingAtPath: path) else { return [:] }
        defer { try? h.close() }
        let text = String(decoding: (try? h.read(upToCount: 8192)) ?? Data(), as: UTF8.self)
        var lines = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.first?.trimmingCharacters(in: .whitespaces) == "---" else { return [:] }
        lines.removeFirst()
        var out: [String: String] = [:]
        for line in lines {
            if line.trimmingCharacters(in: .whitespaces) == "---" { break }
            guard !line.hasPrefix(" "), let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces)
            var value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2, let f = value.first, f == value.last, f == "\"" || f == "'" { value = String(value.dropFirst().dropLast()) }
            out[key] = value
        }
        return out
    }

    static func clip(_ s: String) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count <= 140 ? one : String(one.prefix(139)) + "…"
    }
}
