import Foundation
import Testing
@testable import Agentmeister

/// ~/.config/mnrh своя только с файлами agentmeister: config и scroll.json заводит и отдельная утилита mnrh.
@Test func mnrhFolderIsOursOnlyWithAgentmeisterFiles() throws {
    let fm = FileManager.default
    let base = fm.temporaryDirectory.appendingPathComponent("cm-appdirs-\(UUID().uuidString)").path
    defer { try? fm.removeItem(atPath: base) }
    let old = (base as NSString).appendingPathComponent("mnrh")
    try fm.createDirectory(atPath: old, withIntermediateDirectories: true)
    for name in ["config", "scroll.json"] {
        fm.createFile(atPath: (old as NSString).appendingPathComponent(name), contents: Data())
    }
    #expect(AppDirs.name(configHome: base) == "agentmeister")
    try fm.createDirectory(atPath: (old as NSString).appendingPathComponent("proxy"), withIntermediateDirectories: true)
    #expect(AppDirs.name(configHome: base) == "mnrh")
    try fm.createDirectory(atPath: (base as NSString).appendingPathComponent("agentmeister"), withIntermediateDirectories: true)
    #expect(AppDirs.name(configHome: base) == "agentmeister")
}
