import SwiftUI
import UniformTypeIdentifiers

/// Настройки удаленного доступа с телефона (remote/PROTOCOL.md): ретранслятор, адрес ссылки в QR, токен,
/// сопряжение по QR с вводом кода и список телефонов. Изменения идут командами agentmeister remote, мост
/// (RemoteBridge) подхватывает их сам.
struct RemotePane: View {
    @EnvironmentObject var settings: SettingsState
    @ObservedObject private var bridge = RemoteBridge.shared
    private var backend: Backend { Backend.main! }
    let data: SettingsData?
    let reload: () async -> Void
    @State private var relay = ""
    @State private var page = ""
    @State private var edited = false
    @State private var error: String?
    @State private var secret: SecretRequest?
    @State private var pickingPushKey = false
    @State private var pairingOpen = Demo.active && Demo.scene.hasPrefix("remote-pair")
    @State private var revoking: SettingsData.Remote.Phone?
    @AppStorage(RemoteWeb.enabledKey) private var webOn = false

    var l: L { L(settings.state.lang) }

    private func run(_ args: [String]) {
        Task {
            let r = await Task.detached(priority: .userInitiated) { Backend.runForText(args) }.value
            error = r.ok ? nil : (r.text.isEmpty ? l.t("Не получилось", "It didn't work") : r.text)
            await reload()
        }
    }

    private func row<Control: View>(_ title: String, _ sub: String? = nil, @ViewBuilder control: @escaping () -> Control) -> some View {
        SettingsRow(title, sub, titleFont: .system(size: 13, weight: .medium), control: control)
    }

    var body: some View {
        PaneTitle(l.t("Удаленный доступ", "Remote access"))
        if let r = data?.remote {
            GlassSection {
                row(l.t("Доступ с телефона и другого Mac", "Access from a phone or another Mac"),
                    l.t("Телефон видит вкладки и отвечает агентам через твой ретранслятор. Сам телефон к Anthropic, OpenAI и Google не ходит: к ним ходит только Mac, своим маршрутом.",
                        "The phone sees the tabs and answers agents through your relay. The phone itself never talks to Anthropic, OpenAI or Google: only the Mac does, on its own route.")) {
                    HeaderSwitch(label: "remote", on: r.enabled) { run(["remote", $0 ? "on" : "off"]) }
                }
                row(l.t("Браузер с телефона и другого Mac", "Browser from the phone and another Mac"),
                    l.t("Ссылки из вкладок, открытые на телефоне или на другом Mac, идут в сеть через proxy этого Mac, как proxy browser: сайты видят выход подписки и его часовой пояс. Нужен этот Mac на связи.",
                        "Links from tabs opened on the phone or on another Mac go online through this Mac's proxy, like the proxy browser: sites see the subscription's exit and its time zone. Needs this Mac online.")) {
                    Toggle("", isOn: $webOn).toggleStyle(.switch).labelsHidden()
                }
                row(l.t("Состояние", "Status"), statusDetail) {
                    StatusChip(text: statusText, ok: bridge.status == .online)
                }
                row(l.t("Ретранслятор", "Relay"),
                    r.shared == true ? l.t("Общий ретранслятор Agentmeister. Сводит Mac и телефон, содержимого не видит", "The shared Agentmeister relay. Connects the Mac and the phone, can't see the content")
                        : l.t("Сводит Mac и телефон, содержимого не видит. Можно поставить свой: remote/relay/README.md", "Connects the Mac and the phone, can't see the content. You can run your own: remote/relay/README.md")) {
                    HStack(spacing: 8) {
                        if r.shared != true {
                            Button(l.t("Общий", "Shared")) { run(["remote", "relay", "default"]) }
                                .buttonStyle(PillStyle(small: true))
                                .help(l.t("Общий ретранслятор Agentmeister: relay.monoroh.com", "The shared Agentmeister relay: relay.monoroh.com"))
                        }
                        TextField("https://relay.example", text: $relay).textFieldStyle(.roundedBorder).frame(width: 260)
                            .onChange(of: relay) { edited = true }
                    }
                }
                row(l.t("Ссылка в QR", "QR link"),
                    l.t("Открывает приложение Agentmeister на телефоне, а без него страницу установки", "Opens the Agentmeister app on the phone, or the install page without it")) {
                    TextField("https://phone.example", text: $page).textFieldStyle(.roundedBorder).frame(width: 260)
                        .onChange(of: page) { edited = true }
                }
                if edited {
                    HStack {
                        Spacer()
                        Button(l.t("Сохранить адреса", "Save addresses")) {
                            edited = false
                            run(["remote", "relay", relay, "--page", page])
                        }
                        .buttonStyle(PillStyle(prominent: true))
                    }
                }
                row(l.t("Ключ или токен ретранслятора", "Relay key or token"),
                    r.token ? l.t("Токен администратора сохранен, сессиям в песочнице proxy не виден", "Admin token saved, invisible to proxied sessions")
                        : r.accessKey == true ? l.t("Ключ доступа сохранен, сессиям в песочнице proxy не виден", "Access key saved, invisible to proxied sessions")
                        : l.t("Для чужого ретранслятора вставь ключ доступа от его хозяина, для своего токен администратора",
                              "For someone else's relay paste the access key from its owner, for your own the admin token")) {
                    Button(r.token || r.accessKey == true ? l.t("Заменить…", "Replace…") : l.t("Задать…", "Set…")) {
                        secret = SecretRequest(title: l.t("Ключ или токен ретранслятора", "Relay key or token"),
                                               prompt: l.t("Ключ доступа (начинается с amr_) или токен администратора из файла admin-token на своем ретрансляторе. Он уходит в agentmeister remote token через stdin.",
                                                           "The access key (starts with amr_) or the admin token from the admin-token file on your own relay. It goes to agentmeister remote token via stdin."),
                                               args: ["remote", "token"])
                    }
                    .buttonStyle(PillStyle(small: true))
                }
                // отпечаток для сверки с настройками телефона: там он стоит в строке «Ключ Mac»
                row(l.t("Ключ Mac", "Mac key"), keyText(r.key) + (bridge.keyFingerprint.map { " · " + l.t("отпечаток ", "fingerprint ") + $0 } ?? "")) { EmptyView() }
                row(l.t("Push на телефон", "Push to the phone"),
                    r.push.map { l.t("Через Firebase \($0), зашифрован ключом телефона: прочитать его может только телефон", "Through Firebase \($0), sealed with the phone's key: only the phone can read it") }
                        ?? (bridge.relayPush || Demo.active ? l.t("Через ретранслятор, зашифрован ключом телефона: ретранслятор его не прочитает", "Through the relay, sealed with the phone's key: the relay can't read it")
                            : l.t("Выключен: ретранслятор push не отправляет. Для своего ретранслятора можно дать Mac ключ сервисного аккаунта Firebase", "Off: the relay doesn't send push. With your own relay you can give the Mac a Firebase service account key"))) {
                    HStack(spacing: 8) {
                        if r.push != nil {
                            Button(l.t("Выключить", "Turn off")) { run(["remote", "push", "off"]) }.buttonStyle(PillStyle())
                        }
                        // ключ на Mac нужен только своему ретранслятору без push: общий отправляет push сам
                        if r.push != nil || !bridge.relayPush {
                            Button(r.push == nil ? l.t("Выбрать ключ…", "Choose key…") : l.t("Заменить…", "Replace…")) { pickingPushKey = true }
                                .buttonStyle(PillStyle())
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
                if let error {
                    Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
                }
            }
            phones(r)
            OtherMacsSection(l: l)
            // токен администратора есть только у хозяина ретранслятора
            if r.token, let relay = r.relay { RelayKeysSection(l: l, relay: relay, shared: r.shared == true).id("relay-keys") }
            Note(text: l.t("Запросы разрешения Claude Code приходят и на телефон, пока он сопряжен. Засчитывается первый ответ: в терминале, на телефоне или в Telegram. Ответ телефона Mac записывает в папку, закрытую для сессий в песочнице proxy, и подписывает тем, что показал, так что агент не ответит за тебя.",
                           "Claude Code permission requests also go to the phone while one is paired. The first answer counts: in the terminal, on the phone or in Telegram. The Mac writes the phone's answer to a folder proxied sessions can't write to and binds it to what it showed, so the agent can't answer for you."))
            Note(text: l.t("Ключ Mac, токен и список телефонов лежат в ~/.config/agentmeister/remote. Сессиям в песочнице proxy эта папка закрыта и на чтение, и на запись. Вкладки напрямую и Antigravity идут без песочницы и видят ее, как и остальные секреты на этом Mac.",
                           "The Mac key, the token and the phone list live in ~/.config/agentmeister/remote. Proxied sessions can neither read nor write that folder. Direct tabs and Antigravity run without the sandbox and can see it, like any other secret on this Mac."))
        } else {
            ProgressView()
        }
    }

    @ViewBuilder
    private func phones(_ r: SettingsData.Remote) -> some View {
        GlassSection(spacing: 10) {
            HStack {
                Text(l.t("Кто управляет этим Mac", "Who controls this Mac")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Button {
                    bridge.startPairing()
                    pairingOpen = true
                } label: { Label(l.t("Подключить телефон или Mac", "Pair a phone or a Mac"), systemImage: "qrcode") }
                .buttonStyle(PillStyle(small: true))
                .disabled(bridge.status != .online && !Demo.active)
                .help(bridge.status == .online ? "" : l.t("Сначала включи доступ и дождись подключения к ретранслятору",
                                                          "Turn access on and wait for the relay connection first"))
            }
            if r.phones.isEmpty {
                Text(l.t("Пока никого. Телефон подключается по QR, другой Mac по ссылке, а код с его экрана вводится здесь.",
                         "No one yet. A phone pairs with a QR code, another Mac with a link, and you type the code from its screen here."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            ForEach(r.phones) { p in
                HStack(spacing: 10) {
                    Image(systemName: p.device?.contains("Mac") == true ? "laptopcomputer" : "iphone").foregroundStyle(Ink.muted).frame(width: 18)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(p.title(l)).font(.system(size: 13, weight: .medium))
                        Text(p.subtitle(l)).font(.system(size: 11)).foregroundStyle(Ink.muted)
                    }
                    Spacer()
                    Button(l.t("Отозвать", "Revoke")) { revoking = p }.buttonStyle(PillStyle(small: true))
                }
            }
        }
        .sheet(item: $secret) { SecretSheet(request: $0, l: l) { Task { await reload() } } }
        .sheet(isPresented: $pairingOpen, onDismiss: {
            if case .paired = bridge.pairing {} else { bridge.cancelPairing() }
            Task { await reload() }
        }) {
            RemotePairSheet(bridge: bridge, l: l)
        }
        .confirmationDialog(l.t("Отозвать доступ?", "Revoke access?"), isPresented: Binding(get: { revoking != nil }, set: { if !$0 { revoking = nil } }),
                            presenting: revoking) { p in
            Button(l.t("Отозвать", "Revoke"), role: .destructive) { run(["remote", "forget", p.id]) }
        } message: { p in
            Text(l.t("\(p.title(l)) потеряет доступ сразу. Подключить его снова можно новым QR.",
                     "\(p.title(l)) loses access right away. You can pair it again with a new QR code."))
        }
        .onAppear {
            relay = r.relay ?? ""
            page = r.page ?? ""
            DispatchQueue.main.async { edited = false }
        }
    }

    private var statusText: String {
        switch bridge.status {
        case .off: return l.t("выключен", "off")
        case .incomplete: return l.t("нужны адреса и токен", "needs addresses and token")
        case .connecting: return l.t("подключается", "connecting")
        case .online: return bridge.live > 0 ? l.t("на связи, телефонов: \(bridge.live)", "online, phones: \(bridge.live)") : l.t("на связи", "online")
        case .offline: return l.t("нет связи", "offline")
        case .keyError: return l.t("ключ Mac не открывается", "Mac key unreadable")
        }
    }

    private var statusDetail: String? {
        switch bridge.status {
        case .offline(let code?) where code == 4409:
            return l.t("Ящик уже занят другим подключением этого Mac. Связь восстановится сама.", "The mailbox is held by another connection of this Mac. It reconnects by itself.")
        case .offline(let code?) where code == 4403:
            return data?.remote?.accessKey == true
                ? l.t("Ключ доступа не подошел или отозван. Новый выдает хозяин ретранслятора.", "The access key is wrong or revoked. The relay's owner issues a new one.")
                : l.t("Этому ретранслятору нужен ключ доступа от его хозяина. Вставь его ниже.", "This relay needs an access key from its owner. Paste it below.")
        case .offline(let code?) where code == 4429:
            return l.t("На ретрансляторе нет мест или с этим ключом подключено слишком много Mac", "The relay is full, or too many Macs use this key")
        case .offline(let code?) where code == 4401:
            return l.t("Ретранслятор не принял токен", "The relay rejected the token")
        case .offline:
            return l.t("Ретранслятор недоступен, повтор каждые несколько секунд", "The relay is unreachable, retrying every few seconds")
        case .keyError:
            return l.t("Папку перенесли с другого Mac? Ключ Secure Enclave работает только на своем Mac.", "Was the folder copied from another Mac? A Secure Enclave key only works on its own Mac.")
        default:
            return nil
        }
    }

    private func keyText(_ kind: String?) -> String {
        switch bridge.keyKind ?? kind {
        case "enclave": return l.t("В Secure Enclave, из чипа не выходит", "In the Secure Enclave, never leaves the chip")
        case "software": return l.t("В файле: Secure Enclave на этом Mac недоступен", "In a file: no Secure Enclave on this Mac")
        default: return l.t("Создается при первом включении", "Created when first turned on")
        }
    }
}

/// Лист сопряжения: QR со ссылкой для приложения на телефоне, потом ввод кода с экрана телефона.
struct RemotePairSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var bridge: RemoteBridge
    let l: L
    @State private var code = ""
    @State private var name = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Подключить телефон или Mac", "Pair a phone or a Mac")).font(.system(size: 17, weight: .semibold))
            switch bridge.pairing {
            case .waiting(let link, let expires):
                Text(l.t("Отсканируй код в приложении Agentmeister на телефоне или камерой: ссылка откроет приложение. Для другого Mac скопируй ссылку и вставь ее там, в переключателе Mac над проектами.",
                         "Scan the code in the Agentmeister app on the phone, or with the camera: the link opens the app. For another Mac, copy the link and paste it there, in the Mac switcher above the projects."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                HStack {
                    Spacer()
                    QRCode(text: link).frame(width: 220, height: 220)
                    Spacer()
                }
                Text(l.t("Не закрывай это окно: ссылка действует, пока оно открыто, и сюда же вводится код с экрана устройства.",
                         "Keep this window open: the link works only while it's open, and this is where you type the code from the device's screen."))
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.text2).fixedSize(horizontal: false, vertical: true)
                if bridge.status != .online, !Demo.active {
                    Label(l.t("Нет связи с ретранслятором, подключаюсь снова. Ссылка заработает, когда связь вернется.",
                              "No relay connection, reconnecting. The link will work once it's back."), systemImage: "wifi.exclamationmark")
                        .font(.system(size: 12)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
                }
                HStack {
                    Countdown(until: expires, l: l)
                    Spacer()
                    Button(copied ? l.t("Скопировано", "Copied") : l.t("Скопировать ссылку", "Copy link")) {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(link, forType: .string)
                        copied = true
                    }
                    .buttonStyle(PillStyle(small: true))
                }
            case .confirm(let device, let attempts, _):
                Text(l.t("Устройство прошло проверку. Введи шесть цифр с его экрана.", "The device got through. Type the six digits from its screen."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                if !device.isEmpty {
                    Text(l.t("Название с его слов: ", "It calls itself: ") + device)
                        .font(.system(size: 12)).foregroundStyle(Ink.text2)
                }
                TextField("123 456", text: $code)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 22, weight: .semibold, design: .monospaced))
                    .frame(width: 160)
                    .onSubmit(confirm)
                TextField(l.t("Имя (необязательно)", "Name (optional)"), text: $name)
                    .textFieldStyle(.roundedBorder).frame(width: 260)
                if attempts < 3 {
                    Text(l.t("Код не совпал. Осталось попыток: \(attempts)", "The code didn't match. Tries left: \(attempts)"))
                        .font(.system(size: 12)).foregroundStyle(Ink.red)
                }
                Text(l.t("Если цифры там другие или устройства рядом нет, отмени: код мог увидеть кто-то еще.",
                         "If it shows other digits or isn't with you, cancel: someone else may have seen the code."))
                    .font(.system(size: 11)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            case .paired(let who):
                Label(l.t("Подключено", "Paired") + (who.isEmpty ? "" : ": " + who), systemImage: "checkmark.circle.fill")
                    .foregroundStyle(Ink.teal)
            case .failed(let why):
                Label(reason(why), systemImage: "exclamationmark.triangle").foregroundStyle(Ink.red)
                Button(l.t("Новый QR", "New QR code")) { bridge.startPairing() }.buttonStyle(PillStyle(small: true))
            case .idle:
                ProgressView()
            }
            HStack {
                Spacer()
                if case .paired = bridge.pairing {
                    Button(l.t("Готово", "Done")) { dismiss() }.buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
                } else {
                    Button(l.t("Отмена", "Cancel")) { dismiss() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
                    if case .confirm = bridge.pairing {
                        Button(l.t("Подключить", "Pair"), action: confirm).buttonStyle(PillStyle(prominent: true))
                            .disabled(code.filter(\.isNumber).count != 6).keyboardShortcut(.defaultAction)
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 420)
        .onChange(of: bridge.pairing) { code = "" }
    }

    private func confirm() {
        guard code.filter(\.isNumber).count == 6 else { return }
        bridge.confirm(code: code, name: name.trimmingCharacters(in: .whitespaces))
    }

    private func reason(_ f: RemotePairing.Failure) -> String {
        switch f {
        case .relayDropped: return l.t("Связь с ретранслятором прервалась", "The relay connection dropped")
        case .phoneLeft: return l.t("Устройство отключилось до подтверждения", "The device disconnected before confirmation")
        case .timedOut: return l.t("Две минуты прошли, QR больше не действует", "Two minutes passed, the QR code no longer works")
        case .wrongCode: return l.t("Код трижды не совпал, сопряжение отменено", "The code didn't match three times, pairing cancelled")
        }
    }
}

/// Сколько осталось до конца срока QR.
struct Countdown: View {
    let until: Date
    let l: L

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = max(0, Int(until.timeIntervalSince(ctx.date)))
            Text(l.t("Действует еще ", "Valid for ") + String(format: "%d:%02d", left / 60, left % 60))
                .font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted)
        }
    }
}

extension SettingsData.Remote.Phone {
    func title(_ l: L) -> String { name.flatMap { $0.isEmpty ? nil : $0 } ?? device.flatMap { $0.isEmpty ? nil : $0 } ?? l.t("Телефон", "Phone") }

    func subtitle(_ l: L) -> String {
        var parts: [String] = []
        if let device, !device.isEmpty, name?.isEmpty == false { parts.append(device) }
        if let added, added > 0 {
            parts.append(l.t("с ", "since ") + Date(timeIntervalSince1970: added).formatted(.dateTime.day().month().year().locale(l.locale)))
        }
        switch push {
        case "text": parts.append(l.t("push с текстом", "push with text"))
        case "plain": parts.append(l.t("push без текста", "push without text"))
        default: break
        }
        return parts.joined(separator: " · ")
    }
}
