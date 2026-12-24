import SwiftUI
import UniformTypeIdentifiers

/// Какой файл показать в окне изменений: клик по файлу в карточке инспектора пишет сюда, окно прокручивает к нему.
@MainActor
final class ChangesFocus: ObservableObject {
    static let shared = ChangesFocus()
    struct Request: Equatable { let root: String; let path: String; let nonce: UUID }
    @Published var request: Request?

    func show(_ path: String, in root: String) { request = Request(root: root, path: path, nonce: UUID()) }
}

/// Строка разобранного диффа: номера в старом и новом файле, вид и текст без знака.
struct DiffLine: Identifiable {
    enum Kind { case context, add, del, hunk, note }
    let id: Int
    let kind: Kind
    let old: Int?
    let new: Int?
    let text: String
    /// Заголовок ханка: функция или тип после второго @@.
    var section = ""
    /// Сколько символов в начале и в конце строки совпадает с парной строкой: середина подсвечивается ярче.
    var same: (prefix: Int, suffix: Int)?
}

enum DiffParser {
    static func parse(_ text: String) -> [DiffLine] {
        var out: [DiffLine] = []
        var old = 0, new = 0, started = false
        for raw in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let line = String(raw)
            if line.hasPrefix("@@") {
                started = true
                // @@ -a,b +c,d @@ section
                let parts = line.split(separator: " ", maxSplits: 4, omittingEmptySubsequences: true)
                if parts.count >= 3 {
                    old = Int(parts[1].dropFirst().split(separator: ",").first ?? "") ?? 0
                    new = Int(parts[2].dropFirst().split(separator: ",").first ?? "") ?? 0
                }
                let header = parts.prefix(4).joined(separator: " ")
                let section = parts.count > 4 ? String(parts[4]) : ""
                out.append(DiffLine(id: out.count, kind: .hunk, old: nil, new: nil, text: header, section: section))
                continue
            }
            guard started else {
                if line.hasPrefix("Binary files") {
                    out.append(DiffLine(id: out.count, kind: .note, old: nil, new: nil, text: line))
                }
                continue
            }
            if line.hasPrefix("+") {
                out.append(DiffLine(id: out.count, kind: .add, old: nil, new: new, text: String(line.dropFirst())))
                new += 1
            } else if line.hasPrefix("-") {
                out.append(DiffLine(id: out.count, kind: .del, old: old, new: nil, text: String(line.dropFirst())))
                old += 1
            } else if line.hasPrefix("\\") {
                out.append(DiffLine(id: out.count, kind: .note, old: nil, new: nil, text: String(line.dropFirst(2))))
            } else if line.hasPrefix(" ") {
                out.append(DiffLine(id: out.count, kind: .context, old: old, new: new, text: String(line.dropFirst())))
                old += 1
                new += 1
            }
        }
        markWords(&out)
        return out
    }

    /// Подряд идущие удаленные и добавленные строки поровну: пары строк, у которых совпадают начало и конец.
    private static func markWords(_ lines: inout [DiffLine]) {
        var i = 0
        while i < lines.count {
            guard lines[i].kind == .del else { i += 1; continue }
            var d = i
            while d < lines.count && lines[d].kind == .del { d += 1 }
            var a = d
            while a < lines.count && lines[a].kind == .add { a += 1 }
            if a - d == d - i {
                for k in 0..<(d - i) {
                    let x = Array(lines[i + k].text), y = Array(lines[d + k].text)
                    var p = 0
                    while p < x.count && p < y.count && x[p] == y[p] { p += 1 }
                    var s = 0
                    while s < x.count - p && s < y.count - p && x[x.count - 1 - s] == y[y.count - 1 - s] { s += 1 }
                    // совсем разные строки целиком не подсвечиваем: это не правка слова, а новая строка
                    if p + s > 0 {
                        lines[i + k].same = (p, s)
                        lines[d + k].same = (p, s)
                    }
                }
            }
            i = max(a, i + 1)
        }
    }
}

/// Все изменения репозитория в одном окне: слева файлы, справа их диффы подряд. Обновляется раз в 5 секунд.
struct ChangesWindow: View {
    let root: String
    @Environment(\.appLang) private var lang
    @ObservedObject private var focus = ChangesFocus.shared
    @Environment(\.dismissWindow) private var dismissWindow
    @State private var snapshot: GitChanges.Snapshot?
    @State private var diffs: [String: [DiffLine]] = [:]
    /// По какому состоянию файла посчитан его дифф (GitChanges.changeKey). Неизменившийся файл git заново не диффит.
    @State private var diffKeys: [String: String] = [:]
    /// Окно впереди. За ним опрос стоит: git раз в 5 секунд для окна, на которое не смотрят, только тратит время.
    @Environment(\.appearsActive) private var appearsActive
    @State private var viewed: Set<String> = []
    @State private var selection: String?
    @State private var scrollTarget: String?
    /// Файлы дальше первых 60, до которых докрутили.
    @State private var shownLate: Set<String> = []
    /// git не дал снимок: папка не репозиторий. Пустой список тогда не "чистая рабочая копия".
    @State private var notGit = false
    @ObservedObject private var store = DiffNoteStore.shared
    /// Замечание, у которого открыто поле.
    @State private var editing: DiffNote?
    /// Справа узко: кнопки файла в меню.
    @State private var narrow = false
    /// В открытом поле уже есть текст.
    @State private var typing = false
    /// Убранные последним нажатием: их еще можно вернуть.
    @State private var removed: [DiffNote] = []

    var l: L { L(lang) }
    private var files: [GitChange] { snapshot?.files ?? [] }

    var body: some View {
        NavigationSplitView {
            // ScrollView вместо List: List на macOS 26 уходит в бесконечный пересчет ограничений (SelectList)
            let byPath = Dictionary(files.map { ($0.path, $0) }, uniquingKeysWith: { a, _ in a })
            let paths = { var seen = Set<String>(); return files.map(\.path).filter { seen.insert($0).inserted } }()
            SelectList(paths, selection: $selection) { path in
                if let file = byPath[path] { fileRow(file) }
            }
            .navigationSplitViewColumnWidth(min: 220, ideal: 270, max: 400)
            .safeAreaInset(edge: .bottom) {
                if !files.isEmpty {
                    Text(l.t("Просмотрено \(viewed.intersection(files.map(\.path)).count) из \(files.count)",
                             "Viewed \(viewed.intersection(files.map(\.path)).count) of \(files.count)"))
                        .font(.system(size: 11))
                        .foregroundStyle(Ink.faint)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
            }
        } detail: {
            detail.onGeometryChange(for: Bool.self) { $0.size.width < 520 } action: { narrow = $0 }
        }
        .navigationTitle(l.t("Изменения", "Changes") + " · " + (root as NSString).lastPathComponent)
        .toolbar {
            ToolbarItemGroup {
                Button { step(-1) } label: { Image(systemName: "chevron.up") }
                    .help(l.t("Предыдущий файл", "Previous file"))
                    .keyboardShortcut(.upArrow, modifiers: [.option])
                    // в поле замечания ⌥↑ и ⌥↓ двигают курсор
                    .disabled(files.isEmpty || editing != nil)
                Button { step(1) } label: { Image(systemName: "chevron.down") }
                    .help(l.t("Следующий файл", "Next file"))
                    .keyboardShortcut(.downArrow, modifiers: [.option])
                    .disabled(files.isEmpty || editing != nil)
            }
        }
        .background {
            // Esc закрывает окно, как ⌘W, а с открытым полем замечания само поле
            Button("") { if editing == nil { dismissWindow() } else { cancelNote() } }.keyboardShortcut(.cancelAction).hidden()
        }
        .onAppear {
            if editing == nil, let draft = store.draft(root) { (editing, typing) = (draft, true) }
        }
        .onDisappear { store.save() }
        .onChange(of: selection) { if let selection { scrollTarget = selection } }
        .onChange(of: focus.request) { take() }
        .task(id: "\(root)|\(appearsActive)") {
            take()
            while !Task.isCancelled {
                await reload()
                // окно позади: один свежий снимок, дальше опрос стоит до возврата окна вперед (task перезапустится)
                if !appearsActive { return }
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    @ViewBuilder
    private var detail: some View {
        if snapshot == nil {
            ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if files.isEmpty, !strays.isEmpty {
            // изменения закоммитили, а замечания остались неотправленными
            ScrollView { strayNotes.padding(12) }
                .safeAreaInset(edge: .bottom, spacing: 0) { bar }
        } else if files.isEmpty, notGit {
            ContentUnavailableView(l.t("Это не репозиторий git", "Not a git repository"), systemImage: "questionmark.folder",
                                   description: Text(l.t("Изменения видны в папке под git. Если это репозиторий, git не ответил.",
                                                         "Changes show for a folder under git. If this is a repository, git didn't answer.")))
        } else if files.isEmpty {
            ContentUnavailableView(l.t("Рабочая копия чистая", "The working tree is clean"), systemImage: "checkmark.circle",
                                   description: Text(l.t("Незакоммиченных изменений нет", "No uncommitted changes")))
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12, pinnedViews: [.sectionHeaders]) {
                        if !strays.isEmpty { strayNotes }
                        ForEach(files) { file in
                            Section {
                                if !viewed.contains(file.path) {
                                    fileBody(file)
                                }
                            } header: {
                                fileHeader(file)
                            }
                            .id(file.path)
                        }
                    }
                    .padding(12)
                }
                // initial: файл выбрали до того, как пришел первый снимок
                .onChange(of: scrollTarget, initial: true) { was, _ in
                    guard let target = scrollTarget else { return }
                    if was == target { proxy.scrollTo(target, anchor: .top) } else { withAnimation(.snappy) { proxy.scrollTo(target, anchor: .top) } }
                    scrollTarget = nil
                }
            }
            .background(Color(nsColor: .textBackgroundColor).opacity(0.35))
            .safeAreaInset(edge: .bottom, spacing: 0) { bar }
        }
    }

    // MARK: Замечания

    private var notes: [DiffNote] { store.list(root) }

    /// Замечания к файлам, которых в изменениях больше нет. Открытое поле тоже: файл могли закоммитить, пока в нем пишут.
    private var strays: [DiffNote] {
        let paths = Set(files.map(\.path)), notes = notes
        let open = editing.flatMap { note in notes.contains { $0.id == note.id } ? nil : note }
        return (notes + [open].compactMap(\.self)).filter { !paths.contains($0.file) }
    }

    private var strayNotes: some View {
        VStack(alignment: .leading, spacing: 8) {
            SectionCaption(text: l.t("Этих файлов в изменениях больше нет", "These files are no longer in the changes"))
            ForEach(strays) { note in
                if editing?.id == note.id {
                    DiffNoteEditor(note: note, actions: actions, l: l).id(note.id)
                } else {
                    DiffNoteCard(note: note, lost: true, showsFile: true, actions: actions, l: l)
                }
            }
        }
    }

    private var bar: some View {
        // новое замечание с набранным текстом тоже отправят, хотя его еще не сохранили
        let open = editing.map { note in typing && !notes.contains { $0.id == note.id } } == true ? 1 : 0
        return ChangesBar(root: root, waiting: { ready() }, count: notes.count { !$0.sent } + open, total: notes.count + open,
                          removable: !removed.isEmpty,
                          sent: { store.markSent(Set($0.map(\.id)), in: root) },
                          restore: { store.add(removed, to: root); removed = [] },
                          clear: {
                              removed = notes
                              store.remove(Set(notes.map(\.id)), from: root)
                              close()
                          },
                          clearReview: notes.contains { $0.review != nil } ? {
                              removed = notes.filter { $0.review != nil }
                              store.remove(Set(removed.map(\.id)), from: root)
                          } : nil,
                          narrow: narrow, l: l)
    }

    private var actions: DiffNoteActions {
        DiffNoteActions(open: { note in
            saveOpen()
            removed = []
            (editing, typing) = (note, !note.text.isEmpty)
        }, typed: { note in
            store.keepDraft(note, in: root)
            if typing == note.text.isEmpty { typing.toggle() }
        }, draft: { note in
            store.draft(root).flatMap { $0.id == note.id ? $0.text : nil }
        }, save: { save($0) }, cancel: { cancelNote() }, remove: { note in
            removed = notes.filter { $0.id == note.id }
            store.remove([note.id], from: root)
        })
    }

    private func close() {
        editing = nil
        store.keepDraft(nil, in: root)
    }

    private func save(_ note: DiffNote) {
        var note = note
        note.sent = false
        store.put(note, in: root)
        close()
    }

    /// Открывают другое поле или отправляют: набранное в этом сохраняется, а не пропадает.
    private func saveOpen() {
        if let note = store.draft(root), note.id == editing?.id { save(note) } else { close() }
    }

    /// Замечания, которые уйдут агенту: в порядке файлов и строк, с номерами из нынешнего диффа.
    private func ready() -> [DiffNote] {
        saveOpen()
        let order = Dictionary(files.enumerated().map { ($0.element.path, $0.offset) }, uniquingKeysWith: { a, _ in a })
        return notes.filter { !$0.sent }.map { DiffNotes.current($0, in: diffs[$0.file]) }
            .sorted { (order[$0.file] ?? .max, $0.file, $0.new ?? $0.old ?? 0) < (order[$1.file] ?? .max, $1.file, $1.new ?? $1.old ?? 0) }
    }

    /// Отмена поля. Набранное выбрасывается только после вопроса.
    private func cancelNote() {
        guard let editing else { return }
        // сравниваем с сохраненным: у поля, открытого из черновика, в editing уже сам черновик
        let saved = notes.first { $0.id == editing.id }?.text ?? ""
        guard let draft = store.draft(root), draft.id == editing.id, draft.text != saved else { return close() }
        Question.later {
            guard self.editing?.id == editing.id else { return }
            if Question(title: l.t("Выбросить набранное?", "Discard what you typed?"),
                        text: l.t("Текст замечания не сохранен.", "The note isn't saved."),
                        button: l.t("Выбросить", "Discard"), destructive: true).ask() { close() }
        }
    }

    // MARK: Список файлов

    private func fileRow(_ file: GitChange) -> some View {
        let name = (file.path as NSString).lastPathComponent
        let dir = (file.path as NSString).deletingLastPathComponent
        let seen = viewed.contains(file.path)
        let url = URL(fileURLWithPath: root).appendingPathComponent(file.path)
        return HStack(spacing: 8) {
            Text(file.letter).font(.system(size: 10, weight: .bold, design: .monospaced)).foregroundStyle(file.color).frame(width: 12)
            VStack(alignment: .leading, spacing: 1) {
                Text(name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                if !dir.isEmpty {
                    Text(dir).font(.system(size: 10.5)).foregroundStyle(Ink.faint).lineLimit(1).truncationMode(.head)
                }
            }
            Spacer(minLength: 4)
            noteCount(file)
            if seen {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.teal)
            } else {
                counts(file)
            }
        }
        .opacity(seen ? 0.6 : 1)
        .help(file.path)
    }

    /// Сколько у файла замечаний: в списке слева и в шапке свернутого.
    @ViewBuilder
    private func noteCount(_ file: GitChange) -> some View {
        let count = notes.reduce(0) { $0 + ($1.file == file.path ? 1 : 0) }
        if count > 0 {
            HStack(spacing: 3) {
                Image(systemName: "text.bubble").font(.system(size: 10))
                Text("\(count)").font(.system(size: 11)).monospacedDigit()
            }
            .foregroundStyle(Ink.link)
            .fixedSize()
            .accessibilityElement()
            .accessibilityLabel(l.count(count, "замечание", "замечания", "замечаний", "note", "notes"))
        }
    }

    @ViewBuilder
    private func counts(_ file: GitChange) -> some View {
        let lines = diffs[file.path] ?? []
        let added = file.added ?? lines.filter { $0.kind == .add }.count
        let removed = file.removed ?? lines.filter { $0.kind == .del }.count
        HStack(spacing: 4) {
            if added > 0 { Text("+\(added)").foregroundStyle(Ink.teal) }
            if removed > 0 { Text("−\(removed)").foregroundStyle(Ink.red) }
        }
        .font(.system(size: 11, design: .monospaced))
    }

    // MARK: Дифф файла

    private func fileHeader(_ file: GitChange) -> some View {
        let seen = viewed.contains(file.path)
        let url = URL(fileURLWithPath: root).appendingPathComponent(file.path)
        return HStack(spacing: 8) {
            Button {
                if seen { viewed.remove(file.path) } else { viewed.insert(file.path) }
            } label: {
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(seen ? -90 : 0))
                    .frame(width: 18, height: 18)
            }
            .buttonStyle(.hoverCircle())
            Text(file.letter).font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(file.color).fixedSize()
            Text(file.path).font(.system(size: 12, weight: .semibold, design: .monospaced)).lineLimit(1).truncationMode(.head)
                .textSelection(.enabled)
                .layoutPriority(1)
            counts(file).fixedSize()
            if seen { noteCount(file) }
            Spacer(minLength: 8)
            Toggle(l.t("Просмотрено", "Viewed"), isOn: Binding(get: { seen }, set: { if $0 { viewed.insert(file.path) } else { viewed.remove(file.path) } }))
                .toggleStyle(.checkbox)
                .font(.system(size: 11))
                .fixedSize()
            if file.letter != "D" {
                let image = UTType(filenameExtension: url.pathExtension).flatMap { $0.conforms(to: .image) ? $0 : nil }
                if !narrow {
                    if let image {
                        Button(l.t("Сохранить копию…", "Save a Copy…")) { saveCopy(of: url, type: image) }
                            .buttonStyle(PillStyle(small: true)).fixedSize()
                    }
                    Button(l.t("Открыть", "Open")) { NSWorkspace.shared.open(url) }
                        .buttonStyle(PillStyle(small: true)).fixedSize()
                } else {
                    // рядом с именем файла кнопкам не хватает места: они уходят в меню
                    Menu {
                        Button(l.t("Открыть", "Open")) { NSWorkspace.shared.open(url) }
                        if let image { Button(l.t("Сохранить копию…", "Save a Copy…")) { saveCopy(of: url, type: image) } }
                    } label: { Image(systemName: "ellipsis") }
                        .menuStyle(.button).menuIndicator(.hidden).buttonStyle(ChipStyle(iconOnly: true)).fixedSize()
                        .accessibilityLabel(l.t("Еще", "More"))
                }
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(.bar, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.hairline))
    }

    private func saveCopy(of source: URL, type: UTType) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [type]
        panel.nameFieldStringValue = source.lastPathComponent
        panel.begin { response in
            guard response == .OK, let destination = panel.url,
                  source.standardizedFileURL != destination.standardizedFileURL else { return }
            do {
                try Data(contentsOf: source, options: .mappedIfSafe).write(to: destination, options: .atomic)
            } catch {
                NSApp.presentError(error)
            }
        }
    }

    @ViewBuilder
    private func fileBody(_ file: GitChange) -> some View {
        if let lines = diffs[file.path] {
            if lines.isEmpty {
                Text(l.t("Изменений в тексте нет", "No text changes")).font(.system(size: 12)).foregroundStyle(Ink.muted).padding(12)
            } else {
                DiffFileView(file: file.path, lines: lines.count > Self.diffLimit ? Array(lines.prefix(Self.diffLimit)) : lines,
                             notes: notes.filter { $0.file == file.path },
                             editing: editing?.file == file.path ? editing : nil, actions: actions, l: l)
                if lines.count > Self.diffLimit {
                    Text(l.t("Показаны первые \(Self.diffLimit) строк из \(lines.count). Весь дифф: git diff -- \(file.path)",
                             "Showing the first \(Self.diffLimit) of \(lines.count) lines. The whole diff: git diff -- \(file.path)"))
                        .font(.system(size: 11)).foregroundStyle(Ink.amber).padding(.horizontal, 4)
                        .textSelection(.enabled)
                }
                if file.letter == "D" {
                    Text(l.t("Файл удален. Вернуть его можно командой git restore \(file.path)",
                             "The file was deleted. git restore \(file.path) brings it back"))
                        .font(.system(size: 11)).foregroundStyle(Ink.faint).padding(.horizontal, 4)
                }
            }
        } else {
            ProgressView().controlSize(.small).padding(12)
                .onAppear { if shownLate.insert(file.path).inserted { Task { await reload() } } }
        }
    }

    /// Сколько строк диффа одного файла показывается. Дальше пометка, что дифф обрезан.
    static let diffLimit = 4000

    // MARK: Данные

    /// Диффы первых 60 файлов читаются сразу, остальных по мере прокрутки.
    static func toRead(_ files: [GitChange], late: Set<String>) -> [GitChange] {
        files.enumerated().filter { $0.offset < 60 || late.contains($0.element.path) }.map(\.element)
    }

    /// Запрос от карточки инспектора для этого репозитория: выбрать файл и прокрутить к нему.
    private func take() {
        guard let request = focus.request, request.root == root else { return }
        viewed.remove(request.path)
        selection = request.path
        scrollTarget = request.path
        focus.request = nil
    }

    private func step(_ delta: Int) {
        guard !files.isEmpty else { return }
        let index = selection.flatMap { s in files.firstIndex { $0.path == s } } ?? (delta > 0 ? -1 : files.count)
        let next = min(max(index + delta, 0), files.count - 1)
        selection = files[next].path
    }

    private func reload() async {
        let root = root
        let now = await Task.detached(priority: .utility) { GitChanges.snapshot(at: root) }.value
        guard let now else {
            let empty = GitChanges.Snapshot(root: root, files: [])
            if snapshot != empty { snapshot = empty }
            if !notGit { notGit = true }
            return
        }
        if notGit { notGit = false }
        // дифф файла с замечаниями нужен сразу: по нему видно, где их строки теперь
        let files = Self.toRead(now.files, late: shownLate.union(notes.map(\.file)))
        let known = diffKeys, previous = diffs
        // git diff только у файлов, которые изменились с прошлого раза, остальные берем готовыми
        let (parsed, keys) = await Task.detached(priority: .utility) {
            var out: [String: [DiffLine]] = [:]
            var keys: [String: String] = [:]
            for file in files {
                let key = GitChanges.changeKey(file, root: root)
                keys[file.path] = key
                if known[file.path] == key, let lines = previous[file.path] {
                    out[file.path] = lines
                } else {
                    out[file.path] = DiffParser.parse(GitChanges.diff(file, root: root))
                }
            }
            return (out, keys)
        }.value
        // без изменений ничего не присваиваем: иначе раз в 5 секунд перерисовывались бы все диффы
        if snapshot != now { snapshot = now }
        if keys != diffKeys {
            diffs = parsed
            diffKeys = keys
        }
        store.dropSettled(root, files: Set(now.files.map(\.path)), diffs: diffs)
    }
}

/// Строка диффа: две колонки номеров, знак, текст с переносом. Подложка + и − на всю ширину, номера на ней
/// чуть темнее, измененная середина строки ярче.
struct DiffRow: View {
    let line: DiffLine
    /// Строка под открытым полем замечания или под протяжкой.
    var picked = false
    /// К строке есть замечание.
    var noted = false
    /// Клик и протяжка по номерам. nil: замечание здесь не оставить (окно другого Mac).
    var pick: Pick?
    @State private var hover = false

    struct Pick {
        /// Система координат диффа файла: по высоте в ней находится строка под мышью.
        let space: String
        let hint: String
        /// Высота под мышью, nil: мышь еще на месте нажатия.
        let moved: @MainActor (CGFloat?) -> Void
        let done: @MainActor (CGFloat?) -> Void
    }

    var body: some View {
        switch line.kind {
        case .hunk:
            HStack(spacing: 8) {
                Text(line.section.isEmpty ? line.text : line.section)
                    .foregroundStyle(line.section.isEmpty ? Ink.faint : Ink.text2)
                Spacer(minLength: 8)
                if !line.section.isEmpty { Text(line.text).foregroundStyle(Ink.faint).font(.system(size: 10.5, design: .monospaced)) }
            }
            .font(.system(size: 11.5, design: .monospaced))
            .lineLimit(1)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .frame(maxWidth: .infinity)
            .background(Ink.link.opacity(0.08))
        case .note:
            Text(line.text).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.faint)
                .padding(.horizontal, 12).padding(.vertical, 4)
                .frame(maxWidth: .infinity, alignment: .leading)
        default:
            HStack(alignment: .top, spacing: 0) {
                number(line.old)
                number(line.new)
                Text(sign).foregroundStyle(tint).frame(width: 20)
                Text(content)
                    .foregroundStyle(Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.trailing, 12)
                    .textSelection(.enabled)
            }
            .font(.system(size: 12, design: .monospaced))
            .padding(.vertical, 1.5)
            // подложка номеров на всю высоту: длинная строка переносится, а номер у нее один
            .background(alignment: .leading) { if line.kind != .context { tint.opacity(0.08).frame(width: Self.gutter) } }
            .background(picked ? Ink.modeOnBg : fill)
            .overlay(alignment: .leading) {
                if picked || noted { Rectangle().fill(picked ? Ink.modeOnBorder : Ink.link).frame(width: 2) }
            }
            .overlay(alignment: .leading) { if let pick { pickArea(pick) } }
        }
    }

    /// Обе колонки номеров.
    private static let gutter: CGFloat = 104

    /// Клик по номерам открывает поле замечания, протяжка берет несколько строк.
    private func pickArea(_ pick: Pick) -> some View {
        Color.clear
            .frame(width: Self.gutter)
            .overlay(alignment: .topLeading) {
                if hover {
                    Image(systemName: "plus").font(.system(size: 9, weight: .bold)).foregroundStyle(.white)
                        .frame(width: 15, height: 15)
                        .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor))
                        .padding(.leading, 6).padding(.top, 1.5)
                }
            }
            .contentShape(Rectangle())
            .onHover { hover = $0 }
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .named(pick.space))
                .onChanged { pick.moved(Self.height($0)) }
                .onEnded { pick.done(Self.height($0)) })
            .accessibilityElement()
            .accessibilityAddTraits(.isButton)
            .accessibilityLabel("\(pick.hint) \(line.new ?? line.old ?? 0)")
            .accessibilityAction { pick.done(nil) }
    }

    /// Дрожь руки при клике соседнюю строку не берет.
    private static func height(_ value: DragGesture.Value) -> CGFloat? {
        abs(value.translation.height) < 4 ? nil : value.location.y
    }

    private var sign: String { line.kind == .add ? "+" : line.kind == .del ? "−" : " " }
    private var tint: Color { line.kind == .add ? Ink.teal : line.kind == .del ? Ink.red : Ink.faint }
    private var fill: Color { line.kind == .add ? Ink.teal.opacity(0.10) : line.kind == .del ? Ink.red.opacity(0.10) : .clear }

    private func number(_ n: Int?) -> some View {
        Text(n.map(String.init) ?? "")
            .foregroundStyle(Ink.faint)
            .frame(width: 46, alignment: .trailing)
            .padding(.trailing, 6)
    }

    private var content: AttributedString {
        var text = AttributedString(line.text.isEmpty ? " " : line.text)
        guard let same = line.same, line.kind == .add || line.kind == .del else { return text }
        let count = line.text.count
        let start = same.prefix, end = count - same.suffix
        guard start < end else { return text }
        let lower = text.index(text.startIndex, offsetByCharacters: start)
        let upper = text.index(text.startIndex, offsetByCharacters: end)
        text[lower..<upper].backgroundColor = tint.opacity(0.32)
        return text
    }
}
