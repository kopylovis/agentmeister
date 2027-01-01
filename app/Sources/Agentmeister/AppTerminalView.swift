import AppKit
import Quartz
import SwiftTerm
import UniformTypeIdentifiers

/// Настройки встроенного браузера. Хранятся в UserDefaults, переключаются в Настройки → Браузер.
enum BrowserSettings {
    static let agentPlaceKey = "browserAgentPlace"
    static let linkPlaceKey = "browserLinkPlace"
    /// Где открываются страницы, которые открывает агент во вкладке через proxy: окно Agentmeister, отдельный профиль
    /// или браузер по умолчанию мимо proxy.
    static var agentPlace: LinkPlace {
        let place = agentPlace(.standard)
        // прежний выбор закрепляем сразу: иначе место страниц агента менялось бы вместе с местом ссылок
        if UserDefaults.standard.string(forKey: agentPlaceKey) == nil { UserDefaults.standard.set(place.rawValue, forKey: agentPlaceKey) }
        return place
    }

    /// Раньше был переключатель browserForAgent, а отдельный профиль страницы агента брали из места для ссылок.
    static func agentPlace(_ defaults: UserDefaults) -> LinkPlace {
        if let raw = defaults.string(forKey: agentPlaceKey), let place = LinkPlace(rawValue: raw), place != .ask { return place }
        if defaults.object(forKey: "browserForAgent") as? Bool == false { return .system }
        return defaults.string(forKey: linkPlaceKey) == LinkPlace.chrome.rawValue ? .chrome : .builtin
    }

    /// Страницы от агента идут через proxy. Нет, если для них выбран браузер по умолчанию.
    static var forAgent: Bool { agentPlace != .system }
    /// Где открыть ссылку, по которой кликнули во вкладке через proxy. По умолчанию спросить. До выбора места
    /// был переключатель browserForLinks, включенный значил встроенный браузер.
    static var linkPlace: LinkPlace {
        if let raw = UserDefaults.standard.string(forKey: linkPlaceKey), let place = LinkPlace(rawValue: raw) { return place }
        return UserDefaults.standard.bool(forKey: "browserForLinks") ? .builtin : .ask
    }
}

/// Ключ переводчика для ⌘⇧T: файл в ~/.config/agentmeister, как его сохраняет agentmeister translate key, или переменная
/// окружения. Без ключа перевод не начнется, вместо этого во вкладке карточка с полем для ключа.
@MainActor
enum TranslateKey {
    static var saved: Bool {
        let env = LoginEnvironment.shared
        let config = AppDirs.config
        let files = ["openrouter-key", "gemini-key"].map { (config as NSString).appendingPathComponent($0) }
        let inFile = files.contains { path in
            (try? String(contentsOfFile: path, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        }
        return inFile || ["OPENROUTER_API_KEY", "GEMINI_API_KEY"].contains { env[$0]?.isEmpty == false }
    }

    /// Чей ключ по виду, как key_provider в translate.py: nil, если не похож ни на один.
    nonisolated static func provider(_ key: String) -> String? {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.wholeMatch(of: #/sk-or-[A-Za-z0-9_-]{16,200}/#) != nil { return "OpenRouter" }
        if key.wholeMatch(of: #/(?:AIza[0-9A-Za-z_-]{30,60}|AQ\.[0-9A-Za-z_.-]{30,100})/#) != nil { return "Google AI Studio" }
        return nil
    }
}

/// Терминал вкладки. Отличается от SwiftTerm одним: ссылки http и https из вкладки через proxy может открыть
/// во встроенном браузере. Во вкладке входа так всегда, пока страницы агента идут через proxy. В остальных вкладках
/// место берется из настройки, по умолчанию приложение спрашивает (LinkPlaceSheet).
final class AppTerminalView: LocalProcessTerminalView {
    weak var tab: TerminalTab?
    /// Терминал этого вида: из него телефон и другой Mac получают адреса именованных ссылок.
    let core = TerminalCore()

    override init(frame: NSRect) {
        super.init(frame: frame)
        // оба обработчика ниже сработают сразу, еще до запуска процесса
        feed(text: "\u{1b}[?25l\u{1b}[?25h")
    }

    required init?(coder: NSCoder) { super.init(coder: coder) }

    nonisolated override func hideCursor(source: Terminal) {
        core.keep(source, cursor: false)
        super.hideCursor(source: source)
    }

    nonisolated override func showCursor(source: Terminal) {
        core.keep(source, cursor: true)
        super.showCursor(source: source)
    }

    /// Что набрано с последнего Enter. Байты, уходящие агенту, SwiftTerm мимо вида шлет прямо процессу, поэтому
    /// строка собирается из нажатий.
    private var line = TypedLine()

    /// Enter после /exit, а в терминале после exit: вкладка закроется, когда процесс завершится. Строку видно и по
    /// нажатиям, и на экране: нажатия не знают о вставке и истории, а экран отстает от быстрого набора.
    private func noteExitAsked(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) {
        guard let tab, tab.running, !modifiers.contains(.command) else { return }
        let enter = modifiers.isEmpty && (event.keyCode == 36 || event.keyCode == 76)
        // стрелки и прочие клавиши без текста приходят знаками из области F700
        let special = event.characters?.unicodeScalars.contains { (0xF700...0xF8FF).contains($0.value) } ?? true
        let bytes: [UInt8] = enter ? [0x0d] : special || event.keyCode == 36 ? [0x1b] : Array((event.characters ?? "").utf8)
        var asked = line.feed(bytes[...]).contains { TypedLine.asksToExit($0, terminal: tab.spec.terminal) }
        if enter, !asked, let screen = terminalContentSnapshot(region: .viewport),
           let row = screen.rows.first(where: { $0.absoluteRow == screen.cursorRow }) {
            let text = row.cells.prefix(screen.cursorColumn).map { $0.isBlank ? " " : $0.text }.joined()
            asked = TypedLine.asksToExit(prompt: text, terminal: tab.spec.terminal)
        }
        if asked { tab.exitAskedAt = Date() }
    }

    /// Ключ темы, которую TerminalThemes.apply уже поставила этому терминалу. nil, пока не ставила.
    var themeKey: String?

    /// Звонок: по настройке подсветить вкладку, проиграть звук или ничего.
    nonisolated override func bell(source: Terminal) {
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated {
                // во вкладке Codex звонок значит вопрос (LaunchSpec.codexQuestionFlags)
                if let tab = self?.tab, tab.spec.codexSession {
                    QuestionSound.asked(by: tab)
                    return
                }
                switch TerminalPrefs.bell {
                case "sound": NSSound.beep()
                case "tab": self?.tab?.markCompletion()
                default: break
                }
            }
        }
    }

    override func paste(_ sender: Any) {
        if tab?.inputBusy == true { return }
        holdingPlace { if !pasteImage() { super.paste(sender) } }
    }

    /// Строка, на которой прокрутка остается, пока печатают в закрепленное поле (PinnedInput).
    private var heldRow: Int?
    private var pinnedRow: Int? { tab?.pinnedInput.input != nil && scrollPosition < 1 ? core.topRow : nil }

    /// На любой ввод SwiftTerm прыгает к курсору, в конец вывода. Когда поле закреплено внизу, оно и так видно:
    /// прыжок отменяет scrolled, еще до кадра.
    private func holdingPlace<T>(_ body: () -> T) -> T {
        let outer = heldRow
        if outer == nil, let row = pinnedRow {
            heldRow = row
            tab?.followPinnedInput()
        }
        defer { heldRow = outer }
        return body()
    }

    /// То же для клавиши: ее SwiftTerm обработает после монитора, в том же проходе цикла событий. Enter отправляет
    /// запрос и возвращает к концу вывода, Page Up и Page Down прокручивают сами.
    private func holdPlace(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) {
        let enter = modifiers.isEmpty && (event.keyCode == 36 || event.keyCode == 76)
        let moves = event.type == .keyDown && (enter || event.keyCode == 116 || event.keyCode == 121)
        guard heldRow == nil, !moves, let row = pinnedRow else { return }
        heldRow = row
        tab?.followPinnedInput()
        DispatchQueue.main.async { [weak self] in self?.heldRow = nil }
    }

    /// Приложение само прокручивает вкладку, например по ⌘↓: место больше не держим.
    func leavePlace() { heldRow = nil }

    /// Отпускание клавиши и сами ⇧ ⌃ ⌥ ⌘ агент тоже может попросить (Codex просит), и SwiftTerm прыгает и на них.
    static func handleTerminalRelease(_ event: NSEvent) -> NSEvent? {
        (event.window?.firstResponder as? AppTerminalView)?.holdPlace(event, modifiers: [])
        return event
    }

    override func insertText(_ string: Any, replacementRange: NSRange) {
        holdingPlace { super.insertText(string, replacementRange: replacementRange) }
    }

    /// Диктовку и составные буквы SwiftTerm показывает у самого курсора, в полосе их не видно: идем к полю.
    override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        let text = (string as? NSAttributedString)?.string ?? string as? String ?? ""
        if !text.isEmpty, pinnedRow != nil {
            heldRow = nil
            tab?.scrollToInput()
        }
        super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
    }

    private var frozen: NSView?

    /// Положить снимок терминала поверх него самого, в те же границы, чтобы он совпадал с экраном до пикселя.
    /// Пока Claude Code переводит строку ввода в редакторе, видна вкладка, а не пустой экран редактора.
    func freeze() {
        guard frozen == nil, bounds.width > 0, bounds.height > 0,
              let rep = bitmapImageRepForCachingDisplay(in: bounds) else { return }
        cacheDisplay(in: bounds, to: rep)
        let image = NSImage(size: bounds.size)
        image.addRepresentation(rep)
        let view = NSImageView(frame: bounds)
        view.image = image
        // окно могут растянуть, пока идет перевод: снимок не тянется, а стоит в своем размере у верхнего левого
        // угла, остальное фон терминала. Через секунду-две Claude Code перерисует экран под новый размер
        view.imageScaling = .scaleNone
        view.imageAlignment = .alignTopLeft
        view.autoresizingMask = [.width, .height]
        view.wantsLayer = true
        // фон терминала рисует контейнер, а не сам SwiftTerm, и снимок вне букв прозрачен. Без своего фона
        // сквозь него видно живой экран, когда Claude Code уже вернулся из редактора
        view.layer?.backgroundColor = nativeBackgroundColor.cgColor
        // чуть притушить, чтобы карточка читалась
        let dim = CALayer()
        dim.backgroundColor = NSColor.black.withAlphaComponent(0.22).cgColor
        dim.frame = view.bounds
        dim.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        view.layer?.addSublayer(dim)
        addSubview(view)
        frozen = view
    }

    func unfreeze() {
        frozen?.removeFromSuperview()
        frozen = nil
    }

    static func handleTerminalKey(_ event: NSEvent) -> NSEvent? {
        // во время перевода строки ввода клавиши во вкладку не идут, Esc отменяет перевод; сочетания с ⌘ работают
        if let view = event.window?.firstResponder as? AppTerminalView, let tab = view.tab, tab.inputBusy,
           !event.modifierFlags.contains(.command) {
            if event.keyCode == 53 { tab.cancelInputTranslation() }  // Esc
            return nil
        }
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if let view = event.window?.firstResponder as? AppTerminalView {
            if event.type == .keyDown {
                view.holdPlace(event, modifiers: modifiers)
                view.tab?.lastUsed = Date()
                if modifiers.isEmpty, event.keyCode == 36 || event.keyCode == 76, let tab = view.tab, tab.asleep {
                    tab.wake()
                    return nil
                }
            }
            view.noteExitAsked(event, modifiers: modifiers)
            if view.handlePromptDelete(event, modifiers: modifiers) { return nil }
            if modifiers == .command, event.shortcutLetter == "x", view.cutPromptText() { return nil }
            if modifiers == .shift, [123, 124].contains(event.keyCode), view.tab?.spec.codexSession == true,
               let interaction = CodexInteraction.read(view.liveRows().map(\.text)),
               let sequence = interaction.choice.shiftArrow(event.keyCode).flatMap({ CodexInteraction.keys[$0] }) {
                view.endPromptKeys()
                view.press(sequence)
                return nil
            }
            // ⇧← ⇧→ по символу, ⌥⇧ и ⌃⇧ по слову, ⌘⇧ до края строки, ⌘⇧↑ ⌘⇧↓ до края ввода
            let arrows: [UInt16: Bool] = [123: false, 124: true, 126: false, 125: true]
            let vertical = event.keyCode == 126 || event.keyCode == 125
            let unit: PromptMouseLine.StepUnit? = switch modifiers.subtracting(.shift) {
            case [] where !vertical: .character
            case .option where !vertical, .control where !vertical: .word
            case .command: vertical ? .all : .line
            default: nil
            }
            if let forward = arrows[event.keyCode], modifiers.contains(.shift), let unit,
               view.tab?.spec.claudeSession == true || view.tab?.spec.codexSession == true,
               view.extendPromptSelection(forward: forward, unit: unit) {
                return nil
            }
            if event.type == .keyDown, !event.modifierFlags.contains(.command) || arrows[event.keyCode] != nil {
                view.endPromptKeys()
            }
        }
        if modifiers == .command, event.shortcutLetter == "a",
           let view = event.window?.firstResponder as? AppTerminalView, view.selectPromptText() { return nil }
        // картинка в поле первого запроса, там вставка только по ⌘V
        if modifiers == .command, event.shortcutLetter == "v", PromptPaste.handle(event) {
            return nil
        }
        guard modifiers == .control || modifiers == .command,
              event.characters == "\u{16}" || event.shortcutLetter == "v",
              let view = event.window?.firstResponder as? AppTerminalView,
              view.holdingPlace({ view.pasteImage() }) else { return event }
        return nil
    }

    /// Картинка из буфера или файлы изображений из Finder. Codex получает file URL, Claude Code путь,
    /// и оба превращают его в [Image #N]. Форматы, которых агент не знает, приходят уже в PNG (ImageFiles).
    private func pasteImage() -> Bool {
        guard let tab, tab.running, tab.spec.codexSession || tab.spec.claudeSession,
              let pasted = ImageFiles.read(.general),
              // среди файлов не только картинки: обычная вставка, как раньше
              pasted.others.isEmpty else { return false }
        if tab.spec.claudeSession, !pasted.images.isEmpty {
            pasteClaudeImages(pasted.images, text: pasted.images.map { Self.escaped($0.path) }.joined(separator: " "))
        } else if let url = pasted.images.first, pasted.images.count == 1 {
            pasteText(url.absoluteString)
        } else if !pasted.images.isEmpty {
            return false
        }
        ImageFiles.showError(pasted, window: window)
        return true
    }

    // Картинка в строке ввода Claude Code видна только как [Image #N], а файл Claude Code сохраняет лишь при
    // отправке. Поэтому номер N приложение узнает само: после вставки ищет на экране новый [Image #N] и
    // запоминает, какой файл вставило. Клик по [Image #N] показывает этот файл в Quick Look.
    private var pastedImages: [Int: URL] = [:]
    private var pastedImagesSession: String?
    private var imagePressTaken = false
    private var previewURL: URL?

    private func pasteClaudeImages(_ images: [URL], text: String) {
        let before = images.isEmpty ? [:] : imageTokenCounts()
        pasteText(text)
        if !images.isEmpty { claimImages(images, before: before, attempt: 0) }
    }

    /// Claude Code заменяет путь на [Image #N] не сразу. Новые номера ищем несколько раз, пока они не появятся.
    private func claimImages(_ images: [URL], before: [Int: Int], attempt: Int) {
        let delays = [0.1, 0.2, 0.4, 0.8, 1.6]
        guard attempt < delays.count else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[attempt]) { [weak self] in
            guard let self else { return }
            let added = self.imageTokenCounts().filter { $0.value > before[$0.key, default: 0] }.keys.sorted()
            if added.count < images.count, attempt + 1 < delays.count {
                self.claimImages(images, before: before, attempt: attempt + 1)
                return
            }
            self.syncImageSession()
            // номера у Claude Code только растут, новые картинки получают старшие
            for (number, url) in zip(added.suffix(images.count), images) { self.pastedImages[number] = url }
        }
    }

    /// /clear и перезапуск начинают нумерацию заново, старые номера к новой сессии не относятся.
    private func syncImageSession() {
        let session = tab?.sessionId
        if pastedImagesSession == nil {
            pastedImagesSession = session
        } else if let session, session != pastedImagesSession {
            pastedImages = [:]
            pastedImagesSession = session
        }
    }

    private func liveRows() -> [TerminalContentRowSnapshot] {
        guard let viewport = terminalContentSnapshot(region: .viewport) else { return [] }
        let top = viewport.liveTopRow
        return terminalContentSnapshot(region: .rows(top..<(top + viewport.dimensions.rows)))?.rows ?? []
    }

    private func imageTokenCounts() -> [Int: Int] {
        var counts: [Int: Int] = [:]
        for row in liveRows() {
            for token in Self.imageTokens(row.cells.map(\.text)) { counts[token.number, default: 0] += 1 }
        }
        return counts
    }

    /// [Image #N] в строке экрана: столбцы и номер. Одна ячейка это один столбец, поэтому ищем по ячейкам.
    static func imageTokens(_ cells: [String]) -> [(columns: ClosedRange<Int>, number: Int)] {
        let prefix = "[Image #".map(String.init)
        var found: [(columns: ClosedRange<Int>, number: Int)] = []
        var i = 0
        while i + prefix.count < cells.count {
            guard Array(cells[i..<(i + prefix.count)]) == prefix else {
                i += 1
                continue
            }
            var j = i + prefix.count
            var digits = ""
            while j < cells.count, let c = cells[j].first, cells[j].count == 1, c.isASCII, c.isNumber {
                digits.append(c)
                j += 1
            }
            if !digits.isEmpty, j < cells.count, cells[j] == "]", let number = Int(digits) {
                found.append((i...j, number))
                i = j + 1
            } else {
                i += 1
            }
        }
        return found
    }

    /// Файл картинки [Image #N], которую вставили во вкладку через приложение (⌘V или перетаскивание). nil, если
    /// номер не наш или файла уже нет. Окно правки ввода (⌘E) показывает по нему миниатюру.
    func pastedImageFile(_ number: Int) -> URL? {
        guard tab?.spec.claudeSession == true, !pastedImages.isEmpty else { return nil }
        syncImageSession()
        guard let url = pastedImages[number] else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else {
            pastedImages[number] = nil
            return nil
        }
        return url
    }

    private func imageUnderPointer(_ event: NSEvent) -> URL? {
        guard tab?.spec.claudeSession == true, !pastedImages.isEmpty,
              let viewport = terminalContentSnapshot(region: .viewport) else { return nil }
        syncImageSession()
        let index = characterIndex(for: event.locationInWindow)
        let cols = viewport.dimensions.cols
        guard cols > 0, index >= 0 else { return nil }
        let line = index / cols, col = index % cols
        guard viewport.rows.indices.contains(line) else { return nil }
        let token = Self.imageTokens(viewport.rows[line].cells.map(\.text)).first { $0.columns.contains(col) }
        guard let number = token?.number, let url = pastedImages[number] else { return nil }
        guard FileManager.default.fileExists(atPath: url.path) else {
            pastedImages[number] = nil
            return nil
        }
        return url
    }

    func showPreview(_ url: URL) {
        previewURL = url
        window?.makeFirstResponder(self)
        guard let panel = QLPreviewPanel.shared() else { return }
        if panel.isVisible, panel.dataSource === self {
            panel.reloadData()
        } else {
            panel.makeKeyAndOrderFront(nil)
        }
    }

    override func acceptsPreviewPanelControl(_ panel: QLPreviewPanel!) -> Bool {
        previewURL != nil
    }

    override func beginPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = self
        panel.reloadData()
    }

    override func endPreviewPanelControl(_ panel: QLPreviewPanel!) {
        panel.dataSource = nil
        previewURL = nil
    }

    override func scrolled(source: TerminalView, position: Double) {
        super.scrolled(source: source, position: position)
        if let row = heldRow, position >= 1 {
            heldRow = nil
            scrollTo(row: row, notifyAccessibility: false)
            heldRow = row
            return
        }
        tab?.scrolledTerminal()
    }

    // Файлы из Finder и скриншоты: путь вставляется в строку ввода, как в Terminal и iTerm2. Claude Code
    // по пути к картинке прикладывает ее к сообщению.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        Self.files(sender).isEmpty || tab?.running != true ? [] : .copy
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        draggingEntered(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        // картинки в форматах, которых Claude Code не знает, уходят копией в PNG, остальные файлы как есть
        let files = Self.files(sender).map { ImageFiles.isNative($0) ? $0 : Self.converted($0) }
        guard !files.isEmpty, tab?.running == true else { return false }
        window?.makeFirstResponder(self)
        let text = files.map { Self.escaped($0.path) }.joined(separator: " ") + " "
        holdingPlace {
            if tab?.spec.claudeSession == true {
                pasteClaudeImages(files.filter(ImageFiles.isNative), text: text)
            } else {
                pasteText(text)
            }
        }
        return true
    }

    private static func converted(_ url: URL) -> URL {
        guard (try? url.resourceValues(forKeys: [.contentTypeKey]))?.contentType?.conforms(to: .image) == true else { return url }
        return ImageFiles.attachable(url) ?? url
    }

    private static func files(_ sender: NSDraggingInfo) -> [URL] {
        sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
    }

    /// Путь для строки ввода: пробелы, кавычки и скобки через обратную косую черту, как при перетаскивании в Terminal.
    static func escaped(_ path: String) -> String {
        let special = Set(" \t\\'\"()[]{}&;|<>$`!*?#~")
        return path.map { special.contains($0) ? "\\" + String($0) : String($0) }.joined()
    }

    private var downloadPress: (point: NSPoint, label: String?, save: Bool)?

    /// `inRow` says the press was on an input row, a drag may also start above or below the input.
    private var promptPress: (line: PromptMouseLine, offset: Int, clicks: Int, inRow: Bool)?
    private var lastPromptDrag: NSEvent?
    /// Где нажали мышь на спящей вкладке.
    private var wakePress: NSPoint?
    private var promptSelection: (line: PromptMouseLine, range: Range<Int>, text: String)? {
        didSet { if promptSelection != nil || oldValue != nil { tab?.showPinnedSelection() } }
    }
    /// Ввод сейчас в полосе внизу (PinnedInput), а не на экране терминала. SwiftTerm выделяет только то, что на экране,
    /// поэтому выделенное во вводе рисует сама полоса.
    private var pinnedField: Bool { pinnedRow != nil && tab?.pinnedInput.input?.question == false }
    /// Нажатие мышью в полосе: что выделено им самим (слово, строка или пустое место под курсором).
    private var pinnedPress: (line: PromptMouseLine, range: Range<Int>, clicks: Int, dragged: Bool)?
    /// Выделение стрелками с Shift: неподвижный конец и куда ушел курсор агента. Экран за быстрыми нажатиями
    /// отстает, поэтому положение курсора помним сами.
    private var promptKeys: (line: PromptMouseLine, anchor: Int, head: Int)?
    /// The last drag started or ended in the prompt: on its rows or under them, not in the output above.
    private var promptTouched = false

    /// `onScreen`: только ввод, который виден в самом терминале, а не в полосе.
    private func promptLine(tokens: Bool = false, onScreen: Bool = false) -> (line: PromptMouseLine, top: Int, cell: CGSize)? {
        guard let tab, tab.running, !tab.inputBusy, !hasMarkedText(),
              tab.spec.claudeSession || tab.spec.codexSession,
              let viewport = terminalContentSnapshot(region: .viewport),
              let screen = pinnedField && !onScreen ? PinnedInput.live(self, viewport) : viewport,
              let line = PromptMouseLine(screen, agent: tab.spec.agent, tokens: tokens) else { return nil }
        // the caret covers the character under it, two columns wide over a wide one
        let cells = screen.rows.first { $0.absoluteRow == screen.cursorRow }?.cells ?? []
        let span = screen.cursorColumn < cells.count ? max(1, cells[screen.cursorColumn].width) : 1
        let cell = CGSize(width: caretFrame.width / CGFloat(span), height: caretFrame.height)
        return (line, screen.capturedRange.lowerBound, cell)
    }

    /// Where the pointer is in the input. `offset` is before the character under the pointer, as SwiftTerm starts and
    /// ends a highlight, `caret` is the character boundary nearest to it, where a click puts the cursor. A drag may
    /// start or end above or below the input, or out of the view: then it counts from the input start or the input
    /// end, and `inRow` is false. `inComposer` says the pointer is on the prompt rows or under them.
    private func promptHit(_ event: NSEvent, drag: Bool = false)
        -> (line: PromptMouseLine, offset: Int, caret: Int, inRow: Bool, inComposer: Bool)? {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let (line, top, cell) = promptLine(onScreen: true), line.columns > 0 else { return nil }
        var point = convert(event.locationInWindow, from: nil)
        // SwiftTerm counts the strip right of the last column as the next row
        let width = cell.width
        if width > 0 { point.x = min(max(point.x, 0), CGFloat(line.columns) * width - width / 2) }
        let index = bounds.contains(point) ? characterIndex(for: convert(point, to: nil)) : -1
        // out of the view: just above its top or below its bottom
        let row = index >= 0 ? top + index / line.columns : point.y > bounds.maxY ? top - 1 : Int.max
        if index >= 0, let offset = line.offset(row: row, column: index % line.columns) {
            let column = width > 0 ? Double(point.x / width) : Double(index % line.columns)
            return (line, offset, line.caretOffset(row: row, column: column) ?? offset, true, true)
        }
        guard drag else { return nil }
        let end = row < line.top ? 0 : line.length
        return (line, end, end, false, row >= line.top)
    }

    /// ⌘A in the agent's input highlights its text, as in a text field, and Delete then erases it. The highlight is
    /// SwiftTerm's own, made by a drag from the input start to its end, so ⌘C copies it too. False when the cursor is
    /// not in the input or the input is empty: then ⌘A selects the whole terminal as before.
    func selectPromptText() -> Bool {
        guard let (line, top, cell) = promptLine(tokens: true), line.length > 0 else { return false }
        promptKeys = nil
        guard let text = highlightPrompt(line, 0..<line.length, top: top, cell: cell),
              let range = pinnedField ? 0..<line.length
                  : line.selection(from: 0, to: line.length, word: false, selected: text) else {
            selectNone()
            return false
        }
        promptSelection = (line, range, text)
        promptTouched = true
        return true
    }

    /// ⇧← и ⇧→ выделяют по символу, с ⌥, ⌘ или Ctrl по слову: так же, как без Shift прыгает курсор агента (⌘← SwiftTerm
    /// шлет как Esc b). Курсор агента едет за подвижным концом, Delete стирает выделенное.
    func extendPromptSelection(forward: Bool, unit: PromptMouseLine.StepUnit) -> Bool {
        guard let (line, top, cell) = promptLine() else { return false }
        var keys: (line: PromptMouseLine, anchor: Int, head: Int) =
            promptKeys.flatMap { $0.line.sameInput(as: line) ? $0 : nil } ?? (line, line.caret, line.caret)
        let head = line.step(from: keys.head, forward: forward, unit: unit)
        let range = min(keys.anchor, head)..<max(keys.anchor, head)
        let move = line.movement(from: keys.head, to: head)
        keys.head = head
        promptKeys = keys
        promptSelection = nil
        if !move.isEmpty { holdingPlace { send(txt: move) } }
        if range.isEmpty {
            selectNone()
            return true
        }
        if let text = highlightPrompt(line, range, top: top, cell: cell) {
            promptSelection = (line, range, text)
            promptTouched = true
        }
        return true
    }

    /// Мышь в закрепленном поле. `row` это строка ввода от верхней, `column` столбец с долей: щелчок ставит курсор на
    /// ближайшую границу знака, протяжка выделяет, двойной щелчок берет слово, тройной строку. Выше и ниже ввода
    /// считается от его начала или конца.
    func pinnedMouseDown(row: Int, column: Double, clicks: Int) {
        tab?.lastUsed = Date()
        promptPress = nil
        promptSelection = nil
        promptKeys = nil
        pinnedPress = nil
        if selectionActive { selectNone() }
        guard let line = promptLine(tokens: true)?.line else { return }
        pinnedPress = (line, Self.pinnedRange(line, row, column, clicks), clicks, false)
        selectPinned(line, pinnedPress?.range ?? 0..<0)
    }

    func pinnedMouseDragged(row: Int, column: Double) {
        guard let press = pinnedPress else { return }
        let end = Self.pinnedRange(press.line, row, column, press.clicks)
        let range = min(press.range.lowerBound, end.lowerBound)..<max(press.range.upperBound, end.upperBound)
        if range != press.range { pinnedPress?.dragged = true }
        selectPinned(press.line, range)
    }

    func pinnedMouseUp(row: Int, column: Double) {
        defer { pinnedPress = nil }
        if tab?.asleep == true { tab?.wake() }
        // во вводе со вставкой или картинкой стрелки считают их одним знаком: курсор ушел бы не туда
        guard let press = pinnedPress, press.clicks == 1, !press.dragged, let line = promptLine()?.line,
              line.sameInput(as: press.line), line.rowRange.contains(line.top + row) else { return }
        let keys = line.movement(to: press.range.lowerBound)
        if !keys.isEmpty { self.press(keys) }
    }

    private static func pinnedRange(_ line: PromptMouseLine, _ row: Int, _ column: Double, _ clicks: Int) -> Range<Int> {
        let at = line.top + row
        guard line.rowRange.contains(at) else {
            let end = row < 0 ? 0 : line.length
            return end..<end
        }
        let column = min(max(column, 0), Double(line.columns) - 0.5)
        if clicks > 1, let offset = line.offset(row: at, column: Int(column)) {
            return clicks == 2 ? line.word(at: offset) : line.row(at: offset)
        }
        let caret = line.caretOffset(row: at, column: column) ?? line.length
        return caret..<caret
    }

    private func selectPinned(_ line: PromptMouseLine, _ range: Range<Int>) {
        promptSelection = range.isEmpty ? nil : (line, range, line.text(in: range))
        promptTouched = !range.isEmpty
    }

    var promptSelected: Bool { promptSelection != nil }

    /// Выделенное во вводе по строкам. Пусто, если ввод уже не тот, в котором выделяли.
    func promptSpans(in line: PromptMouseLine?) -> [PromptMouseLine.Span] {
        guard let edit = promptSelection, line.map({ $0.sameInput(as: edit.line) }) ?? true else { return [] }
        return edit.line.spans(of: edit.range)
    }

    func dropPromptSelection() {
        promptSelection = nil
        promptKeys = nil
    }

    /// ⌘C: выделенного в полосе у SwiftTerm нет.
    override func copy(_ sender: Any) {
        if let edit = promptSelection, !selectionActive { putOnPasteboard(edit.text) } else { super.copy(sender) }
    }

    /// Любая другая клавиша заканчивает выделение стрелками: следующее начнется от курсора. Выделение мышью SwiftTerm
    /// по этой клавише снимет сам, и возвращать его уже не нужно.
    func endPromptKeys() {
        promptSelection = nil
        guard promptKeys != nil else { return }
        promptKeys = nil
        if selectionActive { selectNone() }
    }

    nonisolated override func selectionChanged(source: Terminal) {
        super.selectionChanged(source: source)
        DispatchQueue.main.async { [weak self] in
            MainActor.assumeIsolated { self?.restorePromptSelection() }
        }
    }

    /// Пока агент работает, его вывод двигает поле ввода, и SwiftTerm снимает подсветку: под ней уже другой текст.
    /// Ввод при этом тот же, поэтому подсветка возвращается на него на новом месте. Кадр мог попасть на середину
    /// перерисовки, тогда поля на экране еще нет, и попытка повторяется.
    func restorePromptSelection(attempt: Int = 0) {
        // в полосе выделенное рисует она сама и сама следит, что ввод тот же
        guard let edit = promptSelection, !selectionActive, promptPress == nil, !pinnedField else { return }
        guard window?.firstResponder === self, NSEvent.pressedMouseButtons == 0 else {
            promptSelection = nil
            promptKeys = nil
            return
        }
        if let (line, top, cell) = promptLine(tokens: edit.line.hasTokens) {
            if line.sameInput(as: edit.line), let text = highlightPrompt(line, edit.range, top: top, cell: cell) {
                promptSelection = (line, edit.range, text)
                return
            }
        } else if attempt < 20 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                // за это время выделить могли другое
                guard let self, let now = self.promptSelection, now.line == edit.line, now.range == edit.range else { return }
                self.restorePromptSelection(attempt: attempt + 1)
            }
            return
        }
        promptSelection = nil
        promptKeys = nil
    }

    /// Подсветка SwiftTerm над частью ввода: его же выделение, протянутое мышью, поэтому ⌘C его копирует. В закрепленном
    /// поле ее рисует полоса. Возвращает выделенный текст.
    private func highlightPrompt(_ line: PromptMouseLine, _ range: Range<Int>, top: Int, cell: CGSize) -> String? {
        if pinnedField {
            if selectionActive { selectNone() }
            return line.text(in: range)
        }
        guard cell.width > 0, cell.height > 0, let window, let first = line.position(of: range.lowerBound),
              var last = line.position(of: range.upperBound) else { return nil }
        // a full last row: the highlight ends at the start of the row under it
        if last.column >= line.columns { last = (last.row + 1, 0) }
        func event(_ type: NSEvent.EventType, _ at: (row: Int, column: Int)) -> NSEvent? {
            let point = NSPoint(x: (CGFloat(at.column) + 0.5) * cell.width,
                                y: frame.height - (CGFloat(at.row - top) + 0.5) * cell.height)
            return NSEvent.mouseEvent(with: type, location: convert(point, to: nil), modifierFlags: [],
                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                      windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                      clickCount: 1, pressure: type == .leftMouseUp ? 0 : 1)
        }
        guard let down = event(.leftMouseDown, first), let drag = event(.leftMouseDragged, last),
              let up = event(.leftMouseUp, last) else { return nil }
        promptPress = nil
        lastPromptDrag = nil
        super.mouseDown(with: down)
        super.mouseDragged(with: drag)
        super.mouseUp(with: up)
        return getSelection()
    }

    private func finishPromptGesture(_ event: NSEvent) {
        defer {
            promptPress = nil
            lastPromptDrag = nil
        }
        // SwiftTerm keeps the last drag endpoint when the button is released.
        let end = promptHit(lastPromptDrag ?? event, drag: true)
        if end?.inComposer == true { promptTouched = true }
        guard let press = promptPress, let hit = end, hit.line.sameInput(as: press.line) else { return }
        // вывод агента сдвинул поле, пока кнопка была нажата: подсветка началась не на том тексте или пропала
        if hit.line.top != press.line.top, press.clicks == 1, press.offset != hit.offset {
            let range = min(press.offset, hit.offset)..<max(press.offset, hit.offset)
            if let (line, top, cell) = promptLine(onScreen: true), line.sameInput(as: hit.line),
               let text = highlightPrompt(line, range, top: top, cell: cell) {
                promptSelection = (line, range, text)
                promptTouched = true
            }
            return
        }
        if let text = getSelection(), !text.isEmpty {
            if let range = hit.line.selection(from: press.offset, to: hit.offset, word: press.clicks == 2, selected: text) {
                promptSelection = (hit.line, range, text)
            }
        } else if press.clicks == 1, press.inRow, hit.inRow, press.offset == hit.offset {
            // the hand shook a little during the click: SwiftTerm may keep an empty selection
            if selectionActive { selectNone() }
            let keys = hit.line.movement(to: hit.caret)
            if !keys.isEmpty { send(txt: keys) }
        }
    }

    private func handlePromptDelete(_ event: NSEvent, modifiers: NSEvent.ModifierFlags) -> Bool {
        guard modifiers.isEmpty, event.keyCode == 51 || event.keyCode == 117,
              tab?.spec.claudeSession == true || tab?.spec.codexSession == true,
              !hasMarkedText(), selectionActive || promptSelection != nil else { return false }
        // Delete would erase a character before the cursor and leave the highlight in place, for example on a
        // highlight across two rows of a long prompt. A highlight in the output lets Delete through.
        guard promptSelection != nil else { return promptTouched }
        erasePromptSelection()
        return true
    }

    /// ⌘X: выделенное во вводе уходит в буфер обмена и стирается. false, когда во вводе ничего не выделено.
    func cutPromptText() -> Bool {
        guard promptSelection != nil, !hasMarkedText() else { return false }
        erasePromptSelection(cut: true)
        return true
    }

    /// Пункт меню «Вырезать».
    @objc func cut(_ sender: Any?) {
        if !cutPromptText() { NSSound.beep() }
    }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        if promptSelection != nil, item.action == #selector(copy(_:)) { return true }
        return item.action == #selector(cut(_:)) ? promptSelection != nil : super.validateUserInterfaceItem(item)
    }

    private func erasePromptSelection(cut: Bool = false) {
        guard let edit = promptSelection else { return }
        // кусок ввода со вставкой или картинкой стрелками не стереть: его пока можно только скопировать
        if edit.line.hasTokens, edit.range != 0..<edit.line.length {
            NSSound.beep()
            return
        }
        let keys = promptKeys
        promptSelection = nil
        promptKeys = nil
        // выделено уже что-то другое, например весь терминал
        if selectionActive, getSelection() != edit.text { return }
        erasePrompt(edit.line, edit.range, head: keys?.head, cut: cut)
    }

    private func erasePrompt(_ line: PromptMouseLine, _ range: Range<Int>, head: Int?, cut: Bool, attempt: Int = 0) {
        let whole = range == 0..<line.length
        guard let current = promptLine(tokens: whole)?.line else {
            // агент посреди перерисовки: поля на экране сейчас нет
            guard attempt < 20, tab?.running == true else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.025) { [weak self] in
                self?.erasePrompt(line, range, head: head, cut: cut, attempt: attempt + 1)
            }
            return
        }
        // the text changed since the drag: the range is not what was highlighted
        guard current.sameInput(as: line) else { return }
        // на экране вместо вставки только ее метка. Полный текст отдает редактор Claude Code, без него вырезать
        // значило бы потерять вставку
        if cut, current.hasTokens, tab?.spec.claudeSession != true || tab?.canEditInput != true {
            NSSound.beep()
            return
        }
        if selectionActive { selectNone() }
        if cut, !current.hasTokens { putOnPasteboard(current.text(in: range)) }
        if whole {
            clearPromptInput(current, head: head, cut: cut)
            return
        }
        // after Shift+arrows the screen may not show the cursor where the last arrows took it yet
        let move = current.movement(from: head, to: range.lowerBound)
        let erase = String(repeating: "\u{1b}[3~", count: range.count)
        guard !move.isEmpty, let start = current.place(of: range.lowerBound) else {
            press(move + erase)
            return
        }
        // Several blanks at a wrap point show as one, so the count of arrows across rows can fall short. Erase only
        // once the cursor stands where the highlight begins, or text outside the highlight would go. The input itself
        // may move on the screen meanwhile.
        press(move)
        Task { @MainActor [weak self] in
            for _ in 0..<40 {
                try? await Task.sleep(for: .milliseconds(25))
                guard let self, self.tab?.running == true else { return }
                if let now = self.promptLine()?.line, let at = now.place(of: now.caret), at == start {
                    self.press(erase)
                    return
                }
            }
        }
    }

    /// Для тестов: клавиши, которые правка ввода отправила агенту.
    var onPress: ((String) -> Void)?

    private func press(_ keys: String) {
        onPress?(keys)
        holdingPlace { send(txt: keys) }
    }

    /// Куда кладет ⌘X. У тестов свой буфер, чтобы не трогать настоящий.
    var pasteboard = NSPasteboard.general

    private func putOnPasteboard(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// Стереть весь ввод. У Claude Code одним заходом в его редактор с пустым текстом: стрелки через переносы строк
    /// Claude Code считает не так, как видно на экране, и курсор не доходил до начала. У Codex, или если заход не
    /// вышел, стрелками в начало и Delete с запасом: лишние упрутся в края ввода. При вырезании редактор отдает
    /// и прежний текст, с раскрытыми вставками и без переносов экрана.
    private func clearPromptInput(_ line: PromptMouseLine, head: Int?, cut: Bool) {
        let keys = { [weak self] in
            let spare = line.length * 2 + 16
            self?.press(line.movement(from: spare, to: 0) + String(repeating: "\u{1b}[3~", count: spare))
        }
        guard let tab, tab.spec.claudeSession, tab.canEditInput, !tab.inputBusy else {
            keys()
            return
        }
        tab.callInputEditor(["mode": "write", "text": "", "force": true]) { [weak self] status in
            if status?["ok"] as? Bool == true {
                if cut { self?.putOnPasteboard(status?["was"] as? String ?? line.text(in: 0..<line.length)) }
            } else if cut, line.hasTokens {
                NSSound.beep()
            } else {
                keys()
            }
        }
    }

    override func mouseDown(with event: NSEvent) {
        tab?.lastUsed = Date()
        wakePress = tab?.asleep == true && event.clickCount == 1 && !event.modifierFlags.contains(.command) ? event.locationInWindow : nil
        promptPress = nil
        lastPromptDrag = nil
        promptSelection = nil
        promptKeys = nil
        promptTouched = false
        downloadPress = nil
        imagePressTaken = false
        if event.clickCount == 1, event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
           let url = imageUnderPointer(event) {
            imagePressTaken = true
            showPreview(url)
            return
        }
        if tab?.spec.codexSession == true, event.clickCount == 1,
           event.modifierFlags.contains(.command), event.modifierFlags.intersection([.control, .shift]).isEmpty,
           let snapshot = terminalContentSnapshot(region: .viewport) {
            let index = characterIndex(for: event.locationInWindow)
            let cols = snapshot.dimensions.cols
            if cols > 0, index >= 0, snapshot.rows.indices.contains(index / cols) {
                let row = snapshot.rows[index / cols]
                let label = CodexFiles.clicked(row, at: index % cols) ?? CodexImageDownload.label(in: row, at: index % cols)
                downloadPress = (event.locationInWindow, label, event.modifierFlags.contains(.option))
            }
        }
        if let hit = promptHit(event, drag: true) {
            promptTouched = hit.inComposer
            // a drag may start in the output above, on the rule over the input or under it and take the input too
            if event.clickCount == 1 || hit.inRow && event.clickCount == 2 {
                promptPress = (hit.line, hit.offset, event.clickCount, hit.inRow)
            }
        }
        super.mouseDown(with: event)
    }

    override func mouseDragged(with event: NSEvent) {
        downloadPress = nil
        if !imagePressTaken {
            super.mouseDragged(with: event)
            if selectionActive { lastPromptDrag = event }
        }
    }

    override func mouseUp(with event: NSEvent) {
        if imagePressTaken {
            imagePressTaken = false
            return
        }
        if let press = downloadPress,
           !event.modifierFlags.contains(.command) || hypot(event.locationInWindow.x - press.point.x,
                                                            event.locationInWindow.y - press.point.y) > 4 {
            downloadPress = nil
        }
        super.mouseUp(with: event)
        finishPromptGesture(event)
        // щелчок по спящей вкладке будит ее, а выделение текста мышью нет
        if let press = wakePress, hypot(event.locationInWindow.x - press.x, event.locationInWindow.y - press.y) <= 4 { tab?.wake() }
        wakePress = nil
        if let click = downloadPress, let label = click.label, let tab {
            let project = URL(fileURLWithPath: tab.spec.projectPath, isDirectory: true)
            if let file = CodexFiles(project: project).resolve(label), openCodexFile(file, save: click.save, project: project) {
                downloadPress = nil
                return
            }
            if let session = tab.sessionId {
                Task {
                    let url = await Task.detached(priority: .userInitiated) {
                        CodexImageDownload.source(label: label, session: session, project: project)
                    }.value
                    if let url { _ = openCodexFile(url, save: click.save, project: project) }
                }
            }
        }
        downloadPress = nil
    }

    private func openCodexFile(_ file: URL, save: Bool, project: URL) -> Bool {
        guard (try? file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }
        if save {
            saveClickedImage { CodexImageDownload.localImage(file, project: project) }
        } else {
            showPreview(file)
        }
        return true
    }

    private func saveClickedImage(_ source: @escaping @Sendable () -> URL?) {
        Task {
            do {
                let saved = try await Task.detached(priority: .userInitiated) { () throws -> URL? in
                    guard let url = source() else { return nil }
                    let folder = try FileManager.default.url(for: .downloadsDirectory, in: .userDomainMask,
                                                             appropriateFor: nil, create: true)
                    return try CodexImageDownload.save(url, in: folder)
                }.value
                if let saved { tab?.downloadedImage = saved }
            } catch {
                NSApp.presentError(error)
            }
        }
    }

    override func requestOpenLink(source: TerminalView, request: TerminalLinkRequest) {
        promptPress = nil
        if let click = downloadPress, let tab {
            downloadPress = nil
            let project = URL(fileURLWithPath: tab.spec.projectPath, isDirectory: true)
            if let link = URL(string: request.link), link.isFileURL || link.scheme == nil, link.host?.isEmpty != false,
               let url = CodexFiles(project: project).resolve(link.path), openCodexFile(url, save: click.save, project: project) { return }
        }
        // ссылку из терминала диалога входа диалог открывает сам, там же, где страницу от BROWSER
        if tab?.spec.signInDialog == true, let url = URL(string: request.link), ProxyBrowser.shared.offer(url) {
            return
        }
        if let spec = tab?.spec, spec.proxied,
           let url = URL(string: request.link), let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            // через подписку этой вкладки; подписки больше нет, и ссылка не откроется через другую
            let proxy = Backend.main?.state.proxy
            guard let port = proxy?.port(for: spec.subscription) ?? (proxy == nil ? ProxyBrowser.shared.port : nil) else { return }
            if spec.signIn {
                if BrowserSettings.forAgent {
                    ProxyBrowser.shared.open(url, port: port, via: spec.subscription)
                    return
                }
            } else {
                LinkOpener.click(url, window: window, port: port, via: spec.subscription)
                return
            }
        }
        super.requestOpenLink(source: source, request: request)
    }
}

/// Значок в Dock: число вкладок, которые ждут ответа, и один отскок, когда их стало больше, а окно не в фокусе.
@MainActor
enum DockAttention {
    static let key = "dock.attention"
    private static var last = 0

    static func update(waiting: Int) {
        defer { last = waiting }
        guard UserDefaults.standard.object(forKey: key) as? Bool ?? true else { return }
        let label = waiting > 0 ? String(waiting) : nil
        if NSApp.dockTile.badgeLabel != label { NSApp.dockTile.badgeLabel = label }
        if waiting > last, !NSApp.isActive { NSApp.requestUserAttention(.informationalRequest) }
    }
}

extension AppTerminalView: QLPreviewPanelDataSource {
    func numberOfPreviewItems(in panel: QLPreviewPanel!) -> Int {
        previewURL == nil ? 0 : 1
    }

    func previewPanel(_ panel: QLPreviewPanel!, previewItemAt index: Int) -> (any QLPreviewItem)! {
        previewURL as NSURL?
    }
}

/// Строка, которую набирают во вкладке, по нажатым клавишам. Стрелки, Tab и прочие управляющие клавиши
/// делают ее неизвестной до Enter: где курсор и что дописал агент, уже не понять. Ctrl+U и Ctrl+C очищают поле.
struct TypedLine {
    private var bytes: [UInt8] = []
    private var unknown = false

    /// Законченные Enter строки.
    mutating func feed(_ data: ArraySlice<UInt8>) -> [String] {
        var done: [String] = []
        for b in data {
            switch b {
            case 0x0d, 0x0a:
                if !unknown, let text = String(bytes: bytes, encoding: .utf8) { done.append(text) }
                bytes = []
                unknown = false
            case 0x7f, 0x08:
                // знак UTF-8 целиком: продолжения и первый байт
                while let last = bytes.popLast(), last & 0xC0 == 0x80 {}
            case 0x03, 0x15:
                bytes = []
                unknown = false
            case 0..<0x20:
                unknown = true
            default:
                bytes.append(b)
            }
        }
        return done
    }

    /// Команда выхода агента (/exit, /quit, у Ori Code еще /q) или shell во вкладке терминала (exit, logout).
    static func asksToExit(_ line: String, terminal: Bool) -> Bool {
        let t = line.trimmingCharacters(in: .whitespaces).lowercased()
        return terminal ? ["exit", "logout"].contains(t) : ["/exit", "/quit", "/q"].contains(t)
    }

    /// То же по строке экрана до курсора, вместе с приглашением ("❯ /exit", "~/app % exit"): важно последнее слово.
    /// Лишнее срабатывание ("echo exit") ничего не закроет, вкладка ждет еще и завершения процесса. Команду агента
    /// можно не дописать: Enter выберет ее из списка.
    static func asksToExit(prompt: String, terminal: Bool) -> Bool {
        guard let word = prompt.split(whereSeparator: { $0 == " " || $0 == "\u{a0}" }).last.map(String.init) else { return false }
        if asksToExit(word, terminal: terminal) { return true }
        return !terminal && word.count > 2 && ["/exit", "/quit"].contains { $0.hasPrefix(word.lowercased()) }
    }
}
