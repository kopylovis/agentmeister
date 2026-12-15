import Foundation
import Testing
@testable import Agentmeister

@MainActor
@Test func macLogsInWithOneCredential() {
    #expect(RemoteBridge.auth(admin: "t", claim: "c", key: "k") == ["admin": "t"])
    #expect(RemoteBridge.auth(admin: nil, claim: "c", key: "amr_k") == ["claim": "c", "key": "amr_k"])
    #expect(RemoteBridge.auth(admin: nil, claim: "c", key: nil) == ["claim": "c"])
    #expect(RemoteBridge.auth(admin: nil, claim: nil, key: "amr_k") == nil)
}

@Test func relayKeysAreReadFromTheCommand() throws {
    let list = try #require(RelayKeyList.parse(#"{"required":true,"keys":[{"id":"aa","name":"Anna","added":1,"seen":0,"online":2}]}"#))
    #expect(list.required)
    #expect(list.keys.map(\.name) == ["Anna"])
    #expect(list.keys[0].subtitle(L("en")) == "online, Macs: 2")
    #expect(RelayKeyList.parse("The relay is unreachable") == nil)
}

@Test func issuedKeyMessageCarriesTheKeyAndTheRelay() {
    let own = IssuedRelayKey(name: "Anna", key: "amr_x", relay: "https://relay.example", shared: false)
    #expect(own.message(L("en")).contains("amr_x"))
    #expect(own.message(L("en")).contains("https://relay.example"))
    #expect(!IssuedRelayKey(name: "A", key: "amr_x", relay: "https://r.example", shared: true).message(L("en")).contains("r.example"))
}
