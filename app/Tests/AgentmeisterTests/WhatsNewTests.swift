import Foundation
import Testing
@testable import Agentmeister

private func news(_ versions: String...) -> [WhatsNew] { versions.map { WhatsNew(version: $0, groups: []) } }

@Test func unseenNewsAreNewerThanTheLastSeenVersion() {
    let all = news("1.100.0", "1.86.0", "1.85.0")
    #expect(WhatsNew.unseen(all, seen: "1.85.0", current: "1.86.0") == news("1.86.0"))
    // пропустили несколько версий: видно все. 1.100 новее 1.86, а не наоборот
    #expect(WhatsNew.unseen(all, seen: "1.85.0", current: "1.100.0") == news("1.100.0", "1.86.0"))
    #expect(WhatsNew.unseen(all, seen: nil, current: "1.86.0") == news("1.86.0", "1.85.0"))
    #expect(WhatsNew.unseen(all, seen: "1.86.0", current: "1.86.0").isEmpty)
}

@MainActor
@Test func newsOpenOnceAfterAnUpdateAndNeverOnTheFirstInstall() throws {
    let name = "whats-new-\(UUID().uuidString)", d = try #require(UserDefaults(suiteName: name))
    defer { d.removePersistentDomain(forName: name) }
    let all = news("1.86.0", "1.85.0")
    // первая установка: мастер еще не пройден
    #expect(WhatsNew.atLaunch(defaults: d, all: all, current: "1.86.0").isEmpty)
    d.set(true, forKey: "onboardingDone")
    #expect(WhatsNew.atLaunch(defaults: d, all: all, current: "1.86.0").isEmpty)
    // обновились с версии без окна
    d.removeObject(forKey: WhatsNew.seenKey)
    #expect(WhatsNew.atLaunch(defaults: d, all: all, current: "1.86.0") == all)
    // окно не закрыли (приложение упало): покажется снова
    #expect(WhatsNew.atLaunch(defaults: d, all: all, current: "1.86.0") == all)
    WhatsNew.markSeen(defaults: d, current: "1.86.0")
    #expect(WhatsNew.atLaunch(defaults: d, all: all, current: "1.86.0").isEmpty)
}

/// Файл читается, у каждой строки есть оба языка и формат «Теперь …».
@Test func newsFileIsComplete() throws {
    let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let all = WhatsNew.read(root.appendingPathComponent("share/agentmeister/whats-new.json").path)
    #expect(!all.isEmpty && Set(all.map(\.version)).count == all.count)
    for line in all.flatMap(\.groups).flatMap(\.items) {
        #expect(line.ru.hasPrefix("Теперь ") && line.en.hasPrefix("Now "), "\(line.en)")
    }
}
