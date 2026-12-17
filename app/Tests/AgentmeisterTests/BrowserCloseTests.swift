import Foundation
import Testing
import WebKit
@testable import Agentmeister

/// Закрытое окно браузера не держит страницу: иначе звук в ней играл бы дальше.
@MainActor
@Test func closedBrowserDropsThePage() async throws {
    let model = BrowserModel(store: .nonPersistent(), port: 1, proxied: false)
    func title() async -> String? { try? await model.webView.evaluateJavaScript("document.title") as? String }
    model.webView.loadHTMLString("<title>song</title>", baseURL: URL(string: "https://example.com"))
    for _ in 0..<100 where await title() != "song" { try await Task.sleep(for: .milliseconds(50)) }
    #expect(await title() == "song")
    model.close()
    for _ in 0..<100 where await title() != "" { try await Task.sleep(for: .milliseconds(50)) }
    #expect(await title() == "")
}

/// Адрес, который не открылся, остается в строке вместе с ошибкой, и «обновить» пробует его, а не прежнюю страницу.
@MainActor
@Test func failedAddressStaysInTheBar() async throws {
    let model = BrowserModel(store: .nonPersistent(), port: 1, proxied: false)
    defer { model.close() }
    model.webView.loadHTMLString("<title>song</title>", baseURL: URL(string: "https://example.com"))
    for _ in 0..<100 where model.title != "song" { try await Task.sleep(for: .milliseconds(50)) }
    let dead = try #require(URL(string: "http://127.0.0.1:1/report"))
    for _ in 0..<2 {
        if model.failed == nil { model.load(dead) } else { model.reload() }
        for _ in 0..<100 where model.error == nil { try await Task.sleep(for: .milliseconds(50)) }
        #expect(model.error != nil && model.failed == dead)
        #expect(model.address == dead.absoluteString)
    }
}

@Test func browserDownloadsWhatItCannotShow() throws {
    #expect(BrowserModel.downloads(nil, canShow: false) && BrowserModel.downloads(" Attachment; filename=a.pdf", canShow: true))
    #expect(!BrowserModel.downloads(nil, canShow: true) && !BrowserModel.downloads("inline", canShow: true))
    #expect(BrowserModel.harmless(NSError(domain: "WebKitErrorDomain", code: 102)))
    #expect(!BrowserModel.harmless(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)))
}

@MainActor
@Test func downloadReplacesTheFileOnlyWhenItIsComplete() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("a.txt"), part = dir.appendingPathComponent("part")
    for text in ["первый", "второй"] {
        try Data(text.utf8).write(to: part)
        try BrowserDownload.place(part, at: file)
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
        #expect(!FileManager.default.fileExists(atPath: part.path))
        #expect(getxattr(file.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)
    }
}
