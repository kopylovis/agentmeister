import AppKit
import SwiftUI

/// Окно правки строки ввода агента (⌘E). Обычный текстовый редактор macOS вместо vim: мышь, ⌘A, ⌘Z, ⌘F, выделение.
/// Текст приходит из внешнего редактора агента (TerminalTab.editInput), в нем раскрыты вставки [Pasted text #N].
/// Готово (⌘↩) отдает текст агенту, Отмена (Esc) и закрытие окна оставляют ввод как был.
@MainActor
enum InputEditorWindow {
    private static var windows: [UUID: NSWindow] = [:]

    static func show(_ tab: TerminalTab) {
        if let window = windows[tab.id] {
            window.makeKeyAndOrderFront(nil)
            NSApp.activate()
            return
        }
        guard let editing = tab.inputEditing, let text = editing.text else { return }
        let l = L(ProxyBrowser.shared.lang)  // язык интерфейса, его держит и ProxyBrowser (Backend)
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 760, height: 540),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.title = l.t("Ввод", "Input") + " · " + tab.title
        window.minSize = NSSize(width: 420, height: 260)
        let delegate = Delegate(tab: tab)
        window.delegate = delegate
        delegates[tab.id] = delegate
        window.contentView = NSHostingView(rootView: InputEditorView(text: text, line: editing.line, l: l) { [weak tab] answer in
            tab?.answerInputEditing(answer)
            close(tab)
        })
        window.setFrameAutosaveName("InputEditor")
        if let parent = tab.view.window, !window.setFrameUsingName("InputEditor") || !parent.frame.intersects(window.frame) {
            window.setFrameOrigin(NSPoint(x: parent.frame.midX - window.frame.width / 2,
                                          y: parent.frame.midY - window.frame.height / 2))
        }
        windows[tab.id] = window
        window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    static func close(_ tab: TerminalTab?) {
        guard let tab, let window = windows.removeValue(forKey: tab.id) else { return }
        delegates[tab.id] = nil
        window.delegate = nil
        window.close()
    }

    private static var delegates: [UUID: Delegate] = [:]

    /// Красная кнопка закрывает окно как Отмена.
    private final class Delegate: NSObject, NSWindowDelegate {
        weak var tab: TerminalTab?
        init(tab: TerminalTab) { self.tab = tab }

        func windowWillClose(_ notification: Notification) {
            MainActor.assumeIsolated {
                guard let tab else { return }
                InputEditorWindow.windows[tab.id] = nil
                InputEditorWindow.delegates[tab.id] = nil
                tab.answerInputEditing(nil)
            }
        }
    }
}

struct InputEditorView: View {
    @State var text: String
    let line: Int?
    let l: L
    /// Новый текст или nil при отмене.
    let done: (String?) -> Void

    var body: some View {
        VStack(spacing: 0) {
            InputTextView(text: $text, line: line) { done(nil) }
            Divider()
            HStack(spacing: 8) {
                Text(l.t("Вставки раскрыты целиком, правки в них сохранятся", "Pastes are shown in full, edits to them are kept"))
                    .font(.system(size: 12))
                    .foregroundStyle(Ink.muted)
                    .lineLimit(1)
                Spacer(minLength: 12)
                PillButton(title: l.t("Отмена", "Cancel")) { done(nil) }
                    .keyboardShortcut(.cancelAction)
                PillButton(title: l.t("Готово", "Done"), prominent: true) { done(text) }
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("⌘↩")
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
        }
        .foregroundStyle(Ink.text)
    }
}

/// NSTextView для простого текста: без автозамены кавычек, тире и слов, с панелью поиска и отменой.
struct InputTextView: NSViewRepresentable {
    @Binding var text: String
    let line: Int?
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
        // курсор там же, где он был в агенте: в начале той строки, иначе в конце текста
        let caret = line.map { Self.offset(ofLine: $0, in: text) } ?? (text as NSString).length
        DispatchQueue.main.async {
            view.window?.makeFirstResponder(view)
            view.setSelectedRange(NSRange(location: caret, length: 0))
            view.scrollRangeToVisible(NSRange(location: caret, length: 0))
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {}

    /// Смещение начала строки с номером line (с 1) в UTF-16, как его ждет NSTextView.
    static func offset(ofLine line: Int, in text: String) -> Int {
        let string = text as NSString
        var location = 0
        for _ in 1..<max(1, line) {
            let next = string.range(of: "\n", range: NSRange(location: location, length: string.length - location))
            guard next.location != NSNotFound else { return string.length }
            location = next.location + 1
        }
        return location
    }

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
