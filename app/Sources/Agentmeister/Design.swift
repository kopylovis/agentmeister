import AppKit
import SwiftUI

/// Цвета из макета (am-design, Main.dc.html и др.). У каждого два значения: для темной и светлой темы.
extension Color {
    init(light: NSColor, dark: NSColor) {
        self.init(nsColor: NSColor(name: nil) { appearance in
            appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
        })
    }

    init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(nsColor: NSColor(hex: hex, alpha: alpha))
    }
}

extension NSColor {
    convenience init(hex: UInt32, alpha: CGFloat = 1) {
        self.init(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }

    static func white(_ a: CGFloat) -> NSColor { NSColor(white: 1, alpha: a) }
    static func black(_ a: CGFloat) -> NSColor { NSColor(white: 0, alpha: a) }
}

enum Ink {
    static let text = Color(light: NSColor(hex: 0x1B1C20), dark: NSColor(hex: 0xECEDF1))
    static let text2 = Color(light: NSColor(hex: 0x3A3D45), dark: NSColor(hex: 0xC9CCD4))
    static let muted = Color(light: NSColor(hex: 0x5B5F69), dark: NSColor(hex: 0xA9ADB8))
    static let faint = Color(light: NSColor(hex: 0x646873), dark: NSColor(hex: 0x9095A1))
    static let link = Color(light: NSColor(hex: 0x1F5FD1), dark: NSColor(hex: 0x8DB8FF))
    static let strong = Color(light: .black, dark: .white)

    static let teal = Color(light: NSColor(hex: 0x0E7A6D), dark: NSColor(hex: 0x8FE3D6))
    static let tealChip = Color(light: NSColor(hex: 0x1F8F82, alpha: 0.12), dark: NSColor(hex: 0x3FB6A8, alpha: 0.14))
    static let tealDot = Color(hex: 0x3FB6A8)
    static let amber = Color(light: NSColor(hex: 0x9A5800), dark: NSColor(hex: 0xF0AE4A))
    static let amberDot = Color(hex: 0xF0AE4A)
    /// Кольцо подзадач у точки вкладки: отличается от точки состояния и цветом, и формой.
    static let subtask = Color(light: NSColor(hex: 0x7B5BD6), dark: NSColor(hex: 0xB79CFF))
    static let direct = Color(light: NSColor(hex: 0x9A5800), dark: NSColor(hex: 0xE3B47E))
    static let red = Color(light: NSColor(hex: 0xA3271F), dark: NSColor(hex: 0xF7A19B))
    static let redChip = Color(light: NSColor(hex: 0xE5534B, alpha: 0.10), dark: NSColor(hex: 0xE5534B, alpha: 0.14))
    static let redBorder = Color(light: NSColor(hex: 0xE5534B, alpha: 0.35), dark: NSColor(hex: 0xE5534B, alpha: 0.40))
    static let asleep = Color(light: NSColor(hex: 0x6470A8), dark: NSColor(hex: 0xA9B4E6))
    static let savedDot = Color(light: NSColor(hex: 0xB5B8C0), dark: NSColor(hex: 0x5A5E68))

    static let card = Color(light: .black(0.035), dark: .white(0.05))
    static let chip = Color(light: .black(0.05), dark: .white(0.06))
    static let thumb = Color(light: .white(0.96), dark: .white(0.16))
    /// Выбранная строка на стекле и листе. thumb лежит на темной дорожке переключателя, а на светлом стекле белое не видно.
    static let selection = Color(light: .black(0.08), dark: .white(0.16))
    static let hover = Color(light: NSColor(hex: 0x2F6FE4, alpha: 0.12), dark: NSColor(hex: 0x8DB8FF, alpha: 0.18))
    static let hairline = Color(light: .black(0.08), dark: .white(0.10))
    static let buttonBg = Color(light: .white(0.75), dark: .white(0.08))
    static let buttonBorder = Color(light: .black(0.10), dark: .white(0.12))

    static let claudeBadgeBg = Color(light: NSColor(hex: 0xF0AE4A, alpha: 0.28), dark: NSColor(hex: 0xF0AE4A, alpha: 0.22))
    static let claudeBadge = Color(light: NSColor(hex: 0x7A4300), dark: NSColor(hex: 0xF5C37A))
    static let codexBadgeBg = Color(light: NSColor(hex: 0x2F6FE4, alpha: 0.15), dark: NSColor(hex: 0x8DB8FF, alpha: 0.22))
    static let codexBadge = Color(light: NSColor(hex: 0x1F5FD1), dark: NSColor(hex: 0xAFCBFF))

    static let modeOnBg = Color(light: NSColor(hex: 0x2F6FE4, alpha: 0.14), dark: NSColor(hex: 0x2F6FE4, alpha: 0.30))
    static let modeOnBorder = Color(light: NSColor(hex: 0x2F6FE4, alpha: 0.35), dark: NSColor(hex: 0x8DB8FF, alpha: 0.45))
    static let modeOn = Color(light: NSColor(hex: 0x1F4FB0), dark: NSColor(hex: 0xD6E4FF))
    static let modeOffBg = Color(light: .white(0.6), dark: .white(0.05))
    static let modeOffBorder = Color(light: .black(0.10), dark: .white(0.10))

    /// Подписи полей и групп в диалогах (Auth.dc.html): светлее muted.
    static let label = Color(light: NSColor(hex: 0x4A4E58), dark: NSColor(hex: 0xB4B8C2))
    /// Строки-варианты с кружком выбора: выбранная светлее и с синей рамкой.
    static let optionOnBg = Color(light: .white(0.9), dark: .white(0.12))
    static let optionOnBorder = Color(light: NSColor(hex: 0x2F6FE4, alpha: 0.55), dark: NSColor(hex: 0x8DB8FF, alpha: 0.55))
    static let optionOffBg = Color(light: .black(0.03), dark: .white(0.04))
    static let optionOffBorder = Color(light: .black(0.08), dark: .white(0.10))
    static let dotOff = Color(light: .black(0.25), dark: .white(0.35))
    /// Поле ввода и рамка встроенного окна.
    static let field = Color(light: .white(0.8), dark: .black(0.25))
    static let fieldBorder = Color(light: .black(0.10), dark: .white(0.14))
    static let segTrack = Color(light: .black(0.06), dark: .black(0.28))
    static let ringTrack = Color(light: .black(0.10), dark: .white(0.15))
    /// Выбранный сегмент маршрута: бирюзовый через proxy, янтарный напрямую.
    static let tealSegBg = Color(light: NSColor(hex: 0x1F8F82, alpha: 0.18), dark: NSColor(hex: 0x3FB6A8, alpha: 0.32))
    static let tealSeg = Color(light: NSColor(hex: 0x0B5E54), dark: NSColor(hex: 0xA6EDE2))
    static let directSegBg = Color(light: NSColor(hex: 0xD9822B, alpha: 0.20), dark: NSColor(hex: 0xD9822B, alpha: 0.32))
    static let directSeg = Color(light: NSColor(hex: 0x6E3C00), dark: NSColor(hex: 0xF5CC9A))
    /// Янтарная плашка "напрямую" и предупреждения.
    static let warnChip = Color(light: NSColor(hex: 0xD9822B, alpha: 0.14), dark: NSColor(hex: 0xD9822B, alpha: 0.16))
    static let warn = Color(light: NSColor(hex: 0x7A4300), dark: NSColor(hex: 0xF0C38E))
    /// Бирюзовое стекло "Вход выполнен".
    static let tealGlass = Color(light: NSColor(hex: 0x1F8F82, alpha: 0.12), dark: NSColor(hex: 0x3FB6A8, alpha: 0.16))
    static let tealGlassBorder = Color(light: NSColor(hex: 0x1F8F82, alpha: 0.30), dark: NSColor(hex: 0x6FD3C5, alpha: 0.30))
    static let tealBadge = Color(hex: 0x1F8F82)

    /// Фон терминала из макета: почти черный в темной теме, белый в светлой.
    static let terminalBg = Color(light: .white, dark: NSColor(hex: 0x08090B))
}

/// Значок агента: иконка его приложения, а без приложения буква на круге (C Claude Code, X Codex, A Antigravity,
/// O Ori Code).
/// Для терминала и служебной вкладки иконка Terminal.app.
struct AgentBadge: View {
    let agent: LaunchSpec.Agent?
    var size: CGFloat = 18

    var body: some View {
        if let icon = agent.map(AgentIcons.icon) ?? AgentIcons.terminal() {
            Image(nsImage: icon)
                .resizable()
                .interpolation(.high)
                .frame(width: size, height: size)
                .accessibilityLabel(agent?.name ?? "Terminal")
        } else {
            letter
        }
    }

    private var letter: some View {
        Group {
            if let agent {
                Text(agent == .codex ? "X" : agent == .agy ? "A" : agent == .ori ? "O" : "C")
                    .font(.system(size: size * 0.55, weight: .bold, design: .monospaced))
                    .foregroundStyle(agent == .agy || agent == .ori ? Ink.text2 : agent == .codex ? Ink.codexBadge : Ink.claudeBadge)
            } else {
                Image(systemName: "terminal")
                    .font(.system(size: size * 0.5, weight: .bold))
                    .foregroundStyle(Ink.muted)
            }
        }
        .frame(width: size, height: size)
        .background(Circle().fill(agent == nil || agent == .agy || agent == .ori ? Ink.chip
                                  : agent == .codex ? Ink.codexBadgeBg : Ink.claudeBadgeBg))
    }
}

/// Иконки агентов: встроены в приложение (AgentLogos), поэтому одинаковые на любом маке. Для терминала иконка
/// Terminal.app, она есть везде.
@MainActor
enum AgentIcons {
    private static var cache: [LaunchSpec.Agent: NSImage] = [:]

    static func icon(_ agent: LaunchSpec.Agent) -> NSImage? {
        if let image = cache[agent] { return image }
        let image: NSImage?
        switch agent {
        case .claude: image = AgentLogos.image(AgentLogos.claude)
        case .codex: image = AgentLogos.image(AgentLogos.codex)
        case .agy: image = AgentLogos.image(AgentLogos.antigravity).map { tile($0) }
        // на темной плитке OpenRouter #03080A; у знака свои поля, поэтому без внутреннего отступа
        case .ori: image = AgentLogos.image(AgentLogos.ori).map { tile($0, fill: NSColor(hex: 0x03080A), inset: 0) }
        }
        cache[agent] = image
        return image
    }

    /// Логотип на плитке по сетке иконок macOS: тело 824 из 1024, скругление 22%, легкая тень. Так значки
    /// Antigravity (белая плитка) и Ori Code (темная) встают в ряд с иконками приложений Claude и Codex.
    /// inset: поля логотипа внутри плитки, доля ее стороны.
    private static func tile(_ logo: NSImage, fill: NSColor = .white, inset: CGFloat = 0.12) -> NSImage {
        let side: CGFloat = 128
        return NSImage(size: NSSize(width: side, height: side), flipped: false) { _ in
            let body = side * 824 / 1024
            let rect = NSRect(x: (side - body) / 2, y: (side - body) / 2 + 1.5, width: body, height: body)
            let path = NSBezierPath(roundedRect: rect, xRadius: body * 0.2237, yRadius: body * 0.2237)
            NSGraphicsContext.saveGraphicsState()
            let shadow = NSShadow()
            shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
            shadow.shadowOffset = NSSize(width: 0, height: -1.5)
            shadow.shadowBlurRadius = 3
            shadow.set()
            fill.setFill()
            path.fill()
            NSGraphicsContext.restoreGraphicsState()
            let inner = rect.insetBy(dx: body * inset, dy: body * inset)
            logo.draw(in: inner, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
    }

    private static var terminalIcon: NSImage??

    /// Цветная иконка Terminal.app для вкладки терминала: она есть на любом маке, в отличие от iTerm2.
    static func terminal() -> NSImage? {
        if let cached = terminalIcon { return cached }
        let image = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Terminal")
            .map { NSWorkspace.shared.icon(forFile: $0.path) }
        terminalIcon = .some(image)
        return image
    }

    /// Та же иконка размером со строку меню: NSMenu рисует картинку в ее собственном размере. nil значит терминал.
    static func menuIcon(_ agent: LaunchSpec.Agent?) -> NSImage? {
        guard let icon = (agent.map(icon) ?? terminal())?.copy() as? NSImage else { return nil }
        icon.size = NSSize(width: 16, height: 16)
        return icon
    }
}

/// Светящаяся точка состояния, как в макете: янтарная ждет, бирюзовая идет, серая сохранена.
struct GlowDot: View {
    let color: Color
    var glow = true
    var size: CGFloat = 7

    var body: some View {
        Circle()
            .fill(color)
            .frame(width: size, height: size)
            .shadow(color: glow ? color.opacity(0.85) : .clear, radius: 4)
    }
}

/// Пометка у агента, который еще не проверен как следует.
struct ExperimentalMark: View {
    let agent: LaunchSpec.Agent
    let l: L

    static func note(_ agent: LaunchSpec.Agent, _ l: L) -> String {
        l.t("\(agent.name) подключен экспериментально: он мало проверен, что-то может не работать.",
            "\(agent.name) support is experimental: it's had little testing, and some things may not work.")
    }

    var body: some View {
        if agent.experimental {
            Text(l.t("эксперимент", "experimental"))
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(Ink.amber)
                .padding(.horizontal, 6)
                .frame(height: 16)
                .background(Capsule().fill(Ink.warnChip))
                .fixedSize()
                .help(Self.note(agent, l))
        }
    }
}

/// Капсула-чип высотой 26 из строки сессии.
struct Chip<Content: View>: View {
    var background: Color = Ink.chip
    var foreground: Color = Ink.text2
    var mono = false
    var height: CGFloat = 26
    /// С действием чип становится кнопкой: под курсором рамка и рука, по клику действие.
    var action: (() -> Void)? = nil
    @ViewBuilder let content: () -> Content
    @State private var hover = false

    var body: some View {
        if let action {
            Button(action: action) { face }
                .buttonStyle(.plain)
                .pointerStyle(.link)
                .onHover { hover = $0 }
        } else {
            face
        }
    }

    private var face: some View {
        HStack(spacing: 6, content: content)
            .font(mono ? .system(size: 12, design: .monospaced) : .system(size: 12))
            .foregroundStyle(foreground)
            .padding(.horizontal, 12)
            .frame(height: height)
            .background(Capsule().fill(background))
            .overlay(Capsule().strokeBorder(hover ? Ink.buttonBorder : .clear))
            .brightness(hover ? 0.04 : 0)
            .contentShape(Capsule())
    }
}

/// Кнопка-капсула из панели сессии: обычная или красная для "Забыть".
struct CapsuleButton: View {
    let title: String
    var destructive = false
    let action: () -> Void

    var body: some View {
        Button(title, action: action).buttonStyle(CapsuleStyle(destructive: destructive))
    }
}

/// Капсула 30 pt панели сессии. Под курсором обычная светлеет подсветкой, красная ярче, нажатая чуть прозрачнее.
struct CapsuleStyle: ButtonStyle {
    var destructive = false

    func makeBody(configuration: Configuration) -> some View { CapsuleBody(configuration: configuration, destructive: destructive) }

    private struct CapsuleBody: View {
        let configuration: ButtonStyleConfiguration
        let destructive: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false

        var body: some View {
            let lit = hover && enabled
            configuration.label
                .font(.system(size: 12))
                .foregroundStyle(destructive ? Ink.red : Ink.text)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .frame(height: 30)
                .background(Capsule().fill(destructive ? Ink.redChip : lit ? Ink.hover : Ink.buttonBg))
                .overlay(Capsule().strokeBorder(destructive ? Ink.redBorder : Ink.buttonBorder))
                .brightness(destructive && lit ? 0.08 : 0)
                .contentShape(Capsule())
                .opacity(configuration.isPressed ? 0.8 : enabled ? 1 : 0.5)
                .onHover { hover = $0 }
        }
    }
}

/// Подсветка под курсором для кнопок со своей отрисовкой: значков, строк, карточек, сегментов.
/// backdrop рисует подсветку подложкой нужной формы (у кнопки нет своего фона или он есть только у выбранной),
/// overlay кладет ее поверх (карточки и капсулы с заливкой), brighten осветляет (залитые акцентом).
struct HoverStyle: ButtonStyle {
    enum Mode { case backdrop, overlay, brighten }
    var shape = AnyShape(Capsule())
    var mode = Mode.backdrop

    func makeBody(configuration: Configuration) -> some View { HoverBody(configuration: configuration, shape: shape, mode: mode) }

    private struct HoverBody: View {
        let configuration: ButtonStyleConfiguration
        let shape: AnyShape
        let mode: Mode
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false

        var body: some View {
            let lit = hover && enabled
            configuration.label
                .background { shape.fill(mode == .backdrop && lit ? Ink.hover : .clear) }
                .overlay { shape.fill(mode == .overlay && lit ? Ink.hover : .clear).allowsHitTesting(false) }
                .brightness(mode == .brighten && lit ? 0.07 : 0)
                .contentShape(shape)
                .opacity(configuration.isPressed ? 0.75 : 1)
                .onHover { hover = $0 }
        }
    }
}

extension ButtonStyle where Self == HoverStyle {
    /// Подсветка скругленным прямоугольником.
    static func hover(_ radius: CGFloat, _ mode: HoverStyle.Mode = .backdrop) -> HoverStyle {
        HoverStyle(shape: AnyShape(RoundedRectangle(cornerRadius: radius, style: .continuous)), mode: mode)
    }
    static func hoverCapsule(_ mode: HoverStyle.Mode = .backdrop) -> HoverStyle { HoverStyle(shape: AnyShape(Capsule()), mode: mode) }
    static func hoverCircle(_ mode: HoverStyle.Mode = .backdrop) -> HoverStyle { HoverStyle(shape: AnyShape(Circle()), mode: mode) }
}

/// Текстовая ссылка: цвет ссылки (или свой через foregroundStyle), под курсором подчеркивание и рука.
struct TextLinkStyle: ButtonStyle {
    var color = Ink.link

    func makeBody(configuration: Configuration) -> some View { LinkBody(configuration: configuration, color: color) }

    private struct LinkBody: View {
        let configuration: ButtonStyleConfiguration
        let color: Color
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false

        var body: some View {
            configuration.label
                .foregroundStyle(color)
                .underline(hover && enabled)
                .opacity(configuration.isPressed ? 0.7 : enabled ? 1 : 0.5)
                .contentShape(Rectangle())
                .pointerStyle(.link)
                .onHover { hover = $0 }
        }
    }
}

extension ButtonStyle where Self == TextLinkStyle {
    static var textLink: TextLinkStyle { TextLinkStyle() }
    static func textLink(_ color: Color) -> TextLinkStyle { TextLinkStyle(color: color) }
}

/// Заголовок секции мелким полужирным, как "Проекты" и "Режимы" в макете.
struct SectionCaption: View {
    let text: String
    var body: some View {
        Text(text).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.faint)
    }
}

/// Точка состояния сессии, одна схема на все окно. Зеленая: сессия открыта и ничего не делает. Желтая и мигает:
/// агент работает. Синяя: агент ждет ответа или разрешения. Красная: ход оборвала ошибка или лимит. Серая: сессия
/// сохранена, но не открыта. Луна: вкладка спит.
extension EnvironmentValues {
    /// Эта сторона боковой карточки (список проектов или рельса) сейчас скрыта. Обе живут все время ради размытия
    /// под барами, и скрытая не должна гонять анимации.
    @Entry var sidebarHidden = false
}

struct SessionDot: View {
    let status: String?
    var open = true
    var size: CGFloat = 8
    @Environment(\.sidebarHidden) private var hidden
    @Environment(\.colorScheme) private var scheme

    static let idle = Color(hex: 0x3FB66A)
    static let busy = Color(hex: 0xF2C230)
    static let waiting = Color(hex: 0x3D8BFF)
    static let failed = Color(hex: 0xE5534B)

    private var color: Color {
        guard open else { return Ink.savedDot }
        switch status {
        case "busy": return Self.busy
        case "waiting": return Self.waiting
        case "failed": return Self.failed
        default: return Self.idle
        }
    }

    /// nil: сессия закрыта и лежит в списке сохраненных.
    static func label(_ status: String?, _ l: L) -> String {
        switch status {
        case nil: return l.t("сохранена", "saved")
        case "waiting": return l.t("ждет тебя", "waiting for you")
        case "failed": return l.t("ход оборвался", "turn cut off")
        case "busy": return l.t("работает", "working")
        case "asleep": return l.asleep
        default: return l.t("открыта", "open")
        }
    }

    var body: some View {
        let busy = open && status == "busy"
        Group {
            if open, status == "asleep" {
                Image(systemName: "moon.fill").font(.system(size: size + 2)).foregroundStyle(Ink.asleep)
            } else {
                // в скрытой панели точка не мигает
                DotLayer(color: NSColor(color), glow: open, pulse: busy && !hidden, scheme: scheme)
            }
        }
            .frame(width: size, height: size)
            .accessibilityElement()
            .accessibilityLabel(Self.label(open ? status ?? "" : nil, L(Backend.main?.state.lang ?? "en")))
    }
}

/// Сама точка слоем Core Animation. Мигание крутит сервер отрисовки, а не главный поток: анимация SwiftUI
/// repeatForever пересчитывала раскладку всего окна на каждом кадре, пока хоть один агент работал, и это была
/// большая часть нагрузки на процессор в простое.
private struct DotLayer: NSViewRepresentable {
    let color: NSColor
    let glow: Bool
    let pulse: Bool
    /// Только чтобы SwiftUI звал updateNSView при смене темы: цвет серой точки зависит от нее.
    let scheme: ColorScheme

    final class DotView: NSView {
        let dot = CALayer()
        var color: NSColor = .clear { didSet { paint() } }

        init() {
            super.init(frame: .zero)
            wantsLayer = true
            layer?.masksToBounds = false
            dot.shadowOffset = .zero
            dot.shadowRadius = 4
            layer?.addSublayer(dot)
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        /// Только картинка: клики идут к строке под ней.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            dot.frame = bounds
            dot.cornerRadius = bounds.width / 2
            dot.shadowPath = CGPath(ellipseIn: bounds, transform: nil)
            CATransaction.commit()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            paint()
        }

        /// Цвета слоя из NSColor под текущей темой вида: cgColor динамического цвета берется один раз.
        func paint() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                dot.backgroundColor = color.cgColor
                dot.shadowColor = color.withAlphaComponent(0.8).cgColor
            }
            CATransaction.commit()
        }

        func setPulse(_ on: Bool) {
            if on, dot.animation(forKey: "pulse") == nil {
                let blink = CABasicAnimation(keyPath: "opacity")
                blink.fromValue = 1
                blink.toValue = 0.35
                blink.duration = 0.7
                blink.autoreverses = true
                blink.repeatCount = .infinity
                blink.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
                blink.isRemovedOnCompletion = false
                dot.add(blink, forKey: "pulse")
            } else if !on, dot.animation(forKey: "pulse") != nil {
                dot.removeAnimation(forKey: "pulse")
            }
        }
    }

    func makeNSView(context: Context) -> DotView { DotView() }

    func updateNSView(_ view: DotView, context: Context) {
        view.color = color
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        view.dot.shadowOpacity = glow ? 1 : 0
        CATransaction.commit()
        view.setPulse(pulse)
    }
}

extension Shape where Self == ConcentricRectangle {
    /// Карточка у края окна: углы концентричны углам самого окна, как у системных панелей macOS 26.
    static var windowCard: ConcentricRectangle { ConcentricRectangle(corners: .concentric(minimum: 12), isUniform: true) }
}

/// Кнопка диалога высотой 34: обычная стеклянная или залитая акцентом.
struct PillButton: View {
    let title: String
    var prominent = false
    var small = false
    var busy = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(busy ? 0 : 1)
                if busy { ProgressView().controlSize(.small).tint(prominent ? .white : nil) }
            }
        }
        .buttonStyle(PillStyle(prominent: prominent, small: small))
    }
}

/// Капсула приложения для любой кнопки: синяя главная или светлая обычная, 34 pt (small 28 pt), подсветка под
/// курсором. Ей заменены системные .glass и .glassProminent, чтобы кнопки во всех окнах были одного вида.
struct PillStyle: ButtonStyle {
    var prominent = false
    var small = false

    func makeBody(configuration: Configuration) -> some View {
        PillBody(configuration: configuration, prominent: prominent, small: small)
    }

    private struct PillBody: View {
        let configuration: ButtonStyleConfiguration
        let prominent: Bool
        let small: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false

        var body: some View {
            configuration.label
                .font(.system(size: small ? 12 : 13, weight: prominent ? .medium : .regular))
                .foregroundStyle(prominent ? .white : Ink.text)
                .lineLimit(1)
                .padding(.horizontal, small ? 12 : 16)
                .frame(minWidth: small ? nil : 96)
                .frame(height: small ? 28 : 34)
                .background(Capsule().fill(prominent ? AnyShapeStyle(Color.accentColor)
                                                     : AnyShapeStyle(hover && enabled ? Ink.hover : Ink.buttonBg))
                    .shadow(color: .black.opacity(prominent ? 0.25 : 0), radius: 4, y: 2))
                .overlay(Capsule().strokeBorder(prominent ? .clear : Ink.buttonBorder))
                .brightness(prominent && hover && enabled ? 0.06 : 0)
                .contentShape(Capsule())
                .opacity(configuration.isPressed ? 0.8 : enabled ? 1 : 0.5)
                .onHover { hover = $0 }
        }
    }
}

/// Чип информационной строки вкладки: капсула 26 pt с тонкой рамкой, значок и подпись, как "Не спать".
/// on подсвечивает включенное состояние.
struct ChipStyle: ButtonStyle {
    var on = false
    /// Круглая кнопка 26 на 26 только со значком. Подпись кнопке нужно дать через .help и .accessibilityLabel.
    var iconOnly = false

    func makeBody(configuration: Configuration) -> some View { ChipBody(configuration: configuration, on: on, iconOnly: iconOnly) }

    private struct ChipBody: View {
        let configuration: ButtonStyleConfiguration
        let on: Bool
        let iconOnly: Bool
        @Environment(\.isEnabled) private var enabled
        @State private var hover = false

        var body: some View {
            configuration.label
                .labelStyle(ChipLabelStyle(iconOnly: iconOnly))
                .font(.system(size: 12))
                .foregroundStyle(on ? Ink.modeOn : hover && enabled ? Ink.text : Ink.muted)
                .lineLimit(1)
                .padding(.horizontal, iconOnly ? 0 : 12)
                .frame(width: iconOnly ? 26 : nil, height: 26)
                .background(Capsule().fill(on ? Ink.modeOnBg : hover && enabled ? Ink.hover : .clear))
                .overlay(Capsule().strokeBorder(on ? Ink.modeOnBorder : Ink.buttonBorder))
                .contentShape(Capsule())
                .opacity(configuration.isPressed ? 0.8 : enabled ? 1 : 0.5)
                .onHover { hover = $0 }
        }
    }

    private struct ChipLabelStyle: LabelStyle {
        var iconOnly = false

        func makeBody(configuration: Configuration) -> some View {
            HStack(spacing: 6) {
                configuration.icon.font(.system(size: 11))
                if !iconOnly { configuration.title }
            }
        }
    }
}


extension View {
    /// Размытая подложка бара над прокруткой: строки, ушедшие под него, видны только пятнами, без затемнения. Край со стороны
    /// списка плавно гаснет, чтобы бар не выглядел отдельной полосой.
    /// fade: false для бара, который отделен линией: размытие ровное до самой линии.
    func blurBar(edge: VerticalEdge, fade: Bool = true) -> some View {
        background {
            BackdropBlur(radius: 32)
                .mask(LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: fade ? 0.75 : 1),
                                             .init(color: fade ? .clear : .black, location: 1)],
                                     startPoint: edge == .top ? .top : .bottom, endPoint: edge == .top ? .bottom : .top))
                .ignoresSafeArea()
        }
    }
}

/// Чистое размытие того, что под видом, без тона и затемнения, как у материала. AppKit такого не дает,
/// поэтому слой CABackdropLayer с гауссовым фильтром. Если классов нет, остается самый тонкий материал.
struct BackdropBlur: NSViewRepresentable {
    var radius: CGFloat

    /// Слой размытия живет подслоем и пересоздается, когда он мог перестать рисовать: смена темы (в том числе пока
    /// панель скрыта), перенос в окно, показ скрытой панели. Иначе после смены темы и раскрытия боковой панели
    /// под шапкой оставался непрозрачный фон без размытия.
    final class BlurView: NSView {
        let radius: CGFloat
        private var backdrop: CALayer?
        /// Тема и видимость панели при последней сборке слоя.
        var signature = ""

        init(radius: CGFloat) {
            self.radius = radius
            super.init(frame: .zero)
            wantsLayer = true
            rebuild()
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

        /// Только картинка: клики проходят к тому, что под ним и над ним.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backdrop?.frame = bounds
            CATransaction.commit()
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            rebuild()
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            rebuild()
        }

        func rebuild() {
            guard let host = layer else { return }
            backdrop?.removeFromSuperlayer()
            let fresh = Self.makeBackdrop(radius: radius)
            fresh.frame = bounds
            host.addSublayer(fresh)
            backdrop = fresh
        }

        private static func makeBackdrop(radius: CGFloat) -> CALayer {
            guard let backdrop = (NSClassFromString("CABackdropLayer") as? CALayer.Type)?.init(),
                  let filterClass = NSClassFromString("CAFilter") as? NSObject.Type,
                  let filter = filterClass.perform(NSSelectorFromString("filterWithType:"), with: "gaussianBlur")?
                    .takeUnretainedValue() as? NSObject
            else {
                let fallback = CALayer()
                fallback.backgroundColor = NSColor.windowBackgroundColor.withAlphaComponent(0.6).cgColor
                return fallback
            }
            filter.setValue(radius, forKey: "inputRadius")
            filter.setValue(true, forKey: "inputNormalizeEdges")
            backdrop.filters = [filter]
            return backdrop
        }
    }

    func makeNSView(context: Context) -> BlurView { BlurView(radius: radius) }

    func updateNSView(_ view: BlurView, context: Context) {
        let signature = "\(context.environment.colorScheme)-\(context.environment.sidebarHidden)"
        if view.signature != signature {
            let first = view.signature.isEmpty
            view.signature = signature
            if !first { view.rebuild() }
        }
    }
}

/// Текущая ветка git для папки: ищет .git вверх по дереву (в worktree это файл со ссылкой gitdir) и читает HEAD.
/// Без git nil, при отсоединенном HEAD короткий хеш.
enum GitHead {
    static func branch(at path: String) -> String? {
        var dir = URL(fileURLWithPath: path)
        let fm = FileManager.default
        while dir.path != "/" {
            let dotGit = dir.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dotGit.path, isDirectory: &isDir) {
                var gitDir = dotGit
                if !isDir.boolValue {
                    guard let link = try? String(contentsOf: dotGit, encoding: .utf8),
                          let line = link.split(separator: "\n").first, line.hasPrefix("gitdir: ") else { return nil }
                    let target = String(line.dropFirst("gitdir: ".count)).trimmingCharacters(in: .whitespaces)
                    gitDir = target.hasPrefix("/") ? URL(fileURLWithPath: target) : dir.appendingPathComponent(target)
                }
                guard let head = try? String(contentsOf: gitDir.appendingPathComponent("HEAD"), encoding: .utf8)
                    .trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
                if head.hasPrefix("ref: refs/heads/") { return String(head.dropFirst("ref: refs/heads/".count)) }
                return head.isEmpty ? nil : String(head.prefix(7))
            }
            dir.deleteLastPathComponent()
        }
        return nil
    }
}

/// Подложка элемента боковой панели: выбранный на мягкой подложке, под курсором легкая подсветка.
struct HoverFill: ViewModifier {
    let selected: Bool
    var radius: CGFloat = 10
    @State private var hover = false

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: radius, style: .continuous)
                .fill(selected ? Ink.selection : hover ? Ink.hover : .clear))
            .onHover { hover = $0 }
    }
}

/// Закрывает лист по клику мимо него. Лист на macOS сам так не умеет, его закрывает только esc. Ставится на
/// короткие листы выбора (палитра, новая вкладка, браузер), а не на формы, где случайный клик стер бы набранное.
/// Клик по окну под листом поглощается: иначе окно просто пискнет, потому что лист его блокирует.
/// Клик по другому окну приложения проходит дальше.
struct OutsideClickMonitor: NSViewRepresentable {
    let onOutside: () -> Void

    final class Probe: NSView {
        var onOutside: () -> Void = {}
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stop()
            guard let sheet = window else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) { [weak self, weak sheet] event in
                guard let self, let sheet, event.window !== sheet else { return event }
                self.onOutside()
                return event.window === sheet.sheetParent ? nil : event
            }
        }

        func stop() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
        }
    }

    func makeNSView(context: Context) -> Probe {
        let probe = Probe()
        probe.onOutside = onOutside
        return probe
    }

    func updateNSView(_ nsView: Probe, context: Context) { nsView.onOutside = onOutside }

    static func dismantleNSView(_ nsView: Probe, coordinator: ()) { nsView.stop() }
}

/// Список с выделением на ScrollView и LazyVStack вместо List. List на Mac построен на NSTableView, и на macOS 26
/// его строки уходят в бесконечный пересчет ограничений (как было в Sidebar.projectList). Клик выделяет строку,
/// стрелки вверх и вниз двигают выделение, выделенная строка докручивается в видимую область.
struct SelectList<ID: Hashable, Row: View>: View {
    let ids: [ID]
    @Binding var selection: ID?
    /// Подпись раздела над строкой, nil без нее.
    let header: (ID) -> String?
    let row: (ID) -> Row
    @FocusState private var focused: Bool

    init(_ ids: [ID], selection: Binding<ID?>, header: @escaping (ID) -> String? = { _ in nil },
         @ViewBuilder row: @escaping (ID) -> Row) {
        self.ids = ids
        _selection = selection
        self.header = header
        self.row = row
    }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(ids, id: \.self) { id in
                        if let caption = header(id) {
                            SectionCaption(text: caption)
                                .padding(.horizontal, 8)
                                .padding(.top, id == ids.first ? 2 : 10)
                                .padding(.bottom, 2)
                        }
                        SelectListRow(selected: selection == id) { row(id) }
                            .id(id)
                            .onTapGesture {
                                selection = id
                                focused = true
                            }
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            }
            .focusable()
            .focused($focused)
            .focusEffectDisabled()
            .onKeyPress(.upArrow) { move(-1) }
            .onKeyPress(.downArrow) { move(1) }
            .onChange(of: selection) {
                guard let selection else { return }
                withAnimation(.snappy(duration: 0.2)) { proxy.scrollTo(selection) }
            }
        }
    }

    private func move(_ delta: Int) -> KeyPress.Result {
        guard !ids.isEmpty else { return .ignored }
        let index = selection.flatMap { ids.firstIndex(of: $0) }
        selection = ids[index.map { min(max($0 + delta, 0), ids.count - 1) } ?? (delta > 0 ? 0 : ids.count - 1)]
        return .handled
    }
}

private struct SelectListRow<Content: View>: View {
    let selected: Bool
    @ViewBuilder let content: () -> Content
    @State private var hover = false

    var body: some View {
        content()
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: 8).fill(Ink.selection)
                } else if hover {
                    RoundedRectangle(cornerRadius: 8).fill(Ink.hover)
                }
            }
            .onHover { hover = $0 }
    }
}
