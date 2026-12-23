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
