import Foundation
import Testing
@testable import Agentmeister

/// Продолжение сессии идет тем же маршрутом, что раньше, а без записи маршрутом по умолчанию.
@MainActor struct SessionRoutesTests {
    private func state(configured: Bool = true, claude: String = "vps:main", codex: String = "direct", strict: Bool = false) throws -> AppState {
        let json = """
        {"configured": \(configured), "strict": \(strict), "defaultRoute": "proxy", "routes": {"claude": "\(claude)", "codex": "\(codex)"},
         "subscriptions": [{"name": "main"}, {"name": "work"}]}
        """
        var state = AppState()
        state.proxy = try JSONDecoder().decode(AppState.Proxy.self, from: Data(json.utf8))
        return state
    }

    private func routes(_ url: URL? = nil) -> SessionRoutes { SessionRoutes(url: url) }

    private func spec(_ agent: LaunchSpec.Agent = .claude, direct: Bool = false, sub: String? = nil, strict: Bool = false,
                      resume: String? = nil) -> LaunchSpec {
        var spec = LaunchSpec(projectName: "p", projectPath: "/tmp/p", agent: agent, direct: direct, subscription: sub, resumeId: resume)
        spec.strict = strict
        return spec
    }

    @Test func directSessionResumesDirect() throws {
        let store = routes()
        store.remember([("a", spec(direct: true))])
        var next = spec(resume: "a")
        next.applySessionRoute(try state(), routes: store)
        #expect(next.direct && next.subscription == nil && next.routeRemembered)
    }

    @Test func proxiedSessionKeepsItsSubscriptionAndStrictness() throws {
        let store = routes()
        store.remember([("a", spec(.codex, sub: "work", strict: true))])
        var next = spec(.codex, resume: "a")
        next.applySessionRoute(try state(), routes: store)
        // у Codex в настройках «напрямую», но эта сессия шла через work
        #expect(!next.direct && next.subscription == "work" && next.strict)
    }

    @Test func unknownSessionTakesTheDefaultRoute() throws {
        var claude = spec(resume: "x"), codex = spec(.codex, resume: "y")
        claude.applySessionRoute(try state(), routes: routes())
        codex.applySessionRoute(try state(), routes: routes())
        #expect(!claude.direct && claude.subscription == "main" && !claude.routeRemembered)
        #expect(codex.direct && codex.subscription == nil)
    }

    @Test func withoutProxyUnknownSessionGoesDirectAndProxiedOneAsks() throws {
        let store = routes(), bare = try state(configured: false)
        store.remember([("a", spec(sub: "main"))])
        var unknown = spec(resume: "x"), known = spec(resume: "a")
        unknown.applySessionRoute(bare, routes: store)
        known.applySessionRoute(bare, routes: store)
        #expect(unknown.direct && !unknown.lostProxy(bare))
        #expect(!known.direct && known.lostProxy(bare))
    }

    @Test func removedSubscriptionFallsBackToTheDefaultOne() throws {
        let store = routes()
        store.remember([("a", spec(sub: "gone"))])
        var next = spec(resume: "a")
        next.applySessionRoute(try state(), routes: store)
        #expect(!next.direct && next.subscription == "main")
    }

    @Test func fileIsPrivateAndSurvivesRestart() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("proxy/session-routes.json")
        routes(url).remember([("a", spec(direct: true))], now: 100)
        #expect(routes(url)["a"] == SessionRoute(direct: true, subscription: nil, strict: false, at: 100))
        #expect(try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int == 0o600)
    }

    @Test func sameRouteDoesNotRewriteAndOldOnesLeaveFirst() {
        let store = routes()
        store.remember([("a", spec())], now: 100)
        store.remember([("a", spec())], now: 200)
        #expect(store["a"]?.at == 100)
        store.remember((0..<SessionRoutes.limit).map { ("s\($0)", spec()) }, now: 300)
        #expect(store["a"] == nil && store["s0"] != nil)
    }
}
