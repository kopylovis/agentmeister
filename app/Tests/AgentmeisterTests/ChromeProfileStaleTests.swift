import Foundation
import Testing
@testable import Agentmeister

@MainActor @Test func runningProfileWithOtherSettingsIsStale() {
    typealias Launch = ChromeProfile.Launch
    let tbilisi = Launch(proxyPort: 17890, zone: "Asia/Tbilisi", language: "en-US")
    #expect(!ChromeProfile.stale(had: tbilisi, want: tbilisi))
    #expect(ChromeProfile.stale(had: Launch(proxyPort: 17890), want: tbilisi))
    #expect(ChromeProfile.stale(had: Launch(proxyPort: 17891, zone: "Asia/Tbilisi", language: "en-US"), want: tbilisi))
    // запущен до этой версии: подозрителен, только если нужен proxy, пояс или язык
    #expect(ChromeProfile.stale(had: nil, want: tbilisi))
    #expect(!ChromeProfile.stale(had: nil, want: Launch()))
}

@MainActor @Test func webRTCStaysBehindTheProxyInTheChromeProfile() throws {
    let want = ChromeProfile.Launch.wanted(proxyPort: 17891, identity: BrowserIdentity(zone: "Asia/Almaty", language: "kk-KZ"))
    #expect(want.proxyArguments.contains("--proxy-server=http://127.0.0.1:17891"))
    // Chrome 159 читает только этот ключ, с force- он его пропускает
    #expect(want.proxyArguments.contains("--webrtc-ip-handling-policy=disable_non_proxied_udp"))
    // профиль запущен прежней версией с теми же proxy, поясом и языком, но WebRTC в нем открыт
    let old = try JSONDecoder().decode(ChromeProfile.Launch.self,
                                       from: Data(#"{"language":"kk-KZ","zone":"Asia/Almaty","proxyPort":17891}"#.utf8))
    #expect(ChromeProfile.stale(had: old, want: want))
    #expect(!ChromeProfile.stale(had: want, want: want))
    let direct = ChromeProfile.Launch.wanted(proxyPort: nil, identity: BrowserIdentity())
    #expect(direct.proxyArguments.isEmpty && direct.isPlain && direct.webRTC == nil)
}

@MainActor @Test func runningPidComesFromTheSingletonLock() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    #expect(ChromeProfile.runningPid(dir) == nil)
    let lock = (dir as NSString).appendingPathComponent("SingletonLock")
    try FileManager.default.createSymbolicLink(atPath: lock, withDestinationPath: "my-mac.local-\(getpid())")
    #expect(ChromeProfile.runningPid(dir) == getpid())
    try FileManager.default.removeItem(atPath: lock)
    // процесса с таким pid нет: профиль не запущен, ссылка осталась после сбоя
    try FileManager.default.createSymbolicLink(atPath: lock, withDestinationPath: "my-mac.local-99999999")
    #expect(ChromeProfile.runningPid(dir) == nil)
}
