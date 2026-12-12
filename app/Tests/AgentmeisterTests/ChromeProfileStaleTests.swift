import Foundation
import Testing
@testable import Agentmeister

@MainActor @Test func runningProfileWithOtherSettingsIsStale() {
    typealias Launch = ChromeProfile.Launch
    let tbilisi = Launch(proxyPort: 17890, zone: "Asia/Tbilisi", language: "en-US")
    #expect(!ChromeProfile.stale(had: tbilisi, want: tbilisi))
    #expect(ChromeProfile.stale(had: Launch(proxyPort: 17890), want: tbilisi))
    #expect(ChromeProfile.stale(had: Launch(proxyPort: 17891, zone: "Asia/Tbilisi", language: "en-US"), want: tbilisi))
    // запущен до этой версии: подозрителен, только если нужен proxy, пояс или язык
    #expect(ChromeProfile.stale(had: nil, want: tbilisi))
    #expect(!ChromeProfile.stale(had: nil, want: Launch()))
}

@MainActor @Test func runningPidComesFromTheSingletonLock() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    #expect(ChromeProfile.runningPid(dir) == nil)
    let lock = (dir as NSString).appendingPathComponent("SingletonLock")
    try FileManager.default.createSymbolicLink(atPath: lock, withDestinationPath: "my-mac.local-\(getpid())")
    #expect(ChromeProfile.runningPid(dir) == getpid())
    try FileManager.default.removeItem(atPath: lock)
    // процесса с таким pid нет: профиль не запущен, ссылка осталась после сбоя
    try FileManager.default.createSymbolicLink(atPath: lock, withDestinationPath: "my-mac.local-99999999")
    #expect(ChromeProfile.runningPid(dir) == nil)
}
