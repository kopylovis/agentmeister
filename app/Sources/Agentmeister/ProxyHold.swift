import AppKit
import Foundation

/// Держит mihomo запущенным для браузера, когда нет ни одной сессии через proxy: mihomo поднимают и держат сессии,
/// и без них окну браузера было бы не через что ходить. Запускает agentmeister proxy hold [--via <подписка>]
/// и держит его stdin открытым, пока маршрут кому-то нужен. Закрытый stdin (или упавшее приложение) отпускает
/// mihomo: он остановится вместе с последней сессией. На маршрут один держатель, окна и профили Chrome
/// с тем же маршрутом делят его по счетчику.
@MainActor
final class ProxyHold {
    static let shared = ProxyHold()

    private struct Hold {
        let process: Process
        let stdin: Pipe
        var users: Int
        var ready: Bool
        var waiting: [(String?) -> Void]
    }

    private var holds: [String: Hold] = [:]

    private static func key(_ via: String?) -> String { via ?? "" }

    /// Взять маршрут. done(nil), когда mihomo слушает порт маршрута, done(текст ошибки), если не поднялся.
    func acquire(via: String?, port: Int, done: @escaping (String?) -> Void) {
        let key = Self.key(via)
        if var hold = holds[key], hold.process.isRunning {
            hold.users += 1
            if hold.ready { holds[key] = hold; done(nil) } else { hold.waiting.append(done); holds[key] = hold }
            return
        }
        guard !Demo.active else { done(nil); return }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: LoginEnvironment.agentmeister)
        task.arguments = ["proxy", "hold"] + (via.map { ["--via", $0] } ?? [])
        task.environment = LoginEnvironment.shared
        let stdin = Pipe(), err = Pipe()
        task.standardInput = stdin
        task.standardOutput = FileHandle.nullDevice
        task.standardError = err
        do {
            try task.run()
        } catch {
            done(error.localizedDescription)
            return
        }
        holds[key] = Hold(process: task, stdin: stdin, users: 1, ready: false, waiting: [done])
        // ошибку запуска (не та страна, нет подписки) держатель печатает в stderr и выходит
        Task.detached(priority: .utility) {
            let deadline = Date().addingTimeInterval(30)
            while Date() < deadline {
                if !task.isRunning {
                    let text = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    await MainActor.run { self.finish(key, task, error: text.isEmpty ? "proxy hold: exit \(task.terminationStatus)" : text) }
                    return
                }
                if ProxyBrowser.listening(port) {
                    await MainActor.run { self.finish(key, task, error: nil) }
                    return
                }
                try? await Task.sleep(for: .milliseconds(300))
            }
            await MainActor.run { self.finish(key, task, error: "mihomo didn't come up in 30 s") }
        }
    }

    private func finish(_ key: String, _ task: Process, error: String?) {
        guard var hold = holds[key], hold.process === task else { return }
        let waiting = hold.waiting
        hold.waiting = []
        if error == nil {
            hold.ready = true
            holds[key] = hold
        } else {
            if task.isRunning { task.terminate() }
            holds[key] = nil
        }
        waiting.forEach { $0(error) }
    }

    /// Отпустить маршрут. Последний пользователь закрывает stdin держателя.
    func release(via: String?) {
        let key = Self.key(via)
        guard var hold = holds[key] else { return }
        hold.users -= 1
        if hold.users > 0 {
            holds[key] = hold
            return
        }
        holds[key] = nil
        try? hold.stdin.fileHandleForWriting.close()
    }
}
