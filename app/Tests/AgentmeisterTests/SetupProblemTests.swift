import Foundation
import Testing
@testable import Agentmeister

/// Инструменты готовы, только когда в их папке уже есть python3: macOS создает папку до конца установки.
@Test func toolsAreReadyOnlyWithPython() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("tools-\(UUID().uuidString)").path
    try fm.createDirectory(atPath: dir + "/usr/bin", withIntermediateDirectories: true)
    defer { try? fm.removeItem(atPath: dir) }
    #expect(!SetupProblem.ready(status: 0, directory: dir + "\n"))
    try Data().write(to: URL(fileURLWithPath: dir + "/usr/bin/python3"))
    #expect(SetupProblem.ready(status: 0, directory: dir + "\n"))
    // без инструментов xcode-select -p выходит с кодом 2 и пустым stdout
    #expect(!SetupProblem.ready(status: 2, directory: ""))
    #expect(!SetupProblem.ready(status: 0, directory: ""))
}

/// Молчание xcode-select не значит, что инструментов нет: иначе мастер ждал бы их вечно на Mac, где все стоит.
@Test func silentXcodeSelectDoesNotMeanMissingTools() {
    #expect(SetupProblem.installed(nil))
    #expect(SetupProblem.installed(Subprocess.Output(status: 124, data: Data(), timedOut: true)))
    #expect(!SetupProblem.installed(Subprocess.Output(status: 2, data: Data(), timedOut: false)))
}

@Test func setupProblemKeepsTheEndOfTheOutput() {
    let text = "Traceback (most recent call last):\n  File \"a.py\", line 1\n\n  File \"b.py\", line 2\n    x()\nPermissionError: config\n\n"
    #expect(SetupProblem.tail(text) == "  File \"a.py\", line 1\n  File \"b.py\", line 2\n    x()\nPermissionError: config")
    #expect(SetupProblem.tail(" \n") == "")
}
