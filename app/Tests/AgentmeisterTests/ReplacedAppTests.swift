import Foundation
import Testing
@testable import Agentmeister

/// Приложение заметит, что его файл заменили, пока оно работало: тогда Sparkle не сможет запустить установщик.
@Test func appNoticesItsBinaryWasReplaced() throws {
    let fm = FileManager.default
    let dir = fm.temporaryDirectory.appendingPathComponent("am-replaced-\(UUID().uuidString)")
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: dir) }
    let binary = dir.appendingPathComponent("Agentmeister").path, new = dir.appendingPathComponent("new").path
    try Data("1.80.2".utf8).write(to: URL(fileURLWithPath: binary))
    let launched = try #require(LaunchedBinary(path: binary))
    #expect(!launched.replaced(at: binary))

    // та же длина и то же время, но файл другой: так выглядит mv новой сборки
    let date = try #require(try fm.attributesOfItem(atPath: binary)[.modificationDate] as? Date)
    try Data("1.81.0".utf8).write(to: URL(fileURLWithPath: new))
    try fm.setAttributes([.modificationDate: date], ofItemAtPath: new)
    try fm.removeItem(atPath: binary)
    #expect(!launched.replaced(at: binary))     // старого уже нет, нового еще нет
    try fm.moveItem(atPath: new, toPath: binary)
    #expect(launched.replaced(at: binary))

    #expect(LaunchedBinary(path: dir.appendingPathComponent("none").path) == nil)
    #expect(LaunchedBinary(path: nil) == nil)
}
