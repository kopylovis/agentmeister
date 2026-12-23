import SwiftUI

/// Ключ доступа к своему ретранслятору, как его показывает `agentmeister remote keys --json`.
struct RelayKey: Decodable, Identifiable, Equatable {
    let id: String
    var name: String
    var added: Double = 0
    /// Когда Mac с этим ключом подключался последний раз, 0 если ни разу.
    var seen: Double = 0
    /// Сколько Mac с этим ключом на связи и сколько к ним подключено телефонов и других Mac.
    var online: Int = 0
    var onlinePhones: Int? = nil
    var role: RelayRole? = nil
    var limits: RelayLimits? = nil
    /// Ключ, которым входит Mac хозяина ретранслятора.
    var own: Bool? = nil

    init(id: String, name: String, seen: Double = 0, online: Int = 0, onlinePhones: Int = 0, role: RelayRole = .user, limits: RelayLimits? = .standard) {
        (self.id, self.name, self.seen, self.online) = (id, name, seen, online)
        (self.onlinePhones, self.role, self.limits) = (onlinePhones, role, role == .user ? limits : nil)
    }

    private enum Keys: String, CodingKey { case id, name, added, seen, online, onlinePhones, role, own }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        added = try c.decodeIfPresent(Double.self, forKey: .added) ?? 0
        seen = try c.decodeIfPresent(Double.self, forKey: .seen) ?? 0
        online = try c.decodeIfPresent(Int.self, forKey: .online) ?? 0
        onlinePhones = try c.decodeIfPresent(Int.self, forKey: .onlinePhones)
        role = try c.decodeIfPresent(RelayRole.self, forKey: .role)
        own = try c.decodeIfPresent(Bool.self, forKey: .own)
        // пределы лежат рядом с остальными полями ключа
        limits = role == .admin || own == true ? nil : try? RelayLimits(from: decoder)
    }

    var isAdmin: Bool { role == .admin }

    /// "на связи · Mac 1 из 3 · устройств 1 из 4 · 2 МБ/с", а пока никто не подключен, день и пределы.
    func subtitle(_ l: L) -> String {
        guard online > 0 else { return presence(l) + " · " + (limits.map { $0.text(l) } ?? l.t("без пределов", "no limits")) }
        func used(_ n: Int, of limit: Int) -> String { limit == 0 ? "\(n)" : l.t("\(n) из \(limit)", "\(n) of \(limit)") }
        var parts = [l.t("на связи", "online"), l.t("Mac ", "Macs ") + used(online, of: limits?.macs ?? 0),
                     l.t("устройств ", "devices ") + used(onlinePhones ?? 0, of: limits?.phones ?? 0)]
        if let rate = limits?.rate, rate > 0 { parts.append(RelayLimits.speed(rate, l)) }
        return parts.joined(separator: " · ")
    }

    private func presence(_ l: L) -> String {
        guard seen > 0 else { return l.t("еще не подключался", "hasn't connected yet") }
        let day = Date(timeIntervalSince1970: seen).formatted(.dateTime.day().month().year().locale(Locale(identifier: l.t("ru", "en"))))
        return l.t("последний раз \(day)", "last seen \(day)")
    }
}

enum RelayRole: String, Decodable { case admin, user }

/// Что разрешает ключ пользователя. 0 значит без предела.
struct RelayLimits: Decodable, Equatable {
    var macs: Int
    var phones: Int
    /// Байт в секунду на все Mac ключа вместе.
    var rate: Int

    static let standard = RelayLimits(macs: 3, phones: 4, rate: 2_000_000)
    /// Карточка "Гость" в окне ключа.
    static let guest = RelayLimits(macs: 1, phones: 2, rate: 1_000_000)
    /// Ключ Mac хозяина ретранслятора.
    static let unlimited = RelayLimits(macs: 0, phones: 0, rate: 0)

    static func speed(_ rate: Int, _ l: L) -> String {
        let mb = number(rate, l)
        return l.t("\(mb) МБ/с", "\(mb) MB/s")
    }

    /// Мегабайты в секунду без единиц.
    static func number(_ rate: Int, _ l: L) -> String {
        (Double(rate) / 1_000_000).formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: l.t("ru", "en"))))
    }

    /// По строке на предел, для карточек в окне ключа.
    func lines(_ l: L) -> [String] {
        [macs == 0 ? l.t("Mac сколько угодно", "any number of Macs") : l.count(macs, "Mac", "Mac", "Mac", "Mac", "Macs"),
         phones == 0 ? l.t("телефонов сколько угодно", "any number of phones") : l.count(phones, "телефон", "телефона", "телефонов", "phone", "phones"),
         rate == 0 ? l.t("любая скорость", "any speed") : Self.speed(rate, l)]
    }

    func text(_ l: L) -> String { lines(l).joined(separator: " · ") }

    /// Аргументы agentmeister remote keys add, approve и set.
    var arguments: [String] {
        ["--macs", String(macs), "--phones", String(phones), "--speed", String(Double(rate) / 1_000_000)]
    }
}

/// Заявка на ключ с сайта ретранслятора.
struct RelayRequest: Decodable, Identifiable, Equatable {
    let id: String
    let email: String
    var about: String = ""
    var at: Double = 0
}

/// Как дела у самого ретранслятора. Старый о себе не рассказывает.
struct RelayStatus: Decodable, Equatable {
    /// Отправки одного вида за сутки. Поля нет, если ретранслятор их не умеет.
    struct Sent: Decodable, Equatable {
        var sent: Int
        var failed: Int
        /// Последняя ошибка коротко и когда она была.
        var error: String? = nil
        var at: Double? = nil
    }

    var version: String? = nil
    var build: String? = nil
    /// Секунд с запуска.
    var uptime: Double = 0
    var macs: Int = 0
    var phones: Int = 0
    var push: Sent? = nil
    var mail: Sent? = nil
    var notify: Sent? = nil

    var failed: Int { [push, mail, notify].reduce(0) { $0 + ($1?.failed ?? 0) } }

    func title(_ l: L) -> String {
        let minutes = Int(uptime) / 60, hours = minutes / 60, days = hours / 24
        return l.t("Работает ", "Up ") + (days > 0 ? l.count(days, "день", "дня", "дней", "day", "days")
            : hours > 0 ? l.count(hours, "час", "часа", "часов", "hour", "hours")
            : l.count(minutes, "минуту", "минуты", "минут", "minute", "minutes"))
    }

    struct Line: Equatable { let text: String; var bad = false }

    /// Числа карточки. Причина последней ошибки идет отдельной строкой, см. [trouble].
    func lines(_ l: L) -> [Line] {
        var out = [Line(text: l.t("Подключено Mac: ", "Macs connected: ") + "\(macs)"), Line(text: l.t("Телефонов: ", "Phones: ") + "\(phones)")]
        for (sent, name) in [(push, l.t("Push за сутки: ", "Push in 24 hours: ")), (mail, l.t("Писем за сутки: ", "Emails in 24 hours: "))] {
            guard let sent else { continue }
            out.append(Line(text: name + "\(sent.sent)"))
            out.append(Line(text: l.t("Не ушло: ", "Failed: ") + "\(sent.failed)", bad: sent.failed > 0))
        }
        return out
    }

    /// Последняя ошибка из всех видов, "Push в 14:05: 404 Not Found".
    func trouble(_ l: L) -> String? {
        let kinds = [(push, "Push"), (mail, l.t("Письмо", "Email")), (notify, l.t("Уведомление о заявке", "Request notification"))]
        guard let last = kinds.filter({ ($0.0?.failed ?? 0) > 0 && $0.0?.error != nil }).max(by: { ($0.0?.at ?? 0) < ($1.0?.at ?? 0) }),
              let error = last.0?.error, let at = last.0?.at else { return nil }
        let time = Date(timeIntervalSince1970: at).formatted(.dateTime.hour().minute().locale(l.locale))
        return l.t("\(last.1) в \(time): ", "\(last.1) at \(time): ") + error
    }
}

struct RelayKeyList: Decodable, Equatable {
    /// Ретранслятор не пускает Mac без ключа (relay.py --require-key).
    var required: Bool
    var keys: [RelayKey]
    var requests: [RelayRequest]? = nil
    /// Пределы, которые ретранслятор дает новому ключу пользователя, если не выбрать другие.
    var defaults: RelayLimits? = nil
    /// Ретранслятор сам отправляет письмо с ключом, выданным по заявке (relay.py --mail-file).
    var mail: Bool? = nil
    var status: RelayStatus? = nil

    static func parse(_ text: String) -> RelayKeyList? {
        try? JSONDecoder().decode(RelayKeyList.self, from: Data(text.utf8))
    }
}

/// Только что выданный ключ. Показать его можно один раз: на ретрансляторе остается хеш.
struct IssuedRelayKey: Identifiable {
    let name: String
    let key: String
    let relay: String
    let shared: Bool
    /// Почта из заявки: письмо с ключом можно открыть сразу.
    var email: String? = nil
    /// Отправил ли письмо ретранслятор. nil: он этого не умеет или ключ выдан не по заявке.
    var mailed: Bool? = nil
    var id: String { key }
    /// Ключ администратора ставят на свои Mac, остальные отдают людям.
    var isForOthers: Bool { key.hasPrefix("amr_") }

    /// Что напечатала команда про письмо: строка перед ключом с ✓ или ✗ (libexec/agentmeister/lib/remote.py).
    static func mailed(_ output: String) -> Bool? {
        for line in output.split(separator: "\n") {
            if line.hasPrefix("✓") { return true }
            if line.hasPrefix("✗") { return false }
        }
        return nil
    }

    func mail(_ l: L) -> URL? {
        guard let email else { return nil }
        // все, кроме букв и цифр, кодируется: в почте из заявки может быть знак, который разобьет ссылку
        func safe(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        return URL(string: "mailto:\(safe(email))?subject=\(safe(l.t("Ключ доступа Agentmeister", "Your Agentmeister access key")))&body=\(safe(message(l)))")
    }

    static let androidApp = "https://github.com/kopylovis/agentmeister-mobile-releases/releases/latest/download/agentmeister.apk"

    /// Текст, который хозяин ретранслятора отправляет человеку.
    func message(_ l: L) -> String {
        let pick = shared ? l.t("Раскрой \"Ретранслятор\" и в строке с адресом нажми \"Общий\", если такая кнопка есть.", "Open Relay and press Shared in the address row if the button is there.")
            : l.t("Раскрой \"Ретранслятор\" и укажи адрес \(relay)", "Open Relay and enter the address \(relay)")
        return l.t("""
            Привет! Вот твой ключ к ретранслятору Agentmeister:
            \(key)

            1. На Mac открой Agentmeister › Настройки › Удаленный доступ.
            2. \(pick)
            3. В строке "Ключ ретранслятора" вставь ключ.
            4. Включи доступ и подключи телефон по QR.

            Приложение для iPhone ставится по ссылке TestFlight на https://remote.monoroh.com/ru/. Для Android скачай APK: \(Self.androidApp)

            Ключ только для тебя, никому его не передавай.
            """, """
            Hi! Here's your key to the Agentmeister relay:
            \(key)

            1. On the Mac open Agentmeister › Settings › Remote access.
            2. \(pick)
            3. Paste the key in the Relay key row.
            4. Turn access on and connect your phone with the QR code.

            The iPhone app installs from the TestFlight link on https://remote.monoroh.com. For Android, download the APK: \(Self.androidApp)

            The key is only for you, so please don't pass it on.
            """)
    }
}

/// Что делает лист ключа: выдать новый, выдать по заявке или поменять пределы выданного.
enum RelayKeyTask: Identifiable {
    case new, request(RelayRequest), edit(RelayKey)

    var id: String {
        switch self {
        case .new: return "new"
        case .request(let r): return "request-" + r.id
        case .edit(let k): return "edit-" + k.id
        }
    }

    func arguments(name: String, role: RelayRole, limits: RelayLimits) -> [String] {
        let options = role == .admin ? ["--admin"] : limits.arguments
        // имя последним и после --: начаться оно может с чего угодно
        switch self {
        case .new: return ["add"] + options + ["--", name]
        case .request(let r): return ["approve", r.id] + options
        // ключ Mac хозяина с пределами становится обычным и теряет свое место на полном ретрансляторе: без пределов и шлем без них
        case .edit(let k): return ["set", k.id, "--name=" + name] + (k.isAdmin || k.own == true && limits == .unlimited ? [] : limits.arguments)
        }
    }

    /// Пределы, с которых открывается форма. У ключа своего Mac их нет, и карточки там не выбраны.
    func limits(_ defaults: RelayLimits) -> RelayLimits {
        guard case .edit(let k) = self else { return defaults }
        return k.own == true ? .unlimited : k.limits ?? defaults
    }

    /// После сохранения ключ своего Mac станет обычным.
    func demotes(_ limits: RelayLimits) -> Bool {
        if case .edit(let k) = self { k.own == true && limits != .unlimited } else { false }
    }
}

/// Предложение убрать ключ администратора под Touch ID. Само ничего не меняется: Mac мог бы остаться без связи.
struct ProtectAdminRow: View {
    let l: L
    let relay: String
    let reload: () async -> Void
    @State private var busy = false
    @State private var error: String?

    var body: some View {
        SettingsRow(l.t("Ключ администратора под Touch ID", "Admin key under Touch ID"),
                    l.t("Сейчас этот Mac входит ключом, который управляет всеми ключами. Он останется под Touch ID, а входить Mac будет отдельным ключом без этих прав.",
                        "Right now this Mac logs in with the key that manages all keys. It will stay under Touch ID, and the Mac will log in with a separate key without those rights."),
                    titleFont: .system(size: 13, weight: .medium)) {
            Button(busy ? l.t("Перехожу…", "Switching…") : l.t("Убрать…", "Protect…")) {
                busy = true
                Task {
                    let problem = await RelayAdminKey.shared.protect(relay: relay, l)
                    error = problem.flatMap { $0.isEmpty ? nil : $0 }
                    await reload()
                    busy = false
                }
            }
            .buttonStyle(PillStyle(small: true)).disabled(busy)
        }
        if let error { Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
    }
}

/// Состояние ретранслятора над списком ключей: какая версия стоит, сколько подключено и уходят ли push и письма.
struct RelayStatusCard: View {
    let status: RelayStatus
    let l: L

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Circle().fill(status.failed > 0 ? Ink.amberDot : Ink.tealDot).frame(width: 8, height: 8)
                Text(verbatim: status.title(l)).font(.system(size: 13, weight: .medium))
                Spacer(minLength: 12)
                if let version = status.version {
                    Text(verbatim: l.t("версия ", "version ") + version).font(.system(size: 11)).foregroundStyle(Ink.muted)
                        .textSelection(.enabled).help(status.build ?? "")
                }
            }
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading), GridItem(.flexible(), alignment: .leading)], alignment: .leading, spacing: 4) {
                ForEach(Array(status.lines(l).enumerated()), id: \.offset) { _, line in
                    Text(verbatim: line.text).font(.system(size: 12)).monospacedDigit().foregroundStyle(line.bad ? Ink.amber : Ink.muted)
                }
            }
            if let trouble = status.trouble(l) {
                Text(verbatim: trouble).font(.system(size: 11)).foregroundStyle(Ink.amber).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 14).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.hairline))
    }
}

/// Кому хозяин ретранслятора дал к нему доступ: выдать ключ, посмотреть, кто подключался, поменять пределы, отозвать.
struct RelayKeysSection: View {
    let l: L
    let relay: String
    let shared: Bool
    /// Ключ администратора под Touch ID: без него список не посмотреть.
    var sealed = false
    @ObservedObject private var admin = RelayAdminKey.shared
    @State private var list: RelayKeyList?
    @State private var error: String?
    @State private var busy = false
    @State private var task: RelayKeyTask?
    @State private var issued: IssuedRelayKey?
    @State private var revoking: RelayKey?
    @State private var open = Demo.scene.hasPrefix("settings-remote-key")
    /// Правка на ходу: список, который запросили до нее, уже устарел.
    @State private var edits = 0
    @State private var failures = 0

    /// Перезапускает опрос, когда меняется ретранслятор или раздел раскрыли.
    private struct Poll: Equatable { let relay: String; let open: Bool; let locked: Bool }
    private var locked: Bool { sealed && admin.token(for: relay) == nil }

    private var summary: String {
        if locked { return l.t("под Touch ID", "under Touch ID") }
        guard let list else { return error == nil ? "" : l.t("не загрузились", "didn't load") }
        let keys = list.keys.isEmpty ? l.t("никому не выдано", "none issued") : l.count(list.keys.count, "ключ", "ключа", "ключей", "key", "keys")
        return waiting == 0 ? keys : keys + " · " + l.count(waiting, "заявка", "заявки", "заявок", "request", "requests")
    }
    private var waiting: Int { list?.requests?.count ?? 0 }

    var body: some View {
        FoldRow(title: l.t("Ключи к ретранслятору", "Relay keys"), summary: summary, attention: waiting > 0 || error != nil, open: $open) {
            HStack(alignment: .top, spacing: 16) {
                Text(l.t("Ключ администратора ставь только на свои Mac, с ним можно выдавать и отзывать ключи. Остальным подойдет ключ пользователя, твоих вкладок он не показывает.",
                         "Keep an admin key to your own Macs, it can issue and revoke keys. Other people need a user key, which doesn't show them your tabs."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if locked {
                    Button(l.t("Показать ключи…", "Show the keys…")) { unlock() }.buttonStyle(PillStyle(prominent: true, small: true)).disabled(busy)
                } else {
                    Button(l.t("Выдать ключ…", "Issue a key…")) { task = .new }.buttonStyle(PillStyle(small: true)).disabled(busy || list == nil)
                }
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
            }
            if locked {
                EmptyView()
            } else if let list {
                if let status = list.status { RelayStatusCard(status: status, l: l) }
                if !list.required {
                    Label(l.t("Сейчас ретранслятор пускает и без ключа, он запущен без --require-key", "The relay currently lets Macs in without a key, it runs without --require-key"),
                          systemImage: "lock.open").font(.system(size: 12)).foregroundStyle(Ink.amber)
                }
                ForEach(list.requests ?? []) { r in request(r) }
                ForEach(list.keys) { k in row(k) }
                if sealed, let token = admin.token(for: relay) {
                    HStack {
                        Text(l.t("Ключ администратора понадобится, чтобы управлять ключами с другого Mac.", "You'll need the admin key to manage keys from another Mac."))
                            .font(.system(size: 12)).foregroundStyle(Ink.muted)
                        Spacer(minLength: 12)
                        Button(l.t("Скопировать", "Copy")) { copy(token) }.buttonStyle(PillStyle(small: true))
                    }
                }
            } else if error == nil {
                ProgressView().controlSize(.small)
            }
        }
        .onDisappear { admin.lock() }
        .task(id: Poll(relay: relay, open: open, locked: locked)) {
            if locked {
                list = nil
                return
            }
            await load()
            // кто на связи и новые заявки: ретранслятор сам о них не сообщает
            while !Demo.active {
                do { try await Task.sleep(for: .seconds(open ? 5 : 30)) } catch { return }
                if !busy, NSApp.occlusionState.contains(.visible) { await load(quiet: true) }
            }
            guard let r = list?.requests?.first else { return }
            if Demo.scene == "settings-remote-key-new" { task = .request(r) }
            if Demo.scene == "settings-remote-key-limits" { task = list?.keys.last.map { .edit($0) } }
            if Demo.scene == "settings-remote-key-issued" {
                issued = IssuedRelayKey(name: r.email, key: "amr_Zk3p8Qw1Tn5Vb7Yc2Xd9Fg4Hj6Ks0La8Me1Nr3Ps5Qt", relay: relay, shared: true, email: r.email, mailed: true)
            }
        }
        .sheet(item: $task) { t in
            RelayKeyForm(task: t, defaults: list?.defaults ?? .standard, mails: list?.mail == true, l: l) { name, role, limits in
                await finish(t, name: name, role: role, limits: limits)
            }
        }
        .sheet(item: $issued) { RelayKeySheet(issued: $0, l: l) }
        .confirmationDialog(l.t("Отозвать ключ?", "Revoke the key?"), isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            presenting: revoking) { k in
            Button(l.t("Отозвать", "Revoke"), role: .destructive) { change(["revoke", k.id]) }
        } message: { k in
            Text(l.t("Все Mac с ключом \"\(k.name)\" отключатся сразу.", "Every Mac using the \"\(k.name)\" key disconnects right away.")
                + (k.isAdmin || k.own == true ? l.t(" Если это ключ этого Mac, он отключится тоже.", " If it's this Mac's key, this Mac disconnects too.") : ""))
        }
    }

    private func request(_ r: RelayRequest) -> some View {
        DeviceRow(icon: "envelope.badge", tint: Ink.amber, title: r.email, detail: r.about.isEmpty ? l.t("просит ключ", "asks for a key") : r.about) {
            Button(l.t("Выдать ключ…", "Issue a key…")) { task = .request(r) }.buttonStyle(PillStyle(prominent: true, small: true)).disabled(busy)
            DotsMenu(help: l.t("Что сделать с заявкой \(r.email)", "Actions for the request from \(r.email)")) {
                Button { copy(r.email) } label: { Label(l.t("Скопировать почту", "Copy the email"), systemImage: "doc.on.doc") }
                Divider()
                Button(role: .destructive) { change(["dismiss", r.id]) } label: { Label(l.t("Удалить заявку", "Remove the request"), systemImage: "trash") }
            }
            .disabled(busy)
        }
    }

    private func row(_ k: RelayKey) -> some View {
        DeviceRow(icon: k.isAdmin ? "key.fill" : "key", detail: k.subtitle(l)) {
            HStack(spacing: 8) {
                Text(verbatim: k.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                if k.isAdmin {
                    Text(l.t("админ", "admin")).font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.teal)
                        .padding(.horizontal, 8).frame(height: 18).background(Capsule().fill(Ink.tealChip))
                }
            }
        } actions: {
            DotsMenu(help: l.t("Что сделать с ключом \(k.name)", "Actions for the \(k.name) key")) {
                Button { task = .edit(k) } label: {
                    Label(k.isAdmin ? l.t("Переименовать…", "Rename…") : k.own == true ? l.t("Переименовать или изменить пределы…", "Rename or change the limits…")
                          : l.t("Изменить пределы…", "Change the limits…"), systemImage: "pencil")
                }
                Button { copy(k.name) } label: { Label(l.t("Скопировать имя", "Copy the name"), systemImage: "doc.on.doc") }
                Divider()
                Button(role: .destructive) { revoking = k } label: { Label(l.t("Отозвать ключ…", "Revoke the key…"), systemImage: "trash") }
            }
            .disabled(busy)
        }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func command(_ args: [String]) async -> (ok: Bool, text: String) {
        let key = sealed && admin.token(for: relay) != nil ? admin.opened : nil
        return await Task.detached(priority: .userInitiated) {
            if let key { return Backend.runWithInput(["remote", "keys", "--admin-stdin"] + args, input: key.input) }
            return Backend.runForText(["remote", "keys"] + args)
        }.value
    }

    private func unlock() {
        busy = true
        Task {
            let problem = await admin.unlock(relay: relay, l)
            error = problem.flatMap { $0.isEmpty ? nil : $0 }
            busy = false
        }
    }

    /// quiet: опрос по таймеру. Разовый сбой сети он не показывает, список остается прежним.
    private func load(quiet: Bool = false) async {
        if Demo.active {
            let now = Date().timeIntervalSince1970
            list = RelayKeyList(required: true, keys: [
                RelayKey(id: "0a1b2c3d", name: l.t("Мой MacBook", "My MacBook"), seen: now, online: 1, onlinePhones: 2, role: .admin),
                RelayKey(id: "1f2e3d4c", name: l.t("Анна, дизайн", "Anna, design"), seen: now, online: 1, onlinePhones: 1),
                RelayKey(id: "5b6a7988", name: "max@example.com", limits: RelayLimits(macs: 1, phones: 2, rate: 1_000_000)),
            ], requests: [RelayRequest(id: "9c8d7e6f", email: "kim@example.com",
                                       about: l.t("Пишу на Kotlin, хочу отвечать агентам с телефона в дороге", "Kotlin developer, I'd like to answer agents from my phone on the go"))], mail: true,
               status: RelayStatus(version: "1.84.1", build: "9f3c21ab", uptime: 6 * 86400 + 5400, macs: 3, phones: 5,
                                   push: .init(sent: 214, failed: 2, error: "HTTP 503", at: now - 3 * 3600), mail: .init(sent: 1, failed: 0)))
            return
        }
        let before = edits
        let r = await command(["--json"])
        guard before == edits, !Task.isCancelled else { return }
        let got = r.ok ? RelayKeyList.parse(r.text) : nil
        failures = got == nil ? failures + 1 : 0
        if let got, got != list { list = got }
        if quiet, got == nil, failures < 3 { return }
        error = got == nil ? (r.text.isEmpty ? l.t("Не получилось", "It didn't work") : r.text) : nil
    }

    /// Текст ошибки или nil: с ошибкой лист остается открытым.
    private func finish(_ t: RelayKeyTask, name: String, role: RelayRole, limits: RelayLimits) async -> String? {
        if Demo.active { return nil }
        let r = await command(t.arguments(name: name, role: role, limits: limits))
        guard r.ok else { return r.text.isEmpty ? l.t("Не получилось", "It didn't work") : r.text }
        edits += 1
        await load()
        if case .edit = t { return nil }
        guard let key = r.text.split(separator: "\n").last.map(String.init), key.hasPrefix("amr_") || key.hasPrefix("ama_") else { return r.text }
        var email: String?
        if case .request(let q) = t { email = q.email }
        let fresh = IssuedRelayKey(name: name, key: key, relay: relay, shared: shared, email: email, mailed: IssuedRelayKey.mailed(r.text))
        // второй лист macOS покажет, только когда закроется первый
        Task { try? await Task.sleep(for: .milliseconds(400)); issued = fresh }
        return nil
    }

    private func change(_ args: [String]) {
        guard !busy, !Demo.active else { return }
        busy = true
        Task {
            let r = await command(args)
            busy = false
            edits += 1
            await load()
            if !r.ok { error = r.text }
        }
    }
}

/// Имя, роль и пределы ключа.
struct RelayKeyForm: View {
    @Environment(\.dismiss) private var dismiss
    let task: RelayKeyTask
    let mails: Bool
    let l: L
    let save: (String, RelayRole, RelayLimits) async -> String?
    @State private var name: String
    @State private var role: RelayRole
    @State private var limits: RelayLimits
    @State private var busy = false
    @State private var error: String?
    @State private var tuning: Bool
    private let usual: RelayLimits

    init(task: RelayKeyTask, defaults: RelayLimits, mails: Bool = false, l: L, save: @escaping (String, RelayRole, RelayLimits) async -> String?) {
        (self.task, self.mails, self.l, self.save, usual) = (task, mails, l, save, defaults)
        var start = (name: "", role: RelayRole.user, limits: task.limits(defaults))
        switch task {
        case .new: break
        case .request(let r): start.name = r.email
        case .edit(let k): (start.name, start.role) = (k.name, k.isAdmin ? .admin : .user)
        }
        _name = State(initialValue: start.name)
        _role = State(initialValue: start.role)
        _limits = State(initialValue: start.limits)
        // пределы не из карточек сразу на виду
        _tuning = State(initialValue: start.limits != defaults && start.limits != .guest || Demo.scene == "settings-remote-key-limits")
    }

    private var editing: Bool { if case .edit = task { return true } else { return false } }
    private var fixedName: Bool { if case .request = task { return true } else { return false } }
    /// Ключ администратора письмом не уходит.
    private var sendsMail: Bool { mails && fixedName && role == .user }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(!editing ? l.t("Выдать ключ", "Issue a key") : role == .admin ? l.t("Переименовать ключ", "Rename the key") : l.t("Изменить ключ", "Edit the key"))
                .font(.system(size: 17, weight: .semibold))
            if fixedName {
                Text(verbatim: name).font(.system(size: 13, weight: .medium)).textSelection(.enabled)
            } else {
                TextField(l.t("Для кого, имя, почта или название Mac", "Who it's for, a name, an email or a Mac"), text: $name)
                    .textFieldStyle(.plain).font(.system(size: 13)).onSubmit(submit)
                    .padding(.horizontal, 14).frame(height: 34)
                    .background(Capsule().fill(Ink.field)).overlay(Capsule().strokeBorder(Ink.fieldBorder))
            }
            // роль видна по самому ключу, поэтому у выданного она не меняется
            if !editing || role == .user {
                HStack(spacing: 10) {
                    if usual != .guest { preset(l.t("Гость", "Guest"), "iphone", .guest) }
                    preset(l.t("Обычный", "Regular"), "key", usual)
                    if !editing {
                        card(l.t("Админ", "Admin"), "key.fill", [l.t("Без пределов,", "No limits,"), l.t("может выдавать", "can issue"), l.t("и отзывать ключи", "and revoke keys")], on: role == .admin) { role = .admin }
                    }
                }
                .fixedSize(horizontal: false, vertical: true)
            }
            if role == .admin {
                if !editing {
                    Text(l.t("Ставь такой ключ только на свои Mac. С ним можно отозвать и твой.", "Keep this key to your own Macs. It can revoke yours too."))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                }
            } else {
                tuner
                if task.demotes(limits) {
                    Label(l.t("С пределами этот ключ станет обычным: на полном ретрансляторе место этому Mac уже не держится.",
                              "With limits this becomes a regular key: a full relay no longer keeps a place for this Mac."), systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
                }
            }
            if sendsMail {
                Label(l.t("Ретранслятор сразу отправит письмо с ключом и инструкцией.", "The relay emails the key with instructions right away."), systemImage: "envelope")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled) }
            HStack(spacing: 8) {
                Spacer()
                Button(l.t("Отмена", "Cancel")) { dismiss() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
                Button(editing ? l.t("Сохранить", "Save") : sendsMail ? l.t("Выдать и отправить", "Issue and send") : l.t("Выдать ключ", "Issue key"), action: submit).buttonStyle(PillStyle(prominent: true))
                    .disabled(busy || trimmed.isEmpty).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520)
    }

    private func preset(_ title: String, _ icon: String, _ value: RelayLimits) -> some View {
        card(title, icon, value.lines(l), on: role == .user && limits == value) {
            role = .user
            limits = value
        }
    }

    private func card(_ title: String, _ icon: String, _ lines: [String], on: Bool, pick: @escaping () -> Void) -> some View {
        Button(action: pick) {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: icon).font(.system(size: 15)).foregroundStyle(on ? Ink.link : Ink.muted).frame(height: 18)
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text)
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(lines, id: \.self) { Text($0) }
                }
                .font(.system(size: 12)).foregroundStyle(on ? Ink.text2 : Ink.muted)
            }
            .padding(14).frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(RoundedRectangle(cornerRadius: 14).fill(on ? Ink.modeOnBg : Ink.card))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(on ? Ink.modeOnBorder : Ink.hairline))
        }
        .buttonStyle(.hover(14, .overlay))
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    @ViewBuilder
    private var tuner: some View {
        Button { withAnimation(.snappy(duration: 0.2)) { tuning.toggle() } } label: {
            HStack(spacing: 8) {
                Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).rotationEffect(.degrees(tuning ? 90 : 0)).frame(width: 12)
                Text(l.t("Настроить пределы", "Set the limits"))
            }
            .font(.system(size: 13)).foregroundStyle(Ink.text2).padding(.horizontal, 6).frame(height: 26)
        }
        .buttonStyle(.hover(8))
        if tuning {
            VStack(spacing: 10) {
                choice("Mac", $limits.macs, [1, 2, 3, 5, 10]) { String($0) }
                choice(l.t("Телефоны", "Phones"), $limits.phones, [1, 2, 4, 6, 10]) { String($0) }
                choice(l.t("Скорость, МБ/с", "Speed, MB/s"), $limits.rate, [500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000]) { RelayLimits.number($0, l) }
            }
            Text(l.t("Телефоны считаются вместе с другими Mac, которые ими управляют. Скорость одна на все устройства ключа.",
                     "Phones include other Macs that control these Macs. The speed is shared by all the key's devices.")
                + (editing ? l.t(" Скорость сменится сразу, а лишние подключенные устройства останутся до переподключения.",
                                 " The speed changes right away, and connected devices over the limit stay until they reconnect.") : ""))
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func choice(_ title: String, _ value: Binding<Int>, _ common: [Int], _ text: @escaping (Int) -> String) -> some View {
        HStack(spacing: 12) {
            Text(title).font(.system(size: 13)).frame(width: 104, alignment: .leading)
            // из терминала можно задать любое число, здесь оно тоже должно быть
            SegmentedCapsule(selection: value, options: Set(common + [value.wrappedValue]).subtracting([0]).sorted().map { ($0, text($0), nil) } + [(0, "∞", nil)])
                .font(.system(size: 12))
        }
        .accessibilityElement(children: .contain).accessibilityLabel(title)
    }

    private func submit() {
        guard !busy, !trimmed.isEmpty else { return }
        busy = true
        Task {
            error = await save(trimmed, role, limits)
            busy = false
            if error == nil { dismiss() }
        }
    }
}

struct RelayKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    let issued: IssuedRelayKey
    let l: L
    @State private var copied: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(l.t("Ключ для \(issued.name)", "Key for \(issued.name)")).font(.system(size: 17, weight: .semibold)).lineLimit(1).truncationMode(.middle)
            HStack(spacing: 14) {
                Text(issued.key).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true).frame(maxWidth: .infinity, alignment: .leading)
                copy(l.t("Скопировать", "Copy"), issued.key).buttonStyle(PillStyle(small: true))
            }
            .padding(14)
            .background(RoundedRectangle(cornerRadius: 14).fill(Ink.field))
            .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Ink.fieldBorder))
            Text(l.t("Второй раз ключ не показать. Если потеряется, выдай новый, а этот отзови.", "The key can't be shown again. If it gets lost, issue a new one and revoke this one."))
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            if let email = issued.email, let mailed = issued.mailed {
                Label(mailed ? l.t("Письмо на \(email) передано почтовому серверу. Сохрани ключ, пока человек не подтвердит, что оно дошло.",
                                   "The email to \(email) was handed to the mail server. Keep the key until they confirm it arrived.")
                          : l.t("Письмо на \(email) не ушло. Отправь ключ сам.", "The email to \(email) didn't go out. Send the key yourself."),
                      systemImage: mailed ? "paperplane" : "exclamationmark.triangle")
                    .font(.system(size: 12)).foregroundStyle(mailed ? Ink.teal : Ink.amber).fixedSize(horizontal: false, vertical: true)
            }
            if issued.shared, issued.isForOthers {
                Label(l.t("Приложение человек поставит сам: на iPhone из TestFlight, на Android из APK. Обе ссылки есть на remote.monoroh.com.",
                          "They install the app themselves: on an iPhone from TestFlight, on Android from the APK. Both links are on remote.monoroh.com."), systemImage: "iphone")
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                if issued.mailed != true, let mail = issued.mail(l) {
                    Button { NSWorkspace.shared.open(mail) } label: { Label(l.t("Написать письмо", "Write an email"), systemImage: "envelope") }
                        .buttonStyle(PillStyle(prominent: true))
                }
                if issued.isForOthers {
                    copy(l.t("Скопировать с инструкцией", "Copy with instructions"), issued.message(l)).buttonStyle(PillStyle(prominent: issued.email == nil && issued.mailed != true))
                }
                Spacer()
                Button(l.t("Готово", "Done")) { dismiss() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
            }
        }
        .padding(22)
        .frame(width: 560)
    }

    private func copy(_ title: String, _ text: String) -> some View {
        Button(copied == text ? l.t("Скопировано", "Copied") : title) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = text
        }
    }
}
