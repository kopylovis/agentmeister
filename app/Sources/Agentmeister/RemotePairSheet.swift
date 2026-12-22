import SwiftUI

/// Что подключают: телефон сканирует QR, другому Mac отдают ссылку.
enum PairKind: Hashable { case phone, mac }

/// Лист сопряжения: QR для телефона или ссылка для другого Mac, потом ввод кода с экрана устройства.
struct RemotePairSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var bridge: RemoteBridge
    let l: L
    @State var kind = PairKind.phone
    @State private var code = Demo.active ? "482" : ""
    @State private var name = ""
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch bridge.pairing {
            case .waiting(let link, let expires):
                title(l.t("Подключить устройство", "Connect a device"))
                if kind == .phone { phone(link, expires) } else { mac(link, expires) }
                if bridge.status != .online, !Demo.active {
                    Label(l.t("Нет связи с ретранслятором, подключаюсь снова. Код заработает, когда связь вернется.",
                              "No relay connection, reconnecting. The code will work once it's back."), systemImage: "wifi.exclamationmark")
                        .font(.system(size: 12)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
                }
            case .confirm(let device, let mac, let attempts, _):
                confirmation(device, mac, attempts)
            case .paired(let who):
                title(l.t("Устройство подключено", "Device connected"))
                Label(who.isEmpty ? l.t("Готово", "Done") : who, systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.teal)
            case .failed(let why):
                title(l.t("Не подключилось", "It didn't connect"))
                Text(reason(why)).font(.system(size: 13)).foregroundStyle(Ink.red).fixedSize(horizontal: false, vertical: true)
            case .idle:
                title(l.t("Подключить устройство", "Connect a device"))
                ProgressView().controlSize(.small).frame(maxWidth: .infinity)
            }
            footer
        }
        .padding(22)
        .frame(width: wide ? 620 : 380)
        .onChange(of: bridge.pairing) { code = "" }
    }

    private var wide: Bool { if case .waiting = bridge.pairing { return true } else { return false } }

    private func title(_ text: String) -> some View { Text(text).font(.system(size: 17, weight: .semibold)) }

    private var footer: some View {
        HStack(spacing: 8) {
            Spacer()
            switch bridge.pairing {
            case .paired:
                Button(l.t("Закрыть", "Close")) { dismiss() }.buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
            case .confirm:
                cancel
                Button(l.t("Подключить", "Connect"), action: confirm).buttonStyle(PillStyle(prominent: true))
                    .disabled(code.count != 6).keyboardShortcut(.defaultAction)
            case .failed:
                cancel
                Button(l.t("Новый код", "New code")) { bridge.startPairing() }.buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
            default:
                cancel
            }
        }
    }

    private var cancel: some View {
        Button(l.t("Отмена", "Cancel")) { dismiss() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
    }

    private var kinds: some View {
        SegmentedCapsule(selection: $kind, options: [(.phone, l.t("Телефон", "Phone"), nil), (.mac, l.t("Другой Mac", "Another Mac"), nil)])
    }

    private func phone(_ link: String, _ expires: Date) -> some View {
        HStack(alignment: .top, spacing: 26) {
            VStack(alignment: .leading, spacing: 14) {
                QRCode(text: link, inset: 14, radius: 18).frame(width: 232, height: 232)
                    .overlay(RoundedRectangle(cornerRadius: 18).strokeBorder(Ink.hairline))
                CodeTimer(until: expires, l: l)
            }
            .frame(width: 232)
            VStack(alignment: .leading, spacing: 18) {
                kinds
                step(1, l.t("Открой Agentmeister на телефоне", "Open Agentmeister on the phone"),
                     l.t("Или наведи на код камеру, ссылка сама откроет приложение.", "Or point the camera at the code, the link opens the app."))
                step(2, l.t("Отсканируй код", "Scan the code"), l.t("Телефон покажет шесть цифр.", "The phone shows six digits."))
                step(3, l.t("Введи цифры здесь", "Type the digits here"),
                     l.t("Окно само перейдет к этому шагу, не закрывай его.", "This window moves to that step by itself, so keep it open."))
            }
        }
    }

    private func step(_ n: Int, _ title: String, _ text: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text("\(n)").font(.system(size: 12, weight: .semibold)).frame(width: 24, height: 24).background(Circle().fill(Ink.chip))
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 13, weight: .semibold))
                Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.top, 3)
        }
        .accessibilityElement(children: .combine)
    }

    private func mac(_ link: String, _ expires: Date) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            kinds
            Text(l.t("Скопируй ссылку и открой на том Mac переключатель Mac над проектами. Там есть пункт \"Подключить другой Mac\", ссылку нужно вставить в него. Это окно не закрывай, сюда вводится код с того Mac.",
                     "Copy the link and open the Mac switcher above the projects on that Mac. It has a Connect another Mac item, and the link goes there. Keep this window open, you'll type that Mac's code here."))
                .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                Text(verbatim: link).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.text2)
                    .lineLimit(1).truncationMode(.tail).textSelection(.enabled)
                    .padding(.horizontal, 14).frame(height: 34).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Capsule().fill(Ink.field)).overlay(Capsule().strokeBorder(Ink.fieldBorder))
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(link, forType: .string)
                    copied = true
                } label: { Label(copied ? l.t("Скопировано", "Copied") : l.t("Скопировать", "Copy"), systemImage: copied ? "checkmark" : "doc.on.doc") }
                .buttonStyle(PillStyle(prominent: true))
            }
            CodeTimer(until: expires, l: l)
        }
    }

    @ViewBuilder
    private func confirmation(_ device: String, _ mac: Bool, _ attempts: Int) -> some View {
        let isMac = mac || device.contains("Mac")
        title(isMac ? l.t("Введи код с другого Mac", "Type the code from the other Mac") : l.t("Введи код с телефона", "Type the code from the phone"))
        if !device.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: isMac ? "laptopcomputer" : "iphone").foregroundStyle(Ink.muted).frame(width: 18)
                Text(verbatim: device).font(.system(size: 13)).lineLimit(1)
                Spacer()
                Text(l.t("так оно себя назвало", "it calls itself that")).font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            .padding(.horizontal, 14).frame(height: 38)
            .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
        }
        CodeCells(code: $code, label: l.t("Код из шести цифр", "Six-digit code"), submit: confirm)
        if attempts < 3 {
            Text(l.t("Код не совпал. Осталось попыток: \(attempts)", "The code didn't match. Tries left: \(attempts)"))
                .font(.system(size: 12)).foregroundStyle(Ink.red)
        }
        TextField(isMac ? l.t("Имя, например Рабочий Mac", "A name, such as Work Mac") : l.t("Имя, например Рабочий телефон", "A name, such as Work phone"), text: $name)
            .textFieldStyle(.plain).font(.system(size: 13)).onSubmit(confirm)
            .padding(.horizontal, 14).frame(height: 34)
            .background(Capsule().fill(Ink.field)).overlay(Capsule().strokeBorder(Ink.fieldBorder))
        Text(l.t("Если цифры другие или устройства рядом нет, отмени. Код мог увидеть кто-то еще.",
                 "If it shows other digits or isn't with you, cancel. Someone else may have seen the code."))
            .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
    }

    private func confirm() {
        guard code.count == 6 else { return }
        bridge.confirm(code: code, name: name.trimmingCharacters(in: .whitespaces))
    }

    private func reason(_ f: RemotePairing.Failure) -> String {
        switch f {
        case .relayDropped: return l.t("Связь с ретранслятором прервалась.", "The relay connection dropped.")
        case .phoneLeft: return l.t("Устройство отключилось до подтверждения.", "The device disconnected before confirmation.")
        case .timedOut: return l.t("Две минуты прошли, код больше не действует.", "Two minutes passed, and the code no longer works.")
        case .wrongCode: return l.t("Код трижды не совпал, подключение отменено.", "The code didn't match three times, so the connection was cancelled.")
        case .tooMany: return l.t("Сопряжено уже \(RemoteHost.maxPhones) устройств, больше ретранслятор не держит. Отзови ненужные в списке устройств.",
                                  "\(RemoteHost.maxPhones) devices are already paired, the relay holds no more. Revoke the ones you don't need in the device list.")
        }
    }
}

/// Шесть ячеек кода. Печатает в них обычное поле поверх, поэтому работают вставка, стрелка назад и VoiceOver.
struct CodeCells: View {
    @Binding var code: String
    let label: String
    let submit: () -> Void
    @FocusState private var focused: Bool

    /// В поле остаются только первые шесть цифр, вставить можно и "482 193".
    static func clean(_ text: String) -> String { String(text.filter { $0.isASCII && $0.isNumber }.prefix(6)) }

    var body: some View {
        HStack(spacing: 6) {
            ForEach(0..<6, id: \.self) { i in
                if i == 3 { Spacer().frame(width: 4) }
                cell(i)
            }
        }
        .accessibilityHidden(true)
        .overlay {
            TextField(label, text: $code)
                .textFieldStyle(.plain).foregroundStyle(.clear).tint(.clear)
                .labelsHidden()
                .focused($focused)
                .focusEffectDisabled()
                .onSubmit(submit)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .opacity(0.02)
        }
        .contentShape(Rectangle())
        .onTapGesture { focused = true }
        .onChange(of: code) { if code != Self.clean(code) { code = Self.clean(code) } }
        .onAppear { focused = true }
    }

    private func cell(_ i: Int) -> some View {
        let digits = Array(code)
        let next = focused && i == min(digits.count, 5)
        return Text(i < digits.count ? String(digits[i]) : " ")
            .font(.system(size: 24, weight: .semibold, design: .rounded)).monospacedDigit()
            .frame(maxWidth: .infinity).frame(height: 54)
            .background(RoundedRectangle(cornerRadius: 12).fill(Ink.field))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(next ? Color.accentColor : Ink.fieldBorder, lineWidth: next ? 2 : 1))
    }
}

/// Сколько осталось до конца срока кода: время и убывающая полоса.
struct CodeTimer: View {
    let until: Date
    let l: L

    /// Доля оставшегося срока от 0 до 1.
    static func share(_ left: TimeInterval, of total: TimeInterval) -> Double { total > 0 ? min(1, max(0, left / total)) : 0 }

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { ctx in
            let left = max(0, until.timeIntervalSince(ctx.date)), seconds = Int(left)
            VStack(spacing: 6) {
                HStack {
                    Text(l.t("Код действует", "The code works for")).foregroundStyle(Ink.muted)
                    Spacer()
                    Text(String(format: "%d:%02d", seconds / 60, seconds % 60)).monospacedDigit()
                }
                .font(.system(size: 12))
                Capsule().fill(Ink.ringTrack).frame(height: 4)
                    .overlay {
                        GeometryReader { geo in
                            Capsule().fill(left > 20 ? Ink.tealDot : Ink.amberDot)
                                .frame(width: geo.size.width * Self.share(left, of: RemoteHost.pairingLifetime))
                                .animation(.linear(duration: 1), value: seconds)
                        }
                    }
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .combine)
        }
    }
}
