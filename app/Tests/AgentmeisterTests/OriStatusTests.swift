import Foundation
import Testing
@testable import Agentmeister

@Test func oriStatusesMapToTabStatuses() {
    #expect(OriStatus.tabStatus("in_progress") == "busy")
    #expect(OriStatus.tabStatus("requires_action") == "waiting")
    #expect(OriStatus.tabStatus("idle") == "idle")
    #expect(OriStatus.tabStatus("archived") == nil)
    #expect(OriStatus.tabStatus(nil) == nil)
}

@Test func oriResponseBodyAndStatus() {
    let ok = Data("HTTP/1.1 200 OK\r\ncontent-type: application/json\r\ncontent-length: 40\r\n\r\n{\"session\":{\"status\":\"requires_action\"}}".utf8)
    #expect(OriStatus.body(of: ok).flatMap(OriStatus.status) == "requires_action")
    let missing = Data("HTTP/1.1 404 Not Found\r\n\r\n{\"error\":{}}".utf8)
    #expect(OriStatus.body(of: missing) == nil)
    #expect(OriStatus.status(from: Data("{\"id\":\"ses_am1\",\"status\":\"idle\"}".utf8)) == "idle")
}

/// Настоящий разговор по unix-сокету: маленький сервер на Python отвечает как сервер Ori.
@Test func oriLookupFindsTheSessionOnAnyRoute() throws {
    let root = "/tmp/am-ori-\(UUID().uuidString.prefix(8))"
    let routes = root + "/am"
    for route in ["direct", "proxy-kz"] {
        try FileManager.default.createDirectory(atPath: "\(routes)/\(route)", withIntermediateDirectories: true)
    }
    defer { try? FileManager.default.removeItem(atPath: root) }
    let socket = "\(routes)/proxy-kz/ori.sock"
    let server = Process()
    server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    server.arguments = ["-c", """
        import http.server, socketserver, sys
        class H(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                found = self.path == "/v1/agents/sessions/ses_am1"
                body = b'{"session":{"id":"ses_am1","status":"in_progress"}}' if found else b'{"error":{}}'
                self.send_response(200 if found else 404)
                self.send_header("content-length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)
            def log_message(self, *a): pass
        class S(socketserver.UnixStreamServer):
            def get_request(self):
                r, _ = super().get_request()
                return r, ("local", 0)
        S(sys.argv[1], H).serve_forever()
        """, socket]
    try server.run()
    defer { server.terminate() }
    for _ in 0..<50 where !FileManager.default.fileExists(atPath: socket) { usleep(100_000) }
    // у прямого маршрута папка есть, а сервера нет: его пропускаем
    let found = OriStatus.lookup("ses_am1", known: "\(routes)/direct/ori.sock", in: routes)
    #expect(found?.socket == socket)
    #expect(found?.status == "in_progress")
    #expect(OriStatus.lookup("ses_other", known: nil, in: routes) == nil)
}

@Test func oriSessionCarriesModelAndCost() {
    let body = Data(#"{"session":{"status":"idle","active_model":"google/gemini-3.8-flash","usage_totals":{"cost":0.0123}}}"#.utf8)
    #expect(OriStatus.session(from: body) == OriStatus.Session(status: "idle", model: "google/gemini-3.8-flash", cost: 0.0123))
    #expect(OriStatus.session(from: Data(#"{"error":{}}"#.utf8)) == nil)
}

@Test func oriKeyUsageSummary() {
    let l = L("en")
    let usage = OriUsage(available: true, usage: 3.05, usage_daily: 0.12, usage_weekly: 1.4, usage_monthly: 3.05,
                         limit: 10, limit_remaining: 6.95)
    #expect(usage.summary(l) == "today $0.12 · week $1.40 · month $3.05 · $6.95 of $10.00 left")
    #expect(OriUsage(available: true, usage_daily: 0.0013).summary(l) == "today $0.0013")
}
