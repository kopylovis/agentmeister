import Foundation
import Testing
@testable import Agentmeister

// Живое сопряжение через настоящий ретранслятор из ~/.config/agentmeister/remote: мост Mac и «телефон» на
// URLSessionWebSocketTask с Origin страницы телефона, временный почтовый ящик. Обычно пропускается: запускается,
// только если есть файл /tmp/agentmeister-live-relay (и swift test идет вне песочницы, с сетью).

private let liveFlag = "/tmp/agentmeister-live-relay"

private final class PhoneSocket: @unchecked Sendable {
    let task: URLSessionWebSocketTask

    init(url: URL, origin: String) {
        var request = URLRequest(url: url)
        request.setValue(origin, forHTTPHeaderField: "Origin")
        task = URLSession(configuration: .ephemeral).webSocketTask(with: request)
        task.resume()
    }

    func send(_ m: URLSessionWebSocketTask.Message) async throws { try await task.send(m) }

    func data() async throws -> Data {
        switch try await task.receive() {
        case .data(let d): return d
        case .string(let s): return Data(s.utf8)
        @unknown default: return Data()
        }
    }
}

@MainActor
private func waitFor(_ what: String, seconds: Double = 15, _ cond: () -> Bool) async throws {
    let end = Date().addingTimeInterval(seconds)
    while !cond() {
        if Date() > end { throw CancellationError() }
        try await Task.sleep(nanoseconds: 100_000_000)
        RemoteBridge.pollForTests?()
    }
}

extension RemoteBridge {
    nonisolated(unsafe) static var pollForTests: (() -> Void)?
}

@MainActor
@Test(.enabled(if: FileManager.default.fileExists(atPath: liveFlag)))
func remoteLivePairingThroughTheRealRelay() async throws {
    let real = (AppDirs.config as NSString).appendingPathComponent("remote")
    let realRelay = try JSONDecoder().decode(RemoteStore.Relay.self,
                                            from: try #require(FileManager.default.contents(atPath: real + "/relay.json")))
    let token = try #require(FileManager.default.contents(atPath: real + "/admin-token"))
    let relayURL = try #require(realRelay.url), page = try #require(realRelay.page)

    let tmp = NSTemporaryDirectory() + "remote-live-" + UUID().uuidString
    RemoteStore.overrideDir = tmp
    defer {
        RemoteStore.overrideDir = nil
        try? FileManager.default.removeItem(atPath: tmp)
    }
    let mailbox = "live-test-" + Data.random(16).b64u
    try RemoteStore.write("relay.json", JSONEncoder().encode(
        RemoteStore.Relay(url: relayURL, page: page, mailbox: mailbox, enabled: true)))
    try RemoteStore.write("admin-token", token)

    let bridge = RemoteBridge()
    RemoteBridge.pollForTests = { MainActor.assumeIsolated { bridge.poll() } }
    defer { RemoteBridge.pollForTests = nil }
    bridge.poll()
    try await waitFor("online") { bridge.status == .online }
    print("live relay: Mac key kind \(bridge.keyKind ?? "?")")

    bridge.startPairing()
    guard case .waiting(let link, _) = bridge.pairing, let r = link.range(of: "#amr1:"),
          let json = Data(b64u: String(link[r.upperBound...])),
          let code = try JSONSerialization.jsonObject(with: json) as? [String: Any],
          let macPub = Data(b64u: code["k"] as! String), let psk = Data(b64u: code["p"] as! String),
          let oneTime = code["t"] as? String else { Issue.record("no pairing link"); return }
    #expect(link.hasPrefix(page + "/#amr1:"))

    let wss = "wss://" + relayURL.dropFirst("https://".count) + "/v1/mailbox/" + mailbox + "/client"
    let phone = PhoneSocket(url: URL(string: wss)!, origin: page)
    try await phone.send(.string(#"{"token":"\#(oneTime)"}"#))
    #expect(String(decoding: try await phone.data(), as: UTF8.self) == "ready")

    let key = SoftwareNoiseKey()
    let hs = try NoiseHandshake(pattern: .ikpsk1, initiator: true, mailbox: mailbox, s: key, remoteStatic: macPub, psk: psk)
    let hello = try JSONSerialization.data(withJSONObject: ["ts": Int(Date().timeIntervalSince1970), "device": "Live test"])
    try await phone.send(.data(try hs.write(hello)))
    _ = try hs.read(try await phone.data())
    let ch = try hs.split()
    try await phone.send(.data(try NoiseCrypto.seal(ch.send, Data(#"{"t":"hello"}"#.utf8))))
    try await waitFor("confirm") { if case .confirm = bridge.pairing { return true } else { return false } }
    guard case .confirm(let device, _, _, _) = bridge.pairing else { return }
    #expect(device == "Live test")

    bridge.confirm(code: NoiseCrypto.sas(try hs.handshakeHash), name: "live")
    let paired = try JSONSerialization.jsonObject(with: NoiseCrypto.open(ch.recv, try await phone.data())) as? [String: Any]
    #expect(paired?["t"] as? String == "paired")
    #expect(bridge.pairing == .paired(name: "live"))
    #expect(RemoteStore.phones().count == 1)

    // постоянный токен работает для нового подключения с обычным рукопожатием IK
    let permanent = try #require(paired?["token"] as? String)
    let again = PhoneSocket(url: URL(string: wss)!, origin: page)
    try await again.send(.string(#"{"token":"\#(permanent)"}"#))
    #expect(String(decoding: try await again.data(), as: UTF8.self) == "ready")
    let ik = try NoiseHandshake(pattern: .ik, initiator: true, mailbox: mailbox, s: key, remoteStatic: macPub)
    try await again.send(.data(try ik.write(JSONSerialization.data(withJSONObject: ["ts": Int(Date().timeIntervalSince1970)]))))
    _ = try ik.read(try await again.data())
    let c2 = try ik.split()
    try await again.send(.data(try NoiseCrypto.seal(c2.send, Data(#"{"t":"hello"}"#.utf8))))
    let reply = try JSONSerialization.jsonObject(with: NoiseCrypto.open(c2.recv, try await again.data())) as? [String: Any]
    #expect(reply?["t"] as? String == "hello")

    phone.task.cancel()
    again.task.cancel()
    try RemoteStore.write("relay.json", JSONEncoder().encode(
        RemoteStore.Relay(url: relayURL, page: page, mailbox: mailbox, enabled: false)))
    bridge.poll()
    #expect(bridge.status == .off)
}

/// Второй Mac через тот же настоящий ретранслятор: RemoteMacPairing на URLRelaySocket, как в окне «Подключить другой Mac».
@MainActor
@Test(.enabled(if: FileManager.default.fileExists(atPath: liveFlag)))
func remoteLiveMacPairingThroughTheRealRelay() async throws {
    let real = (AppDirs.config as NSString).appendingPathComponent("remote")
    let realRelay = try JSONDecoder().decode(RemoteStore.Relay.self,
                                            from: try #require(FileManager.default.contents(atPath: real + "/relay.json")))
    let relayURL = try #require(realRelay.url)
    let token = String(decoding: try #require(FileManager.default.contents(atPath: real + "/admin-token")), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    let mailbox = "live-test-" + Data.random(16).b64u

    let wss = "wss://" + relayURL.dropFirst("https://".count) + "/v1/mailbox/" + mailbox + "/host"
    let task = URLSession(configuration: .ephemeral).webSocketTask(with: URL(string: wss)!)
    task.resume()
    defer { task.cancel(with: .goingAway, reason: nil) }
    try await task.send(.string(#"{"admin":"\#(token)"}"#))
    var state = RemotePairing.idle
    let host = RemoteHost(macKey: SoftwareNoiseKey(), mailbox: mailbox, relayURL: relayURL, pageURL: realRelay.page ?? relayURL,
                          phones: []) { frame in task.send(.data(frame)) { _ in } }
    host.onPairing = { state = $0 }
    let pump = Task { @MainActor in
        while let m = try? await task.receive() { if case .data(let d) = m { host.receive(d) } }
    }
    defer { pump.cancel() }
    try await waitFor("online") { host.connected }

    host.startPairing()
    guard case .waiting(let link, _) = state else { Issue.record("no pairing link"); return }
    var saved: RemoteMac?
    let pairing = RemoteMacPairing(keys: FakeKeys(), save: { saved = $0 }, ownMailbox: { nil })
    pairing.start(link)
    try await waitFor("код на этом Mac и вопрос на том") {
        if case .failed(let f) = pairing.step { Issue.record("pairing failed: \(f)"); return true }
        if case .confirm = state, case .confirm = pairing.step { return true }
        return false
    }
    guard case .confirm(let sas, _) = pairing.step else { return }
    host.confirm(code: sas)
    try await waitFor("сопряжено") { if case .paired = pairing.step { return true } else { return false } }
    #expect(saved?.mailbox == mailbox)
}
