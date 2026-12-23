import CryptoKit
import Foundation
import Testing
@testable import Agentmeister

@MainActor
@Test func macLogsInWithOneCredential() {
    #expect(RemoteBridge.auth(admin: "t", claim: "c", key: "k") == ["admin": "t", "claim": "c"])
    #expect(RemoteBridge.auth(admin: "t", claim: nil, key: nil) == ["admin": "t"])
    #expect(RemoteBridge.auth(admin: nil, claim: "c", key: "amr_k") == ["claim": "c", "key": "amr_k"])
    #expect(RemoteBridge.auth(admin: nil, claim: "c", key: nil) == ["claim": "c"])
    #expect(RemoteBridge.auth(admin: nil, claim: nil, key: "amr_k") == nil)
}

@MainActor
@Test func relayKeysStayWithTheRelayTheyWereIssuedFor() {
    let own = RemoteStore.Relay(url: "https://a.example", page: "https://p.example", mailbox: "m", enabled: true, key_for: "https://a.example")
    var moved = own
    moved.url = "https://b.example"
    var legacy = own
    legacy.key_for = nil
    #expect(RemoteBridge.login(own, admin: "t", claim: "c", key: nil) == ["admin": "t", "claim": "c"])
    #expect(RemoteBridge.login(moved, admin: "t", claim: "c", key: nil) == ["claim": "c"])
    #expect(RemoteBridge.login(moved, admin: nil, claim: "c", key: "amr_k") == ["claim": "c"])
    #expect(RemoteBridge.login(legacy, admin: nil, claim: "c", key: "amr_k") == ["claim": "c", "key": "amr_k"])
}

/// Секрет ящика уходит только своему ретранслятору.
@Test func mailboxSecretBelongsToOneRelay() throws {
    let dir = NSTemporaryDirectory() + "remote-boxes-" + UUID().uuidString
    defer { try? FileManager.default.removeItem(atPath: dir) }
    func relay(_ url: String, _ mailbox: String) -> RemoteStore.Relay { RemoteStore.Relay(url: url, mailbox: mailbox) }
    let old = String(repeating: "a", count: 43), new = String(repeating: "b", count: 43)
    #expect(RemoteStore.claimSecret(for: relay("https://a.example", "m1"), dir: dir) == nil)
    // настройки до mailboxes.json
    try RemoteStore.write("mailbox-secret", Data((old + "\n").utf8), dir: dir)
    #expect(RemoteStore.claimSecret(for: relay("https://a.example", "m1"), dir: dir) == old)
    let boxes = ["https://a.example": ["mailbox": "m1", "secret": old], "https://b.example": ["mailbox": "m2", "secret": new]]
    try RemoteStore.write("mailboxes.json", JSONEncoder().encode(boxes), dir: dir)
    #expect(RemoteStore.claimSecret(for: relay("https://a.example", "m1"), dir: dir) == old)
    #expect(RemoteStore.claimSecret(for: relay("https://b.example", "m2"), dir: dir) == new)
    // адрес уже новый, а ящик в relay.json еще прежний, или адреса в списке нет
    #expect(RemoteStore.claimSecret(for: relay("https://b.example", "m1"), dir: dir) == nil)
    #expect(RemoteStore.claimSecret(for: relay("https://c.example", "m1"), dir: dir) == nil)
}

@Test func relayKeysAreReadFromTheCommand() throws {
    let list = try #require(RelayKeyList.parse(#"""
        {"required":true,"defaults":{"macs":3,"phones":4,"rate":2000000},"keys":[
        {"id":"aa","name":"Anna","role":"user","macs":1,"phones":0,"rate":2500000,"added":1,"seen":0,"online":2,"onlinePhones":1},
        {"id":"bb","name":"Me","role":"admin","added":1,"seen":0,"online":0,"onlinePhones":0}]}
        """#))
    #expect(list.required)
    #expect(list.defaults == .standard)
    #expect(list.keys.map(\.isAdmin) == [false, true])
    #expect(list.keys[0].limits == RelayLimits(macs: 1, phones: 0, rate: 2_500_000))
    #expect(list.keys[0].subtitle(L("en")) == "online · Macs 2 of 1 · devices 1 · 2.5 MB/s")
    #expect(list.keys[1].subtitle(L("en")) == "hasn't connected yet · no limits")
    #expect(RelayKey(id: "cc", name: "Max", limits: .guest).subtitle(L("ru")) == "еще не подключался · 1 Mac · 2 телефона · 1 МБ/с")
    #expect(RelayKeyList.parse("The relay is unreachable") == nil)
    #expect(list.status == nil)
}

/// Ключ администратора открывает только тот ключ, для которого его закрыли, и только для своего ретранслятора.
@Test func adminKeyIsSealedForOneRelay() throws {
    let mine = P256.KeyAgreement.PrivateKey(), foreign = P256.KeyAgreement.PrivateKey(), token = "ama_" + String(repeating: "x", count: 43)
    let s = try RelayAdminKey.seal(token, relay: "https://a.example", key: Data([1]), to: mine.publicKey)
    #expect(try RelayAdminKey.open(s) { try mine.sharedSecretFromKeyAgreement(with: $0) } == token)
    #expect(!String(decoding: try JSONEncoder().encode(s), as: UTF8.self).contains("xxxx"))
    #expect(throws: (any Error).self) { try RelayAdminKey.open(s) { try foreign.sharedSecretFromKeyAgreement(with: $0) } }
    var moved = s
    moved.relay = "https://b.example"
    #expect(throws: (any Error).self) { try RelayAdminKey.open(moved) { try mine.sharedSecretFromKeyAgreement(with: $0) } }
}

/// Ключ второго ретранслятора не затирает ключ первого: зашифрованная копия у него единственная.
@Test func adminKeysOfTwoRelaysLiveSideBySide() throws {
    let dir = NSTemporaryDirectory() + "relay-admin-" + UUID().uuidString, a = "https://a.example", b = "https://b.example"
    defer { try? FileManager.default.removeItem(atPath: dir) }
    func key(_ relay: String, _ box: String) -> RelayAdminKey.Sealed { .init(relay: relay, key: "k", ephemeral: "e", box: box) }
    func saved(_ relay: String) -> String? { RelayAdminKey.saved(relay: relay, dir: dir)?.box }
    func main() -> [String: String]? {
        FileManager.default.contents(atPath: dir + "/" + RelayAdminKey.fileName).flatMap { try? JSONDecoder().decode([String: String].self, from: $0) }
    }
    // вход отдельным ключом не вышел: файла снова нет
    try RelayAdminKey.store(key(a, "a0"), dir: dir)()
    #expect(saved(a) == nil && main() == nil)
    _ = try RelayAdminKey.store(key(a, "a1"), dir: dir)
    let undo = try RelayAdminKey.store(key(b, "b1"), dir: dir)
    #expect(saved(a) == "a1" && saved(b) == "b1" && main()?["relay"] == b)
    undo()
    #expect(saved(a) == "a1" && saved(b) == nil && main()?["relay"] == a)
    // новый ключ того же ретранслятора важнее старого в отдельном файле
    _ = try RelayAdminKey.store(key(b, "b2"), dir: dir)
    _ = try RelayAdminKey.store(key(a, "a2"), dir: dir)
    #expect(saved(a) == "a2" && saved(b) == "b2" && saved("https://c.example") == nil)
    // открытый ключ одного ретранслятора другому не подходит, хотя закрыты оба
    let opened = RelayAdminKey.Opened(relay: a, token: "ama_a")
    #expect(opened.token(for: a) == "ama_a" && opened.token(for: b) == nil && opened.input == "ama_a\nhttps://a.example\n")
    // это имя ищет и agentmeister remote (remote.py, sealed_for)
    #expect(RelayAdminKey.sideName("https://relay.example") == "admin-sealed-5b1ee9f74124d862.json")
}

@Test func ownKeyOfAMacHasNoLimits() throws {
    let list = try #require(RelayKeyList.parse(#"{"required":true,"keys":[{"id":"aa","name":"Mac","role":"user","own":true,"macs":0,"phones":0,"rate":0}]}"#))
    #expect(!list.keys[0].isAdmin && list.keys[0].subtitle(L("en")) == "hasn't connected yet · no limits")
}

/// Новое имя у ключа своего Mac не приносит ему пределов: с ними он стал бы обычным ключом.
@Test func renamingTheOwnKeyLeavesItWithoutLimits() throws {
    let list = try #require(RelayKeyList.parse(#"{"required":true,"keys":[{"id":"aa","name":"Mac","role":"user","own":true},{"id":"bb","name":"Анна","role":"user"}]}"#))
    let own = RelayKeyTask.edit(list.keys[0]), other = RelayKeyTask.edit(list.keys[1]), usual = RelayLimits(macs: 2, phones: 4, rate: 1_000_000)
    let start = own.limits(usual)
    #expect(own.arguments(name: "Студия", role: .user, limits: start) == ["set", "aa", "--name=Студия"] && !own.demotes(start))
    // пределы выбрали сами: они уходят, и форма об этом предупреждает
    #expect(own.demotes(usual) && own.arguments(name: "Mac", role: .user, limits: usual).contains("--macs"))
    #expect(other.limits(usual) == usual && !other.demotes(usual) && other.arguments(name: "Анна", role: .user, limits: .unlimited).contains("--macs"))
}

@Test func relayTellsHowItIsDoing() throws {
    let list = try #require(RelayKeyList.parse(#"""
        {"required":true,"keys":[],"status":{"version":"1.84.1","build":"9f3c","uptime":525000,"macs":3,"phones":5,"waiting":1,
        "push":{"sent":214,"failed":2,"error":"HTTP 503","at":1765500000},"mail":{"sent":1,"failed":0}}}
        """#))
    let status = try #require(list.status), en = L("en")
    #expect(status.title(en) == "Up 6 days" && status.title(L("ru")) == "Работает 6 дней")
    #expect(status.lines(en).map(\.text) == ["Macs connected: 3", "Phones: 5", "Push in 24 hours: 214", "Failed: 2", "Emails in 24 hours: 1", "Failed: 0"])
    #expect(status.lines(en).filter(\.bad).map(\.text) == ["Failed: 2"])
    #expect(status.failed == 2 && status.trouble(en)?.hasSuffix("HTTP 503") == true)
    let young = RelayStatus(uptime: 125)
    #expect(young.title(L("ru")) == "Работает 2 минуты" && young.trouble(en) == nil && young.lines(en).count == 2)
}

@Test func issuedKeyMessageCarriesTheKeyAndTheRelay() {
    let own = IssuedRelayKey(name: "Anna", key: "amr_x", relay: "https://relay.example", shared: false)
    #expect(own.message(L("en")).contains("amr_x"))
    #expect(own.message(L("en")).contains("https://relay.example"))
    #expect(!IssuedRelayKey(name: "A", key: "amr_x", relay: "https://r.example", shared: true).message(L("en")).contains("r.example"))
    for lang in ["ru", "en"] { #expect(own.message(L(lang)).contains(IssuedRelayKey.androidApp)) }
}

@Test func keyLetterGoesToTheAddressFromTheRequest() throws {
    let issued = IssuedRelayKey(name: "a", key: "amr_x-y", relay: "https://r.example", shared: true, email: "o'neil+a@example.com")
    let mail = try #require(issued.mail(L("en")))
    let parts = try #require(URLComponents(url: mail, resolvingAgainstBaseURL: false))
    #expect(parts.path == "o'neil+a@example.com")
    #expect(parts.queryItems?.map(\.name) == ["subject", "body"])
    #expect(parts.queryItems?.last?.value == issued.message(L("en")))
    #expect(IssuedRelayKey(name: "a", key: "k", relay: "r", shared: true).mail(L("en")) == nil)
}

@Test func commandSaysWhetherTheRelaySentTheLetter() throws {
    #expect(IssuedRelayKey.mailed("✓ the email to a@example.com was handed to the mail server. Keep the key until they confirm it arrived\namr_x") == true)
    #expect(IssuedRelayKey.mailed("✗ the email to a@example.com didn't go out\namr_x") == false)
    #expect(IssuedRelayKey.mailed("amr_x") == nil)
    #expect(try #require(RelayKeyList.parse(#"{"required":true,"keys":[],"mail":true}"#)).mail == true)
    #expect(try #require(RelayKeyList.parse(#"{"required":true,"keys":[]}"#)).mail == nil)
}

@Test func keyFormSendsTheRoleAndTheLimits() {
    let limits = RelayLimits(macs: 1, phones: 0, rate: 500_000)
    #expect(RelayKeyTask.new.arguments(name: "--odd", role: .user, limits: limits) == ["add", "--macs", "1", "--phones", "0", "--speed", "0.5", "--", "--odd"])
    #expect(RelayKeyTask.new.arguments(name: "Mac", role: .admin, limits: limits) == ["add", "--admin", "--", "Mac"])
    let mine = RelayKey(id: "bb", name: "Me", role: .admin)
    #expect(RelayKeyTask.edit(mine).arguments(name: "New", role: .admin, limits: limits) == ["set", "bb", "--name=New"])
}

/// Ретранслятор сменили кнопкой «Общий»: поле идет за настройками, и сохранение ссылки не вернет Mac на прежний.
@Test func relayAddressFieldsFollowTheSettings() {
    var a = RelayAddresses()
    a.follow(relay: "https://old.example", page: "https://phone.example")
    #expect(!a.edited && a.relay == "https://old.example")
    a.follow(relay: "https://mine.example", page: "https://phone.example")
    #expect(!a.edited && a.relay == "https://mine.example")
    // ссылку уже правят, и тут нажали «Общий»: правка остается, а адрес рядом новый
    a.page = "https://new.example/"
    a.follow(relay: "https://shared.example", page: "https://phone.example")
    #expect(a.edited && a.page == "https://new.example/" && a.relay == "https://shared.example")
    // сохранили, а пока команда шла, начали править и адрес: в настройках ссылка уже без косой черты, новая правка цела
    let sent = a
    a.relay = "https://mine"
    a.stored(sent)
    a.follow(relay: "https://shared.example", page: "https://new.example")
    #expect(a.edited && a.page == "https://new.example" && a.relay == "https://mine")
    a.relay = "https://shared.example"
    #expect(!a.edited)
    // вернули как было: сохранять нечего
    a.relay = "x"
    #expect(a.edited)
    a.relay = "https://shared.example"
    #expect(!a.edited)
}

@Test func codeCellsTakeSixDigits() {
    #expect(CodeCells.clean("482 193") == "482193")
    #expect(CodeCells.clean("a4-8") == "48")
    #expect(CodeCells.clean("12345678") == "123456")
}

@Test func codeTimerStaysInsideTheBar() {
    #expect(CodeTimer.share(60, of: 120) == 0.5)
    #expect(CodeTimer.share(-3, of: 120) == 0)
    #expect(CodeTimer.share(500, of: 120) == 1)
}

@Test func schemeCountsPhonesAndMacsApart() {
    let ru = L("ru"), en = L("en")
    #expect(RemoteScheme.deviceTitle(phones: 2, macs: 1, ru) == "2 телефона и 1 Mac")
    #expect(RemoteScheme.deviceTitle(phones: 2, macs: 1, en) == "2 phones and 1 Mac")
    #expect(RemoteScheme.deviceTitle(phones: 0, macs: 2, en) == "2 Macs")
    #expect(RemoteScheme.deviceTitle(phones: 1, macs: 0, ru) == "1 телефон")
    #expect(RemoteScheme.deviceTitle(phones: 0, macs: 0, ru) == "Телефон")
}

@Test func anotherMacIsKnownByItsMarkNotItsName() throws {
    func phone(_ json: String) throws -> SettingsData.Remote.Phone { try JSONDecoder().decode(SettingsData.Remote.Phone.self, from: Data(json.utf8)) }
    #expect(try phone(#"{"id":"a","device":"mbp-14-7c21","mac":true}"#).isMac)
    #expect(try phone(#"{"id":"a","device":"MacBook Air"}"#).isMac)
    #expect(try !phone(#"{"id":"a","device":"iPhone","mac":false}"#).isMac)
}

@Test func oldPhoneAppIsAskedToUpdate() throws {
    func phone(_ app: String, mac: Bool = false) throws -> SettingsData.Remote.Phone {
        try JSONDecoder().decode(SettingsData.Remote.Phone.self, from: Data(#"{"id":"a","device":"Pixel","mac":\#(mac),"app":\#(app)}"#.utf8))
    }
    // еще не входил с тех пор, как Mac спрашивает версию
    #expect(try !phone("null").isOutdated)
    // вошел и версию не назвал
    #expect(try phone("{}").isOutdated)
    #expect(try !phone("{}", mac: true).isOutdated)
    let fresh = try phone(#"{"platform":"android","version":"0.1.0","build":76}"#)
    #expect(!fresh.isOutdated && fresh.subtitle(L("en"), online: true) == "online · version 0.1.0 (76)")
    #expect(try phone(#"{"platform":"android","version":"0.1.0","build":70}"#).isOutdated)
    #expect(try !phone(#"{"platform":"ios","version":"0.1.1","build":33}"#).isOutdated)
}

@Test func schemeShowsWhereTheConnectionBreaks() {
    #expect(RemoteScheme.relayTone(.online) == .on)
    #expect(RemoteScheme.relayTone(.offline(code: 4403)) == .trouble)
    #expect(RemoteScheme.relayTone(.connecting) == .off)
}
