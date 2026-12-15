import AppKit
import SwiftTerm
import SwiftUI

/// То, по чему ищет панель поиска: терминал этого Mac или снимок экрана другого.
@MainActor
protocol FindTarget: ObservableObject {
    var finding: Bool { get }
    var findTerm: String { get set }
    var findOptions: SearchOptions { get set }
    /// Номер совпадения с единицы и сколько их всего.
    var findPosition: (index: Int, total: Int) { get }
    var findFocus: Int { get }
    func restartSearch()
    func step(forward: Bool)
    func closeFind()
}

/// Поиск по тексту экрана другого Mac вместе с его историей. Совпадения только подсвечиваются, выделение человека
/// остается как было.
@MainActor
final class RemoteMacFind: ObservableObject, FindTarget {
    /// Дальше не считаем, панель пишет 1000+.
    static let limit = 1000

    @Published private(set) var finding = false
    @Published var findTerm = ""
    @Published var findOptions = SearchOptions()
    @Published private(set) var findPosition: (index: Int, total: Int) = (0, 0)
    @Published private(set) var findFocus = 0

    weak var view: NSTextView?
    /// Открыли поиск: догрузить историю, иначе найдется только то, что уже на экране.
    var onOpen: () -> Void = {}
    private(set) var matches: [NSRange] = []
    private var current: Int?
    /// Подсветка сейчас есть: без нее снимать нечего.
    private var painted = false

    static func matches(_ text: String, _ term: String, _ options: SearchOptions) -> [NSRange] {
        guard !term.isEmpty else { return [] }
        var pattern = options.regex ? term : NSRegularExpression.escapedPattern(for: term)
        if options.wholeWord { pattern = "(?<!\\w)(?:" + pattern + ")(?!\\w)" }
        var flags: NSRegularExpression.Options = [.anchorsMatchLines]
        if !options.caseSensitive { flags.insert(.caseInsensitive) }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: flags) else { return [] }
        var out: [NSRange] = []
        regex.enumerateMatches(in: text, range: NSRange(location: 0, length: (text as NSString).length)) { m, _, stop in
            // пустое совпадение (a*) показать нельзя
            if let m, m.range.length > 0 { out.append(m.range) }
            if out.count >= limit { stop.pointee = true }
        }
        return out
    }

    // MARK: меню

    func find(_ action: NSTextFinder.Action) {
        switch action {
        case .showFindInterface:
            if !finding {
                if let s = selection, !s.contains("\n") { findTerm = s } else if findTerm.isEmpty { findTerm = shared ?? "" }
                open()
            }
            findFocus += 1
        case .nextMatch: step(forward: true)
        case .previousMatch: step(forward: false)
        case .setSearchString:
            guard let s = selection else { return }
            findTerm = s
            shared = s
            if finding { restartSearch() }
        default: break
        }
    }

    private func open() {
        finding = true
        onOpen()
        restartSearch()
    }

    private var selection: String? {
        guard let view, view.selectedRange().length > 0 else { return nil }
        return (view.string as NSString).substring(with: view.selectedRange())
    }

    /// Общий для приложений буфер поиска macOS.
    private var shared: String? {
        get { NSPasteboard(name: .find).string(forType: .string) }
        set {
            let board = NSPasteboard(name: .find)
            board.clearContents()
            if let newValue { board.setString(newValue, forType: .string) }
        }
    }

    /// Искать заново: поменялся текст запроса или параметры. Начинаем с конца, там свежий вывод.
    func restartSearch() {
        matches = Self.matches(view?.string ?? "", findTerm, findOptions)
        current = matches.indices.last
        show(scroll: true)
    }

    func step(forward: Bool) {
        if findTerm.isEmpty, let shared { findTerm = shared }
        guard !findTerm.isEmpty else { return }
        shared = findTerm
        // ⌘G без панели: открываем ее, иначе подсветку было бы нечем убрать
        guard finding else { return open() }
        guard let i = current else { return }
        current = (i + (forward ? 1 : -1) + matches.count) % matches.count
        show(scroll: true)
    }

    func closeFind() {
        if !findTerm.isEmpty { shared = findTerm }
        finding = false
        matches = []
        current = nil
        show(scroll: false)
        // печатать человеку дальше в запрос, а не в экран
        if let field = RemotePromptField.Field.current ?? view { field.window?.makeFirstResponder(field) }
    }

    // MARK: текст меняется

    /// Экран сменил кусок текста, который кончался на [end] и стал на [delta] знаков длиннее. Текущее совпадение остается
    /// тем же, даже если сверху пришла история.
    func textChanged(end: Int, delta: Int) {
        guard finding, !findTerm.isEmpty else { return }
        let old = current.map { matches[$0].location }
        matches = Self.matches(view?.string ?? "", findTerm, findOptions)
        if let old {
            let at = old >= end ? old + delta : old
            current = matches.indices.min { abs(matches[$0].location - at) < abs(matches[$1].location - at) }
        } else {
            current = matches.indices.last
        }
        show(scroll: old == nil)
    }

    /// Встать на совпадение с этим номером (с нуля).
    func current(_ i: Int) {
        guard matches.indices.contains(i) else { return }
        current = i
        show(scroll: true)
    }

    private func show(scroll: Bool) {
        let position = (index: current.map { $0 + 1 } ?? 0, total: matches.count)
        if position != findPosition { findPosition = position }
        guard let view, let manager = view.layoutManager else { return }
        if painted {
            let all = NSRange(location: 0, length: (view.string as NSString).length)
            manager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: all)
            manager.removeTemporaryAttribute(.foregroundColor, forCharacterRange: all)
        }
        painted = !matches.isEmpty
        for (i, range) in matches.enumerated() {
            let on = i == current
            manager.addTemporaryAttribute(.backgroundColor, value: NSColor.systemYellow.withAlphaComponent(on ? 1 : 0.3), forCharacterRange: range)
            if on { manager.addTemporaryAttribute(.foregroundColor, value: NSColor.black, forCharacterRange: range) }
        }
        if scroll, let current { view.scrollRangeToVisible(matches[current]) }
    }
}

struct RemoteFindOverlay: View {
    @ObservedObject var find: RemoteMacFind

    var body: some View {
        if find.finding {
            TerminalFindBar(target: find)
                .padding(.top, 12)
                .padding(.trailing, 16)
                .transition(.opacity.combined(with: .move(edge: .top)))
        }
    }
}
