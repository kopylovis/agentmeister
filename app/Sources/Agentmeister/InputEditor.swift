import AppKit
import SwiftUI

/// Окно правки строки ввода агента (⌘E). Обычный текстовый редактор macOS вместо vim: мышь, ⌘A, ⌘Z, ⌘F, выделение.
/// Текст приходит из редактора агента (TerminalTab.editInput), в нем раскрыты вставки [Pasted text #N]. Агент окно
/// не ждет и работает дальше. Готово (⌘↩) отдает текст агенту вторым заходом, Отмена (Esc) и закрытие окна ничего
/// в агенте не меняют.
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

    /// Поднять уже открытое окно вкладки. false, если его нет.
    static func raise(_ tab: TerminalTab) -> Bool {
        guard let window = windows[tab.id] else { return false }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
        return true
    }

    static func open(_ tab: TerminalTab, text: String) {
        if raise(tab) { return }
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
    }

    static func close(_ id: UUID) {
        delegates[id] = nil
        models[id] = nil
        guard let window = windows.removeValue(forKey: id) else { return }
        window.delegate = nil
        window.close()
    }

    private static var delegates: [UUID: Delegate] = [:]

    private final class Delegate: NSObject, NSWindowDelegate {
        let id: UUID
        init(id: UUID) { self.id = id }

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
    let l: L
    /// Текст ввода, каким его отдал агент. Его агент сверяет перед заменой.
    private let original: String
    private let close: () -> Void

    init(tab: TerminalTab, text: String, l: L, close: @escaping () -> Void) {
        self.tab = tab
        self.text = text
        self.l = l
        original = text
        self.close = close
    }

    /// Перевести выделение, а без него весь текст, через agentmeister translate text, как кнопка у поля первого
    /// запроса. Перевод встает на место оригинала одной правкой, ⌘Z ее отменяет.
    func translate() {
        guard !translating, let view = textView else { return }
        let whole = NSRange(location: 0, length: (view.string as NSString).length)
        let range = view.selectedRange().length > 0 ? view.selectedRange() : whole
        let source = (view.string as NSString).substring(with: range)
        guard TranslateFieldButton.needsTranslation(source) else {
            fail(l.t("Переводить нечего: нет нелатинских букв", "Nothing to translate: no non-Latin letters"))
            return
        }
        translating = true
        translateFailure = nil
        Task {
            let r = await Task.detached(priority: .userInitiated) { Backend.runWithInput(["translate", "text"], input: source) }.value
            translating = false
            // пока шел перевод, этот кусок поправили руками: перевод старого текста не ставим
            guard let view = textView, NSMaxRange(range) <= (view.string as NSString).length,
                  (view.string as NSString).substring(with: range) == source else { return }
            guard r.ok, !r.text.isEmpty else {
                fail(r.text.isEmpty ? l.t("Перевод не удался", "Translation failed") : r.text)
                return
            }
            // просьба отвечать на твоем языке нужна в конце сообщения, а не посреди выделенного куска
            let english = range == whole ? r.text : Self.withoutReplyNote(r.text)
            guard view.shouldChangeText(in: range, replacementString: english) else { return }
            view.textStorage?.replaceCharacters(in: range, with: english)
            view.didChangeText()
            view.setSelectedRange(NSRange(location: range.location, length: (english as NSString).length))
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

    func cancel() { close() }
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
            InputTextView(text: $model.text, model: model) { model.cancel() }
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
            Spacer(minLength: 12)
            Text(l.t("Вставки раскрыты целиком, агент работает дальше", "Pastes are shown in full, the agent keeps working"))
                .font(.system(size: 11))
                .foregroundStyle(Ink.faint)
                .lineLimit(1)
                .truncationMode(.tail)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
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
        let view = PlainTextView()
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
        view.string = text
        view.delegate = context.coordinator
        model.textView = view
        scroll.documentView = view
        // курсор в конце текста, как в строке ввода после набора
        let caret = (text as NSString).length
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: caret, length: 0))
            view.scrollRangeToVisible(NSRange(location: caret, length: 0))
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    final class Coordinator: NSObject, NSTextViewDelegate {
        let parent: InputTextView
        init(_ parent: InputTextView) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            parent.text = view.string
        }
    }

    /// Esc в NSTextView по умолчанию предлагает дополнения слов, здесь он отменяет правку.
    final class PlainTextView: NSTextView {
        var cancel: (() -> Void)?
        override func cancelOperation(_ sender: Any?) { cancel?() }
    }
}
