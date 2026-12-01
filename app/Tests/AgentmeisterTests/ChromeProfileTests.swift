import Foundation
import Testing
@testable import Agentmeister

private func tempHome() throws -> String {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("chrome-profile-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

@MainActor
@Test func chromeProfileMovesOutOfTheCache() throws {
    let home = try tempHome()
    defer { try? FileManager.default.removeItem(atPath: home) }
    let cache = home + "/.cache/agentmeister"
    try FileManager.default.createDirectory(atPath: cache + "/app/chrome-links-proxy-main/Default", withIntermediateDirectories: true)
    try "cookies".write(toFile: cache + "/app/chrome-links-proxy-main/Default/Cookies", atomically: true, encoding: .utf8)
    let path = home + "/Library/Application Support/Agentmeister/Browser/chrome-links-proxy-main"
    #expect(ChromeProfile.moveFromCache("chrome-links-proxy-main", to: path, home: home, cache: cache) == nil)
    #expect(try String(contentsOfFile: path + "/Default/Cookies", encoding: .utf8) == "cookies")
    #expect(!FileManager.default.fileExists(atPath: cache + "/app/chrome-links-proxy-main"))
}

@MainActor
@Test func chromeProfileInUseStaysInPlace() throws {
    let home = try tempHome()
    defer { try? FileManager.default.removeItem(atPath: home) }
    let old = home + "/.cache/mnrh/app/chrome-links-proxy"
    try FileManager.default.createDirectory(atPath: old, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: old + "/SingletonLock", withDestinationPath: "host-123")
    let path = home + "/Library/Application Support/Agentmeister/Browser/chrome-links-proxy"
    #expect(ChromeProfile.moveFromCache("chrome-links-proxy", to: path, home: home, cache: home + "/.cache/agentmeister") == old)
    #expect(!FileManager.default.fileExists(atPath: path))
}

@MainActor
@Test func chromeProfileNewPlaceWins() throws {
    let home = try tempHome()
    defer { try? FileManager.default.removeItem(atPath: home) }
    let path = home + "/Library/Application Support/Agentmeister/Browser/chrome-links-direct"
    try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: home + "/.cache/agentmeister/app/chrome-links-direct", withIntermediateDirectories: true)
    #expect(ChromeProfile.moveFromCache("chrome-links-direct", to: path, home: home, cache: home + "/.cache/agentmeister") == nil)
    #expect(FileManager.default.fileExists(atPath: home + "/.cache/agentmeister/app/chrome-links-direct"))
}
