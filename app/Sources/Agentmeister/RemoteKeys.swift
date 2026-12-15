import SwiftUI

/// Ключ доступа к своему ретранслятору, как его показывает `agentmeister remote keys --json`.
struct RelayKey: Decodable, Identifiable, Equatable {
    let id: String
    var name: String
    var added: Double = 0
    /// Когда Mac с этим ключом подключался последний раз, 0 если ни разу.
    var seen: Double = 0
    /// Сколько Mac с этим ключом на связи.
    var online: Int = 0

    func subtitle(_ l: L) -> String {
        if online > 0 { return l.t("на связи, Mac: \(online)", "online, Macs: \(online)") }
        guard seen > 0 else { return l.t("еще не подключался", "hasn't connected yet") }
        let day = Date(timeIntervalSince1970: seen).formatted(.dateTime.day().month().year().locale(Locale(identifier: l.t("ru", "en"))))
        return l.t("последний раз \(day)", "last seen \(day)")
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
            3. В строке «Ключ или токен ретранслятора» нажми «Задать…» и вставь ключ.
            4. Включи доступ и подключи телефон по QR.

            Ключ только для тебя, не публикуй его.
            """, """
            Your access key to the Agentmeister relay:
            \(key)

            1. On the Mac open Agentmeister › Settings › Remote access.
            2. \(pick)
            3. In the Relay key or token row press Set… and paste the key.
            4. Turn access on and pair your phone with the QR code.

            The key is yours alone, don't publish it.
            """)
    }
}

/// Кому хозяин ретранслятора дал к нему доступ: выдать ключ, посмотреть, кто подключался, отозвать.
struct RelayKeysSection: View {
    let l: L
    let relay: String
    let shared: Bool
    @State private var list: RelayKeyList?
    @State private var error: String?
    @State private var name = ""
    @State private var busy = false
    @State private var issued: IssuedRelayKey?
    @State private var revoking: RelayKey?

    var body: some View {
        GlassSection(spacing: 10) {
            HStack {
                Text(l.t("Ключи к ретранслятору", "Relay keys")).font(.system(size: 13, weight: .semibold))
                Spacer()
                TextField(l.t("Кому, например имя или почта", "Who it's for, a name or an email"), text: $name)
                    .textFieldStyle(.roundedBorder).frame(width: 230).onSubmit(issue)
                Button(l.t("Выдать ключ", "Issue key"), action: issue).buttonStyle(PillStyle(small: true))
                    .disabled(busy || trimmed.isEmpty)
            }
            Text(l.t("Ключ дает другому человеку пользоваться твоим ретранслятором со своими Mac и телефонами. Твои вкладки он не видит.",
                     "A key lets someone else use your relay with their own Macs and phones. It doesn't show them your tabs."))
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
            }
            if let list {
                if !list.required {
                    Label(l.t("Сейчас ретранслятор пускает и без ключа: он запущен без --require-key", "The relay currently lets Macs in without a key: it runs without --require-key"),
                          systemImage: "lock.open").font(.system(size: 12)).foregroundStyle(Ink.amber)
                }
                ForEach(list.requests ?? []) { r in
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "envelope.badge").foregroundStyle(Ink.amber).frame(width: 18).padding(.top, 2)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: r.email).font(.system(size: 13, weight: .medium)).lineLimit(1).textSelection(.enabled)
                            Text(verbatim: r.about.isEmpty ? l.t("просит ключ", "asks for a key") : r.about)
                                .font(.system(size: 12)).foregroundStyle(Ink.text2).fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button(l.t("Удалить", "Remove")) { dismissRequest(r) }.buttonStyle(PillStyle(small: true)).disabled(busy)
                        Button(l.t("Выдать ключ", "Issue key")) { approve(r) }.buttonStyle(PillStyle(prominent: true, small: true)).disabled(busy)
                    }
                }
                if list.keys.isEmpty {
                    Text(l.t("Пока никому не выдано.", "None issued yet.")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
                ForEach(list.keys) { k in
                    HStack(spacing: 10) {
                        Image(systemName: "key").foregroundStyle(Ink.muted).frame(width: 18)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(k.name).font(.system(size: 13, weight: .medium)).lineLimit(1)
                            Text(k.subtitle(l)).font(.system(size: 11)).foregroundStyle(Ink.muted)
                        }
                        Spacer()
                        Button(l.t("Отозвать", "Revoke")) { revoking = k }.buttonStyle(PillStyle(small: true)).disabled(busy)
                    }
                }
            } else if error == nil {
                ProgressView().controlSize(.small)
            }
        }
        .task(id: relay) { await load() }
        .sheet(item: $issued) { RelayKeySheet(issued: $0, l: l) }
        .confirmationDialog(l.t("Отозвать ключ?", "Revoke the key?"), isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            presenting: revoking) { k in
            Button(l.t("Отозвать", "Revoke"), role: .destructive) { revoke(k) }
        } message: { k in
            Text(l.t("Все Mac с ключом «\(k.name)» отключатся сразу.", "Every Mac using the “\(k.name)” key disconnects right away."))
        }
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func command(_ args: [String]) async -> (ok: Bool, text: String) {
        await Task.detached(priority: .userInitiated) { Backend.runForText(["remote", "keys"] + args) }.value
    }

    private func load() async {
        if Demo.active {
            let now = Date().timeIntervalSince1970
            list = RelayKeyList(required: true, keys: [
                RelayKey(id: "1f2e3d4c", name: l.t("Анна, дизайн", "Anna, design"), seen: now, online: 1),
                RelayKey(id: "5b6a7988", name: "max@example.com"),
            ], requests: [RelayRequest(id: "9c8d7e6f", email: "kim@example.com",
                                       about: l.t("Пишу на Kotlin, хочу отвечать агентам с телефона в дороге", "Kotlin developer, I'd like to answer agents from my phone on the go"))])
            return
        }
        let r = await command(["--json"])
        let got = r.ok ? RelayKeyList.parse(r.text) : nil
        if let got { list = got }
        error = got == nil ? (r.text.isEmpty ? l.t("Не получилось", "It didn't work") : r.text) : nil
    }

    private func issue() {
        guard !trimmed.isEmpty, !busy, !Demo.active else { return }
        let who = trimmed
        issue(["add", who], name: who) { name = "" }
    }

    private func approve(_ r: RelayRequest) {
        guard !busy, !Demo.active else { return }
        issue(["approve", r.id], name: r.email, email: r.email)
    }

    private func dismissRequest(_ r: RelayRequest) {
        guard !busy, !Demo.active else { return }
        busy = true
        Task {
            let got = await command(["dismiss", r.id])
            busy = false
            await load()
            if !got.ok { error = got.text }
        }
    }

    private func issue(_ args: [String], name who: String, email: String? = nil, done: @escaping () -> Void = {}) {
        busy = true
        Task {
            let r = await command(args)
            busy = false
            guard r.ok, let key = r.text.split(separator: "\n").last.map(String.init), key.hasPrefix("amr_") else {
                error = r.text.isEmpty ? l.t("Не получилось", "It didn't work") : r.text
                return
            }
            done()
            issued = IssuedRelayKey(name: who, key: key, relay: relay, shared: shared, email: email)
            await load()
        }
    }

    private func revoke(_ k: RelayKey) {
        busy = true
        Task {
            let r = await command(["revoke", k.id])
            busy = false
            await load()
            if !r.ok { error = r.text }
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
