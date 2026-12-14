import AppKit
import SwiftUI

/// Окно правки строки ввода агента (⌘E). Обычный текстовый редактор macOS вместо vim: мышь, ⌘A, ⌘Z, ⌘F, выделение.
/// Текст приходит из редактора агента (TerminalTab.editInput), в нем раскрыты вставки [Pasted text #N]. Агент окно
/// не ждет и работает дальше. Готово (⌘↩) отдает текст агенту вторым заходом, Отмена (Esc) и закрытие окна ничего
/// в агенте не меняют.
@MainActor
enum InputEditorWindow {
    private static var windows: [UUID: NSWindow] = [:]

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
        let model = InputEditorModel(tab: tab, text: text) { close(id) }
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
    @Published var text: String
    @Published var issue: Issue?
    @Published var busy = false
    /// Текст ввода, каким его отдал агент. Его агент сверяет перед заменой.
    private let original: String
    private let close: () -> Void

    init(tab: TerminalTab, text: String, close: @escaping () -> Void) {
        self.tab = tab
        self.text = text
        original = text
        self.close = close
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
            InputTextView(text: $model.text) { model.cancel() }
            Divider()
            HStack(spacing: 8) {
                Text(l.t("Вставки раскрыты целиком. Агент работает дальше, текст уйдет по Готово",
                         "Pastes are shown in full. The agent keeps working, the text goes back on Done"))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.muted)
                    .lineLimit(1)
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
