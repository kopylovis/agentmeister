import Foundation
import SwiftUI

/// Чем закончился ход сессии Claude Code, если не ответом: его оборвала ошибка или лимит. И чего сессия еще ждет после
/// хода (SessionWaits.swift). Запись ведет хук уведомлений
/// (libexec/agentmeister/lib/session_signals.py), здесь она только читается. Писать в ее папку может и сессия из
/// песочницы, поэтому от записи зависит лишь то, что показано: ссылок и команд из нее не берем, а любое действие
/// начинается со щелчка человека. Записи нет или она непонятна, значит, вкладка выглядит как раньше.
struct SessionSignals: Equatable {
    struct Failure: Equatable {
        enum Kind: String { case limit, login, server, other }
        /// Claude перестал ждать сброса лимита: Mac спал дольше получаса или ожидание закончилось само.
        enum Wait: String { case stale, disabled }

        var at: Date
        var kind: Kind
        /// Код ошибки Claude Code, известный нам (reasons), иначе unknown.
        var code: String
        /// Текст ошибки. Его пишет сессия: только показываем.
        var text = ""
        /// Когда сбросится лимит.
        var resets: Date?
        var wait: Wait?
        /// Лимит уже сбросился.
        var back = false

        /// Ключ баннера: у следующего обрыва он другой, и баннер покажется снова.
        var alert: String { "failed-\(at.timeIntervalSince1970)" }
    }

    var failure: Failure?
    var waits: Waits?

    static var folder: String { (AppDirs.cache as NSString).appendingPathComponent("signals") }
    static let maxBytes = 65536

    // MARK: чтение

    @Sendable static func read(_ session: String) -> SessionSignals { read(session, folder: folder, now: Date()) }

    /// Только обычный файл разумного размера: на месте записи может лежать ссылка или FIFO.
    static func read(_ session: String, folder: String, now: Date) -> SessionSignals {
        guard UUID(uuidString: session) != nil else { return SessionSignals() }
        let fd = open((folder as NSString).appendingPathComponent(session + ".json"), O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return SessionSignals() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= maxBytes,
              let data = try? file.read(upToCount: maxBytes) else { return SessionSignals() }
        return parse(data, now: now)
    }

    static func parse(_ data: Data, now: Date) -> SessionSignals {
        guard let o = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return SessionSignals() }
        return SessionSignals(failure: failure(o["failed"], now: now), waits: waits(o["waits"], now: now))
    }

    private static func failure(_ value: Any?, now: Date) -> Failure? {
        guard let o = value as? [String: Any], let at = time(o["at"]), at <= now.addingTimeInterval(60) else { return nil }
        let code = (o["code"] as? String).flatMap { reasons[$0] == nil ? nil : $0 } ?? "unknown"
        var kind = Failure.Kind(rawValue: o["kind"] as? String ?? "") ?? .other
        // лимит подписки это всегда rate_limit
        if kind == .limit, code != "rate_limit" { kind = .other }
        var out = Failure(at: at, kind: kind, code: code, text: clean(o["text"] as? String ?? ""))
        if kind == .limit {
            out.resets = time(o["resets"]).flatMap { $0 < now.addingTimeInterval(62 * 86400) ? $0 : nil }
            out.wait = (o["wait"] as? String).flatMap(Failure.Wait.init(rawValue:))
            out.back = out.wait == .stale || out.resets.map { $0 <= now } == true
        }
        return out
    }

    static func time(_ value: Any?) -> Date? {
        guard let n = (value as? NSNumber)?.doubleValue, n > 0, n < 1e11 else { return nil }
        return Date(timeIntervalSince1970: n)
    }

    /// Одной строкой и без символов, которые меняют порядок или вид текста.
    static func clean(_ text: String, _ limit: Int = 300) -> String {
        let safe = String(String.UnicodeScalarView(text.unicodeScalars.prefix(limit * 4).map { c in
            switch c.properties.generalCategory {
            case .control, .format, .lineSeparator, .paragraphSeparator, .privateUse, .surrogate, .unassigned: " "
            default: c
            }
        }))
        let one = safe.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        return one.count <= limit ? one : String(one.prefix(limit - 1)) + "…"
    }

    // MARK: слова

    /// Коды поля error хука StopFailure простыми словами.
    static let reasons: [String: (ru: String, en: String)] = [
        "rate_limit": ("сервер просит подождать", "server asks to wait"),
        "server_error": ("ошибка сервера", "server error"),
        "authentication_failed": ("нужно войти", "sign-in needed"),
        "oauth_org_not_allowed": ("организация не пускает этот аккаунт", "organization blocks this account"),
        "account_on_hold": ("аккаунт приостановлен", "account on hold"),
        "billing_error": ("проблема с оплатой", "billing problem"),
        "invalid_request": ("сервер не принял запрос", "request rejected"),
        "model_not_found": ("модель недоступна", "model unavailable"),
        "max_output_tokens": ("ответ слишком длинный", "reply too long"),
        "cloud_credential_error": ("нет доступа к облаку", "no cloud credentials"),
        "unknown": ("неизвестная ошибка", "unknown error"),
    ]

    /// "15:45", в другой день "пн 15:45", дальше недели "1 апр. 15:45".
    static func clock(_ at: Date, _ l: L, now: Date = Date()) -> String {
        let calendar = Calendar.current, time = Date.FormatStyle.dateTime.locale(l.locale).hour().minute()
        if calendar.isDate(at, inSameDayAs: now) || at < now { return at.formatted(time) }
        let near = at.timeIntervalSince(calendar.startOfDay(for: now)) < 7 * 86400
        let day = Date.FormatStyle.dateTime.locale(l.locale)
        return at.formatted(near ? day.weekday(.abbreviated) : day.day().month(.abbreviated)).lowercasedIfRussian(l) + " " + at.formatted(time)
    }
}

private extension String {
    /// Посреди фразы "пн", а не "Пн". По-английски дни недели и месяцы с большой буквы.
    func lowercasedIfRussian(_ l: L) -> String { l.en ? self : lowercased() }
}

extension SessionSignals.Failure {
    /// Причина простыми словами: "лимит до 15:45", "нужно войти", "ошибка сервера".
    func reason(_ l: L, now: Date = Date()) -> String {
        guard kind == .limit else {
            let words = SessionSignals.reasons[code] ?? ("неизвестная ошибка", "unknown error")
            return l.t(words.ru, words.en)
        }
        if back { return l.t("лимит сброшен, можно продолжать", "limit reset, ready to continue") }
        if wait == .disabled { return l.t("больше не ждет сброса лимита", "stopped waiting for the limit") }
        if let resets { return l.t("лимит до ", "limit until ") + SessionSignals.clock(resets, l, now: now) }
        return l.t("кончился лимит", "usage limit reached")
    }

    func title(_ l: L) -> String { l.t("Ход оборвался: ", "Turn cut off: ") + reason(l) }

    /// Claude Code ждет сброса лимита и продолжит сам. Дальше суток он сброса не ждет.
    func resumes(now: Date = Date()) -> Bool {
        kind == .limit && !back && wait == nil && resets.map { $0.timeIntervalSince(now) < 86400 } == true
    }

    /// Что дальше, одной-двумя фразами для баннера.
    func advice(_ l: L, awakeUntil: Date?, now: Date = Date()) -> String {
        let kept = l.t("Переписка на месте.", "The conversation is intact.")
        switch kind {
        case .limit where wait == .stale:
            return l.t("Лимит сбросился, пока Mac спал, и Claude ждет тебя.", "The limit reset while the Mac slept, and Claude is waiting for you.")
        case .limit where back:
            return l.t("Работу можно продолжить с того же места.", "You can pick the work up where it stopped.")
        case .limit where wait == .disabled:
            return l.t("Claude больше не ждет сброса и сам не продолжит.", "Claude stopped waiting for the reset and won't continue by itself.")
        case .limit:
            guard let resets else { return kept + l.t(" Повтори запрос, когда лимит сбросится.", " Retry once the limit resets.") }
            if let awakeUntil {
                return l.t("Mac не уснет до \(SessionSignals.clock(awakeUntil, l, now: now)). После сброса Claude Code обычно продолжает сам.",
                           "The Mac stays awake until \(SessionSignals.clock(awakeUntil, l, now: now)). After the reset Claude Code usually continues by itself.")
            }
            // дальше суток Claude Code сброса не ждет
            guard resets.timeIntervalSince(now) < 86400 else { return kept + l.t(" Повтори запрос после сброса.", " Retry after the reset.") }
            return l.t("После сброса Claude Code обычно продолжает сам, если Mac не спит и вкладка открыта.",
                       "After the reset Claude Code usually continues by itself if the Mac is awake and the tab is open.")
        case .login:
            return l.t("Войди снова, потом повтори запрос. ", "Sign in again, then retry. ") + kept
        case .server, .other:
            return text.isEmpty ? kept + l.t(" Запрос можно повторить.", " You can retry.")
                : l.t("Claude Code пишет: «\(text)»", "Claude Code says: “\(text)”")
        }
    }
}

// MARK: вкладка

extension TerminalTab {
    /// Обрыв, о котором еще надо сказать: его не скрыли крестиком, и агент не спрашивает о чем-то новом.
    var cutOff: SessionSignals.Failure? {
        guard running, status != "waiting", let failure, !dismissedAlerts.contains(failure.alert) else { return nil }
        return failure
    }

    /// Состояние для точки и подписей: failed, если ход оборвался, asleep, если вкладка спит. Процесса у спящей нет, и свой
    /// статус у нее пуст.
    var shownStatus: String? { asleep ? "asleep" : cutOff == nil ? status : "failed" }

    /// Вкладка ждет человека: агент спросил или ход оборвался.
    var needsYou: Bool { running && ["waiting", "failed"].contains(shownStatus) }

    /// Запись сессии прочитана, true: обрыв появился или пропал. Обрыв не наш, если он случился до запуска этого процесса, и прошел, если агент после него
    /// взялся за работу: хук уберет запись сам, но у сессии без хука запроса она осталась бы.
    @discardableResult
    func apply(_ signals: SessionSignals) -> Bool {
        // расписания и фоновая работа живут, пока жив процесс: у нового они появятся с его первым ходом
        let pending = signals.waits.flatMap { $0.at > startedAt ? $0 : nil }
        if waits != pending { waits = pending }
        // опрос реестра отстает от хука на пару секунд
        let fresh = signals.failure.flatMap { $0.at > startedAt && $0.at > workedAt.addingTimeInterval(-5) ? $0 : nil }
        guard failure != fresh else { return false }
        if failure?.at != fresh?.at { retryHeld = false }
        failure = fresh
        return true
    }

    /// Человек видел баннер: вместе с ним гаснет и красная точка. Следующий обрыв покажется снова.
    func dismissFailure() {
        guard let failure else { return }
        dismissedAlerts.insert(failure.alert)
        Workspace.main?.attentionChanged()
    }

    /// «Повторить» в баннере: короткая просьба продолжить уходит в строку ввода как набранная. Строка занята или там
    /// вопрос: ничего не пишем, баннер это объяснит.
    func retryTurn(_ l: L, ready: Bool? = nil, send: ((String) -> Void)? = nil) {
        guard cutOff != nil else { return }
        view.window?.makeFirstResponder(view)
        guard ready ?? promptReady else {
            retryHeld = true
            return
        }
        // второй щелчок поставил бы в очередь еще одну просьбу
        dismissFailure()
        (send ?? submit)(l.t("продолжай", "continue"))
    }

    /// «Не спать до HH:MM»: тот же переключатель, но выключится сам, когда время прошло и агент закончил.
    func keepAwake(until: Date) { setAwake(true, until: until) }

    func releaseAwake(now: Date = Date()) {
        // пять минут на то, чтобы Claude Code заметил сброс и продолжил
        guard let until = spec.awakeUntil, now > until.addingTimeInterval(300), status != "busy" || cutOff != nil else { return }
        setAwake(false)
    }

    func failureItem(_ l: L, ui: UIState) -> TabAlert.Item? {
        guard let failure = cutOff else { return nil }
        let again: TabAlert.Action = (failure.back || failure.wait != nil ? l.t("Продолжить", "Continue") : l.t("Повторить", "Retry"), { self.retryTurn(l) })
        var primary: TabAlert.Action? = again, secondary: TabAlert.Action?
        let awake = spec.awake ? spec.awakeUntil : nil
        switch failure.kind {
        case .login:
            primary = (l.t("Войти", "Sign in"), { ui.signingIn = .claude })
            secondary = again
        case .limit:
            // без awakeUntil «Не спать» включил сам человек, и оно держит дольше. Дальше суток Claude Code сброса не ждет, и
            // держать Mac включенным днями незачем
            if let resets = failure.resets, !failure.back, resets.timeIntervalSinceNow < 86400, !spec.awake || awake.map({ $0 < resets }) == true {
                primary = (l.t("Не давать Mac уснуть до ", "Keep the Mac awake until ") + SessionSignals.clock(resets, l), { self.keepAwake(until: resets) })
                secondary = again
            }
        case .server, .other: break
        }
        let held = l.t("Не отправлено: в строке ввода уже есть текст или открыт вопрос. Закончи с ним и повтори.",
                       "Not sent: the input already has text or a question is open. Finish with it and retry.")
        return TabAlert.Item(id: failure.alert, tone: failure.kind == .limit ? .amber : .red,
                             icon: failure.kind == .limit ? "hourglass" : failure.kind == .login ? "key" : "exclamationmark.triangle",
                             title: failure.title(l), body: retryHeld ? held : failure.advice(l, awakeUntil: awake),
                             primary: primary, secondary: secondary, onDismiss: { self.dismissFailure() })
    }
}

extension Workspace {
    /// Сколько вкладок ждет человека, для значка в Dock.
    func updateDockAttention() { DockAttention.update(waiting: tabs.filter(\.needsYou).count) }

    /// Обрыв появился или пропал. Он меняется в самой вкладке, а боковая панель, кнопка «Ждут» и строка меню следят за
    /// окном: статус из реестра приходит к ним со своим объявлением, а здесь его нет.
    func attentionChanged() {
        objectWillChange.send()
        updateDockAttention()
    }

    /// Перечитать записи сессий: раз в 2 секунды и сразу, когда хук сообщил о конце хода.
    @discardableResult
    func trackSignals(now: Bool = false, _ read: @escaping @Sendable (String) -> SessionSignals = SessionSignals.read) -> Task<Void, Never>? {
        guard !Demo.active else { return nil }
        for tab in tabs { tab.releaseAwake() }
        guard now || Date().timeIntervalSince(signalsAt) >= 2, !signalsReading else { return nil }
        let asks = tabs.filter { $0.running && $0.spec.claudeSession }.compactMap { tab in tab.sessionId.map { (id: tab.id, sid: $0) } }
        guard !asks.isEmpty else { return nil }
        signalsAt = Date()
        signalsReading = true
        return Task {
            let found = await Task.detached(priority: .utility) { asks.map { read($0.sid) } }.value
            signalsReading = false
            var changed = false
            for (ask, signals) in zip(asks, found) {
                // пока читали, вкладку закрыли или она перешла на другую сессию
                guard let tab = tabs.first(where: { $0.id == ask.id }), tab.sessionId == ask.sid else { continue }
                if tab.apply(signals) { changed = true }
            }
            if changed { attentionChanged() }
        }
    }
}

extension SessionDot {
    /// Одно состояние на несколько сессий: ждущая важнее оборвавшейся, она важнее работающей. Nil: ничего из этого.
    static func summary(_ statuses: [String?]) -> String? {
        ["waiting", "failed", "busy"].first { statuses.contains($0) }
    }

    /// Порядок в списках, где сверху те, кому нужен человек.
    static func rank(_ status: String?) -> Int { ["waiting", "failed", "busy"].firstIndex { $0 == status } ?? 3 }
}

extension Ink {
    /// Цвет подписи состояния: ждет ответа, оборвалась или обычный.
    static func status(_ status: String?, _ other: Color) -> Color {
        status == "waiting" ? amber : status == "failed" ? red : other
    }
}
