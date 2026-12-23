import AppKit
import SwiftUI

/// Вопрос перед действием, один вид на все приложение: значок Agentmeister, короткий заголовок, пояснение и две кнопки
/// в ряд. Отмена слева, действие справа и цветное: синее обычное, красное, если что-то пропадет или снимается защита.
/// Окно свое, а не NSAlert: тот сам решает, какая кнопка слева, и ставит длинные русские подписи одну под другой.
/// Enter ничего не нажимает: вопрос появляется и по ошибке, а печатают в этот момент в терминал. Esc отменяет.
struct Question: Equatable {
    var title: String
    var text: String
    var button: String
    var destructive = false
    /// Подпись отмены, когда это не просто «Отмена».
    var cancel: String?
    /// Галочка под текстом.
    var option: String?

    @MainActor func ask() -> Bool { askWithOption().agreed }

    /// Ответ и стоит ли галочка.
    @MainActor func askWithOption() -> (agreed: Bool, option: Bool) {
        let panel = QuestionPanel(self)
        panel.show()
        NSApp.runModal(for: panel)
        panel.orderOut(nil)
        return (panel.answer == true, panel.option)
    }

    /// Открыть вопрос, когда закончится нынешнее событие: меню, палитра и всплывающее окно успевают закрыться. Через
    /// цикл событий, а не DispatchQueue.main: вопрос ждет ответа внутри своего блока, и главная очередь стояла бы вместе
    /// с ним. Терминалы тогда не рисуются, а телефон ждет, пока кто-нибудь подойдет к Mac.
    /// Вопросы открываются по одному, следующий ждет ответа на прежний: агент может открыть несколько ссылок подряд, и
    /// вопросы легли бы стопкой друг на друга.
    @MainActor static func later(_ ask: @escaping @MainActor () -> Void) {
        waiting.append(ask)
        if !asking { next() }
    }

    @MainActor private static var waiting: [@MainActor () -> Void] = []
    @MainActor private static var asking = false

    @MainActor private static func next() {
        RunLoop.main.perform(inModes: [.common]) {
            MainActor.assumeIsolated {
                guard !asking, !waiting.isEmpty else { return }
                asking = true
                waiting.removeFirst()()
                asking = false
                if !waiting.isEmpty { next() }
            }
        }
    }

    /// То же для системного диалога посреди async: его ответ.
    @MainActor static func answer(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        await withCheckedContinuation { done in later { done.resume(returning: alert.runModal()) } }
    }
}

/// Окно вопроса. Пока открыто, остальное приложение ждет, как с системным диалогом.
final class QuestionPanel: NSPanel {
    private(set) var answer: Bool?
    private(set) var option = false

    init(_ question: Question) {
        super.init(contentRect: NSRect(x: 0, y: 0, width: QuestionView.width, height: 200),
                   styleMask: [.borderless], backing: .buffered, defer: false)
        isOpaque = false
        backgroundColor = .clear
        // тень рисует стекло, ей оставлено поле вокруг
        hasShadow = false
        level = .modalPanel
        isReleasedWhenClosed = false
        animationBehavior = .alertPanel
        setAccessibilityLabel(question.title)
        setAccessibilitySubrole(.dialog)
        let host = NSHostingView(rootView: QuestionView(question: question, done: { [weak self] in self?.finish($0) },
                                                        mark: { [weak self] in self?.option = $0 }))
        contentView = host
        setContentSize(host.fittingSize)
    }

    override var canBecomeKey: Bool { true }

    /// Посередине окна, из которого спросили, а без окна посередине экрана.
    func show() {
        NSApp.activate()
        if let over = (NSApp.keyWindow ?? NSApp.mainWindow)?.frame {
            setFrameOrigin(NSPoint(x: over.midX - frame.width / 2, y: over.midY - frame.height / 2 + over.height * 0.08))
        } else {
            center()
        }
        makeKeyAndOrderFront(nil)
    }

    private func finish(_ agreed: Bool) {
        guard answer == nil else { return }
        answer = agreed
        if NSApp.modalWindow === self { NSApp.stopModal() }
    }

    /// Esc и ⌘. отменяют. Остальные клавиши, и Enter тоже, молча пропадают.
    override func cancelOperation(_ sender: Any?) { finish(false) }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 53 { finish(false) }
    }
}

private struct QuestionView: View {
    static let width: CGFloat = 288
    let question: Question
    let done: (Bool) -> Void
    let mark: (Bool) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Image(nsImage: AboutView.icon)
                .resizable()
                .frame(width: 56, height: 56)
                .clipShape(.rect(cornerRadius: 13, style: .continuous))
                .accessibilityHidden(true)
                .padding(.bottom, 16)
            Text(question.title)
                .font(.system(size: 13, weight: .bold))
                .lineLimit(4)
                .padding(.bottom, 8)
            Text(question.text)
                .font(.system(size: 13))
                .fixedSize(horizontal: false, vertical: true)
            if let title = question.option {
                QuestionCheckbox(title: title, changed: mark)
                    .padding(.top, 12)
            }
            HStack(spacing: 8) {
                QuestionButton(title: question.cancel ?? L(UserDefaults.standard.string(forKey: "lastLang") ?? "en").cancel) { done(false) }
                QuestionButton(title: question.button, fill: question.destructive ? .systemRed : .controlAccentColor) { done(true) }
            }
            .padding(.top, 18)
            .padding(.horizontal, -6)
        }
        .foregroundStyle(Ink.text)
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, 22)
        .padding(.top, 24)
        .padding(.bottom, 16)
        .frame(width: Self.width, alignment: .leading)
        // одно стекло в светлой теме слишком прозрачное: текст терялся бы на терминале
        .background(Color(nsColor: .windowBackgroundColor).opacity(0.8), in: .rect(cornerRadius: 28))
        .glassEffect(.regular, in: .rect(cornerRadius: 28))
        .padding(48)
    }
}

// Кнопки и галочка вопроса из AppKit, а не из SwiftUI. Вопрос часто открывают прямо из действия кнопки SwiftUI, и пока
// оно не закончилось (а оно ждет ответа), SwiftUI действий других кнопок не выполняет: диалог висел бы без ответа.

/// Половина ряда: серая капсула или залитая цветом действия.
private struct QuestionButton: NSViewRepresentable {
    let title: String
    var fill: NSColor?
    let action: () -> Void

    func makeNSView(context: Context) -> CapsuleControl { CapsuleControl(title: title, fill: fill, action: action) }
    func updateNSView(_ view: CapsuleControl, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CapsuleControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? 100, height: 30)
    }
}

final class CapsuleControl: NSButton {
    private let fill: NSColor?
    private let run: () -> Void
    private var hover = false { didSet { needsDisplay = true } }

    init(title: String, fill: NSColor?, action: @escaping () -> Void) {
        self.fill = fill
        run = action
        super.init(frame: .zero)
        self.title = title
        isBordered = false
        setButtonType(.momentaryChange)
        target = self
        self.action = #selector(pressed)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: self))
    }

    required init?(coder: NSCoder) { nil }

    @objc private func pressed() { run() }
    override func mouseEntered(with event: NSEvent) { hover = true }
    override func mouseExited(with event: NSEvent) { hover = false }
    override var focusRingMaskBounds: NSRect { bounds }
    override func drawFocusRingMask() { capsule.fill() }

    private var capsule: NSBezierPath { NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2) }

    override func draw(_ dirtyRect: NSRect) {
        (fill ?? NSColor(Ink.buttonBorder)).setFill()
        capsule.fill()
        if isHighlighted || hover {
            (isHighlighted ? NSColor.black : .white).withAlphaComponent(isHighlighted ? 0.12 : 0.08).setFill()
            capsule.fill()
        }
        var size: CGFloat = 13
        func text() -> NSAttributedString {
            NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: size, weight: .medium),
                                                           .foregroundColor: fill == nil ? NSColor(Ink.text) : .white])
        }
        // длинная подпись чуть мельче, но целиком
        while size > 11, text().size().width > bounds.width - 16 { size -= 0.5 }
        let label = text(), box = label.size()
        label.draw(at: NSPoint(x: (bounds.width - box.width) / 2, y: (bounds.height - box.height) / 2))
    }
}

private struct QuestionCheckbox: NSViewRepresentable {
    let title: String
    let changed: (Bool) -> Void

    func makeNSView(context: Context) -> CheckControl { CheckControl(title: title, changed: changed) }
    func updateNSView(_ view: CheckControl, context: Context) {}
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: CheckControl, context: Context) -> CGSize? {
        let width = proposal.width ?? 244
        return CGSize(width: width, height: nsView.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: width, height: 200)).height ?? 18)
    }
}

final class CheckControl: NSButton {
    private let changed: (Bool) -> Void

    init(title: String, changed: @escaping (Bool) -> Void) {
        self.changed = changed
        super.init(frame: .zero)
        setButtonType(.switch)
        attributedTitle = NSAttributedString(string: title, attributes: [.font: NSFont.systemFont(ofSize: 12), .foregroundColor: NSColor(Ink.text2)])
        cell?.wraps = true
        target = self
        action = #selector(toggled)
    }

    required init?(coder: NSCoder) { nil }

    @objc private func toggled() { changed(state == .on) }
}
