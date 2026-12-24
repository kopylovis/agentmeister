import Foundation

/// Событие на другом Mac (PROTOCOL.md, раздел «Уведомления другому Mac»).
struct RemoteMacAlert: Equatable {
    /// approval, waiting или done.
    let kind: String
    let tab: String?
    let title: String
    let project: String
    let agent: String
    /// У approval: permission, question или plan.
    let ask: String?
    let text: String
    /// Часы того Mac.
    let at: Double
    /// Сколько секунд шел законченный ход.
    let took: Int?
    /// Чего та сессия еще ждет после него.
    let waits: String?

    init?(_ o: [String: Any]) {
        guard let kind = o["kind"] as? String, RemotePush.kinds.contains(kind), let at = (o["at"] as? NSNumber)?.doubleValue else { return nil }
        func text(_ key: String, _ limit: Int) -> String { RemotePushEvent.clip(o[key] as? String ?? "", limit) }
        self.kind = kind
        self.at = at
        // id вкладки уходит в команду и в ссылку, поэтому только UUID
        tab = (o["tab"] as? String).flatMap { UUID(uuidString: $0) == nil ? nil : $0 }
        title = text("title", 120)
        project = text("project", 60)
        agent = text("agent", 16)
        ask = o["ask"] as? String
        self.text = text("text", RemotePushEvent.textLimit)
        took = (o["took"] as? NSNumber)?.intValue
        waits = (o["waits"] as? String).map { SessionSignals.clean($0, 120) }
    }

    /// Для agentmeister notify remote: текст уведомления, порог и звук решает он, как у своих агентов.
    func input(_ mac: RemoteMac) -> String {
        var out: [String: Any] = ["mac": mac.name, "macId": mac.phoneId, "kind": kind, "title": title, "project": project,
                                  "agent": agent, "text": text]
        out["tab"] = tab
        out["ask"] = ask
        out["took"] = took
        out["waits"] = waits
        return (try? JSONSerialization.data(withJSONObject: out, options: [.sortedKeys])).map { String(decoding: $0, as: UTF8.self) } ?? "{}"
    }
}

/// Уведомления от других Mac. Пока окно ими не управляет, к каждому открыт свой канал с отдельным ключом: он работает
/// без Touch ID, и тот Mac по нему только шлет события, запросов не принимает. Когда окно управляет этим Mac, события
/// приходят по обычному каналу, а этот закрыт: ретранслятор держит не больше четырех каналов на Mac.
@MainActor
final class RemoteMacAlerts: ObservableObject {
    enum State: Equatable {
        case connecting, listening
        /// noAccess: тот Mac выключен, спит, без сети или отозвал этот.
        case offline(noAccess: Bool)
        case keyLost
    }

    /// Каналы по id Mac.
    @Published private(set) var states: [String: State] = [:]
    /// Mac, от которых пришло событие с тех пор, как окно ими управляло.
    @Published private(set) var unseen: Set<String> = []
    /// Agentmeister на этих Mac уведомлений другому Mac еще не умеет.
    @Published private(set) var outdated: Set<String> = []

    /// Показать баннер. В тестах подделка.
    var show: (RemoteMac, RemoteMacAlert) -> Void = { mac, alert in
        let input = alert.input(mac)
        Task.detached(priority: .utility) { _ = Backend.runWithInput(["notify", "remote"], input: input) }
    }

    private final class Listener {
        let mac: RemoteMac
        var job: Task<Void, Never>?
        var link: RemoteMacLink?
        var stopped = false
        init(_ mac: RemoteMac) { self.mac = mac }
    }

    private let keys: RemoteMacKeys
    private let dial: RelayDialer
    private let now: () -> Date
    private let defaults: UserDefaults
    private let timing: RemoteMacSession.Timing
    private var listeners: [String: Listener] = [:]
    private var last: [String: RemoteMacAlert] = [:]

    init(keys: RemoteMacKeys, dial: @escaping RelayDialer, now: @escaping () -> Date, defaults: UserDefaults,
         timing: RemoteMacSession.Timing = .init()) {
        self.keys = keys
        self.dial = dial
        self.now = now
        self.defaults = defaults
        self.timing = timing
    }

    // MARK: каналы

    /// Слушать эти Mac. busy: этим окно управляет само.
    func sync(_ macs: [RemoteMac], busy: String?) {
        if Demo.active { return }
        let wanted = macs.filter { $0.alertKey != nil && $0.alertsOn && $0.id != busy }
        for (id, l) in listeners where !wanted.contains(where: { $0.id == id && $0.alertKey == l.mac.alertKey && $0.phoneId == l.mac.phoneId }) {
            stop(l)
            listeners[id] = nil
            states[id] = nil
        }
        for mac in wanted where listeners[mac.id] == nil {
            let l = Listener(mac)
            listeners[mac.id] = l
            l.job = Task { [weak self] in await self?.run(l) }
        }
    }

    /// Mac проснулся: соединения до сна уже мертвые, а паузу между попытками ждать незачем.
    func retryNow(_ macs: [RemoteMac], busy: String?) {
        sync([], busy: nil)
        sync(macs, busy: busy)
    }

    /// Сеть этого Mac появилась или сменилась: кто на связи, тех проверить, остальным не ждать паузы.
    func networkChanged(_ macs: [RemoteMac], busy: String?) {
        for (id, l) in listeners {
            if let link = l.link { link.check() } else {
                stop(l)
                listeners[id] = nil
            }
        }
        sync(macs, busy: busy)
    }

    private func stop(_ l: Listener) {
        l.stopped = true
        l.job?.cancel()
        l.link?.close()
    }

    /// Выключенный Mac опрашиваем редко: пропущенное он дошлет сам.
    static func backoff(_ failures: Int) -> Int { min(120, 1 << min(7, max(0, failures - 1))) }

    private func run(_ l: Listener) async {
        var failures = 0
        while !l.stopped {
            states[l.mac.id] = .connecting
            var reason: Error = RemoteMacError.closed(0)
            do {
                guard let stored = l.mac.alertKey else { return }
                let key = try keys.open(stored)
                var hello: [String: Any] = [:]
                if let since = seen(l.mac) { hello["since"] = since }
                let link = try await RemoteMacLink.connect(l.mac, key: key, dial: dial, now: now, timeout: timing.request, hello: hello) { [weak self] in
                    guard let self, !l.stopped else { return }
                    self.receive($0, from: l.mac)
                }
                guard !l.stopped else { return link.close() }
                // первый раз пропущенного нет: отсчет с этого момента по часам того Mac
                if seen(l.mac) == nil { baseline(l.mac, link.hello.at) }
                l.link = link
                states[l.mac.id] = .listening
                reason = await hold(link)
                // пауза сбрасывается, только если канал продержался: две копии приложения вытесняли бы друг друга без конца
                if Date().timeIntervalSince(link.openedAt) > 30 { failures = 0 }
                l.link = nil
            } catch {
                if error as? RemoteMacError == .keyLost {
                    if !l.stopped { states[l.mac.id] = .keyLost }
                    return
                }
                reason = error
            }
            guard !l.stopped else { return }
            failures += 1
            states[l.mac.id] = .offline(noAccess: reason as? RemoteMacError == .closed(RemoteMacError.noAccess))
            try? await Task.sleep(for: .seconds(Double(Self.backoff(failures)) * timing.second))
        }
    }

    private func hold(_ link: RemoteMacLink) async -> Error {
        let beat = Task { [timing] in
            while link.closed == nil {
                try await Task.sleep(for: .seconds(timing.heartbeat))
                if Date().timeIntervalSince(link.openedAt) > timing.lifetime { return link.close() }
                guard Date().timeIntervalSince(link.lastHeard) >= timing.heartbeat else { continue }
                do { try await link.request("hello", timeout: timing.request) } catch { return link.silent() }
            }
        }
        defer { beat.cancel() }
        return await link.untilClosed()
    }

    // MARK: ключ

    /// Окно вошло на этот Mac: отдать ему открытый ключ уведомлений. Шлем каждый раз, прежний он просто узнает.
    /// Возвращает ключ, который надо запомнить, или nil, если все уже сделано.
    /// mac: свежая запись, у сеанса она та, с которой он начался.
    func register(_ session: RemoteMacSession, _ mac: RemoteMac) async -> RemoteMac.StoredKey? {
        guard session.hello.canAlert else {
            outdated.insert(mac.id)
            return nil
        }
        outdated.remove(mac.id)
        do {
            // выключены: тот Mac забывает ключ, даже если его копию успели снять
            guard mac.alertsOn else {
                try await session.registerAlerts(nil)
                return nil
            }
            // ключ другого компьютера или стертый: новый
            if let stored = mac.alertKey, let key = try? keys.open(stored) {
                try await session.registerAlerts(key.publicKey)
                return nil
            }
            let fresh = try keys.createAlert()
            try await session.registerAlerts(fresh.key.publicKey)
            return fresh.stored
        } catch {
            return nil
        }
    }

    // MARK: события

    func receive(_ message: [String: Any], from mac: RemoteMac, looking: (RemoteMacAlert) -> Bool = { _ in false }) {
        guard message["t"] as? String == "alert", let alert = RemoteMacAlert(message), last[mac.id] != alert else { return }
        last[mac.id] = alert
        baseline(mac, alert.at)
        guard mac.alertsOn, !looking(alert) else { return }
        unseen.insert(mac.id)
        show(mac, alert)
    }

    /// Окно перешло к этому Mac: все, что было раньше, человек увидит сам.
    func seen(_ mac: RemoteMac, at: Double?) {
        unseen.remove(mac.id)
        baseline(mac, at)
    }

    static func key(_ mac: RemoteMac) -> String { "remoteMac.alertsSeen." + mac.phoneId }
    private func seen(_ mac: RemoteMac) -> Double? { defaults.object(forKey: Self.key(mac)) as? Double }
    private func baseline(_ mac: RemoteMac, _ at: Double?) {
        if let at, at > seen(mac) ?? 0 { defaults.set(at, forKey: Self.key(mac)) }
    }

    func forget(_ mac: RemoteMac) {
        unseen.remove(mac.id)
        outdated.remove(mac.id)
        last[mac.id] = nil
        defaults.removeObject(forKey: Self.key(mac))
    }

    func demo(states: [String: State], unseen: Set<String> = [], outdated: Set<String> = []) {
        self.states = states
        self.unseen = unseen
        self.outdated = outdated
    }
}
