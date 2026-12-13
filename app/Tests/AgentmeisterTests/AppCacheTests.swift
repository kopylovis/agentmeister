import Foundation
import Testing
@testable import Agentmeister

/// Очистка кэша при перезапуске удаляет только то, что собирается заново, и не трогает итоги usage, профили
/// браузера, бэкапы slim и запросы с телефона, которые тоже лежат в ~/.cache/agentmeister.
@Test func appCacheClearsOnlyRebuiltFolders() throws {
    let fm = FileManager.default
    let home = fm.temporaryDirectory.appendingPathComponent("am-cache-\(UUID().uuidString)").path
    defer { try? fm.removeItem(atPath: home) }
    let cache = (home as NSString).appendingPathComponent(".cache/agentmeister")
    // usage: итоги по сессиям, чьих переписок Claude Code уже может не хранить
    let kept = ["usage", "slim-backup", "remote/requests", "notify", "open", "shots"]
    for dir in AppCache.rebuilt + kept {
        try fm.createDirectory(atPath: (cache as NSString).appendingPathComponent(dir), withIntermediateDirectories: true)
    }
    let paths = AppCache.paths(home: home, cache: cache)
    try fm.createDirectory(atPath: paths.last!, withIntermediateDirectories: true)
    #expect(paths.last!.hasPrefix((home as NSString).appendingPathComponent("Library/Caches/")))
    #expect(AppCache.clear(paths: paths) == AppCache.rebuilt.count + 1)
    for p in paths { #expect(!fm.fileExists(atPath: p)) }
    for dir in kept { #expect(fm.fileExists(atPath: (cache as NSString).appendingPathComponent(dir))) }
}
