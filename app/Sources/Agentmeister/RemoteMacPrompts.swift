import SwiftUI

/// Закрепленный запрос над экраном чужой вкладки, как полоса над своим терминалом. Сами запросы присылает тот Mac
/// вместе с экраном (RemoteScreen.prompts), здесь только место среди них.
@MainActor
final class RemoteMacPrompts: ObservableObject {
    /// Какие строки терминала стоят у верхнего края и какая последняя закрыта полосой.
    struct Edge: Equatable {
        var top: Int
        var covered: Int
    }

    enum Target: Equatable { case prompt(Int), bottom, none }

    @Published private(set) var marks: [PromptMark] = []
    /// Запрос, к которому относится верх экрана: последний, чья строка ушла под полосу.
    @Published private(set) var pinned: Int?
    /// Строка, к которой переходят, пока ее истории здесь еще нет.
    private(set) var goal: Int?

    /// Текст на экране: где он стоит и как встать на строку. Ставит RemoteScreenView.
    var edge: () -> Edge? = { nil }
    var reveal: (_ row: Int) -> Void = { _ in }
    var toBottom: () -> Void = {}
    /// Догрузить историю до этой строки.
    var load: (_ row: Int) -> Void = { _ in }

    static func pinned(_ marks: [PromptMark], _ edge: Edge) -> Int? { marks.lastIndex { $0.row <= edge.covered } }

    /// Куда перейти. Вверх сначала к началу текущего ответа, потом к предыдущему запросу, вниз за последним запросом
    /// к концу вывода: так же, как ⌘↑ и ⌘↓ у своей вкладки (TerminalTab.jumpPrompt).
    static func target(_ marks: [PromptMark], _ edge: Edge, forward: Bool) -> Target {
        guard !marks.isEmpty else { return .none }
        let current = pinned(marks, edge)
        if forward {
            let next = current.map { $0 + 1 } ?? 0
            return marks.indices.contains(next) ? .prompt(next) : .bottom
        }
        guard let current else { return .none }
        let back = marks[current].row >= edge.top ? current - 1 : current
        return marks.indices.contains(back) ? .prompt(back) : .none
    }

    func show(_ next: [PromptMark]) {
        if next != marks { marks = next }
        moved()
    }

    /// Экран прокрутили или в нем сменился текст.
    func moved() {
        let next = edge().flatMap { Self.pinned(marks, $0) }
        if next != pinned { pinned = next }
    }

    func jump(forward: Bool) {
        guard let edge = edge() else { return }
        switch Self.target(marks, edge, forward: forward) {
        case .prompt(let i): go(i)
        case .bottom: toBottom()
        case .none: break
        }
    }

    func go(_ i: Int) {
        guard marks.indices.contains(i) else { return }
        goal = marks[i].row
        arrive()
        if let goal { load(goal) }
    }

    /// Первая строка, которая здесь уже есть. Ставит RemoteScreenView.
    var first: () -> Int? = { nil }

    /// Текст обновился: если до нужной строки уже догрузили, встать на нее.
    func arrive() {
        guard let goal, let first = first(), first <= goal else { return }
        self.goal = nil
        reveal(goal)
    }

    /// История дальше не грузится: встать как можно ближе.
    func giveUp() {
        guard let goal else { return }
        self.goal = nil
        reveal(goal)
    }
}

/// Полоса с запросом, его номером, списком всех и стрелками к соседним.
struct RemotePromptBar: View {
    @ObservedObject var prompts: RemoteMacPrompts
    let codex: Bool
    let l: L
    @State private var listing = false

    var body: some View {
        if let i = prompts.pinned, prompts.marks.indices.contains(i) {
            let mark = prompts.marks[i]
            HStack(spacing: 10) {
                Button { prompts.go(i) } label: {
                    HStack(spacing: 8) {
                        Text(codex ? "›" : "❯").foregroundStyle(Ink.faint)
                        Text(mark.text).lineLimit(1).truncationMode(.tail).foregroundStyle(Ink.text)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 12, design: .monospaced))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(l.t("К началу ответа на этот запрос", "Back to the start of this answer") + "\n" + mark.text)
                PromptCounter(index: i + 1, total: prompts.marks.count, l: l) { listing = true }
                    .popover(isPresented: $listing, arrowEdge: .bottom) {
                        RemotePromptList(prompts: prompts, l: l) { listing = false }
                    }
                PromptArrow(icon: "chevron.up", title: l.t("Предыдущий запрос", "Previous prompt"), action: .previousPrompt) { prompts.jump(forward: false) }
                PromptArrow(icon: "chevron.down", title: l.t("Следующий запрос", "Next prompt"), action: .nextPrompt) { prompts.jump(forward: true) }
            }
            .promptBar()
        }
    }
}

/// Список запросов вкладки с поиском. Тот Mac присылает последние сто, начало каждого.
struct RemotePromptList: View {
    @ObservedObject var prompts: RemoteMacPrompts
    let l: L
    let close: () -> Void
    @State private var query = ""
    @FocusState private var focused: Bool

    var body: some View {
        let words = query.lowercased().split(separator: " ")
        let shown = prompts.marks.indices.filter { i in words.allSatisfy { prompts.marks[i].text.lowercased().contains($0) } }
        VStack(alignment: .leading, spacing: 6) {
            Text(l.t("Запросы в этой вкладке", "Prompts in this tab"))
                .font(.system(size: 11)).foregroundStyle(Ink.faint).padding(.horizontal, 6)
            TextField(l.t("Найти запрос", "Find a prompt"), text: $query)
                .textFieldStyle(.roundedBorder)
                .focused($focused)
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        ForEach(shown, id: \.self) { i in row(i).id(i) }
                    }
                }
                .frame(height: min(CGFloat(max(shown.count, 1)) * 30, 360))
                .onAppear { if let i = prompts.pinned { proxy.scrollTo(i, anchor: .center) } }
            }
            if shown.isEmpty {
                Text(l.t("Ничего не нашлось", "Nothing found")).font(.system(size: 12)).foregroundStyle(Ink.faint).padding(6)
            }
        }
        .padding(10)
        .frame(width: 460)
        .onAppear { focused = true }
    }

    private func row(_ i: Int) -> some View {
        let current = i == prompts.pinned
        return Button {
            prompts.go(i)
            close()
        } label: {
            HStack(spacing: 10) {
                Text("\(i + 1)").font(.system(size: 11)).monospacedDigit().foregroundStyle(Ink.faint).frame(width: 28, alignment: .trailing)
                Text(prompts.marks[i].text).font(.system(size: 13)).lineLimit(1).truncationMode(.tail)
                    .foregroundStyle(current ? Ink.strong : Ink.text2)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(current ? Ink.modeOnBg : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.hover(7, .overlay))
        .help(prompts.marks[i].text)
    }
}
