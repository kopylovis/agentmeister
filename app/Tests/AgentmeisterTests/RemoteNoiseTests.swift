import CryptoKit
import Foundation
import Testing
@testable import Agentmeister

// Те же векторы, что у эталона на Python и у страницы телефона на JS: remote/vectors/noise.json.

private struct Vectors: Decodable {
    struct Key: Decodable { let d: String; let pub: String }
    struct Transport: Decodable { let from: String; let plaintext: String; let ciphertext: String }
    struct Case: Decodable {
        let name, pattern, mailbox: String
        let mac_static, phone_static, mac_ephemeral, phone_ephemeral: Key
        let psk: String?
        let msg1_payload, msg1, msg2_payload, msg2, handshake_hash, sas: String
        let transport: [Transport]
    }
    let cases: [Case]

    static func load() throws -> Vectors {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("remote/vectors/noise.json")
        return try JSONDecoder().decode(Vectors.self, from: Data(contentsOf: url))
    }
}

private func hex(_ s: String) -> Data {
    var out = Data()
    var i = s.startIndex
    while i < s.endIndex {
        let j = s.index(i, offsetBy: 2)
        out.append(UInt8(s[i..<j], radix: 16)!)
        i = j
    }
    return out
}

private func hex(_ d: Data) -> String { d.map { String(format: "%02x", $0) }.joined() }

private func b64u(_ s: String) -> Data {
    var t = s.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    t += String(repeating: "=", count: (4 - t.count % 4) % 4)
    return Data(base64Encoded: t)!
}

private func key(_ k: Vectors.Key) throws -> SoftwareNoiseKey {
    SoftwareNoiseKey(try P256.KeyAgreement.PrivateKey(rawRepresentation: b64u(k.d)))
}

@Test func remoteNoiseMatchesVectors() throws {
    for c in try Vectors.load().cases {
        let pattern = NoiseHandshake.Pattern(rawValue: c.pattern)!
        let mac = try key(c.mac_static), phone = try key(c.phone_static)
        #expect(hex(mac.publicKey) == c.mac_static.pub)
        let psk = c.psk.map(hex)
        let ini = try NoiseHandshake(pattern: pattern, initiator: true, mailbox: c.mailbox, s: phone,
                                     remoteStatic: mac.publicKey, psk: psk, ephemeral: try key(c.phone_ephemeral))
        let res = try NoiseHandshake(pattern: pattern, initiator: false, mailbox: c.mailbox, s: mac,
                                     psk: psk, ephemeral: try key(c.mac_ephemeral))
        let m1 = try ini.write(hex(c.msg1_payload))
        #expect(hex(m1) == c.msg1, "\(c.name) msg1")
        #expect(hex(try res.read(m1)) == c.msg1_payload)
        #expect(res.remoteStatic.map(hex) == c.phone_static.pub)
        let m2 = try res.write(hex(c.msg2_payload))
        #expect(hex(m2) == c.msg2, "\(c.name) msg2")
        #expect(hex(try ini.read(m2)) == c.msg2_payload)
        #expect(hex(ini.handshakeHash) == c.handshake_hash)
        #expect(hex(res.handshakeHash) == c.handshake_hash)
        #expect(NoiseCrypto.sas(ini.handshakeHash) == c.sas)
        let i = try ini.split(), r = try res.split()
        for t in c.transport {
            let (send, recv) = t.from == "phone" ? (i.send, r.recv) : (r.send, i.recv)
            let ct = try send.encrypt(Data(), hex(t.plaintext))
            #expect(hex(ct) == t.ciphertext, "\(c.name) transport")
            #expect(hex(try recv.decrypt(Data(), ct)) == t.plaintext)
        }
    }
}

private func pair(_ pattern: NoiseHandshake.Pattern, phonePsk: Data? = nil, macKeyForPhone: Data? = nil,
                  phoneMailbox: String = "m") throws -> (NoiseHandshake, NoiseHandshake) {
    let mac = SoftwareNoiseKey(), phone = SoftwareNoiseKey()
    let psk = pattern == .ikpsk1 ? Data((0..<32).map { _ in UInt8.random(in: 0...255) }) : nil
    let ini = try NoiseHandshake(pattern: pattern, initiator: true, mailbox: phoneMailbox, s: phone,
                                 remoteStatic: macKeyForPhone ?? mac.publicKey, psk: phonePsk ?? psk)
    let res = try NoiseHandshake(pattern: pattern, initiator: false, mailbox: "m", s: mac, psk: psk)
    return (ini, res)
}

@Test func remoteNoiseRejectsWrongSecretKeyOrMailbox() throws {
    let wrongPsk = try pair(.ikpsk1, phonePsk: Data(repeating: 7, count: 32))
    #expect(throws: NoiseError.decryptFailed) { try wrongPsk.1.read(try wrongPsk.0.write()) }
    for pattern in [NoiseHandshake.Pattern.ik, .ikpsk1] {
        let wrongMac = try pair(pattern, macKeyForPhone: SoftwareNoiseKey().publicKey)
        #expect(throws: NoiseError.decryptFailed) { try wrongMac.1.read(try wrongMac.0.write()) }
    }
    let otherBox = try pair(.ik, phoneMailbox: "other")
    #expect(throws: NoiseError.decryptFailed) { try otherBox.1.read(try otherBox.0.write()) }
}

@Test func remoteNoiseRejectsTamperingAndBadPoints() throws {
    for idx in [0, 70, 150] {
        let (ini, res) = try pair(.ikpsk1)
        var m1 = try ini.write(Data("hello".utf8))
        m1[idx] ^= 1
        #expect(throws: NoiseError.self) { try res.read(m1) }
    }
    let (ini, res) = try pair(.ik)
    var m1 = try ini.write()
    m1.replaceSubrange(1..<33, with: Data(repeating: 0xff, count: 32))
    #expect(throws: NoiseError.badPublicKey) { try res.read(m1) }
}

@Test func remoteNoiseTransportRejectsReplayAndReorder() throws {
    let (ini, res) = try pair(.ik)
    _ = try res.read(try ini.write())
    _ = try ini.read(try res.write())
    let send = try ini.split().send, recv = try res.split().recv
    let a = try send.encrypt(Data(), Data([1])), b = try send.encrypt(Data(), Data([2]))
    #expect(throws: NoiseError.decryptFailed) { try recv.decrypt(Data(), b) }
    #expect(try recv.decrypt(Data(), a) == Data([1]))
    #expect(throws: NoiseError.decryptFailed) { try recv.decrypt(Data(), a) }
}

@Test func remoteNoiseTurnsAndPskRules() throws {
    let (_, res) = try pair(.ik)
    #expect(throws: NoiseError.notOurTurn) { try res.write() }
    #expect(throws: NoiseError.pskRules) {
        try NoiseHandshake(pattern: .ikpsk1, initiator: false, mailbox: "m", s: SoftwareNoiseKey())
    }
    #expect(throws: NoiseError.missingRemoteStatic) {
        try NoiseHandshake(pattern: .ik, initiator: true, mailbox: "m", s: SoftwareNoiseKey())
    }
    #expect(NoiseCrypto.pad(Data("{}".utf8)).count == 256)
    #expect(NoiseCrypto.pad(Data(count: 256)).count == 256)
}
