import AppKit
import Foundation

/// Держит mihomo запущенным для браузера, когда нет ни одной сессии через proxy: mihomo поднимают и держат сессии,
/// и без них окну браузера было бы не через что ходить. Запускает agentmeister proxy hold [--via <подписка>]
/// и держит его stdin открытым, пока маршрут кому-то нужен. Закрытый stdin (или упавшее приложение) отпускает
/// mihomo: он остановится вместе с последней сессией. На маршрут один держатель, окна и профили Chrome
/// с тем же маршрутом делят его.
@MainActor
final class ProxyHold {
    static let shared = ProxyHold()

    /// Взятый маршрут. Отпускают его тем же билетом: если держатель умер и маршрут взяли заново, старый билет
    /// новый держатель не отпустит.
    struct Ticket: Hashable {
        let key: String
        let generation: Int
        let id: Int
    }

    private final class Hold {
        let process: Process
        let stdin: Pipe
        let generation: Int
        var ready = false
        /// Кто держит маршрут, и как сказать ему, что держатель умер.
        var users: [Int: (String) -> Void] = [:]
        /// Кто ждет, пока mihomo поднимется и страна выхода проверится.
        var waiting: [Int: (String?) -> Void] = [:]
        var stderr = Data()
        var stdout = Data()

        init(process: Process, stdin: Pipe, generation: Int) {
            self.process = process
            self.stdin = stdin
            self.generation = generation
        }
    }

    private var holds: [String: Hold] = [:]
    private var counter = 0

    /// Сколько ждать строки ready: mihomo проверяет выход каждой подписки до 15 секунд, цепочки дольше.
    static let readyTimeout: TimeInterval = 60

    private static func key(_ via: String?) -> String { via ?? "" }

    /// Взять маршрут. done(nil), когда mihomo поднят и страна выхода проверена (proxy hold напечатал ready),
    /// done(текст ошибки), если не поднялся. lost(текст): держатель умер уже после ready, окно должно взять
    /// маршрут снова. Nil: маршрут не взят, done уже получил ошибку.
    @discardableResult
    func acquire(via: String?, done: @escaping (String?) -> Void, lost: @escaping (String) -> Void = { _ in }) -> Ticket? {
        let key = Self.key(via)
        counter += 1
        let id = counter
        if let hold = holds[key], hold.process.isRunning {
            hold.users[id] = lost
            if hold.ready { done(nil) } else { hold.waiting[id] = done }
            return Ticket(key: key, generation: hold.generation, id: id)
        }
        if let dead = holds.removeValue(forKey: key) {
            // держатель умер, а конец еще не дошел: ждущие узнают об этом сейчас, а не никогда
            let text = Self.reason(dead, status: dead.process.isRunning ? nil : dead.process.terminationStatus)
            dead.waiting.values.forEach { $0(text) }
            dead.users.values.forEach { $0(text) }
        }
        guard !Demo.active else {
            done(nil)
            return Ticket(key: key, generation: 0, id: id)
        }
        let task = Process()
        task.executableURL = URL(fileURLWithPath: LoginEnvironment.agentmeister)
        task.arguments = ["proxy", "hold"] + (via.map { ["--via", $0] } ?? [])
        task.environment = LoginEnvironment.shared
        let stdin = Pipe(), out = Pipe(), err = Pipe()
        // концы каналов у приложения не должны достаться вкладкам терминала (forkpty их не закрывает): с копией
        // пишущего конца stdin во вкладке держатель никогда не получил бы EOF и не отпустил бы mihomo
        for handle in [stdin.fileHandleForWriting, out.fileHandleForReading, err.fileHandleForReading] {
            _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC)
        }
        task.standardInput = stdin
        task.standardOutput = out
        task.standardError = err
        let hold = Hold(process: task, stdin: stdin, generation: id)
        hold.users[id] = lost
        hold.waiting[id] = done
        out.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            // конец потока: без снятия обработчика он зовется снова и снова с пустыми данными и крутит процессор
            if data.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor in self.output(key, id, data, error: false) }
        }
        err.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            // конец потока: без снятия обработчика он зовется снова и снова с пустыми данными и крутит процессор
            if data.isEmpty { handle.readabilityHandler = nil; return }
            Task { @MainActor in self.output(key, id, data, error: true) }
        }
        task.terminationHandler = { process in
            let status = process.terminationStatus
            Task { @MainActor in self.ended(key, id, status: status) }
        }
        do {
            try task.run()
        } catch {
            out.fileHandleForReading.readabilityHandler = nil
            err.fileHandleForReading.readabilityHandler = nil
            done(error.localizedDescription)
            return nil
        }
        holds[key] = hold
        let ticket = Ticket(key: key, generation: id, id: id)
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.readyTimeout) {
            MainActor.assumeIsolated {
                guard let hold = self.holds[key], hold.generation == id, !hold.ready else { return }
                self.fail(key, hold, "mihomo didn't come up in \(Int(Self.readyTimeout)) s")
            }
        }
        return ticket
    }

    private func output(_ key: String, _ generation: Int, _ data: Data, error: Bool) {
        guard let hold = holds[key], hold.generation == generation, !data.isEmpty else { return }
        if error {
            hold.stderr.append(data)
            return
        }
        hold.stdout.append(data)
        guard !hold.ready, String(decoding: hold.stdout, as: UTF8.self).split(separator: "\n").contains("ready") else { return }
        hold.ready = true
        // после stop() без сессий файлов выхода не было, и пояс и язык выхода неизвестны: берем их из свежего
        // app-state, прежде чем окно откроет страницу или Chrome запустится
        Task {
            let state = await Task.detached(priority: .userInitiated) {
                Backend.run(["app-state"]).flatMap { data in Result { try Backend.decodeState(data) } }
            }.value
            if case .success(let state) = state { ProxyBrowser.shared.proxy = state.proxy }
            let waiting = hold.waiting
            hold.waiting = [:]
            waiting.values.forEach { $0(nil) }
        }
    }

    private func ended(_ key: String, _ generation: Int, status: Int32) {
        guard let hold = holds[key], hold.generation == generation else { return }
        holds[key] = nil
        let text = Self.reason(hold, status: status)
        let waiting = hold.waiting, users = hold.users
        hold.waiting = [:]
        hold.users = [:]
        waiting.values.forEach { $0(text) }
        // готовый держатель умер (mihomo не прошел проверку страны, упал): окна узнают и могут взять маршрут снова.
        // Ждавшим уже ответили ошибкой
        for (id, lost) in users where waiting[id] == nil { lost(text) }
    }

    private func fail(_ key: String, _ hold: Hold, _ text: String) {
        if hold.process.isRunning { hold.process.terminate() }
        // конец процесса придет в ended, но ждущим ответ нужен сейчас
        let waiting = hold.waiting
        hold.waiting = [:]
        waiting.values.forEach { $0(text) }
        for id in waiting.keys { hold.users[id] = nil }
    }

    private static func reason(_ hold: Hold, status: Int32?) -> String {
        let text = String(decoding: hold.stderr, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { return text }
        return "proxy hold: exit \(status.map(String.init) ?? "?")"
    }

    /// Отпустить маршрут. Последний пользователь закрывает stdin держателя.
    func release(_ ticket: Ticket?) {
        guard let ticket, let hold = holds[ticket.key], hold.generation == ticket.generation else { return }
        hold.users[ticket.id] = nil
        hold.waiting[ticket.id] = nil
        guard hold.users.isEmpty else { return }
        holds[ticket.key] = nil
        (hold.process.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        (hold.process.standardError as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        try? hold.stdin.fileHandleForWriting.close()
    }

    /// Билет держит этот маршрут, и держатель работает: брать маршрут заново незачем.
    func holds(_ ticket: Ticket, via: String?) -> Bool {
        guard ticket.key == Self.key(via), let hold = holds[ticket.key], hold.generation == ticket.generation else { return false }
        return hold.ready && hold.process.isRunning && hold.users[ticket.id] != nil
    }

    /// Сколько пользователей у маршрута сейчас: для тестов.
    func users(via: String?) -> Int { holds[Self.key(via)]?.users.count ?? 0 }
}
