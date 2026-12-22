import CryptoKit
import Foundation

// Хранилище удаленного доступа с телефона, общее с libexec/agentmeister/lib/remote.py: папка
// ~/.config/agentmeister/remote (права 700), сессиям в песочнице proxy закрыта целиком.

extension Data {
    /// base64url без "=", как в remote/PROTOCOL.md.
    var b64u: String {
        base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    init?(b64u: String) {
        guard b64u.range(of: "^[A-Za-z0-9_-]*$", options: .regularExpression) != nil else { return nil }
        var s = b64u.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        self.init(base64Encoded: s)
    }

    static func random(_ count: Int) -> Data {
        var g = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: 0...255, using: &g) })
    }

    var hex: String { map { String(format: "%02x", $0) }.joined() }
}

enum RemoteStore {
    /// Подмена папки для тестов.
    nonisolated(unsafe) static var overrideDir: String?

    static var dir: String { overrideDir ?? (AppDirs.config as NSString).appendingPathComponent("remote") }
    static func path(_ name: String) -> String { (dir as NSString).appendingPathComponent(name) }

    struct Relay: Codable, Equatable {
        var url: String?
        var page: String?
        var mailbox: String?
        var enabled: Bool?
        /// Адрес ретранслятора, для которого сохранены admin-token или access-key (remote.py set_token).
        /// Без него (настройки до привязки) ключ считается выданным текущему адресу.
        var key_for: String?

        /// Токен администратора и ключ доступа можно отдать этому ретранслятору: другому адресу они не уходят.
        var keyMatches: Bool { key_for == nil || key_for == url }

        /// Все, без чего к ретранслятору не подключиться.
        var ready: Bool { enabled == true && url != nil && page != nil && mailbox != nil }
    }

    struct Phone: Codable, Equatable, Identifiable {
        var id: String
        var name: String?
        var device: String?
        /// Постоянный ключ телефона, base64url 65 байт.
        var pub: String
        /// SHA-256 его токена ретранслятора, hex. Сам токен только на телефоне.
        var token_sha256: String
        var added: Double?
        /// Токен FCM телефона для push (RemotePush). Присылает сам телефон по каналу.
        var fcm: String?
        /// Ключ push телефона, base64url 32 байт: им шифруется текст push (RemotePushEvent). Без него push без текста.
        var pushKey: String?
        /// Новый ключ, который телефон прислал по каналу (`rekey`). Mac принимает оба, пока телефон не войдет новым:
        /// тогда он становится [pub]. Сбой посередине смены не оставит телефон без связи.
        var next: String?
        /// Ключ уведомлений другого Mac (запрос `alerts`): канал с ним только слушает события, запросов не принимает.
        var alertPub: String?
        /// "mac" у другого Mac: он называет себя так в `hello`. По имени компьютера его от телефона не отличить.
        var kind: String?
        /// Приложение на этом устройстве, с его слов в `hello`. Пустая запись: вошло и версию не назвало, приложение
        /// старое. nil: с тех пор, как Mac это спрашивает, устройство не входило.
        var app: App?
        /// Что устройству разрешено (RemoteAccess), nil все.
        var access: String?
        /// Когда устройство последний раз было на связи.
        var seen: Double?

        var allowed: RemoteAccess { RemoteAccess(stored: access) }
    }

    struct App: Codable, Equatable {
        /// android, ios или mac.
        var platform: String?
        var version: String?
        var build: Int?

        init(platform: String? = nil, version: String? = nil, build: Int? = nil) {
            (self.platform, self.version, self.build) = (platform, version, build)
        }

        init(wire raw: Any?) {
            guard let o = raw as? [String: Any], let platform = o["platform"] as? String, ["android", "ios", "mac"].contains(platform),
                  let version = o["version"] as? String, version.range(of: "^[0-9A-Za-z.+-]{1,32}$", options: .regularExpression) != nil else { return }
            (self.platform, self.version) = (platform, version)
            build = (o["build"] as? NSNumber).flatMap { Int(exactly: $0.doubleValue) }
        }

        /// Этот Mac, когда он сам управляет другим.
        static let current = App(platform: "mac", version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
                                 build: (Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String).flatMap(Int.init))

        var json: [String: Any] {
            var out: [String: Any] = [:]
            if let platform { out["platform"] = platform }
            if let version { out["version"] = version }
            if let build { out["build"] = build }
            return out
        }
    }

    private struct PhonesFile: Codable { var phones: [Phone] }
    private struct MacKeyFile: Codable { var kind: String; var data: String }

    static func relay() -> Relay? {
        guard let data = FileManager.default.contents(atPath: path("relay.json")) else { return nil }
        return try? JSONDecoder().decode(Relay.self, from: data)
    }

    private struct Box: Decodable { var mailbox: String; var secret: String }

    /// Секрет ящика для открытого ретранслятора (relay.py --open): им Mac входит без токена администратора. На каждом
    /// ретрансляторе он свой (mailboxes.json): чужому адресу секрет прежнего не уходит. mailbox-secret остался у тех, кто
    /// адрес с тех пор не менял.
    static func claimSecret(for relay: Relay?, dir: String = RemoteStore.dir) -> String? {
        func path(_ name: String) -> String { (dir as NSString).appendingPathComponent(name) }
        if let data = FileManager.default.contents(atPath: path("mailboxes.json")) {
            guard let url = relay?.url, let box = (try? JSONDecoder().decode([String: Box].self, from: data))?[url],
                  box.mailbox == relay?.mailbox, box.secret.count == 43 else { return nil }
            return box.secret
        }
        guard let data = FileManager.default.contents(atPath: path("mailbox-secret")),
              let s = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              s.count == 43 else { return nil }
        return s
    }

    /// Ключ доступа к чужому ретранслятору, его выдает хозяин ретранслятора.
    static func accessKey() -> String? {
        guard let data = FileManager.default.contents(atPath: path("access-key")),
              let key = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return nil }
        return key
    }

    static func adminToken() -> String? {
        guard let data = FileManager.default.contents(atPath: path("admin-token")),
              let token = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !token.isEmpty else { return nil }
        return token
    }

    static func phones() -> [Phone] {
        guard let data = FileManager.default.contents(atPath: path("phones.json")),
              let file = try? JSONDecoder().decode(PhonesFile.self, from: data) else { return [] }
        return file.phones
    }

    static func savePhones(_ phones: [Phone]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try write("phones.json", encoder.encode(PhonesFile(phones: phones)))
    }

    /// Время изменения файла: по нему мост замечает правки из agentmeister remote.
    static func modified(_ name: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path(name)))?[.modificationDate] as? Date
    }

    /// Атомарная запись с правами 600 в папке с правами 700.
    static func write(_ name: String, _ data: Data, dir: String = RemoteStore.dir) throws {
        let fm = FileManager.default
        func path(_ name: String) -> String { (dir as NSString).appendingPathComponent(name) }
        try fm.createDirectory(atPath: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir)
        let tmp = path(".\(name).\(getpid()).tmp")
        guard fm.createFile(atPath: tmp, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if rename(tmp, path(name)) != 0 {
            try? fm.removeItem(atPath: tmp)
            throw CocoaError(.fileWriteUnknown)
        }
    }

    enum KeyError: Error { case unreadable }

    /// Постоянный ключ Mac: в Secure Enclave, если он есть, иначе программный. Ключ из Secure Enclave на другом
    /// Mac не открыть: тогда ошибка, и телефоны нужно сопрячь заново после сброса ключа.
    static func macKey() throws -> (key: NoiseKey, kind: String) {
        if let data = FileManager.default.contents(atPath: path("mac-key")) {
            guard let file = try? JSONDecoder().decode(MacKeyFile.self, from: data), let raw = Data(b64u: file.data)
            else { throw KeyError.unreadable }
            switch file.kind {
            case "enclave": return (EnclaveNoiseKey(key: try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: raw)), "enclave")
            case "software": return (SoftwareNoiseKey(try P256.KeyAgreement.PrivateKey(rawRepresentation: raw)), "software")
            default: throw KeyError.unreadable
            }
        }
        let made: (NoiseKey, String, Data)
        if SecureEnclave.isAvailable, let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey() {
            made = (EnclaveNoiseKey(key: key), "enclave", key.dataRepresentation)
        } else {
            let key = P256.KeyAgreement.PrivateKey()
            made = (SoftwareNoiseKey(key), "software", key.rawRepresentation)
        }
        try write("mac-key", JSONEncoder().encode(MacKeyFile(kind: made.1, data: made.2.b64u)))
        return (made.0, made.1)
    }
}
