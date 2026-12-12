import Foundation
import Security
import Testing
@testable import Agentmeister

// Push без содержимого через FCM: ключ сервисного аккаунта в PKCS#8, JWT RS256, токен OAuth и отправка.

private func der(_ tag: UInt8, _ body: Data) -> Data {
    var out = Data([tag])
    if body.count < 0x80 { out.append(UInt8(body.count)) } else {
        var n = body.count, bytes: [UInt8] = []
        while n > 0 { bytes.insert(UInt8(n & 0xff), at: 0); n >>= 8 }
        out.append(0x80 | UInt8(bytes.count))
        out.append(contentsOf: bytes)
    }
    return out + body
}

/// Новый ключ RSA и его PEM в PKCS#8, как в файле сервисного аккаунта Google.
private func testKey() throws -> (SecKey, String) {
    let attrs: [String: Any] = [kSecAttrKeyType as String: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits as String: 2048]
    let key = try #require(SecKeyCreateRandomKey(attrs as CFDictionary, nil))
    let pkcs1 = try #require(SecKeyCopyExternalRepresentation(key, nil)) as Data
    let alg = der(0x30, Data([0x06, 0x09, 0x2A, 0x86, 0x48, 0x86, 0xF7, 0x0D, 0x01, 0x01, 0x01, 0x05, 0x00]))
    let pkcs8 = der(0x30, Data([0x02, 0x01, 0x00]) + alg + der(0x04, pkcs1))
    let pem = "-----BEGIN PRIVATE KEY-----\n" + pkcs8.base64EncodedString(options: .lineLength64Characters)
        .replacingOccurrences(of: "\r\n", with: "\n") + "\n-----END PRIVATE KEY-----\n"
    return (key, pem)
}

@Test func remotePushSignsAJWTWithTheServiceAccountKey() throws {
    let (key, pem) = try testKey()
    let acc = RemotePush.Account(project_id: "agentmeister", client_email: "push@agentmeister.iam.gserviceaccount.com",
                                 private_key: pem, token_uri: "https://oauth2.googleapis.com/token")
    let jwt = try #require(RemotePush.jwt(acc, now: Date(timeIntervalSince1970: 1_765_500_000)))
    let parts = jwt.split(separator: ".").map(String.init)
    #expect(parts.count == 3)
    let claims = try JSONSerialization.jsonObject(with: try #require(Data(b64u: parts[1]))) as! [String: Any]
    #expect(claims["iss"] as? String == acc.client_email && claims["exp"] as? Int == 1_765_503_600)
    #expect(claims["scope"] as? String == "https://www.googleapis.com/auth/firebase.messaging")
    let pub = try #require(SecKeyCopyPublicKey(key))
    #expect(SecKeyVerifySignature(pub, .rsaSignatureMessagePKCS1v15SHA256, Data((parts[0] + "." + parts[1]).utf8) as CFData,
                                  try #require(Data(b64u: parts[2])) as CFData, nil))
    #expect(RemotePush.privateKey(pem: "-----BEGIN PRIVATE KEY-----\nAAAA\n-----END PRIVATE KEY-----") == nil)
}

@MainActor
@Test func remotePushSendsOnlyTheKindAndRespectsTheQuietTime() async throws {
    let (_, pem) = try testKey()
    let push = RemotePush()
    push.account = { RemotePush.Account(project_id: "agentmeister", client_email: "push@x.iam.gserviceaccount.com",
                                        private_key: pem, token_uri: "https://oauth2.googleapis.com/token") }
    var t = Date(timeIntervalSince1970: 1_765_500_000)
    push.now = { t }
    var requests: [URLRequest] = []
    push.post = { req in
        requests.append(req)
        if req.url?.host == "oauth2.googleapis.com" { return (Data(#"{"access_token":"ya29.x","expires_in":3600}"#.utf8), 200) }
        return (Data("{}".utf8), 200)
    }
    let phones = [RemoteStore.Phone(id: "p1", pub: "", token_sha256: "", fcm: "fcm-token-1"),
                  RemoteStore.Phone(id: "p2", pub: "", token_sha256: "")]
    #expect(await push.notify("approval", phones: phones) == ["p1"])
    let send = try #require(requests.last)
    #expect(send.url?.absoluteString == "https://fcm.googleapis.com/v1/projects/agentmeister/messages:send")
    #expect(send.value(forHTTPHeaderField: "Authorization") == "Bearer ya29.x")
    let body = try JSONSerialization.jsonObject(with: try #require(send.httpBody)) as! [String: Any]
    let message = body["message"] as! [String: Any]
    #expect(message["data"] as? [String: String] == ["kind": "approval"])
    #expect(message["notification"] == nil)  // ни названия, ни текста: только вид события

    #expect(await push.notify("approval", phones: phones).isEmpty)  // минута тишины
    #expect(await push.notify("done", phones: phones) == ["p1"])
    #expect(requests.filter { $0.url?.host == "oauth2.googleapis.com" }.count == 1)  // токен OAuth живет час
    #expect(await push.notify("secret-title", phones: phones).isEmpty)
    t = t.addingTimeInterval(61)
    #expect(await push.notify("approval", phones: phones) == ["p1"])
}

@MainActor
@Test func remotePushIsOffWithoutAKey() async {
    let push = RemotePush()
    push.account = { nil }
    push.post = { _ in Issue.record("no network without a key"); return nil }
    #expect(!push.configured)
    #expect(await push.notify("approval", phones: [RemoteStore.Phone(id: "p1", pub: "", token_sha256: "", fcm: "x")]).isEmpty)
}
