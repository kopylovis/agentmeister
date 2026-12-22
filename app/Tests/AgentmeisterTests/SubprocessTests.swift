import Foundation
import Testing
@testable import Agentmeister

struct SubprocessTests {
    private func sh(_ script: String) -> Process {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", script]
        return task
    }

    @Test func outputAndExitCode() throws {
        let plain = try #require(Subprocess.run(sh("echo out; echo err >&2; exit 3")))
        #expect(plain.status == 3 && plain.text == "out\n" && !plain.timedOut)
        #expect(Subprocess.run(sh("echo out; echo err >&2"), merge: true)?.text == "out\nerr\n")
        // больше буфера канала
        #expect(Subprocess.run(sh("head -c 300000 /dev/zero"))?.data.count == 300_000)
        let missing = Process()
        missing.executableURL = URL(fileURLWithPath: "/nonexistent/tool")
        #expect(Subprocess.run(missing) == nil)
    }

    @Test func hungCommandIsStopped() throws {
        let start = Date()
        let out = try #require(Subprocess.run(sh("echo first; exec sleep 60"), timeout: 1))
        #expect(out.timedOut && out.status == 124 && out.text == "first\n")
        #expect(Date().timeIntervalSince(start) < 10)
    }

    /// Команда вышла, а оставленная ею программа держит канал: раньше чтение ждало бы и ее.
    @Test func programLeftRunningDoesNotHoldTheAnswer() throws {
        let start = Date()
        let out = try #require(Subprocess.run(sh("sleep 20 & echo done")))
        #expect(out.status == 0 && out.text == "done\n")
        #expect(Date().timeIntervalSince(start) < 10)
    }

    @Test func inputReachesTheCommandAndAnEarlyExitIsHarmless() {
        #expect(Subprocess.run(sh("cat"), input: Data("секрет\n".utf8))?.text == "секрет\n")
        #expect(Subprocess.run(sh("exit 0"), input: Data(repeating: 65, count: 1 << 20))?.status == 0)
    }

    @Test func pipesAreNotInheritedByTabs() {
        let pipe = Pipe()
        Subprocess.closeOnExec(pipe)
        #expect(fcntl(pipe.fileHandleForReading.fileDescriptor, F_GETFD) & FD_CLOEXEC != 0)
        #expect(fcntl(pipe.fileHandleForWriting.fileDescriptor, F_GETFD) & FD_CLOEXEC != 0)
    }
}
