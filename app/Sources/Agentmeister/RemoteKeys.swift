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

    init(id: String, name: String, seen: Double = 0, online: Int = 0, onlinePhones: Int = 0, role: RelayRole = .user, limits: RelayLimits? = .standard) {
        (self.id, self.name, self.seen, self.online) = (id, name, seen, online)
        (self.onlinePhones, self.role, self.limits) = (onlinePhones, role, role == .user ? limits : nil)
    }

    private enum Keys: String, CodingKey { case id, name, added, seen, online, onlinePhones, role }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        added = try c.decodeIfPresent(Double.self, forKey: .added) ?? 0
        seen = try c.decodeIfPresent(Double.self, forKey: .seen) ?? 0
        online = try c.decodeIfPresent(Int.self, forKey: .online) ?? 0
        onlinePhones = try c.decodeIfPresent(Int.self, forKey: .onlinePhones)
        role = try c.decodeIfPresent(RelayRole.self, forKey: .role)
        // пределы лежат рядом с остальными полями ключа
        limits = role == .admin ? nil : try? RelayLimits(from: decoder)
    }

    var isAdmin: Bool { role == .admin }

    func subtitle(_ l: L) -> String { presence(l) + " · " + (limits.map { $0.text(l) } ?? l.t("без пределов", "no limits")) }

    private func presence(_ l: L) -> String {
        if online > 0 {
            return l.t("на связи, Mac: \(online), телефонов: \(onlinePhones ?? 0)", "online, Macs: \(online), phones: \(onlinePhones ?? 0)")
        }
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

    static func speed(_ rate: Int, _ l: L) -> String {
        let mb = (Double(rate) / 1_000_000).formatted(.number.precision(.fractionLength(0...2)).locale(Locale(identifier: l.t("ru", "en"))))
        return l.t("\(mb) МБ/с", "\(mb) MB/s")
    }

    func text(_ l: L) -> String {
        [macs == 0 ? l.t("Mac без предела", "any number of Macs") : l.t("до \(macs) Mac", macs == 1 ? "1 Mac" : "up to \(macs) Macs"),
         phones == 0 ? l.t("телефоны без предела", "any number of phones") : l.t("телефонов до \(phones)", phones == 1 ? "1 phone" : "up to \(phones) phones"),
         rate == 0 ? l.t("скорость без предела", "any speed") : Self.speed(rate, l)].joined(separator: ", ")
    }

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

struct RelayKeyList: Decodable, Equatable {
    /// Ретранслятор не пускает Mac без ключа (relay.py --require-key).
    var required: Bool
    var keys: [RelayKey]
    var requests: [RelayRequest]? = nil
    /// Пределы, которые ретранслятор дает новому ключу пользователя, если не выбрать другие.
    var defaults: RelayLimits? = nil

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
    var id: String { key }

    func mail(_ l: L) -> URL? {
        guard let email else { return nil }
        // все, кроме букв и цифр, кодируется: в почте из заявки может быть знак, который разобьет ссылку
        func safe(_ s: String) -> String { s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "" }
        return URL(string: "mailto:\(safe(email))?subject=\(safe(l.t("Ключ доступа Agentmeister", "Your Agentmeister access key")))&body=\(safe(message(l)))")
    }

    /// Текст, который хозяин ретранслятора отправляет человеку.
    func message(_ l: L) -> String {
        let pick = shared ? l.t("В строке «Ретранслятор» нажми «Общий».", "In the Relay row press Shared.")
            : l.t("В строке «Ретранслятор» укажи \(relay).", "In the Relay row enter \(relay).")
        return l.t("""
            Ключ доступа к ретранслятору Agentmeister:
            \(key)

            1. На Mac открой Agentmeister › Настройки › Удаленный доступ.
            2. \(pick)
            3. В строке «Ключ ретранслятора» нажми «Задать…» и вставь ключ.
            4. Включи доступ и подключи телефон по QR.

            Ключ только для тебя, не публикуй его.
            """, """
            Your access key to the Agentmeister relay:
            \(key)

            1. On the Mac open Agentmeister › Settings › Remote access.
            2. \(pick)
            3. In the Relay key row press Set… and paste the key.
            4. Turn access on and pair your phone with the QR code.

            The key is yours alone, don't publish it.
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
        case .edit(let k): return ["set", k.id, "--name=" + name] + (k.isAdmin ? [] : limits.arguments)
        }
    }
}

/// Кому хозяин ретранслятора дал к нему доступ: выдать ключ, посмотреть, кто подключался, поменять пределы, отозвать.
struct RelayKeysSection: View {
    let l: L
    let relay: String
    let shared: Bool
    @State private var list: RelayKeyList?
    @State private var error: String?
    @State private var busy = false
    @State private var task: RelayKeyTask?
    @State private var issued: IssuedRelayKey?
    @State private var revoking: RelayKey?

    var body: some View {
        GlassSection(spacing: 10) {
            HStack {
                Text(l.t("Ключи к ретранслятору", "Relay keys")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Button(l.t("Выдать ключ…", "Issue a key…")) { task = .new }.buttonStyle(PillStyle(small: true)).disabled(busy || list == nil)
            }
            Text(l.t("Ключ администратора для своих Mac: без пределов, и с него можно выдавать ключи. Ключ пользователя для других людей: число устройств и скорость выбираешь ты, твоих вкладок он не показывает.",
                     "An admin key is for your own Macs: no limits, and it can issue keys. A user key is for other people: you choose the number of devices and the speed, and it doesn't show them your tabs."))
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
            }
            if let list {
                if !list.required {
                    Label(l.t("Сейчас ретранслятор пускает и без ключа: он запущен без --require-key", "The relay currently lets Macs in without a key: it runs without --require-key"),
                          systemImage: "lock.open").font(.system(size: 12)).foregroundStyle(Ink.amber)
                }
                ForEach(list.requests ?? []) { r in request(r) }
                if list.keys.isEmpty {
                    Text(l.t("Пока никому не выдано.", "None issued yet.")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
                ForEach(list.keys) { k in row(k) }
            } else if error == nil {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: relay) {
            await load()
            if Demo.active, Demo.scene == "settings-remote-key-new", let r = list?.requests?.first { task = .request(r) }
        }
        .sheet(item: $task) { t in
            RelayKeyForm(task: t, defaults: list?.defaults ?? .standard, l: l) { name, role, limits in
                await finish(t, name: name, role: role, limits: limits)
            }
        }
        .sheet(item: $issued) { RelayKeySheet(issued: $0, l: l) }
        .confirmationDialog(l.t("Отозвать ключ?", "Revoke the key?"), isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            presenting: revoking) { k in
            Button(l.t("Отозвать", "Revoke"), role: .destructive) { change(["revoke", k.id]) }
        } message: { k in
            Text(l.t("Все Mac с ключом «\(k.name)» отключатся сразу.", "Every Mac using the “\(k.name)” key disconnects right away.")
                + (k.isAdmin ? l.t(" Если это ключ этого Mac, он отключится тоже.", " If it's this Mac's key, this Mac disconnects too.") : ""))
        }
    }

    private func request(_ r: RelayRequest) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image(systemName: "envelope.badge").foregroundStyle(Ink.amber).frame(width: 18).padding(.top, 2)
            VStack(alignment: .leading, spacing: 2) {
                Text(verbatim: r.email).font(.system(size: 13, weight: .medium)).lineLimit(1).textSelection(.enabled)
                Text(verbatim: r.about.isEmpty ? l.t("просит ключ", "asks for a key") : r.about)
                    .font(.system(size: 12)).foregroundStyle(Ink.text2).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(l.t("Удалить", "Remove")) { change(["dismiss", r.id]) }.buttonStyle(PillStyle(small: true)).disabled(busy)
            Button(l.t("Выдать ключ…", "Issue a key…")) { task = .request(r) }.buttonStyle(PillStyle(prominent: true, small: true)).disabled(busy)
        }
    }

    private func row(_ k: RelayKey) -> some View {
        HStack(spacing: 10) {
            Image(systemName: k.isAdmin ? "key.fill" : "key").foregroundStyle(Ink.muted).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 8) {
                    Text(verbatim: k.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                    if k.isAdmin { Chip(background: Ink.tealChip, foreground: Ink.teal) { Text(l.t("админ", "admin")) } }
                }
                Text(k.subtitle(l)).font(.system(size: 11)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(l.t("Изменить…", "Edit…")) { task = .edit(k) }.buttonStyle(PillStyle(small: true)).disabled(busy)
            Button(l.t("Отозвать", "Revoke")) { revoking = k }.buttonStyle(PillStyle(small: true)).disabled(busy)
        }
    }

    private func command(_ args: [String]) async -> (ok: Bool, text: String) {
        await Task.detached(priority: .userInitiated) { Backend.runForText(["remote", "keys"] + args) }.value
    }

    private func load() async {
        if Demo.active {
            let now = Date().timeIntervalSince1970
            list = RelayKeyList(required: true, keys: [
                RelayKey(id: "0a1b2c3d", name: l.t("Мой MacBook", "My MacBook"), seen: now, online: 1, onlinePhones: 2, role: .admin),
                RelayKey(id: "1f2e3d4c", name: l.t("Анна, дизайн", "Anna, design"), seen: now, online: 1, onlinePhones: 1),
                RelayKey(id: "5b6a7988", name: "max@example.com", limits: RelayLimits(macs: 1, phones: 2, rate: 1_000_000)),
            ], requests: [RelayRequest(id: "9c8d7e6f", email: "kim@example.com",
                                       about: l.t("Пишу на Kotlin, хочу отвечать агентам с телефона в дороге", "Kotlin developer, I'd like to answer agents from my phone on the go"))])
            return
        }
        let r = await command(["--json"])
        let got = r.ok ? RelayKeyList.parse(r.text) : nil
        if let got { list = got }
        error = got == nil ? (r.text.isEmpty ? l.t("Не получилось", "It didn't work") : r.text) : nil
    }

    /// Текст ошибки или nil: с ошибкой лист остается открытым.
    private func finish(_ t: RelayKeyTask, name: String, role: RelayRole, limits: RelayLimits) async -> String? {
        if Demo.active { return nil }
        let r = await command(t.arguments(name: name, role: role, limits: limits))
        guard r.ok else { return r.text.isEmpty ? l.t("Не получилось", "It didn't work") : r.text }
        await load()
        if case .edit = t { return nil }
        guard let key = r.text.split(separator: "\n").last.map(String.init), key.hasPrefix("amr_") || key.hasPrefix("ama_") else { return r.text }
        var email: String?
        if case .request(let q) = t { email = q.email }
        let fresh = IssuedRelayKey(name: name, key: key, relay: relay, shared: shared, email: email)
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
            await load()
            if !r.ok { error = r.text }
        }
    }
}

/// Имя, роль и пределы ключа.
struct RelayKeyForm: View {
    @Environment(\.dismiss) private var dismiss
    let task: RelayKeyTask
    let l: L
    let save: (String, RelayRole, RelayLimits) async -> String?
    @State private var name: String
    @State private var role: RelayRole
    @State private var limits: RelayLimits
    @State private var busy = false
    @State private var error: String?

    init(task: RelayKeyTask, defaults: RelayLimits, l: L, save: @escaping (String, RelayRole, RelayLimits) async -> String?) {
        (self.task, self.l, self.save) = (task, l, save)
        var start = (name: "", role: RelayRole.user, limits: defaults)
        switch task {
        case .new: break
        case .request(let r): start.name = r.email
        case .edit(let k): start = (k.name, k.isAdmin ? .admin : .user, k.limits ?? defaults)
        }
        _name = State(initialValue: start.name)
        _role = State(initialValue: start.role)
        _limits = State(initialValue: start.limits)
    }

    private var editing: Bool { if case .edit = task { return true } else { return false } }
    private var fixedName: Bool { if case .request = task { return true } else { return false } }
    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(editing ? l.t("Изменить ключ", "Edit the key") : l.t("Выдать ключ", "Issue a key")).font(.system(size: 17, weight: .semibold))
            if fixedName {
                Text(verbatim: name).font(.system(size: 13, weight: .medium)).textSelection(.enabled)
            } else {
                TextField(l.t("Для кого: имя, почта или название Mac", "Who it's for: a name, an email or a Mac"), text: $name)
                    .textFieldStyle(.roundedBorder).onSubmit(submit)
            }
            // роль видна по самому ключу, поэтому у выданного она не меняется
            if !editing {
                HStack(spacing: 8) {
                    Button(l.t("Пользователь", "User")) { role = .user }.buttonStyle(ChipStyle(on: role == .user))
                    Button(l.t("Администратор", "Admin")) { role = .admin }.buttonStyle(ChipStyle(on: role == .admin))
                }
            }
            if role == .admin {
                Text(l.t("Без пределов. С этим ключом можно выдавать и отзывать любые ключи, поэтому ставь его только на свои Mac.",
                         "No limits. This key can issue and revoke any other key, so keep it to your own Macs."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 10) {
                    choice(l.t("Mac на связи", "Macs online"), $limits.macs, [1, 2, 3, 5, 10]) { String($0) }
                    choice(l.t("Телефонов и других Mac, которые ими управляют", "Phones and other Macs controlling them"), $limits.phones, [1, 2, 4, 6, 10]) { String($0) }
                    choice(l.t("Скорость на весь ключ", "Speed for the whole key"), $limits.rate, [500_000, 1_000_000, 2_000_000, 5_000_000, 10_000_000]) { RelayLimits.speed($0, l) }
                }
                if editing {
                    Text(l.t("Скорость меняется сразу. Уже подключенные устройства сверх нового предела останутся до переподключения.",
                             "The speed changes right away. Devices already connected over a new limit stay until they reconnect."))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                }
            }
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled) }
            HStack {
                Spacer()
                Button(l.t("Отмена", "Cancel")) { dismiss() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
                Button(editing ? l.t("Сохранить", "Save") : l.t("Выдать ключ", "Issue key"), action: submit).buttonStyle(PillStyle(prominent: true))
                    .disabled(busy || trimmed.isEmpty).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 460)
    }

    private func choice(_ title: String, _ value: Binding<Int>, _ common: [Int], _ text: @escaping (Int) -> String) -> some View {
        HStack {
            Text(title).font(.system(size: 13)).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Picker(title, selection: value) {
                // из терминала можно задать любое число, в списке оно тоже должно быть
                ForEach(Set(common + [value.wrappedValue]).subtracting([0]).sorted(), id: \.self) { Text(text($0)).tag($0) }
                Divider()
                Text(l.t("без предела", "no limit")).tag(0)
            }
            .labelsHidden().fixedSize()
        }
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
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Ключ для: \(issued.name)", "Key for \(issued.name)")).font(.system(size: 17, weight: .semibold))
            Text(l.t("Скопируй его сейчас: второй раз ключ не показать. Потеряется, выдай новый, а этот отзови.",
                     "Copy it now: it can't be shown again. If it gets lost, issue a new one and revoke this one."))
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            Text(issued.key).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
            HStack(spacing: 8) {
                copy(l.t("Скопировать ключ", "Copy key"), issued.key)
                copy(l.t("Скопировать с инструкцией", "Copy with instructions"), issued.message(l))
                if let mail = issued.mail(l) {
                    Button(l.t("Написать письмо", "Write an email")) { NSWorkspace.shared.open(mail) }.buttonStyle(PillStyle(small: true))
                }
                Spacer()
                Button(l.t("Готово", "Done")) { dismiss() }.buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 600)
    }

    private func copy(_ title: String, _ text: String) -> some View {
        Button(copied == text ? l.t("Скопировано", "Copied") : title) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
            copied = text
        }
        .buttonStyle(PillStyle(small: true))
    }
}
