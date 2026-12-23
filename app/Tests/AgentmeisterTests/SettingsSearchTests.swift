import Foundation
import Testing
@testable import Agentmeister

/// Заголовок в списке поиска тот же, что в разделе: переименовали настройку и забыли список, и поиск вел бы в никуда.
@Test func everySearchedSettingExists() throws {
    let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("Sources/Agentmeister")
    let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
        .filter { $0.pathExtension == "swift" && $0.lastPathComponent != "SettingsSearch.swift" }
    let text = try files.map { try String(contentsOf: $0, encoding: .utf8) }.joined(separator: "\n")
    for hit in SettingsIndex.all {
        if let mode = hit.mode {
            #expect(ModesPane.order.contains(mode))
        } else {
            #expect(text.contains("l.t(\"\(hit.ru)\", \"\(hit.en)\")"), "нет настройки \(hit.ru)")
        }
    }
    #expect(Set(SettingsIndex.all.map(\.id)).count == SettingsIndex.all.count)
    // разделы в группах не потерялись и не повторились
    #expect(SettingsSection.groups.flatMap { $0 }.map(\.rawValue).sorted() == SettingsSection.allCases.map(\.rawValue).sorted())
}

@Test func settingsAreFoundInBothLanguages() {
    #expect(SettingsIndex.find("строг").first?.en == "Strict mode for every Claude Code session")
    #expect(SettingsIndex.find("strict").first?.en == "Strict mode for every Claude Code session")
    #expect(SettingsIndex.find("telegram").first?.section == .notify)
    #expect(SettingsIndex.find("тема").contains { $0.en == "Appearance" })
    #expect(SettingsIndex.find("звук вопр").first?.en == "Question sound")
    #expect(SettingsIndex.find("uninstall").first?.en == "Hooks and MCP" && SettingsIndex.find("удалить").first?.section == .agents)
    #expect(SettingsIndex.find("  ").isEmpty && SettingsIndex.find("йцукен").isEmpty)
}
