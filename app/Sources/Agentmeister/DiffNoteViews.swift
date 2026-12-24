import SwiftUI

/// Дифф одного файла с замечаниями. Клик по номеру строки или протяжка по нескольким открывает поле, сами замечания
/// стоят под своими строками.
struct DiffFileView: View {
    let file: String
    let lines: [DiffLine]
    let notes: [DiffNote]
    /// Поле открыто для этого замечания, нового или прежнего.
    let editing: DiffNote?
    let actions: DiffNoteActions
    let l: L
    @State private var frames = RowFrames()
    /// Строки под протяжкой, пока кнопка мыши нажата.
    @State private var drag: ClosedRange<Int>?

    /// Где лежат строки, которые уже нарисованы. Не состояние: строка сообщает о себе при прокрутке, перерисовывать нечего.
    @MainActor final class RowFrames {
        var all: [Int: ClosedRange<CGFloat>] = [:]

        /// Строка на этой высоте, а выше первой и ниже последней крайняя.
        func row(at y: CGFloat) -> Int? {
            all.min { Self.distance($0.value, y) < Self.distance($1.value, y) }?.key
        }

        private static func distance(_ range: ClosedRange<CGFloat>, _ y: CGFloat) -> CGFloat {
            max(range.lowerBound - y, y - range.upperBound, 0)
        }
    }

    private var space: String { "diff|" + file }

    var body: some View {
        let places = Dictionary(uniqueKeysWithValues: notes.compactMap { note in DiffNotes.place(note, in: lines).map { (note.id, $0) } })
        let open = editing.flatMap { note in places[note.id] ?? DiffNotes.place(note, in: lines) }
        let marked = Set(places.values.joined())
        let under = Dictionary(grouping: notes.filter { places[$0.id] != nil }) { places[$0.id]!.upperBound }
        // строк этих замечаний в диффе больше нет: они стоят над ним вместе со своим куском кода
        let lost = notes.filter { places[$0.id] == nil }
        VStack(alignment: .leading, spacing: 8) {
            ForEach(lost) { note in
                if editing?.id == note.id { editor(note) } else { DiffNoteCard(note: note, lost: true, actions: actions, l: l) }
            }
            if let editing, open == nil, !lost.contains(where: { $0.id == editing.id }) { editor(editing) }
            // ленивый: у большого файла до 4000 строк, и каждая с AttributedString и выделением текста
            LazyVStack(spacing: 0) {
                ForEach(lines) { line in
                    // одна обертка на строку: по ней ленивый стек считает строки, не заглядывая внутрь
                    VStack(spacing: 0) {
                        DiffRow(line: line, picked: (drag ?? open)?.contains(line.id) == true, noted: marked.contains(line.id),
                                pick: DiffNotes.row(line) == nil ? nil : DiffRow.Pick(space: space, hint: l.t("Оставить замечание, строка", "Leave a note, line"),
                                                                                    moved: { drag = range(line, $0) },
                                                                                    done: { finish(range(line, $0)) }))
                            .onGeometryChange(for: ClosedRange<CGFloat>.self) { proxy in
                                let frame = proxy.frame(in: .named(space))
                                return frame.minY...max(frame.minY, frame.maxY)
                            } action: { frames.all[line.id] = $0 }
                        ForEach(under[line.id] ?? []) { note in
                            if editing?.id != note.id {
                                DiffNoteCard(note: DiffNotes.moved(note, to: places[note.id]!, in: lines), actions: actions, l: l).padding(.horizontal, 12).padding(.vertical, 6)
                            }
                        }
                        if let editing, open?.upperBound == line.id {
                            editor(editing).padding(.horizontal, 12).padding(.vertical, 6)
                        }
                    }
                }
            }
            .coordinateSpace(.named(space))
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.hairline))
        }
        .onChange(of: lines.count) { frames.all = frames.all.filter { $0.key < lines.count } }
    }

    private func editor(_ note: DiffNote) -> some View {
        DiffNoteEditor(note: note, actions: actions, l: l).id(note.id)
    }

    /// nil: мышь еще на той же строке.
    private func range(_ line: DiffLine, _ y: CGFloat?) -> ClosedRange<Int>? {
        DiffNotes.range(from: line.id, to: y.flatMap(frames.row) ?? line.id, in: lines)
    }

    private func finish(_ range: ClosedRange<Int>?) {
        drag = nil
        if let range { actions.open(DiffNotes.note(range, in: lines, file: file)) }
    }
}

/// Что делают кнопки замечания. Собирает их окно "Изменения".
struct DiffNoteActions {
    let open: @MainActor (DiffNote) -> Void
    /// Набранное в поле: хранится, пока замечание не добавили.
    let typed: @MainActor (DiffNote) -> Void
    /// Что уже набрано в поле этого замечания.
    let draft: @MainActor (DiffNote) -> String?
    let save: @MainActor (DiffNote) -> Void
    let cancel: @MainActor () -> Void
    let remove: @MainActor (DiffNote) -> Void
}

/// Замечание под своими строками.
struct DiffNoteCard: View {
    let note: DiffNote
    /// Строк в диффе больше нет: показать, о чем была речь.
    var lost = false
    var showsFile = false
    let actions: DiffNoteActions
    let l: L

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let reviewer = note.reviewer {
                    AgentBadge(agent: reviewer, size: 14)
                } else {
                    Image(systemName: "text.bubble").font(.system(size: 11)).foregroundStyle(Ink.link)
                }
                Text((showsFile ? note.file + ", " : "") + (showsFile ? DiffNotes.title(note, l).lowercased() : DiffNotes.title(note, l)))
                    .font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.muted)
                    .lineLimit(1).truncationMode(.middle)
                if let reviewer = note.reviewer {
                    mark(l.t("из проверки", "from the review"), Ink.modeOn, Ink.modeOnBg)
                        .help(l.t("Написал \(reviewer.name)", "Written by \(reviewer.name)"))
                }
                if note.sent { mark(l.t("отправлено", "sent"), Ink.teal, Ink.tealChip) }
                if lost, !note.wholeFile {
                    if note.outside == true { mark(l.t("вне диффа", "outside the diff"), Ink.muted, Ink.chip) }
                    else { mark(l.t("строк уже нет", "lines are gone"), Ink.amber, Ink.warnChip) }
                }
                Spacer(minLength: 4)
                button("pencil", l.t("Изменить", "Edit")) { actions.open(note) }
                button("xmark", l.t("Убрать", "Remove")) { actions.remove(note) }
            }
            if lost, !note.code.isEmpty {
                Text(note.code.prefix(4).joined(separator: "\n") + (note.code.count > 4 ? "\n…" : ""))
                    .font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint)
                    .lineLimit(5).truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            Text(note.text)
                .font(.system(size: 12.5)).foregroundStyle(Ink.text)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.leading, 12).padding(.trailing, 8).padding(.vertical, 8)
        .modifier(DiffNoteFrame())
        .opacity(note.sent ? 0.75 : 1)
    }

    private func mark(_ text: String, _ color: Color, _ fill: Color) -> some View {
        Text(text).font(.system(size: 10, weight: .medium)).foregroundStyle(color)
            .padding(.horizontal, 6).frame(height: 16).background(Capsule().fill(fill)).fixedSize()
    }

    private func button(_ icon: String, _ title: String, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: icon).font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.muted).frame(width: 22, height: 22)
        }
        .buttonStyle(.hoverCircle())
        .help(title)
        .accessibilityLabel(title)
    }
}

/// Рамка замечания и поля: карточка поверх строк диффа.
private struct DiffNoteFrame: ViewModifier {
    var active = false

    func body(content: Content) -> some View {
        content
            .background(RoundedRectangle(cornerRadius: 10).fill(Ink.card))
            .background(RoundedRectangle(cornerRadius: 10).fill(Color(nsColor: .textBackgroundColor)))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(active ? Ink.optionOnBorder : Ink.hairline))
    }
}

/// Поле замечания. Набранное живет здесь, а в хранилище уходит черновиком: окно с диффами от каждой буквы не перерисовывается.
/// Агент сдвинул строки, файл свернули и развернули: SwiftUI создает поле заново, и текст берется из черновика.
struct DiffNoteEditor: View {
    let note: DiffNote
    let actions: DiffNoteActions
    let l: L
    @State private var text: String
    @FocusState private var focused: Bool

    init(note: DiffNote, actions: DiffNoteActions, l: L) {
        (self.note, self.actions, self.l) = (note, actions, l)
        _text = State(initialValue: actions.draft(note) ?? note.text)
    }

    private var typed: DiffNote {
        var note = note
        note.text = text
        return note
    }

    private var empty: Bool { text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    var body: some View {
        let hint = l.t("Что здесь поправить", "What to fix here")
        VStack(alignment: .leading, spacing: 8) {
            Text(DiffNotes.title(note, l)).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.muted)
            // невидимый текст держит высоту: поле растет вместе с замечанием, а длинное прокручивается
            Text(text + " ")
                .font(.system(size: 12.5))
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity, minHeight: 36, maxHeight: 200, alignment: .topLeading)
                .fixedSize(horizontal: false, vertical: true)
                .hidden()
                .overlay {
                    TextEditor(text: $text)
                        .font(.system(size: 12.5))
                        .scrollContentBackground(.hidden)
                        .focused($focused)
                        .accessibilityLabel(hint)
                }
                .overlay(alignment: .topLeading) {
                    if text.isEmpty {
                        Text(hint).font(.system(size: 12.5)).foregroundStyle(Ink.faint).padding(.horizontal, 5)
                            .allowsHitTesting(false).accessibilityHidden(true)
                    }
                }
                // свой отступ TextEditor: без него текст стоит правее подписи
                .padding(.horizontal, -5)
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button(l.cancel) { actions.cancel() }.buttonStyle(PillStyle(small: true))
                Button(l.t("Сохранить", "Save")) { actions.save(typed) }
                    .buttonStyle(PillStyle(prominent: true, small: true))
                    .keyboardShortcut(.return, modifiers: .command)
                    .disabled(empty)
                    .help("⌘↩")
            }
        }
        .padding(12)
        .modifier(DiffNoteFrame(active: true))
        .onChange(of: text) { actions.typed(typed) }
        .task { focused = true }
    }
}

/// Полоса под диффами: сколько замечаний и кнопка, которая вставляет их в строку ввода вкладки этой папки.
struct ChangesBar: View {
    let root: String
    /// Замечания, которые еще не отправляли, уже с нынешними номерами строк.
    let waiting: () -> [DiffNote]
    let count: Int
    let total: Int
    /// Только что убрали: предложить вернуть.
    let removable: Bool
    let sent: ([DiffNote]) -> Void
    let restore: () -> Void
    let clear: () -> Void
    /// Убрать замечания проверки. nil: их нет.
    let clearReview: (() -> Void)?
    /// Справа узко: кнопка проверки в меню, а вместо фразы только время.
    let narrow: Bool
    let l: L
    @EnvironmentObject private var workspace: Workspace
    @EnvironmentObject private var ui: UIState
    @EnvironmentObject private var backend: Backend
    @ObservedObject private var reviews = Reviews.shared
    /// Открыт лист проверки.
    @State private var asking = false
    @State private var here: Set<UUID> = []
    @State private var problem: String?

    /// Вкладки агентов, которые работают в этой папке.
    private var tabs: [TerminalTab] { workspace.tabs.filter { here.contains($0.id) && Self.takes($0) } }

    static func takes(_ tab: TerminalTab) -> Bool { tab.running && tab.spec.utility == nil && !tab.spec.terminal }

    var body: some View {
        let tabs = tabs, run = reviews.runs[root]
        // старый CLI не знает команды, без агентов проверять некому, а две проверки сразу ни к чему
        let canReview = (Demo.active || backend.state.review == true) && !ReviewSheet.agents(backend.state).isEmpty && !reviews.running(root)
        HStack(spacing: 10) {
            if let problem {
                Text(problem).foregroundStyle(Ink.amber).lineLimit(2).fixedSize(horizontal: false, vertical: true)
            } else if let run {
                ReviewStatus(root: root, run: run, narrow: narrow, l: l).layoutPriority(1)
            } else if total == 0, narrow, canReview {
                // рядом с кнопкой подсказке места нет
                EmptyView()
            } else if total == 0 {
                Text(l.t("Клик по номеру строки оставит замечание агенту", "Click a line number to leave the agent a note"))
                    .foregroundStyle(Ink.faint).lineLimit(1)
            } else {
                let all = l.count(total, "замечание", "замечания", "замечаний", "note", "notes")
                ViewThatFits(in: .horizontal) {
                    if total > count { Text(all + l.t(", отправлено \(total - count)", ", \(total - count) sent")) }
                    Text(all)
                    Text("\(total)")
                }
                .foregroundStyle(Ink.muted).lineLimit(1).layoutPriority(1)
            }
            if removable {
                Button(l.t("Вернуть убранное", "Undo remove"), action: restore).buttonStyle(.textLink).lineLimit(1).fixedSize()
            }
            Spacer(minLength: 8)
            if canReview, !narrow || total == 0 {
                Button { asking = true } label: { Label(l.t("Проверить другим агентом", "Review with another agent"), systemImage: "checklist") }
                    .buttonStyle(ChipStyle()).fixedSize()
            }
            if total > 0 {
                Menu {
                    if canReview, narrow {
                        Button(l.t("Проверить другим агентом…", "Review with another agent…")) { asking = true }
                        Divider()
                    }
                    Button(l.t("Скопировать замечания", "Copy notes")) { copy() }.disabled(count == 0)
                    if let clearReview { Button(l.t("Убрать замечания проверки", "Remove review notes"), role: .destructive, action: clearReview) }
                    Button(l.t("Убрать все", "Remove all"), role: .destructive, action: clear)
                } label: { Image(systemName: "ellipsis") }
                    .menuStyle(.button).menuIndicator(.hidden).buttonStyle(ChipStyle(iconOnly: true)).fixedSize()
                    .accessibilityLabel(l.t("Еще", "More"))
            }
            if count > 0 { sendButton(tabs) }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 12)
        .frame(minHeight: 44)
        .background(.bar)
        .overlay(alignment: .top) { Rectangle().fill(Ink.hairline).frame(height: 1) }
        .task(id: workspace.tabs.map { $0.id.uuidString + $0.spec.projectPath }) {
            let root = root, folders = workspace.tabs.map { ($0.id, $0.spec.projectPath) }
            // не на главном потоке: папка вкладки бывает на отвалившемся сетевом диске
            here = await Task.detached(priority: .userInitiated) {
                Set(folders.filter { RepoFolder.holds(root, $0.1) }.map(\.0))
            }.value
        }
        // не по числу замечаний: оно меняется и от самой отправки, и причина отказа не успела бы показаться
        .task(id: problem) {
            guard problem != nil, (try? await Task.sleep(for: .seconds(10))) != nil else { return }
            problem = nil
        }
        .sheet(isPresented: $asking) { ReviewSheet(root: root, tabs: tabs, l: l) }
        #if DEBUG
        .task { if Demo.scene == "changes-review-sheet" { asking = true } }
        #endif
    }

    @ViewBuilder
    private func sendButton(_ tabs: [TerminalTab]) -> some View {
        let title = l.t("Отправить агенту (\(count))", "Send to the agent (\(count))")
        if tabs.isEmpty {
            Button(l.t("Скопировать (\(count))", "Copy (\(count))")) { copy() }
                .buttonStyle(PillStyle(prominent: true, small: true)).fixedSize()
                .help(l.t("В этой папке нет открытой вкладки агента", "No agent tab is open in this folder"))
        } else if tabs.count == 1 {
            Button(title) { send(to: tabs[0]) }
                .buttonStyle(PillStyle(prominent: true, small: true)).fixedSize()
                .help(l.t("Вставит замечания в строку ввода «\(tabs[0].title)», отправишь сам",
                          "Puts the notes into the input of “\(tabs[0].title)”, you send them yourself"))
        } else {
            // в папке работают несколько вкладок: какой из них
            Menu {
                Section(l.t("Какой вкладке", "Which tab")) {
                    ForEach(tabs) { tab in
                        Button { send(to: tab) } label: {
                            Label { Text(tab.title) } icon: { AgentIcons.menuIcon(tab.spec.agent).map { Image(nsImage: $0) } }
                        }
                    }
                }
            } label: {
                HStack(spacing: 6) {
                    Text(title)
                    Image(systemName: "chevron.down").font(.system(size: 9, weight: .semibold))
                }
            }
            .menuStyle(.button).menuIndicator(.hidden).buttonStyle(PillStyle(prominent: true, small: true)).fixedSize()
        }
    }

    private func send(to tab: TerminalTab) {
        let notes = waiting()
        guard !notes.isEmpty else { return }
        problem = nil
        if let issue = tab.insertText(DiffNotes.message(notes, l), workspace: workspace, ui: ui) {
            problem = issue.text(l)
        } else {
            sent(notes)
        }
    }

    private func copy() {
        let notes = waiting()
        guard !notes.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(DiffNotes.message(notes, l), forType: .string)
    }
}
