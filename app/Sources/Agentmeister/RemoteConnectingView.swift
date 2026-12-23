import SwiftUI

/// Путь от этого Mac до другого: что уже ответило и на каком участке оборвалось.
struct RemotePath: Equatable {
    enum Node { case on, waiting, off, trouble }
    enum Wire { case on, running, off, broken }

    var here = Node.on
    var toRelay = Wire.off
    var relay = Node.off
    var toMac = Wire.off
    var there = Node.off

    init(_ connection: RemoteMacSession.Connection, step: RemoteMacSession.Step, network: Bool) {
        guard network else {
            here = .trouble
            return
        }
        switch connection {
        case .offline(_, false):
            toRelay = .broken
        case .offline(_, true):
            // ретранслятор ответил, что того Mac у него нет, или Mac промолчал
            (toRelay, relay, toMac) = (.on, .on, .broken)
        case .online, .alertsOnly:
            (toRelay, relay, toMac, there) = (.on, .on, .on, .on)
        case .connecting, .paused, .locked, .keyLost:
            switch step {
            case .key: break
            case .relay: (toRelay, relay) = (.running, .waiting)
            case .mac: (toRelay, relay, toMac, there) = (.on, .on, .running, .waiting)
            case .tabs: (toRelay, relay, toMac, there) = (.on, .on, .on, .on)
            }
        }
    }
}

/// Окно еще не подключилось к другому Mac и показать из прошлого нечего. Высота частей постоянная: между попытками
/// меняются текст и кнопка, и схема от этого не прыгает.
struct RemoteConnectingView: View {
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var network = NetworkWatch.shared
    let l: L

    var body: some View {
        let path = RemotePath(session.connection, step: session.step, network: network.online)
        VStack(spacing: 28) {
            HStack(alignment: .top, spacing: 0) {
                node("laptopcomputer", l.t("Этот Mac", "This Mac"), path.here)
                RemoteWire(state: path.toRelay)
                node("server.rack", l.t("Ретранслятор", "Relay"), path.relay, small: true)
                    .help(URL(string: session.mac.relay)?.host() ?? session.mac.relay)
                RemoteWire(state: path.toMac)
                node("display", session.mac.name, path.there)
            }
            .accessibilityHidden(true)
            VStack(spacing: 6) {
                Text(RemoteLinkText.title(session, network: network.online, l)).font(.system(size: 17, weight: .semibold)).lineLimit(2)
                Text(RemoteLinkText.detail(session, network: network.online, l) ?? "").font(.system(size: 13)).foregroundStyle(Ink.muted)
                    .contentTransition(.identity).monospacedDigit()
            }
            .multilineTextAlignment(.center)
            .frame(maxWidth: 460, minHeight: 76, alignment: .top)
            .accessibilityElement(children: .combine)
            Button(l.t("Повторить сейчас", "Retry now")) { session.retryNow() }
                .buttonStyle(PillStyle(prominent: true))
                .opacity(canRetry ? 1 : 0)
                .disabled(!canRetry)
                .accessibilityHidden(!canRetry)
        }
        .animation(.easeOut(duration: 0.25), value: path)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var canRetry: Bool {
        if case .offline = session.connection { network.online } else { false }
    }

    private func node(_ icon: String, _ title: String, _ state: RemotePath.Node, small: Bool = false) -> some View {
        let side: CGFloat = small ? 64 : 96
        let shape = RoundedRectangle(cornerRadius: side * 0.26, style: .continuous)
        let color = state == .on ? Ink.teal : state == .trouble ? Ink.amber : state == .waiting ? Ink.text2 : Ink.muted
        return VStack(spacing: 12) {
            Image(systemName: icon).font(.system(size: small ? 22 : 36, weight: .light)).foregroundStyle(color)
                .symbolEffect(.pulse, options: .repeating, isActive: state == .waiting)
                .frame(width: side, height: side)
                .background(shape.fill(state == .on ? Ink.tealGlass : state == .trouble ? Ink.warnChip : Ink.chip))
                .overlay(shape.strokeBorder(state == .on ? Ink.tealDot.opacity(0.7) : state == .trouble ? Ink.amberDot.opacity(0.7) : Ink.fieldBorder))
                .frame(height: 96)
            Text(title).font(.system(size: 12)).foregroundStyle(state == .off ? Ink.muted : Ink.text2)
                .lineLimit(2).multilineTextAlignment(.center)
        }
        .frame(width: side + 28)
    }
}

/// Линия между узлами: сплошная, бегущий пунктир или обрыв.
private struct RemoteWire: View {
    let state: RemotePath.Wire
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        Group {
            switch state {
            case .on: Capsule().fill(Ink.tealDot).frame(height: 2)
            case .off: dashes(Ink.fieldBorder)
            case .running:
                TimelineView(.animation(minimumInterval: 1.0 / 30, paused: still)) { time in
                    dashes(Ink.tealDot, phase: -(time.date.timeIntervalSinceReferenceDate * 18).truncatingRemainder(dividingBy: 12))
                }
            case .broken:
                HStack(spacing: 5) {
                    Capsule().fill(Ink.amberDot.opacity(0.6)).frame(height: 2)
                    Image(systemName: "xmark").font(.system(size: 10, weight: .bold)).foregroundStyle(Ink.amber)
                    dashes(Ink.fieldBorder)
                }
            }
        }
        .frame(minWidth: 28, maxWidth: 110)
        .frame(height: 96)
        // у узлов есть поля под подпись, линия заходит на них до самой рамки
        .padding(.horizontal, -8)
    }

    private func dashes(_ color: Color, phase: Double = 0) -> some View {
        Line().stroke(color, style: StrokeStyle(lineWidth: 2, lineCap: .round, dash: [5, 7], dashPhase: phase)).frame(height: 2)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { $0.move(to: CGPoint(x: rect.minX + 1, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX - 1, y: rect.midY)) }
        }
    }
}

/// Что со связью, словами: экран подключения и плашка над вкладкой.
@MainActor
enum RemoteLinkText {
    static func title(_ session: RemoteMacSession, network: Bool, _ l: L) -> String {
        guard network else { return l.t("На этом Mac нет сети", "This Mac is offline") }
        return switch session.connection {
        case .offline(_, true): l.t("\(session.mac.name) не отвечает", "\(session.mac.name) isn't responding")
        case .offline: l.t("Нет связи с ретранслятором", "Can't reach the relay")
        default: l.t("Подключаюсь к \(session.mac.name)", "Connecting to \(session.mac.name)")
        }
    }

    static func detail(_ session: RemoteMacSession, network: Bool, _ l: L) -> String? {
        guard network else { return l.t("Подключусь сам, когда сеть вернется.", "It reconnects by itself once the network is back.") }
        return switch session.connection {
        case .offline(let n, true):
            l.t("Возможно, он выключен, спит, без сети или доступ там отозвали.\nСледующая попытка через \(n) с.",
                "It may be off, asleep or offline, or access was revoked there.\nNext try in \(n) s.")
        case .offline(let n, false): l.t("Следующая попытка через \(n) с.", "Next try in \(n) s.")
        case .online: nil
        default:
            switch session.step {
            case .key: l.t("Открываю ключ", "Opening the key")
            case .relay: l.t("Ищу ретранслятор", "Reaching the relay")
            case .mac: l.t("Ретранслятор ответил, жду Mac", "The relay answered, waiting for the Mac")
            case .tabs: l.t("Mac ответил, загружаю вкладки", "The Mac answered, loading its tabs")
            }
        }
    }
}
