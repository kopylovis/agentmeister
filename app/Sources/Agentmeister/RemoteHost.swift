import CryptoKit
import Foundation

// Сторона Mac в почтовом ящике ретранслятора (remote/PROTOCOL.md, разделы 4–7), без сети: кадры приходят в
// receive, уходят через send. Все на главном потоке, одно последовательное место для шифров каждого канала.

enum RelayFrame {
    static let ready: UInt8 = 0x00, data: UInt8 = 0x01, open: UInt8 = 0x02, close: UInt8 = 0x03
    static let tokenAdd: UInt8 = 0x10, tokenDel: UInt8 = 0x11, tokensClear: UInt8 = 0x12
    /// Push без содержимого через ретранслятор: вид (1 approval, 2 waiting, 3 done) и токен FCM телефона.
    static let push: UInt8 = 0x13, pushBox: UInt8 = 0x14
    /// Спросить ретранслятор, отвечает ли телефон этого потока. Нет: ретранслятор закроет поток.
    static let probe: UInt8 = 0x15

    static func sid(_ kind: UInt8, _ sid: UInt32, _ payload: Data = Data()) -> Data {
        Data([kind]) + withUnsafeBytes(of: sid.bigEndian) { Data($0) } + payload
    }

    static func tokenAdd(_ hash: Data, once: Bool, expires: UInt64) -> Data {
        Data([tokenAdd]) + hash + [once ? 1 : 0] + withUnsafeBytes(of: expires.bigEndian) { Data($0) }
    }
}

/// Состояние сопряжения для окна настроек.
enum RemotePairing: Equatable {
    case idle
    /// QR показан: ссылка на страницу телефона с кодом сопряжения после #.
    case waiting(link: String, expires: Date)
    /// Телефон прошел рукопожатие: нужно вписать шесть цифр с его экрана. device и mac прислал он сам.
    case confirm(device: String, mac: Bool = false, attemptsLeft: Int, expires: Date)
    case paired(name: String)
    case failed(Failure)

    enum Failure: Equatable { case relayDropped, phoneLeft, timedOut, wrongCode, tooMany }
}

@MainActor
final class RemoteHost {
    static let skew: TimeInterval = 120
    static let replayWindow: TimeInterval = 300
    static let pairingLifetime: TimeInterval = 120
    /// Сколько устройств можно сопрячь. Ретранслятор держит на ящик 64 токена вместе с одноразовым токеном QR и
    /// на 65-м закрывает ящик (relay.py TOKEN_ADD).
    static let maxPhones = 64

    /// Вкладки, вывод которых сейчас слушаем.
    private var watched: Set<String> = []

    private final class Channel {
        /// leaving: устройство убрало себя (unpair), канал ждет, пока оно прочтет ответ и закроет его.
        enum Phase { case handshake, waitingFirst, live, leaving, closed }
        let sid: UInt32
        var phase = Phase.handshake
        var send: NoiseCipher?
        var recv: NoiseCipher?
        /// Чей канал: сопряженный телефон или сопряжение (nil, пока его не подтвердили).
        var phoneId: String?
        var pairing = false
        var phonePub: Data?
        var device = ""
        /// Сопрягается другой Mac, с его слов.
        var isMac = false
        /// Версия приложения из hello сопряжения и был ли в этом канале hello после него.
        var app: RemoteStore.App?
        var introduced = false
        var sas = ""
        /// Телефон спросил список вкладок: дальше Mac сам присылает его, когда он меняется.
        var watching = false
        /// Вошли ключом уведомлений: канал только слушает события (`alert`).
        var alertsOnly = false
        /// Потоки браузера телефона этого канала (web-open): номер → соединение с mihomo.
        var web: [Int: WebFlow] = [:]
        var nextWeb = 1
        /// Спрашивал режимы и обновление, дальше получает их сам.
        var wantsStatus = false
        /// Показывает заряд и загрузку Mac, дальше получает их сам.
        var wantsLoad = false
        /// Потоки, которые ждут mihomo.
        var webWaiting = 0
        /// Куски страниц, которым пока нет места в канале, по порядку прихода, и сколько таких уже в пути.
        var webQueue: [(stream: Int, data: Data)] = []
        var webLine = RemoteWebLine()
        /// Ответы, которые еще готовятся: git и agentmeister работают не мгновенно.
        var pending = 0
        /// Поиск по перепискам: новый запрос снимает прошлый, иначе по мере набора они шли бы все разом.
        var search: Task<Void, Never>?
        /// Вкладка, об изменениях экрана которой сообщать (screen-watch).
        var screenTab: String?
        /// Уже сообщили, а свежий экран еще не просили: второй раз незачем, медленную связь это не забивает.
        var screenTold = false
        /// Метка вопроса с вариантами, который телефон видел последним, по вкладкам: телефон без mark отвечает на него.
        var choices: [String: String] = [:]
        var preview: (tab: String, session: String, link: String, file: CodexPreview)?
        var preparingPreview = false
        /// Когда устройство попросило убрать себя.
        var leftAt: Date?
        init(sid: UInt32) { self.sid = sid }
    }

    /// Поток браузера и сколько байт в нем еще в пути. Чтение у mihomo стоит, пока телефон не принял прежнее (window из
    /// web-open), пока кусок этого потока ждет места в канале или пока сам Mac не успевает отправлять: иначе большая
    /// загрузка копилась бы в памяти.
    @MainActor
    private final class WebFlow {
        let window: Int?
        var stream: RemoteWebStream?
        /// Байты, которые ушли телефону, и которые он подтвердил.
        var sent = 0
        var acked = 0
        /// Неподтвержденные кадры: номер в канале и с какого байта потока начинается.
        var frames: [(n: Int, start: Int)] = []
        /// Последний кадр канала перед ответом `web`. Первое сообщение телефона об этом потоке значит, что ответ дошел,
        /// а с ним и все, что ушло раньше.
        var born: Int?
        /// Куски в webQueue, и закрыл ли mihomo соединение: телефон узнает об этом после них.
        var queued = 0
        var ended = false
        /// Байты телефона, принятые, но еще не подтвержденные ему.
        var owed = 0
        private var paused = false
        init(window: Int?) { self.window = window }

        func update(held: Bool) {
            let stop = held || queued > 0 || window.map { sent - acked >= $0 } ?? false
            guard stop != paused else { return }
            paused = stop
            stream?.pause(stop)
        }
    }

    /// Событие, которое ушло телефону только по каналу, и от телефона с тех пор ничего не пришло.
    private struct Unheard {
        let event: RemotePushEvent
        let phone: String
        let at: Date
    }

    private struct Offer {
        let psk: Data
        let token: String
        let expires: Date
        var sid: UInt32?
        var attempts = 3
    }

    private let macKey: NoiseKey
    private let mailbox: String
    private let relayURL: String
    private let pageURL: String
    private let now: () -> Date
    private let sendFrame: (Data) -> Void
    private(set) var phones: [RemoteStore.Phone]
    private var channels: [UInt32: Channel] = [:]
    private var seenEphemeral: [Data: Date] = [:]
    private var offer: Offer?
    private(set) var connected = false
    /// Ретранслятор сказал в READY, что умеет push (у него ключ Firebase).
    private(set) var relayCanPush = false
    /// Ретранслятор понимает PUSH_BOX (push с зашифрованным текстом). Старый закрыл бы ящик на незнакомом кадре.
    private(set) var relayCanPushBox = false
    /// Ретранслятор понимает PROBE.
    private var relayCanProbe = false
    private var unheard: [Unheard] = []
    /// Дольше уснувший телефон на ретрансляторе не держится: 50 секунд тишины и закрытие.
    static let unheardLifetime: TimeInterval = 90
    /// Телефон ушел, не получив события: отправить их через push.
    var onUnheard: (String, [RemotePushEvent]) -> Void = { _, _ in }
    /// Окно потока браузера: столько байт в пути без подтверждения.
    static let webWindow = 512 * 1024
    /// Принятое от телефона подтверждаем не по кадру, а набрав столько: у https много мелких кусков, и подтверждение на
    /// каждый занимало бы место в очереди ретранслятора. Остаток меньше окна, поэтому телефон на нем не встанет.
    static let webAckStep = 64 * 1024
    private var webHeld = false
    /// Вкладки для телефона. Без источника Mac отвечает на запросы о вкладках отказом.
    weak var source: RemoteTabSource?
    /// Запросы разрешения Claude Code (этап 1e).
    weak var approvals: RemoteApprovalSource?
    weak var web: RemoteWebSource?
    /// Сколько потоков браузера держит один телефон: страница открывает их десятками, но не сотнями.
    static let webStreams = 48
    static let pendingLimit = 32
    private var lastTabs: [RemoteTab]?
    private var lastNotes: [RemoteNote]?
    private var lastStatus: RemoteStatus?
    private var lastLoad: MacLoad?
    private var loadAt: Date?
    /// Как часто мерить заряд и загрузку для телефонов, которые их показывают.
    static let loadEvery: TimeInterval = 6
    /// Номера недавних запросов send: повтор после обрыва связи не отправит запрос агенту второй раз.
    private var seenRequests: [String] = []
    /// Открытые по просьбе телефона вкладки: «телефон req» -> ответ. Связь оборвалась до ответа, телефон просит еще
    /// раз с тем же req и получает ту же вкладку, а не вторую.
    private var opened: [(req: String, reply: [String: Any])] = []
    /// То же, пока вкладка еще открывается: worktree параллельной задачи создается не сразу.
    private var opening: [String: Task<Result<RemoteOpened, RemoteRefusal>, Never>] = [:]
    /// Забранное из очереди Claude Code: «телефон req» -> текст. Там его уже нет, и потерянный по дороге ответ был бы
    /// потерянным сообщением.
    private var taken: [(req: String, tab: String, text: String)] = []
    /// Кому отдать текст, который еще забирают. Повтор из нового канала встает на место прежнего.
    private var taking: [String: (Result<String, RemoteRefusal>) -> UInt32?] = [:]
    /// Текст ушел в канал, а тот мог умереть молча: пока телефон в нем ничего не прислал, дошел ли он, неизвестно.
    private var unproven: [(sid: UInt32, req: String?, tab: String, text: String)] = []
    /// Текст, за которым еще могут вернуться: не пришли, и он встанет обратно в поле вкладки.
    private var unclaimed: [String: Task<Void, Never>] = [:]
    var queueHold: TimeInterval = 20
    /// Последние события для других Mac: после сна и обрыва связи досылаем те, что еще в силе.
    private var recentAlerts: [RemotePushEvent] = []
    static let alertsKept = 50
    static let alertLifetime: TimeInterval = 3600
    /// Файлы с телефона, которые еще собираются по частям.
    var uploads = RemoteUploads()
    static let screenLimit = 48_000

    var onPairing: (RemotePairing) -> Void = { _ in }
    /// Список телефонов изменился здесь (сопряжение): сохранить в phones.json.
    var onPhonesChanged: ([RemoteStore.Phone]) -> Void = { _ in }
    /// Перечитать phones.json, если файл изменился. Мост опрашивает его раз в 2 секунды, а отозванный за это время
    /// телефон мог бы прислать push или rekey, и список отсюда вернул бы его в файл.
    var refreshPhones: () -> Void = {}
    /// Устройство что-то сделало с этим Mac: в журнал.
    var onAction: (RemoteJournal.Entry) -> Void = { _ in }
    var onLiveChanged: (Int) -> Void = { _ in }

    /// Имя этого Mac из «Основные → Общий доступ» (до 64 символов): телефон показывает его вместо «My Mac».
    nonisolated static var macName: String { String((Host.current().localizedName ?? "Mac").prefix(64)) }

    /// Отпечаток публичного ключа Mac: первые 6 байт SHA-256 по 4 знака через точку, как в настройках телефона.
    nonisolated static func fingerprint(_ publicKey: Data) -> String {
        let hex = SHA256.hash(data: publicKey).prefix(6).map { String(format: "%02X", $0) }.joined()
        return stride(from: 0, to: hex.count, by: 4).map { i in
            String(hex[hex.index(hex.startIndex, offsetBy: i)..<hex.index(hex.startIndex, offsetBy: min(i + 4, hex.count))])
        }.joined(separator: " · ")
    }

    init(macKey: NoiseKey, mailbox: String, relayURL: String, pageURL: String, phones: [RemoteStore.Phone],
         now: @escaping () -> Date = Date.init, send: @escaping (Data) -> Void) {
        self.macKey = macKey
        self.mailbox = mailbox
        self.relayURL = relayURL
        self.pageURL = pageURL
        self.phones = phones
        self.now = now
        self.sendFrame = send
    }

    /// Каналы уведомлений не в счет: они открыты всегда, а число говорит, кто сейчас управляет.
    var liveCount: Int { channels.values.filter { $0.phase == .live && !$0.alertsOnly }.count }
    /// Чьи это каналы: по ним в настройках видно, кто из устройств на связи.
    var livePhones: Set<String> { Set(channels.values.filter { $0.phase == .live && !$0.alertsOnly }.compactMap(\.phoneId)) }
    /// Телефоны, которые сейчас смотрят вкладки или запросы: им push не нужен.
    var watchingPhones: Set<String> {
        Set(channels.values.filter { $0.watching && $0.phase == .live }.compactMap(\.phoneId))
    }

    private static func hash(_ token: String) -> Data { Data(SHA256.hash(data: Data(token.utf8))) }

    // MARK: ретранслятор

    /// READY: ретранслятор все держит в памяти, поэтому после каждого подключения токены заново.
    func ready(flags: UInt8 = 0) {
        connected = true
        relayCanPush = flags & 0x01 != 0
        relayCanPushBox = flags & 0x03 == 0x03
        relayCanProbe = flags & 0x04 != 0
        sendFrame(Data([RelayFrame.tokensClear]))
        for p in phones {
            if let h = Data(hexString: p.token_sha256), h.count == 32 { sendFrame(RelayFrame.tokenAdd(h, once: false, expires: 0)) }
        }
        if let offer, offer.sid == nil {
            sendFrame(RelayFrame.tokenAdd(Self.hash(offer.token), once: true, expires: UInt64(offer.expires.timeIntervalSince1970)))
        }
        Set(unheard.map(\.phone)).forEach(pushUnheard)
    }

    /// Событие только что ушло этим телефонам по каналу. Канал мог умереть молча (сон, смена сети), поэтому помним
    /// событие, пока телефон не отзовется, и просим ретранслятор проверить связь сразу.
    func expect(_ events: [RemotePushEvent], from phones: Set<String>) {
        let t = now()
        unheard.removeAll { t.timeIntervalSince($0.at) > Self.unheardLifetime }
        for p in phones { unheard += events.map { Unheard(event: $0, phone: p, at: t) } }
        guard connected, relayCanProbe else { return }
        for ch in channels.values where ch.phase == .live && !ch.alertsOnly && ch.phoneId.map(phones.contains) == true {
            sendFrame(RelayFrame.sid(RelayFrame.probe, ch.sid))
        }
    }

    private func pushUnheard(_ phone: String) {
        guard !watchingPhones.contains(phone) else { return }
        let t = now()
        let lost = unheard.filter { $0.phone == phone && t.timeIntervalSince($0.at) <= Self.unheardLifetime }.map(\.event)
        unheard.removeAll { $0.phone == phone }
        let still = inForce(lost)
        if !still.isEmpty { onUnheard(phone, still) }
    }

    /// Ящик закрыт: каналы пропали вместе с ним. Неуслышанные события ждут следующего READY.
    func disconnected() {
        connected = false
        relayCanProbe = false
        webHeld = false
        relayCanPush = false
        relayCanPushBox = false
        channels.values.forEach { ch in
            ch.phase = .closed
            ch.web.values.forEach { $0.stream?.close() }
        }
        let gone = Array(channels.values)
        channels.removeAll()
        left(gone)
        gone.forEach { returnQueue(of: $0.sid) }
        onLiveChanged(0)
        if offer?.sid != nil { failPairing(.relayDropped) }
    }

    func receive(_ frame: Data) {
        let f = Data(frame)
        guard let kind = f.first else { return }
        guard kind != RelayFrame.ready else { return ready(flags: f.count > 1 ? f[f.startIndex + 1] : 0) }
        guard f.count >= 5 else { return }
        let sid = f[1..<5].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        switch kind {
        case RelayFrame.open:
            channels[sid] = Channel(sid: sid)
        case RelayFrame.close:
            drop(sid, tellRelay: false)
        case RelayFrame.data:
            refreshPhones()
            guard let ch = channels[sid], ch.phase != .leaving else { return }
            let payload = Data(f.dropFirst(5))
            ch.phase == .handshake ? handshake(ch, payload) : transport(ch, payload)
        default:
            break
        }
    }

    private func drop(_ sid: UInt32, tellRelay: Bool) {
        guard let ch = channels.removeValue(forKey: sid) else { return }
        ch.phase = .closed
        ch.web.values.forEach { $0.stream?.close() }
        ch.web.removeAll()
        if tellRelay { sendFrame(RelayFrame.sid(RelayFrame.close, sid)) }
        left([ch])
        returnQueue(of: sid)
        if let phone = ch.phoneId, unheard.contains(where: { $0.phone == phone }) { pushUnheard(phone) }
        if ch.pairing, offer?.sid == sid {
            failPairing(.phoneLeft)
        } else if connected, ch.phoneId == nil, !ch.pairing, let offer, offer.sid == nil {
            // канал закрылся, не дойдя до рукопожатия, а одноразовый токен ретранслятор уже снял: вернуть его,
            // иначе QR на экране выглядит действующим, но никого не пускает
            sendFrame(RelayFrame.tokenAdd(Self.hash(offer.token), once: true, expires: UInt64(offer.expires.timeIntervalSince1970)))
        }
        onLiveChanged(liveCount)
    }

    /// Каналы кончились: до этой минуты их устройства и были на связи.
    private func left(_ gone: [Channel]) {
        let ids = Set(gone.filter { $0.introduced && !$0.alertsOnly }.compactMap(\.phoneId))
        guard !ids.isEmpty else { return }
        refreshPhones()
        let known = phones.indices.filter { ids.contains(phones[$0].id) }
        guard !known.isEmpty else { return }
        for i in known { phones[i].seen = now().timeIntervalSince1970 }
        onPhonesChanged(phones)
    }

    // MARK: рукопожатие

    /// Сначала IK для сопряженных телефонов, потом IKpsk1, если идет сопряжение. Какой шаблон у телефона,
    /// Mac заранее не знает: неудачная попытка ничего не меняет, второе рукопожатие начинается с чистого листа.
    private func handshake(_ ch: Channel, _ msg1: Data) {
        let t = now()
        seenEphemeral = seenEphemeral.filter { t.timeIntervalSince($0.value) < Self.replayWindow }
        guard msg1.count > NoiseP256.publicLength else { return drop(ch.sid, tellRelay: true) }
        let e = Data(msg1.prefix(NoiseP256.publicLength))
        guard seenEphemeral[e] == nil else { return drop(ch.sid, tellRelay: true) }

        if !phones.isEmpty, let hs = try? NoiseHandshake(pattern: .ik, initiator: false, mailbox: mailbox, s: macKey),
           let payload = try? hs.read(msg1), let rs = hs.remoteStatic,
           let i = phones.firstIndex(where: { Data(b64u: $0.pub) == rs || $0.next.flatMap { Data(b64u: $0) } == rs }), fresh(payload, t) {
            seenEphemeral[e] = t
            ch.phoneId = phones[i].id
            // телефон вошел новым ключом: смена закончена, старый больше не принимаем
            if let next = phones[i].next, Data(b64u: next) == rs {
                phones[i].pub = next
                phones[i].next = nil
                onPhonesChanged(phones)
            }
            return answer(ch, hs)
        }
        // ключ уведомлений другого Mac: он работает без Touch ID, поэтому канал с ним ничего, кроме событий, не дает
        if phones.contains(where: { $0.alertPub != nil }),
           let hs = try? NoiseHandshake(pattern: .ik, initiator: false, mailbox: mailbox, s: macKey),
           let payload = try? hs.read(msg1), let rs = hs.remoteStatic,
           let phone = phones.first(where: { $0.alertPub.flatMap { Data(b64u: $0) } == rs }), fresh(payload, t) {
            seenEphemeral[e] = t
            ch.phoneId = phone.id
            ch.alertsOnly = true
            return answer(ch, hs)
        }
        if let offer, offer.sid == nil, t < offer.expires,
           let hs = try? NoiseHandshake(pattern: .ikpsk1, initiator: false, mailbox: mailbox, s: macKey, psk: offer.psk),
           let payload = try? hs.read(msg1), let rs = hs.remoteStatic, fresh(payload, t) {
            seenEphemeral[e] = t
            ch.pairing = true
            ch.phonePub = rs
            ch.device = Self.device(payload)
            self.offer?.sid = ch.sid
            answer(ch, hs)
            if ch.phase != .closed, let hash = try? hs.handshakeHash { ch.sas = NoiseCrypto.sas(hash) }
            return
        }
        drop(ch.sid, tellRelay: true)
    }

    /// Первое сообщение телефона: ts не дальше 120 секунд от часов Mac. По нему Mac больше ничего не делает:
    /// полезная нагрузка первого сообщения не защищена от повтора (PROTOCOL.md, раздел 4).
    private func fresh(_ payload: Data, _ t: Date) -> Bool {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let ts = obj["ts"] as? NSNumber else { return false }
        return abs(t.timeIntervalSince1970 - ts.doubleValue) <= Self.skew
    }

    /// Модель телефона со слов телефона: до 40 символов, без управляющих.
    nonisolated static func device(_ payload: Data) -> String {
        guard let obj = try? JSONSerialization.jsonObject(with: payload) as? [String: Any],
              let raw = (obj["name"] as? String).flatMap({ $0.isEmpty ? nil : $0 }) ?? obj["device"] as? String
        else { return "" }
        let clean = String(String.UnicodeScalarView(raw.unicodeScalars.filter {
            !CharacterSet.controlCharacters.contains($0) && !CharacterSet.illegalCharacters.contains($0)
        })).trimmingCharacters(in: .whitespaces)
        return String(clean.prefix(40))
    }

    private func answer(_ ch: Channel, _ hs: NoiseHandshake) {
        guard let msg2 = try? hs.write(Data(#"{"v":1}"#.utf8)), let ciphers = try? hs.split() else {
            return drop(ch.sid, tellRelay: true)
        }
        ch.send = ciphers.send
        ch.recv = ciphers.recv
        ch.phase = .waitingFirst
        sendFrame(RelayFrame.sid(RelayFrame.data, ch.sid, msg2))
    }

    // MARK: канал

    private func transport(_ ch: Channel, _ data: Data) {
        guard let recv = ch.recv, let plain = try? NoiseCrypto.open(recv, data),
              let msg = try? JSONSerialization.jsonObject(with: plain) as? [String: Any] else {
            return drop(ch.sid, tellRelay: true)
        }
        if !ch.alertsOnly, let phone = ch.phoneId { unheard.removeAll { $0.phone == phone } }
        unproven.removeAll { $0.sid == ch.sid }
        if ch.phase == .waitingFirst {
            // только первое сообщение телефона подтверждает его эфемерный ключ: до этого Mac ему ничего не шлет
            ch.phase = .live
            if ch.pairing {
                guard let offer, offer.sid == ch.sid else { return drop(ch.sid, tellRelay: true) }
                ch.isMac = msg["kind"] as? String == "mac"
                ch.app = msg["app"].map(RemoteStore.App.init(wire:))
                return onPairing(.confirm(device: ch.device, mac: ch.isMac, attemptsLeft: offer.attempts, expires: offer.expires))
            }
            // после сна того Mac прежний канал еще числится живым и занимает место на ретрансляторе
            if ch.alertsOnly { dropAlerts(of: ch.phoneId, except: ch.sid) }
            onLiveChanged(liveCount)
        }
        if ch.pairing && ch.phoneId == nil { return }  // пока код не введен, канал пропускает только ожидание
        if msg["t"] as? String == "hello" { introduced(ch, msg) }
        handle(ch, msg)
    }

    /// Что устройство сказало о себе в `hello`: другой ли это Mac и какая у него версия приложения.
    private func introduced(_ ch: Channel, _ msg: [String: Any]) {
        guard let i = phones.firstIndex(where: { $0.id == ch.phoneId }) else { return }
        var phone = phones[i]
        // сопрягли до того, как Mac стал себя называть
        if msg["kind"] as? String == "mac" { phone.kind = "mac" }
        // без версии о старом приложении говорит только первый hello канала: дальше им проверяют связь
        if msg["app"] != nil || !ch.introduced && !ch.alertsOnly { phone.app = RemoteStore.App(wire: msg["app"]) }
        if !ch.introduced, !ch.alertsOnly { phone.seen = now().timeIntervalSince1970 }
        ch.introduced = true
        guard phone != phones[i] else { return }
        phones[i] = phone
        onPhonesChanged(phones)
    }

    /// Метка всего, что в ответе screen, кроме номера запроса.
    static func screenHash(_ screen: [String: Any]) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: screen, options: [.sortedKeys])) ?? Data()
        return Data(NoiseCrypto.sha256(data).prefix(8)).hex
    }

    /// Номер запроса, который уходит обратно в ответе: число или строка. JSON с числом -1e400 разбирается в
    /// бесконечность, и ответ с ней не записать, поэтому такой запрос остается без номера.
    static func requestId(_ raw: Any?) -> Any? {
        if let text = raw as? String { return text }
        if let number = raw as? NSNumber, number.doubleValue.isFinite { return number }
        return nil
    }

    private func reply(_ ch: Channel, _ obj: [String: Any]) {
        // бесконечность и прочее, чего нет в JSON, data(withJSONObject:) встречает исключением Objective-C, а его try? не ловит
        guard ch.phase != .leaving else { return }
        guard let send = ch.send, JSONSerialization.isValidJSONObject(obj),
              let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return drop(ch.sid, tellRelay: true) }
        // ответ больше одного сообщения Noise: отказ на этот запрос, а не обрыв всего канала
        if data.count > NoiseCrypto.maxPlaintext, let id = obj["id"], obj["t"] as? String != "error" {
            return reply(ch, ["t": "error", "error": "too-big", "id": id])
        }
        // событие без номера, которое не влезло: пропускаем его, а не рвем канал (seal бы не смог)
        if data.count > NoiseCrypto.maxPlaintext { return }
        guard let sealed = try? NoiseCrypto.seal(send, data) else { return drop(ch.sid, tellRelay: true) }
        sendFrame(RelayFrame.sid(RelayFrame.data, ch.sid, sealed))
    }

    /// Текст из очереди стерт на этом Mac. sid: канал, в который он ушел, nil: того канала уже нет.
    private func tookFromQueue(_ text: String, tab: String, req: String?, sid: UInt32?) {
        if let req {
            taken.append((req, tab, text))
            if taken.count > 16 { taken.removeFirst(taken.count - 16) }
        }
        if let sid { unproven.append((sid, req, tab, text)) } else { returnQueue(text, tab: tab, req: req) }
    }

    /// Канал закрылся, а телефон после ответа с текстом в нем промолчал.
    private func returnQueue(of sid: UInt32) {
        let lost = unproven.filter { $0.sid == sid }
        unproven.removeAll { $0.sid == sid }
        lost.forEach { returnQueue($0.text, tab: $0.tab, req: $0.req) }
    }

    /// Текст до телефона не дошел: ждем повтора с тем же req, а без него возвращаем в поле вкладки.
    private func returnQueue(_ text: String, tab: String, req: String?) {
        guard let req else {
            source?.remoteQueueBack(tab, text: text)
            return
        }
        unclaimed[req]?.cancel()
        unclaimed[req] = Task { [weak self, queueHold] in
            try? await Task.sleep(for: .seconds(queueHold))
            guard !Task.isCancelled, let self else { return }
            self.unclaimed[req] = nil
            self.taken.removeAll { $0.req == req }
            self.source?.remoteQueueBack(tab, text: text)
        }
    }

    /// Прикладные сообщения (раздел 8): вкладки, экран, запрос и клавиши. Разрешения приходят с этапом 1e.
    private func handle(_ ch: Channel, _ msg: [String: Any]) {
        let id = Self.requestId(msg["id"])
        func answer(_ obj: [String: Any]) {
            var out = obj
            if let id { out["id"] = id }
            reply(ch, out)
        }
        func refuse(_ error: String) { answer(["t": "error", "error": error]) }
        /// Ответ, который готовится в фоне. За это время канал мог закрыться или смениться.
        @discardableResult
        func later(_ work: @escaping @MainActor () async -> Result<[String: Any], RemoteRefusal>) -> Task<Void, Never>? {
            guard ch.pending < Self.pendingLimit else {
                refuse("busy")
                return nil
            }
            ch.pending += 1
            let sid = ch.sid
            return Task { [weak self] in
                let result = await work()
                ch.pending -= 1
                guard let self, self.channels[sid] === ch else { return }
                switch result {
                case .success(let out): answer(out)
                case .failure(let r): refuse(r.rawValue)
                }
            }
        }
        /// Просьба открыть вкладку с номером req. nil: номера нет, старый телефон.
        let openReq = (msg["req"] as? String).flatMap { $0.isEmpty || $0.count > 64 ? nil : (ch.phoneId ?? "") + " " + $0 }
        /// Повтор просьбы, на которую вкладка уже открылась: прежний ответ.
        func repeated() -> Bool {
            guard let openReq, let i = opened.firstIndex(where: { $0.req == openReq }) else { return false }
            let old = opened[i].reply
            // ту вкладку уже закрыли: прежний ответ увел бы в никуда, открываем заново
            guard let tab = old["tab"] as? String, source?.remoteTabs().contains(where: { $0.id == tab }) == true else {
                opened.remove(at: i)
                return false
            }
            answer(old.merging(["repeat": true]) { a, _ in a })
            return true
        }
        func remember(_ reply: [String: Any]) {
            guard let openReq, reply["tab"] != nil else { return }
            opened.append((openReq, reply))
            if opened.count > 64 { opened.removeFirst(opened.count - 64) }
        }
        func answerOpened(_ tab: String) {
            let reply = ["t": "opened", "tab": tab]
            remember(reply)
            answer(reply)
        }
        /// Открыть вкладку в фоне. Повтор, пока она открывается, ждет ее же.
        func openLater(_ work: @escaping @MainActor () async -> Result<RemoteOpened, RemoteRefusal>) {
            if repeated() { return }
            guard ch.pending < Self.pendingLimit else { return refuse("busy") }
            let task = openReq.flatMap { opening[$0] } ?? Task { [weak self] in
                let result = await work()
                if case .success(let opened) = result { remember(opened.json) }
                if let openReq { self?.opening[openReq] = nil }
                self?.refreshTabs()
                return result
            }
            if let openReq { opening[openReq] = task }
            later { await task.value.map(\.json) }
        }
        if ch.alertsOnly {
            guard msg["t"] as? String == "hello" else { return refuse("not-allowed") }
            answer(["t": "hello", "v": 1, "name": Self.macName, "alerts": true, "at": now().timeIntervalSince1970])
            if let since = (msg["since"] as? NSNumber)?.doubleValue { missedAlerts(since).forEach { reply(ch, $0.alert) } }
            return
        }
        let tab = msg["tab"] as? String ?? ""
        let access = phones.first { $0.id == ch.phoneId }?.allowed ?? .all
        guard access.allows(msg) else { return refuse("not-allowed") }
        /// Записать в журнал, что устройство сделало. place: вкладка запроса, если проект не назван.
        func log(_ what: RemoteJournal.What, project: String? = nil, place named: String? = nil, text: String? = nil, direct: Bool? = nil,
                 action: String? = nil, force: Bool? = nil) {
            guard let phone = ch.phoneId else { return }
            let place = named ?? project.map { id in source?.remoteProjects().first { $0.id == id }?.name ?? "" } ?? source?.remoteTabs().first { $0.id == tab }?.project
            onAction(.init(at: now().timeIntervalSince1970, phone: phone, what: what, place: place?.isEmpty == false ? place : nil,
                           text: text.map { RemotePushEvent.clip($0, 80) }, direct: direct == true ? true : nil,
                           action: action, force: force == true ? true : nil))
        }
        switch msg["t"] as? String {
        case "hello":
            // имя Mac: телефон ставит его вместо имени по умолчанию, если свое ему не давали
            var out: [String: Any] = ["t": "hello", "v": 1, "name": Self.macName]
            // кнопка перевода в строке ввода телефона: только если на Mac есть чем переводить
            if source?.remoteCanTranslate() == true { out["translate"] = true }
            // кнопка перезапуска Agentmeister на главной телефона
            if source != nil { out["restart"] = true }
            // режимы и обновления (status, mode-set, update)
            if source != nil { out["status"] = true }
            // заряд и загрузка (load)
            if source != nil { out["load"] = true }
            // почему оборвался ход (failed во вкладках)
            if source != nil { out["turnFailed"] = true }
            // чего сессия ждет после хода (waits во вкладках)
            if source != nil { out["turnWaits"] = true }
            // запуск вкладки (starting в tabs)
            if source != nil { out["starting"] = true }
            // продолжить завершенную вкладку (tab-resume)
            if source != nil { out["tabResume"] = true }
            // переставить вкладку (tab-move)
            if source != nil { out["tabMove"] = true }
            // переименовать вкладку (tab-rename), у которой в списке canRename
            if source != nil { out["tabRename"] = true }
            // уведомления для другого Mac; at: время этого Mac, раньше него пропущенного нет
            out["alerts"] = true
            out["at"] = now().timeIntervalSince1970
            // устройство само убирает себя из списка (unpair)
            out["unpair"] = true
            // плашка «В очереди» с правкой сообщения на телефоне
            if source != nil { out["queueEdit"] = true }
            // модель вкладки и ее смена (models, model-set)
            if source != nil { out["models"] = true }
            // уровни усилия в models и их смена (effort-set)
            if source != nil { out["efforts"] = true }
            // клавиши сверх старого списка
            if source != nil { out["keys"] = RemoteInput.extraKeys }
            // key сверяет mark с вопросом на экране
            if source != nil { out["keyMark"] = true }
            // hash экрана и короткий ответ на have
            if source != nil { out["screenHash"] = true }
            // прочитанные заметки (notes-read)
            if source != nil { out["notesRead"] = true }
            // агенты workflow в subtasks
            if source != nil { out["flows"] = true }
            // остановка подзадач (subtask-stop)
            if source != nil { out["subtaskStop"] = true }
            // экран проекта с диффом (project, changes, diff)
            if source != nil { out["changes"] = true }
            // параллельные задачи (parallel-new, parallel-open, parallel-finish, parallel-runs)
            if source != nil { out["parallel"] = true }
            // поиск по перепискам и их чтение (search, read)
            if source != nil { out["search"] = true }
            // сообщения об изменении экрана (screen-watch)
            if source != nil { out["screenEvents"] = true }
            // агенты на Mac: телефон показывает в новой сессии только их, а Ori только Mac, который его знает
            if let agents = source?.remoteAgents(), !agents.isEmpty { out["agents"] = agents }
            if let model = source?.remoteOriModel() { out["oriModel"] = model }
            // новая сессия напрямую (direct в new и parallel-open)
            if source != nil { out["direct"] = true }
            // файлы к первому запросу, пока вкладки еще нет (project вместо tab в file)
            if source != nil { out["newFiles"] = true }
            // контекст вкладки Codex в новый Claude Code (move-to-claude)
            if source != nil { out["moveToClaude"] = true }
            // повтор new, parallel-new, parallel-open и move-to-claude с тем же req второй вкладки не открывает
            if source != nil { out["openReq"] = true }
            // повтор queue-edit с тем же req получает прежний текст
            if source != nil { out["queueReq"] = true }
            answer(access.hello(out))
        case "tabs":
            guard let source else { return refuse("unsupported") }
            ch.watching = true
            let tabs = source.remoteTabs()
            lastTabs = tabs
            answer(["t": "tabs", "tabs": RemoteTab.wire(tabs)])
        case "screen":
            guard let source else { return refuse("unsupported") }
            // from: телефон листает историю над экраном и держит верх на месте
            let from = (msg["from"] as? NSNumber).map(\.intValue)
            let to = (msg["to"] as? NSNumber).map(\.intValue)
            if to == nil, tab == ch.screenTab { ch.screenTold = false }
            guard let screen = source.remoteScreen(tab, from: from, to: to)?.fit(limit: Self.screenLimit) else { return refuse(RemoteRefusal.noTab.rawValue) }
            var out: [String: Any] = ["t": "screen", "tab": tab, "lines": screen.lines, "runs": screen.runs.map { $0.map(\.json) }]
            if let first = screen.rows.first { out["first"] = first }
            // номер строки терминала у каждой строки: Mac склеивает перенесенные терминалом строки, и first + i врет
            if screen.rows.count == screen.lines.count { out["rows"] = screen.rows }
            if let oldest = screen.oldest { out["oldest"] = oldest }
            if let cols = screen.cols { out["cols"] = cols }
            if let card = screen.card { out["card"] = card.json }
            if let choice = screen.choice { out["choice"] = choice.json }
            if to == nil { ch.choices[tab] = screen.choice?.mark }
            if let s = screen.suggestion { out["suggestion"] = s }
            if let d = screen.draft { out["draft"] = d }
            if !screen.prompts.isEmpty { out["prompts"] = screen.prompts.map { [$0.row, $0.text] as [Any] } }
            // фон строк: только если он у кого-то есть, "" значит без фона
            if screen.fills.count == screen.lines.count, screen.fills.contains(where: { $0 != nil }) { out["fills"] = screen.fills.map { $0 ?? "" } }
            if let m = screen.meter, !m.isEmpty { out["meter"] = m.json }
            if let model = screen.model { out["model"] = model.json }
            if let s = screen.subtasks { out["subtasks"] = s.json }
            // живой экран опрашивают каждые секунды, а меняется он редко: у кого такой же, тому хватит короткого ответа
            if from == nil, to == nil {
                let hash = Self.screenHash(out)
                if msg["have"] as? String == hash { return answer(["t": "screen", "tab": tab, "hash": hash, "same": true]) }
                out["hash"] = hash
            }
            answer(out)
        case "preview":
            guard let source, let info = source.previewSession(tab),
                  let link = CodexFiles.previewLink(msg["link"] as? String), let offset = msg["offset"] as? Int else { return refuse("bad-request") }
            if offset != 0 {
                guard let cached = ch.preview, cached.tab == tab, cached.session == info.session,
                      cached.link == link, let part = cached.file.part(offset) else { return refuse("gone") }
                answer(part)
                return
            }
            guard !ch.preparingPreview else { return refuse("busy") }
            guard ch.pending < Self.pendingLimit else { return refuse("busy") }
            ch.preparingPreview = true
            later {
                defer { ch.preparingPreview = false }
                let file = await Task.detached(priority: .userInitiated) {
                    CodexFiles(project: info.project).preview(link, session: info.session)
                }.value
                guard let file, let part = file.part(0), source.previewSession(tab)?.session == info.session else { return .failure(.gone) }
                ch.preview = (tab, info.session, link, file)
                return .success(part)
            }
        case "screen-watch":
            // сообщать, когда экран этой вкладки меняется; без tab больше не сообщать
            guard let source else { return refuse("unsupported") }
            ch.screenTab = nil
            ch.screenTold = false
            if !tab.isEmpty {
                guard watched.contains(tab) || source.remoteOutput(tab, outputHandler(tab)) else {
                    dropWatches()
                    return refuse(RemoteRefusal.noTab.rawValue)
                }
                watched.insert(tab)
                ch.screenTab = tab
            }
            dropWatches()
            answer(["t": "ok"])
        case "tab-set":
            // «Не спать» и строгий режим вкладки с телефона, как в ее меню на Mac
            guard let source else { return refuse("unsupported") }
            let awake = msg["awake"] as? Bool, strict = msg["strict"] as? Bool, before = source.remoteTabs().first { $0.id == tab }
            if let r = source.remoteSet(tab, awake: awake, strict: strict) { return refuse(r.rawValue) }
            if let strict, strict != before?.strict { log(.mode, text: "strict" + (strict ? " on" : " off")) }
            if let awake, awake != before?.awake { log(.mode, text: "awake" + (awake ? " on" : " off")) }
            answer(["t": "ok"])
            // переключатель у того, кто просил, ждет список: не держим его до следующего опроса
            refreshTabs()
        case "subtask":
            // подробности фонового агента или команды из ряда подзадач вкладки
            guard let source else { return refuse("unsupported") }
            switch source.remoteSubtask(tab, kind: msg["kind"] as? String ?? "", item: msg["item"] as? String ?? "") {
            case .failure(let r): refuse(r.rawValue)
            case .success(var detail):
                detail["t"] = "subtask"
                detail["tab"] = tab
                answer(detail)
            }
        case "subtask-stop":
            guard let source else { return refuse("unsupported") }
            let kind = msg["kind"] as? String ?? "", item = msg["item"] as? String ?? ""
            later { await source.remoteSubtaskStop(tab, kind: kind, item: item).map { ["t": "ok", "asked": $0] } }
        case "send":
            guard let source else { return refuse("unsupported") }
            guard let text = msg["text"] as? String, let req = msg["req"] as? String, !req.isEmpty, req.count <= 64 else {
                return refuse(RemoteRefusal.badText.rawValue)
            }
            if seenRequests.contains(req) { return answer(["t": "sent", "req": req, "repeat": true]) }
            if let mark = msg["answerMark"] as? String {
                if let r = source.remoteAnswerText(tab, text: text, mark: mark) { return refuse(r.rawValue) }
            } else if let r = source.remoteSend(tab, text: text, now: msg["now"] as? Bool == true) { return refuse(r.rawValue) }
            seenRequests.append(req)
            if seenRequests.count > 256 { seenRequests.removeFirst(seenRequests.count - 256) }
            log(.wrote)
            answer(["t": "sent", "req": req])
        case "file":
            // файл с телефона частями по 32 КБ; собранный ложится в uploads, телефон вставит путь в запрос
            guard let source else { return refuse("unsupported") }
            if let project = msg["project"] as? String {
                // файл к первому запросу новой сессии: вкладки еще нет
                guard msg["tab"] == nil else { return refuse("bad-request") }
                guard source.remoteProjects().contains(where: { $0.id == project }) else { return refuse(RemoteRefusal.noProject.rawValue) }
            } else {
                guard let t = source.remoteTabs().first(where: { $0.id == tab }) else { return refuse(RemoteRefusal.noTab.rawValue) }
                if t.readOnly { return refuse(RemoteRefusal.readOnly.rawValue) }
                if t.status == "exited" { return refuse(RemoteRefusal.exited.rawValue) }
            }
            guard let req = msg["req"] as? String, let name = msg["name"] as? String, name.utf8.count <= 1000,
                  let size = (msg["size"] as? NSNumber)?.intValue, let part = (msg["part"] as? NSNumber)?.intValue,
                  let parts = (msg["parts"] as? NSNumber)?.intValue, let b64 = msg["data"] as? String,
                  let data = Data(base64Encoded: b64) else { return refuse("bad-file") }
            switch uploads.receive(req: req, name: name, size: size, part: part, parts: parts, data: data) {
            case .part(let n): answer(["t": "file-part", "req": req, "part": n])
            case .done(let path): answer(["t": "file", "req": req, "path": path])
            case .refused(let code): refuse(code)
            }
        case "approvals":
            guard let approvals else { return refuse("unsupported") }
            ch.watching = true
            answer(["t": "approvals", "approvals": approvals.remoteApprovals().map(\.json)])
        case "approval":
            guard let approvals else { return refuse("unsupported") }
            let decision = msg["decision"] as? String
            guard let rid = msg["rid"] as? String, decision == "allow" || decision == "deny" else { return refuse("bad-request") }
            var answers: [String: String]?
            if let raw = msg["answers"] {
                guard let dict = raw as? [String: Any], dict.count <= 20,
                      dict.values.allSatisfy({ ($0 as? String).map { $0.utf8.count <= 2000 } ?? false }) else { return refuse("bad-request") }
                answers = dict.compactMapValues { $0 as? String }
            }
            let note = (msg["message"] as? String).map { String($0.prefix(2000)) }
            let asked = approvals.remoteApprovals().first { $0.rid == rid }.map { RemotePushEvent.approval($0, tab: nil) }
            guard approvals.remoteAnswer(rid, allow: decision == "allow", answers: answers, message: note) else { return refuse("gone") }
            if let asked, asked.ask != "permission", decision == "allow" {
                log(.answered, place: asked.project)
            } else {
                // "Bash: npm test" читается и без Bash
                let text = asked.map { $0.text.isEmpty ? $0.ask ?? "" : $0.text } ?? ""
                log(decision == "allow" ? .allowed : .denied, place: asked?.project, text: text.hasPrefix("Bash: ") ? String(text.dropFirst(6)) : text)
            }
            answer(["t": "ok"])
        case "projects":
            guard let source else { return refuse("unsupported") }
            var out: [String: Any] = ["t": "projects", "projects": source.remoteProjects().map(\.json)]
            if let routes = source.remoteRoutes() { out["routes"] = routes.json }
            answer(out)
        case "app-restart":
            // перезапуск Agentmeister с телефона: ответ уходит раньше, чем приложение закроется, иначе телефон ждал бы
            // его до таймаута. После запуска Mac сам вернется к ретранслятору, телефон переподключится
            guard let source else { return refuse("unsupported") }
            log(.restarted)
            answer(["t": "ok"])
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { source.remoteRestart() }
        case "translate":
            // перевод запроса на английский ключом Mac: телефон ставит его в свою строку ввода, человек проверяет и шлет
            guard let source else { return refuse("unsupported") }
            guard let text = msg["text"] as? String, text.count <= 20_000,
                  !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return refuse("bad-text") }
            let sid = ch.sid
            if let r = source.remoteTranslate(text, done: { [weak self, weak ch] english, reason in
                // перевод идет секунды: за это время канал мог закрыться или смениться
                guard let self, let ch, self.channels[sid] === ch else { return }
                var out: [String: Any] = ["t": "translated"]
                if let english { out["text"] = english } else { out["reason"] = String((reason ?? "").prefix(500)) }
                answer(out)
            }) { refuse(r.rawValue) }
        case "models":
            guard let source else { return refuse("unsupported") }
            switch source.remoteModels(tab) {
            case .failure(let r): refuse(r.rawValue)
            case .success(let list): answer(list.json.merging(["t": "models", "tab": tab]) { _, t in t })
            }
        case "effort-set":
            guard let source else { return refuse("unsupported") }
            if let r = source.remoteEffortSet(tab, effort: msg["effort"] as? String ?? "") { return refuse(r.rawValue) }
            answer(["t": "ok"])
        case "model-set":
            guard let source else { return refuse("unsupported") }
            if let r = source.remoteModelSet(tab, model: msg["model"] as? String ?? "") { return refuse(r.rawValue) }
            answer(["t": "ok"])
        case "queue-edit":
            // сообщения из очереди Claude Code в поле ввода телефона: несколько секунд, пока экран перерисуется
            guard let source else { return refuse("unsupported") }
            if let openReq, let old = taken.first(where: { $0.req == openReq }) {
                unclaimed.removeValue(forKey: openReq)?.cancel()
                unproven.removeAll { $0.req == openReq }
                unproven.append((ch.sid, openReq, old.tab, old.text))
                return answer(["t": "queue-text", "text": old.text, "repeat": true])
            }
            let sid = ch.sid
            /// Возвращает канал, в который ушел ответ. nil: того, кто просил, уже нет.
            let deliver: (Result<String, RemoteRefusal>) -> UInt32? = { [weak self, weak ch] result in
                guard let self, let ch, self.channels[sid] === ch else { return nil }
                switch result {
                case .success(let text): answer(["t": "queue-text", "text": text])
                case .failure(let r): refuse(r.rawValue)
                }
                return self.channels[sid] === ch ? sid : nil
            }
            if let openReq {
                let running = taking[openReq] != nil
                taking[openReq] = deliver
                if running { return }
            }
            if let r = source.remoteQueueEdit(tab, done: { [weak self] result in
                let sent = (openReq.flatMap { self?.taking.removeValue(forKey: $0) } ?? deliver)(result)
                if case .success(let text) = result { self?.tookFromQueue(text, tab: tab, req: openReq, sid: sent) }
            }) {
                if let openReq { taking[openReq] = nil }
                refuse(r.rawValue)
            }
        case "sessions":
            // последние сессии проекта для «Продолжить» в листе новой сессии
            guard let source else { return refuse("unsupported") }
            let project = msg["project"] as? String ?? ""
            switch source.remoteSessions(project: project, agent: msg["agent"] as? String) {
            case .success(let items): answer(["t": "sessions", "project": project, "items": items.map(\.json)])
            case .failure(let r): refuse(r.rawValue)
            }
        case "new" where msg["resume"] != nil:
            guard let source else { return refuse("unsupported") }
            if repeated() { return }
            // продолжение без запроса: у codex resume его не передать, а открытая вкладка его бы потеряла
            guard let session = msg["resume"] as? String, !session.isEmpty, session.count <= 64, msg["text"] == nil,
                  let route = RemoteRoute(wire: msg) else {
                return refuse("bad-request")
            }
            switch source.remoteResume(project: msg["project"] as? String ?? "", agent: msg["agent"] as? String ?? "",
                                       session: session, route: route) {
            case .success(let id):
                log(.opened, project: msg["project"] as? String ?? "", direct: msg["direct"] as? Bool)
                answerOpened(id)
            case .failure(let r): refuse(r.rawValue)
            }
        case "new":
            guard let source else { return refuse("unsupported") }
            if repeated() { return }
            guard let route = RemoteRoute(wire: msg) else { return refuse("bad-request") }
            switch source.remoteOpen(project: msg["project"] as? String ?? "", agent: msg["agent"] as? String ?? "",
                                     prompt: msg["text"] as? String, route: route,
                                     model: msg["model"] as? String) {
            case .success(let id):
                log(.opened, project: msg["project"] as? String ?? "", direct: msg["direct"] as? Bool)
                answerOpened(id)
            case .failure(let r): refuse(r.rawValue)
            }
        case "history":
            guard let source else { return refuse("unsupported") }
            switch source.remoteHistory(tab) {
            case .failure(let r): refuse(r.rawValue)
            case .success(let items): answer(["t": "history", "tab": tab, "items": RemoteHistory.fit(items)])
            }
        case "commands":
            // команды через "/" для строки ввода телефона
            guard let source else { return refuse("unsupported") }
            switch source.remoteCommands(tab) {
            case .failure(let r): refuse(r.rawValue)
            case .success(let items): answer(["t": "commands", "tab": tab, "items": RemoteCommands.fit(items).map(\.json)])
            }
        case "move-to-claude":
            guard let source else { return refuse("unsupported") }
            if repeated() { return }
            guard let direct = msg["direct"] as? Bool else { return refuse("bad-request") }
            switch source.remoteMoveToClaude(tab, direct: direct) {
            case .failure(let r): refuse(r.rawValue)
            case .success(let id):
                log(.opened, direct: direct)
                answerOpened(id)
                refreshTabs()
            }
        case "notes":
            // заметки Heads up и You should know; потом Mac сам присылает notes без id, когда они меняются
            guard let source else { return refuse("unsupported") }
            ch.watching = true
            let notes = source.remoteNotes()
            lastNotes = notes
            answer(["t": "notes", "items": notes.map(\.json)])
        case "status":
            guard let source else { return refuse("unsupported") }
            let status = source.remoteStatus()
            if lastStatus == nil { lastStatus = status }
            ch.wantsStatus = true
            ch.watching = true
            answer(status.json.merging(["t": "status"]) { _, t in t })
        case "load":
            guard let source else { return refuse("unsupported") }
            let load = source.remoteLoad()
            if !channels.values.contains(where: \.wantsLoad) { (lastLoad, loadAt) = (load, now()) }
            ch.wantsLoad = true
            answer(load.json.merging(["t": "load"]) { _, t in t })
        case "mode-set":
            guard let source else { return refuse("unsupported") }
            guard let name = msg["mode"] as? String, let on = msg["on"] as? Bool else { return refuse("bad-request") }
            later { [weak self] in
                if let r = await source.remoteMode(name, on: on) { return .failure(r) }
                log(.mode, text: name + (on ? " on" : " off"))
                self?.refreshTabs()
                return .success(["t": "ok"])
            }
        case "update":
            guard let source else { return refuse("unsupported") }
            let install = msg["install"] as? Bool ?? false
            if install {
                guard source.remoteStatus().update?.ready != nil else { return refuse("gone") }
                // ответ должен уйти раньше, чем приложение закроется
                log(.updated)
                answer(["t": "ok"])
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { MainActor.assumeIsolated { _ = source.remoteUpdate(install: true) } }
            } else if let r = source.remoteUpdate(install: false) {
                refuse(r.rawValue)
            } else {
                answer(["t": "ok"])
                refreshTabs()
            }
        case "notes-read":
            // заметку прочли на телефоне или другом Mac: здесь и у остальных она больше не новая
            guard let source else { return refuse("unsupported") }
            guard let ids = msg["ids"] as? [String], !ids.isEmpty, ids.count <= 200 else { return refuse("bad-request") }
            source.remoteNotesRead(Set(ids))
            answer(["t": "ok"])
            refreshTabs()
        case "project":
            guard let source else { return refuse("unsupported") }
            let project = msg["project"] as? String ?? ""
            later { await source.remoteProject(project).map { $0.json.merging(["t": "project"]) { _, t in t } } }
        case "changes":
            // незакоммиченные изменения проекта или вкладки: у параллельной задачи свой worktree
            guard let source else { return refuse("unsupported") }
            let project = msg["project"] as? String, tab = msg["tab"] as? String
            later { await source.remoteChanges(project: project, tab: tab).map { $0.json.merging(["t": "changes"]) { _, t in t } } }
        case "diff":
            guard let source else { return refuse("unsupported") }
            guard let path = msg["path"] as? String, !path.isEmpty else { return refuse("bad-request") }
            let project = msg["project"] as? String, tab = msg["tab"] as? String, from = (msg["from"] as? NSNumber)?.intValue ?? 0
            later { await source.remoteDiff(project: project, tab: tab, path: path, from: from).map { $0.json.merging(["t": "diff"]) { _, t in t } } }
        case "parallel-new":
            guard let source else { return refuse("unsupported") }
            let task = RemoteParallelTask(project: msg["project"] as? String ?? "", text: msg["text"] as? String ?? "", via: msg["via"] as? String,
                                          from: msg["tab"] as? String, fork: msg["fork"] as? Bool ?? false)
            openLater {
                let result = await source.remoteParallelNew(task)
                if case .success = result { log(.opened, project: task.project) }
                return result
            }
        case "parallel-open":
            guard let source else { return refuse("unsupported") }
            guard let branch = msg["branch"] as? String, !branch.isEmpty, let route = RemoteRoute(wire: msg) else { return refuse("bad-request") }
            let project = msg["project"] as? String ?? "", agent = msg["agent"] as? String ?? "", text = msg["text"] as? String
            let model = msg["model"] as? String
            let direct = msg["direct"] as? Bool
            openLater {
                let result = await source.remoteParallelOpen(project: project, branch: branch, agent: agent, prompt: text, route: route, model: model)
                if case .success = result { log(.opened, project: project, direct: direct) }
                return result
            }
        case "parallel-finish":
            guard let source else { return refuse("unsupported") }
            let project = msg["project"] as? String ?? "", branch = msg["branch"] as? String ?? ""
            let action = msg["action"] as? String ?? "", force = msg["force"] as? Bool ?? false
            if let r = source.remoteParallelFinish(project: project, branch: branch, action: action, force: force) { return refuse(r.rawValue) }
            log(.finished, project: project, text: branch, action: action, force: force && action == "drop")
            answer(["t": "ok"])
        case "parallel-runs":
            guard let source else { return refuse("unsupported") }
            switch source.remoteParallelRuns(project: msg["project"] as? String ?? "") {
            case .failure(let r): refuse(r.rawValue)
            case .success(let runs): answer(["t": "parallel-runs", "items": runs.map(\.json)])
            }
        case "search":
            guard let source else { return refuse("unsupported") }
            let text = (msg["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty, text.count <= RemoteSearchResults.maxQuery, !text.unicodeScalars.contains(where: { $0.value < 0x20 }) else { return refuse("bad-text") }
            ch.search?.cancel()
            ch.search = later { await source.remoteSearch(text).map(\.json) }
        case "read":
            guard let source else { return refuse("unsupported") }
            guard let session = msg["session"] as? String, session.range(of: "^[A-Za-z0-9-]{8,64}$", options: .regularExpression) != nil else {
                return refuse("bad-request")
            }
            later { await source.remoteRead(session).map(\.json) }
        case "icon":
            // иконка проекта по id из списка вкладок; телефон хранит ее у себя и просит один раз
            guard let source else { return refuse("unsupported") }
            guard let icon = msg["icon"] as? String, icon.count <= 64, let png = source.remoteIcon(icon) else { return refuse("no-icon") }
            answer(["t": "icon", "icon": icon, "png": png.base64EncodedString()])
        case "close":
            guard let source else { return refuse("unsupported") }
            let title = source.remoteTabs().first { $0.id == tab }?.title
            if let r = source.remoteClose(tab) { return refuse(r.rawValue) }
            log(.closed, text: title)
            answer(["t": "ok"])
        case "tab-move":
            // место по соседу, а не номером: список на телефоне мог отстать, и повтор запроса ничего не сдвигает
            guard let source else { return refuse("unsupported") }
            let after = msg["after"] as? String, before = msg["before"] as? String
            guard let near = after ?? before, after == nil || before == nil else { return refuse("bad-request") }
            if let r = source.remoteTabMove(tab, near: near, after: after != nil) { return refuse(r.rawValue) }
            answer(["t": "ok"])
            refreshTabs()
        case "tab-rename":
            // ответ после записи в переписку: телефон узнает, если название не сохранилось
            guard let source else { return refuse("unsupported") }
            guard let title = RemoteTab.cleanTitle(msg["title"] as? String ?? "") else { return refuse("bad-text") }
            later { [weak self] in
                if let r = await source.remoteTabRename(tab, title: title) { return .failure(r) }
                self?.refreshTabs()
                return .success(["t": "ok"])
            }
        case "tab-resume":
            // агент во вкладке вышел: та же сессия тем же маршрутом. Повтор запроса второй раз ничего не запускает
            guard let source else { return refuse("unsupported") }
            let before = source.remoteTabs().first { $0.id == tab }
            if let r = source.remoteTabResume(tab) { return refuse(r.rawValue) }
            if before?.status == "exited", before?.starting == nil { log(.opened, text: before?.title) }
            answer(["t": "ok"])
            refreshTabs()
        case "push":
            // токен FCM и ключ push (32 байта base64url); пустой токен выключает push на этот телефон
            guard let phoneId = ch.phoneId, let i = phones.firstIndex(where: { $0.id == phoneId }),
                  let token = msg["token"] as? String, token.count <= 4096,
                  token.range(of: "^[A-Za-z0-9:_-]*$", options: .regularExpression) != nil else { return refuse("bad-request") }
            let key = msg["key"] as? String
            if let key, Data(b64u: key)?.count != 32 || key.count != 43 { return refuse("bad-request") }
            let fcm = token.isEmpty ? nil : token
            let pushKey = fcm == nil ? nil : key
            if phones[i].fcm != fcm || phones[i].pushKey != pushKey {
                phones[i].fcm = fcm
                phones[i].pushKey = pushKey
                onPhonesChanged(phones)
            }
            answer(["t": "ok"])
        case "alerts":
            // ключ уведомлений другого Mac, пустая строка его убирает
            guard let phoneId = ch.phoneId, let i = phones.firstIndex(where: { $0.id == phoneId }), let pub = msg["pub"] as? String
            else { return refuse("bad-request") }
            if !pub.isEmpty {
                guard pub.count == 87, let raw = Data(b64u: pub), (try? NoiseP256.peer(raw)) != nil,
                      !phones.contains(where: { $0.pub == pub || $0.next == pub || ($0.id != phoneId && $0.alertPub == pub) })
                else { return refuse("bad-request") }
            }
            let next = pub.isEmpty ? nil : pub
            if phones[i].alertPub != next {
                phones[i].alertPub = next
                dropAlerts(of: phoneId)
                onPhonesChanged(phones)
            }
            answer(["t": "ok"])
        case "rekey":
            // новый постоянный ключ телефона (P-256, 65 байт base64url); старый работает, пока телефон не войдет новым
            guard let phoneId = ch.phoneId, let i = phones.firstIndex(where: { $0.id == phoneId }),
                  let pub = msg["pub"] as? String, pub.count == 87, let raw = Data(b64u: pub), (try? NoiseP256.peer(raw)) != nil,
                  !phones.contains(where: { $0.pub == pub || $0.alertPub == pub }) else { return refuse("bad-request") }
            if phones[i].next != pub {
                phones[i].next = pub
                onPhonesChanged(phones)
            }
            answer(["t": "ok"])
        case "unpair":
            // человек отключил этот Mac на устройстве. Убрать можно только себя: id берется из канала, а не из запроса
            guard let phoneId = ch.phoneId, phones.contains(where: { $0.id == phoneId }) else { return refuse("bad-request") }
            answer(["t": "ok"])
            leave(ch)
            let left = phones.filter { $0.id != phoneId }
            onPhonesChanged(left)
            update(phones: left)
        case "web-open":
            guard let web else { return refuse("unsupported") }
            guard ch.web.count + ch.webWaiting < Self.webStreams else { return refuse("busy") }
            let sid = ch.sid
            // телефон с окном подтверждает принятое (web-ack), тогда и Mac подтверждает ему
            let window = (msg["window"] as? NSNumber).map { max(64 * 1024, min($0.intValue, 4 << 20)) }
            ch.webWaiting += 1
            web.webRoute(via: msg["via"] as? String) { [weak self, weak ch] result in
                // mihomo мог подниматься секунды: канал за это время закрылся или сменился
                guard let self, let ch, self.channels[sid] === ch else { return }
                ch.webWaiting -= 1
                switch result {
                case .failure(let r): refuse(r.rawValue)
                case .success(let route):
                    let stream = ch.nextWeb
                    ch.nextWeb += 1
                    let flow = WebFlow(window: window)
                    ch.web[stream] = flow
                    flow.stream = web.connect(port: route.port, onData: { [weak self, weak flow] data in
                        guard let self, let flow, let ch = self.channels[sid] else { return }
                        guard flow.window != nil else {
                            // старый телефон ничего не подтверждает, места в канале у него не узнать
                            return self.webEvent(sid, ["t": "web-data", "sid": stream, "data": data.base64EncodedString()])
                        }
                        ch.webQueue.append((stream, data))
                        flow.queued += 1
                        self.pumpWeb(ch)
                    }, onClose: { [weak self] in
                        self?.webClosed(sid, stream)
                    })
                    flow.update(held: self.webHeld)
                    var out = route.json
                    if window != nil { out["window"] = Self.webWindow }
                    out["t"] = "web"
                    out["sid"] = stream
                    if window != nil { flow.born = ch.webLine.last }
                    if stream == 1 { log(.browser) }
                    answer(out)
                }
            }
        case "web-data":
            // без ответа: байты идут потоком, порядок держит канал
            guard let stream = (msg["sid"] as? NSNumber)?.intValue, let raw = msg["data"] as? String,
                  let data = Data(base64Encoded: raw), let flow = ch.web[stream] else { return }
            let sid = ch.sid
            heardWeb(ch, flow)
            flow.stream?.send(data) { [weak self, weak flow] in
                guard let flow, flow.window != nil else { return }
                flow.owed += data.count
                guard flow.owed >= Self.webAckStep else { return }
                self?.webEvent(sid, ["t": "web-ack", "sid": stream, "bytes": flow.owed])
                flow.owed = 0
            }
        case "web-ack":
            guard let stream = (msg["sid"] as? NSNumber)?.intValue, let bytes = (msg["bytes"] as? NSNumber)?.intValue, bytes > 0,
                  let flow = ch.web[stream] else { return }
            flow.acked = min(flow.sent, flow.acked + bytes)
            let got = flow.frames.prefix { $0.start < flow.acked }
            flow.frames.removeFirst(got.count)
            if let last = got.last { ch.webLine.received(through: last.n) }
            heardWeb(ch, flow)
            pumpWeb(ch)
        case "web-close":
            guard let stream = (msg["sid"] as? NSNumber)?.intValue else { return }
            guard let flow = ch.web.removeValue(forKey: stream) else { return }
            flow.stream?.close()
            ch.webQueue.removeAll { $0.stream == stream }
            heardWeb(ch, flow)
            pumpWeb(ch)
        case "card-key":
            // ответ на карточку заметки: клавиша уходит, только если та же карточка с этой кнопкой еще на экране,
            // иначе цифра попала бы в поле ввода или в диалог разрешения
            guard let source else { return refuse("unsupported") }
            let key = msg["key"] as? String ?? ""
            guard let headline = msg["headline"] as? String, let card = source.remoteScreen(tab, from: nil, to: nil)?.card,
                  RemoteCard.same(card.headline, headline), card.options.contains(where: { $0.key == key }) else { return refuse("gone") }
            if let r = source.remoteKey(tab, key: key) { return refuse(r.rawValue) }
            answer(["t": "ok"])
        case "choice-key":
            // ответ на вопрос с вариантами: клавиша уходит, только если тот же вопрос с этим вариантом еще на экране,
            // иначе цифра попала бы в поле ввода
            guard let source else { return refuse("unsupported") }
            let key = msg["key"] as? String ?? ""
            guard let question = msg["question"] as? String, let choice = source.remoteScreen(tab, from: nil, to: nil)?.choice,
                  RemoteCard.same(choice.question, question), choice.options.contains(where: { $0.key == key }),
                  // вопрос разрешения у всех команд один и тот же: сверяем и то, о чем он
                  // без метки и без вопроса, который этот канал видел, сверять не с чем: отказ, а не сравнение с самим собой
                  let mark = msg["mark"] as? String ?? ch.choices[tab], choice.mark == mark else { return refuse("gone") }
            if let r = source.remoteChoiceAnswer(tab, key: key) { return refuse(r.rawValue) }
            log(.answered)
            answer(["t": "ok"])
        case "key":
            guard let source else { return refuse("unsupported") }
            let key = msg["key"] as? String ?? ""
            // вопрос открылся, пока телефон показывал прежний экран: клавиша ответила бы на то, чего человек не видел
            let question = source.remoteQuestion(tab), answers = question?.takes(key) == true
            if let question, answers, question.mark == nil || question.mark != msg["mark"] as? String {
                return refuse(RemoteRefusal.waiting.rawValue)
            }
            // смотреть и отвечать: метка есть, а вопроса, на который она отвечает, уже нет
            guard answers || access == .all else { return refuse("not-allowed") }
            if let r = source.remoteKey(tab, key: key) { return refuse(r.rawValue) }
            if answers { log(.answered) }
            answer(["t": "ok"])
        default:
            refuse("unsupported")
        }
    }

    /// Push через ретранслятор телефонам с токеном FCM: с зашифрованным текстом, если у телефона есть ключ push и
    /// ретранслятор понимает PUSH_BOX, иначе только вид события.
    /// Самый длинный box, который ретранслятор берет в PUSH_BOX (relay.py PUSH_BOX_RE).
    static let pushBoxLimit = 2048

    func pushViaRelay(_ event: RemotePushEvent, to phones: [RemoteStore.Phone]) {
        guard connected, relayCanPush, let code = ["approval": 1, "waiting": 2, "done": 3][event.kind] else { return }
        for p in phones {
            guard let tok = p.fcm, !tok.isEmpty else { continue }
            let token = Data(tok.utf8)
            // box, который ретранслятор не примет (длиннее PUSH_BOX_RE), ушел бы в никуда: тогда обычный PUSH
            if relayCanPushBox, let box = event.sealed(key: p.pushKey, fitting: Self.pushBoxLimit), token.count <= 0xFFFF {
                sendFrame(Data([RelayFrame.pushBox, UInt8(code), UInt8(token.count >> 8), UInt8(token.count & 0xFF)]) + token + Data(box.utf8))
            } else {
                sendFrame(Data([RelayFrame.push, UInt8(code)]) + token)
            }
        }
    }

    // MARK: уведомления другому Mac

    /// Событие другим Mac, которые прислали ключ уведомлений: по каналу уведомлений или по обычному, если тот Mac
    /// сейчас управляет этим. Паузу на вид и вкладку держим как у push.
    func alert(_ event: RemotePushEvent) {
        let t = now()
        recentAlerts.removeAll { t.timeIntervalSince1970 - $0.at > Self.alertLifetime }
        guard phones.contains(where: { $0.alertPub != nil }), RemotePush.kinds.contains(event.kind),
              !recentAlerts.contains(where: { $0.quietKey == event.quietKey && event.at - $0.at < RemotePush.quiet }) else { return }
        recentAlerts = (recentAlerts + [event]).suffix(Self.alertsKept)
        for ch in channels.values where ch.phase == .live && (ch.alertsOnly || ch.watching) {
            if phones.contains(where: { $0.id == ch.phoneId && $0.alertPub != nil }) { reply(ch, event.alert) }
        }
    }

    /// Что случилось после этого времени и еще в силе: запрос ждет ответа, агент все еще ждет или не начал новый ход.
    /// У вкладки берем только последнее событие.
    private func missedAlerts(_ since: Double) -> [RemotePushEvent] {
        let t = now().timeIntervalSince1970
        return inForce(recentAlerts.filter { $0.at > since && t - $0.at <= Self.alertLifetime })
    }

    /// События, которые еще в силе, по одному последнему на вкладку.
    private func inForce(_ fresh: [RemotePushEvent]) -> [RemotePushEvent] {
        guard !fresh.isEmpty else { return [] }
        let rids = Set((approvals?.remoteApprovals() ?? []).map(\.rid))
        let tabs = source?.remoteTabs() ?? [], cut = Set(tabs.filter { $0.failed != nil }.map(\.id))
        let status = Dictionary(tabs.map { ($0.id, $0.status) }, uniquingKeysWith: { a, _ in a })
        let valid = fresh.filter { e in
            if let rid = e.rid { return rids.contains(rid) }
            if e.failed { return e.tab.map(cut.contains) == true }
            return e.tab.flatMap { status[$0] } == (e.kind == "done" ? "idle" : "waiting")
        }
        return valid.enumerated().filter { i, e in
            e.rid != nil || !valid[(i + 1)...].contains { $0.rid == nil && $0.tab == e.tab }
        }.map(\.element)
    }

    private func dropAlerts(of phoneId: String?, except sid: UInt32? = nil) {
        for ch in channels.values where ch.alertsOnly && ch.phoneId == phoneId && ch.sid != sid { drop(ch.sid, tellRelay: true) }
    }

    /// Новые и закрытые запросы разрешения: телефонам, которые смотрят вкладки или запросы.
    func approvalsChanged(added: [RemoteApproval], gone: [String]) {
        guard !added.isEmpty || !gone.isEmpty else { return }
        for ch in channels.values where ch.watching && ch.phase == .live && ch.phoneId != nil {
            for a in added { reply(ch, ["t": "approval-needed", "approval": a.json]) }
            for rid in gone { reply(ch, ["t": "approval-gone", "rid": rid]) }
        }
    }

    private func webEvent(_ sid: UInt32, _ obj: [String: Any]) {
        guard let ch = channels[sid], ch.phase == .live else { return }
        reply(ch, obj)
    }

    /// Mac не успевает отправлять (мост видит очередь в сокете): страницы ждут, пока она не разойдется.
    func holdWeb(_ on: Bool) {
        webHeld = on
        channels.values.forEach(pumpWeb)
    }

    /// Отправить столько ждущих кусков, сколько вмещает канал. Место освобождает телефон (RemoteWebLine).
    private func pumpWeb(_ ch: Channel) {
        func next() -> Int? {
            if ch.webLine.isOpen { return ch.webQueue.indices.first }
            guard ch.webLine.canProbe else { return nil }
            return ch.webQueue.firstIndex { ch.web[$0.stream]?.frames.last.map { ch.webLine.awaits($0.n) } != true }
        }
        while !webHeld, let i = next() {
            let next = ch.webQueue.remove(at: i)
            guard let flow = ch.web[next.stream] else { continue }
            flow.queued -= 1
            flow.frames.append((ch.webLine.send(), flow.sent))
            flow.sent += next.data.count
            webEvent(ch.sid, ["t": "web-data", "sid": next.stream, "data": next.data.base64EncodedString()])
            if flow.ended, flow.queued == 0 { webClosed(ch.sid, next.stream) }
        }
        ch.web.values.forEach { $0.update(held: webHeld) }
    }

    /// Телефон впервые заговорил о потоке: ответ `web` и все кадры до него он получил.
    private func heardWeb(_ ch: Channel, _ flow: WebFlow) {
        guard let born = flow.born else { return }
        flow.born = nil
        ch.webLine.received(through: born)
        pumpWeb(ch)
    }

    /// mihomo закрыл соединение: телефон закрывает свое, когда получит все, что пришло раньше.
    private func webClosed(_ sid: UInt32, _ stream: Int) {
        guard let ch = channels[sid], let flow = ch.web[stream], ch.phase == .live else { return }
        flow.ended = true
        guard flow.queued == 0 else { return }
        ch.web[stream] = nil
        reply(ch, ["t": "web-closed", "sid": stream])
    }

    // MARK: события экрана

    private func outputHandler(_ tab: String) -> @Sendable () -> Void {
        let signal = RemoteOutputSignal { [weak self] in self?.screenChanged(tab) }
        return { signal.hit() }
    }

    func screenChanged(_ tab: String) {
        dropWatches()
        for ch in channels.values where ch.screenTab == tab && !ch.screenTold && ch.phase == .live && ch.phoneId != nil {
            ch.screenTold = true
            reply(ch, ["t": "screen-changed", "tab": tab])
        }
    }

    /// За вкладкой больше никто не смотрит: канал закрылся или перешел к другой.
    private func dropWatches() {
        let needed = Set(channels.values.compactMap(\.screenTab))
        for tab in watched where !needed.contains(tab) { _ = source?.remoteOutput(tab, nil) }
        watched.formIntersection(needed)
    }

    /// Мост зовет по таймеру: заряд и загрузка тем, кто их спрашивал, и только когда они изменились. Чего-то еще не
    /// измерили (процессор, место на диске), следующий замер сразу.
    func refreshLoad() {
        let asking = channels.values.filter { $0.wantsLoad && $0.phase == .live && $0.phoneId != nil }
        guard let source, !asking.isEmpty else { return }
        let full = lastLoad?.cpu != nil && lastLoad?.ssd != nil
        if full, let loadAt, (0..<Self.loadEvery).contains(now().timeIntervalSince(loadAt)) { return }
        loadAt = now()
        let load = source.remoteLoad()
        if let lastLoad, !load.differs(from: lastLoad) { return }
        lastLoad = load
        let event = load.json.merging(["t": "load"]) { _, t in t }
        for ch in asking { reply(ch, event) }
    }

    /// Мост зовет по таймеру: если вкладки изменились, Mac сам присылает их телефонам, которые их смотрят.
    func refreshTabs() {
        guard let source, channels.values.contains(where: { $0.watching && $0.phase == .live && $0.phoneId != nil }) else {
            lastTabs = nil
            lastNotes = nil
            lastStatus = nil
            return
        }
        let tabs = source.remoteTabs()
        if tabs != lastTabs {
            lastTabs = tabs
            let event: [String: Any] = ["t": "tabs", "tabs": RemoteTab.wire(tabs)]
            for ch in channels.values where ch.watching && ch.phase == .live && ch.phoneId != nil { reply(ch, event) }
        }
        // режимы и обновление только тем, кто их спрашивал
        let asking = channels.values.filter { $0.wantsStatus && $0.phase == .live && $0.phoneId != nil }
        if !asking.isEmpty {
            let status = source.remoteStatus()
            if status != lastStatus {
                lastStatus = status
                let event = status.json.merging(["t": "status"]) { _, t in t }
                for ch in asking { reply(ch, event) }
            }
        }
        // заметки шлем только тем, кто уже спрашивал их (lastNotes не nil): старый телефон про notes не знает
        guard lastNotes != nil else { return }
        let notes = source.remoteNotes()
        guard notes != lastNotes else { return }
        lastNotes = notes
        let event: [String: Any] = ["t": "notes", "items": notes.map(\.json)]
        for ch in channels.values where ch.watching && ch.phase == .live && ch.phoneId != nil { reply(ch, event) }
    }

    // MARK: сопряжение

    /// Новый QR: одноразовый токен ретранслятора на 2 минуты и секрет сопряжения. Прежний код больше не годится.
    @discardableResult
    func startPairing() -> RemotePairing {
        cancelPairing(silently: true)
        refreshPhones()
        guard phones.count < Self.maxPhones else {
            onPairing(.failed(.tooMany))
            return .failed(.tooMany)
        }
        let psk = Data.random(32), token = Data.random(32).b64u
        let expires = now().addingTimeInterval(Self.pairingLifetime)
        offer = Offer(psk: psk, token: token, expires: expires)
        if connected {
            sendFrame(RelayFrame.tokenAdd(Self.hash(token), once: true, expires: UInt64(expires.timeIntervalSince1970)))
        }
        let code: [String: Any] = ["v": 1, "r": relayURL, "m": mailbox, "k": macKey.publicKey.b64u, "p": psk.b64u,
                                   "t": token, "x": Int(expires.timeIntervalSince1970)]
        let json = (try? JSONSerialization.data(withJSONObject: code, options: [.sortedKeys])) ?? Data()
        let state = RemotePairing.waiting(link: pageURL + "/#amr1:" + json.b64u, expires: expires)
        onPairing(state)
        return state
    }

    func cancelPairing(silently: Bool = false) {
        guard let o = offer else { return }
        offer = nil
        if connected { sendFrame(Data([RelayFrame.tokenDel]) + Self.hash(o.token)) }
        if let sid = o.sid { drop(sid, tellRelay: true) }
        if !silently { onPairing(.idle) }
    }

    private func failPairing(_ reason: RemotePairing.Failure) {
        guard let o = offer else { return }
        offer = nil
        if connected { sendFrame(Data([RelayFrame.tokenDel]) + Self.hash(o.token)) }
        if let sid = o.sid, channels[sid] != nil { drop(sid, tellRelay: true) }
        onPairing(.failed(reason))
    }

    /// Срок QR вышел: вызывает таймер моста.
    func tick() {
        if let o = offer, now() >= o.expires { failPairing(.timedOut) }
        for ch in channels.values { if let t = ch.leftAt, now().timeIntervalSince(t) >= Self.leaveWait { drop(ch.sid, tellRelay: true) } }
    }

    /// Шесть цифр с экрана телефона. Три неверных попытки обрывают сопряжение.
    func confirm(code: String, name: String = "") {
        guard var o = offer, let sid = o.sid, let ch = channels[sid], ch.phase == .live, let pub = ch.phonePub else { return }
        let digits = code.filter(\.isNumber)
        guard digits == ch.sas else {
            o.attempts -= 1
            offer = o
            if o.attempts <= 0 { return failPairing(.wrongCode) }
            return onPairing(.confirm(device: ch.device, mac: ch.isMac, attemptsLeft: o.attempts, expires: o.expires))
        }
        let token = Data.random(32).b64u
        let phone = RemoteStore.Phone(id: Data.random(4).hex, name: name.isEmpty ? nil : String(name.prefix(40)),
                                      device: ch.device, pub: pub.b64u, token_sha256: Self.hash(token).hex,
                                      added: now().timeIntervalSince1970, kind: ch.isMac ? "mac" : nil, app: ch.app)
        offer = nil
        sendFrame(Data([RelayFrame.tokenDel]) + Self.hash(o.token))
        sendFrame(RelayFrame.tokenAdd(Self.hash(token), once: false, expires: 0))
        refreshPhones()
        phones.append(phone)
        onPhonesChanged(phones)
        ch.phoneId = phone.id
        reply(ch, ["t": "paired", "id": phone.id, "token": token, "relay": relayURL, "mailbox": mailbox, "name": Self.macName])
        onLiveChanged(liveCount)
        onPairing(.paired(name: phone.name ?? phone.device ?? ""))
    }

    // MARK: отзыв

    /// Столько ждем, пока устройство, которое убрало себя, само закроет канал.
    static let leaveWait: TimeInterval = 2

    /// Канал больше ничего не принимает и не шлет. Закрыть его сразу нельзя: закрытие на ретрансляторе обгоняет ответ,
    /// который еще в очереди, и устройство решило бы, что его не убрали.
    private func leave(_ ch: Channel) {
        ch.phase = .leaving
        ch.leftAt = now()
        ch.web.values.forEach { $0.stream?.close() }
        ch.web.removeAll()
        ch.webQueue.removeAll()
        ch.search?.cancel()
        onLiveChanged(liveCount)
    }

    /// Список из phones.json (agentmeister remote forget или кнопка в настройках): отозванным телефонам токен
    /// снимается на ретрансляторе, а их каналы закрываются.
    func update(phones new: [RemoteStore.Phone]) {
        // сначала список: закрытие канала записывает в него, когда устройство ушло, и прежний вернул бы отозванное
        let old = phones, keep = Set(new.map(\.id)), known = Dictionary(old.map { ($0.id, $0.allowed) }) { $1 }
        phones = new
        for gone in old where !keep.contains(gone.id) {
            if connected, let h = Data(hexString: gone.token_sha256) { sendFrame(Data([RelayFrame.tokenDel]) + h) }
            for ch in channels.values where ch.phoneId == gone.id && ch.phase != .leaving { drop(ch.sid, tellRelay: true) }
        }
        for p in new {
            guard let before = known[p.id] else {
                if connected, let h = Data(hexString: p.token_sha256) { sendFrame(RelayFrame.tokenAdd(h, once: false, expires: 0)) }
                continue
            }
            // уровень поменяли: приложение узнает о нем из нового hello, а подписки и страницы прежнего закрываются
            guard before != p.allowed else { continue }
            for ch in channels.values where ch.phoneId == p.id && !ch.alertsOnly { drop(ch.sid, tellRelay: true) }
        }
    }
}

extension Data {
    init?(hexString: String) {
        guard hexString.count % 2 == 0 else { return nil }
        var out = Data()
        var i = hexString.startIndex
        while i < hexString.endIndex {
            let j = hexString.index(i, offsetBy: 2)
            guard let b = UInt8(hexString[i..<j], radix: 16) else { return nil }
            out.append(b)
            i = j
        }
        self = out
    }
}
