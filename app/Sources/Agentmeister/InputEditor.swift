import AppKit
import Quartz
import SwiftUI

/// Окно правки строки ввода агента (⌘E). Обычный текстовый редактор macOS вместо vim: мышь, ⌘A, ⌘Z, ⌘F, выделение.
/// Текст приходит из редактора агента (TerminalTab.editInput), в нем раскрыты вставки [Pasted text #N]. Агент окно
/// не ждет и работает дальше. Готово (⌘↩) отдает текст агенту вторым заходом, Отмена (Esc) и закрытие окна ничего
/// в агенте не меняют. Если текст в окне поправили, перед Отменой и закрытием окна вопрос: правка иначе пропала бы молча.
@MainActor
enum InputEditorWindow {
    private static var windows: [UUID: NSWindow] = [:]
    private static var models: [UUID: InputEditorModel] = [:]

    /// ⌘⇧T из меню, когда впереди окно правки: переводит в нем, а не строку ввода вкладки. false, если оно не впереди.
    static func translateInKeyWindow() -> Bool {
        guard let (id, _) = windows.first(where: { $0.value.isKeyWindow }), let model = models[id] else { return false }
        model.translate()
        return true
    }

    static func isOpen(_ tab: TerminalTab) -> Bool { windows[tab.id] != nil }

    /// Поднять уже открытое окно вкладки. false, если его нет.
    static func raise(_ tab: TerminalTab) -> Bool {
        guard let window = windows[tab.id] else { return false }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }

    @discardableResult
    static func open(_ tab: TerminalTab, text: String) -> InputEditorModel? {
        if raise(tab) { return models[tab.id] }
        let l = L(ProxyBrowser.shared.lang)  // язык интерфейса, его держит и ProxyBrowser (Backend)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = l.t("Ввод", "Input") + " · " + tab.title
        window.minSize = NSSize(width: 420, height: 260)
        let id = tab.id
        let model = InputEditorModel(tab: tab, text: text, l: l) { close(id) }
        models[id] = model
        window.contentView = NSHostingView(rootView: InputEditorView(model: model, l: l))
        window.setFrameAutosaveName("InputEditor")
        if let parent = tab.view.window, !window.setFrameUsingName("InputEditor") || !parent.frame.intersects(window.frame) {
            window.setFrameOrigin(NSPoint(x: parent.frame.midX - window.frame.width / 2,
                                          y: parent.frame.midY - window.frame.height / 2))
        }
        let delegate = Delegate(id: id)
        window.delegate = delegate
        delegates[id] = delegate
        windows[id] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return model
    }

    static func close(_ id: UUID) {
        delegates[id] = nil
        models[id] = nil
        guard let window = windows.removeValue(forKey: id) else { return }
        window.delegate = nil
        window.close()
    }

    /// Можно ли выйти из приложения. Выход закрывает окна, не спрашивая их, поэтому о каждой правке вопрос здесь: окно
    /// с ней выходит вперед, и отказ оставляет приложение открытым.
    static func mayQuit() -> Bool {
        for (id, model) in models where model.edited {
            if let window = windows[id] {
                if window.isMiniaturized { window.deminiaturize(nil) }
                window.makeKeyAndOrderFront(nil)
            }
            if !model.mayDiscard(quitting: true) { return false }
        }
        return true
    }

    private static var delegates: [UUID: Delegate] = [:]

    private final class Delegate: NSObject, NSWindowDelegate {
        let id: UUID
        init(id: UUID) { self.id = id }

        /// Крестик окна: поправленный текст без вопроса не выбрасываем.
        func windowShouldClose(_ sender: NSWindow) -> Bool {
            MainActor.assumeIsolated { InputEditorWindow.models[id]?.mayDiscard() ?? true }
        }

        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated {
                InputEditorWindow.windows[id] = nil
                InputEditorWindow.delegates[id] = nil
                InputEditorWindow.models[id] = nil
            }
        }
    }
}

/// Текст окна и ответ агента на Готово.
@MainActor
final class InputEditorModel: ObservableObject {
    enum Issue: Equatable {
        /// Ввод в агенте поменяли, пока окно было открыто: его текст сейчас.
        case changed(String)
        /// Ctrl+G не открыл редактор: на экране диалог или меню, агент не запущен.
        case notTaken
        case failed(String)
    }

    weak var tab: TerminalTab?
    /// Поле окна: перевод правит его через undo, как правку руками.
    weak var textView: NSTextView?
    @Published var text: String
    @Published var issue: Issue?
    @Published var busy = false
    @Published var translating = false
    /// Почему перевод не вышел, пару секунд на месте кнопки.
    @Published var translateFailure: String?
    /// Подсветка поля и ее режим: язык текста выбирают в ряду инструментов.
    let highlight = InputHighlight.Delegate()
    @Published var mode: InputHighlight.Mode = .auto {
        didSet {
            highlight.mode = mode
            if let storage = textView?.textStorage { InputHighlight.apply(to: storage, mode: mode) }
        }
    }
    /// Превью Markdown справа от текста, выбор помнится между окнами.
    @Published var preview = UserDefaults.standard.bool(forKey: "inputEditorPreview") {
        didSet { UserDefaults.standard.set(preview, forKey: "inputEditorPreview") }
    }
    /// Номера строк слева от текста, выбор помнится между окнами.
    @Published var lineNumbers = UserDefaults.standard.bool(forKey: "inputEditorLineNumbers") {
        didSet { UserDefaults.standard.set(lineNumbers, forKey: "inputEditorLineNumbers") }
    }
    /// Подсказка после формата справа в ряду инструментов, warn красит ее как предупреждение.
    @Published var notice: (text: String, warn: Bool)?
    let l: L
    /// Файл картинки [Image #N] из вкладки: по нему поле показывает миниатюру.
    let imageFile: (Int) -> URL?
    /// Шрифт и цвет простого текста поля: с ними встает текст из перевода и формата.
    static let textAttributes: [NSAttributedString.Key: Any] = [
        .font: NSFont.monospacedSystemFont(ofSize: 13, weight: .regular), .foregroundColor: NSColor.textColor,
    ]
    /// Текст ввода, каким его отдал агент. Его агент сверяет перед заменой.
    private let original: String
    private let close: () -> Void

    init(tab: TerminalTab, text: String, l: L, imageFile: ((Int) -> URL?)? = nil, close: @escaping () -> Void) {
        self.tab = tab
        self.text = text
        self.l = l
        self.imageFile = imageFile ?? { [weak tab] number in tab?.view.pastedImageFile(number) }
        original = text
        self.close = close
    }

    /// Перевести выделение, а без него весь текст, через agentmeister translate text, как кнопка у поля первого
    /// запроса. Перевод встает на место оригинала одной правкой, ⌘Z ее отменяет.
    func translate() {
        guard !translating, let view = textView, let storage = view.textStorage else { return }
        let whole = NSRange(location: 0, length: storage.length)
        let range = view.selectedRange().length > 0 ? view.selectedRange() : whole
        let source = InputImages.plain(storage, range: range)
        guard TranslateFieldButton.needsTranslation(source) else {
            fail(l.t("Переводить нечего: нет нелатинских букв", "Nothing to translate: no non-Latin letters"))
            return
        }
        translating = true
        translateFailure = nil
        let route = tab?.spec.routeKey ?? "vps"
        Task {
            let r = await Backend.translate(source, route: route)
            translating = false
            // пока шел перевод, этот кусок поправили руками: перевод старого текста не ставим
            guard let view = textView, let storage = view.textStorage, NSMaxRange(range) <= storage.length,
                  InputImages.plain(storage, range: range) == source else { return }
            guard r.ok, !r.text.isEmpty else {
                fail(r.text.isEmpty ? l.t("Перевод не удался", "Translation failed") : r.text)
                return
            }
            // просьба отвечать на твоем языке нужна в конце сообщения, а не посреди выделенного куска
            let english = range == whole ? r.text : Self.withoutReplyNote(r.text)
            replace(range, with: english, in: view)
        }
    }

    /// Правка поля одной операцией: ⌘Z возвращает как было, новый текст остается выделенным.
    private func replace(_ range: NSRange, with text: String, in view: NSTextView) {
        // [Image #N] в новом тексте снова миниатюры
        let piece = InputImages.attributed(text, attributes: Self.textAttributes, file: imageFile)
        guard view.shouldChangeText(in: range, replacementString: piece.string) else { return }
        view.textStorage?.replaceCharacters(in: range, with: piece)
        view.didChangeText()
        view.setSelectedRange(NSRange(location: range.location, length: piece.length))
        view.scrollRangeToVisible(view.selectedRange())
    }

    enum FormatAction { case pretty, compact, fence }

    /// Формат выделения, а без него блока у курсора (TextFormat).
    func format(_ action: FormatAction) {
        guard let view = textView, let storage = view.textStorage else { return }
        let text = view.string, selection = view.selectedRange()
        let sub = { (r: NSRange) in InputImages.plain(storage, range: r) }
        var result: (NSRange, String)?
        switch action {
        case .pretty:
            if let r = TextFormat.target(text, selection: selection, kind: .json), let out = TextFormat.json(sub(r), pretty: true) {
                result = (r, out)
            } else if let r = TextFormat.target(text, selection: selection, kind: .xml), let out = TextFormat.xml(sub(r)) {
                result = (r, out)
            }
        case .compact:
            if let r = TextFormat.target(text, selection: selection, kind: .json), let out = TextFormat.json(sub(r), pretty: false) {
                result = (r, out)
            }
        case .fence:
            if let r = TextFormat.fenceTarget(text, selection: selection) { result = (r, TextFormat.fenced(sub(r))) }
        }
        guard let (range, out) = result else {
            show(action == .fence ? l.t("Нечего обернуть: выдели текст", "Nothing to wrap: select some text")
                 : action == .compact ? l.t("Не нашел JSON: выдели его или поставь курсор внутрь", "No JSON here: select it or put the cursor inside")
                 : l.t("Не нашел JSON или XML: выдели блок или поставь курсор внутрь", "No JSON or XML here: select it or put the cursor inside"),
                 warn: true)
            return
        }
        guard out != sub(range) else {
            show(l.t("Уже в таком виде", "Already like that"), warn: false)
            return
        }
        replace(range, with: out, in: view)
        // Claude Code сворачивает обратно только вставки, текст которых не менялся
        show(action == .fence ? l.t("Обернуто в блок кода, ⌘Z отменит", "Wrapped in a code block, ⌘Z undoes it")
             : l.t("Если это была вставка, она вернется в ввод текстом, а не [Pasted text]",
                   "If this was a paste, it goes back into the input as text, not [Pasted text]"), warn: false)
    }

    private func show(_ text: String, warn: Bool) {
        notice = (text, warn)
        DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
            if self?.notice?.text == text { self?.notice = nil }
        }
    }

    nonisolated static func withoutReplyNote(_ text: String) -> String {
        text.replacing(#/\s*\(Reply in [A-Za-z ]+\.\)\s*$/#, with: "")
    }

    private func fail(_ why: String) {
        translateFailure = why
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            if self?.translateFailure == why { self?.translateFailure = nil }
        }
    }

    /// Строки, знаки и примерные токены. Кириллица и другие нелатинские буквы дают примерно токен на два знака,
    /// латиница и код на четыре.
    nonisolated static func stats(_ text: String) -> (lines: Int, chars: Int, tokens: Int) {
        var lines = 1, chars = 0, wide = 0
        for scalar in text.unicodeScalars {
            if scalar == "\n" { lines += 1 }
            if scalar.value > 0x24F { wide += 1 }
        }
        chars = text.count
        return (lines, chars, Int((Double(wide) / 2 + Double(text.unicodeScalars.count - wide) / 4).rounded()))
    }

    func apply(force: Bool = false) {
        guard !busy else { return }
        guard let tab, tab.running else {
            issue = .notTaken
            return
        }
        busy = true
        tab.callInputEditor(["mode": "write", "original": original, "text": text, "force": force]) { [weak self] status in
            guard let self else { return }
            self.busy = false
            guard let status else {
                self.issue = .notTaken
                return
            }
            if status["ok"] as? Bool == true {
                self.close()
            } else if status["conflict"] as? Bool == true {
                self.issue = .changed(status["text"] as? String ?? "")
            } else {
                self.issue = .failed(status["error"] as? String ?? "")
            }
        }
    }

    /// Текст в окне поправили: Отмена и крестик выбросили бы правку.
    var edited: Bool { text != original }

    /// Показать вопрос о правке. Тесты подставляют свой ответ.
    static var present: (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }

    /// Можно ли закрыть окно без Готово: правки нет или ее согласились выбросить. quitting: закрывается все приложение.
    func mayDiscard(quitting: Bool = false) -> Bool {
        guard edited else { return true }
        let alert = NSAlert()
        alert.messageText = l.t("Выбросить правку?", "Discard your edits?")
        alert.informativeText = quitting
            ? l.t("Agentmeister закрывается, а поправленный текст из окна ввода агенту еще не отдан. Вернуть его будет нельзя.",
                  "Agentmeister is about to quit, and the text you edited in the input window hasn't gone to the agent yet. It can't be brought back.")
            : l.t("Текст в окне поправлен. Ввод в агенте останется прежним.",
                  "The text here was edited. The agent's input stays as it was.")
        alert.addButton(withTitle: l.t("Править дальше", "Keep editing"))
        alert.addButton(withTitle: l.t("Выбросить", "Discard"))
        return Self.present(alert) == .alertSecondButtonReturn
    }

    func cancel() { if mayDiscard() { close() } }
}

struct InputEditorView: View {
    @ObservedObject var model: InputEditorModel
    let l: L

    var body: some View {
        VStack(spacing: 0) {
            if let issue = model.issue {
                banner(issue)
                Divider()
            }
            toolbar
            Divider()
            HStack(spacing: 0) {
                InputTextView(text: $model.text, model: model) { model.cancel() }
                    .frame(maxWidth: .infinity)
                if model.preview {
                    Divider()
                    MarkdownPreview(text: model.text, l: l).frame(maxWidth: .infinity)
                        .environment(\.textOrigin, model.tab?.spec.textOrigin ?? .here)
                }
            }
            Divider()
            HStack(spacing: 8) {
                let s = InputEditorModel.stats(model.text)
                Text(l.t("\(s.lines.formatted()) стр · \(s.chars.formatted()) зн · ≈\(s.tokens.formatted()) ток.",
                         "\(s.lines.formatted()) lines · \(s.chars.formatted()) chars · ≈\(s.tokens.formatted()) tokens"))
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(Ink.muted)
                    .lineLimit(1)
                    .help(l.t("Токены приблизительно: кириллица примерно два знака на токен, латиница четыре",
                              "Tokens are an estimate: about two characters per token for Cyrillic, four for Latin"))
                Spacer(minLength: 12)
                PillButton(title: l.t("Отмена", "Cancel")) { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Готово", "Done"), prominent: true, busy: model.busy) { model.apply() }
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("⌘↩")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .foregroundStyle(Ink.text)
    }

    /// Ряд инструментов над текстом. Кнопка в виде капсулы, как "Перевести" у поля первого запроса.
    private var toolbar: some View {
        HStack(spacing: 8) {
            Button { model.translate() } label: {
                HStack(spacing: 5) {
                    if model.translating {
                        ProgressView().controlSize(.mini)
                    } else {
                        Image(systemName: model.translateFailure == nil ? "character.bubble" : "exclamationmark.triangle.fill")
                    }
                    Text(model.translateFailure == nil ? l.t("Перевести", "Translate") : l.t("Не перевел", "Not translated"))
                    Text(ShortcutStore.shared.label(.translateInput)).opacity(0.6)
                }
                .font(.system(size: 12))
                .foregroundStyle(model.translateFailure == nil ? Ink.text2 : Ink.amber)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(Capsule().fill(Ink.chip))
                .contentShape(Capsule())
            }
            .buttonStyle(.hoverCapsule(.overlay))
            .fixedSize()
            .disabled(model.translating)
            .help(model.translateFailure ?? l.t("Перевести на английский выделенное, а без выделения весь текст",
                                                "Translate the selection to English, or the whole text without one"))
            Menu {
                Button(l.t("Форматировать JSON или XML", "Format JSON or XML")) { model.format(.pretty) }
                    .keyboardShortcut("f", modifiers: [.command, .shift])
                Button(l.t("JSON в одну строку", "JSON on one line")) { model.format(.compact) }
                    .keyboardShortcut("f", modifiers: [.command, .shift, .option])
                Divider()
                Button(l.t("Обернуть в блок кода ```", "Wrap in a ``` code block")) { model.format(.fence) }
                    .keyboardShortcut("k", modifiers: [.command, .shift])
            } label: {
                // отступы и фон внутри ярлыка: тогда нажимается и подсвечивается вся капсула, а не только надпись
                HStack(spacing: 5) {
                    Image(systemName: "curlybraces")
                    Text(l.t("Формат", "Format"))
                }
                .font(.system(size: 12))
                .foregroundStyle(Ink.text2)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(Capsule().fill(Ink.chip))
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.hoverCapsule(.overlay))
            .fixedSize()
            .help(l.t("Выделенное, а без выделения блок у курсора", "The selection, or the block at the cursor without one"))
            Button { model.lineNumbers.toggle() } label: {
                Image(systemName: "list.number")
                    .font(.system(size: 12))
                    .foregroundStyle(model.lineNumbers ? Ink.teal : Ink.text2)
                    .frame(width: 30, height: 26)
                    .background(Capsule().fill(model.lineNumbers ? Ink.tealChip : Ink.chip))
                    .contentShape(Capsule())
            }
            .buttonStyle(.hoverCapsule(.overlay))
            .help(model.lineNumbers ? l.t("Скрыть номера строк", "Hide line numbers") : l.t("Показать номера строк", "Show line numbers"))
            .accessibilityLabel(l.t("Номера строк", "Line numbers"))
            Menu {
                Picker(l.t("Подсветка", "Highlighting"), selection: $model.mode) {
                    ForEach(InputHighlight.Mode.allCases) { Text($0.title(l)).tag($0) }
                }
                .pickerStyle(.inline)
            } label: {
                // отступы и фон внутри ярлыка: тогда нажимается и подсвечивается вся капсула, а не только надпись
                HStack(spacing: 5) {
                    Image(systemName: "paintbrush.pointed")
                    Text(model.mode.title(l))
                }
                .font(.system(size: 12))
                .foregroundStyle(Ink.text2)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(Capsule().fill(Ink.chip))
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .buttonStyle(.hoverCapsule(.overlay))
            .fixedSize()
            .help(l.t("Язык текста для подсветки", "The text's language for highlighting"))
            Button { model.preview.toggle() } label: {
                HStack(spacing: 5) {
                    Image(systemName: "eye")
                    Text(l.t("Превью", "Preview"))
                }
                .font(.system(size: 12))
                .foregroundStyle(model.preview ? Ink.teal : Ink.text2)
                .padding(.horizontal, 11)
                .frame(height: 26)
                .background(Capsule().fill(model.preview ? Ink.tealChip : Ink.chip))
                .contentShape(Capsule())
            }
            .buttonStyle(.hoverCapsule(.overlay))
            .fixedSize()
            .help(l.t("Превью Markdown справа от текста", "A Markdown preview next to the text"))
            Spacer(minLength: 12)
            Text(model.notice?.text ?? l.t("Вставки раскрыты целиком, агент работает дальше", "Pastes are shown in full, the agent keeps working"))
                .font(.system(size: 11))
                .foregroundStyle(model.notice?.warn == true ? Ink.amber : model.notice != nil ? Ink.muted : Ink.faint)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        // сочетания пунктов меню работают и при закрытом меню
        .background {
            Group {
                Button("") { model.format(.pretty) }.keyboardShortcut("f", modifiers: [.command, .shift])
                Button("") { model.format(.compact) }.keyboardShortcut("f", modifiers: [.command, .shift, .option])
                Button("") { model.format(.fence) }.keyboardShortcut("k", modifiers: [.command, .shift])
            }
            .opacity(0)
            .frame(width: 0, height: 0)
            .accessibilityHidden(true)
        }
    }

    private func banner(_ issue: InputEditorModel.Issue) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(Ink.amber)
            Text(message(issue)).font(.system(size: 12)).fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if case .changed = issue {
                PillButton(title: l.t("Заменить все равно", "Replace anyway"), small: true) { model.apply(force: true) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func message(_ issue: InputEditorModel.Issue) -> String {
        switch issue {
        case .changed:
            return l.t("Ввод в агенте изменился, пока окно было открыто. Готово его не заменило.",
                       "The agent's input changed while the window was open. Done didn't replace it.")
        case .notTaken:
            return l.t("Агент не принял текст: на экране диалог или меню, или идет перевод. Закрой их и нажми Готово еще раз.",
                       "The agent didn't take the text: a dialog or menu is on screen, or a translation is running. Close it and press Done again.")
        case .failed(let error):
            return l.t("Не вышло вернуть текст", "Couldn't put the text back") + (error.isEmpty ? "" : ": " + error)
        }
    }
}

/// NSTextView для простого текста: без автозамены кавычек, тире и слов, с панелью поиска и отменой.
struct InputTextView: NSViewRepresentable {
    @Binding var text: String
    let model: InputEditorModel
    let cancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        // TextKit 1: клик по миниатюре приходит делегату как клик по вложению
        let view = PlainTextView(usingTextLayoutManager: false)
        view.cancel = cancel
        view.isRichText = false
        view.importsGraphics = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.smartInsertDeleteEnabled = false
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.textColor = .textColor
        view.backgroundColor = .textBackgroundColor
        view.textContainerInset = NSSize(width: 12, height: 12)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.widthTracksTextView = true
        view.textContainer?.containerSize = NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        // подсветка до текста: первая же запись в поле его раскрасит
        view.textStorage?.delegate = model.highlight
        view.textStorage?.setAttributedString(InputImages.attributed(text, attributes: InputEditorModel.textAttributes,
                                                                     file: model.imageFile))
        view.typingAttributes = InputEditorModel.textAttributes
        view.delegate = context.coordinator
        model.textView = view
        scroll.documentView = view
        scroll.verticalRulerView = LineNumberRuler(textView: view, scrollView: scroll)
        scroll.hasVerticalRuler = true
        scroll.rulersVisible = model.lineNumbers
        // курсор в конце текста, как в строке ввода после набора
        let caret = view.textStorage?.length ?? 0
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: caret, length: 0))
            view.scrollRangeToVisible(NSRange(location: caret, length: 0))
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        if scroll.rulersVisible != model.lineNumbers { scroll.rulersVisible = model.lineNumbers }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let parent: InputTextView
        init(_ parent: InputTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView, let storage = view.textStorage else { return }
            parent.text = InputImages.plain(storage)
        }

        /// Клик по миниатюре открывает картинку в Quick Look.
        func textView(_ textView: NSTextView, clickedOn cell: any NSTextAttachmentCellProtocol, in cellFrame: NSRect,
                      at charIndex: Int) {
            guard let view = textView as? PlainTextView,
                  let attachment = textView.textStorage?.attribute(.attachment, at: charIndex, effectiveRange: nil)
                    as? InputImages.Attachment else { return }
            view.preview(attachment.url)
        }
    }

    /// Esc в NSTextView по умолчанию предлагает дополнения слов, здесь он отменяет правку.
    final class PlainTextView: NSTextView, QLPreviewPanelDataSource {
        var cancel: (() -> Void)?
        override func cancelOperation(_ sender: Any?) { cancel?() }

        /// ⌘C, вырезание и перетаскивание берут текст, где миниатюры снова [Image #N].
        override func writeSelection(to pboard: NSPasteboard, types: [NSPasteboard.PasteboardType]) -> Bool {
            guard let storage = textStorage else { return false }
            let text = selectedRanges.map { InputImages.plain(storage, range: $0.rangeValue) }.joined(separator: "\n")
            guard !text.isEmpty else { return false }
            pboard.clearContents()
            return pboard.setString(text, forType: .string)
        }

        private var previewURL: URL?

        func preview(_ url: URL) {
            previewURL = url
            guard let panel = QLPreviewPanel.shared() else { return }
            if panel.isVisible, panel.dataSource === self { panel.reloadData() } else { panel.makeKeyAndOrderFront(nil) }
        }

        override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool { previewURL != nil }

        override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
            panel.dataSource = self
            panel.reloadData()
        }

        override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
            panel.dataSource = nil
            previewURL = nil
        }

        func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int { previewURL == nil ? 0 : 1 }

        func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! { previewURL as NSURL? }
    }
}
