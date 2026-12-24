import SwiftUI

/// Фоновая команда сессии Claude Code: Bash с run_in_background или обычный Bash, который Claude Code сам увел в фон
/// по таймауту или из-за нового сообщения. Своей вкладки у нее нет: команда и описание
/// лежат в переписке сессии, вывод пишется в файл, а об окончании в переписку приходит task-notification.
struct BackgroundShell: Identifiable, Equatable {
    let id: String
    let description: String
    let command: String
    let output: String?
    let started: Date
    /// nil, пока команда идет. Иначе completed, failed, killed или то, что пришло в уведомлении.
    let status: String?
    let exitCode: Int?
    let finishedAt: Date?

    var failed: Bool { status.map { $0 != "completed" } ?? false || (exitCode.map { $0 != 0 } ?? false) }

    func finished(_ status: String, code: Int?, at: Date) -> BackgroundShell {
        BackgroundShell(id: id, description: description, command: command, output: output, started: started,
                        status: status, exitCode: code, finishedAt: at)
    }
}

enum BackgroundShells {
    /// Что уже прочитано из переписки сессии. Переписка растет до мегабайт, поэтому каждый опрос читает только
    /// дописанное с прошлого раза, и команда, запущенная давно, не теряется.
    private final class Cursor {
        /// Свой замок у каждой переписки: пока большая читается в первый раз, остальные и главный поток не ждут.
        let lock = NSLock()
        /// Nil: еще не читали.
        var offset: UInt64?
        /// Вызовы Bash, на которые еще не пришел ответ: id вызова -> описание, команда, время. Обычный вызов
        /// Claude Code тоже может увести в фон, поэтому здесь все вызовы, а ответы без фона просто вытесняют старые.
        var pending: [String: (String, String, Date)] = [:]
        var shells: [String: BackgroundShell] = [:]
        /// Остановленные задачи, которых нет среди команд: это фоновые агенты. id -> когда.
        var stoppedAgents: [String: Date] = [:]
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cursors: [String: Cursor] = [:]
    /// Команды, которые убрали из ряда подзадач.
    nonisolated(unsafe) private static var hidden: Set<String> = []
    /// Команды, остановленные из приложения: Claude Code сообщит о них как об упавших.
    nonisolated(unsafe) private static var stoppedHere: Set<String> = []

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    /// Запуск в фоне сразу или перевод туда идущей команды: "Command did not complete within its 120s timeout and
    /// was moved to the background (ID: …)", "Command was moved to the background (ID: …) after running for 180s".
    /// Нужно только записям без toolUseResult: сообщение Claude Code занимает строку с начала.
    private static let startedLineRe = try! NSRegularExpression(pattern: #"(?m)^Command (?:running in background with ID: |[^\n]{0,80}moved to the background \(ID: )([A-Za-z0-9_-]+)"#)
    /// Ответа на вызов Bash больше нет смысла ждать, когда после него прошло столько других.
    private static let pendingLimit = 64
    private static let outputRe = try! NSRegularExpression(pattern: #"Output is being written to: (\S+?\.output)"#)
    private static let noticeRe = try! NSRegularExpression(pattern: #"<task-id>([A-Za-z0-9_-]+)</task-id>.*?<status>([a-z_]+)</status>(?:(?:(?!<task-id>).)*?exit code (-?\d+))?"#)
    /// Ответ TaskStop (раньше KillShell): уведомления об остановленной так команде не бывает.
    private static let stopRe = try! NSRegularExpression(pattern: #"Successfully (?:stopped task|killed shell): ([A-Za-z0-9_-]+)"#)
    /// Последняя строка файла вывода, которую Claude Code дописывает, когда команда кончилась.
    private static let tailRe = try! NSRegularExpression(pattern: #"(?:^|\n)\[(killed|exited with code (-?\d+))\]\s*$"#)

    /// Сколько идущая команда остается в ряду, секунды.
    private static let keep: Double = 24 * 3600

    /// Команды, которые идут сейчас или закончились за последние 15 минут, новые первыми. Идущая дольше суток
    /// считается брошенной: сессию закрыли, а уведомление не пришло.
    static func list(_ sessionId: String) -> [BackgroundShell] {
        SessionContext.file(sessionId).map(list(path:)) ?? []
    }

    static func list(path: String) -> [BackgroundShell] {
        let (cursor, hidden) = lock.withLock {
            let cursor = cursors[path] ?? Cursor()
            cursors[path] = cursor
            return (cursor, Self.hidden)
        }
        cursor.lock.lock()
        defer { cursor.lock.unlock() }
        read(path, into: cursor)
        // сессию закрыли или команду остановили, и уведомление не придет, а конец виден в файле вывода
        for shell in cursor.shells.values where shell.status == nil {
            if let end = shell.output.flatMap(ending) {
                cursor.shells[shell.id] = shell.finished(end.0, code: end.1, at: end.2)
            } else if let file = shell.output, !FileManager.default.fileExists(atPath: file) {
                // файл вывода Claude Code заводит до запуска: нет файла, нет и команды (Mac перезагрузили)
                cursor.shells[shell.id] = shell.finished("killed", code: nil, at: shell.started)
            }
        }
        let now = Date()
        let shown = cursor.shells.values.filter { shell in
            guard !hidden.contains(shell.id) else { return false }
            if let done = shell.finishedAt { return now.timeIntervalSince(done) < 15 * 60 }
            return now.timeIntervalSince(shell.started) < keep
        }
        return SubAgents.fit(shown.sorted { $0.started > $1.started }) { $0.status == nil }
    }

    /// Фоновые агенты сессии, которых остановили (TaskStop): Claude Code не ставит им метку окончания, об остановке
    /// говорит только переписка. Читает list, поэтому звать после него.
    static func stoppedAgents(_ sessionId: String) -> [String: Date] {
        guard let path = SessionContext.file(sessionId) else { return [:] }
        guard let cursor = lock.withLock({ cursors[path] }) else { return [:] }
        return cursor.lock.withLock { cursor.stoppedAgents }
    }

    private static func read(_ path: String, into cursor: Cursor) {
        guard let size = TranscriptLines.size(path) else { return }
        // переписку переписали заново (/slim): читаем с начала
        if let offset = cursor.offset, size < offset {
            cursor.offset = nil
            cursor.pending = [:]
            cursor.shells = [:]
            cursor.stoppedAgents = [:]
        }
        // команды старше суток в ряд не попадают: большую переписку читаем не с начала, а с последних суток
        let offset = cursor.offset ?? TranscriptLines.offset(path, since: Date().addingTimeInterval(-Self.keep - 3600))
        guard size > offset else { return }
        cursor.offset = TranscriptLines.read(path, from: offset) { parse($0, into: cursor) }
    }

    /// Команды из куска переписки, для тестов.
    static func parse(transcript: Data) -> [BackgroundShell] {
        let cursor = Cursor()
        for line in transcript.split(separator: UInt8(ascii: "\n")) { parse(Data(line), into: cursor) }
        return cursor.shells.values.sorted { $0.started > $1.started }
    }

    /// То же об остановленных агентах, для тестов.
    static func stoppedAgents(transcript: Data) -> [String: Date] {
        let cursor = Cursor()
        for line in transcript.split(separator: UInt8(ascii: "\n")) { parse(Data(line), into: cursor) }
        return cursor.stoppedAgents
    }

    private static func parse(_ line: Data, into cursor: Cursor) {
        // поиск по байтам: String из каждой строки переписки (а они бывают в мегабайты) стоил дороже самого поиска
        let hasCall = TranscriptBytes.contains(line, "\"name\":\"Bash\"")
        let hasStart = TranscriptBytes.contains(line, "running in background with ID")
            || TranscriptBytes.contains(line, "moved to the background (ID: ")
        let hasNotice = TranscriptBytes.contains(line, "<task-notification>")
        let hasStop = TranscriptBytes.contains(line, "Successfully stopped task") || TranscriptBytes.contains(line, "Successfully killed shell")
        guard hasCall || hasStart || hasNotice || hasStop, let raw = String(data: line, encoding: .utf8),
              let o = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { return }
        let time = (o["timestamp"] as? String).flatMap { iso.date(from: $0) } ?? Date()
        let content = (o["message"] as? [String: Any])?["content"] as? [[String: Any]] ?? []
        if hasCall {
            for block in content where block["type"] as? String == "tool_use" && block["name"] as? String == "Bash" {
                guard let id = block["id"] as? String, let input = block["input"] as? [String: Any] else { continue }
                let command = (input["command"] as? String) ?? ""
                let description = (input["description"] as? String).flatMap { $0.isEmpty ? nil : $0 }
                    ?? String(command.split(separator: "\n").first ?? "")
                cursor.pending[id] = (description, command, time)
            }
            if cursor.pending.count > pendingLimit {
                let stale = cursor.pending.sorted { $0.value.2 < $1.value.2 }.prefix(cursor.pending.count - pendingLimit)
                stale.forEach { cursor.pending.removeValue(forKey: $0.key) }
            }
        }
        if hasStart {
            for block in content where block["type"] as? String == "tool_result" {
                guard let callId = block["tool_use_id"] as? String, let call = cursor.pending.removeValue(forKey: callId) else { continue }
                let text = resultText(block["content"])
                // Те же слова бывают в самом выводе: команда прочитала чужую переписку или тесты этого разбора. О
                // настоящем запуске Claude Code пишет id и отдельным полем.
                let real = o["toolUseResult"].map { ($0 as? [String: Any])?["backgroundTaskId"] as? String } ?? first(startedLineRe, in: text)
                guard let taskId = real else { continue }
                // вывод идущей команды стоит перед сообщением, и в нем может быть чужой путь
                let path = all(outputRe, in: text).last { ($0 as NSString).lastPathComponent == taskId + ".output" } ?? first(outputRe, in: text)
                cursor.shells[taskId] = BackgroundShell(id: taskId, description: call.0, command: call.1,
                                                        output: path, started: call.2,
                                                        status: nil, exitCode: nil, finishedAt: nil)
            }
        }
        if hasNotice {
            let range = NSRange(raw.startIndex..., in: raw)
            for match in noticeRe.matches(in: raw, range: range) {
                guard let idRange = Range(match.range(at: 1), in: raw), let statusRange = Range(match.range(at: 2), in: raw) else { continue }
                let id = String(raw[idRange])
                if cursor.shells[id] == nil, raw[statusRange] == "killed" { cursor.stoppedAgents[id] = time }
                // уведомление приходит в переписку не один раз: время окончания берется первое
                guard let shell = cursor.shells[id], shell.status == nil else { continue }
                let code = Range(match.range(at: 3), in: raw).flatMap { Int(raw[$0]) }
                cursor.shells[id] = shell.finished(String(raw[statusRange]), code: code, at: time)
            }
        }
        if hasStop {
            for block in content where block["type"] as? String == "tool_result" {
                guard let id = first(stopRe, in: resultText(block["content"])) else { continue }
                if cursor.shells[id] == nil { cursor.stoppedAgents[id] = time }
                guard let shell = cursor.shells[id], shell.status == nil else { continue }
                cursor.shells[id] = shell.finished("killed", code: nil, at: time)
            }
        }
    }

    /// Конец команды по последней строке ее файла вывода: состояние, код и время, когда файл дописан.
    private static func ending(_ file: String) -> (String, Int?, Date)? {
        guard let handle = FileHandle(forReadingAtPath: file) else { return nil }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > 64 ? size - 64 : 0)
        let text = String(decoding: (try? handle.readToEnd()) ?? Data(), as: UTF8.self)
        guard let match = tailRe.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
        let code = Range(match.range(at: 2), in: text).flatMap { Int(text[$0]) }
        let at = (try? FileManager.default.attributesOfItem(atPath: file)[.modificationDate] as? Date) ?? Date()
        return code.map { ($0 == 0 ? "completed" : "failed", $0, at) } ?? ("killed", nil, at)
    }

    /// Убирает команду из ряда подзадач до перезапуска приложения.
    static func hide(_ id: String) {
        lock.lock()
        hidden.insert(id)
        lock.unlock()
    }

    static func stoppedFromApp(_ id: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stoppedHere.contains(id)
    }

    /// Останавливает команду сигналом TERM. Claude Code запускает каждую фоновую команду оболочкой в своей группе
    /// процессов и пишет вывод из нее же, а сам файл не держит, поэтому сигнал получают группы тех, кто держит
    /// файл вывода, и ничего больше. Об упавшей команде Claude Code сам напишет в сессию. false, если процессов
    /// команды уже нет: тогда она считается остановленной, иначе висела бы в ряду сутки.
    static func stop(_ shell: BackgroundShell) -> Bool {
        guard let file = shell.output else {
            lost(shell.id)
            return false
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        task.arguments = ["-F", "pg", "--", file]
        guard let out = Subprocess.run(task, timeout: 10), !out.timedOut else { return false }
        var pids: [pid_t] = [], groups: [pid_t] = [], ours = false
        for line in out.text.split(separator: "\n") {
            guard let value = pid_t(line.dropFirst()) else { continue }
            // само приложение читает этот файл для ряда подзадач, а прямой его потомок это вкладка: файл достался ей при
            // запуске вместе с остальными открытыми (TerminalTab.closeInherited). Команда агента ни тем, ни другим не бывает
            if line.hasPrefix("p") { ours = value == getpid() || parentPid(of: value) == getpid() }
            guard !ours else { continue }
            if line.hasPrefix("p") { pids.append(value) } else if line.hasPrefix("g") { groups.append(value) }
        }
        guard !pids.isEmpty else {
            lost(shell.id)
            return false
        }
        // уведомление Claude Code скажет только, что команда упала с кодом 143 или 144. Агент после этого читает
        // файл вывода, и строка в нем объясняет, что остановил человек и перезапускать не надо.
        if let handle = FileHandle(forWritingAtPath: file) {
            handle.seekToEndOfFile()
            handle.write(Data("\n[Agentmeister: stopped by the user from the app. This is not a failure, do not rerun it unless the user asks.]\n".utf8))
            try? handle.close()
        }
        let own = getpgrp()
        let leaders = Set(groups).filter { $0 != own && pids.contains($0) }
        if leaders.isEmpty {
            pids.forEach { kill($0, SIGTERM) }
        } else {
            leaders.forEach { killpg($0, SIGTERM) }
        }
        lock.lock()
        stoppedHere.insert(shell.id)
        lock.unlock()
        return true
    }

    /// Команда без процессов, об окончании которой никто не сообщил.
    private static func lost(_ id: String) {
        for cursor in lock.withLock({ Array(cursors.values) }) {
            cursor.lock.withLock {
                guard let shell = cursor.shells[id], shell.status == nil else { return }
                let end = shell.output.flatMap(ending) ?? ("killed", nil, Date())
                cursor.shells[id] = shell.finished(end.0, code: end.1, at: end.2)
            }
        }
    }

    private static func resultText(_ content: Any?) -> String {
        if let text = content as? String { return text }
        if let blocks = content as? [[String: Any]] { return blocks.compactMap { $0["text"] as? String }.joined(separator: "\n") }
        return ""
    }

    private static func all(_ re: NSRegularExpression, in text: String) -> [String] {
        re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { Range($0.range(at: 1), in: text).map { String(text[$0]) } }
    }

    private static func first(_ re: NSRegularExpression, in text: String) -> String? {
        guard let match = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    /// Хвост вывода команды, последние 256 КБ.
    static func tail(_ file: String) -> String {
        guard let handle = FileHandle(forReadingAtPath: file) else { return "" }
        defer { try? handle.close() }
        let limit: UInt64 = 256 << 10
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > limit ? size - limit : 0)
        let data = (try? handle.readToEnd()) ?? Data()
        return String(decoding: data, as: UTF8.self)
    }
}

/// Фоновая команда в ряду подзадач: состояние и описание, по клику ее вывод. Закончившуюся команду крестик
/// под курсором убирает из ряда.
struct ShellChip: View {
    let shell: BackgroundShell
    let l: L
    let remove: () -> Void
    @State private var hover = false
    @State private var open = false

    var body: some View {
        Button { open = true } label: {
            HStack(spacing: 6) {
                Group {
                    if shell.status == nil {
                        SessionDot(status: "busy", size: 7)
                    } else if shell.failed {
                        Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Ink.red)
                    } else {
                        Image(systemName: "checkmark").font(.system(size: 9, weight: .bold)).foregroundStyle(Ink.teal)
                    }
                }
                .frame(width: 10)
                Image(systemName: "terminal").font(.system(size: 10)).foregroundStyle(Ink.faint)
                Text(shell.description).lineLimit(1).foregroundStyle(Ink.text2)
                if hover && shell.status != nil {
                    Button(action: remove) {
                        Image(systemName: "xmark").font(.system(size: 8, weight: .bold)).frame(width: 14, height: 14)
                    }
                    .buttonStyle(.hoverCircle(.overlay))
                    .help(l.t("Убрать из ряда", "Remove from the row"))
                    .accessibilityLabel(l.t("Убрать из ряда", "Remove from the row"))
                }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 10)
            .frame(maxWidth: 280, minHeight: 26, maxHeight: 26)
            .background(Capsule().fill(hover ? Ink.hover : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .help(l.t("Фоновая команда этой сессии. Клик показывает ее вывод.", "A background command of this session. Click to see its output.")
              + "\n" + shell.command)
        .sheet(isPresented: $open) { ShellSheet(shell: shell, l: l, remove: remove) }
        .contextMenu {
            Button(l.t("Открыть вывод", "Open output")) { open = true }
            if shell.status == nil {
                Button(l.t("Остановить", "Stop")) {
                    let target = shell
                    Task.detached(priority: .userInitiated) { _ = BackgroundShells.stop(target) }
                }
            } else {
                Button(l.t("Убрать из ряда", "Remove from the row"), action: remove)
            }
        }
    }
}

/// Вывод фоновой команды, обновляется раз в секунду, пока лист открыт. Идущую команду можно остановить,
/// закончившуюся убрать из ряда подзадач.
struct ShellSheet: View {
    let shell: BackgroundShell
    let l: L
    let remove: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String?
    @State private var stopping = false
    @State private var stopFailed = false

    /// Чем кончилась команда, для заголовка листа.
    private var outcome: (String, Color)? {
        guard let status = shell.status else { return nil }
        if status == "killed" || BackgroundShells.stoppedFromApp(shell.id) { return (l.t("остановлена", "stopped"), Ink.amber) }
        if !shell.failed { return (l.t("готово", "done"), Ink.teal) }
        let code = shell.exitCode.map(String.init) ?? "?"
        return (l.t("код \(code)", "exit \(code)"), Ink.red)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Button { dismiss() } label: { Image(systemName: "xmark").frame(width: 22, height: 22) }
                    .buttonStyle(.hoverCircle())
                    .keyboardShortcut(.cancelAction)
                    .help(l.t("Закрыть (Esc)", "Close (Esc)"))
                    .accessibilityLabel(l.t("Закрыть", "Close"))
                Image(systemName: "terminal").foregroundStyle(Ink.faint)
                Text(shell.description).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(shell.id).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint)
                Spacer()
                if let outcome {
                    Text(outcome.0).font(.system(size: 12)).foregroundStyle(outcome.1)
                    Button(l.t("Убрать", "Remove")) {
                        remove()
                        dismiss()
                    }
                    .buttonStyle(PillStyle())
                    .help(l.t("Убрать команду из ряда подзадач", "Remove the command from the subtask row"))
                } else {
                    if stopFailed {
                        Text(l.t("процессов команды уже нет", "the command has no processes left"))
                            .font(.system(size: 12)).foregroundStyle(Ink.amber)
                    }
                    Button(stopping ? l.t("Останавливаю…", "Stopping…") : l.t("Остановить", "Stop")) {
                        stopping = true
                        stopFailed = false
                        Task {
                            let target = shell
                            let ok = await Task.detached(priority: .userInitiated) { BackgroundShells.stop(target) }.value
                            stopping = ok
                            stopFailed = !ok
                        }
                    }
                    .buttonStyle(PillStyle())
                    .disabled(stopping)
                    .help(l.t("Остановить команду. Агенту придет уведомление, что она упала, а в ее выводе будет строка, что остановил ты и перезапускать не надо.",
                              "Stop the command. The agent gets a notice that it failed, and its output says you stopped it and it shouldn't be rerun."))
                }
            }
            .padding(14)
            Text(shell.command)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(Ink.muted)
                .lineLimit(3)
                .truncationMode(.middle)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.bottom, 10)
            Divider()
            if let text, text.isEmpty {
                Text(l.t("Вывода пока нет", "No output yet"))
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Ink.faint)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(16)
            } else if let text {
                LogTextView(text: text)
            } else {
                ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 680, idealWidth: 780, minHeight: 460, idealHeight: 620)
        .task {
            guard let file = shell.output else {
                text = ""
                return
            }
            while !Task.isCancelled {
                let now = await Task.detached(priority: .userInitiated) { BackgroundShells.tail(file) }.value
                if text != now { text = now }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }
}

/// Длинный вывод, который растет: NSTextView дописывает только новый хвост, а не раскладывает весь текст заново,
/// как Text SwiftUI. Прокрутка держится у конца, пока ее не увели вверх.
struct LogTextView: NSViewRepresentable {
    let text: String

    final class Coordinator {
        var shown = ""
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        if let view = scroll.documentView as? NSTextView {
            view.isEditable = false
            view.isSelectable = true
            view.drawsBackground = false
            view.textContainerInset = NSSize(width: 12, height: 14)
            view.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
            view.textColor = NSColor(Ink.text)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView, let storage = view.textStorage else { return }
        let shown = context.coordinator.shown
        guard text != shown else { return }
        // у конца ли прокрутка до добавления: тогда держим ее у конца и после
        let clip = scroll.contentView
        let atEnd = clip.bounds.maxY >= view.bounds.height - 24
        let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.monospacedSystemFont(ofSize: 12, weight: .regular),
                                                         .foregroundColor: NSColor(Ink.text)]
        if text.hasPrefix(shown) {
            storage.append(NSAttributedString(string: String(text.dropFirst(shown.count)), attributes: attributes))
        } else {
            // хвост файла сдвинулся (старое начало обрезано): заменяем целиком
            storage.setAttributedString(NSAttributedString(string: text, attributes: attributes))
        }
        context.coordinator.shown = text
        if atEnd || shown.isEmpty { view.scrollToEndOfDocument(nil) }
    }
}
