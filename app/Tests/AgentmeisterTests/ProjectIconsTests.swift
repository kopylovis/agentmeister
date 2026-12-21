import Foundation
import Testing
@testable import Agentmeister

private func found(_ files: [String]) throws -> String? {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("am-icons-\(UUID().uuidString)")
    defer { try? fm.removeItem(at: root) }
    for file in files {
        let url = root.appendingPathComponent(file)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data([0]).write(to: url)
    }
    guard let path = ProjectIcons.find(in: root.path), let at = path.range(of: root.lastPathComponent + "/") else { return nil }
    return String(path[at.upperBound...])
}

/// Кеш Unity не обходится: в большом проекте предел обхода кончался на нем, и иконка пропадала.
@Test func projectIconSkipsUnityCache() throws {
    #expect(try found(["ProjectSettings/ProjectVersion.txt", "Library/icon.png", "Assets/Art/Icon/Icon.png"]) == "Assets/Art/Icon/Icon.png")
}

/// Без ProjectSettings папка Library обычная.
@Test func projectIconSearchesOtherLibraryFolders() throws {
    #expect(try found(["Library/icon.png"]) == "Library/icon.png")
}
