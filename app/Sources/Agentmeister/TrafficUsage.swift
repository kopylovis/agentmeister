import SwiftUI

struct TrafficRoute: Decodable, Identifiable {
    let id: String
    let name: String
    let received: Int64
    let sent: Int64
    let month: Int64
    let limit: Int64

    var exhausted: Bool { limit > 0 && month >= limit }
}

extension L {
    /// Размер файла: 1,2 МБ или 1.2 MB. ByteCountFormatter пишет на языке системы, а не приложения.
    func bytes(_ n: Int) -> String { trafficBytes(Int64(n)) }

    func trafficBytes(_ bytes: Int64) -> String {
        ByteCountFormatStyle(style: .decimal, allowedUnits: [.bytes, .kb, .mb, .gb, .tb], locale: locale)
            .format(bytes)
    }
}

struct TrafficUsage: View {
    let days: Int
    let l: L
    @State private var rows: [TrafficRoute]?
    @State private var unavailable = false
    @State private var editing: TrafficRoute?
    @State private var revision = 0
    /// Маршруты без трафика и без лимита свернуты в одну строку.
    @State private var showIdle = false

    private func idle(_ r: TrafficRoute) -> Bool { r.received + r.sent == 0 && r.limit == 0 }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(l.t("Трафик по маршрутам", "Traffic by route")).font(.system(size: 15, weight: .semibold))
                Spacer()
                if let rows {
                    Text(l.trafficBytes(rows.reduce(0) { $0 + $1.received + $1.sent }))
                        .font(.system(size: 19, weight: .semibold)).monospacedDigit()
                }
            }
            if let rows {
                Grid(alignment: .leading, horizontalSpacing: 16, verticalSpacing: 8) {
                    GridRow {
                        Text(l.t("Маршрут", "Route")).frame(maxWidth: .infinity, alignment: .leading)
                        Text(l.t("Получено", "Received"))
                        Text(l.t("Отправлено", "Sent"))
                        Text(l.t("Всего", "Total"))
                        Text(l.t("Месячный лимит", "Monthly limit"))
                        Color.clear.frame(width: 26, height: 1)
                    }.font(.system(size: 11)).foregroundStyle(Ink.faint)
                    Divider()
                    ForEach(rows.filter { showIdle || !idle($0) }) { r in
                        GridRow {
                            Label(r.name, systemImage: r.id == "direct" ? "arrow.up.right" : "point.3.connected.trianglepath.dotted")
                                .foregroundStyle(r.id == "direct" ? Ink.direct : Ink.teal)
                            Text(l.trafficBytes(r.received)).gridColumnAlignment(.trailing)
                            Text(l.trafficBytes(r.sent)).gridColumnAlignment(.trailing)
                            Text(l.trafficBytes(r.received + r.sent)).fontWeight(.medium).gridColumnAlignment(.trailing)
                            quota(r)
                            Button { editing = r } label: {
                                Image(systemName: "slider.horizontal.3").font(.system(size: 11)).foregroundStyle(Ink.faint)
                                    .frame(width: 26, height: 22).contentShape(Rectangle())
                            }
                            .buttonStyle(.hover(7))
                            .help(l.t("Изменить лимит", "Edit limit"))
                            .accessibilityLabel(l.t("Изменить лимит", "Edit limit"))
                        }.font(.system(size: 13)).monospacedDigit()
                    }
                }
            }
            if let rows, rows.contains(where: idle) {
                let count = rows.filter(idle).count
                Button(showIdle ? l.t("Скрыть маршруты без трафика", "Hide routes without traffic")
                                : l.t("Без трафика: \(count)", "Without traffic: \(count)")) { showIdle.toggle() }
                    .buttonStyle(.link).font(.system(size: 12))
            }
            if unavailable {
                Text(l.t("Не удалось прочитать счетчики трафика.", "Could not read the traffic counters.")).foregroundStyle(Ink.red)
            } else if rows == nil { ProgressView().controlSize(.small) }
            Text(l.t("Учитываются соединения через сетевые настройки агента в новых вкладках Agentmeister.",
                     "Counts connections using the agent's network settings in newly opened Agentmeister tabs."))
                .font(.system(size: 11)).foregroundStyle(Ink.faint)
        }
        .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        .glassEffect(.regular, in: .rect(cornerRadius: 20))
        .task(id: [days, revision]) {
            repeat {
                let fresh: [TrafficRoute]? = await Backend.json(["app-state", "traffic", String(days)])
                guard !Task.isCancelled else { return }
                if let fresh { rows = fresh }
                unavailable = fresh == nil
                try? await Task.sleep(for: .seconds(10))
            } while !Task.isCancelled
        }
        .sheet(item: $editing) { r in
            TrafficLimitSheet(route: r, l: l) { revision += 1 }
        }
    }

    private func quota(_ route: TrafficRoute) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            if route.limit > 0 {
                Text(l.trafficBytes(route.month) + l.t(" из ", " of ") + l.trafficBytes(route.limit))
                    .foregroundStyle(route.exhausted ? Ink.red : Ink.text2)
                ProgressView(value: Double(min(route.month, route.limit)), total: Double(route.limit))
                    .tint(route.exhausted ? Ink.red : route.id == "direct" ? Ink.direct : Ink.teal)
                if route.exhausted { Text(l.t("Соединения заблокированы", "Connections blocked")).foregroundStyle(Ink.red) }
            } else { Text("—").foregroundStyle(Ink.faint).accessibilityLabel(l.t("Без лимита", "Unlimited")) }
        }.font(.system(size: 11)).frame(width: 155, alignment: .leading)
    }
}

extension TrafficRoute {
    /// Лимит в байтах из поля в ГБ, nil, если это не число. Точка и запятая обе десятичные: разбор по языку прочитал бы
    /// "1.5" на русском как 1. commaGroups: на этом языке и регионе запятая разделяет тысячи (en_US, но не en_RU). Тогда
    /// "1,000" и "12,500.5" с группами ровно по три цифры это тысячи, а "0,500" остается половиной. Пробел между
    /// группами ("1 000", так пишут по-русски) десятичным не бывает, его читаем везде.
    static func limit(_ text: String, commaGroups: Bool) -> Int64? {
        var number = text.trimmingCharacters(in: .whitespaces)
        if number.range(of: #"^\d{1,3}(\s\d{3})+([.,]\d+)?$"#, options: .regularExpression) != nil {
            number.removeAll(where: \.isWhitespace)
        } else if commaGroups, number.range(of: #"^[1-9]\d{0,2}(,\d{3})+(\.\d+)?$"#, options: .regularExpression) != nil {
            number = number.replacingOccurrences(of: ",", with: "")
        }
        guard let value = Double(number.replacingOccurrences(of: ",", with: ".")),
              value.isFinite, value >= 1e-9, value <= 1_000_000 else { return nil }
        return Int64((value * 1e9).rounded())
    }
}

private struct TrafficLimitSheet: View {
    @Environment(\.dismiss) private var dismiss
    let route: TrafficRoute
    let l: L
    let saved: () -> Void
    @State private var on: Bool
    @State private var amount: String
    @State private var saving = false
    @State private var failed = false

    init(route: TrafficRoute, l: L, saved: @escaping () -> Void) {
        self.route = route
        self.l = l
        self.saved = saved
        _on = State(initialValue: route.limit > 0)
        _amount = State(initialValue: (Double(route.limit > 0 ? route.limit : 10_000_000_000) / 1e9)
            .formatted(.number.locale(l.locale).grouping(.never).precision(.fractionLength(0...9))))
    }

    private var bytes: Int64? {
        on ? TrafficRoute.limit(amount, commaGroups: l.locale.groupingSeparator == ",") : 0
    }

    /// Как понято число в поле: по нему видно, что "1,000" это тысяча, а не один.
    private var meaning: String {
        guard let bytes else { return l.t("Нужно число больше 0, не больше 1000000", "Needs a number above 0, up to 1000000") }
        return l.t("\(l.trafficBytes(bytes)) в месяц", "\(l.trafficBytes(bytes)) a month")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(l.t("Лимит ", "Limit for ") + route.name).font(.system(size: 19, weight: .semibold))
            HStack { Text(l.t("Месячный лимит", "Monthly limit")); Spacer()
                HeaderSwitch(label: l.t("Месячный лимит", "Monthly limit"), on: on) { on = $0 } }
            VStack(alignment: .trailing, spacing: 4) {
                HStack { Text(l.t("Объем", "Allowance")); Spacer()
                    TextField("10", text: $amount).multilineTextAlignment(.trailing).frame(width: 88)
                    Text(l.t("ГБ", "GB")).foregroundStyle(Ink.muted) }.disabled(!on)
                if on { Text(meaning).font(.system(size: 11)).foregroundStyle(bytes == nil ? Ink.red : Ink.faint) }
            }
            Divider()
            HStack { Text(l.t("Расход за месяц", "Used this month")); Spacer(); Text(l.trafficBytes(route.month)) }
            Text(l.t("Когда прием и отправка вместе достигнут лимита, соединения этого маршрута закроются. Счетчик обнуляется первого числа.",
                     "Connections on this route close when received and sent bytes reach the limit. The counter resets on the first of each month."))
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            if failed { Text(l.t("Не удалось сохранить лимит.", "Could not save the limit.")).foregroundStyle(Ink.red) }
            HStack { Spacer()
                PillButton(title: l.t("Отмена", "Cancel")) { dismiss() }
                PillButton(title: l.t("Сохранить", "Save"), prominent: true, busy: saving) {
                    guard let bytes else { return }
                    saving = true
                    Task {
                        let result = await Task.detached { Backend.run(["app-state", "traffic-limit", route.id, String(bytes)]) }.value
                        saving = false
                        if case .success = result { saved(); dismiss() } else { failed = true }
                    }
                }.disabled(bytes == nil || saving)
            }
        }.padding(24).frame(width: 400).disabled(saving)
    }
}
