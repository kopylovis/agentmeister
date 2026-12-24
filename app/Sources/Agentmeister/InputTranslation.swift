import AppKit
import SwiftTerm
import SwiftUI

/// Перевод строки ввода по ⌘⇧T: карточка над снимком терминала (под снимком Claude Code или Codex в редакторе стер экран). Пока ждем, по тексту строки пробегают случайные буквы, когда перевод пришел, текст слева
/// направо складывается в английский. Ввод в это время не идет, Esc отменяет.
struct InputTranslationOverlay: View {
    @Environment(\.appLang) private var lang
    @ObservedObject var tab: TerminalTab
    /// Сколько секунд перевод складывается из букв, прежде чем снимок уберут.
    static let reveal = 0.7

    var body: some View {
        if let t = tab.inputTranslation {
            let l = L(lang)
            // снимок терминала лежит в нем самом (AppTerminalView.freeze), здесь только карточка и защита от кликов
            ZStack {
                Color.clear.contentShape(Rectangle()).onTapGesture {}
                card(t, l)
            }
        }
    }

    private func card(_ t: TerminalTab.InputTranslation, _ l: L) -> some View {
        TimelineView(.periodic(from: t.started, by: 0.06)) { context in
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    if t.issue == nil || t.issue == .cancelled {
                        Circle().fill(Ink.teal).frame(width: 7, height: 7)
                            .shadow(color: Ink.teal.opacity(0.8), radius: 4)
                            .opacity(t.done ? 1 : 0.45 + 0.55 * abs(sin(context.date.timeIntervalSince(t.started) * 3)))
                    } else {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Ink.amber)
                    }
                    Text(title(t, l)).font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.strong)
                    if let model = t.model, t.issue == nil {
                        Text(model).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.muted).lineLimit(1)
                    }
                }
                if let text = shownText(t, at: context.date) {
                    Text(text)
                        .font(.system(size: 12.5, design: .monospaced))
                        .foregroundStyle(Ink.teal)
                        .lineLimit(5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else if let detail = detail(t, l) {
                    Text(detail).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                }
                if t.issue == nil, !t.done {
                    let secs = String(format: "%.1f", locale: l.locale, context.date.timeIntervalSince(t.started))
                    Text((l.en ? secs : secs.replacingOccurrences(of: ".", with: ",")) + l.t(" с · Esc отменит", " s · Esc cancels"))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(Ink.faint)
                }
            }
        }
        .frame(width: 360, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    /// Текст в карточке: оригинал с мерцающими буквами, пока ждем, потом раскрытие перевода. Ошибку показывает
    /// подпись, а не текст.
    private func shownText(_ t: TerminalTab.InputTranslation, at date: Date) -> String? {
        guard let original = t.original, !original.isEmpty else { return nil }
        let tick = Int(date.timeIntervalSinceReferenceDate * 16)
        if let english = t.english, let doneAt = t.doneAt {
            let progress = min(1, date.timeIntervalSince(doneAt) / Self.reveal)
            return Self.scramble(original, into: english, progress: progress, tick: tick)
        }
        if t.done { return t.issue == .cancelled ? original : nil }
        return Self.scramble(original, into: original, progress: 0, tick: tick, noise: 0.18)
    }

    private static let glyphs = Array("абвгдежзиклмнопрстуфхцчшэюяabcdefghijklmnopqrstuvwxyz")

    /// Первые progress долей текста уже английские, остальное оригинал, где буквы с вероятностью noise
    /// (или все, когда перевод пришел) заменены случайными. Пробелы и переводы строк остаются на месте.
    static func scramble(_ from: String, into to: String, progress: Double, tick: Int, noise: Double = 1) -> String {
        let a = Array(from), b = Array(to)
        let count = max(a.count, b.count)
        // метки [Image #N] не мерцают: это вложения, их надо узнавать
        var kept = Set<Int>()
        for match in from.matches(of: #/\[Image #\d+\]/#) {
            let start = from.distance(from: from.startIndex, to: match.range.lowerBound)
            kept.formUnion(start..<(start + from[match.range].count))
        }
        let settled = Int(Double(count) * progress)
        var out = ""
        for i in 0..<count {
            if i < settled {
                if i < b.count { out.append(b[i]) }
                continue
            }
            guard i < a.count else { continue }
            let c = a[i]
            var h = UInt64(truncatingIfNeeded: i &* 2654435761 &+ tick &* 40503)
            h ^= h >> 13
            let roll = Double(h % 1000) / 1000
            out.append(c.isLetter && !kept.contains(i) && roll < noise ? glyphs[Int(h % UInt64(glyphs.count))] : c)
        }
        return out
    }

    private func title(_ t: TerminalTab.InputTranslation, _ l: L) -> String {
        switch t.issue {
        case nil: return t.done ? l.t("Перевел", "Translated") : l.t("Перевожу", "Translating")
        case .cancelled: return l.t("Перевод отменен", "Translation cancelled")
        default: return l.t("Не перевел", "Not translated")
        }
    }

    private func detail(_ t: TerminalTab.InputTranslation, _ l: L) -> String? {
        switch t.issue {
        case .notOpened?: return l.t("Агент не открыл строку ввода в редакторе. Закрой меню или диалог и нажми еще раз.",
                                     "The agent didn't open the input line in the editor. Close the menu or dialog and try again.")
        case .timeout?: return l.t("Переводчик не ответил за 20 секунд, текст остался как был.",
                                   "The translator didn't answer in 20 seconds, the text is unchanged.")
        case .failed(let why)?: return why.isEmpty ? nil : why
        default: return nil
        }
    }
}

/// Кнопка "Перевести" у поля первого запроса: переводит текст на месте, как ⌘⇧T во вкладке, через
/// agentmeister translate text. ⌘⇧T, пока поле на экране, нажимает ее же.
struct TranslateFieldButton: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var ui: UIState
    @Binding var text: String
    /// Маршрут сессии, для которой пишут запрос (AskRoute.key): перевод идет так же, а не мимо proxy.
    var route = "vps"
    /// Другой Mac: переводит он, своим ключом и своим маршрутом.
    var remote: RemoteMacSession?
    /// Счетчик нажатий ⌘⇧T, пока окно управляет другим Mac.
    var requests: Int?
    @State private var busy = false
    @State private var failure: String?

    /// В тексте есть нелатинские буквы, иначе переводить нечего (как skip_reason в translate.py).
    static func needsTranslation(_ text: String) -> Bool {
        text.unicodeScalars.contains { $0.properties.isAlphabetic && $0.value > 0x24F && !(0x1E00...0x1EFF).contains($0.value) }
    }

    var body: some View {
        let l = L(lang)
        Button { translate(l) } label: {
            HStack(spacing: 5) {
                if busy {
                    ProgressView().controlSize(.mini)
                } else {
                    Image(systemName: failure == nil ? "character.bubble" : "exclamationmark.triangle.fill")
                }
                Text(failure == nil ? l.t("Перевести", "Translate") : l.t("Не перевел", "Not translated"))
                Text(ShortcutStore.shared.label(.translateInput)).opacity(0.6)
            }
            .font(.system(size: 12))
            .foregroundStyle(failure == nil ? Ink.text2 : Ink.amber)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(Capsule().fill(Ink.chip))
            .contentShape(Capsule())
        }
        .buttonStyle(.hoverCapsule(.overlay))
        // не сжимается: в узком окне ряд с ней перестраивается, а не обрезает подписи
        .fixedSize()
        .disabled(busy || !Self.needsTranslation(text))
        .help(failure ?? l.t("Перевести текст на английский, проверить и отправить", "Translate the text to English, check it and send"))
        .onChange(of: requests ?? ui.translateComposer) { translate(l) }
    }

    private func translate(_ l: L) {
        let source = text
        guard !busy, Self.needsTranslation(source) else { return }
        busy = true
        failure = nil
        Task {
            let (english, reason) = await result(source, l)
            busy = false
            // пока шел перевод, текст поправили руками: перевод старого текста не ставим
            guard text == source else { return }
            if let english, !english.isEmpty {
                text = english
            } else {
                failure = reason.flatMap { $0.isEmpty ? nil : $0 } ?? l.t("Перевод не удался", "Translation failed")
                DispatchQueue.main.asyncAfter(deadline: .now() + 4) { failure = nil }
            }
        }
    }
}

extension Backend {
    /// Перевести текст командой agentmeister translate text. route: direct, vps или vps:<подписка>. Если proxy не
    /// поднялся, текст не уходит, а в ответе причина.
    nonisolated static func translate(_ text: String, route: String) async -> (ok: Bool, text: String) {
        await Task.detached(priority: .userInitiated) { runWithInput(["translate", "text", "--route", route], input: text) }.value
    }
}

extension LaunchSpec {
    /// Маршрут вкладки, как его пишут в командах agentmeister.
    var routeKey: String { AskRoute.key(direct: !proxied, subscription: subscription) }
}

extension AppState {
    /// Маршрут новых сессий цели тем же ключом. В режиме «спрашивать» через proxy, пока не выбрали. Состояние еще не
    /// пришло, а proxy настроен: тоже через proxy.
    func routeKey(_ target: RouteTarget, proxyOnDisk: Bool = AppState.proxyOnDisk) -> String {
        if proxy == nil && proxyOnDisk { return "vps" }
        return AskRoute.key(direct: routeDirect(target), subscription: defaultSubscription(target))
    }
}

private extension TranslateFieldButton {
    func result(_ source: String, _ l: L) async -> (english: String?, reason: String?) {
        guard let remote else {
            let r = await Backend.translate(source, route: route)
            return r.ok ? (r.text, nil) : (nil, r.text)
        }
        do {
            let r = try await remote.translate(source)
            return (r.text, r.reason)
        } catch RemoteMacError.refused(let code) {
            return (nil, RemoteMacText.refusal(code, l))
        } catch {
            return (nil, l.t("Перевод не пришел: нет связи с тем Mac", "No translation: can't reach the other Mac"))
        }
    }
}

/// ⌘⇧T без ключа переводчика: карточка во вкладке с полем для ключа. Провайдер определяется по виду ключа,
/// ключ сохраняет agentmeister translate key, после этого сразу идет перевод. Esc или клик мимо закрывают.
struct TranslateKeyCard: View {
    @Environment(\.appLang) private var lang
    @ObservedObject var tab: TerminalTab
    @State private var key = ""
    @State private var saving = false
    @State private var error: String?
    @FocusState private var focused: Bool

    var body: some View {
        if tab.askingKey {
            let l = L(lang)
            ZStack {
                Rectangle().fill(.black.opacity(0.38))
                    .contentShape(Rectangle())
                    .onTapGesture { close() }
                card(l)
            }
            .onExitCommand { close() }
            .onAppear { focused = true }
        }
    }

    private func card(_ l: L) -> some View {
        let provider = TranslateKey.provider(key)
        let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
        return VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 9) {
                Circle().fill(Ink.amber).frame(width: 7, height: 7).shadow(color: Ink.amber.opacity(0.8), radius: 4)
                Text(l.t("Ключ для перевода", "Translator key")).font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.strong)
            }
            Text(l.t("Вставь ключ OpenRouter или Google AI Studio. Он ляжет в ~/.config/agentmeister с правами 600, как через agentmeister translate key. Строка ввода осталась как была.",
                     "Paste an OpenRouter or Google AI Studio key. It goes to ~/.config/agentmeister with mode 600, as with agentmeister translate key. The input line is unchanged."))
                .font(.system(size: 12.5)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            VStack(alignment: .leading, spacing: 6) {
                SecureField("sk-or-v1-…  /  AQ.… / AIza…", text: $key)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 12.5, design: .monospaced))
                    .focused($focused)
                    .onSubmit { save(l) }
                    .accessibilityLabel(l.t("Ключ переводчика", "Translator key"))
                Text(error ?? (trimmed.isEmpty ? l.t("Провайдер определится по ключу", "The key tells which provider it is")
                               : provider.map { l.t("Похоже на ключ \($0), перевод пойдет через него", "Looks like a \($0) key, translation goes through it") }
                               ?? l.t("Не похоже на ключ OpenRouter или Google AI Studio", "Doesn't look like an OpenRouter or Google AI Studio key")))
                    .font(.system(size: 12))
                    .foregroundStyle(error != nil || (provider == nil && !trimmed.isEmpty) ? Ink.red : provider != nil ? Ink.teal : Ink.faint)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 14) {
                Link(l.t("Ключ OpenRouter", "OpenRouter key"), destination: URL(string: "https://openrouter.ai/settings/keys")!)
                Link(l.t("Ключ Google AI Studio", "Google AI Studio key"), destination: URL(string: "https://aistudio.google.com/apikey")!)
            }
            .font(.system(size: 12))
            HStack(spacing: 8) {
                PillButton(title: l.t("Сохранить и перевести", "Save and translate"), prominent: true, small: true, busy: saving) { save(l) }
                    .disabled(provider == nil || saving)
                PillButton(title: l.t("Отмена", "Cancel"), small: true) { close() }
                Spacer(minLength: 0)
                Text(l.t("Esc закроет", "Esc closes")).font(.system(size: 11)).foregroundStyle(Ink.faint)
            }
        }
        .frame(width: 380, alignment: .leading)
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    private func close() {
        key = ""
        error = nil
        tab.askingKey = false
        tab.view.window?.makeFirstResponder(tab.view)
    }

    private func save(_ l: L) {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard TranslateKey.provider(value) != nil, !saving else { return }
        saving = true
        Task {
            let r = await Task.detached(priority: .userInitiated) { Backend.runWithInput(["translate", "key"], input: value) }.value
            saving = false
            guard r.ok else {
                error = r.text.isEmpty ? l.t("Ключ не сохранился", "The key wasn't saved") : r.text
                return
            }
            close()
            tab.translateInput()
        }
    }
}
