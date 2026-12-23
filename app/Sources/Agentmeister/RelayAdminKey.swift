import AppKit
import CryptoKit
import Foundation
import LocalAuthentication

/// Ключ администратора ретранслятора под Touch ID. Раньше Mac каждый день входил им же, и кто прочел бы папку удаленного
/// доступа, мог выдавать и отзывать чужие ключи. Теперь для входа есть отдельный ключ без прав управления, а этот лежит
/// зашифрованным: открыть его может только Secure Enclave этого Mac после Touch ID или пароля.
@MainActor
final class RelayAdminKey: ObservableObject {
    static let shared = RelayAdminKey()
    nonisolated static let fileName = "admin-sealed.json"

    struct Sealed: Codable, Equatable {
        /// Ретранслятор, для которого этот ключ. Другому он не уходит.
        var relay: String
        /// Ссылка на ключ в Secure Enclave и одноразовый ключ, с которым договорились о шифре.
        var key: String
        var ephemeral: String
        var box: String
    }

    /// Открытый ключ вместе с ретранслятором, для которого его открыли: Mac могли перевести на другой, пока раздел на экране.
    struct Opened: Equatable {
        let relay: String, token: String

        func token(for relay: String) -> String? { relay == self.relay ? token : nil }
        /// Что уходит в remote keys --admin-stdin: ключ и адрес, которому он предназначен. Адрес команда сверяет сама.
        var input: String { token + "\n" + relay + "\n" }
    }

    /// Живет, пока открыт раздел ключей, и не дольше блокировки экрана.
    @Published private(set) var opened: Opened?
    func token(for relay: String) -> String? { opened?.token(for: relay) }
    static var available: Bool { SecureEnclave.isAvailable }

    private init() {
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsLocked"), object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.lock() }
        }
    }

    func lock() { opened = nil }

    // MARK: шифр

    nonisolated private static func cipher(_ secret: SharedSecret, relay: String) -> SymmetricKey {
        secret.hkdfDerivedSymmetricKey(using: SHA256.self, salt: Data(), sharedInfo: Data("agentmeister-relay-admin/1\0\(relay)".utf8), outputByteCount: 32)
    }

    /// Зашифровать может кто угодно, для этого хватает открытой половины.
    nonisolated static func seal(_ token: String, relay: String, key: Data, to pub: P256.KeyAgreement.PublicKey) throws -> Sealed {
        let once = P256.KeyAgreement.PrivateKey()
        let box = try AES.GCM.seal(Data(token.utf8), using: cipher(once.sharedSecretFromKeyAgreement(with: pub), relay: relay))
        guard let combined = box.combined else { throw NoiseError.decryptFailed }
        return Sealed(relay: relay, key: key.b64u, ephemeral: once.publicKey.x963Representation.b64u, box: combined.b64u)
    }

    nonisolated static func open(_ s: Sealed, agree: (P256.KeyAgreement.PublicKey) throws -> SharedSecret) throws -> String {
        guard let raw = Data(b64u: s.ephemeral), let box = Data(b64u: s.box) else { throw NoiseError.decryptFailed }
        let secret = try agree(P256.KeyAgreement.PublicKey(x963Representation: raw))
        return String(decoding: try AES.GCM.open(AES.GCM.SealedBox(combined: box), using: cipher(secret, relay: s.relay)), as: UTF8.self)
    }

    // MARK: Secure Enclave

    private static func access() throws -> SecAccessControl {
        guard available, let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [.privateKeyUsage, .userPresence], nil)
        else { throw RemoteMacError.keyLost }
        return access
    }

    private static func ask(_ s: Sealed, _ reason: String) async throws -> String {
        let context = LAContext()
        do {
            _ = try await context.evaluateAccessControl(access(), operation: .useKeyKeyExchange, localizedReason: reason)
        } catch {
            throw RemoteMacError.locked
        }
        defer { context.invalidate() }
        guard let raw = Data(b64u: s.key) else { throw RemoteMacError.keyLost }
        do {
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: raw, authenticationContext: context)
            return try open(s) { try key.sharedSecretFromKeyAgreement(with: $0) }
        } catch {
            throw RemoteMacError.keyLost
        }
    }

    // MARK: файлы

    /// В главном файле ключ ретранслятора, к которому Mac подключен. Ключ другого, который там лежал, уходит в свой файл:
    /// зашифрованная копия единственная, и затертую не вернуть.
    nonisolated static func sideName(_ relay: String) -> String {
        "admin-sealed-" + Data(SHA256.hash(data: Data(relay.utf8))).hex.prefix(16) + ".json"
    }

    nonisolated static func saved(relay: String, dir: String = RemoteStore.dir) -> Sealed? {
        [fileName, sideName(relay)].lazy.compactMap { read($0, dir)?.sealed }.first { $0.relay == relay }
    }

    nonisolated private static func read(_ name: String, _ dir: String) -> (data: Data, sealed: Sealed)? {
        guard let data = FileManager.default.contents(atPath: (dir as NSString).appendingPathComponent(name)),
              let s = try? JSONDecoder().decode(Sealed.self, from: data) else { return nil }
        return (data, s)
    }

    /// Положить ключ в главный файл. Возвращает, как сделать все как было, если вход отдельным ключом не вышел.
    nonisolated static func store(_ s: Sealed, dir: String = RemoteStore.dir) throws -> () -> Void {
        let before = read(fileName, dir)
        if let before, before.sealed.relay != s.relay { try RemoteStore.write(sideName(before.sealed.relay), before.data, dir: dir) }
        try RemoteStore.write(fileName, JSONEncoder().encode(s), dir: dir)
        return {
            if let before { try? RemoteStore.write(fileName, before.data, dir: dir) }
            else { try? FileManager.default.removeItem(atPath: (dir as NSString).appendingPathComponent(fileName)) }
        }
    }

    /// Открыть ключ, чтобы посмотреть и поменять ключи ретранслятора. Текст ошибки или nil, при отмене пустой.
    func unlock(relay: String, _ l: L) async -> String? {
        if token(for: relay) != nil { return nil }
        guard let s = Self.saved(relay: relay) else { return Self.lost(l) }
        do {
            opened = Opened(relay: relay, token: try await Self.ask(s, l.t("открыть ключ администратора ретранслятора", "open the relay's admin key")))
            return nil
        } catch {
            return error as? RemoteMacError == .locked ? "" : Self.lost(l)
        }
    }

    private static func lost(_ l: L) -> String {
        l.t("Ключ администратора на этом Mac не открывается. Вставь его заново в строке \"Ключ ретранслятора\".",
            "The admin key doesn't open on this Mac. Paste it again in the Relay key row.")
    }

    // MARK: переход

    /// Убрать ключ администратора под Touch ID и входить отдельным ключом. Прежний файл стирается, только когда копия
    /// проверена, а если ретранслятор новый ключ не принял, все возвращается как было. Текст ошибки или nil.
    func protect(relay: String, _ l: L) async -> String? {
        guard let admin = RemoteStore.adminToken() else { return Self.lost(l) }
        let bridge = RemoteBridge.shared
        guard bridge.status == .online else { return l.t("Нет связи с ретранслятором, попробуй позже.", "The relay is offline, try later.") }
        let undo: () -> Void
        do {
            let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: Self.access())
            let s = try Self.seal(admin, relay: relay, key: key.dataRepresentation, to: key.publicKey)
            guard try await Self.ask(s, l.t("убрать ключ администратора под Touch ID", "put the admin key under Touch ID")) == admin else { throw RemoteMacError.keyLost }
            undo = try Self.store(s)
        } catch {
            return error as? RemoteMacError == .locked ? "" : l.t("Secure Enclave этого Mac ключ не принял, ничего не изменилось.", "This Mac's Secure Enclave didn't take the key, nothing has changed.")
        }
        func run(_ args: [String], _ input: String = "") async -> (ok: Bool, text: String) {
            await Task.detached(priority: .userInitiated) { Backend.runWithInput(["remote"] + args, input: input) }.value
        }
        let issued = await run(["login-key"])
        guard issued.ok, let id = issued.text.split(separator: "\n").last.map(String.init) else {
            undo()
            return issued.text.isEmpty ? l.t("Не получилось", "It didn't work") : issued.text
        }
        bridge.poll()
        let end = Date().addingTimeInterval(30)
        while Date() < end {
            if bridge.status == .online, !bridge.managesKeys { return nil }
            try? await Task.sleep(for: .milliseconds(200))
        }
        // новый ключ связи не дал: вернуть вход ключом администратора, чтобы телефоны не остались без этого Mac
        let back = await run(["token"], admin)
        if back.ok { undo() }
        bridge.poll()
        _ = await run(["keys", "revoke", id])
        return l.t("Ретранслятор не пустил этот Mac с отдельным ключом, вход прежний.", "The relay didn't let this Mac in with a separate key, it logs in as before.")
    }
}
