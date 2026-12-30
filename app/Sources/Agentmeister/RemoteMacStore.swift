import CryptoKit
import Foundation
import LocalAuthentication

/// Другой Mac, с которым этот сопряжен: все, что нужно для обычного сеанса. Лежит в macs.json в папке удаленного
/// доступа, сессиям в песочнице proxy она закрыта.
struct RemoteMac: Codable, Equatable, Identifiable, CustomStringConvertible {
    /// Свой ключ для этого Mac: ссылка на ключ в Secure Enclave, работает только на этом компьютере.
    struct StoredKey: Codable, Equatable {
        var kind: String
        var data: String
    }

    var name: String
    var relay: String
    var mailbox: String
    /// Открытый ключ того Mac, base64url 65 байт.
    var macKey: String
    /// Постоянный токен ретранслятора. В журнал и на экран не попадает.
    var token: String
    /// Под каким id тот Mac знает этот.
    var phoneId: String
    var pairedAt: Double
    var key: StoredKey
    /// Ключ только для уведомлений, без Touch ID (RemoteMacAlerts). nil: тот Mac его еще не получил.
    var alertKey: StoredKey?
    /// Уведомления с того Mac, nil включены.
    var alerts: Bool?

    var alertsOn: Bool { alerts != false }
    var id: String { mailbox }
    var description: String { "RemoteMac(\(name), \(relay), \(phoneId))" }
}

struct RemoteMacStore {
    private struct File: Codable { var macs: [RemoteMac] }
    static let fileName = "macs.json"
    var dir: String = RemoteStore.dir

    /// Пусто, если файла нет. Испорченный файл это ошибка, а не пустой список: иначе следующая запись стерла бы его.
    func load() throws -> [RemoteMac] {
        let path = (dir as NSString).appendingPathComponent(Self.fileName)
        guard FileManager.default.fileExists(atPath: path) else { return [] }
        return try JSONDecoder().decode(File.self, from: Data(contentsOf: URL(fileURLWithPath: path))).macs
    }

    private func save(_ macs: [RemoteMac]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try RemoteStore.write(Self.fileName, encoder.encode(File(macs: macs)), dir: dir)
    }

    /// Новое сопряжение с тем же Mac заменяет прежнюю запись на ее месте. Имя и выключенные уведомления выбирал человек:
    /// новый phoneId их не сбрасывает.
    func put(_ mac: RemoteMac) throws {
        var macs = try load()
        if let i = macs.firstIndex(where: { $0.id == mac.id }) {
            var mac = mac
            if macs[i].phoneId != mac.phoneId { (mac.name, mac.alerts) = (macs[i].name, macs[i].alerts) }
            macs[i] = mac
        } else {
            macs.append(mac)
        }
        try save(macs)
    }

    /// Стереть запись вместе с ключом. Тот Mac узнает об этом из unpair (RemoteMacMode.disconnect).
    func forget(_ id: String) throws { try save(load().filter { $0.id != id }) }
}

/// Ключи этого Mac для управления другими.
@MainActor
protocol RemoteMacKeys: AnyObject {
    /// Попросить Touch ID или пароль. Уже открыто, ничего не спрашивает. Отмена, RemoteMacError.locked.
    func unlock() async throws
    /// Забыть проверку: следующий unlock спросит снова.
    func lock()
    func create() throws -> (key: NoiseKey, stored: RemoteMac.StoredKey)
    /// Ключ уведомлений: открывается без человека, в том числе на заблокированном экране.
    func createAlert() throws -> (key: NoiseKey, stored: RemoteMac.StoredKey)
    /// Ключ из записи. Не открывается на этом Mac, RemoteMacError.keyLost.
    func open(_ stored: RemoteMac.StoredKey) throws -> NoiseKey
}

/// Ключи в Secure Enclave, которые работают только после Touch ID или пароля. На этом Mac идут агенты, и вкладки
/// напрямую и Antigravity видят папку удаленного доступа. Одного файла с записью им не хватит: без человека ключ не
/// сработает. Поэтому программного ключа взамен здесь нет, в отличие от принимающей стороны.
/// Проверка живет, пока жив контекст: обрыв связи ее не сбрасывает, сбрасывает lock().
@MainActor
final class EnclaveMacKeys: RemoteMacKeys {
    private let reason: () -> String
    private var context: LAContext?
    private var asking: (context: LAContext, task: Task<Void, Error>)?

    init(reason: @escaping () -> String) { self.reason = reason }

    private static func access() throws -> SecAccessControl {
        guard SecureEnclave.isAvailable,
              let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                                                           [.privateKeyUsage, .userPresence], nil)
        else { throw RemoteMacError.keyLost }
        return access
    }

    func unlock() async throws {
        if context != nil { return }
        // второй вызов ждет того же окна, а не открывает свое
        if let asking { return try await asking.task.value }
        let access = try Self.access(), fresh = LAContext(), text = reason()
        let task = Task { @MainActor in
            do {
                _ = try await fresh.evaluateAccessControl(access, operation: .useKeyKeyExchange, localizedReason: text)
            } catch {
                throw RemoteMacError.locked
            }
        }
        asking = (fresh, task)
        defer { if asking?.context === fresh { asking = nil } }
        try await task.value
        // пока окно было открыто, позвали lock(): эта проверка уже не считается
        guard asking?.context === fresh else { throw RemoteMacError.locked }
        context = fresh
    }

    func lock() {
        context?.invalidate()
        context = nil
        asking?.context.invalidate()
        asking = nil
    }

    func create() throws -> (key: NoiseKey, stored: RemoteMac.StoredKey) {
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: Self.access(), authenticationContext: context)
        return (EnclaveNoiseKey(key: key), .init(kind: "enclave", data: key.dataRepresentation.b64u))
    }

    /// Тот Mac по этому ключу только шлет события, поэтому проверка человека ему не нужна.
    func createAlert() throws -> (key: NoiseKey, stored: RemoteMac.StoredKey) {
        guard SecureEnclave.isAvailable,
              let access = SecAccessControlCreateWithFlags(nil, kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, .privateKeyUsage, nil)
        else { throw RemoteMacError.keyLost }
        let key = try SecureEnclave.P256.KeyAgreement.PrivateKey(accessControl: access)
        return (EnclaveNoiseKey(key: key), .init(kind: Self.alertKind, data: key.dataRepresentation.b64u))
    }

    private static let alertKind = "enclave-alert"

    func open(_ stored: RemoteMac.StoredKey) throws -> NoiseKey {
        if stored.kind == Self.alertKind {
            guard let raw = Data(b64u: stored.data), let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: raw)
            else { throw RemoteMacError.keyLost }
            return EnclaveNoiseKey(key: key)
        }
        guard stored.kind == "enclave", let raw = Data(b64u: stored.data),
              let key = try? SecureEnclave.P256.KeyAgreement.PrivateKey(dataRepresentation: raw, authenticationContext: context)
        else { throw RemoteMacError.keyLost }
        return EnclaveNoiseKey(key: key)
    }
}
