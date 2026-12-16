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
