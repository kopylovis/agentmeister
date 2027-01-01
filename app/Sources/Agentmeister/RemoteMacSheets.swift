import AppKit
import SwiftUI

// MARK: - Поле запроса

/// Перевод не вышел: причина в рамке, повтор и крестик.
struct TranslateFailure: View {
    let reason: String
    let canRetry: Bool
    let l: L
    let retry: () -> Void
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 12)).foregroundStyle(Ink.amber)
            Text(reason).font(.system(size: 12)).foregroundStyle(Ink.text2).textSelection(.enabled).lineLimit(4)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button(l.t("Повторить", "Retry"), action: retry).buttonStyle(PillStyle(small: true)).disabled(!canRetry)
            Button(action: dismiss) { Label(l.t("Скрыть", "Dismiss"), systemImage: "xmark") }.buttonStyle(ChipStyle(iconOnly: true))
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 8)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Ink.warnChip))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Ink.amber.opacity(0.35)))
    }
}

/// Модель и усилие вкладки в поле запроса. Меню меняет то и другое.
struct RemoteModelMenu: View {
    @ObservedObject var session: RemoteMacSession
    let tab: RemoteTab
    @ObservedObject var feed: RemoteMacFeed
    let l: L
    @State private var list = RemoteModelList()

    private var online: Bool { session.connection == .online }

    var body: some View {
        let model = feed.screen?.model
        Menu {
            Section(tab.agent == "claude" ? l.t("Останется и для новых сессий на том Mac", "Also kept for new sessions on that Mac")
                    : l.t("Только для этой сессии", "For this session only")) {
                ForEach(list.items) { item in
                    Toggle(item.name, isOn: Binding(get: { item.on }, set: { _ in
                        if !item.on { change { try await $0.setModel(tab.id, item.id) } }
                    }))
                }
            }
            if !list.efforts.isEmpty {
                Section(tab.agent == "claude" ? l.t("Усилие. Тоже запомнится, кроме max", "Effort. Also kept, except max") : l.t("Усилие", "Effort")) {
                    ForEach(list.efforts, id: \.self) { level in
                        let on = level == model?.effort
                        Toggle(level, isOn: Binding(get: { on }, set: { _ in
                            if !on { change { try await $0.setEffort(tab.id, level) } }
                        }))
                    }
                }
            }
        } label: {
            Label([model?.name ?? l.t("Модель", "Model"), model?.effort].compactMap { $0 }.joined(separator: " "), systemImage: "cpu")
        }
        .menuStyle(.button)
        .buttonStyle(ChipStyle())
        .menuIndicator(.hidden)
        .fixedSize()
        .disabled(!online || list.items.isEmpty || feed.sending || tab.status == "exited")
        .help(l.t("Модель и усилие агента. Нажмите, чтобы сменить", "The agent's model and effort. Click to change them"))
        .accessibilityLabel(l.t("Модель", "Model") + (model.map { ": " + [$0.name, $0.effort].compactMap { $0 }.joined(separator: " ") } ?? ""))
        // отметка в меню стоит у текущей модели, поэтому список берем заново, когда она сменилась
        .task(id: [tab.id, model?.name ?? "", online ? "online" : ""]) {
            if Demo.active { return list = RemoteModelList(items: RemoteModels.items(agent: "claude", now: model, codex: []), efforts: RemoteModels.claudeEfforts(model?.name)) }
            guard online, let found = try? await session.models(tab.id), !Task.isCancelled else { return }
            list = found
        }
    }

    private func change(_ set: @escaping (RemoteMacSession) async throws -> Void) {
        Task {
            guard await feed.act(set) else { return }
            // агент примет команду не сразу
            for _ in 0..<3 {
                try? await Task.sleep(for: .seconds(1))
                feed.poke()
            }
        }
    }
}

/// Запрос агенту на другом Mac. Текст остается в поле, пока тот Mac не подтвердил, что принял его.
struct RemoteComposer: View {
    @ObservedObject var session: RemoteMacSession
    let tab: RemoteTab
    @ObservedObject var feed: RemoteMacFeed
    @ObservedObject var files: RemoteAttachments
    @ObservedObject private var mode = RemoteMacMode.shared
    let l: L
    @State private var text: String
    @State private var translating = false
    /// Почему перевода нет: слова того Mac или код отказа уже текстом.
    @State private var translateError: String?
    @State private var height: CGFloat = 22
    @State private var history = RemotePromptHistory()
    @State private var slash = RemoteSlash()

    init(session: RemoteMacSession, tab: RemoteTab, feed: RemoteMacFeed, files: RemoteAttachments, l: L) {
        self.session = session
        self.tab = tab
        self.feed = feed
        self.files = files
        self.l = l
        _text = State(initialValue: RemoteMacMode.shared.drafts[tab.id] ?? "")
        if Demo.scene == "remote-mac-translate" {
            _translateError = State(initialValue: l.t("Перевод не удался, HTTP 503: ", "Translation failed: HTTP 503: ")
                                    + "This model is currently experiencing high demand. Spikes in demand are usually temporary. Please try again later.")
        }
    }

    private var ready: Bool {
        guard session.connection == .online, !feed.sending, !translating else { return false }
        return waiting != nil || files.allReady
            && (!files.items.isEmpty || !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    /// Текст, который уже стоит в поле на том Mac, когда здесь пусто: например, заметка из Claude Code. Отправка нажимает
    /// там Enter.
    private var waiting: String? { text.isEmpty && files.items.isEmpty && session.hello.canManage ? feed.screen?.draft : nil }

    /// Claude Code показывает всю переписку (⌃O).
    private var transcript: Bool {
        session.connection == .online && tab.agent == "claude" && feed.screen.map { RemoteInput.transcript($0.lines) } == true
    }

    private var wantsCommands: Bool {
        session.connection == .online && (text == "/" || (text.hasPrefix("/") && slash.commands.isEmpty))
    }

    /// Экран с очередью Claude Code, которую можно забрать на правку.
    private var queue: [String]? {
        guard session.connection == .online, session.hello.canQueueEdit, tab.agent == "claude", let lines = feed.screen?.lines,
              RemoteQueue.queued(lines) else { return nil }
        return RemoteQueue.messages(lines)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let draft = feed.screen?.draft {
                // тот Mac допишет запрос после этого текста
                Text((waiting != nil ? l.t("В поле на том Mac: ", "In the prompt on that Mac: ")
                      : l.t("На том Mac в поле уже есть текст, запрос уйдет вместе с ним: ", "The prompt on that Mac already has text, yours is sent along with it: ")) + draft)
                    .font(.system(size: 11)).foregroundStyle(Ink.muted).lineLimit(1)
            }
            if let queue { queueRow(queue) }
            if transcript { transcriptRow }
            RemoteAttachmentStrip(files: files, l: l)
            let commands = slash.matches(text)
            if !commands.isEmpty { RemoteSlashList(items: commands, cursor: slash.cursor, l: l, pick: pickCommand) }
            RemotePromptField(text: $text, height: $height, onSend: send, onHistory: browse, onTab: takeSuggestion, onKey: press, onFiles: files.add)
                .frame(height: min(max(height, 22), 160))
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(feed.screen?.choice?.answerMark != nil ? l.t("Ваш ответ…", "Type your answer…") : feed.screen?.suggestion.map { $0 + "   ⇥" }
                             ?? l.t("Запрос агенту на \(session.mac.name)", "Prompt for the agent on \(session.mac.name)"))
                            .font(.system(size: 14)).foregroundStyle(Ink.faint).lineLimit(1).allowsHitTesting(false)
                    }
                }
            HStack(spacing: 6) {
                if session.hello.canModels, !tab.readOnly, ["claude", "codex"].contains(tab.agent) {
                    RemoteModelMenu(session: session, tab: tab, feed: feed, l: l)
                }
                Spacer(minLength: 8)
                Button { files.pick(l) } label: { Label(l.t("Приложить файлы", "Attach files"), systemImage: "paperclip") }
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .help(l.t("Приложить файлы к запросу. Можно вставить по ⌘V или перетащить на вкладку", "Attach files to the prompt. You can also paste them with ⌘V or drop them on the tab"))
                if session.hello.canTranslate {
                    Button(action: translate) { Label(l.t("Перевести на английский", "Translate to English"), systemImage: "character.bubble") }
                        .buttonStyle(ChipStyle(iconOnly: true))
                        .disabled(translating || session.connection != .online || !TranslateFieldButton.needsTranslation(text))
                        .shortcutHelp(l.t("Перевести запрос на английский ключом того Mac", "Translate the prompt to English with that Mac's key"), .translateInput)
                }
                // сразу умеет только Claude Code, у остальных агентов запрос встал бы в очередь
                if tab.status == "busy" && tab.agent == "claude" {
                    Button(l.t("Сразу  ⌘↩", "Now  ⌘↩")) { send(now: true) }
                        .buttonStyle(PillStyle(small: true)).disabled(!ready || waiting != nil && !session.hello.keys.contains(RemoteInput.sendNowKey))
                        .help(l.t("Не ждать, пока агент закончит ход", "Don't wait for the agent to finish its turn"))
                }
                Button(tab.status == "busy" ? l.t("В очередь  ↩", "Queue  ↩") : l.t("Отправить  ↩", "Send  ↩")) { send(now: false) }
                    .buttonStyle(PillStyle(prominent: true, small: true)).disabled(!ready)
            }
            if let error = feed.actionError {
                Text(RemoteMacText.refusal(error, l)).font(.system(size: 12)).foregroundStyle(Ink.red)
            }
            if translating {
                Text(l.t("Перевожу…", "Translating…")).font(.system(size: 12)).foregroundStyle(Ink.muted)
            } else if let translateError {
                TranslateFailure(reason: translateError, canRetry: session.connection == .online && TranslateFieldButton.needsTranslation(text), l: l,
                                 retry: { translate() }, dismiss: { self.translateError = nil })
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(Ink.card))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Ink.modeOnBorder))
        .onChange(of: text) {
            mode.drafts[tab.id] = text.isEmpty ? nil : text
            session.draftEdited(tab.id)
            translateError = nil
            slash.typed(text)
        }
        // список берем, когда набрали "/", и еще раз при каждом новом "/": команды проекта могли поменяться
        .task(id: wantsCommands) {
            guard wantsCommands, let found = try? await session.commands(tab.id) else { return }
            slash.commands = found
        }
        .onChange(of: feed.screen?.draft) { mode.draftChanged(feed.screen?.draft, in: tab.id) }
        .onChange(of: mode.draftPushes) { text = mode.drafts[tab.id] ?? "" }
        .onChange(of: mode.translateRequests) { translate() }
    }

    private var transcriptRow: some View {
        HStack(spacing: 8) {
            Image(systemName: "text.alignleft").font(.system(size: 11)).foregroundStyle(Ink.muted)
            Text(l.t("Открыта вся переписка. Новый запрос ее закроет", "The full transcript is open. A new prompt closes it"))
                .font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(1)
            Spacer(minLength: 8)
            if session.hello.canManage {
                Button(l.t("Закрыть  ⌃O", "Close  ⌃O")) { feed.press("ctrl-o") }.buttonStyle(PillStyle(small: true)).disabled(feed.sending)
            }
        }
    }

    private func queueRow(_ messages: [String]) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "clock").font(.system(size: 11)).foregroundStyle(Ink.muted)
            Text(l.t("В очереди", "Queued") + (messages.first.map { ": " + $0 } ?? "") + (messages.count > 1 ? " +\(messages.count - 1)" : ""))
                .font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 8)
            Button(l.t("Править", "Edit")) {
                Task {
                    await feed.act { session in
                        // из очереди текст уже забран: в черновик вкладки он встает, даже если открыли другую
                        mode.insert(try await session.queueEdit(tab.id), into: tab.id, first: true)
                    }
                }
            }
            .buttonStyle(PillStyle(small: true))
            .disabled(feed.sending)
            .help(l.t("Забрать сообщения из очереди в поле запроса", "Take the queued messages back into the prompt"))
            // То же, что Ctrl+Enter в Claude Code на том Mac. Старая версия там этой клавиши не знает; открытая переписка ее не примет
            if session.hello.keys.contains(RemoteInput.sendNowKey), !transcript {
                Button(l.t("Сразу", "Now")) { feed.press(RemoteInput.sendNowKey) }
                    .buttonStyle(PillStyle(small: true))
                    .disabled(feed.sending)
                    .help(l.t("Отправить очередь сейчас, не дожидаясь конца хода (⌃↩ на том Mac)",
                              "Send the queue now without waiting for the turn to end (⌃↩ on that Mac)"))
            }
        }
    }

    private func translate() {
        let source = text
        guard !translating, session.connection == .online, TranslateFieldButton.needsTranslation(source) else { return }
        translating = true
        translateError = nil
        Task {
            defer { translating = false }
            do {
                let r = try await session.translate(source)
                // пока шел перевод, текст поправили: перевод старого текста не ставим
                if let english = r.text, !english.isEmpty { mode.replaceDraft(source, with: english, in: tab.id) } else {
                    translateError = r.reason.flatMap { $0.isEmpty ? nil : $0 } ?? l.t("Перевод не удался", "Translation failed")
                }
            } catch RemoteMacError.refused(let code) {
                translateError = RemoteMacText.refusal(code, l)
            } catch {
                translateError = l.t("Перевод не пришел: нет связи с тем Mac", "No translation: can't reach the other Mac")
            }
        }
    }

    /// Клавиша из поля. true: она ушла агенту, поле ее не обрабатывает.
    private func press(_ key: String) -> Bool {
        if CodexInteraction.keys[key] != nil {
            // в набранном ответе ⇧← выделяет текст, а не уводит к другому вопросу
            guard text.isEmpty || feed.screen?.choice?.acceptsText != true else { return false }
            guard tab.agent == "codex", let choice = feed.screen?.choice, choice.kind == "codex",
                  choice.options.contains(where: { $0.key == key }) else { return false }
            if session.connection == .online { Task { await feed.act { try await $0.choose(tab.id, choice, key: key) } } }
            return true
        }
        switch slash.press(key, text: text) {
        case .handled: return true
        case .pick(let name): pickCommand(name); return true
        case .none: break
        }
        guard RemoteTyping.forAgent(key, empty: text.isEmpty && files.items.isEmpty, screen: feed.screen) else { return false }
        if RemoteInput.extraKeys.contains(key), session.connection == .online, !session.hello.keys.contains(key) {
            feed.actionError = "unsupported"
            return true
        }
        if session.connection == .online { feed.press(key) }
        return true
    }

    private func send(now: Bool) {
        guard ready else { return }
        let now = now && tab.agent == "claude"
        if waiting != nil {
            if !now { feed.press("enter") }
            else if session.hello.keys.contains(RemoteInput.sendNowKey) { feed.press(RemoteInput.sendNowKey) }
            else { feed.actionError = "unsupported" }
            return
        }
        let sent = text, attached = Set(files.items.map(\.id)), prompt = RemoteAttachments.compose(text, paths: files.paths)
        let mark = feed.screen?.choice?.answerMark
        Task {
            guard await feed.act({ try await $0.send(tab.id, text: prompt, now: now, answerMark: mark) }) else { return }
            files.remove(attached)
            history.reset()
            mode.replaceDraft(sent, with: nil, in: tab.id)
        }
    }

    /// После команды пробел: за ней могут идти слова, а список закрывается.
    private func pickCommand(_ name: String) { text = "/" + name + " " }

    private func takeSuggestion() -> Bool {
        guard text.isEmpty, let s = feed.screen?.suggestion else { return false }
        text = s
        return true
    }

    /// ↑ и ↓ у края поля листают прошлые запросы вкладки. Первое нажатие берет их с того Mac.
    private func browse(_ older: Bool) -> Bool {
        if history.items == nil {
            guard older, text.isEmpty else { return false }
            Task {
                history.items = (try? await session.prompts(tab.id)) ?? []
                if text.isEmpty, let t = history.move(older: true, current: text) { text = t }
                // не пришли: следующее ↑ попробует снова
                if history.items?.isEmpty == true { history.items = nil }
            }
            return true
        }
        guard let t = history.move(older: older, current: text) else { return false }
        text = t
        return true
    }
}

/// Какие клавиши поля запроса уходят агенту на том Mac, как если бы их нажали в его терминале.
enum RemoteTyping {
    /// Подсказка внизу меню и диалогов: "Enter to confirm · Esc to cancel". У работающего агента и поля ввода они другие
    /// ("esc to interrupt", "Enter to steer").
    private static let hint = try! NSRegularExpression(
        pattern: #"\b(enter|return|esc|escape)\b to (confirm|cancel|exit|close|go back|select|continue|dismiss|submit|set|save|skip|return|view|open|apply|choose)\b"#,
        options: .caseInsensitive)

    /// На экране меню или диалог, по которому ходят стрелками.
    static func menu(_ screen: RemoteScreen) -> Bool {
        if let choice = screen.choice, choice.kind == "codex" { return choice.options.contains { $0.key != "shift-left" } }
        if screen.choice?.kind == "dialog" { return true }
        return screen.lines.reversed().lazy.filter { !$0.allSatisfy(\.isWhitespace) }.prefix(6).contains {
            hint.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) != nil
        }
    }

    /// Esc, ⌃C и ⌃O уходят всегда, ⌃E только при открытой переписке: в поле он ставит курсор в конец строки. Стрелки, Enter и Tab нужны самому полю, агенту они идут из пустого, когда у него открыто
    /// меню. Enter еще отправляет текст, который уже стоит в поле на том Mac.
    static func forAgent(_ key: String, empty: Bool, screen: RemoteScreen?) -> Bool {
        if ["esc", "ctrl-c", "ctrl-o"].contains(key) { return true }
        guard empty, let screen else { return false }
        if key == "ctrl-e" { return RemoteInput.transcript(screen.lines) }
        return menu(screen) || (key == "enter" && screen.draft != nil)
    }
}

/// Прошлые запросы вкладки, новые первыми, и место в них.
struct RemotePromptHistory {
    var items: [String]?
    private var index: Int?
    private var stash = ""

    init(items: [String]? = nil) { self.items = items }

    /// Текст для поля. nil: листать некуда, стрелка двигает курсор как обычно.
    mutating func move(older: Bool, current: String) -> String? {
        guard let items, !items.isEmpty else { return nil }
        if older {
            let next = index.map { $0 + 1 } ?? 0
            guard next < items.count else { return nil }
            if index == nil { stash = current }
            index = next
            return items[next]
        }
        guard let i = index else { return nil }
        index = i == 0 ? nil : i - 1
        return i == 0 ? stash : items[i - 1]
    }

    /// Запрос ушел: список устарел.
    mutating func reset() { self = Self() }
}

/// Многострочное поле на NSTextView: Enter отправляет, ⇧Enter и ⌥Enter переносят строку, ⌘Enter отправляет сразу. Enter,
/// которым подтверждают слово в редакторе ввода (японский, китайский), сюда не приходит.
struct RemotePromptField: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    let onSend: (_ now: Bool) -> Void
    let onHistory: (_ older: Bool) -> Bool
    let onTab: () -> Bool
    /// Клавиша для агента: esc, ctrl-c, ctrl-o, ctrl-e, up, down, enter, tab. false: ее обработает само поле.
    let onKey: (String) -> Bool
    let onFiles: ([URL]) -> Void

    final class Field: NSTextView {
        /// Поле открытой вкладки: сюда возвращается курсор, когда закрыли поиск.
        static weak var current: Field?
        var onCommandReturn: () -> Void = {}
        var onKey: (String) -> Bool = { _ in false }

        // по коду клавиши: в русской раскладке на этих клавишах другие буквы
        private static let control: [UInt16: String] = [8: "ctrl-c", 31: "ctrl-o", 14: "ctrl-e"]

        override func keyDown(with event: NSEvent) {
            if [123, 124].contains(event.keyCode), event.modifierFlags.intersection([.command, .control, .option, .shift]) == .shift,
               onKey(event.keyCode == 123 ? "shift-left" : "shift-right") { return }
            if let key = Self.control[event.keyCode], event.modifierFlags.intersection([.command, .control, .option, .shift]) == .control, onKey(key) { return }
            super.keyDown(with: event)
        }
        var onFiles: ([URL]) -> Void = { _ in }

        // ⌘V забирает PromptPaste, сюда приходит пункт меню «Вставить»
        override func paste(_ sender: Any?) {
            if let urls = RemoteAttachments.files(in: .general) { onFiles(urls) } else { super.paste(sender) }
        }

        // без этого NSTextView вписал бы путь на этом Mac, а на том такого файла нет
        private func dragged(_ info: NSDraggingInfo) -> [URL] {
            info.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
        }

        override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
            dragged(sender).isEmpty ? super.draggingEntered(sender) : .copy
        }

        override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
            dragged(sender).isEmpty ? super.draggingUpdated(sender) : .copy
        }

        override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
            let urls = dragged(sender)
            guard !urls.isEmpty else { return super.performDragOperation(sender) }
            onFiles(urls)
            return true
        }

        override func performKeyEquivalent(with event: NSEvent) -> Bool {
            let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if window?.firstResponder === self, flags == .command, event.keyCode == 36 || event.keyCode == 76 {
                onCommandReturn()
                return true
            }
            return super.performKeyEquivalent(with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: RemotePromptField
        let pasteId = UUID()
        init(_ parent: RemotePromptField) { self.parent = parent }

        func textDidChange(_ note: Notification) {
            guard let view = note.object as? NSTextView else { return }
            parent.text = view.string
            measure(view)
        }

        func measure(_ view: NSTextView) {
            guard let manager = view.layoutManager, let container = view.textContainer else { return }
            manager.ensureLayout(for: container)
            let h = ceil(manager.usedRect(for: container).height)
            if abs(h - parent.height) > 0.5 { DispatchQueue.main.async { self.parent.height = h } }
        }

        func textView(_ view: NSTextView, doCommandBy selector: Selector) -> Bool {
            let range = view.selectedRange(), all = view.string as NSString
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { return false }
                if !parent.onKey("enter") { parent.onSend(false) }
                return true
            case #selector(NSResponder.cancelOperation(_:)): return parent.onKey("esc")
            case #selector(NSResponder.insertTab(_:)): return parent.onKey("tab") || parent.onTab()
            case #selector(NSResponder.moveUp(_:)):
                return range.length == 0 && !all.substring(to: range.location).contains("\n") && (parent.onKey("up") || parent.onHistory(true))
            case #selector(NSResponder.moveDown(_:)):
                return range.length == 0 && !all.substring(from: range.location).contains("\n") && (parent.onKey("down") || parent.onHistory(false))
            default: return false
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let storage = NSTextStorage(), manager = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        let view = Field(frame: .zero, textContainer: container)
        view.delegate = context.coordinator
        view.isRichText = false
        view.allowsUndo = true
        view.drawsBackground = false
        view.font = .systemFont(ofSize: 14)
        view.textColor = .labelColor
        // запрос уходит агенту как набран: кавычки и тире не подменяются
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isVerticallyResizable = true
        view.autoresizingMask = [.width]
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.string = text
        scroll.documentView = view
        Field.current = view
        let coordinator = context.coordinator
        view.onFiles = { [weak coordinator] in coordinator?.parent.onFiles($0) }
        PromptPaste.fields[coordinator.pasteId] = .init(anchor: view, add: { _ in }, files: view.onFiles)
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
            context.coordinator.measure(view)
        }
        return scroll
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        PromptPaste.fields[coordinator.pasteId] = nil
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.parent = self
        guard let view = scroll.documentView as? Field else { return }
        view.onKey = { context.coordinator.parent.onKey($0) }
        view.onCommandReturn = { context.coordinator.parent.onSend(true) }
        if view.string != text {
            view.string = text
            view.setSelectedRange(NSRange(location: (text as NSString).length, length: 0))
            context.coordinator.measure(view)
        }
    }
}

// MARK: - Листы

/// Листы и вопросы режима. Висят на окне, а не на виде того Mac: сопряжение открывают и с этого.
struct RemoteMacSheets: ViewModifier {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var ui: UIState
    @ObservedObject private var mode = RemoteMacMode.shared
    var l: L { L(backend.state.lang) }

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: ui.afterNews($mode.showPairing), onDismiss: { mode.pairingClosed() }) {
                RemoteMacPairSheet(pairing: mode.pairing(), l: l)
            }
            .sheet(isPresented: ui.afterNews($mode.showNewSession)) {
                if let session = mode.session { RemoteNewSessionSheet(session: session, initialProject: mode.newSessionProject, branch: mode.newSessionBranch, l: l) }
            }
            .sheet(isPresented: ui.afterNews($mode.showSearch)) {
                if let session = mode.session { RemoteSearchSheet(session: session, query: mode.searchQuery, l: l) }
            }
            .sheet(isPresented: ui.afterNews($mode.showBrowser)) {
                if let session = mode.session { RemoteBrowserSheet(session: session, l: l) }
            }
            .sheet(isPresented: ui.afterNews($mode.showParallel)) {
                if let session = mode.session { RemoteParallelSheet(session: session, initialProject: mode.newSessionProject, l: l) }
            }
            .sheet(isPresented: ui.afterNews($mode.showNotes), onDismiss: { mode.notesShown() }) {
                if let session = mode.session { RemoteNotesSheet(session: session, l: l) }
            }
            .sheet(isPresented: ui.afterNews($mode.showPalette)) {
                if let session = mode.session { RemoteMacPalette(session: session, l: l) }
            }
            .confirmationDialog(l.t("Закрыть вкладку на \(mode.mac?.name ?? "")?", "Close the tab on \(mode.mac?.name ?? "")?"),
                                isPresented: Binding(get: { mode.closing != nil }, set: { if !$0 { mode.closing = nil } }),
                                presenting: mode.closing) { tab in
                Button(l.closeTab, role: .destructive) { mode.perform { try await $0.close(tab.id) } }
                Button(l.cancel, role: .cancel) {}
            } message: { tab in
                Text(tab.stops(l) + l.t("Агент \"\(tab.title)\" на том Mac завершится. Сессия сохранится, ее можно продолжить.",
                                        "The agent \"\(tab.title)\" on that Mac will exit. The session is saved and can be resumed."))
            }
            .confirmationDialog(l.t("Передать контекст Codex в Claude Code?", "Share Codex context with Claude Code?"),
                                isPresented: Binding(get: { mode.moving != nil }, set: { if !$0 { mode.moving = nil } }),
                                presenting: mode.moving) { tab in
                Button(l.t("Передать в Claude Code", "Share with Claude Code")) {
                    mode.perform { mode.opened(try await $0.moveToClaude(tab.id, direct: tab.direct)) }
                }
                Button(l.cancel, role: .cancel) {}
            } message: { tab in
                Text(l.t("Claude Code откроется на \(mode.mac?.name ?? "том Mac") в новой вкладке и прочитает переписку, план и сведения об изменениях файлов. Сессия Codex сохранится.",
                         "Claude Code will open in a new tab on \(mode.mac?.name ?? "that Mac") and read the conversation, plan and file change details. Your Codex session will be kept.")
                     + "\n\n" + l.t("Проект: \(tab.project). Маршрут как у этой вкладки: \(RemoteMacText.route(tab, l)).",
                                   "Project: \(tab.project). Same route as this tab: \(RemoteMacText.route(tab, l)).")
                     + (tab.direct ? " " + l.directWarning : ""))
            }
            .confirmationDialog(l.t("Перезапустить Agentmeister на \(mode.mac?.name ?? "")?", "Restart Agentmeister on \(mode.mac?.name ?? "")?"),
                                isPresented: ui.afterNews($mode.confirmingRestart)) {
                Button(l.t("Перезапустить", "Restart"), role: .destructive) { mode.perform { try await $0.restart() } }
                Button(l.cancel, role: .cancel) {}
            } message: { Text(restartText) }
            .confirmationDialog(l.t("Обновить Agentmeister на \(mode.mac?.name ?? "")?", "Update Agentmeister on \(mode.mac?.name ?? "")?"),
                                isPresented: Binding(get: { mode.confirmingUpdate != nil }, set: { if !$0 { mode.confirmingUpdate = nil } }),
                                presenting: mode.confirmingUpdate) { version in
                Button(l.t("Перезапустить и обновить до \(version)", "Restart to update to \(version)")) { mode.perform { try await $0.update(install: true) } }
                Button(l.cancel, role: .cancel) {}
            } message: { _ in Text(restartText) }
            .alert(l.t("Не получилось", "That didn't work"),
                   isPresented: Binding(get: { mode.failure != nil && ui.news.isEmpty }, set: { if !$0 { mode.failure = nil } })) {
                Button("OK", role: .cancel) {}
            } message: { Text(mode.failure.map { RemoteMacText.refusal($0, l) } ?? "") }
            // текст в окне и листах с того Mac: ссылки открывает его proxy, вкладка потом уточняет свою подписку
            .environment(\.textOrigin, mode.session.map { .mac($0.mac, via: "") } ?? .here)
    }

    private var restartText: String {
        let busy = mode.session?.tabs.filter { $0.status == "busy" || $0.working > 0 }.count ?? 0
        return l.t("Вкладки и сессии вернутся, окно подключится снова само.", "Tabs and sessions come back, and the window reconnects on its own.")
            + (busy > 0 ? " " + l.t("Агенты посреди работы остановятся: \(busy).", "Agents in the middle of work will stop: \(busy).") : "")
    }
}

/// Сопряжение с другим Mac: вставить ссылку оттуда, показать шесть цифр, которые вводят там.
struct RemoteMacPairSheet: View {
    @Environment(\.dismiss) private var dismiss
    @StateObject private var pairing: RemoteMacPairing
    let l: L
    @State private var code = ""

    init(pairing: @autoclosure @escaping () -> RemoteMacPairing, l: L) {
        _pairing = StateObject(wrappedValue: pairing())
        self.l = l
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Подключить другой Mac", "Connect another Mac")).font(.system(size: 17, weight: .semibold))
            switch pairing.step {
            case .idle, .failed:
                Text(l.t("На том Mac открой Настройки › Удаленный доступ, нажми Подключить, выбери \"Другой Mac по ссылке\" и скопируй ссылку. То окно не закрывай. Ссылка действует две минуты, пока оно открыто, и в него же нужно ввести код отсюда.",
                         "On the other Mac, open Settings › Remote access, press Connect, choose Another Mac by link and copy the link. Keep that window open. The link works for two minutes while it's open, and that's where you type the code from here."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 8) {
                    TextField(l.t("Ссылка с того Mac", "Link from the other Mac"), text: $code)
                        .textFieldStyle(.roundedBorder).font(.system(size: 12, design: .monospaced)).onSubmit(connect)
                    Button(l.t("Вставить", "Paste")) {
                        code = (NSPasteboard.general.string(forType: .string) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                    .buttonStyle(PillStyle(small: true))
                }
                if case .failed(let why) = pairing.step {
                    Label(Self.reason(why, l), systemImage: "exclamationmark.triangle")
                        .font(.system(size: 12)).foregroundStyle(Ink.red).fixedSize(horizontal: false, vertical: true)
                }
            case .connecting:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(l.t("Подключаюсь. Подтверди Touch ID или паролем, если macOS спросит.", "Connecting. Confirm with Touch ID or your password if macOS asks."))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
            case .confirm(let sas, let expires):
                Text(l.t("Введи эти цифры на том Mac:", "Type these digits on the other Mac:")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                Text(sas.prefix(3) + " " + sas.suffix(3))
                    .font(.system(size: 34, weight: .semibold, design: .monospaced)).foregroundStyle(Ink.strong).textSelection(.enabled)
                    .frame(maxWidth: .infinity)
                CodeTimer(until: expires, l: l)
            case .paired(let mac):
                Label(l.t("Подключено: ", "Paired: ") + RemoteMacMode.shared.fresh(mac).name, systemImage: "checkmark.circle.fill").foregroundStyle(Ink.teal)
                Text(l.t("Агенты этого Mac продолжат работать, пока окно управляет другим.", "This Mac's agents keep running while the window controls the other one."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            HStack(spacing: 8) {
                Spacer()
                if case .paired(let mac) = pairing.step {
                    Button(l.t("Позже", "Later")) { dismiss() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
                    let name = RemoteMacMode.shared.fresh(mac).name
                    Button(l.t("Управлять \(name)", "Control \(name)")) {
                        RemoteMacMode.shared.enter(mac)
                        dismiss()
                    }
                    .buttonStyle(PillStyle(prominent: true)).keyboardShortcut(.defaultAction)
                } else {
                    Button(l.cancel) { pairing.cancel(); dismiss() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
                    if canConnect {
                        Button(l.t("Подключить", "Connect"), action: connect).buttonStyle(PillStyle(prominent: true))
                            .keyboardShortcut(.defaultAction).disabled(code.isEmpty)
                    }
                }
            }
        }
        .padding(22)
        .frame(width: 460)
        .onDisappear { if case .paired = pairing.step {} else { pairing.cancel() } }
    }

    private var canConnect: Bool {
        switch pairing.step {
        case .idle, .failed: true
        default: false
        }
    }

    private func connect() {
        guard canConnect, !code.isEmpty else { return }
        pairing.start(code)
    }

    static func reason(_ f: RemoteMacPairing.Failure, _ l: L) -> String {
        switch f {
        case .badCode(.expired): l.t("Срок ссылки вышел. Открой на том Mac новую.", "The link has expired. Open a new one on the other Mac.")
        case .badCode(.unsupportedVersion): l.t("Ссылка от другой версии Agentmeister. Обнови оба Mac.", "The link is from a different Agentmeister version. Update both Macs.")
        case .badCode: l.t("Это не ссылка сопряжения или она скопирована не целиком.", "This isn't a pairing link, or it wasn't copied in full.")
        case .thisMac: l.t("Это ссылка этого же Mac. Нужна ссылка с другого.", "That's this Mac's own link. You need one from another Mac.")
        case .codeRejected: l.t("Тот Mac эту ссылку не принимает: окно с QR на нем закрыли, ссылка уже использована или он не в сети. Открой на нем новую и не закрывай окно.",
                                "That Mac doesn't accept this link: its QR window was closed, the link was already used, or it's offline. Open a new one there and keep the window open.")
        case .handshake: l.t("Проверка не сошлась: ссылка не от того Mac, или часы двух Mac расходятся больше чем на две минуты.",
                             "The check failed: the link isn't from that Mac, or the two Macs' clocks differ by more than two minutes.")
        case .busy: l.t("К тому Mac уже подключено слишком много устройств. Закрой Agentmeister на одном из них и повтори.",
                        "Too many devices are connected to that Mac. Close Agentmeister on one of them and try again.")
        case .macClosed: l.t("Тот Mac отменил сопряжение: код не совпал, вышло время или нажали «Отмена».", "The other Mac cancelled pairing: wrong code, time ran out, or someone pressed Cancel.")
        case .timeout: l.t("Тот Mac не ответил вовремя.", "The other Mac didn't answer in time.")
        case .network: l.t("Нет связи с ретранслятором.", "Can't reach the relay.")
        case .locked: l.t("Без Touch ID или пароля ключ не создать.", "The key can't be created without Touch ID or your password.")
        case .storage: l.t("Сопряжение прошло, но не сохранилось здесь. Отзови этот Mac на том и подключи снова.", "Pairing worked but wasn't saved here. Revoke this Mac on the other one and pair again.")
        }
    }
}

/// Окно браузера через proxy другого Mac без вкладки агента: маршрут того Mac и адрес.
struct RemoteBrowserSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: RemoteMacSession
    let l: L
    @State private var loaded = false
    @State private var routes: RemoteRoutes?
    /// Подписка, "" если она там одна. nil: там настроено спрашивать, и маршрут еще не выбран.
    @State private var via: String?
    @State private var text = ""
    @State private var error: String?

    private var bad: Bool { !text.trimmingCharacters(in: .whitespaces).isEmpty && BrowserAddress.url(text) == nil }
    /// Выбранную подписку закрыл сторож того Mac: открывать нечем, а на другую страну лист сам не переходит.
    private var closed: Bool { routes.map { $0.browserClosed && $0.browserHome == via } ?? false }
    private var ready: Bool { session.connection == .online && routes != nil && via != nil && !bad && !closed }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Text(l.t("Браузер через \(session.mac.name)", "Browser through \(session.mac.name)")).font(.system(size: 17, weight: .semibold))
            if let routes {
                if routes.subs.count > 1 || routes.browserClosed {
                    VStack(alignment: .leading, spacing: 8) {
                        Text(l.route).font(.system(size: 12)).foregroundStyle(Ink.label).padding(.horizontal, 4)
                        SegmentedCapsule(selection: $via, options: (routes.browserClosed ? [(routes.browserHome, routes.browserHome, Ink.amber)] : [])
                            + RemoteNewSessionSheet.subscriptions(routes))
                            .frame(maxWidth: .infinity, alignment: .leading)
                        if closed {
                            Text(l.t("маршрут закрыт сторожем: нет живого сервера в нужной стране", "the watcher closed this route: no live server in the right country"))
                                .font(.system(size: 12)).foregroundStyle(Ink.amber).padding(.horizontal, 4)
                        }
                    }
                }
                VStack(alignment: .leading, spacing: 6) {
                    TextField(l.t("Адрес", "Address"), text: $text, prompt: Text(l.t("адрес или запрос, можно оставить пустым", "address or search, can be left empty")))
                        .textFieldStyle(.plain)
                        .onSubmit { open() }
                        .padding(.horizontal, 14)
                        .frame(height: 32)
                        .background(Capsule().fill(Ink.field))
                        .overlay(Capsule().strokeBorder(bad ? Ink.redBorder : Ink.fieldBorder))
                    Text(l.t("сайты видят выход того Mac, у каждого маршрута свои cookie", "sites see that Mac's exit, each route keeps its own cookies"))
                        .font(.system(size: 11)).foregroundStyle(Ink.faint).padding(.horizontal, 4)
                }
            } else if loaded {
                Text(RemoteMacText.refusal("no-proxy", l)).font(.system(size: 12)).foregroundStyle(Ink.amber)
                    .fixedSize(horizontal: false, vertical: true)
            } else if error == nil {
                ProgressView().frame(maxWidth: .infinity, minHeight: 100)
            }
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Ink.red) }
            HStack(spacing: 8) {
                Spacer()
                PillButton(title: l.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Открыть  ↩", "Open  ↩"), prominent: true) { open() }.keyboardShortcut(.defaultAction).disabled(!ready)
            }
        }
        .padding(24)
        .frame(width: 520)
        .task {
            do {
                routes = try await session.projects().routes
                via = routes.flatMap { $0.defaults["browser"]?.mode == "ask" && $0.subs.count > 1 ? nil : $0.browserHome }
                loaded = true
            } catch RemoteMacError.refused(let code) {
                error = RemoteMacText.refusal(code, l)
            } catch {
                self.error = RemoteMacText.refusal("link", l)
            }
        }
    }

    private func open() {
        guard ready, let via else { return }
        let url = BrowserAddress.url(text), mac = session.mac
        dismiss()
        ProxyBrowser.shared.open(url, via: via, mac: mac)
    }
}

/// Новая сессия на другом Mac: запрос с файлами и переводом, маршрут через proxy того Mac или напрямую.
struct RemoteNewSessionSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: RemoteMacSession
    let initialProject: String?
    /// Ветка параллельной задачи: агент откроется в ее worktree.
    var branch: String?
    let l: L
    @State private var projects: [RemoteProject]?
    @State private var routes: RemoteRoutes?
    @State private var project = ""
    @State private var agent = "claude"
    @State private var resuming = false
    @State private var sessions: [RemoteSession]?
    @State private var picked: String?
    /// nil: там настроено спрашивать, и маршрут еще не выбран.
    @State private var route: RemoteRoute?
    @State private var model = ""
    @State private var prompt = ""
    @StateObject private var files: RemoteAttachments
    @ObservedObject private var mode = RemoteMacMode.shared
    @State private var dropping = false
    @FocusState private var promptFocused: Bool
    @State private var busy = false
    @State private var error: String?

    init(session: RemoteMacSession, initialProject: String?, branch: String? = nil, l: L) {
        self.session = session
        self.initialProject = initialProject
        self.branch = branch
        self.l = l
        _files = StateObject(wrappedValue: RemoteAttachments(session: session, place: .project(initialProject ?? "")))
    }

    /// Маршрут, с которым лист открывается: умолчание агента на том Mac. Без proxy там остается только напрямую, и его
    /// человек выбирает сам.
    static func startRoute(_ routes: RemoteRoutes?, agent: String, canDirect: Bool) -> RemoteRoute? {
        guard let routes else { return nil }
        if canDirect, routes.defaults[agent]?.mode == "direct" { return .direct }
        return initialRoute(routes, agent: agent).map(RemoteRoute.proxy)
    }

    /// Подписка, с которой открываются листы, где маршрут бывает только через proxy.
    static func initialRoute(_ routes: RemoteRoutes, agent: String) -> String? {
        guard let d = routes.defaults[agent] else { return "" }
        switch d.mode {
        case "ask": return nil
        case "proxy": return d.via.flatMap { v in routes.subs.contains { $0.name == v } ? v : nil } ?? ""
        default: return ""
        }
    }

    /// Маршруты того Mac для переключателя: каскад и подписки с их странами.
    static func options(_ routes: RemoteRoutes, _ l: L) -> [(String?, String, Color?)] {
        [("", l.t("Каскад", "Cascade") + (routes.cascadeExit.map { " " + $0 } ?? ""), Ink.teal)]
            + subscriptions(routes)
    }

    static func subscriptions(_ routes: RemoteRoutes) -> [(String?, String, Color?)] {
        routes.subs.map { ($0.name, $0.name + ($0.exit.map { " " + $0 } ?? ""), Ink.teal) }
    }

    private var routeOptions: [(RemoteRoute?, String, Color?)] {
        (routes.map { Self.options($0, l).map { ($0.0.map(RemoteRoute.proxy), $0.1, $0.2) } } ?? [])
            + (session.hello.canDirect ? [(.direct, l.directly, Ink.direct)] : [])
    }

    private var chosen: RemoteSession? { sessions?.first { $0.id == picked } }

    private var ready: Bool {
        guard !busy, session.connection == .online, !project.isEmpty else { return false }
        if resuming { return chosen.map { $0.tab != nil || route != nil } ?? false }
        return route != nil && files.allReady && (agent != "ori" || !model.isEmpty)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Text(l.newSession).font(.system(size: 17, weight: .semibold))
                Spacer(minLength: 8)
                Chip(background: Ink.tealChip, foreground: Ink.teal) {
                    Image(systemName: "desktopcomputer")
                    Text(session.mac.name).lineLimit(1).truncationMode(.middle)
                }
                .accessibilityLabel(l.t("Откроется на \(session.mac.name)", "Opens on \(session.mac.name)"))
            }
            if let projects {
                if resuming { sessionList } else { promptField }
                SessionWhereRow {
                    let picked = projects.first { $0.id == project }
                    if let branch {
                        SessionProjectLabel(name: (picked?.name ?? "") + " · " + branch) { RemoteProjectIcon(session: session, icon: picked?.icon) }
                    } else {
                        SessionProjectMenu(selection: $project, projects: projects.map { ($0.id, $0.name) }, l: l) {
                            RemoteProjectIcon(session: session, icon: picked?.icon)
                        }
                    }
                } agents: { wide in
                    // агента продолженной сессии меняет сама сессия
                    AgentCapsule(selection: $agent, agents: session.hello.agents, wide: wide, l: l).disabled(resuming).opacity(resuming ? 0.45 : 1)
                }
                if !resuming, let picked = LaunchSpec.Agent(rawValue: agent), picked.experimental {
                    Note(text: ExperimentalMark.note(picked, l)).padding(.horizontal, 14)
                }
                if !resuming && agent == "ori" {
                    HStack(spacing: 10) {
                        Text(l.t("Модель", "Model")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                        TextField("provider/model", text: $model).textFieldStyle(.roundedBorder)
                    }
                    .padding(.horizontal, 14)
                }
                if branch == nil {
                    SegmentedCapsule(selection: $resuming, options: [(false, l.startNew, nil), (true, l.resume, nil)])
                }
                VStack(alignment: .leading, spacing: 10) {
                    if !routeOptions.isEmpty { SegmentedCapsule(selection: $route, options: routeOptions).accessibilityLabel(l.route) }
                    if routes == nil {
                        Text(session.hello.canDirect
                             ? l.t("На том Mac не настроен proxy, сессию можно открыть только напрямую.", "The proxy isn't set up on that Mac, so a session can only open directly.")
                             : l.t("На том Mac не настроен proxy, а напрямую открывать сессии отсюда его версия Agentmeister не умеет. Обнови ее.",
                                   "The proxy isn't set up on that Mac, and its Agentmeister version can't open direct sessions from here. Update it."))
                            .font(.system(size: 12)).foregroundStyle(Ink.amber).padding(.horizontal, 14)
                    }
                    if routes != nil || route == .direct {
                        SessionRouteNote(direct: route == .direct, missing: route == nil, agent: LaunchSpec.Agent(rawValue: routeAgent) ?? .claude,
                                         warning: l.t("На \(session.mac.name) агент пойдет в сеть без proxy и без sandbox-exec.",
                                                      "On \(session.mac.name) the agent goes online without the proxy and without sandbox-exec."), l: l)
                    }
                }
            } else if error == nil {
                ProgressView().frame(maxWidth: .infinity, minHeight: 300)
            }
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Ink.red) }
            HStack(spacing: 8) {
                Spacer()
                PillButton(title: l.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Открыть вкладку  ⌘↩", "Open tab  ⌘↩"), prominent: true, busy: busy, action: open)
                    .keyboardShortcut(.return, modifiers: .command).disabled(!ready)
            }
        }
        .padding(24)
        .frame(width: 620)
        .task {
            do {
                let found = try await session.projects()
                routes = found.routes
                projects = found.projects
                project = found.projects.first { $0.id == initialProject }?.id ?? found.projects.first?.id ?? ""
                if !session.hello.agents.contains(agent) { agent = session.hello.agents.first ?? "claude" }
                model = session.hello.oriModel ?? ""
                resetRoute()
                if Demo.active, Demo.scene == "remote-mac-new-resume" { resuming = true }
                if Demo.active, Demo.scene == "remote-mac-new-direct" {
                    prompt = l.t("Сверь экран оплаты с макетом", "Compare the checkout screen with the mockup")
                    route = .direct
                }
            } catch {
                fail(error)
            }
        }
        .onChange(of: agent) { resetRoute() }
        .onChange(of: project) { files.place = .project(project) }
        .onDisappear { files.stop() }
        .task(id: [project, resuming ? "resume" : ""]) {
            guard resuming, !project.isEmpty else { return }
            sessions = nil
            picked = nil
            do { sessions = try await session.sessions(project: project) } catch { if !Task.isCancelled { fail(error) } }
        }
    }

    private var promptField: some View {
        SessionPromptBox(highlighted: dropping) {
            SessionPromptEditor(text: $prompt, placeholder: l.t("Что сделать в этой сессии", "What this session should do"))
                .focused($promptFocused)
                .acceptsPastedFiles(attach)
        } strip: {
            RemoteAttachmentStrip(files: files, l: l)
        } tools: {
            if session.hello.canNewFiles {
                PromptToolButton(title: l.t("Файлы", "Files"), icon: "paperclip") { files.pick(l) }
                    .help(l.t("Приложить файлы к запросу. Можно вставить по ⌘V или перетащить на поле", "Attach files to the prompt. You can also paste them with ⌘V or drop them on the field"))
            }
            Spacer(minLength: 8)
            if session.hello.canTranslate { TranslateFieldButton(text: $prompt, remote: session, requests: mode.translateNewRequests) }
        }
        .dropDestination(for: URL.self) { urls, _ in
            let urls = urls.filter(\.isFileURL)
            guard session.hello.canNewFiles, !urls.isEmpty else { return false }
            attach(urls)
            return true
        } isTargeted: { dropping = $0 && session.hello.canNewFiles }
        .onAppear { promptFocused = true }
    }

    /// Чей маршрут описывает строка под ним: у продолжения это агент выбранной сессии.
    private var routeAgent: String { resuming ? chosen?.agent ?? agent : agent }

    private func attach(_ urls: [URL]) {
        if session.hello.canNewFiles { files.add(urls) } else { error = RemoteMacText.refusal("unsupported", l) }
    }

    private var sessionList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 2) {
                if let sessions {
                    if sessions.isEmpty { Text(l.t("Сохраненных сессий нет", "No saved sessions")).font(.system(size: 12)).foregroundStyle(Ink.muted).padding(10) }
                    ForEach(sessions, id: \.id) { s in
                        Button { picked = s.id } label: {
                            HStack(spacing: 8) {
                                AgentBadge(agent: LaunchSpec.Agent(rawValue: s.agent), size: 16)
                                Text(s.title.isEmpty ? l.untitled : s.title).font(.system(size: 12)).lineLimit(1)
                                Spacer(minLength: 8)
                                Text(s.elsewhere ? l.t("открыта в другом окне", "open in another window") : s.tab != nil ? l.t("открыта", "open")
                                     : Date(timeIntervalSince1970: Double(s.at)).formatted(.dateTime.day().month().hour().minute().locale(l.locale)))
                                    .font(.system(size: 11)).foregroundStyle(Ink.faint)
                            }
                            .padding(.horizontal, 10)
                            .frame(height: 28)
                            .modifier(HoverFill(selected: picked == s.id, radius: 8))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(s.elsewhere)
                    }
                } else if error == nil {
                    ProgressView().controlSize(.small).padding(10)
                }
            }
            .padding(6)
        }
        // столько же, сколько поле запроса с кнопками: выбор "Продолжить" не двигает то, что ниже
        .frame(height: SessionPromptEditor.height + 58)
        .background(RoundedRectangle(cornerRadius: 16).fill(Ink.card))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(Ink.buttonBorder))
    }

    private func resetRoute() { route = Self.startRoute(routes, agent: agent, canDirect: session.hello.canDirect) }

    private func fail(_ e: Error) {
        if case RemoteMacError.refused(let code) = e { error = RemoteMacText.refusal(code, l) } else { error = RemoteMacText.refusal("link", l) }
    }

    private func open() {
        guard ready else { return }
        let text = RemoteAttachments.compose(prompt, paths: files.paths).trimmingCharacters(in: .whitespacesAndNewlines)
        let route = route ?? .standard
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let tab: String
                if resuming, let chosen {
                    // уже открытая вкладка отвечает собой, новый процесс не нужен
                    if let open = chosen.tab { tab = open } else { tab = try await session.resume(project: project, session: chosen, route: route) }
                } else if let branch {
                    switch try await session.openParallel(project: project, branch: branch, agent: agent, text: text, route: route, model: agent == "ori" ? model : nil) {
                    case .tab(let id): tab = id
                    case .reason(let why):
                        error = why
                        return
                    }
                } else {
                    tab = try await session.open(project: project, agent: agent, text: text, route: route, model: agent == "ori" ? model : nil)
                }
                RemoteMacMode.shared.opened(tab)
                dismiss()
            } catch {
                fail(error)
            }
        }
    }
}

// MARK: - Настройки

/// Строки других Mac, которыми управляет этот, в карточке "Устройства".
struct OtherMacRows: View {
    @ObservedObject private var mode = RemoteMacMode.shared
    @ObservedObject private var alerts = RemoteMacMode.shared.alerts
    @Environment(\.openWindow) private var openWindow
    let l: L
    @State private var forgetting: RemoteMac?
    @State private var renaming: RemoteMac?
    @State private var error: String?
    /// Mac, который сейчас просим убрать этот из списка, и тот, где запись осталась.
    @State private var leaving: String?
    @State private var kept: String?

    private func forget(_ mac: RemoteMac) {
        leaving = mac.id
        kept = nil
        error = nil
        Task {
            do {
                if try await !mode.disconnect(mac) { kept = mac.name }
            } catch {
                self.error = l.t("Не получилось сохранить список", "Couldn't save the list")
            }
            leaving = nil
        }
    }

    /// Главное окно могли закрыть, а лист сопряжения висит на нем.
    private func showMain() {
        openWindow(id: "main")
        Workspace.bringMainWindowForward()
    }

    /// Почему уведомления с этого Mac придут или не придут.
    private func alertText(_ mac: RemoteMac) -> String {
        if !mac.alertsOn { return l.t("уведомления выключены", "notifications off") }
        if alerts.outdated.contains(mac.id) { return l.t("для уведомлений обнови Agentmeister на нем", "update Agentmeister there to get notifications") }
        if mac.alertKey == nil { return l.t("уведомления включатся, когда окно перейдет к нему", "notifications start once the window switches to it") }
        if mode.mac?.id == mac.id { return l.t("открыт в окне", "open in the window") }
        switch alerts.states[mac.id] {
        case .listening: return l.t("уведомления приходят", "notifications are coming")
        case .offline(noAccess: true): return l.t("выключен, спит или отозвал доступ", "off, asleep or access revoked")
        case .offline: return l.t("нет связи, повтор через пару минут", "no connection, retrying in a couple of minutes")
        case .keyLost: return l.t("ключ уведомлений не открывается, перейди к нему еще раз", "the notification key doesn't open, switch to it again")
        case .connecting, nil: return l.t("подключается", "connecting")
        }
    }

    var body: some View {
        Group {
            if mode.listBroken {
                Text(l.t("Список Mac не читается, файл ~/.config/agentmeister/remote/macs.json", "The list of Macs can't be read, see ~/.config/agentmeister/remote/macs.json"))
                    .font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
            }
            ForEach(mode.macs) { mac in
                DeviceRow(icon: "display", title: mac.name, detail: l.t("этот Mac управляет им", "this Mac controls it") + " · " + (leaving == mac.id ? l.t("отключается…", "disconnecting…") : alertText(mac))) {
                    Button(l.t("Открыть", "Open")) {
                        mode.enter(mac)
                        showMain()
                    }
                    .buttonStyle(PillStyle(small: true)).disabled(mode.mac?.id == mac.id)
                    DotsMenu(help: l.t("Что сделать с \(mac.name)", "Actions for \(mac.name)")) {
                        Toggle(isOn: Binding(get: { mac.alertsOn }, set: { mode.setAlerts(mac, on: $0) })) {
                            Text(l.t("Уведомлять, когда агенту там нужен ответ", "Notify when an agent there needs an answer"))
                            Text(l.t("Ключ уведомлений открывается без Touch ID, и агенты этого Mac без песочницы могут прочитать их текст",
                                     "The notification key opens without Touch ID, so agents on this Mac outside the sandbox can read the text"))
                        }
                        Button { renaming = mac } label: { Label(l.t("Переименовать…", "Rename…"), systemImage: "pencil") }
                        Divider()
                        Button(role: .destructive) { forgetting = mac } label: { Label(l.t("Забыть…", "Forget…"), systemImage: "trash") }
                            .disabled(leaving != nil)
                    }
                }
            }
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Ink.red) }
            if let kept {
                Text(l.t("Здесь \(kept) забыт, но сам он об этом не узнал. Отзови этот Mac на нем: Настройки › Удаленный доступ.",
                         "\(kept) is forgotten here, but it doesn't know. Revoke this Mac there: Settings › Remote access."))
                    .font(.system(size: 12)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
        .sheet(item: $renaming) { mac in
            RenameDeviceSheet(current: mac.name, fallback: "", l: l) { name in
                do { try mode.rename(mac, to: name); return nil } catch { return l.t("Не получилось сохранить список", "Couldn't save the list") }
            }
        }
        .confirmationDialog(l.t("Забыть этот Mac?", "Forget this Mac?"),
                            isPresented: Binding(get: { forgetting != nil }, set: { if !$0 { forgetting = nil } }), presenting: forgetting) { mac in
            Button(l.t("Забыть", "Forget"), role: .destructive) {
                forget(mac)
            }
        } message: { mac in
            Text(l.t("Ключ удалится здесь, а \(mac.name) уберет этот Mac из своего списка, если он на связи. Для этого может понадобиться Touch ID.",
                     "The key is removed here, and \(mac.name) removes this Mac from its list if it's online. This may ask for Touch ID."))
        }
    }
}
