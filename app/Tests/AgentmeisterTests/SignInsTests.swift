import Foundation
import Testing
@testable import Agentmeister

@MainActor
struct SignInsTests {
    private func folder() throws -> String {
        let dir = NSTemporaryDirectory() + "am-signins-" + UUID().uuidString
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    @Test func profileFolderNamesItsBrowserAndRoute() {
        func kind(_ folder: String) -> SignIns.Kind? { SignIns.profile(of: folder, subscriptions: ["kz", "my-brave"]) }
        let chrome = "com.google.Chrome", brave = "com.brave.Browser"
        #expect(kind("chrome-links-direct") == .profile(browser: chrome, name: "Chrome", route: .direct))
        #expect(kind("chrome-links-proxy") == .profile(browser: chrome, name: "Chrome", route: .cascade))
        #expect(kind("chrome-links-proxy-brave") == .profile(browser: brave, name: "Brave", route: .cascade))
        #expect(kind("chrome-links-proxy-kz") == .profile(browser: chrome, name: "Chrome", route: .subscription("kz")))
        #expect(kind("chrome-links-proxy-kz-brave") == .profile(browser: brave, name: "Brave", route: .subscription("kz")))
        #expect(kind("chrome-links-proxy-my-brave") == .profile(browser: chrome, name: "Chrome", route: .subscription("my-brave")))
        // подписку убрали
        #expect(kind("chrome-links-proxy-old") == .profile(browser: chrome, name: "Chrome", route: .subscription("old")))
        #expect(kind("chrome-links-proxy-old-brave") == .profile(browser: brave, name: "Brave", route: .subscription("old")))
        #expect(kind("chrome-signin-proxy") == nil && kind("chrome-links-proxy-") == nil)
    }

    @Test func profilesSkipLinksFilesAndForeignFolders() throws {
        let root = try folder(), fm = FileManager.default
        defer { try? fm.removeItem(atPath: root) }
        for name in ["chrome-links-proxy", "chrome-signin-proxy", "notes"] { try fm.createDirectory(atPath: root + "/" + name, withIntermediateDirectories: true) }
        try fm.createSymbolicLink(atPath: root + "/chrome-links-direct", withDestinationPath: "/tmp")
        try "x".write(toFile: root + "/chrome-file", atomically: true, encoding: .utf8)
        try Data(count: 50_000).write(to: URL(fileURLWithPath: root + "/chrome-links-proxy/Cookies"))
        try fm.createSymbolicLink(atPath: root + "/chrome-links-proxy/SingletonLock", withDestinationPath: "host-\(getpid())")
        let found = SignIns.profiles(root: root, subscriptions: [])
        #expect(found.map { ($0.path as NSString).lastPathComponent } == ["chrome-links-proxy", "chrome-signin-proxy"])
        #expect(found.map(\.open) == [true, false] && found[1].kind == .old)
        #expect(SignIns.size(found[0].path) >= 50_000)
    }

    /// Замок указывает на процесс, который не браузер: закрывать его нельзя, и профиль остается.
    @Test func aStrangerBehindTheLockIsNotClosed() async throws {
        let dir = try folder()
        defer { try? FileManager.default.removeItem(atPath: dir) }
        #expect(await ChromeProfile.close(dir))
        try FileManager.default.createSymbolicLink(atPath: dir + "/SingletonLock", withDestinationPath: "host-\(getpid())")
        #expect(await ChromeProfile.close(dir) == false)
    }

    @Test func windowStoresNameTheirRoute() throws {
        let root = try folder(), fm = FileManager.default
        defer { try? fm.removeItem(atPath: root) }
        let lost = UUID()
        let ids = [ProxyBrowser.storeId(for: "kz"), ProxyBrowser.storeId(for: "gone"), ProxyBrowser.storeId(for: "mac-m1-se"), lost]
        for id in ids { try fm.createDirectory(atPath: root + "/" + id.uuidString.lowercased(), withIntermediateDirectories: true) }
        try fm.createDirectory(atPath: root + "/other", withIntermediateDirectories: true)
        let found = ProxyBrowser.stores(root, subscriptions: ["kz"], windows: ["gone", "mac-m1-se", "mac-m2-"], macs: [("m1", "Studio")])
        #expect(found.count == 4)
        func kind(_ id: UUID) -> SignIns.Kind? { found.first { $0.store == id }?.kind }
        #expect(kind(ids[0]) == .window(.subscription("kz")) && kind(ids[1]) == .window(.subscription("gone")))
        #expect(kind(ids[2]) == .mac(name: "Studio", via: "se") && kind(lost) == .lostWindow)
    }
}
