import AppKit
import SwiftUI
import Testing
@testable import Agentmeister

private let sounds = try! JSONDecoder().decode(EventSounds.self, from: Data("""
{"done": {"id": "iphone:Glass", "path": "/a"}, "ask": {"id": "own:Question", "path": "/b"}, "subtask": null, "choices": [
 {"id": "own:Question", "path": "/b"}, {"id": "own:Glow", "path": "/c"}, {"id": "iphone:Glass", "path": "/a"},
 {"id": "mac:Glass", "path": "/d"}, {"id": "file:Over: the", "path": "/e"}]}
""".utf8))

@Test func soundsNameTheirGroup() {
    let l = L("en")
    #expect(sounds[.done]?.label(l) == "Glass · iPhone")
    #expect(sounds[.ask]?.label(l) == "Question")
    #expect(sounds[.subtask] == nil)
    #expect(sounds.choices?.last?.name == "Over: the")
}

/// К чипу привязано окно со списком: если ширина зависит от названия, окно прыгает после каждого клика.
@Test @MainActor func soundChipKeepsItsSize() {
    let sizes = ["Drop", "Complete · iPhone", "Мой длинный звук со старого телефона · Свои файлы"].map {
        NSHostingView(rootView: SoundChipLabel(text: $0)).fittingSize
    }
    #expect(sizes[0].width > 0)
    #expect(Set(sizes.map(\.width)).count == 1)
    #expect(Set(sizes.map(\.height)).count == 1)
}

/// Послушать звук не значит выбрать его: ставит только кнопка, и только другой звук.
@Test func aHeardSoundWaitsForTheButton() {
    #expect(SoundChoice(current: "iphone:Glass", heard: nil).pending == nil)
    #expect(SoundChoice(current: "iphone:Glass", heard: "own:Glow").pending == "own:Glow")
    #expect(SoundChoice(current: "iphone:Glass", heard: "iphone:Glass").pending == nil)
    #expect(SoundChoice(current: "iphone:Glass", heard: "off").pending == "off")
    #expect(SoundChoice(current: "off", heard: "off").pending == nil)
}

@Test func soundSearchKeepsGroups() {
    let l = L("en")
    #expect(sounds.found("", l).map(\.group) == [.own, .iphone, .mac, .file])
    #expect(sounds.found("glass", l).map(\.group) == [.iphone, .mac])
    #expect(sounds.found("iphone", l).flatMap(\.sounds).map(\.id) == ["iphone:Glass"])
    #expect(sounds.found("nope", l).isEmpty)
}

@Test func aQuestionSoundsOnce() throws {
    let dir = NSTemporaryDirectory() + UUID().uuidString, tab = UUID()
    defer { try? FileManager.default.removeItem(atPath: dir) }
    #expect(!AskStamp.bannerPlayed(tab, in: dir))
    AskStamp.appPlayed(tab, in: dir)
    #expect(FileManager.default.fileExists(atPath: "\(dir)/\(tab.uuidString.lowercased()).app"))
    // своя отметка приложению не мешает: следующий вопрос оно озвучит
    #expect(!AskStamp.bannerPlayed(tab, in: dir))
    FileManager.default.createFile(atPath: "\(dir)/\(tab.uuidString.lowercased()).banner", contents: nil)
    #expect(AskStamp.bannerPlayed(tab, in: dir))
    #expect(!AskStamp.bannerPlayed(tab, in: dir, now: Date().addingTimeInterval(20)))
    #expect(!AskStamp.bannerPlayed(UUID(), in: dir))
}
