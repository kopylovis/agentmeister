import Foundation

/// Почему мастер первого запуска не прочитал состояние: на Mac нет инструментов Xcode, на которых работает
/// agentmeister, или сама команда упала.
enum SetupProblem: Equatable {
    case noTools
    /// Конец вывода команды. Пусто, если она ответила, но не тем, чего ждет приложение.
    case failed(String)

    /// Стоят ли инструменты: agentmeister запускает /usr/bin/python3. Самого python3 здесь не запускаем: без
    /// инструментов это заглушка, и ее запуск открывает окно macOS.
    static func toolsInstalled() async -> Bool {
        await Task.detached(priority: .userInitiated) {
            let task = Process()
            task.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
            task.arguments = ["-p"]
            // то же окружение, что у agentmeister: папку инструментов можно сменить через DEVELOPER_DIR
            task.environment = LoginEnvironment.shared
            return installed(Subprocess.run(task, timeout: 5))
        }.value
    }

    /// xcode-select не запустился или не ответил: про инструменты ничего не известно, причину покажет agentmeister.
    nonisolated static func installed(_ answer: Subprocess.Output?) -> Bool {
        guard let answer, !answer.timedOut else { return true }
        return ready(status: answer.status, directory: answer.text)
    }

    /// Пока macOS ставит инструменты, папка уже есть, а python3 в ней еще нет.
    nonisolated static func ready(status: Int32, directory: String) -> Bool {
        let path = directory.trimmingCharacters(in: .whitespacesAndNewlines)
        return status == 0 && !path.isEmpty && FileManager.default.fileExists(atPath: path + "/usr/bin/python3")
    }

    /// Окно macOS с предложением поставить инструменты.
    static func installTools() {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        task.arguments = ["--install"]
        Task.detached { _ = Subprocess.run(task, timeout: 10) }
    }

    /// Команда app-state не ответила: ее ошибка. Backend.json отбрасывает stderr, поэтому команда идет еще раз.
    static func reason(_ args: [String]) async -> SetupProblem {
        let (ok, text) = await Task.detached(priority: .userInitiated) { Backend.runForText(args) }.value
        return .failed(ok ? "" : tail(text))
    }

    /// Конец вывода без пустых строк: у ошибки Python причина в последних.
    nonisolated static func tail(_ text: String) -> String {
        text.split(whereSeparator: \.isNewline).filter { !$0.allSatisfy(\.isWhitespace) }.suffix(4).joined(separator: "\n")
    }
}
