import Foundation

/// Маршрут, с которым сессия шла в последний раз. Переписка его не помнит, а продолжать ее надо так же: прямая
/// сессия остается прямой, сессия через одну подписку идет через нее же.
struct SessionRoute: Codable, Equatable {
    var direct: Bool
    /// Подписка proxy. Nil у каскада и у прямой сессии.
    var subscription: String?
    var strict: Bool
    /// Когда маршрут видели последний раз, секунды Unix.
    var at: Double

    func same(as other: SessionRoute) -> Bool {
        direct == other.direct && subscription == other.subscription && strict == other.strict
    }
}

/// Маршруты сессий по их id. Пишет их только приложение, когда сохраняет вкладки. Файл лежит в папке состояния proxy:
/// она закрыта сессиям в песочнице на запись, иначе сессия через proxy записала бы себе «напрямую» и после
/// продолжения вышла бы из песочницы.
@MainActor
final class SessionRoutes {
    static let shared = SessionRoutes(url: Demo.active ? nil : URL(fileURLWithPath: AppDirs.state + "/proxy/session-routes.json"))

    /// Больше не держим: старые записи уходят первыми.
    static let limit = 2000
    /// Время у той же записи обновляем не чаще: вкладки сохраняются часто, а файл от этого менять незачем.
    private static let refresh: Double = 86_400

    private let url: URL?
    private lazy var routes: [String: SessionRoute] = {
        guard let url, let data = try? Data(contentsOf: url) else { return [:] }
        return (try? JSONDecoder().decode([String: SessionRoute].self, from: data)) ?? [:]
    }()

    init(url: URL?) { self.url = url }

    subscript(id: String) -> SessionRoute? { routes[id] }

    /// Запомнить маршруты открытых вкладок. Файл меняется, только если изменилась хотя бы одна запись.
    func remember(_ seen: [(id: String, spec: LaunchSpec)], now: Double = Date().timeIntervalSince1970) {
        var changed = false
        for (id, spec) in seen {
            let route = SessionRoute(direct: spec.direct, subscription: spec.direct ? nil : spec.subscription, strict: spec.strict, at: now)
            if let old = routes[id], old.same(as: route), now - old.at < Self.refresh { continue }
            routes[id] = route
            changed = true
        }
        guard changed else { return }
        if routes.count > Self.limit {
            let kept = routes.sorted { $0.value.at > $1.value.at }.prefix(Self.limit)
            routes = Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) })
        }
        guard let url, let data = try? JSONEncoder().encode(routes) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

extension LaunchSpec {
    /// Маршрут продолжаемой сессии: прежний, если он известен, иначе маршрут агента по умолчанию. Подписки, которой
    /// больше нет, не ждем и берем ту, что по умолчанию.
    @MainActor
    mutating func applySessionRoute(_ state: AppState, routes: SessionRoutes? = nil) {
        applyDefaultRoute(state)
        guard let id = resumeId, let saved = (routes ?? .shared)[id] else { return }
        routeRemembered = true
        direct = saved.direct
        strict = saved.strict
        if saved.direct {
            subscription = nil
        } else if let name = saved.subscription {
            subscription = state.proxy?.choices.contains { $0.name == name } == true ? name : state.defaultSubscription(routeTarget)
        } else {
            subscription = nil
        }
    }

    /// Сессия шла через proxy, а его больше нет. Молча продолжить ее напрямую нельзя: сначала вопрос.
    func lostProxy(_ state: AppState) -> Bool { routeRemembered && proxied && state.proxy?.configured != true }
}
