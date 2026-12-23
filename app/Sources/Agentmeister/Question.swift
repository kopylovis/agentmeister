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
        let host = NSHostingView(rootView: QuestionView(question: question) { [weak self] agreed, option in
            self?.option = option
            self?.finish(agreed)
        })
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
    let done: (_ agreed: Bool, _ option: Bool) -> Void
    @State private var option = false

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
                Toggle(isOn: $option) { Text(title).font(.system(size: 12)).foregroundStyle(Ink.text2) }
                    .toggleStyle(.checkbox)
                    .padding(.top, 12)
            }
            HStack(spacing: 8) {
                Button(question.cancel ?? L(UserDefaults.standard.string(forKey: "lastLang") ?? "en").cancel) { done(false, option) }
                    .buttonStyle(QuestionButtonStyle())
                Button(question.button) { done(true, option) }
                    .buttonStyle(QuestionButtonStyle(fill: question.destructive ? Color(nsColor: .systemRed) : .accentColor))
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

/// Половина ряда: серая капсула или залитая цветом действия.
private struct QuestionButtonStyle: ButtonStyle {
    var fill: Color?

    func makeBody(configuration: Configuration) -> some View { Face(configuration: configuration, fill: fill) }

    private struct Face: View {
        let configuration: ButtonStyleConfiguration
        let fill: Color?
        @State private var hover = false

        var body: some View {
            configuration.label
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(fill == nil ? Ink.text : .white)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity, minHeight: 30)
                .background(Capsule().fill(fill ?? Ink.buttonBorder))
                .brightness(configuration.isPressed ? -0.06 : hover ? 0.06 : 0)
                .contentShape(Capsule())
                .onHover { hover = $0 }
        }
    }
}
