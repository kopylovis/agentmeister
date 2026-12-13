import Foundation
import Security

/// Push на телефон через Firebase Cloud Messaging (remote/PROTOCOL.md, раздел «Push»). Открыто идет только вид
/// события: approval (ждет разрешения), waiting (агент ждет ответа), done (агент закончил). Вкладка, заголовок и
/// команда лежат в box, зашифрованном ключом push телефона (RemotePushEvent). Google видит время и вид.
///
/// Ключ сервисного аккаунта Firebase лежит в ~/.config/agentmeister/remote/fcm.json (agentmeister remote push
/// <файл>): сессиям в песочнице proxy папка закрыта. Без ключа push выключен, остальное работает.
@MainActor
final class RemotePush {
    struct Account: Decodable, Equatable {
        let project_id: String
        let client_email: String
        let private_key: String
        let token_uri: String
    }

    static let kinds: Set<String> = ["approval", "waiting", "done"]
    /// Не чаще одного push одного вида на телефон за это время.
    static let quiet: TimeInterval = 60

    var account: () -> Account? = {
        guard let data = FileManager.default.contents(atPath: RemoteStore.path("fcm.json")) else { return nil }
        return try? JSONDecoder().decode(Account.self, from: data)
    }
    var now: () -> Date = Date.init
    /// Отправка запроса. В тестах подделка.
    var post: (URLRequest) async -> (Data, Int)? = { req in
        guard let (data, resp) = try? await URLSession(configuration: .ephemeral).data(for: req) else { return nil }
        return (data, (resp as? HTTPURLResponse)?.statusCode ?? 0)
    }

    private var access: (token: String, until: Date, account: Account)?
    private var last: [String: Date] = [:]
    private(set) var lastError: String?

    var configured: Bool { account() != nil }

    /// Только вид события, без текста.
    @discardableResult
    func notify(_ kind: String, phones: [RemoteStore.Phone]) async -> [String] {
        await notify(RemotePushEvent(kind: kind), phones: phones)
    }

    /// Отправить событие телефонам с токеном FCM: с зашифрованным текстом тем, у кого есть ключ push. Возвращает,
    /// кому ушло (для тестов).
    @discardableResult
    func notify(_ event: RemotePushEvent, phones: [RemoteStore.Phone]) async -> [String] {
        let kind = event.kind
        guard Self.kinds.contains(kind), let acc = account() else { return [] }
        let t = now()
        let targets = phones.filter { p in
            guard let tok = p.fcm, !tok.isEmpty else { return false }
            return last["\(p.id)/\(event.quietKey)"].map { t.timeIntervalSince($0) >= Self.quiet } ?? true
        }
        guard !targets.isEmpty, let bearer = await token(acc) else { return [] }
        var sent: [String] = []
        for p in targets {
            last["\(p.id)/\(event.quietKey)"] = t
            var data: [String: Any] = ["kind": kind]
            var android: [String: Any] = ["priority": "high", "ttl": "600s"]
            if let box = event.sealed(key: p.pushKey) { data["box"] = box } else { android["collapse_key"] = kind }
            let body: [String: Any] = ["message": ["token": p.fcm!, "data": data, "android": android]]
            guard let url = URL(string: "https://fcm.googleapis.com/v1/projects/\(acc.project_id)/messages:send"),
                  let json = try? JSONSerialization.data(withJSONObject: body) else { continue }
            var req = URLRequest(url: url)
            req.httpMethod = "POST"
            req.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = json
            if let (_, code) = await post(req), code == 200 { sent.append(p.id) } else { lastError = "fcm send failed" }
        }
        return sent
    }

    /// Токен доступа OAuth по ключу сервисного аккаунта (JWT RS256), живет час.
    private func token(_ acc: Account) async -> String? {
        if let a = access, a.account == acc, a.until > now().addingTimeInterval(60) { return a.token }
        guard let jwt = Self.jwt(acc, now: now()), let url = URL(string: acc.token_uri), url.scheme == "https" else {
            lastError = "bad service account key"
            return nil
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Ajwt-bearer&assertion=\(jwt)".utf8)
        guard let (data, code) = await post(req), code == 200,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let tok = o["access_token"] as? String
        else {
            lastError = "oauth token failed"
            return nil
        }
        let ttl = (o["expires_in"] as? NSNumber)?.doubleValue ?? 3600
        access = (tok, now().addingTimeInterval(ttl), acc)
        return tok
    }

    nonisolated static func jwt(_ acc: Account, now: Date) -> String? {
        let iat = Int(now.timeIntervalSince1970)
        let header = ["alg": "RS256", "typ": "JWT"]
        let claims: [String: Any] = ["iss": acc.client_email, "scope": "https://www.googleapis.com/auth/firebase.messaging",
                                     "aud": acc.token_uri, "iat": iat, "exp": iat + 3600]
        guard let h = try? JSONSerialization.data(withJSONObject: header, options: [.sortedKeys]),
              let c = try? JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys]),
              let key = privateKey(pem: acc.private_key) else { return nil }
        let input = h.b64u + "." + c.b64u
        var error: Unmanaged<CFError>?
        guard let sig = SecKeyCreateSignature(key, .rsaSignatureMessagePKCS1v15SHA256, Data(input.utf8) as CFData, &error) else {
            return nil
        }
        return input + "." + (sig as Data).b64u
    }

    /// RSA из PEM в PKCS#8 (как в ключе сервисного аккаунта Google): Security хочет PKCS#1 внутри.
    nonisolated static func privateKey(pem: String) -> SecKey? {
        let body = pem.components(separatedBy: "\n").filter { !$0.hasPrefix("-----") }.joined()
        guard let der = Data(base64Encoded: body) else { return nil }
        let pkcs1 = pkcs1(fromPKCS8: der) ?? der
        let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeyClass as String: kSecAttrKeyClassPrivate]
        return SecKeyCreateWithData(pkcs1 as CFData, attrs as CFDictionary, nil)
    }

    /// PrivateKeyInfo ::= SEQUENCE { INTEGER, SEQUENCE { OID, NULL }, OCTET STRING { RSAPrivateKey } }.
    nonisolated static func pkcs1(fromPKCS8 der: Data) -> Data? {
        var i = der.startIndex
        func length() -> Int? {
            guard i < der.endIndex else { return nil }
            let first = der[i]; i += 1
            if first < 0x80 { return Int(first) }
            let n = Int(first & 0x7f)
            guard n <= 4, i + n <= der.endIndex else { return nil }
            var len = 0
            for _ in 0..<n { len = len << 8 | Int(der[i]); i += 1 }
            return len
        }
        func expect(_ tag: UInt8) -> Int? {
            guard i < der.endIndex, der[i] == tag else { return nil }
            i += 1
            return length()
        }
        guard expect(0x30) != nil, let vlen = expect(0x02) else { return nil }
        i += vlen
        guard let alen = expect(0x30) else { return nil }
        i += alen
        guard let olen = expect(0x04), i + olen <= der.endIndex else { return nil }
        return Data(der[i..<(i + olen)])
    }
}
