import AppKit
import Foundation
import Network
import Testing
import WebKit
@testable import Agentmeister

/// Локальный сервер: на любой запрос отвечает страницей с заголовком Accept-Language этого запроса.
private final class EchoServer: @unchecked Sendable {
    let listener: NWListener
    var port: UInt16 { listener.port?.rawValue ?? 0 }

    init() throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { conn in
            conn.start(queue: .global())
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let request = String(decoding: data ?? Data(), as: UTF8.self)
                let lang = request.split(separator: "\r\n").first { $0.lowercased().hasPrefix("accept-language:") }
                    .map { $0.dropFirst("accept-language:".count).trimmingCharacters(in: .whitespaces) } ?? "none"
                let body = "<html><body><pre id=lang>\(lang)</pre></body></html>"
                let reply = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
                conn.send(content: Data(reply.utf8), completion: .contentProcessed { _ in conn.cancel() })
            }
        }
    }

    func start() async throws {
        let ready = AsyncStream<Void> { cont in
            listener.stateUpdateHandler = { if case .ready = $0 { cont.yield(); cont.finish() } }
        }
        listener.start(queue: .global())
        for await _ in ready { break }
    }
}

@MainActor
private final class Loader: NSObject, WKNavigationDelegate {
    var done = false
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done = true }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { done = true }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { done = true }
}

@MainActor
private func page(_ identity: BrowserIdentity, _ server: EchoServer) async throws -> WKWebView {
    _ = NSApplication.shared
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    identity.install(in: config)
    let view = WKWebView(frame: NSRect(x: 0, y: 0, width: 400, height: 300), configuration: config)
    let loader = Loader()
    view.navigationDelegate = loader
    view.load(URLRequest(url: URL(string: "http://127.0.0.1:\(server.port)/")!))
    let deadline = Date().addingTimeInterval(15)
    while !loader.done && Date() < deadline { try await Task.sleep(for: .milliseconds(20)) }
    #expect(loader.done)
    return view
}

@MainActor
private func js(_ view: WKWebView, _ code: String) async throws -> String {
    let value = try await view.evaluateJavaScript("String(\(code))")
    return value as? String ?? ""
}

@Test func identityTagsAndZonesAreValidated() {
    #expect(BrowserIdentity.tag("en_US.UTF-8") == "en-US")
    #expect(BrowserIdentity.tag("kk_KZ.UTF-8") == "kk-KZ")
    #expect(BrowserIdentity.tag("C") == nil)
    #expect(BrowserIdentity.tag("en_US\"); alert(1); (\"") == nil)
    #expect(BrowserIdentity.valid("Asia/Tbilisi") == "Asia/Tbilisi")
    #expect(BrowserIdentity.valid("Asia/Nowhere") == nil)
    #expect(BrowserIdentity.valid("Asia/\"x") == nil)
    #expect(BrowserIdentity(zone: nil, language: "en-US").languageList == "en-US,en")
    #expect(BrowserIdentity(zone: nil, language: "en").languageList == "en")
    #expect(BrowserIdentity(zone: nil, language: "en-US").script == nil)
}

@MainActor @Test func pageSeesTheExitZoneAndLanguage() async throws {
    let server = try EchoServer()
    try await server.start()
    defer { server.listener.cancel() }
    let view = try await page(BrowserIdentity(zone: "Pacific/Kiritimati", language: "de-DE"), server)
    let utc = "Date.UTC(2026, 0, 1, 0, 0, 0)"
    #expect(try await js(view, "Intl.DateTimeFormat().resolvedOptions().timeZone") == "Pacific/Kiritimati")
    #expect(try await js(view, "new Date(\(utc)).getTimezoneOffset()") == "-840")
    #expect(try await js(view, "new Date(\(utc)).getHours()") == "14")
    #expect(try await js(view, "new Date(\(utc)).getDate()") == "1")
    #expect(try await js(view, "new Date(2026, 0, 1, 14, 0).toISOString()") == "2026-01-01T00:00:00.000Z")
    #expect(try await js(view, "new Date('2026-01-01T14:00:00').toISOString()") == "2026-01-01T00:00:00.000Z")
    #expect(try await js(view, "new Date('2026-01-01T14:00:00Z').toISOString()") == "2026-01-01T14:00:00.000Z")
    #expect(try await js(view, "new Date('2026-01-01').toISOString()") == "2026-01-01T00:00:00.000Z")
    #expect(try await js(view, "new Date('2026-01-01T14:00:00+02:00').toISOString()") == "2026-01-01T12:00:00.000Z")
    #expect(try await js(view, "new Date('Jan 1 2026 10:00 EST').toISOString()") == "2026-01-01T15:00:00.000Z")
    #expect(try await js(view, "new Date('Jan 1 2026 14:00 GMT+0100').toISOString()") == "2026-01-01T13:00:00.000Z")
    #expect(try await js(view, "new Date('Jan 1 2026 14:00').toISOString()") == "2026-01-01T00:00:00.000Z")
    #expect(try await js(view, "(() => { const d = new Date(\(utc)); d.setYear(99); return d.getFullYear(); })()") == "1999")
    #expect(try await js(view, "Object.keys(Intl.DateTimeFormat).length") == "0")
    #expect(try await js(view, "[Date.prototype.setHours.length, Date.prototype.toLocaleString.length].join()")
            == "4,0")
    #expect(try await js(view, "(() => { const d = new Date(\(utc)); d.setHours(20); return d.toISOString(); })()") == "2026-01-01T06:00:00.000Z")
    #expect(try await js(view, "new Date(\(utc)).toString()").contains("Thu Jan 01 2026 14:00:00 GMT+1400"))
    #expect(try await js(view, "new Date(\(utc)).toLocaleTimeString('de-DE')") == "14:00:00")
    #expect(try await js(view, "new Date() instanceof Date && typeof Date() === 'string' && Date.now() > 0") == "true")
    // заменители выглядят как встроенные функции
    #expect(try await js(view, "Date.prototype.getHours.toString()").contains("[native code]"))
    #expect(try await js(view, "Date.toString()").contains("function Date()"))
    #expect(try await js(view, "Function.prototype.toString.toString()").contains("[native code]"))
    #expect(try await js(view, "Date.prototype.getHours.name") == "getHours")
    // пояс выхода и во фрейме
    #expect(try await js(view, """
        (() => { const f = document.createElement('iframe'); document.body.appendChild(f);
                 return f.contentWindow.Intl.DateTimeFormat().resolvedOptions().timeZone; })()
        """) == "Pacific/Kiritimati")
    // язык WebKit не трогаем: заголовок и navigator остаются системными и согласованными
    let header = try await js(view, "document.getElementById('lang').textContent")
    #expect(header.hasPrefix(try await js(view, "navigator.language")))
}

@MainActor @Test func summerTimeFollowsTheExitZone() async throws {
    let server = try EchoServer()
    try await server.start()
    defer { server.listener.cancel() }
    let view = try await page(BrowserIdentity(zone: "America/New_York", language: nil), server)
    #expect(try await js(view, "new Date(Date.UTC(2026, 0, 15)).getTimezoneOffset()") == "300")
    #expect(try await js(view, "new Date(Date.UTC(2026, 6, 15)).getTimezoneOffset()") == "240")
    #expect(try await js(view, "new Date(2026, 6, 15, 12, 0).toISOString()") == "2026-07-15T16:00:00.000Z")
}

@MainActor @Test func windowGetsTheZoneOnceTheExitIsKnown() {
    _ = NSApplication.shared
    // окно входа создается до mihomo, пояс выхода приходит позже
    let model = BrowserModel(store: .nonPersistent(), port: 17890, identity: BrowserIdentity())
    #expect(model.webView.configuration.userContentController.userScripts.isEmpty)
    model.setIdentity(BrowserIdentity(zone: "Asia/Tbilisi", language: "en-US"))
    #expect(model.identity == BrowserIdentity(zone: "Asia/Tbilisi", language: nil))
    #expect(model.webView.configuration.userContentController.userScripts.count == 1)
    model.setIdentity(BrowserIdentity(zone: "Asia/Almaty", language: nil))
    #expect(model.webView.configuration.userContentController.userScripts.count == 1)
    #expect(model.webView.configuration.userContentController.userScripts[0].source.contains("Asia/Almaty"))
    // напрямую подмены нет
    let direct = BrowserModel(store: .nonPersistent(), port: 17890, proxied: false)
    direct.setIdentity(BrowserIdentity(zone: "Asia/Tbilisi", language: nil))
    #expect(direct.webView.configuration.userContentController.userScripts.isEmpty)
}
