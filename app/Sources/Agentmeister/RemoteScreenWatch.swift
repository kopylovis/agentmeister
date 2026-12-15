import Foundation

/// Вывод вкладки, за которой смотрит другой Mac: первый после тишины сообщается сразу, а сплошной поток не чаще pause.
/// hit зовет поток разбора терминала, поэтому внутри только замок и постановка в очередь.
final class RemoteOutputSignal: @unchecked Sendable {
    static let pause = 0.25
    /// Экран часто рисуется несколькими кусками: ждем остальные, чтобы не показать половину.
    static let settle = 0.03

    private let lock = NSLock()
    private var scheduled = false
    private var last = Date.distantPast
    private let fire: @MainActor @Sendable () -> Void

    init(_ fire: @escaping @MainActor @Sendable () -> Void) { self.fire = fire }

    func hit() {
        lock.lock()
        guard !scheduled else { return lock.unlock() }
        scheduled = true
        let delay = max(Self.settle, Self.pause - Date().timeIntervalSince(last))
        lock.unlock()
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            lock.lock()
            scheduled = false
            last = Date()
            lock.unlock()
            MainActor.assumeIsolated { fire() }
        }
    }
}

extension Workspace {
    func remoteOutput(_ id: String, _ handler: (@Sendable () -> Void)?) -> Bool {
        // снять можно и со скрытой с тех пор вкладки
        guard let t = handler == nil ? tabs.first(where: { $0.id.uuidString == id }) : visibleTab(id) else { return false }
        t.view.setProcessOutputHandler(handler)
        return true
    }
}
