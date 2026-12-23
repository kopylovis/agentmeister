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

/// Снимок сессии Ori в том виде, как его отдает сервер: документ core.run с ожиданием ask_user.
private let oriSnapshot = #"{"stream_id":"s","seq":0,"session":{"id":"ses_am1","status":"requires_action"},"documents":[{"scope":{"type":"thread","thread_id":"thr_1"},"kind":"core.usage","value":{}},{"scope":{"type":"thread","thread_id":"thr_1"},"kind":"core.run","value":{"waits":[{"wait_token":"wkt_1","nested_key":"call_1","prompt":{"type":"ask_user","v":1,"questions":[{"id":"q1","header":"Migration","question":"Proceed with migration?","options":[{"label":"Yes"},{"label":"No"}]},{"id":"q2","question":"Back up first?","options":[{"label":"Yes"},{"label":"No"}]}]}}]}}]}"#

@Test func oriQuestionFromTheSnapshot() throws {
    let wait = try #require(OriStatus.wait(fromSnapshot: Data(oriSnapshot.utf8)))
    #expect(wait.token == "wkt_1" && wait.thread == "thr_1")
    #expect(wait.questions.map(\.id) == ["q1", "q2"])
    #expect(wait.questions[0] == .init(id: "q1", text: "Proceed with migration?", header: "Migration", options: ["Yes", "No"]))
    #expect(OriStatus.wait(fromSnapshot: Data(#"{"documents":[]}"#.utf8)) == nil)
}

@Test func firstEventIsAssembledFromChunks() {
    let event = "event: session.snapshot\ndata: " + oriSnapshot + "\n\n"
    let bytes = Array(event.utf8)
    // событие разрезано на три куска посреди JSON
    let parts = [bytes[0..<40], bytes[40..<300], bytes[300...]].map { Array($0) }
    var raw = Data("HTTP/1.1 200 OK\r\ncontent-type: text/event-stream\r\ntransfer-encoding: chunked\r\n\r\n".utf8)
    for (i, part) in parts.enumerated() {
        raw.append(Data((String(part.count, radix: 16) + "\r\n").utf8))
        raw.append(Data(part))
        raw.append(Data("\r\n".utf8))
        if i == 1 { #expect(OriStatus.stream(raw) == .more) }  // событие еще не целиком
    }
    #expect(OriStatus.stream(raw) == .event(Data(oriSnapshot.utf8)))
    #expect(OriStatus.stream(Data("HTTP/1.1 200 OK\r\ntransfer-enc".utf8)) == .more)
    #expect(OriStatus.stream(Data("HTTP/1.1 404 Not Found\r\n\r\n".utf8)) == .broken)
}

/// Размер куска из чужого ответа: отрицательный, огромный или не число закрывает поток, а не роняет приложение.
@Test func brokenChunkSizesCloseTheStream() {
    for size in ["-5", "7fffffffffffffff", "ffffffffffffffffffff", "7a1201", "zz", ""] {
        let raw = Data("HTTP/1.1 200 OK\r\ntransfer-encoding: chunked\r\n\r\n\(size)\r\ndata: {}\n\n\r\n".utf8)
        #expect(OriStatus.stream(raw) == .broken, "\(size)")
    }
}

/// Настоящий обмен по unix-сокету: поток событий кусками и ответ на вопрос, сервер на Python пишет тело ответа в файл.
@Test func oriQuestionIsReadAndAnsweredOverTheSocket() throws {
    let root = "/tmp/am-oriq-\(UUID().uuidString.prefix(8))"
    try FileManager.default.createDirectory(atPath: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: root) }
    let socket = root + "/ori.sock", posted = root + "/posted.json"
    try Data(oriSnapshot.utf8).write(to: URL(fileURLWithPath: root + "/snapshot.json"))
    let server = Process()
    server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
    server.arguments = ["-c", """
        import http.server, socketserver, sys, time
        root = sys.argv[1]
        class H(http.server.BaseHTTPRequestHandler):
            protocol_version = "HTTP/1.1"
            def do_GET(self):
                event = ("event: session.snapshot\\ndata: " + open(root + "/snapshot.json").read() + "\\n\\n").encode()
                self.send_response(200)
                self.send_header("content-type", "text/event-stream")
                self.send_header("transfer-encoding", "chunked")
                self.end_headers()
                for i in range(0, len(event), 100):
                    part = event[i:i + 100]
                    self.wfile.write(b"%x\\r\\n" % len(part) + part + b"\\r\\n")
                    self.wfile.flush()
                time.sleep(5)  # поток не кончается: клиент сам закрывает соединение
            def do_POST(self):
                body = self.rfile.read(int(self.headers["content-length"]))
                open(root + "/posted.json", "wb").write(self.path.encode() + b"\\n" + body)
                self.send_response(200)
                self.send_header("content-length", "2")
                self.send_header("connection", "close")
                self.end_headers()
                self.wfile.write(b"{}")
            def log_message(self, *a): pass
        class S(socketserver.ThreadingMixIn, socketserver.UnixStreamServer):
            daemon_threads = True
            def get_request(self):
                r, _ = super().get_request()
                return r, ("local", 0)
        S(root + "/ori.sock", H).serve_forever()
        """, root]
    try server.run()
    defer { server.terminate() }
    for _ in 0..<50 where !FileManager.default.fileExists(atPath: socket) { usleep(100_000) }
    let wait = try #require(OriStatus.wait(socket, "ses_am1"))
    #expect(wait.questions.count == 2)
    #expect(OriStatus.answer(socket, sid: "ses_am1", wait: wait, answers: ["q1": "Yes", "q2": "No"]))
    let sent = try String(contentsOfFile: posted, encoding: .utf8).split(separator: "\n", maxSplits: 1)
    #expect(sent[0] == "/v1/agents/sessions/ses_am1/threads/thr_1/waits/wkt_1/resolve")
    let body = try #require(try JSONSerialization.jsonObject(with: Data(sent[1].utf8)) as? [String: Any])
    let payload = try #require(body["payload"] as? [String: Any])
    #expect(payload["type"] as? String == "answered")
    #expect((payload["answers"] as? [String: [String: [String]]]) == ["q1": ["selected": ["Yes"]], "q2": ["selected": ["No"]]])
}

@Test func oriLastReplyIsTheNewestAssistantMessage() {
    let items = #"{"data":[{"type":"message","role":"assistant","content":[{"type":"output_text","text":"Migrated 3 tables."}]},{"type":"message","role":"user","content":[{"type":"input_text","text":"go"}]},{"type":"message","role":"assistant","content":[{"type":"output_text","text":"older"}]}]}"#
    #expect(OriStatus.lastReply(fromItems: Data(items.utf8)) == "Migrated 3 tables.")
    #expect(OriStatus.lastReply(fromItems: Data(#"{"data":[{"type":"reasoning"}]}"#.utf8)) == nil)
    let body = Data(#"{"session":{"status":"idle","default_thread_id":"thr_9"}}"#.utf8)
    #expect(OriStatus.session(from: body)?.thread == "thr_9")
}
