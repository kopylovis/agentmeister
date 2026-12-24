import AppKit
import SwiftUI

/// Подзадачи агента, которые вкладка показывает кольцом вокруг своей точки: дочерние вкладки, фоновые агенты
/// и фоновые команды сессии, как в ряду под полосой. Пачка начинается с первой идущей подзадачи, и в нее
/// попадает каждая, которую застали идущей. Закончившиеся до этого (агенты и команды висят в списке еще
/// 15 минут) в пачку не входят. Когда все из пачки закончились, кольцо стоит залитым `hold` секунд и пропадает.
struct SubtaskBatch: Equatable {
    struct Item: Equatable {
        let id: String
        let running: Bool
        /// Подзадача закончилась ошибкой. Известно только для фоновых команд.
        var failed = false
    }

    enum Segment: Equatable {
        case running, done, failed
    }

    /// Больше сегментов на кольце 20 pt не различить.
    static let limit = 8

    private(set) var ids: [String] = []
    /// Когда кольцо погаснет. nil, пока хоть одна подзадача идет или пачки нет.
    private(set) var hideAt: Date?

    var isEmpty: Bool { ids.isEmpty }

    mutating func update(_ live: [Item], now: Date = Date(), hold: TimeInterval = 10) {
        let running = live.filter(\.running).map(\.id)
        if !running.isEmpty {
            for id in running where !ids.contains(id) { ids.append(id) }
            hideAt = nil
        } else if !ids.isEmpty && hideAt == nil {
            hideAt = now.addingTimeInterval(hold)
        }
    }

    /// Кольцо отстояло свое после конца пачки.
    mutating func expire(now: Date = Date()) {
        guard let hideAt, now >= hideAt else { return }
        ids = []
        self.hideAt = nil
    }

    /// Сегменты по порядку запуска. Пропавшая из списка подзадача считается законченной. Если места на всех нет, идущие
    /// важнее законченных: у workflow агентов бывают десятки.
    func segments(_ live: [Item]) -> [Segment] {
        SubAgents.fit(states(live).reversed(), limit: Self.limit) { $0 == .running }.prefix(Self.limit).reversed()
    }

    /// Сколько закончилось из всей пачки, а не только из поместившихся на кольцо.
    func progress(_ live: [Item]) -> (done: Int, total: Int) {
        (states(live).count { $0 != .running }, ids.count)
    }

    private func states(_ live: [Item]) -> [Segment] {
        let known = Dictionary(live.map { ($0.id, $0) }) { first, _ in first }
        return ids.map { id in known[id].map { $0.running ? .running : $0.failed ? .failed : .done } ?? .done }
    }
}

/// Кольцо подзадач вокруг точки состояния: сегмент на подзадачу. Идущие пульсируют яркостью и размером
/// вразнобой цветом подзадач, законченные стоят бирюзовыми, упавшие красными. Слоями Core Animation по той же причине, что и SessionDot: анимация SwiftUI
/// пересчитывала бы раскладку окна на каждом кадре.
struct SubtaskRing: NSViewRepresentable {
    let segments: [SubtaskBatch.Segment]
    /// Только чтобы SwiftUI звал updateNSView при смене темы: цвет кольца зависит от нее.
    let scheme: ColorScheme

    final class RingView: NSView {
        private var layers: [CAShapeLayer] = []
        private var segments: [SubtaskBatch.Segment] = []
        var colors: [SubtaskBatch.Segment: NSColor] = [:] { didSet { paint() } }

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = false
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        /// Только картинка: клики идут к вкладке под ней.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            rebuild()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            paint()
        }

        func set(_ now: [SubtaskBatch.Segment]) {
            guard now != segments else { return }
            segments = now
            rebuild()
        }

        private func rebuild() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layers.forEach { $0.removeFromSuperlayer() }
            layers = []
            let count = segments.count
            let center = CGPoint(x: bounds.midX, y: bounds.midY)
            let radius = min(bounds.width, bounds.height) / 2 - 1.5
            guard count > 0, radius > 0 else { CATransaction.commit(); return }
            let slot = 2 * CGFloat.pi / CGFloat(count)
            // зазор между сегментами около 3 pt, с поправкой на скругленные концы
            let gap = count > 1 ? min(slot * 0.5, 4.8 / radius) : 0
            let reduce = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
            var pulsing = 0
            for (index, segment) in segments.enumerated() {
                let running = segment == .running
                // от верхней точки по часовой стрелке: у слоя ось y вверх, поэтому угол убывает
                let start = CGFloat.pi / 2 - CGFloat(index) * slot - gap / 2
                let path = CGMutablePath()
                if count == 1 {
                    path.addEllipse(in: CGRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2))
                } else {
                    path.addArc(center: center, radius: radius, startAngle: start, endAngle: start - slot + gap, clockwise: true)
                }
                let shape = CAShapeLayer()
                shape.frame = bounds
                shape.path = path
                shape.fillColor = nil
                shape.lineWidth = running ? 2 : 1.8
                shape.lineCap = .round
                if running {
                    if reduce {
                        shape.opacity = 0.55
                    } else {
                        shape.add(Self.pulse(offset: Double(pulsing) * 0.55), forKey: "pulse")
                    }
                    pulsing += 1
                }
                layer?.addSublayer(shape)
                layers.append(shape)
            }
            CATransaction.commit()
            paint()
        }

        /// Пульс идущего сегмента: из почти прозрачного в яркий и чуть больше, туда и обратно.
        private static func pulse(offset: Double) -> CAAnimation {
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0.2
            fade.toValue = 1
            let grow = CABasicAnimation(keyPath: "transform.scale")
            grow.fromValue = 0.9
            grow.toValue = 1.08
            let group = CAAnimationGroup()
            group.animations = [fade, grow]
            group.duration = 1.1
            group.autoreverses = true
            group.repeatCount = .infinity
            group.timeOffset = offset
            group.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            group.isRemovedOnCompletion = false
            return group
        }

        /// Цвет слоев из NSColor под текущей темой вида: cgColor динамического цвета берется один раз.
        private func paint() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                for (shape, segment) in zip(layers, segments) { shape.strokeColor = colors[segment]?.cgColor }
            }
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> RingView { RingView() }

    func updateNSView(_ view: RingView, context: Context) {
        view.colors = [.running: NSColor(Ink.subtask), .done: NSColor(Ink.tealDot), .failed: NSColor(Ink.red)]
        view.set(segments)
    }
}
