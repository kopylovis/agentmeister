import Foundation

/// Запуск команды с выводом в память. Один на все места приложения, потому что в каждом легко забыть одно из трех:
/// - концы каналов приложения закрываются при exec. Вкладки терминала запускает forkpty, он их не закрывает, и вкладка
///   с копией пишущего конца держала бы чтение до своего закрытия;
/// - вывод читается, пока команда жива, а не до конца канала: его могла унаследовать программа, которую команда
///   оставила работать (mihomo, исполнитель host-run);
/// - у команды есть предел времени. Папка на отвалившемся сетевом диске иначе держит ее вечно.
/// Зовется не с главного потока.
struct Subprocess {
    struct Output {
        /// Код выхода, 124 после предела времени, как у timeout(1).
        let status: Int32
        let data: Data
        let timedOut: Bool
        var text: String { String(decoding: data, as: UTF8.self) }
    }

    let process: Process
    private let output: Pipe

    /// Запустить. merge: stderr вместе с stdout, иначе stderr отбрасывается. input уходит в stdin, и он закрывается.
    static func start(_ task: Process, merge: Bool = false, input: Data? = nil) throws -> Subprocess {
        let out = Pipe()
        closeOnExec(out)
        task.standardOutput = out
        task.standardError = merge ? out : FileHandle.nullDevice
        let stdin = input.map { _ in Pipe() }
        if let stdin {
            closeOnExec(stdin)
            // команда могла выйти, не дочитав: без этого запись остановила бы сигналом все приложение
            _ = fcntl(stdin.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        }
        task.standardInput = stdin ?? FileHandle.nullDevice
        try task.run()
        if let stdin, let input {
            try? stdin.fileHandleForWriting.write(contentsOf: input)
            try? stdin.fileHandleForWriting.close()
        }
        return Subprocess(process: task, output: out)
    }

    static func run(_ task: Process, merge: Bool = false, input: Data? = nil, timeout: TimeInterval? = nil) -> Output? {
        try? start(task, merge: merge, input: input).finish(timeout: timeout)
    }

    /// Дочитать вывод и дождаться выхода. timeout nil: сколько бы команда ни шла.
    func finish(timeout: TimeInterval? = nil) -> Output {
        let fd = output.fileHandleForReading.fileDescriptor
        let deadline = timeout.map { Date().addingTimeInterval($0) }
        var data = Data(), chunk = [UInt8](repeating: 0, count: 64 << 10)
        var exitedAt: Date?
        while true {
            if let deadline, Date() >= deadline, process.isRunning {
                stop()
                return Output(status: 124, data: data, timedOut: true)
            }
            // вышла ли команда, смотрим до poll: все, что она успела написать, уже в канале
            let exited = !process.isRunning
            if exited, exitedAt == nil { exitedAt = Date() }
            // оставленная работать программа может писать в тот же канал без конца
            if let exitedAt, Date().timeIntervalSince(exitedAt) > 2 { break }
            var item = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            let ready = poll(&item, 1, exited ? 50 : 200)
            if ready < 0 && errno != EINTR { break }
            if ready <= 0 {
                if exited { break }
                continue
            }
            let count = read(fd, &chunk, chunk.count)
            if count == 0 || (count < 0 && errno != EINTR) { break }
            if count > 0 { data.append(contentsOf: chunk[0..<count]) }
        }
        // вывод закрыт, а команда еще заканчивается
        while process.isRunning {
            if let deadline, Date() >= deadline {
                stop()
                return Output(status: 124, data: data, timedOut: true)
            }
            usleep(2000)
        }
        return Output(status: process.terminationStatus, data: data, timedOut: false)
    }

    /// TERM, а через 2 секунды KILL.
    private func stop() {
        process.terminate()
        let end = Date().addingTimeInterval(2)
        while process.isRunning, Date() < end { usleep(20_000) }
        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
    }

    static func closeOnExec(_ pipe: Pipe) {
        for handle in [pipe.fileHandleForReading, pipe.fileHandleForWriting] { _ = fcntl(handle.fileDescriptor, F_SETFD, FD_CLOEXEC) }
    }
}
