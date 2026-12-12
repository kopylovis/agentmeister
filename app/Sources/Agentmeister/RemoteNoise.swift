import CryptoKit
import Foundation

// Шифрование удаленного доступа с телефона (remote/PROTOCOL.md): Noise IK и IKpsk1 на P-256, AES-GCM и SHA-256.
// Телефон начинает рукопожатие и заранее знает ключ Mac, Mac отвечает. Обязано совпадать с
// remote/vectors/noise.json байт в байт, как эталон на Python и страница телефона на JS.

enum NoiseError: Error, Equatable {
    case badPublicKey, decryptFailed, shortMessage, messageTooLong, notOurTurn, finished, notFinished
    case pskRules, missingRemoteStatic, nonceExhausted
}

/// Ключ для DH: открытый ключ в несжатом виде SEC1 (65 байт), общий секрет это координата x (32 байта).
protocol NoiseKey {
    var publicKey: Data { get }
    func dh(_ publicKey: Data) throws -> Data
}

enum NoiseP256 {
    static let publicLength = 65

    static func peer(_ data: Data) throws -> P256.KeyAgreement.PublicKey {
        guard data.count == publicLength, data.first == 4,
              let key = try? P256.KeyAgreement.PublicKey(x963Representation: data) else { throw NoiseError.badPublicKey }
        return key
    }

    static func bytes(_ secret: SharedSecret) -> Data { secret.withUnsafeBytes { Data($0) } }
}

/// Ключ в памяти: эфемерные ключи рукопожатия и тесты.
struct SoftwareNoiseKey: NoiseKey {
    let key: P256.KeyAgreement.PrivateKey
    init(_ key: P256.KeyAgreement.PrivateKey = .init()) { self.key = key }
    var publicKey: Data { key.publicKey.x963Representation }
    func dh(_ publicKey: Data) throws -> Data {
        NoiseP256.bytes(try key.sharedSecretFromKeyAgreement(with: NoiseP256.peer(publicKey)))
    }
}

/// Постоянный ключ Mac в Secure Enclave: из чипа он не выходит, наружу только зашифрованная ссылка на него.
struct EnclaveNoiseKey: NoiseKey {
    let key: SecureEnclave.P256.KeyAgreement.PrivateKey
    var publicKey: Data { key.publicKey.x963Representation }
    func dh(_ publicKey: Data) throws -> Data {
        NoiseP256.bytes(try key.sharedSecretFromKeyAgreement(with: NoiseP256.peer(publicKey)))
    }
}

enum NoiseCrypto {
    static let protocolLabel = "agentmeister-remote/1"
    static let maxMessage = 65535
    static let tagLength = 16

    static func sha256(_ data: Data) -> Data { Data(SHA256.hash(data: data)) }

    static func hmac(_ key: Data, _ data: Data) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
    }

    static func hkdf(_ ck: Data, _ ikm: Data, _ count: Int) -> [Data] {
        let temp = hmac(ck, ikm)
        var out: [Data] = [], prev = Data()
        for i in 1...count {
            prev = hmac(temp, prev + [UInt8(i)])
            out.append(prev)
        }
        return out
    }

    static func prologue(_ mailbox: String) -> Data { Data(protocolLabel.utf8) + [0] + Data(mailbox.utf8) }

    /// Код сверки при сопряжении: шесть цифр, одинаковые на Mac и телефоне.
    static func sas(_ handshakeHash: Data) -> String {
        let d = sha256(Data((protocolLabel + " sas").utf8) + handshakeHash)
        let n = d.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } % 1_000_000
        return String(format: "%06u", n)
    }

    /// JSON дополняется пробелами до кратного 256: по размеру не отличить короткие сообщения.
    static func pad(_ plaintext: Data) -> Data {
        plaintext + Data(repeating: 0x20, count: (256 - plaintext.count % 256) % 256)
    }
}

final class NoiseCipher {
    private(set) var key: SymmetricKey?
    private(set) var n: UInt64 = 0

    init(_ k: Data? = nil) { key = k.map { SymmetricKey(data: $0) } }

    private func nonce() throws -> AES.GCM.Nonce {
        guard n < UInt64.max else { throw NoiseError.nonceExhausted }
        return try AES.GCM.Nonce(data: Data(count: 4) + withUnsafeBytes(of: n.bigEndian) { Data($0) })
    }

    func encrypt(_ ad: Data, _ plaintext: Data) throws -> Data {
        guard let key else { return plaintext }
        let box = try AES.GCM.seal(plaintext, using: key, nonce: nonce(), authenticating: ad)
        n += 1
        return box.ciphertext + box.tag
    }

    func decrypt(_ ad: Data, _ ciphertext: Data) throws -> Data {
        guard let key else { return ciphertext }
        let c = Data(ciphertext)
        guard c.count >= NoiseCrypto.tagLength else { throw NoiseError.decryptFailed }
        let plain: Data
        do {
            let box = try AES.GCM.SealedBox(nonce: nonce(), ciphertext: c.prefix(c.count - NoiseCrypto.tagLength),
                                            tag: c.suffix(NoiseCrypto.tagLength))
            plain = try AES.GCM.open(box, using: key, authenticating: ad)
        } catch NoiseError.nonceExhausted {
            throw NoiseError.nonceExhausted
        } catch {
            throw NoiseError.decryptFailed
        }
        n += 1
        return plain
    }
}

private struct NoiseSymmetric {
    var h: Data
    var ck: Data
    var cipher = NoiseCipher()

    init(_ name: String) {
        let bytes = Data(name.utf8)
        h = bytes.count <= 32 ? bytes + Data(count: 32 - bytes.count) : NoiseCrypto.sha256(bytes)
        ck = h
    }

    mutating func mixHash(_ data: Data) { h = NoiseCrypto.sha256(h + data) }

    mutating func mixKey(_ ikm: Data) {
        let out = NoiseCrypto.hkdf(ck, ikm, 2)
        ck = out[0]
        cipher = NoiseCipher(out[1])
    }

    mutating func mixKeyAndHash(_ ikm: Data) {
        let out = NoiseCrypto.hkdf(ck, ikm, 3)
        ck = out[0]
        mixHash(out[1])
        cipher = NoiseCipher(out[2])
    }

    mutating func encryptAndHash(_ p: Data) throws -> Data {
        let c = try cipher.encrypt(h, p)
        mixHash(c)
        return c
    }

    mutating func decryptAndHash(_ c: Data) throws -> Data {
        let p = try cipher.decrypt(h, c)
        mixHash(c)
        return p
    }
}

/// Рукопожатие Noise. initiator это телефон, Mac всегда отвечает. e передают только тесты.
final class NoiseHandshake {
    enum Pattern: String {
        case ik = "IK", ikpsk1 = "IKpsk1"

        var messages: [[String]] {
            switch self {
            case .ik: [["e", "es", "s", "ss"], ["e", "ee", "se"]]
            case .ikpsk1: [["e", "es", "s", "ss", "psk"], ["e", "ee", "se"]]
            }
        }
    }

    let pattern: Pattern
    let initiator: Bool
    private let s: NoiseKey
    private var e: NoiseKey?
    private let psk: Data?
    private var symmetric: NoiseSymmetric
    private var step = 0
    /// Ключ собеседника: у Mac появляется после первого сообщения, по нему Mac узнает телефон.
    private(set) var remoteStatic: Data?
    private var remoteEphemeral: Data?

    init(pattern: Pattern, initiator: Bool, mailbox: String, s: NoiseKey, remoteStatic: Data? = nil,
         psk: Data? = nil, ephemeral: NoiseKey? = nil) throws {
        guard (pattern == .ikpsk1) == (psk != nil), psk.map({ $0.count == 32 }) ?? true else { throw NoiseError.pskRules }
        if initiator && remoteStatic == nil { throw NoiseError.missingRemoteStatic }
        self.pattern = pattern
        self.initiator = initiator
        self.s = s
        self.e = ephemeral
        self.psk = psk
        self.remoteStatic = remoteStatic
        symmetric = NoiseSymmetric("Noise_\(pattern.rawValue)_P256_AESGCM_SHA256")
        symmetric.mixHash(NoiseCrypto.prologue(mailbox))
        symmetric.mixHash(initiator ? remoteStatic! : s.publicKey)
    }

    var finished: Bool { step == 2 }
    var handshakeHash: Data { symmetric.h }

    private func tokens() throws -> [String] {
        guard step < 2 else { throw NoiseError.finished }
        return pattern.messages[step]
    }

    private func dh(_ token: String) throws -> Data {
        // es: e инициатора и s ответчика; se: s инициатора и e ответчика
        let pair: (Character, Character)
        switch token {
        case "ee": pair = ("e", "e")
        case "ss": pair = ("s", "s")
        case "es": pair = initiator ? ("e", "s") : ("s", "e")
        default: pair = initiator ? ("s", "e") : ("e", "s")
        }
        guard let mine = pair.0 == "e" ? e : s,
              let theirs = pair.1 == "e" ? remoteEphemeral : remoteStatic else { throw NoiseError.badPublicKey }
        return try mine.dh(theirs)
    }

    func write(_ payload: Data = Data()) throws -> Data {
        guard (step == 0) == initiator else { throw NoiseError.notOurTurn }
        var out = Data()
        for t in try tokens() {
            switch t {
            case "e":
                let key = e ?? SoftwareNoiseKey()
                e = key
                out += key.publicKey
                symmetric.mixHash(key.publicKey)
                if psk != nil { symmetric.mixKey(key.publicKey) }
            case "s":
                out += try symmetric.encryptAndHash(s.publicKey)
            case "psk":
                symmetric.mixKeyAndHash(psk!)
            default:
                symmetric.mixKey(try dh(t))
            }
        }
        out += try symmetric.encryptAndHash(payload)
        guard out.count <= NoiseCrypto.maxMessage else { throw NoiseError.messageTooLong }
        step += 1
        return out
    }

    func read(_ message: Data) throws -> Data {
        guard (step == 0) != initiator else { throw NoiseError.notOurTurn }
        guard message.count <= NoiseCrypto.maxMessage else { throw NoiseError.messageTooLong }
        var msg = Data(message)
        for t in try tokens() {
            switch t {
            case "e":
                guard msg.count >= NoiseP256.publicLength else { throw NoiseError.shortMessage }
                let re = Data(msg.prefix(NoiseP256.publicLength))
                msg = Data(msg.dropFirst(NoiseP256.publicLength))
                remoteEphemeral = re
                symmetric.mixHash(re)
                if psk != nil { symmetric.mixKey(re) }
            case "s":
                let n = NoiseP256.publicLength + (symmetric.cipher.key != nil ? NoiseCrypto.tagLength : 0)
                guard msg.count >= n else { throw NoiseError.shortMessage }
                remoteStatic = try symmetric.decryptAndHash(Data(msg.prefix(n)))
                msg = Data(msg.dropFirst(n))
            case "psk":
                symmetric.mixKeyAndHash(psk!)
            default:
                symmetric.mixKey(try dh(t))
            }
        }
        let payload = try symmetric.decryptAndHash(msg)
        step += 1
        return payload
    }

    /// Шифры канала для этой стороны: (send, recv).
    func split() throws -> (send: NoiseCipher, recv: NoiseCipher) {
        guard finished else { throw NoiseError.notFinished }
        let out = NoiseCrypto.hkdf(symmetric.ck, Data(), 2)
        let c1 = NoiseCipher(out[0]), c2 = NoiseCipher(out[1])
        return initiator ? (c1, c2) : (c2, c1)
    }
}
