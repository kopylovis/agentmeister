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

/// Список команд вкладки: встроенные, с меню тоже (по нему ходят стрелками из пустого поля запроса), и свои: команды и
/// скиллы Claude Code из ~/.claude, плагинов и папки проекта, prompts Codex.
enum RemoteCommands {
    /// Меню "/" Claude Code 2.1.345: сначала частые, дальше по алфавиту. Списка для чужих программ у Claude Code нет,
    /// поэтому он переписан сюда.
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
        ("access", "View the verification programs your account is in"),
        ("advisor", "Let Claude consult a stronger model at key moments"),
        ("agents", "Manage subagents"),
        ("artifacts", "Browse your published and shared artifacts"),
        ("auto-mode-setup", "Teach auto mode about your environment"),
        ("autocompact", "Set how full the context gets before auto-summarizing"),
        ("autofix-pr", "Monitor and autofix any issues with the current PR"),
        ("background", "Send this session to the background and free the terminal"),
        ("batch", "Plan a large change; background agents each open a PR"),
        ("branch", "Create a branch of the current conversation at this point"),
        ("buddy", "See your buddies and pick one to sit by the prompt"),
        ("bug", "Report a bug or share your session"),
        ("cd", "Move this session to a new working directory"),
        ("changelog", "View release notes"),
        ("chrome", "Open Claude in Chrome settings"),
        ("claude-api", "Build and debug apps that use the Claude API"),
        ("claude-approvals", "Edit, explain, or tune a Claude Approvals policy file or classifier"),
        ("claude-in-chrome", "Let Claude browse and interact with pages in your Chrome"),
        ("code-review", "Review the current diff or a PR for bugs"),
        ("color", "Set the prompt bar color for this session"),
        ("config", "Open settings"),
        ("copy", "Copy the last response to clipboard (/copy 2 for the one before)"),
        ("dataviz", "Chart and dashboard design guidance"),
        ("debug", "Turn on debug logging and investigate problems"),
        ("deep-research", "Research a topic across many sources and write a cited report"),
        ("design", "Make a new Design artifact from a brief"),
        ("design-login", "Authorize design-system access for /design-sync with your claude.ai account"),
        ("design-sync", "Sync your design system to Claude Design"),
        ("desktop", "Continue the current session in Claude Desktop"),
        ("diff", "Toggle the diff panel showing uncommitted changes"),
        ("doctor", "Health-check your setup and fix issues: installation, unused extensions, duplicated or bloated memory files, slow hooks, updates, permissions"),
        ("effort", "Set the model's effort level"),
        ("exit", "Exit the CLI"),
        ("fast", "Toggle fast mode"),
        ("feedback", "Send feedback to Anthropic or report a bug"),
        ("fewer-permission-prompts", "Pre-approve safe read-only commands based on your usage"),
        ("focus", "Toggle focus view: just your prompt, summary, and response"),
        ("fork", "Copy this conversation into a new background session and keep working here"),
        ("goal", "Set a goal Claude checks before stopping"),
        ("help", "Show help and available commands"),
        ("hooks", "View hook configurations for tool events"),
        ("ide", "Manage IDE integrations and show status"),
        ("import", "Import config from another AI coding agent"),
        ("insights", "Generate a report analyzing your Claude Code sessions"),
        ("install-github-app", "Set up Claude GitHub Actions for a repository"),
        ("install-slack-app", "Install the Claude Slack app"),
        ("keybindings", "Open your keyboard shortcuts file"),
        ("list-agents", "List subagents, teammates, and other Claude sessions you can message"),
        ("login", "Sign in with your Anthropic account"),
        ("logout", "Sign out from your Anthropic account"),
        ("loop", "Repeat a prompt or command on an interval (e.g. /loop 5m /foo)"),
        ("mcp", "Manage MCP servers"),
        ("memory", "Edit CLAUDE.md files and memory settings"),
        ("mobile", "Show QR code to download the Claude mobile app"),
        ("output-style", "List output styles or switch to one"),
        ("permissions", "Manage allow and deny tool permission rules"),
        ("plan", "Turn on plan mode or view the plan"),
        ("plugin", "Manage Claude Code plugins"),
        ("plugin-authoring", "Write a mod: a live pane, view or behaviour change in Claude Code"),
        ("powerup", "Learn Claude Code features in short lessons"),
        ("privacy-settings", "View and update your privacy settings"),
        ("radio", "Listen to Claude FM lo-fi radio"),
        ("rate-limit-options", "Manage usage limits and upgrade options"),
        ("recap", "Generate a one-line session recap now"),
        ("reload-plugins", "Activate pending plugin changes in the current session"),
        ("reload-skills", "Pick up skills added or changed on disk during this session"),
        ("remote-control", "Control this session from your phone or claude.ai/code"),
        ("remote-env", "Choose the default environment for cloud agents"),
        ("rename", "Rename the current conversation"),
        ("resume", "Resume a previous session"),
        ("rewind", "Restore earlier code, conversation, or both"),
        ("run", "Launch this project's app to see your change working"),
        ("run-skill-generator", "Create a skill that knows how to run this project's app"),
        ("sandbox", "Sandbox settings for commands"),
        ("schedule", "Create and manage scheduled tasks that run in the cloud"),
        ("scroll-speed", "Adjust mouse wheel scroll speed"),
        ("security-review", "Complete a security review of the pending changes on the current branch"),
        ("send-to-project", "Send this session's work to a Claude Project"),
        ("ship", "Open a pull request if there is none (on GitHub), review your change, then watch it"),
        ("simplify", "Clean up the changed code without changing behavior"),
        ("skill-doctor", "Show which loaded skills are unused and costing context"),
        ("skills", "List available skills"),
        ("slides", "Make a new Slides deck artifact from a brief"),
        ("statusline", "Set up the status line"),
        ("steward", "Watch your open pull request in this session and fix what comes up"),
        ("stickers", "Check Claude Code sticker availability"),
        ("subtask", "Send a subagent off with your full context; its result comes back here"),
        ("tasks", "View and manage this session's background work"),
        ("team-onboarding", "Help teammates ramp on Claude Code with a guide from your usage"),
        ("teleport", "Resume a cloud session here"),
        ("terminal-setup", "Set up Shift+Enter for newlines"),
        ("theme", "Change the theme"),
        ("tui", "Set the terminal UI renderer (classic | fullscreen)"),
        ("ultrareview", "Cloud review of the branch, billed separately"),
        ("update-config", "Change settings: hooks, permissions, environment variables"),
        ("upgrade", "Upgrade your plan for higher rate limits and more Opus"),
        ("usage-credits", "Configure usage credits or request them from your admin when you hit a limit"),
        ("verify", "Try your change and report if it works"),
        ("voice", "Toggle voice mode"),
        ("web-setup", "Set up cloud sessions with your GitHub account"),
        ("whiteboard", "Make a new Whiteboard artifact from a brief"),
        ("workflow-authoring", "Load the reference for writing Workflow tool scripts"),
        ("workflows", "Browse running and completed workflows"),
    ]

    static let codexBuiltins: [(String, String)] = [
        ("compact", "Summarize the conversation to free the context"),
        ("new", "Start a new chat in this tab"),
        ("diff", "Show the git diff, including new files"),
        ("review", "Review the current changes"),
        ("status", "Session settings and token usage"),
        ("init", "Write AGENTS.md for this project"),
        ("mention", "Mention a file"),
        ("model", "Choose the model and reasoning effort"),
        ("permissions", "Choose what Codex is allowed to do"),
        ("plan", "Switch to Plan mode"),
        ("goal", "Set or view the goal of a long task"),
        ("resume", "Resume a saved chat"),
        ("fork", "Fork the current chat"),
        ("side", "Start a side conversation"),
        ("rename", "Rename the current thread"),
        ("copy", "Copy the last response"),
        ("usage", "Account usage and limits"),
        ("skills", "Use skills"),
        ("hooks", "View and manage hooks"),
        ("mcp", "List MCP tools"),
        ("apps", "Manage apps"),
        ("plugins", "Browse plugins"),
        ("ps", "List background terminals"),
        ("stop", "Stop all background terminals"),
        ("clear", "Clear the terminal and start a new chat"),
        ("experimental", "Toggle experimental features"),
        ("statusline", "Choose what the status line shows"),
        ("theme", "Choose a syntax highlighting theme"),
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
        // скиллы аккаунта claude.ai: skills/synced/<аккаунт>/<скилл>
        let synced = claudeHome + "/skills/synced"
        let accounts = ((try? FileManager.default.contentsOfDirectory(atPath: synced)) ?? []).sorted()
        for c in accounts.flatMap({ skills(in: synced + "/" + $0, source: "user") }) + plugins(claudeHome: claudeHome, project: project)
        where seen.insert(c.name).inserted {
            out.append(c)
        }
        return Array(out.prefix(300))
    }

    /// Команды и скиллы включенных плагинов, как в меню Claude Code: плагин:имя.
    static func plugins(claudeHome: String, project: String) -> [RemoteCommand] {
        func json(_ path: String) -> [String: Any] {
            FileManager.default.contents(atPath: path).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
        }
        var enabled: [String: Bool] = [:]
        for file in [claudeHome + "/settings.json", project + "/.claude/settings.json", project + "/.claude/settings.local.json"] {
            enabled.merge((json(file)["enabledPlugins"] as? [String: Any] ?? [:]).compactMapValues { $0 as? Bool }) { $1 }
        }
        let installed = json(claudeHome + "/plugins/installed_plugins.json")["plugins"] as? [String: Any] ?? [:]
        return installed.keys.sorted().filter { enabled[$0] == true }.flatMap { id -> [RemoteCommand] in
            let copies = installed[id] as? [[String: Any]] ?? []
            // плагин другого проекта здесь не работает
            guard let root = copies.first(where: { ($0["projectPath"] as? String).map { $0 == project } ?? true })?["installPath"] as? String else { return [] }
            let name = id.split(separator: "@").first.map(String.init) ?? id
            return (commands(in: root + "/commands", source: "user") + skills(in: root + "/skills", source: "user")).map {
                RemoteCommand(name: name + ":" + $0.name, description: $0.description, source: $0.source)
            }
        }
    }

    /// Список, который влезет в одно сообщение канала: если велик, короче становятся описания, а не сам список.
    static func fit(_ items: [RemoteCommand], limit: Int = 48_000) -> [RemoteCommand] {
        for length in [140, 80, 40, 0] {
            let out = items.map { RemoteCommand(name: $0.name, description: clip($0.description, length), source: $0.source) }
            if out.reduce(0, { $0 + $1.name.utf8.count + $1.description.utf8.count * 11 / 10 + 56 }) <= limit { return out }
        }
        return items.prefix(limit / 200).map { RemoteCommand(name: $0.name, description: "", source: $0.source) }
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

    static func clip(_ s: String, _ length: Int = 140) -> String {
        let one = s.replacingOccurrences(of: "\n", with: " ")
        return one.count <= length ? one : length == 0 ? "" : String(one.prefix(length - 1)) + "…"
    }
}
