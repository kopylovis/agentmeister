import Foundation
import Testing
@testable import Agentmeister

/// На вкладке стоит только страна выхода или direct.
@Test func tabShowsOnlyTheCountryOfItsRoute() throws {
    let json = """
    {"configured": true, "current": "main", "exit": "KZ", "subscriptions": [
        {"name": "main", "exit": "KZ"}, {"name": "home", "country": "SE"}, {"name": "new"}, {"name": "shut", "exit": "GE", "blocked": true}]}
    """
    let proxy = try JSONDecoder().decode(AppState.Proxy.self, from: Data(json.utf8))
    func code(_ subscription: String?, direct: Bool = false, _ proxy: AppState.Proxy?) -> String {
        var spec = LaunchSpec(projectName: "p", projectPath: "/p")
        (spec.direct, spec.subscription) = (direct, subscription)
        return spec.routeCode(L("ru"), proxy: proxy)
    }
    #expect(code(nil, proxy) == "KZ" && code("home", proxy) == "SE" && code("new", proxy) == "new")
    #expect(code("shut", proxy) == "GE закрыто")
    #expect(code(nil, direct: true, proxy) == "direct" && code(nil, nil) == "proxy")
}

/// ⌘T из вкладки «по очереди»: терминал шел через подписку по умолчанию, а не по очереди.
@MainActor
@Test func newTabRepeatsTheRouteInOrderToo() {
    func base(_ subscription: String?, direct: Bool = false) -> LaunchSpec {
        LaunchSpec(projectName: "p", projectPath: "/p", direct: direct, subscription: subscription)
    }
    #expect(NewTabSheet.subscription(repeating: base(nil), otherwise: "main") == nil)
    #expect(NewTabSheet.subscription(repeating: base("work"), otherwise: "main") == "work")
    // повторять нечего: текущая вкладка идет напрямую или в ней другой агент
    #expect(NewTabSheet.subscription(repeating: base(nil, direct: true), otherwise: "main") == "main")
    #expect(NewTabSheet.subscription(repeating: nil, otherwise: "main") == "main")
}
