import SwiftUI

/// Показатель вкладки другого Mac: контекст сессии или окно лимита подписки.
struct RemoteGauge: Equatable, Identifiable {
    enum Level { case ok, warn, danger }

    let id: String
    let label: String
    /// Полное имя для подробностей.
    let title: String
    /// Доля 0–1. nil: размер окна модели неизвестен, полоски нет.
    let share: Double?
    let value: String
    let detail: String
    let level: Level

    /// Пороги те же, что у лимитов в Настройках.
    static func level(_ share: Double) -> Level { share >= 0.9 ? .danger : share >= 0.7 ? .warn : .ok }

    static func all(_ meter: RemoteMeter, _ l: L, now: Date = Date()) -> [RemoteGauge] {
        var out: [RemoteGauge] = []
        if let c = meter.context {
            let share = c.size.map { min(1, Double(c.used) / Double($0)) }, used = SessionContext.short(c.used)
            let level = share.map(level) ?? .ok
            out.append(.init(id: "context", label: l.t("контекст", "context"), title: l.t("Контекст", "Context"), share: share,
                             value: share.map { "\(Int(($0 * 100).rounded()))%" } ?? used,
                             detail: c.size.map { l.t("\(used) из \(SessionContext.short($0))", "\(used) of \(SessionContext.short($0))") }
                                 ?? l.t("размер окна модели неизвестен", "the model's window size is unknown"),
                             // длинный контекст пора сжать и тогда, когда окну до конца далеко, как у чипа своих вкладок
                             level: c.over && level == .ok ? .warn : level))
        }
        for w in meter.limits {
            let (label, title) = switch w.kind {
            case "five_hour": (l.t("5 ч", "5 h"), l.t("5 часов", "5 hours"))
            case "seven_day": (l.t("неделя", "week"), l.t("Неделя", "Week"))
            default: ("Fable", l.t("Неделя, Fable", "Week, Fable"))
            }
            out.append(.init(id: w.kind, label: label, title: title, share: w.used / 100, value: "\(Int(w.used.rounded()))%",
                             detail: resets(w, l, now: now), level: level(w.used / 100)))
        }
        return out
    }

    static func resets(_ w: RemoteMeter.Limit, _ l: L, now: Date) -> String {
        guard w.resets > 0 else {
            // окно сбросилось, а нового агент еще не сообщил
            return w.used <= 0 ? l.t("новое окно", "new window") : l.t("время сброса неизвестно", "reset time unknown")
        }
        let at = Date(timeIntervalSince1970: Double(w.resets)), today = Calendar.current.isDate(at, inSameDayAs: now)
        let style = Date.FormatStyle.dateTime.locale(l.locale).hour().minute()
        guard !today else { return l.t("сбросится в ", "resets at ") + at.formatted(style) }
        let day = at.formatted(style.weekday(.abbreviated).day().month(.abbreviated))
        // посреди фразы "пт", а не "Пт"
        return l.t("сбросится " + day.lowercased(), "resets " + day)
    }

    var ink: Color { level == .danger ? Ink.red : level == .warn ? Ink.amber : Ink.text }
    var fill: Color { level == .danger ? Color(hex: 0xE5534B) : level == .warn ? Ink.amberDot : Ink.tealDot }
}

/// Полоска заполнения. Совсем пустая остается видна точкой.
private struct GaugeBar: View {
    let gauge: RemoteGauge
    var height: CGFloat = 4

    var body: some View {
        GeometryReader { g in
            Capsule().fill(Ink.ringTrack)
            Capsule().fill(gauge.fill).frame(width: max(height, g.size.width * (gauge.share ?? 0)))
        }
        .frame(height: height)
    }
}

/// Контекст и лимиты над терминалом в одной капсуле. Клик открывает подробности со временем сброса.
struct RemoteMeterChip: View {
    let gauges: [RemoteGauge]
    let l: L
    /// nil: сжать контекст отсюда нельзя.
    let compact: (() -> Void)?
    @State private var open = Demo.active && Demo.scene == "remote-mac-limits"

    var body: some View {
        // в узком окне полоски сначала короче, потом остаются только числа
        ViewThatFits(in: .horizontal) {
            chip(bar: 44)
            chip(bar: 22)
            chip(bar: nil)
        }
        .popover(isPresented: $open, arrowEdge: .bottom) { details }
    }

    private func chip(bar: CGFloat?) -> some View {
        Chip(foreground: Ink.muted, action: { open = true }) {
            ForEach(gauges) { g in
                if g.id != gauges.first?.id { Rectangle().fill(Ink.hairline).frame(width: 1, height: 14).padding(.horizontal, 4) }
                Text(g.label)
                if let bar, g.share != nil { GaugeBar(gauge: g).frame(width: bar) }
                Text(g.value).monospacedDigit().foregroundStyle(g.ink)
            }
        }
        .fixedSize()
        .help(gauges.map { $0.title + ": " + $0.value + ", " + $0.detail }.joined(separator: "\n"))
        .accessibilityLabel(gauges.map { $0.title + " " + $0.value }.joined(separator: ", "))
    }

    private var details: some View {
        VStack(alignment: .leading, spacing: 14) {
            ForEach(gauges) { g in
                VStack(alignment: .leading, spacing: 5) {
                    HStack {
                        Text(g.title).fontWeight(.medium)
                        Spacer()
                        Text(g.value).monospacedDigit().foregroundStyle(g.ink)
                    }
                    if g.share != nil { GaugeBar(gauge: g, height: 6) }
                    Text(g.detail).font(.system(size: 11)).foregroundStyle(Ink.muted)
                }
                .accessibilityElement(children: .combine)
            }
            if let compact {
                Button(l.t("Сжать контекст", "Condense the context")) {
                    open = false
                    compact()
                }
                .buttonStyle(PillStyle(small: true))
                .help(l.t("Отправить агенту /compact: он перескажет разговор, и контекст станет меньше", "Send /compact to the agent: it summarizes the conversation and the context shrinks"))
            }
        }
        .font(.system(size: 12))
        .padding(16)
        .frame(width: 280)
    }
}
