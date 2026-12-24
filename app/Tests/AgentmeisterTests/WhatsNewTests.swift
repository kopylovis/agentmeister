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
    // история до 1.85 не вываливается на того, кто обновился с версии без этого окна
    #expect(WhatsNew.unseen(all + news("1.84.1", "1.60.0"), seen: nil, current: "1.86.0") == news("1.86.0", "1.85.0"))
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
    #expect(all.first != nil && all.last?.version == "1.60.0" && Set(all.map(\.version)).count == all.count)
    #expect(all.map(\.version) == Changelog.merge(all, []).map(\.version), "версии идут от новой к старой")
    #expect(all.allSatisfy { $0.date?.range(of: #"^20\d\d-\d\d-\d\d$"#, options: .regularExpression) != nil && !$0.groups.isEmpty })
    for line in all.flatMap(\.groups).flatMap(\.items) {
        #expect(line.ru.hasPrefix("Теперь ") && line.en.hasPrefix("Now "), "\(line.en)")
    }
}

private func entry(_ version: String, _ lines: (String, String)...) -> WhatsNew {
    WhatsNew(version: version, groups: [.init(icon: "terminal", title: .init(ru: "Сессии", en: "Sessions"), items: lines.map { .init(ru: $0.0, en: $0.1) })])
}

@Test func freshHistoryAddsVersionsAndKeepsTheBuiltIn() {
    let bundled = [entry("1.87.0", ("Теперь опечтка.", "Now a tpyo.")), entry("1.60.0", ("Теперь старое.", "Now old."))]
    let fetched = [entry("1.100.0", ("Теперь новое.", "Now new.")), entry("1.87.0", ("Теперь без опечатки.", "Now no typo."))]
    let all = Changelog.merge(bundled, fetched)
    #expect(all.map(\.version) == ["1.100.0", "1.87.0", "1.60.0"])
    #expect(all[1] == fetched[1])
}

@Test func brokenAnswerFromGitHubIsRefused() {
    let good = #"[{"version":"1.88.0","date":"2026-12-25","groups":[{"icon":"x","title":{"ru":"а","en":"a"},"items":[]}],"extra":1}]"#
    #expect(Changelog.accept(Data(good.utf8))?.first?.version == "1.88.0")
    for bad in ["", "[]", "404: Not Found", "<html>", #"[{"version":"последняя","groups":[]}]"#, #"[{"version":"1.88.0"}]"#] {
        #expect(Changelog.accept(Data(bad.utf8)) == nil, "\(bad)")
    }
    #expect(Changelog.accept(Data((good + String(repeating: " ", count: 1_000_000)).utf8)) == nil)
}

@Test func historySearchFindsVersionsAndWords() {
    let all = [entry("1.87.0", ("Теперь вкладка спит.", "Now a tab sleeps."), ("Теперь есть PR.", "Now there are PRs.")), entry("1.60.0", ("Теперь старое.", "Now old."))]
    #expect(Changelog.filter(all, "  ", L("ru")) == all)
    #expect(Changelog.filter(all, "1.6", L("ru")).map(\.version) == ["1.60.0"])
    let found = Changelog.filter(all, "ВКЛАДКА", L("ru"))
    #expect(found.map(\.version) == ["1.87.0"] && found[0].groups[0].items.count == 1)
    #expect(Changelog.filter(all, "вкладка", L("en")).isEmpty)
}

@MainActor
@Test func historyTextNeverCarriesALink() {
    let text = WhatsNewSheet.plain("Now [click](https://example.com) and `code`.")
    #expect(String(text.characters) == "Now click and code." && text.runs.allSatisfy { $0.link == nil })
}
