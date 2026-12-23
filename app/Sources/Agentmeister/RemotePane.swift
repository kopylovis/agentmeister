import SwiftUI
import UniformTypeIdentifiers

/// Поля с адресами ретранслятора и ссылки в QR. Пока их не правят, они идут за настройками: кнопка сохраняет оба сразу, и
/// устаревший адрес в одном увел бы Mac на прежний ретранслятор.
struct RelayAddresses: Equatable {
    var relay = "", page = ""
    private var saved = ["", ""]

    var edited: Bool { saved != [relay, page] }

    /// Адреса в настройках поменялись. Поле, которое правят, не трогаем, второе идет за настройками и тогда.
    mutating func follow(relay: String?, page: String?) {
        let fresh = [relay ?? "", page ?? ""]
        if self.relay == saved[0] { self.relay = fresh[0] }
        if self.page == saved[1] { self.page = fresh[1] }
        saved = fresh
    }

    /// Эти адреса сохранены. Настройки могли записать их чуть иначе, и поля это возьмут.
    mutating func stored(_ sent: RelayAddresses) { saved = [sent.relay, sent.page] }
}

/// Настройки удаленного доступа с телефона (remote/PROTOCOL.md): ретранслятор, адрес ссылки в QR, токен,
/// сопряжение по QR с вводом кода и список телефонов. Изменения идут командами agentmeister remote, мост
/// (RemoteBridge) подхватывает их сам.
struct RemotePane: View {
    @EnvironmentObject var settings: SettingsState
    @ObservedObject private var bridge = RemoteBridge.shared
    private var backend: Backend { Backend.main! }
    let data: SettingsData?
    let reload: () async -> Void
    @State private var addresses = RelayAddresses()
    @State private var error: String?
    @State private var secret: SecretRequest?
    @State private var pickingPushKey = false
    @State private var pairingOpen = Demo.active && Demo.scene.hasPrefix("remote-pair")
    @State private var pairKind = Demo.scene == "remote-pair-mac" ? PairKind.mac : .phone
    @State private var relayOpen = false
    @State private var pushOpen = false
    @State private var revoking: SettingsData.Remote.Phone?
    @State private var renaming: SettingsData.Remote.Phone?
    /// Устройство, у которого раскрыт журнал.
    @State private var journal: String?
    @ObservedObject private var macs = RemoteMacMode.shared
    @Environment(\.openWindow) private var openWindow
    @AppStorage(RemoteWeb.enabledKey) private var webOn = false

    var l: L { L(settings.state.lang) }

    private func run(_ args: [String], done: @escaping () -> Void = {}) {
        Task {
            let r = await Task.detached(priority: .userInitiated) { Backend.runForText(args) }.value
            error = r.ok ? nil : (r.text.isEmpty ? l.t("Не получилось", "It didn't work") : r.text)
            if r.ok { done() }
            // отозванное устройство теряет связь сразу, а не при следующем опросе
            bridge.poll()
            await reload()
        }
    }

    private func row<Control: View>(_ title: String, _ sub: String? = nil, @ViewBuilder control: @escaping () -> Control) -> some View {
        SettingsRow(title, sub, titleFont: .system(size: 13, weight: .medium), control: control)
    }

    private func pair(_ kind: PairKind) {
        pairKind = kind
        bridge.startPairing()
        pairingOpen = true
    }

    var body: some View {
        PaneTitle(l.t("Удаленный доступ", "Remote access"))
        if let r = data?.remote {
            access(r)
            devices(r)
            GlassSection {
                row(l.t("Браузер через proxy этого Mac", "Browser through this Mac's proxy"),
                    l.t("Ссылки из вкладок на телефоне и другом Mac открываются с адреса подписки и с его часовым поясом, пока этот Mac на связи.",
                        "Links from tabs on the phone and another Mac open from the subscription's address and time zone while this Mac is online.")) {
                    Toggle("", isOn: $webOn).toggleStyle(.switch).labelsHidden()
                        .accessibilityLabel(l.t("Браузер через proxy этого Mac", "Browser through this Mac's proxy"))
                }
            }
            VStack(spacing: 0) {
                FoldRow(title: l.t("Ретранслятор", "Relay"), summary: relaySummary(r), attention: !hasKey(r), open: $relayOpen) { relayRows(r) }
                // выдавать ключи может только токен или ключ администратора
                if r.token || r.adminSealed == true, let relay = r.relay {
                    Divider().padding(.horizontal, 20)
                    RelayKeysSection(l: l, relay: relay, shared: r.shared == true, sealed: !r.token).id("relay-keys")
                }
                Divider().padding(.horizontal, 20)
                FoldRow(title: l.t("Push и ключ Mac", "Push and the Mac key"), summary: pushSummary(r), open: $pushOpen) { pushRows(r) }
            }
            .padding(.vertical, 6)
            .glassEffect(.regular, in: .rect(cornerRadius: 20))
        } else {
            ProgressView()
        }
    }

    private func hasKey(_ r: SettingsData.Remote) -> Bool { r.token || r.accessKey == true }

    // MARK: Схема

    private func access(_ r: SettingsData.Remote) -> some View {
        GlassSection(spacing: 20) {
            HStack(spacing: 24) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(statusTitle).font(.system(size: 15, weight: .semibold))
                    Text(statusDetail ?? l.t("К сервисам ИИ ходит только Mac, своим маршрутом. Они не видят ни телефон, ни его адрес.",
                                             "Only the Mac talks to the AI services, on its own route. They never see the phone or its address."))
                        .font(.system(size: 12)).foregroundStyle(statusDetail == nil ? Ink.muted : Ink.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HeaderSwitch(label: l.t("Удаленный доступ", "Remote access"), on: r.enabled) { run(["remote", $0 ? "on" : "off"]) }
            }
            RemoteScheme(mac: bridge.status, relay: r.relay.map(Self.host) ?? l.t("не выбран", "not chosen"),
                         key: keyShort(r.key), phones: r.phones.count { !$0.isMac }, macs: r.phones.count { $0.isMac }, live: bridge.live, l: l)
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
            }
        }
    }

    private static func host(_ url: String) -> String { URL(string: url)?.host() ?? url }

    private var statusTitle: String {
        switch bridge.status {
        case .off: return l.t("Доступ выключен", "Access is off")
        case .incomplete: return l.t("Не хватает адреса или ключа", "The address or the key is missing")
        case .connecting: return l.t("Подключаюсь к ретранслятору", "Connecting to the relay")
        case .online: return l.t("Доступ включен", "Access is on")
        case .offline: return l.t("Нет связи с ретранслятором", "No relay connection")
        case .keyError: return l.t("Ключ Mac не открывается", "The Mac key doesn't open")
        }
    }

    private var statusDetail: String? {
        switch bridge.status {
        case .incomplete:
            return l.t("Укажи их ниже в строке \"Ретранслятор\".", "Fill them in below, under Relay.")
        case .offline(let code?) where code == 4409:
            return l.t("Ящик уже занят другим подключением этого Mac. Связь восстановится сама.", "The mailbox is held by another connection of this Mac. It reconnects by itself.")
        case .offline(let code?) where code == 4403:
            return data?.remote.map(hasKey) == true
                ? l.t("Ключ не подошел или отозван. Новый выдает хозяин ретранслятора.", "The key is wrong or revoked. The relay's owner issues a new one.")
                : l.t("Этому ретранслятору нужен ключ от его хозяина. Вставь его ниже в строке \"Ретранслятор\".", "This relay needs a key from its owner. Paste it below, under Relay.")
        case .offline(let code?) where code == 4429:
            return l.t("На ретрансляторе нет мест или с этим ключом подключено слишком много Mac.", "The relay is full, or too many Macs use this key.")
        case .offline(let code?) where code == 4401:
            return l.t("Ретранслятор не принял токен.", "The relay rejected the token.")
        case .offline:
            return l.t("Ретранслятор недоступен, повтор каждые несколько секунд.", "The relay is unreachable, retrying every few seconds.")
        case .keyError:
            return l.t("Папку перенесли с другого Mac? Ключ Secure Enclave работает только на своем Mac.", "Was the folder copied from another Mac? A Secure Enclave key only works on its own Mac.")
        case .off, .connecting, .online:
            return nil
        }
    }

    // MARK: Устройства

    private func devices(_ r: SettingsData.Remote) -> some View {
        GlassSection(spacing: 12) {
            HStack {
                SettingsHeading(l.t("Устройства", "Devices"))
                Spacer()
                connectMenu
            }
            if r.phones.isEmpty, macs.macs.isEmpty, !macs.listBroken {
                Text(l.t("Пока никого. Телефон подключается по QR, другой Mac по ссылке.", "No one yet. A phone connects with a QR code, another Mac with a link."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            ForEach(r.phones) { p in
                DeviceRow(icon: p.isMac ? "laptopcomputer" : "iphone", title: p.title(l), detail: p.subtitle(l, online: bridge.livePhones.contains(p.id)),
                          warning: p.isOutdated ? l.t("Обнови приложение на этом телефоне: часть кнопок на нем может не работать", "Update the app on this phone, some of its buttons may not work") : nil) {
                    accessMenu(p)
                    Button { withAnimation(.snappy(duration: 0.2)) { journal = journal == p.id ? nil : p.id } } label: {
                        Label(l.t("Журнал \(p.title(l))", "Journal of \(p.title(l))"), systemImage: "list.bullet")
                    }
                    .buttonStyle(ChipStyle(iconOnly: true)).help(l.t("Что делали с этого устройства", "What was done from this device"))
                    DotsMenu(help: l.t("Что сделать с \(p.title(l))", "Actions for \(p.title(l))")) {
                        Button { renaming = p } label: { Label(l.t("Переименовать…", "Rename…"), systemImage: "pencil") }
                        Divider()
                        Button(role: .destructive) { revoking = p } label: { Label(l.t("Отозвать доступ…", "Revoke access…"), systemImage: "trash") }
                    }
                }
                if journal == p.id { DeviceJournal(phone: p.id, changed: bridge.journalChanged, l: l) }
            }
            OtherMacRows(l: l)
        }
        // другой Mac назвался, новое устройство сопрягли из другого окна
        .onChange(of: bridge.phones) { Task { await reload() } }
        .sheet(item: $renaming) { p in
            RenameDeviceSheet(current: p.name ?? "", fallback: p.device ?? "", l: l) { name in
                let r = await Task.detached(priority: .userInitiated) { Backend.runForText(["remote", "rename", p.id, name]) }.value
                // список держит и мост: пусть перечитает его раньше, чем запишет свой
                bridge.poll()
                await reload()
                return r.ok ? nil : (r.text.isEmpty ? l.t("Не получилось", "It didn't work") : r.text)
            }
        }
        .sheet(item: $secret) { SecretSheet(request: $0, l: l) { Task { await reload() } } }
        .sheet(isPresented: $pairingOpen, onDismiss: {
            if case .paired = bridge.pairing {} else { bridge.cancelPairing() }
            Task { await reload() }
        }) {
            RemotePairSheet(bridge: bridge, l: l, kind: pairKind)
        }
        .confirmationDialog(l.t("Отозвать доступ?", "Revoke access?"), isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            presenting: revoking) { p in
            Button(l.t("Отозвать", "Revoke"), role: .destructive) { run(["remote", "forget", p.id]) }
        } message: { p in
            Text(l.t("\(p.title(l)) потеряет доступ сразу. Подключить его снова можно новым кодом.",
                     "\(p.title(l)) loses access right away. You can connect it again with a new code."))
        }
        // «Общий», терминал или другое окно настроек: адрес поменялся не из этих полей
        .onChange(of: [r.relay, r.page], initial: true) { addresses.follow(relay: r.relay, page: r.page) }
        .onAppear {
            // без ключа подключиться нельзя, поэтому строка, где его задают, сразу раскрыта
            relayOpen = !hasKey(r) || Demo.scene == "settings-remote-details"
            pushOpen = Demo.scene == "settings-remote-details"
            if Demo.scene == "settings-remote-rename" { renaming = r.phones.last }
            if Demo.scene == "settings-remote" { journal = r.phones.first?.id }
        }
    }

    /// Что устройству разрешено. Новый уровень действует сразу: мост закрывает его канал, и оно входит заново.
    private func accessMenu(_ p: SettingsData.Remote.Phone) -> some View {
        let now = p.access ?? .all
        return Menu {
            ForEach(RemoteAccess.allCases, id: \.self) { level in
                Button { if level != now { run(["remote", "access", p.id, level.rawValue]) } } label: {
                    if level == now { Label(level.title(l), systemImage: "checkmark") } else { Text(level.title(l)) }
                    Text(level.detail(l))
                }
            }
        } label: {
            HStack(spacing: 6) {
                Text(now.title(l))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(PillStyle(small: true)).fixedSize()
        .help(l.t("Что разрешено этому устройству", "What this device may do"))
    }

    private var connectMenu: some View {
        let ready = bridge.status == .online || Demo.active
        return Menu {
            Section(ready ? l.t("Доступ к этому Mac", "Access to this Mac") : l.t("Доступ к этому Mac, нужна связь с ретранслятором", "Access to this Mac, needs the relay connection")) {
                Button { pair(.phone) } label: { Label(l.t("Телефон по QR…", "Phone by QR code…"), systemImage: "iphone") }.disabled(!ready)
                Button { pair(.mac) } label: { Label(l.t("Другой Mac по ссылке…", "Another Mac by link…"), systemImage: "laptopcomputer") }.disabled(!ready)
            }
            Section(l.t("Доступ с этого Mac", "Access from this Mac")) {
                Button {
                    macs.showPairing = true
                    openWindow(id: "main")
                    Workspace.bringMainWindowForward()
                } label: { Label(l.t("Управлять другим Mac…", "Control another Mac…"), systemImage: "display") }
                .disabled(macs.listBroken)
            }
        } label: {
            HStack(spacing: 8) {
                Text(l.t("Подключить", "Connect"))
                Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
            }
        }
        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(PillStyle(prominent: true, small: true)).fixedSize()
    }

    // MARK: Ретранслятор, push и ключ Mac

    private func relaySummary(_ r: SettingsData.Remote) -> String {
        let place = r.shared == true ? l.t("общий", "shared") : r.relay.map(Self.host) ?? l.t("не выбран", "not chosen")
        let key = r.token ? l.t("ключ администратора", "admin key") : r.adminSealed == true ? l.t("ключ администратора под Touch ID", "admin key under Touch ID") : r.accessKey == true ? l.t("ключ пользователя", "user key") : l.t("нужен ключ", "needs a key")
        return place + " · " + key
    }

    @ViewBuilder
    private func relayRows(_ r: SettingsData.Remote) -> some View {
        row(l.t("Адрес", "Address"),
            r.shared == true ? l.t("Общий ретранслятор Agentmeister. Прочитать сообщения он не может.", "The shared Agentmeister relay. It can't read the messages.")
                : l.t("Прочитать сообщения ретранслятор не может. Как поставить свой, описано в remote/relay/README.ru.md.", "The relay can't read the messages. remote/relay/README.md explains how to run your own.")) {
            HStack(spacing: 8) {
                if r.shared != true {
                    Button(l.t("Общий", "Shared")) { run(["remote", "relay", "default"]) }
                        .buttonStyle(PillStyle(small: true))
                        .help(l.t("Общий ретранслятор Agentmeister, relay.monoroh.com", "The shared Agentmeister relay, relay.monoroh.com"))
                }
                field("https://relay.example", $addresses.relay)
            }
        }
        row(l.t("Ключ ретранслятора", "Relay key"),
            r.token ? l.t("Ключ администратора сохранен, сессиям в песочнице proxy не виден.", "Admin key saved, invisible to proxied sessions.")
                : r.adminSealed == true ? l.t("Mac входит отдельным ключом без прав управления, ключ администратора под Touch ID.", "This Mac logs in with a separate key that can't manage keys. The admin key is under Touch ID.")
                : r.accessKey == true ? l.t("Ключ пользователя сохранен, сессиям в песочнице proxy не виден.", "User key saved, invisible to proxied sessions.")
                : l.t("Ключ выдает хозяин ретранслятора. Для своего ретранслятора вставь токен администратора.",
                      "The relay's owner issues the key. For your own relay paste the admin token.")) {
            Button(hasKey(r) ? l.t("Заменить…", "Replace…") : l.t("Вставить ключ…", "Paste the key…")) {
                secret = SecretRequest(title: l.t("Ключ ретранслятора", "Relay key"),
                                       prompt: l.t("Ключ от хозяина ретранслятора начинается с amr_ или ama_. Для своего ретранслятора подойдет токен из файла admin-token. Он уходит в agentmeister remote token через stdin.",
                                                   "A key from the relay's owner starts with amr_ or ama_. For your own relay use the token from the admin-token file. It goes to agentmeister remote token via stdin."),
                                       args: ["remote", "token"])
            }
            .buttonStyle(PillStyle(prominent: !hasKey(r), small: true))
        }
        if r.token, RelayAdminKey.available, let relay = r.relay { ProtectAdminRow(l: l, relay: relay, reload: reload) }
        row(l.t("Ссылка в QR", "QR link"),
            l.t("Открывает Agentmeister на телефоне, а без приложения страницу установки.", "Opens Agentmeister on the phone, or the install page without the app.")) {
            field("https://phone.example", $addresses.page)
        }
        if addresses.edited {
            HStack {
                Spacer()
                Button(l.t("Сохранить адреса", "Save addresses")) {
                    // не вышло: правка и кнопка остаются, можно нажать еще раз
                    let sent = addresses
                    run(["remote", "relay", sent.relay, "--page", sent.page]) { addresses.stored(sent) }
                }
                .buttonStyle(PillStyle(prominent: true, small: true))
            }
        }
    }

    private func field(_ placeholder: String, _ text: Binding<String>) -> some View {
        TextField(placeholder, text: text).textFieldStyle(.plain).font(.system(size: 12))
            .padding(.horizontal, 12).frame(width: 240, height: 28)
            .background(Capsule().fill(Ink.field)).overlay(Capsule().strokeBorder(Ink.fieldBorder))
    }

    private func pushSummary(_ r: SettingsData.Remote) -> String {
        let push = r.push != nil ? l.t("через Firebase", "through Firebase")
            : bridge.relayPush || Demo.active ? l.t("через ретранслятор", "through the relay") : l.t("push выключен", "push is off")
        return push + (bridge.keyFingerprint.map { " · " + $0 } ?? "")
    }

    @ViewBuilder
    private func pushRows(_ r: SettingsData.Remote) -> some View {
        row(l.t("Push на телефон", "Push to the phone"),
            r.push.map { l.t("Через Firebase \($0). Текст зашифрован, прочитать его может только телефон.", "Through Firebase \($0). The text is encrypted, only the phone can read it.") }
                ?? (bridge.relayPush || Demo.active ? l.t("Через ретранслятор. Текст зашифрован, прочитать его может только телефон.", "Through the relay. The text is encrypted, only the phone can read it.")
                    : l.t("Выключен, потому что ретранслятор push не отправляет. Для своего ретранслятора можно дать Mac ключ сервисного аккаунта Firebase.", "Off, because the relay doesn't send push. With your own relay you can give the Mac a Firebase service account key."))) {
            HStack(spacing: 8) {
                if r.push != nil {
                    Button(l.t("Выключить", "Turn off")) { run(["remote", "push", "off"]) }.buttonStyle(PillStyle(small: true))
                }
                // ключ на Mac нужен только своему ретранслятору без push: общий отправляет push сам
                if r.push != nil || !bridge.relayPush, !Demo.active {
                    Button(r.push == nil ? l.t("Выбрать ключ…", "Choose key…") : l.t("Заменить…", "Replace…")) { pickingPushKey = true }
                        .buttonStyle(PillStyle(small: true))
                }
            }
            .fileImporter(isPresented: $pickingPushKey, allowedContentTypes: [.json]) { result in
                if case .success(let url) = result {
                    let ok = url.startAccessingSecurityScopedResource()
                    defer { if ok { url.stopAccessingSecurityScopedResource() } }
                    run(["remote", "push", url.path])
                }
            }
        }
        // отпечаток для сверки с настройками телефона: там он стоит в строке "Ключ Mac"
        row(l.t("Ключ Mac", "Mac key"), keyText(r.key)) {
            if let print = bridge.keyFingerprint {
                Text(print).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.text2).textSelection(.enabled)
                    .help(l.t("Отпечаток ключа. На телефоне в строке Ключ Mac должен стоять такой же", "The key's fingerprint. The phone must show the same one in its Mac key row"))
            }
        }
        Note(text: l.t("На запрос разрешения Claude Code можно ответить в терминале, на телефоне или в Telegram, засчитывается первый ответ. Ответ телефона Mac пишет в папку, закрытую для сессий в песочнице proxy, и связывает с тем, что показал, так что агент не ответит за тебя.",
                       "You can answer a Claude Code permission request in the terminal, on the phone or in Telegram, and the first answer counts. The Mac writes the phone's answer to a folder proxied sessions can't write to and binds it to what it showed, so the agent can't answer for you."))
        Note(text: l.t("Ключ Mac, токен и список телефонов лежат в ~/.config/agentmeister/remote. Сессиям в песочнице proxy эта папка закрыта. Вкладки напрямую и Antigravity идут без песочницы и видят ее, как и остальные секреты на этом Mac.",
                       "The Mac key, the token and the phone list live in ~/.config/agentmeister/remote. Proxied sessions can't open that folder. Direct tabs and Antigravity run without the sandbox and can see it, like any other secret on this Mac."))
    }

    private func keyShort(_ kind: String?) -> String {
        switch bridge.keyKind ?? kind {
        case "enclave": return l.t("ключ в Secure Enclave", "key in the Secure Enclave")
        case "software": return l.t("ключ в файле", "key in a file")
        default: return l.t("ключа еще нет", "no key yet")
        }
    }

    private func keyText(_ kind: String?) -> String {
        switch bridge.keyKind ?? kind {
        case "enclave": return l.t("Лежит в Secure Enclave и не выходит из чипа.", "Lives in the Secure Enclave and never leaves the chip.")
        case "software": return l.t("Лежит в файле, потому что Secure Enclave на этом Mac недоступен.", "Lives in a file, because this Mac has no Secure Enclave.")
        default: return l.t("Создается при первом включении доступа.", "Created when access is first turned on.")
        }
    }
}

// MARK: - Части окна

/// Путь от этого Mac до телефона: кружки узлов и линии, бирюзовые там, где связь есть.
struct RemoteScheme: View {
    let mac: RemoteBridge.Status
    let relay: String
    let key: String
    let phones: Int
    let macs: Int
    let live: Int
    let l: L

    enum Tone { case on, trouble, off }

    static func relayTone(_ s: RemoteBridge.Status) -> Tone {
        switch s {
        case .online: return .on
        case .offline, .incomplete, .keyError: return .trouble
        case .off, .connecting: return .off
        }
    }

    /// "2 телефона и 1 Mac", "1 Mac", а пока никого нет, просто "Телефон".
    static func deviceTitle(phones: Int, macs: Int, _ l: L) -> String {
        let some = [phones == 0 ? nil : l.count(phones, "телефон", "телефона", "телефонов", "phone", "phones"),
                    macs == 0 ? nil : l.count(macs, "Mac", "Mac", "Mac", "Mac", "Macs")].compactMap { $0 }
        return some.isEmpty ? l.t("Телефон", "Phone") : some.joined(separator: l.t(" и ", " and "))
    }

    private var devices: Int { phones + macs }
    private var deviceIcon: String { macs == 0 ? "iphone" : phones == 0 ? "laptopcomputer" : "laptopcomputer.and.iphone" }

    var body: some View {
        let relayTone = Self.relayTone(mac), far: Tone = mac == .online && live > 0 ? .on : .off
        HStack(alignment: .top, spacing: 0) {
            node("laptopcomputer", l.t("Этот Mac", "This Mac"), key, mac == .off ? .off : mac == .keyError ? .trouble : .on)
            line(relayTone)
            node("server.rack", l.t("Ретранслятор", "Relay"), relay, relayTone)
            line(far)
            node(deviceIcon, Self.deviceTitle(phones: phones, macs: macs, l), devices == 0 ? l.t("еще не подключен", "not connected yet") : live > 0 ? l.t("на связи \(live)", "\(live) online") : l.t("нет на связи", "none online"), far)
        }
    }

    private func color(_ t: Tone) -> Color { t == .on ? Ink.teal : t == .trouble ? Ink.amber : Ink.muted }

    private func node(_ icon: String, _ title: String, _ sub: String, _ tone: Tone) -> some View {
        VStack(spacing: 3) {
            Image(systemName: icon).font(.system(size: 20)).foregroundStyle(color(tone))
                .frame(width: 54, height: 54)
                .background(Circle().fill(tone == .on ? Ink.tealGlass : tone == .trouble ? Ink.warnChip : Ink.chip))
                .overlay(Circle().strokeBorder(tone == .on ? Ink.tealDot.opacity(0.7) : Ink.fieldBorder))
                .padding(.bottom, 5)
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(sub).font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
        }
        .frame(width: 170)
        .accessibilityElement(children: .combine)
    }

    private func line(_ tone: Tone) -> some View {
        Capsule().fill(tone == .on ? Ink.tealDot : tone == .trouble ? Ink.amberDot.opacity(0.6) : Ink.fieldBorder)
            .frame(height: 2).frame(maxWidth: .infinity)
            .padding(.top, 26)
            // линия заходит под поля узлов, иначе при узком окне от нее ничего не остается
            .padding(.horizontal, -38)
            .accessibilityHidden(true)
    }
}

/// Строка устройства или ключа: значок, название, пояснение и кнопки справа.
struct DeviceRow<Title: View, Actions: View>: View {
    let icon: String
    var tint = Ink.muted
    let detail: String
    var warning: String?
    @ViewBuilder let title: () -> Title
    @ViewBuilder let actions: () -> Actions

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon).foregroundStyle(tint).frame(width: 18)
            VStack(alignment: .leading, spacing: 2) {
                title()
                Text(verbatim: detail).font(.system(size: 11)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                if let warning { Text(verbatim: warning).font(.system(size: 11)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true) }
            }
            Spacer(minLength: 12)
            HStack(spacing: 8, content: actions)
        }
    }
}

extension DeviceRow where Title == AnyView {
    init(icon: String, tint: Color = Ink.muted, title: String, detail: String, warning: String? = nil, @ViewBuilder actions: @escaping () -> Actions) {
        self.init(icon: icon, tint: tint, detail: detail, warning: warning, title: {
            AnyView(Text(verbatim: title).font(.system(size: 13, weight: .medium)).lineLimit(1).textSelection(.enabled))
        }, actions: actions)
    }
}

/// Имя телефона или другого Mac в списке. Пустое возвращает то, как устройство назвало себя само.
struct RenameDeviceSheet: View {
    @Environment(\.dismiss) private var dismiss
    let fallback: String
    let l: L
    /// Текст ошибки или nil.
    let save: (String) async -> String?
    @State private var name: String
    @State private var busy = false
    @State private var error: String?

    init(current: String, fallback: String, l: L, save: @escaping (String) async -> String?) {
        (self.fallback, self.l, self.save) = (fallback, l, save)
        _name = State(initialValue: current.isEmpty ? fallback : current)
    }

    private var trimmed: String { name.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var blocked: Bool { busy || trimmed.isEmpty && fallback.isEmpty }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(l.t("Переименовать устройство", "Rename the device")).font(.system(size: 17, weight: .semibold))
            TextField(fallback.isEmpty ? l.t("Имя", "Name") : fallback, text: $name)
                .textFieldStyle(.plain).font(.system(size: 13)).onSubmit(submit)
                .padding(.horizontal, 14).frame(height: 34)
                .background(Capsule().fill(Ink.field)).overlay(Capsule().strokeBorder(Ink.fieldBorder))
            Text(fallback.isEmpty ? l.t("Имя видно только на этом Mac.", "Only this Mac shows this name.")
                : l.t("Имя видно только на этом Mac. С пустым полем вернется \"\(fallback)\".", "Only this Mac shows this name. Leave it empty to go back to \"\(fallback)\"."))
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled) }
            HStack(spacing: 8) {
                Spacer()
                Button(l.cancel) { dismiss() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
                Button(l.t("Сохранить", "Save"), action: submit).buttonStyle(PillStyle(prominent: true))
                    .disabled(blocked).keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 420)
    }

    private func submit() {
        guard !blocked else { return }
        busy = true
        Task {
            error = await save(trimmed == fallback ? "" : trimmed)
            busy = false
            if error == nil { dismiss() }
        }
    }
}

/// Круглая кнопка с тремя точками и меню действий строки.
struct DotsMenu<Items: View>: View {
    let help: String
    @ViewBuilder let items: () -> Items

    var body: some View {
        Menu(content: items) { Label(help, systemImage: "ellipsis") }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(ChipStyle(iconOnly: true)).fixedSize()
            .help(help).accessibilityLabel(help)
    }
}

/// Последние действия устройства под его строкой.
struct DeviceJournal: View {
    let phone: String
    let changed: Date
    let l: L
    @State private var entries: [RemoteJournal.Entry]?
    private static let shown = 12

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let entries, entries.isEmpty {
                Text(l.t("С этого устройства пока ничего не делали.", "Nothing has been done from this device yet.")).font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            ForEach(Array((entries ?? []).prefix(Self.shown).enumerated()), id: \.offset) { _, e in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(verbatim: e.when(l)).font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.faint)
                    Text(verbatim: e.line(l)).font(.system(size: 12)).foregroundStyle(e.direct == true ? Ink.direct : Ink.muted)
                        .lineLimit(1).truncationMode(.middle).textSelection(.enabled)
                }
            }
        }
        .padding(.leading, 30)
        .task(id: changed) { entries = Demo.active ? demo : RemoteJournal().entries(of: phone) }
    }

    private var demo: [RemoteJournal.Entry] {
        let now = Date().timeIntervalSince1970
        return [.init(at: now - 180, phone: phone, what: .allowed, text: "npm test"), .init(at: now - 1500, phone: phone, what: .wrote, place: "orbit-ios"),
                .init(at: now - 5400, phone: phone, what: .opened, place: "ledger-api"), .init(at: now - 5500, phone: phone, what: .answered, place: "orbit-ios")]
    }
}

/// Свернутый раздел: название и короткое состояние, по клику раскрываются настройки.
struct FoldRow<Content: View>: View {
    let title: String
    let summary: String
    /// Состояние просит внимания: нет ключа, пришла заявка.
    var attention = false
    @Binding var open: Bool
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                HStack(spacing: 12) {
                    Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.muted)
                        .rotationEffect(.degrees(open ? 90 : 0)).frame(width: 12)
                    Text(title).font(.system(size: 13, weight: .semibold)).settingsAnchor(title)
                    Spacer(minLength: 12)
                    Text(verbatim: summary).font(.system(size: 12)).foregroundStyle(attention ? Ink.amber : Ink.muted).lineLimit(1).truncationMode(.middle)
                }
                .padding(.horizontal, 14).frame(height: 40)
            }
            .buttonStyle(.hover(12))
            .padding(.horizontal, 6).padding(.vertical, 2)
            if open {
                VStack(alignment: .leading, spacing: 14, content: content)
                    .padding(.leading, 44).padding(.trailing, 20).padding(.top, 6).padding(.bottom, 16)
            }
        }
    }
}

extension SettingsData.Remote.Phone {
    func title(_ l: L) -> String { name.flatMap { $0.isEmpty ? nil : $0 } ?? device.flatMap { $0.isEmpty ? nil : $0 } ?? l.t("Телефон", "Phone") }

    /// Mac прежней версии себя не называл, у него остается имя компьютера.
    var isMac: Bool { mac == true || device?.contains("Mac") == true }

    /// Первые сборки приложения, которым этот Mac доверяет все свои возможности. Поднимать вместе с изменением
    /// протокола, которое старое приложение не поймет.
    static let oldestBuild = ["android": 76, "ios": 33]

    /// Приложение старое: вошло и версию не назвало или сборка ниже нужной. Другого Mac это не касается, он обновляется сам.
    var isOutdated: Bool {
        guard !isMac, let app else { return false }
        guard let platform = app.platform, let oldest = Self.oldestBuild[platform] else { return true }
        return app.build.map { $0 < oldest } ?? false
    }

    func subtitle(_ l: L, online: Bool) -> String {
        var parts: [String] = []
        if let device, !device.isEmpty, name?.isEmpty == false { parts.append(device) }
        if isMac { parts.append(l.t("управляет этим Mac", "controls this Mac")) }
        if online {
            parts.append(l.t("на связи", "online"))
        } else if let seen, seen > 0 {
            parts.append(l.t("был на связи: ", "last online: ") + l.agoLong(seen))
        } else if let added, added > 0 {
            parts.append(l.t("с ", "since ") + Date(timeIntervalSince1970: added).formatted(.dateTime.day().month().year().locale(l.locale)))
        }
        switch push {
        case "text": parts.append(l.t("push с текстом", "push with text"))
        case "plain": parts.append(l.t("push без текста", "push without text"))
        default: break
        }
        if let version = app?.version { parts.append(l.t("версия ", "version ") + version + (app?.build.map { isMac ? "" : " (\($0))" } ?? "")) }
        return parts.joined(separator: " · ")
    }
}
