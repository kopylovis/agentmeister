import SwiftTerm
import SwiftUI

/// Строка отправленного запроса в прокрутке терминала.
struct PromptMark: Equatable {
    /// Сквозной номер строки буфера, как absoluteRow у снимков SwiftTerm: не меняется при прокрутке.
    let row: Int
    let text: String
    /// Строку с ❯ затерла перерисовка, и метка стоит на первой оставшейся строке запроса: text это не первая строка
    /// запроса, а одна из следующих.
    var headless = false
}

/// Что показать в закрепленной полосе: запрос, его номер из всех и сдвиг вверх, когда снизу подъезжает следующий.
struct StickyPrompt: Equatable {
    let mark: PromptMark
    /// Что написать в полосе: строка из вывода, а у метки без ❯ первая строка запроса из переписки.
    let text: String
    let index: Int
    let total: Int
    let offset: CGFloat
    /// Когда запрос отправлен, из переписки сессии. Nil, если строку не удалось сопоставить.
    let date: Date?
}

/// Запрос из переписки сессии: текст и время отправки.
struct SessionPrompt: Equatable {
    let text: String
    let date: Date
    let firstLine: String
    let renderedFirstLine: String?
    /// Весь текст запроса одной строкой, для меток без ❯: их строка в выводе из середины запроса. Только у Claude.
    let flat: String

    init(text: String, date: Date, agent: LaunchSpec.Agent) {
        self.text = text
        self.date = date
        let line = String(text.prefix(while: { !$0.isNewline }))
        firstLine = Self.normalized(line)
        if agent == .codex, line.contains(where: { "`*_[]#>".contains($0) }),
           let markdown = try? AttributedString(markdown: line) {
            renderedFirstLine = Self.normalized(String(markdown.characters))
        } else {
            renderedFirstLine = nil
        }
        flat = agent == .claude && text.contains(where: \.isNewline) ? Self.normalized(text) : ""
    }

    static func normalized(_ text: String) -> String {
        text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ").lowercased()
    }

    /// Короче этого строка метки без ❯ с запросом не сверяется: короткий кусок найдется и в чужом запросе.
    static let headlessMatch = 12

    func matches(_ shown: String, agent: LaunchSpec.Agent, headless: Bool = false) -> Bool {
        guard !firstLine.isEmpty, !shown.isEmpty else { return false }
        if headless { return shown.count >= Self.headlessMatch && flat.contains(shown) }
        return firstLine.hasPrefix(shown) || renderedFirstLine?.hasPrefix(shown) == true
            || (agent == .claude && shown.hasPrefix(firstLine))
    }
}

/// Строка списка запросов: запрос из переписки и его строка в выводе, если она еще в прокрутке терминала.
struct PromptEntry: Identifiable, Equatable {
    let id: Int
    let text: String
    let date: Date?
    let mark: PromptMark?
}

/// Результат прохода по буферу.
struct PromptScan: Equatable {
    var marks: [PromptMark]
    /// Сквозной номер верхней видимой строки.
    let top: Int
    /// Сквозной номер первой строки, которую терминал еще хранит. scrollTo(row:) считает от нее.
    let linesTop: Int
    let rows: Int
    /// Сквозной номер строки сразу за последней: вся высота буфера это bottom - linesTop.
    let bottom: Int
}

/// Ссылка на терминал для фонового потока. Снимки SwiftTerm берут его замок сами и безопасны из любого потока.
struct TerminalRef: @unchecked Sendable {
    let view: TerminalView
}

/// Запросы вкладки. Прокрутка выше живого экрана больше не меняется, поэтому ее строки читаются один раз, порциями,
/// а живой экран перечитывается при каждом проходе. Смена ширины перестраивает переносы и сбрасывает все.
final class PromptIndex: @unchecked Sendable {
    private let lock = NSLock()
    private var cols = 0
    private var scanned = 0
    private var history: [PromptMark] = []
    /// Разбор строк на конце прочитанной прокрутки: живой экран продолжает с него.
    private var markState = MarkState()
    /// Новая ширина, которая еще не простояла settle, и с какого момента она держится.
    private var pendingCols = 0
    private var pendingSince = Date.distantPast
    /// Сколько новая ширина должна простоять, прежде чем прокрутка перечитывается заново. Пока окно тянут или
    /// панель выезжает, ширина меняется почти на каждом проходе, и полный проход по прокрутке (10 000 строк под
    /// замком терминала) шел бы каждые 150 мс как раз тогда, когда интерфейс должен двигаться плавно.
    static let settle: TimeInterval = 0.3

    /// Итог прохода: запросы, ширина еще меняется (прошлый результат остается), или буфер сейчас не читается
    /// (полноэкранный режим, терминала еще нет).
    enum Pass {
        case scan(PromptScan)
        case settling
        case unavailable
    }

    func update(_ ref: TerminalRef, agent: LaunchSpec.Agent, now: Date = Date()) -> Pass {
        lock.lock()
        defer { lock.unlock() }
        let view = ref.view
        guard view.terminalInputStateSnapshot()?.isAlternateBuffer == false,
              let viewport = view.terminalContentSnapshot(region: .viewport), viewport.bufferKind == .normal,
              let origin = view.terminalContentSnapshot(region: .rows(0..<0)) else { return .unavailable }
        let linesTop = origin.capturedRange.lowerBound
        let liveTop = viewport.liveTopRow
        let rows = viewport.dimensions.rows
        let width = viewport.dimensions.cols
        if width != cols, cols != 0 {
            if width != pendingCols {
                pendingCols = width
                pendingSince = now
                return .settling
            }
            if now.timeIntervalSince(pendingSince) < Self.settle { return .settling }
        }
        pendingCols = 0
        // другая ширина или очищенная прокрутка: номера строк стали другими
        if width != cols || liveTop < scanned {
            cols = width
            scanned = 0
            history = []
            markState.inBlock = false
        }
        scanned = max(scanned, linesTop)
        if let first = history.first, first.row < linesTop {
            history.removeAll { $0.row < linesTop }
        }
        while scanned < liveTop {
            let end = min(scanned + 600, liveTop)
            guard let chunk = view.terminalContentSnapshot(region: .rows(scanned..<end)) else { break }
            history += Self.marks(chunk.rows, agent: agent, state: &markState)
            scanned = end
        }
        // не прокручено назад: живой экран и есть видимая часть, второй снимок не нужен
        let liveRows = viewport.capturedRange.lowerBound == liveTop && viewport.rows.count == rows ? viewport.rows
            : view.terminalContentSnapshot(region: .rows(liveTop..<(liveTop + rows)))?.rows ?? []
        var liveState = markState
        let live = Self.marks(liveRows, agent: agent, state: &liveState)
        return .scan(PromptScan(marks: history + live, top: viewport.capturedRange.lowerBound, linesTop: linesTop, rows: rows,
                                bottom: liveTop + rows))
    }

    private var mergedKey: (marks: [PromptMark], count: Int, last: String?)?
    private var mergedValue: [PromptEntry] = []

    /// SessionPrompts.merge, но только когда строки в выводе или запросы переписки изменились. Проход идет каждые
    /// 150 мс, а меняется что-то редко, merge же приводит текст каждой строки заново.
    func merged(_ marks: [PromptMark], _ prompts: [SessionPrompt], agent: LaunchSpec.Agent) -> [PromptEntry] {
        lock.lock()
        defer { lock.unlock() }
        if let key = mergedKey, key.count == prompts.count, key.last == prompts.last?.text, key.marks == marks {
            return mergedValue
        }
        let out = SessionPrompts.merge(marks, prompts, agent: agent)
        mergedKey = (marks, prompts.count, prompts.last?.text)
        mergedValue = out
        return out
    }

    /// Что разбор строк помнит между ними. Claude Code выводит запрос блоком на цветном фоне, ❯ только в первой
    /// строке, продолжение с отступом. Если перерисовка затерла строку с ❯ (так бывает, когда ширина меняется в
    /// момент отправки), запрос узнается по началу блока на том же фоне. Цвет фона берется из строк с ❯ этого же
    /// вывода, а не задан здесь: он свой у каждой темы Claude Code.
    struct MarkState {
        var backgrounds: Set<Attribute.Color> = []
        /// Прошлая строка лежит на фоне запроса.
        var inBlock = false
    }

    static func marks(_ rows: [TerminalContentRowSnapshot], agent: LaunchSpec.Agent, state: inout MarkState) -> [PromptMark] {
        var out: [PromptMark] = []
        for row in rows {
            if let mark = mark(row, agent: agent, state: &state) { out.append(mark) }
        }
        return out
    }

    static func mark(_ row: TerminalContentRowSnapshot, agent: LaunchSpec.Agent) -> PromptMark? {
        var state = MarkState()
        return mark(row, agent: agent, state: &state)
    }

    static func mark(_ row: TerminalContentRowSnapshot, agent: LaunchSpec.Agent, state: inout MarkState) -> PromptMark? {
        let wasInBlock = state.inBlock
        let background = row.cells.first?.attribute.bg
        state.inBlock = background.map { state.backgrounds.contains($0) } ?? false
        guard !row.isWrapped, let first = row.cells.firstIndex(where: { !$0.isBlank }) else { return nil }
        let cell = row.cells[first]
        switch agent {
        case .agy, .ori: return nil
        case .claude:
            if cell.text == "❯", cell.attribute.bg != .defaultColor, cell.attribute.bg != .defaultInvertedColor {
                state.backgrounds.insert(cell.attribute.bg)
                state.inBlock = true
            } else {
                // начало блока на фоне запроса без ❯: отступ продолжения (две клетки и больше), весь на том же фоне
                guard state.inBlock, !wasInBlock, let background,
                      let start = row.cells.firstIndex(where: { !$0.isBlank && $0.text != " " }), start >= 2,
                      row.cells[..<start].allSatisfy({ $0.attribute.bg == background }) else { return nil }
                let text = row.text.trimmingCharacters(in: .whitespaces)
                return PromptMark(row: row.absoluteRow, text: text, headless: true)
            }
        case .codex:
            // У отправленного текста знак бледный, у диктовки красный. В поле ввода знак без затемнения.
            guard first == 0, cell.text == "›", cell.attribute.style.contains(.bold),
                  cell.attribute.style.contains(.dim) || cell.attribute.fg == .ansi256(code: 1) else { return nil }
        }
        var text = row.text.trimmingCharacters(in: .whitespaces)
        text = String(text.dropFirst()).trimmingCharacters(in: .whitespaces)
        return PromptMark(row: row.absoluteRow, text: text)
    }
}

/// Запросы пользователя из переписки сессии. Переписка растет до мегабайт, поэтому читается только дописанное
/// с прошлого раза. Служебные записи (уведомления фоновых задач, напоминания, прерывания, вывод команд, подписи
/// к картинкам) запросами не считаются.
enum SessionPrompts {
    private final class Cursor {
        var offset: UInt64 = 0
        var prompts: [SessionPrompt] = []
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var cursors: [String: Cursor] = [:]
    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let service = ["<task-notification", "<system-reminder", "[Request interrupted", "<command-",
                                  "<local-command", "Caveat:", "[Image: source"]

    static func list(_ sessionId: String, agent: LaunchSpec.Agent) -> [SessionPrompt] {
        let path = agent == .codex ? SessionContext.codexFile(sessionId) : SessionContext.file(sessionId)
        guard let path, let handle = FileHandle(forReadingAtPath: path) else { return [] }
        defer { try? handle.close() }
        lock.lock()
        defer { lock.unlock() }
        let cursor = cursors[path] ?? Cursor()
        cursors[path] = cursor
        let size = (try? handle.seekToEnd()) ?? 0
        if size < cursor.offset {
            cursor.offset = 0
            cursor.prompts = []
        }
        guard size > cursor.offset else { return cursor.prompts }
        try? handle.seek(toOffset: cursor.offset)
        guard let data = try? handle.readToEnd(), let lastNewline = data.lastIndex(of: UInt8(ascii: "\n")) else { return cursor.prompts }
        let complete = data[data.startIndex...lastNewline]
        cursor.offset += UInt64(complete.count)
        for line in complete.split(separator: UInt8(ascii: "\n")) {
            let raw = Data(line)
            // запросы пользователя: до JSON отсеиваем по байтам ответы модели, вывод инструментов и картинки.
            // Строка переписки бывает в мегабайты, а при первом открытии большой сессии читается весь файл
            if agent == .codex {
                guard TranscriptBytes.contains(raw, "\"user_message\"") || TranscriptBytes.contains(raw, "\"UserMessage\"") else { continue }
            } else {
                guard TranscriptBytes.contains(raw, "\"user\""), !TranscriptBytes.contains(raw, "\"tool_result\"") else { continue }
            }
            guard let o = try? JSONSerialization.jsonObject(with: raw) as? [String: Any] else { continue }
            let content = agent == .codex ? codexText(o) : claudeText(o)
            guard let text = content?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { continue }
            let date = (o["timestamp"] as? String).flatMap { iso.date(from: $0) } ?? Date()
            cursor.prompts.append(SessionPrompt(text: text, date: date, agent: agent))
        }
        return cursor.prompts
    }

    static func codexText(_ record: [String: Any]) -> String? {
        guard record["type"] as? String == "event_msg", let event = record["payload"] as? [String: Any] else { return nil }
        switch event["type"] as? String {
        case "user_message":
            return event["message"] as? String
        case "item_completed":
            guard let item = event["item"] as? [String: Any], item["type"] as? String == "UserMessage",
                  let content = item["content"] as? [[String: Any]] else { return nil }
            return content.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        default:
            return nil
        }
    }

    private static func claudeText(_ o: [String: Any]) -> String? {
        guard o["type"] as? String == "user", o["isMeta"] as? Bool != true,
              let message = o["message"] as? [String: Any] else { return nil }
        let text: String
        if let plain = message["content"] as? String {
            text = plain
        } else if let blocks = message["content"] as? [[String: Any]],
                  !blocks.contains(where: { $0["type"] as? String == "tool_result" }) {
            text = blocks.compactMap { $0["type"] as? String == "text" ? $0["text"] as? String : nil }.joined(separator: "\n")
        } else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return service.contains(where: { trimmed.hasPrefix($0) }) ? nil : trimmed
    }

    /// Свести запросы из переписки со строками в выводе. Идем с конца: последние запросы точно на экране, а самые
    /// старые могли уйти из прокрутки. Строка в выводе это первая строка запроса, иногда обрезанная по ширине.
    static func merge(_ marks: [PromptMark], _ prompts: [SessionPrompt], agent: LaunchSpec.Agent) -> [PromptEntry] {
        var paired: [Int: Int] = [:]   // индекс запроса -> индекс строки
        var i = marks.count - 1
        var j = prompts.count - 1
        while i >= 0 && j >= 0 {
            let shown = SessionPrompt.normalized(marks[i].text).trimmingCharacters(in: CharacterSet(charactersIn: "…"))
            if prompts[j].matches(shown, agent: agent, headless: marks[i].headless) {
                paired[j] = i
                i -= 1
                j -= 1
            } else if !shown.isEmpty, j > 0,
                      let k = (0..<j).reversed().first(where: { prompts[$0].matches(shown, agent: agent, headless: marks[i].headless) }) {
                // запросы между ними в выводе не нашлись (ушли с экрана при перерисовке или из другой вкладки): пропускаем
                j = k
            } else {
                // строка в выводе без запроса в переписке: оставим ее без времени
                i -= 1
            }
        }
        var out: [PromptEntry] = []
        var used = Set<Int>()
        for (index, prompt) in prompts.enumerated() {
            let mark = paired[index].map { marks[$0] }
            if let m = paired[index] { used.insert(m) }
            out.append(PromptEntry(id: out.count, text: prompt.text, date: prompt.date, mark: mark))
        }
        if agent == .codex { return out }
        // строки вывода, которых нет в переписке (другая сессия в этой вкладке до перезапуска): по месту в выводе
        for (index, mark) in marks.enumerated() where !used.contains(index) {
            let at = out.firstIndex { $0.mark.map { $0.row > mark.row } ?? false } ?? out.count
            out.insert(PromptEntry(id: 0, text: mark.text, date: nil, mark: mark), at: at)
        }
        return out.enumerated().map { PromptEntry(id: $0.offset, text: $0.element.text, date: $0.element.date, mark: $0.element.mark) }
    }
}

/// Запросы вкладки для закрепленной полосы, меток и списка. Меняется с каждой строкой вывода (сдвигаются top и
/// bottom), поэтому живет отдельно от TerminalTab: иначе каждая строка перерисовывала бы все виды вкладки.
@MainActor
final class PromptModel: ObservableObject {
    /// Закрепленный запрос над терминалом и то, из чего он посчитан.
    @Published var sticky: StickyPrompt?
    /// Все запросы вкладки для списка и меток на полосе прокрутки: из переписки и из вывода.
    @Published var entries: [PromptEntry] = []
    @Published var scan: PromptScan?
    let index = PromptIndex()
}

extension TerminalTab {
    /// Высота закрепленной полосы и отступ терминала от верха контейнера (TerminalHost).
    static let stickyHeight: CGFloat = 34
    static let terminalTopInset: CGFloat = 14

    /// Перечитать запросы и пересчитать закрепленную полосу.
    func refreshPrompts() async {
        guard spec.claudeSession || spec.codexSession else {
            if prompts.sticky != nil { prompts.sticky = nil }
            return
        }
        // во время перевода по ⌘⇧T Claude Code в редакторе и экран пуст: закрепленная строка остается прежней
        if inputBusy { return }
        let ref = TerminalRef(view: view)
        let index = prompts.index
        let sid = sessionId
        let agent = spec.agent
        let result: (scan: PromptScan?, entries: [PromptEntry])? = await Task.detached(priority: .userInitiated) {
            var scan: PromptScan?
            switch index.update(ref, agent: agent) {
            case .settling: return nil
            case .unavailable: scan = nil
            case .scan(let found): scan = found
            }
            let list = scan == nil ? [] : sid.map { SessionPrompts.list($0, agent: agent) } ?? []
            let entries = index.merged(scan?.marks ?? [], list, agent: agent)
            if agent == .codex { scan?.marks = entries.compactMap(\.mark) }
            return (scan, entries)
        }.value
        guard let result, !Task.isCancelled, sessionId == sid else { return }
        if prompts.scan != result.scan { prompts.scan = result.scan }
        if prompts.entries != result.entries { prompts.entries = result.entries }
        let next = computeSticky()
        if prompts.sticky != next { prompts.sticky = next }
    }

    /// Закреплен последний запрос, чья строка ушла под полосу. Следующий, подъезжая снизу, выталкивает полосу вверх.
    private func computeSticky() -> StickyPrompt? {
        guard let scan = prompts.scan, scan.rows > 0, !scan.marks.isEmpty else { return nil }
        let cell = view.bounds.height / CGFloat(scan.rows)
        guard cell > 0 else { return nil }
        let y = { (mark: PromptMark) in Self.terminalTopInset + CGFloat(mark.row - scan.top) * cell }
        let under = { (mark: PromptMark) in y(mark) + cell / 2 < Self.stickyHeight }
        guard let current = scan.marks.lastIndex(where: under) else { return nil }
        var offset: CGFloat = 0
        if current + 1 < scan.marks.count {
            offset = min(0, y(scan.marks[current + 1]) - Self.stickyHeight)
        }
        let mark = scan.marks[current]
        let entry = prompts.entries.first { $0.mark == mark }
        let text = mark.headless ? entry.map { String($0.text.prefix(while: { !$0.isNewline })) } ?? mark.text : mark.text
        return StickyPrompt(mark: mark, text: text, index: current + 1, total: scan.marks.count, offset: offset, date: entry?.date)
    }

    /// Прокрутить так, чтобы строка запроса встала первой, а ответ начался под полосой.
    func scrollToPrompt(_ mark: PromptMark) {
        guard let scan = prompts.scan else { return }
        view.scrollTo(row: mark.row - scan.linesTop)
        Task { await refreshPrompts() }
    }

    /// ⌘↑ и ⌘↓. Вверх сначала к началу текущего ответа, потом к предыдущему запросу. Вниз за последним запросом
    /// к концу вывода.
    func jumpPrompt(forward: Bool) {
        guard let scan = prompts.scan, !scan.marks.isEmpty else { return }
        let marks = scan.marks
        let current = prompts.sticky.map { $0.index - 1 }
        let target: Int?
        if forward {
            target = current.map { $0 + 1 } ?? marks.firstIndex { $0.row > scan.top }
        } else if let current {
            target = marks[current].row == scan.top ? current - 1 : current
        } else {
            target = marks.lastIndex { $0.row < scan.top }
        }
        if let target, marks.indices.contains(target) {
            scrollToPrompt(marks[target])
        } else if forward {
            view.scroll(toPosition: 1)
            Task { await refreshPrompts() }
        }
    }

    /// Терминал вкладки сейчас виден: окно на экране, не свернуто и не закрыто другими окнами целиком.
    var terminalVisible: Bool {
        guard let window = view.window else { return false }
        return window.isVisible && window.occlusionState.contains(.visible)
    }
}

/// Закрепленный запрос над терминалом вкладки агента. Пока окно впереди, раз в 150 мс перечитывает запросы, за
/// неактивным окном реже, а за скрытым не перечитывает.
struct StickyPromptBar: View {
    @EnvironmentObject var backend: Backend
    let tab: TerminalTab
    @ObservedObject private var model: PromptModel
    @State private var listing = false

    init(tab: TerminalTab) {
        self.tab = tab
        _model = ObservedObject(wrappedValue: tab.prompts)
    }

    var l: L { L(backend.state.lang) }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear.allowsHitTesting(false)
            if let sticky = model.sticky {
                bar(sticky)
                    .offset(y: sticky.offset)
            }
            PromptTicks(tab: tab, l: l)
        }
        .clipped()
        .task(id: tab.id) {
            while !Task.isCancelled {
                if tab.terminalVisible { await tab.refreshPrompts() }
                try? await Task.sleep(for: .milliseconds(NSApp.isActive ? 150 : 600))
            }
        }
    }

    private func bar(_ sticky: StickyPrompt) -> some View {
        HStack(spacing: 10) {
            Button { tab.scrollToPrompt(sticky.mark) } label: {
                HStack(spacing: 8) {
                    Text(tab.spec.codexSession ? "›" : "❯").foregroundStyle(Ink.faint)
                    Text(sticky.text)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .foregroundStyle(Ink.text)
                    Spacer(minLength: 0)
                }
                .font(.system(size: 12, design: .monospaced))
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(l.t("К началу ответа на этот запрос", "Back to the start of this answer") + "\n" + sticky.text)
            if let date = sticky.date {
                Text(date, format: .dateTime.hour().minute())
                    .font(.system(size: 11))
                    .monospacedDigit()
                    .foregroundStyle(Ink.faint)
            }
            PromptCounter(index: sticky.index, total: sticky.total, l: l) { listing = true }
            .popover(isPresented: $listing, arrowEdge: .bottom) {
                PromptList(tab: tab, l: l) { listing = false }
            }
            PromptArrow(icon: "chevron.up", title: l.t("Предыдущий запрос", "Previous prompt"), action: .previousPrompt) { tab.jumpPrompt(forward: false) }
            PromptArrow(icon: "chevron.down", title: l.t("Следующий запрос", "Next prompt"), action: .nextPrompt) { tab.jumpPrompt(forward: true) }
        }
        .promptBar()
    }
}

extension View {
    /// Подложка полосы с запросом: своей вкладки и вкладки другого Mac.
    func promptBar() -> some View {
        padding(.leading, 16)
            .padding(.trailing, 8)
            .frame(height: TerminalTab.stickyHeight)
            .background {
                Rectangle().fill(.ultraThinMaterial)
                    .overlay(Rectangle().fill(Ink.terminalBg.opacity(0.55)))
                    .overlay(alignment: .bottom) { Rectangle().fill(Ink.hairline).frame(height: 1) }
                    .shadow(color: .black.opacity(0.35), radius: 6, y: 3)
            }
    }
}

/// Номер закрепленного запроса из всех, нажатие открывает их список.
struct PromptCounter: View {
    let index: Int
    let total: Int
    let l: L
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 4) {
                Text("\(index) / \(total)").monospacedDigit()
                Image(systemName: "chevron.down").font(.system(size: 7, weight: .bold))
            }
            .font(.system(size: 11))
            .foregroundStyle(Ink.text2)
            .padding(.horizontal, 8)
            .frame(height: 22)
            .background(Capsule().fill(Ink.chip))
            .contentShape(Capsule())
        }
        .buttonStyle(.hoverCapsule())
        .help(l.t("Все запросы этой вкладки", "All prompts of this tab"))
    }
}

struct PromptArrow: View {
    let icon: String
    let title: String
    let action: ShortcutAction
    let run: () -> Void

    var body: some View {
        Button(action: run) {
            Image(systemName: icon)
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(Ink.text2)
                .frame(width: 24, height: 24)
                .background(Circle().fill(Ink.chip))
        }
        .buttonStyle(.hoverCircle())
        .shortcutHelp(title, action)
        .accessibilityLabel(title)
    }
}

/// Метки запросов на правом краю терминала, как на полосе прокрутки: место каждого запроса во всем выводе.
/// Текущая ярче. Наведение показывает текст запроса, клик переходит к нему.
struct PromptTicks: View {
    let tab: TerminalTab
    let l: L
    @ObservedObject private var model: PromptModel
    @State private var hovered: PromptMark?

    init(tab: TerminalTab, l: L) {
        self.tab = tab
        self.l = l
        _model = ObservedObject(wrappedValue: tab.prompts)
    }

    var body: some View {
        GeometryReader { geo in
            if let scan = model.scan, scan.bottom - scan.linesTop > scan.rows, !scan.marks.isEmpty {
                let top = TerminalTab.terminalTopInset
                let height = max(1, geo.size.height - top - 6)
                let total = CGFloat(scan.bottom - scan.linesTop)
                let entries = model.entries
                ZStack(alignment: .topTrailing) {
                    ForEach(scan.marks, id: \.row) { mark in
                        let y = top + height * CGFloat(mark.row - scan.linesTop) / total
                        let current = model.sticky?.mark == mark
                        Button { tab.scrollToPrompt(mark) } label: {
                            Capsule()
                                .fill(current || hovered == mark ? Ink.modeOn : Ink.link.opacity(0.75))
                                .frame(width: current || hovered == mark ? 8 : 6, height: current ? 3 : 2)
                                .frame(width: 10, height: 7)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { inside in hovered = inside ? mark : (hovered == mark ? nil : hovered) }
                        .position(x: geo.size.width - 5, y: y)
                        .accessibilityLabel(l.t("Перейти к запросу", "Go to the prompt") + " " + mark.text)
                    }
                    if let hovered {
                        let y = top + height * CGFloat(hovered.row - scan.linesTop) / total
                        let date = entries.first { $0.mark == hovered }?.date
                        VStack(alignment: .leading, spacing: 2) {
                            if let date {
                                Text(date, format: .dateTime.hour().minute()).font(.system(size: 10)).foregroundStyle(Ink.faint)
                            }
                            Text(hovered.text).font(.system(size: 12)).foregroundStyle(Ink.text).lineLimit(3)
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: 360, alignment: .leading)
                        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(.regularMaterial))
                        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Ink.hairline))
                        .shadow(color: .black.opacity(0.35), radius: 8, y: 3)
                        .fixedSize(horizontal: false, vertical: true)
                        .position(x: max(190, geo.size.width - 200), y: min(max(30, y), geo.size.height - 30))
                        .allowsHitTesting(false)
                    }
                }
            }
        }
    }
}

/// Список запросов вкладки с поиском: время и текст. Запросы, ушедшие из прокрутки терминала, бледнее, к ним
/// не перейти. Текущий выделен.
struct PromptList: View {
    let tab: TerminalTab
    let l: L
    let close: () -> Void
    @ObservedObject private var model: PromptModel
    @State private var query = ""
    @FocusState private var focused: Bool

    init(tab: TerminalTab, l: L, close: @escaping () -> Void) {
        self.tab = tab
        self.l = l
        self.close = close
        _model = ObservedObject(wrappedValue: tab.prompts)
    }

    var body: some View {
        let words = query.lowercased().split(separator: " ")
        let shown = words.isEmpty ? model.entries
            : model.entries.filter { entry in words.allSatisfy { entry.text.lowercased().contains($0) } }
        VStack(alignment: .leading, spacing: 6) {
            Text(l.t("Запросы в этой вкладке", "Prompts in this tab"))
                .font(.system(size: 11))
                .foregroundStyle(Ink.faint)
                .padding(.horizontal, 6)
            TextField(l.t("Найти запрос", "Find a prompt"), text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(shown) { entry in
                            row(entry).id(entry.id)
                        }
                    }
                }
                .frame(height: min(CGFloat(max(shown.count, 1)) * 30, 360))
                .onAppear {
                    if let current = model.entries.first(where: { $0.mark != nil && $0.mark == model.sticky?.mark }) {
                        proxy.scrollTo(current.id, anchor: .center)
                    } else if let last = shown.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
            if shown.isEmpty {
                Text(l.t("Ничего не нашлось", "Nothing found")).font(.system(size: 12)).foregroundStyle(Ink.faint).padding(6)
            }
        }
        .padding(10)
        .frame(width: 460)
        .onAppear { focused = true }
    }

    private func row(_ entry: PromptEntry) -> some View {
        let current = entry.mark != nil && entry.mark == model.sticky?.mark
        return Button {
            if let mark = entry.mark {
                tab.scrollToPrompt(mark)
                close()
            }
        } label: {
            HStack(spacing: 10) {
                Group {
                    if let date = entry.date {
                        Text(date, format: .dateTime.hour().minute())
                    } else {
                        Text("")
                    }
                }
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(Ink.faint)
                .frame(width: 38, alignment: .leading)
                Text(entry.text.components(separatedBy: "\n").first ?? "")
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .foregroundStyle(entry.mark == nil ? Ink.faint : current ? Ink.strong : Ink.text2)
                Spacer(minLength: 0)
                if entry.mark == nil {
                    Text(l.t("вне прокрутки", "out of scrollback")).font(.system(size: 10)).foregroundStyle(Ink.faint)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(current ? Ink.modeOnBg : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(7, .overlay))
        .disabled(entry.mark == nil)
        .help(entry.mark == nil ? l.t("Этот запрос уже ушел из прокрутки терминала", "This prompt has left the terminal scrollback")
                                : entry.text)
    }
}
