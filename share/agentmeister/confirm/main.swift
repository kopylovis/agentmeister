// Окно подтверждения для agentmeister host-run. Исполнитель вне песочницы показывает его, когда сессия
// просит поменять белый список команд. Ответ печатается в stdout: allow, deny, closed или timeout.
//
// У сессии через proxy есть доверие Универсального доступа терминала, поэтому она может посылать
// синтетические клики и нажимать кнопки через Accessibility. Кнопку "Разрешить" так не нажать: у нее нет
// action, клавиатура до нее не доходит, а клик засчитывается, только если событие пришло от устройства
// (у события, которое отправил процесс, в поле источника стоит его pid).
//
// Настоящий клик можно подставить под кнопку, если сдвинуть окно или перенести курсор
// (CGWarpMouseCursorPosition событий не шлет). Поэтому после перемещения окна или курсора без мыши кнопка
// на секунду гаснет, а клик засчитывается, только если курсор пришел на это место движением мыши. Расхождения
// с delta мыши копятся за секунду, так что перенос мелкими шажками тоже заметен. Пока кнопка зажата, курсор
// обязан двигаться только от мыши, иначе нажатие отменяется.
//
// Настоящую мышь в настоящую кнопку можно привести и чужим окном поверх нашего: оно рисует другой текст, а клики
// пропускает. Поэтому, пока сверху лежит окно другой программы, кнопка погашена, а рядом написано, чье оно.
//
// Невидимые символы и символы смены направления (Trojan Source) в тексте окна показываются как \uXXXX,
// иначе команда выглядела бы не так, как запустится.
//
// Аргументы: --title (заголовок окна), --heading, --context, --text, --code, --note, --allow, --deny,
// --expiry (строка про тайм-аут, {left} заменяется на оставшееся время), --covered (строка про чужое окно
// сверху, {app} заменяется на имя программы) и --timeout в секундах. Без новых аргументов окно работает как раньше:
// заголовок берется из --title, код из --detail.
// Аргументы идут строго парами "--ключ значение": значение, похожее на ключ (код с "--allow" внутри
// строки или целиком), остается значением и не подменяет другой аргумент.
import AppKit

let options: [String: String] = {
    var out: [String: String] = [:]
    let args = Array(CommandLine.arguments.dropFirst())
    var i = 0
    while i < args.count {
        let key = args[i]
        guard key.hasPrefix("--"), i + 1 < args.count else {
            note("ignored arguments from \(i + 1): expected --key value pairs")
            break
        }
        if out[key] == nil { out[key] = args[i + 1] }
        i += 2
    }
    return out
}()

func option(_ name: String, _ fallback: String) -> String { visible(options[name] ?? fallback) }

// Управляющие, форматные (U+202E, U+200B), пробелы кроме обычного (U+00A0), разделители строк, частные и
// неназначенные символы видны кодом.
func visible(_ text: String) -> String {
    var out = ""
    for scalar in text.unicodeScalars {
        switch scalar.properties.generalCategory {
        case .control where scalar != "\n" && scalar != "\t", .spaceSeparator where scalar != " ", .format,
             .lineSeparator, .paragraphSeparator, .privateUse, .unassigned, .surrogate:
            out += String(format: "\\u%04X", scalar.value)
        default:
            out.unicodeScalars.append(scalar)
        }
    }
    return out
}

func finish(_ answer: String) -> Never {
    print(answer)
    fflush(stdout)
    exit(answer == "allow" ? 0 : 1)
}

func note(_ text: String) {
    FileHandle.standardError.write((text + "\n").data(using: .utf8)!)
}

/// Программа, чье окно лежит поверх нашего, или nil. above это окна выше нашего. Слою окна верить нельзя, его выбирает
/// сама программа, поэтому системные окна узнаем по файлу процесса: курсор и строку меню рисует WindowServer, а
/// прозрачное окно Dock занимает весь экран. Папку /System не поменять даже администратору.
func covering(_ above: [[String: Any]], _ ours: CGRect, path: (pid_t) -> String) -> String? {
    for info in above {
        let pid = info[kCGWindowOwnerPID as String] as? pid_t ?? 0
        if pid == getpid() || (info[kCGWindowAlpha as String] as? Double ?? 1) <= 0 { continue }
        if let bounds = info[kCGWindowBounds as String] as? NSDictionary, let frame = CGRect(dictionaryRepresentation: bounds),
           !frame.intersects(ours) { continue }
        let file = path(pid)
        if file == "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock" ||
            file.hasPrefix("/System/Library/PrivateFrameworks/SkyLight.framework/") && file.hasSuffix("/WindowServer") { continue }
        let name = visible(info[kCGWindowOwnerName as String] as? String ?? "")
            .replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\t", with: " ")
        return name.isEmpty ? "pid \(pid)" : name.count > 40 ? name.prefix(40) + "…" : name
    }
    return nil
}

func programPath(_ pid: pid_t) -> String {
    var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    return proc_pidpath(pid, &buffer, UInt32(buffer.count)) > 0 ? String(cString: buffer) : ""
}

/// Рамка окна в координатах CGEvent и списка окон: начало в левом верхнем углу главного экрана, ось y вниз.
func screenFrame(_ window: NSWindow) -> CGRect? {
    guard let primary = NSScreen.screens.first else { return nil }
    let frame = window.frame
    return CGRect(x: frame.minX, y: primary.frame.maxY - frame.maxY, width: frame.width, height: frame.height)
}

final class HumanButton: NSButton {
    var armed = false
    var onPress: () -> Void = {}
    var cameByMouse: (CGPoint) -> Bool = { _ in false }
    var onSuspicious: (String) -> Void = { _ in }
    /// Лежит ли сейчас поверх окна чужое.
    var isCovered: () -> Bool = { false }
    /// Проверка движения во время нажатия: false, если событие не от мыши или курсор ушел без нее.
    var verify: (NSEvent) -> Bool = { _ in false }

    override var acceptsFirstResponder: Bool { false }
    override func performKeyEquivalent(with event: NSEvent) -> Bool { false }
    override func keyDown(with event: NSEvent) {}
    override func accessibilityPerformPress() -> Bool { false }

    override func mouseDown(with event: NSEvent) {
        let source = event.cgEvent?.getIntegerValueField(.eventSourceUnixProcessID) ?? -1
        guard source == 0 else {
            note("ignored a click sent by process \(source)")
            return
        }
        guard armed, !isCovered() else { return }
        guard let at = event.cgEvent?.location, cameByMouse(at) else {
            note("ignored a click: the cursor got there without the mouse")
            onSuspicious("click without mouse movement")
            return
        }
        // Свое слежение до отпускания вместо super.mouseDown: каждое событие должно прийти от устройства, а курсор
        // двигаться ровно на его delta. Курсор, переставленный, пока кнопка зажата, или синтетическое событие
        // отменяют нажатие. Отпускание считается по самому событию, а не по текущему положению курсора.
        guard let window = window else { return }
        var inside = true
        var cancelled = false
        highlight(true)
        while let next = window.nextEvent(matching: [.leftMouseUp, .leftMouseDragged]) {
            if !verify(next) {
                note("cancelled a click: the cursor moved without the mouse while the button was held")
                cancelled = true
                onSuspicious("the cursor moved during a click")
            }
            inside = bounds.contains(convert(next.locationInWindow, from: nil))
            highlight(inside && !cancelled)
            if next.type == .leftMouseUp { break }
        }
        highlight(false)
        if inside && !cancelled && armed && !isCovered() { onPress() }
    }
}

// Следит за курсором по событиям от устройства (pid источника 0) внутри окна и вне его. Координаты CGEvent,
// начало в левом верхнем углу главного экрана, ось y вниз, как и у delta.
final class Arming {
    let button: HumanButton
    weak var window: NSWindow?
    /// Имя программы, чье окно лежит сверху, или nil, когда его убрали.
    var onCover: (String?) -> Void = { _ in }
    private var last: CGPoint?
    /// Время последнего учтенного события: монитор получает одно движение дважды, второй раз его не считаем.
    private var lastTime: TimeInterval = -1
    /// Превышения допуска за последнюю секунду: перенос курсора мелкими шажками тоже складывается.
    private var drift: [(at: Date, amount: CGFloat)] = []
    private var generation = 0
    private var monitors: [Any] = []

    init(button: HumanButton) {
        self.button = button
        button.cameByMouse = { [unowned self] at in
            guard let last = self.last else { return false }
            return hypot(at.x - last.x, at.y - last.y) <= 4
        }
        button.onSuspicious = { [unowned self] why in self.disarm(why) }
        button.verify = { [unowned self] event in self.track(event) }
        button.isCovered = { [unowned self] in self.checkCover() }
        NSEvent.isMouseCoalescingEnabled = false
        let kinds: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        if let global = NSEvent.addGlobalMonitorForEvents(matching: kinds, handler: { [unowned self] in self.moved($0) }) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: kinds, handler: { [unowned self] in
            self.moved($0)
            return $0
        }) {
            monitors.append(local)
        }
    }

    // Кнопка гаснет и снова работает через секунду после последней причины.
    func disarm(_ why: String) {
        if button.armed { note("disarmed for a second: \(why)") }
        button.armed = false
        button.isEnabled = false
        generation += 1
        let mine = generation
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            guard let self = self, self.generation == mine else { return }
            self.button.armed = true
            self.button.isEnabled = true
        }
    }

    /// Пока сверху чужое окно, кнопка гаснет при каждой проверке и оживает через секунду после того, как его убрали:
    /// за нее человек успевает увидеть настоящий текст.
    @discardableResult
    func checkCover() -> Bool {
        guard let window = window, let ours = screenFrame(window) else { return false }
        let above = CGWindowListCopyWindowInfo([.optionOnScreenAboveWindow], CGWindowID(window.windowNumber))
        let app = covering(above as? [[String: Any]] ?? [], ours, path: programPath)
        if let app = app { disarm("covered by \(app)") }
        onCover(app)
        return app != nil
    }

    private func moved(_ event: NSEvent) {
        guard let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUnixProcessID) == 0 else { return }
        if !track(event) { disarm("the cursor moved without the mouse") }
    }

    /// Учесть движение от устройства. false, если событие синтетическое или курсор ушел дальше, чем объясняет
    /// delta мыши. delta не учитывает ускорение курсора: по замерам курсор проходит 0,6–1,25 от нее с отклонением
    /// до 20°, поэтому допуск растет с шагом (1,5 pt + 0,4 шага), а превышения копятся за секунду до 6 pt.
    func track(_ event: NSEvent) -> Bool {
        guard let cg = event.cgEvent, cg.getIntegerValueField(.eventSourceUnixProcessID) == 0 else { return false }
        if event.timestamp == lastTime { return true }
        lastTime = event.timestamp
        let now = cg.location
        guard let previous = last else {
            last = now
            return true
        }
        last = now
        let miss = hypot(now.x - previous.x - event.deltaX, now.y - previous.y - event.deltaY)
        let allowance = 1.5 + 0.4 * hypot(event.deltaX, event.deltaY)
        guard miss > allowance, nearWindow(now) else { return true }
        let time = Date()
        drift.append((time, miss - allowance))
        drift.removeAll { time.timeIntervalSince($0.at) > 1 }
        if drift.reduce(0, { $0 + $1.amount }) > 6 {
            drift.removeAll()
            return false
        }
        return true
    }

    /// Окно сдвинули: прежняя позиция мыши больше ничего не говорит о том, где кнопка относительно курсора.
    func windowMoved() {
        last = nil
        drift.removeAll()
        disarm("the window moved")
    }

    // Прыжок курсора у края экрана (там delta есть, а курсор стоит) окну не опасен, его не считаем.
    private func nearWindow(_ point: CGPoint) -> Bool {
        guard let window = window, let rect = screenFrame(window) else { return true }
        return rect.insetBy(dx: -24, dy: -24).contains(point)
    }
}

// Цвета из дизайна (Approve.dc.html), темный и светлый вариант по оформлению системы.
func rgb(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func themed(dark: NSColor, light: NSColor) -> NSColor {
    NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
    }
}

enum Palette {
    static let text = themed(dark: rgb(0xECEDF1), light: rgb(0x1B1C20))
    static let text2 = themed(dark: rgb(0xD2D5DC), light: rgb(0x3A3D45))
    static let muted = themed(dark: rgb(0xA9ADB8), light: rgb(0x5B5F69))
    static let label = themed(dark: rgb(0xB4B8C2), light: rgb(0x4A4E58))
    static let sheet = themed(dark: rgb(0x282A32, 0.62), light: rgb(0xFFFFFF, 0.70))
    static let sheetBorder = themed(dark: rgb(0xFFFFFF, 0.16), light: rgb(0xFFFFFF, 0.9))
    static let code = themed(dark: rgb(0x000000, 0.35), light: rgb(0x000000, 0.045))
    static let codeBorder = themed(dark: rgb(0xFFFFFF, 0.08), light: rgb(0x000000, 0.06))
    static let codeText = themed(dark: rgb(0xD9DBE1), light: rgb(0x24262B))
    static let iconBg = themed(dark: rgb(0xF0AE4A, 0.24), light: rgb(0xF0AE4A, 0.25))
    static let iconFg = themed(dark: rgb(0xF5C37A), light: rgb(0x7A4300))
    static let confirm = rgb(0x2F6FE4)
}

// Слой с заливкой и рамкой, цвета пересчитываются при смене оформления.
final class Box: NSView {
    var fill: NSColor?
    var border: NSColor?
    var radius: CGFloat = 0

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
    }

    required init?(coder: NSCoder) { fatalError() }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        guard let layer = layer else { return }
        layer.cornerRadius = radius
        layer.cornerCurve = .continuous
        layer.backgroundColor = fill?.cgColor
        layer.borderColor = border?.cgColor
        layer.borderWidth = border == nil ? 0 : 1
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }
}

// Документ прокрутки кода: начало текста сверху.
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

// Окно без рамки: лист со стеклом рисует себя сам. Cmd+W закрывает окно, это отказ.
final class Panel: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
           event.charactersIgnoringModifiers == "w" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

func styled(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor,
            lineSpacing: CGFloat = 0, mono: Bool = false, align: NSTextAlignment = .natural) -> NSAttributedString {
    let font: NSFont = mono ? .monospacedSystemFont(ofSize: size, weight: weight)
                            : .systemFont(ofSize: size, weight: weight)
    let style = NSMutableParagraphStyle()
    style.lineSpacing = lineSpacing
    style.alignment = align
    return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: color, .paragraphStyle: style])
}

func label(_ text: String, size: CGFloat, weight: NSFont.Weight = .regular, color: NSColor, width: CGFloat,
           lineSpacing: CGFloat = 0, mono: Bool = false, align: NSTextAlignment = .natural) -> NSTextField {
    let field = NSTextField(wrappingLabelWithString: "")
    field.attributedStringValue = styled(text, size: size, weight: weight, color: color, lineSpacing: lineSpacing,
                                         mono: mono, align: align)
    field.preferredMaxLayoutWidth = width
    field.isSelectable = mono
    return field
}

func symbol(_ name: String, size: CGFloat, color: NSColor) -> NSImageView? {
    guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
        .withSymbolConfiguration(.init(pointSize: size, weight: .medium)) else { return nil }
    let view = NSImageView(image: image)
    view.contentTintColor = color
    return view
}

func pin(_ view: NSView, in box: NSView, inset: NSEdgeInsets) {
    view.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(view)
    NSLayoutConstraint.activate([
        view.topAnchor.constraint(equalTo: box.topAnchor, constant: inset.top),
        view.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -inset.bottom),
        view.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: inset.left),
        view.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -inset.right),
    ])
}

func countdown(_ seconds: Int) -> String {
    String(format: "%d:%02d", seconds / 60, seconds % 60)
}

final class Delegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var window: NSWindow!
    var ticker: Timer?
    var watch: Timer?
    var arming: Arming?

    func applicationDidFinishLaunching(_ note: Notification) {
        let width: CGFloat = 540, padding: CGFloat = 24
        let inner = width - padding * 2
        let timeout = Double(option("--timeout", "120")) ?? 120
        let deadline = Date().addingTimeInterval(timeout)
        var rows: [NSView] = []

        // Значок и заголовок.
        let badge = Box()
        badge.fill = Palette.iconBg
        badge.radius = 18
        badge.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([badge.widthAnchor.constraint(equalToConstant: 36),
                                     badge.heightAnchor.constraint(equalToConstant: 36)])
        if let icon = symbol("exclamationmark.shield", size: 17, color: Palette.iconFg) {
            icon.translatesAutoresizingMaskIntoConstraints = false
            badge.addSubview(icon)
            NSLayoutConstraint.activate([icon.centerXAnchor.constraint(equalTo: badge.centerXAnchor),
                                         icon.centerYAnchor.constraint(equalTo: badge.centerYAnchor)])
        }
        let heading = label(option("--heading", option("--title", "agentmeister")), size: 16, weight: .semibold,
                            color: Palette.text, width: inner - 48)
        var titles: [NSView] = [heading]
        let context = option("--context", "")
        if !context.isEmpty {
            titles.append(label(context, size: 12, color: Palette.label, width: inner - 48))
        }
        let titleStack = NSStackView(views: titles)
        titleStack.orientation = .vertical
        titleStack.alignment = .leading
        titleStack.spacing = 2
        let header = NSStackView(views: [badge, titleStack])
        header.orientation = .horizontal
        header.alignment = .centerY
        header.spacing = 12
        header.translatesAutoresizingMaskIntoConstraints = false
        header.widthAnchor.constraint(equalToConstant: inner).isActive = true
        rows.append(header)

        let text = option("--text", "")
        if !text.isEmpty {
            rows.append(label(text, size: 13, color: Palette.text2, width: inner, lineSpacing: 3))
        }

        let code = option("--code", option("--detail", ""))
        if !code.isEmpty {
            let block = Box()
            block.fill = Palette.code
            block.border = Palette.codeBorder
            block.radius = 16
            let field = label(code, size: 12, color: Palette.codeText, width: inner - 32, lineSpacing: 5, mono: true)
            // длинная команда прокручивается внутри блока: иначе окно выше экрана и кнопок не достать
            let document = FlippedView()
            pin(field, in: document, inset: NSEdgeInsets(top: 14, left: 16, bottom: 14, right: 16))
            let scroll = NSScrollView()
            scroll.drawsBackground = false
            scroll.borderType = .noBorder
            scroll.hasVerticalScroller = true
            scroll.documentView = document
            document.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                document.topAnchor.constraint(equalTo: scroll.contentView.topAnchor),
                document.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor),
                document.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor),
            ])
            pin(scroll, in: block, inset: NSEdgeInsets())
            let height = ceil(field.fittingSize.height) + 28
            scroll.heightAnchor.constraint(equalToConstant: min(height, 260)).isActive = true
            // у длинной команды полоса прокрутки видна всегда: иначе ее хвост легко принять за конец
            scroll.autohidesScrollers = height <= 260
            if height > 260 { scroll.scrollerStyle = .legacy }
            block.layer?.masksToBounds = true
            block.translatesAutoresizingMaskIntoConstraints = false
            block.widthAnchor.constraint(equalToConstant: inner).isActive = true
            rows.append(block)
        }

        let human = option("--note", "")
        if !human.isEmpty {
            var parts: [NSView] = []
            if let lock = symbol("lock", size: 11, color: Palette.muted) { parts.append(lock) }
            parts.append(label(human, size: 12, color: Palette.muted, width: inner - 22))
            let line = NSStackView(views: parts)
            line.orientation = .horizontal
            line.alignment = .centerY
            line.spacing = 8
            line.translatesAutoresizingMaskIntoConstraints = false
            line.widthAnchor.constraint(equalToConstant: inner).isActive = true
            rows.append(line)
        }

        let allow = HumanButton(title: option("--allow", "Разрешить"), target: nil, action: nil)
        allow.bezelStyle = .rounded
        allow.controlSize = .large
        allow.bezelColor = Palette.confirm
        allow.isEnabled = false
        allow.onPress = { finish("allow") }
        let arming = Arming(button: allow)
        self.arming = arming
        let deny = NSButton(title: option("--deny", "Отказать"), target: self, action: #selector(denied))
        deny.bezelStyle = .rounded
        deny.controlSize = .large
        deny.keyEquivalent = "\u{1b}"
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            allow.tintProminence = .primary
            for button in [allow, deny] { button.borderShape = .capsule }
        }
        #endif
        // место слева от кнопок занято всегда: окно не прыгает, когда здесь появляется строка про чужое окно
        let cover = label("", size: 11, color: Palette.iconFg, width: 240)
        cover.maximumNumberOfLines = 2
        cover.cell?.truncatesLastVisibleLine = true
        cover.setContentHuggingPriority(.init(1), for: .horizontal)
        cover.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        let covered = option("--covered", "Поверх лежит окно программы {app}. Убери его, и кнопка заработает.")
        arming.onCover = { app in
            let text = app.map { covered.replacingOccurrences(of: "{app}", with: $0) } ?? ""
            guard cover.stringValue != text else { return }
            cover.preferredMaxLayoutWidth = cover.frame.width
            cover.attributedStringValue = styled(text, size: 11, color: Palette.iconFg)
        }
        let buttons = NSStackView(views: [cover, deny, allow])
        buttons.orientation = .horizontal
        buttons.spacing = 8
        buttons.translatesAutoresizingMaskIntoConstraints = false
        buttons.widthAnchor.constraint(equalToConstant: inner).isActive = true
        rows.append(buttons)

        let expiry = option("--expiry", "")
        var expiryField: NSTextField?
        if !expiry.isEmpty {
            let field = label(expiry.replacingOccurrences(of: "{left}", with: countdown(Int(timeout.rounded()))),
                              size: 11, color: Palette.muted, width: inner, align: .right)
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: inner).isActive = true
            expiryField = field
            rows.append(field)
        }

        let stack = NSStackView(views: rows)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 16
        if expiryField != nil { stack.setCustomSpacing(8, after: buttons) }

        // Лист: стекло macOS 26, на старых системах размытие с рамкой из дизайна.
        let sheet: NSView
        let content = NSView()
        pin(stack, in: content, inset: NSEdgeInsets(top: padding, left: padding, bottom: padding, right: padding))
        var glassSheet = false
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.cornerRadius = 28
            glass.tintColor = Palette.sheet
            content.translatesAutoresizingMaskIntoConstraints = false
            glass.contentView = content
            NSLayoutConstraint.activate([
                content.topAnchor.constraint(equalTo: glass.topAnchor),
                content.bottomAnchor.constraint(equalTo: glass.bottomAnchor),
                content.leadingAnchor.constraint(equalTo: glass.leadingAnchor),
                content.trailingAnchor.constraint(equalTo: glass.trailingAnchor),
            ])
            sheet = glass
            glassSheet = true
        } else {
            sheet = NSVisualEffectView()
        }
        #else
        sheet = NSVisualEffectView()
        #endif
        if !glassSheet, let blur = sheet as? NSVisualEffectView {
            blur.material = .popover
            blur.blendingMode = .behindWindow
            blur.state = .active
            blur.maskImage = NSImage(size: NSSize(width: 57, height: 57), flipped: false) { rect in
                NSColor.black.setFill()
                NSBezierPath(roundedRect: rect, xRadius: 28, yRadius: 28).fill()
                return true
            }
            blur.maskImage?.capInsets = NSEdgeInsets(top: 28, left: 28, bottom: 28, right: 28)
            blur.maskImage?.resizingMode = .stretch
            let tint = Box()
            tint.fill = Palette.sheet
            tint.border = Palette.sheetBorder
            tint.radius = 28
            pin(tint, in: blur, inset: NSEdgeInsets())
            pin(content, in: blur, inset: NSEdgeInsets())
        }
        sheet.translatesAutoresizingMaskIntoConstraints = false
        sheet.widthAnchor.constraint(equalToConstant: width).isActive = true

        window = Panel(contentRect: NSRect(x: 0, y: 0, width: width, height: 200),
                       styleMask: [.borderless], backing: .buffered, defer: false)
        window.title = option("--title", "agentmeister")
        window.isOpaque = false
        window.backgroundColor = .clear
        window.hasShadow = true
        window.isMovableByWindowBackground = true
        // Окно прозрачное, но тень и край macOS рисует по его прямоугольнику: за скругленным листом проступала
        // рамка с острыми углами. Содержимое обрезается по тому же скруглению, тогда тень повторяет лист.
        let holder = NSView()
        holder.wantsLayer = true
        holder.layer?.cornerRadius = 28
        holder.layer?.cornerCurve = .continuous
        holder.layer?.masksToBounds = true
        holder.layer?.backgroundColor = NSColor.clear.cgColor
        pin(sheet, in: holder, inset: NSEdgeInsets())
        window.contentView = holder
        window.delegate = self
        window.level = .screenSaver  // выше обычных панелей и рамок записи экрана: они кнопку не гасят
        window.isReleasedWhenClosed = false
        window.acceptsMouseMovedEvents = true
        arming.window = window
        window.setContentSize(sheet.fittingSize)
        window.layoutIfNeeded()
        window.invalidateShadow()
        window.center()
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)

        // Пауза, чтобы клик, начатый до появления окна, не попал в кнопку.
        arming.disarm("the window opened")
        let watch = Timer(timeInterval: 0.25, repeats: true) { _ in arming.checkCover() }
        RunLoop.main.add(watch, forMode: .common)
        self.watch = watch
        DispatchQueue.main.asyncAfter(deadline: .now() + timeout) { finish("timeout") }

        if let field = expiryField, expiry.contains("{left}") {
            ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
                let left = max(0, Int(deadline.timeIntervalSinceNow.rounded(.up)))
                field.attributedStringValue = styled(expiry.replacingOccurrences(of: "{left}", with: countdown(left)),
                                                     size: 11, color: Palette.muted, align: .right)
            }
        }
    }

    @objc func denied() { finish("deny") }

    func windowWillClose(_ notification: Notification) { finish("closed") }

    func windowDidMove(_ notification: Notification) { arming?.windowMoved() }
}

let app = NSApplication.shared
let delegate = Delegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
signal(SIGTERM) { _ in finish("closed") }
app.run()
