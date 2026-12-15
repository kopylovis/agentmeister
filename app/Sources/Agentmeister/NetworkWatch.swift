import Combine
import Foundation
import Network

/// Сеть этого Mac: есть ли она и когда сменилась. После возвращения Wi-Fi или смены сети удаленные соединения уже
/// мертвы, а паузу между попытками ждать незачем.
@MainActor
final class NetworkWatch: ObservableObject {
    static let shared = NetworkWatch()

    @Published private(set) var online = true
    /// Сеть появилась или сменилась, секунду спустя: адрес и DNS к этому времени уже есть.
    let changed = PassthroughSubject<Void, Never>()

    private var monitor: NWPathMonitor?
    private var last: String?
    private var settle: Task<Void, Never>?

    func start() {
        guard monitor == nil, !Demo.active else { return }
        let m = NWPathMonitor()
        monitor = m
        m.pathUpdateHandler = { [weak self] path in
            let up = path.status == .satisfied
            let look = "\(up) " + path.availableInterfaces.map(\.name).joined(separator: ",") + " \(path.gateways)"
            MainActor.assumeIsolated { self?.update(up: up, look: look) }
        }
        m.start(queue: .main)
    }

    /// look: по чему видно, что сеть другая. Первый вызов говорит, что есть сейчас, и изменением не считается.
    func update(up: Bool, look: String) {
        defer { last = look }
        if online != up { online = up }
        guard last != nil, last != look else { return }
        settle?.cancel()
        guard up else { return }
        settle = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.changed.send()
        }
    }
}
