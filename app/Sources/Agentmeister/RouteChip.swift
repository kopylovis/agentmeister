import SwiftUI

/// Маршрут как у proxy remember (direct, vps, vps:<имя>, ask или default у агента) в одну строку и в цвет:
/// через proxy бирюзовый, напрямую янтарный, спрашивать цветом акцента, как у всех бледный.
struct RouteLook {
    enum Kind { case proxy, direct, ask, inherit }

    let text: String
    let kind: Kind

    var icon: String {
        switch kind {
        case .proxy: return "point.3.connected.trianglepath.dotted"
        case .direct: return "arrow.up.right"
        case .ask: return "questionmark.circle"
        case .inherit: return "arrow.turn.down.right"
        }
    }

    var fg: Color {
        switch kind {
        case .proxy: return Ink.teal
        case .direct: return Ink.direct
        case .ask: return Color.accentColor
        case .inherit: return Ink.muted
        }
    }

    var bg: Color {
        switch kind {
        case .proxy: return Ink.tealChip
        case .direct: return Ink.warnChip
        case .ask: return Color.accentColor.opacity(0.16)
        case .inherit: return Ink.chip
        }
    }

    /// Пункт меню "Только <подписка> <страна>".
    static func only(_ s: AppState.Proxy.Subscription, _ l: L) -> (String, String)? {
        let country = (s.exit ?? s.country).map { " " + $0 } ?? ""
        return ("vps:" + s.name, l.t("Только ", "Only ") + s.name + country)
    }

    /// cascade: из каких подписок каскад, для "по очереди".
    static func of(_ choice: String, _ l: L, subscriptions: [AppState.Proxy.Subscription], cascade: [String]) -> RouteLook {
        switch choice {
        case "direct": return RouteLook(text: l.directly, kind: .direct)
        case "ask": return RouteLook(text: l.t("Спрашивать", "Ask"), kind: .ask)
        case "vps":
            return RouteLook(text: cascade.count > 1 ? l.t("По очереди: ", "In order: ") + cascade.joined(separator: ", ")
                                                     : l.t("Через proxy", "Via proxy"), kind: .proxy)
        default:
            guard choice.hasPrefix("vps:") else { return RouteLook(text: l.t("Через proxy", "Via proxy"), kind: .proxy) }
            let name = String(choice.dropFirst(4))
            let sub = subscriptions.first { $0.name == name }
            return RouteLook(text: name + ((sub?.exit ?? sub?.country?.uppercased()).map { " · " + $0 } ?? ""), kind: .proxy)
        }
    }
}

/// Чип с маршрутом, по клику меню выбора с галочкой у текущего. Пункты: (значение, подпись), nil вместо пункта
/// рисует разделитель.
struct RouteMenu: View {
    let look: RouteLook
    let options: [(String, String)?]
    let selection: String
    var busy = false
    /// На всю ширину: подпись слева, стрелки у правого края.
    var fill = false
    let pick: (String) -> Void

    var body: some View {
        Menu {
            ForEach(Array(options.enumerated()), id: \.offset) { _, option in
                if let (value, title) = option {
                    Button { if value != selection { pick(value) } } label: {
                        if value == selection { Label(title, systemImage: "checkmark") } else { Text(title) }
                    }
                } else {
                    Divider()
                }
            }
        } label: {
            HStack(spacing: 6) {
                ZStack {
                    Image(systemName: look.icon).opacity(busy ? 0 : 1)
                    if busy { ProgressView().controlSize(.mini) }
                }
                .font(.system(size: 10, weight: .semibold))
                .frame(width: 12)
                Text(look.text).font(.system(size: 12, weight: .medium)).lineLimit(1)
                if fill { Spacer(minLength: 4) }
                Image(systemName: "chevron.up.chevron.down").font(.system(size: 8, weight: .bold)).opacity(0.7)
            }
            .foregroundStyle(look.fg)
            .padding(.horizontal, 10)
            .frame(maxWidth: fill ? .infinity : nil)
            .frame(height: fill ? 30 : 26)
            .background(Capsule().fill(look.bg))
            .contentShape(Capsule())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: !fill, vertical: true)
        .disabled(busy)
    }
}

/// Маршрут, которым обновляются агенты: agentmeister proxy remember <маршрут> --agent updates. Один на всех агентов,
/// чип стоит в настройках и в листе обновлений.
struct UpdateRouteMenu: View {
    static let target = "updates"
    let proxy: AppState.Proxy?
    let l: L
    @State private var saving = false

    var body: some View {
        let subs = proxy?.subscriptions ?? []
        let cascade = subs.filter { $0.inCascade != false }.map(\.name)
        let own = proxy?.routes?[Self.target]
        let look = own.map { RouteLook.of($0, l, subscriptions: subs, cascade: cascade) } ?? RouteLook(text: l.t("Авто", "Auto"), kind: .inherit)
        var options: [(String, String)?] = [("default", l.t("Авто", "Auto")), nil,
                                            ("vps", RouteLook.of("vps", l, subscriptions: subs, cascade: cascade).text)]
        if subs.count > 1 {
            for s in subs { options.append(RouteLook.only(s, l)) }
        }
        options.append(("direct", l.directly))
        return RouteMenu(look: look, options: options, selection: own ?? "default", busy: saving) { value in
            saving = true
            Task {
                _ = await Backend.main?.perform(["proxy", "remember", value, "--agent", Self.target])
                saving = false
            }
        }
        .accessibilityLabel(l.t("Маршрут обновлений", "Update route"))
    }
}
