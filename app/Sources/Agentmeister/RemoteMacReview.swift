import SwiftUI

/// Что открыто вместо вкладки: проект того Mac или изменения, которые сделал агент вкладки.
enum RemotePlace: Equatable {
    case project(String)
    case tab(String)

    var fields: [String: Any] {
        switch self {
        case .project(let id): ["project": id]
        case .tab(let id): ["tab": id]
        }
    }
}

/// Изменения и диффы того Mac. Список обновляется, пока экран открыт, а дифф берется, когда файл доехал до окна.
@MainActor
final class RemoteReview: ObservableObject {
    struct Diff: Equatable {
        static func == (a: Self, b: Self) -> Bool { a.key == b.key }
        var key: String
        var lines: [DiffLine]
        var cut: Bool
    }

    static let pause = 5.0

    @Published private(set) var info: RemoteProjectInfo?
    /// nil: еще не пришли.
    @Published private(set) var changes: RemoteChanges?
    @Published private(set) var diffs: [String: Diff] = [:]
    /// Почему изменений нет: код отказа или link.
    @Published private(set) var error: String?

    let place: RemotePlace
    private let session: RemoteMacSession
    private var loading: Set<String> = []

    init(_ place: RemotePlace, session: RemoteMacSession) {
        self.place = place
        self.session = session
    }

    func loadInfo() async {
        guard case .project(let id) = place, let found = try? await session.project(id), found != info else { return }
        info = found
    }

    func reload() async {
        do {
            let next = try await session.changes(place)
            if next != changes { changes = next }
            let paths = Set(next.files.map(\.id))
            if diffs.keys.contains(where: { !paths.contains($0) }) { diffs = diffs.filter { paths.contains($0.key) } }
            if error != nil { error = nil }
        } catch RemoteMacError.refused(let code) {
            if error != code { error = code }
        } catch {
            if !Task.isCancelled, changes == nil { self.error = "link" }
        }
    }

    /// Дифф файла, если его еще нет или файл с тех пор менялся. Старый остается на экране, пока едет новый.
    func load(_ file: RemoteChanges.File) async {
        guard diffs[file.id]?.key != file.key, loading.insert(file.id).inserted else { return }
        defer { loading.remove(file.id) }
        // файл правят прямо сейчас: куски от разных версий не склеиваем, начинаем сначала
        for _ in 0..<3 {
            let whole: (key: String, text: String, cut: Bool)?
            do { whole = try await fetch(file.id) } catch { return }
            guard let (key, text, cut) = whole else { continue }
            let lines = await Task.detached(priority: .userInitiated) { DiffParser.parse(text) }.value
            guard !Task.isCancelled else { return }
            diffs[file.id] = Diff(key: key, lines: lines, cut: cut)
            return
        }
    }

    /// nil: файл изменился между кусками.
    private func fetch(_ path: String) async throws -> (key: String, text: String, cut: Bool)? {
        let first = try await session.diff(place, path: path)
        var text = first.text, next = first.next
        while let from = next {
            let part = try await session.diff(place, path: path, from: from)
            guard part.key == first.key, part.next.map({ $0 > from }) ?? true else { return nil }
            text += "\n" + part.text
            next = part.next
        }
        return (first.key, text, first.cut)
    }
}

/// Экран проекта другого Mac: слева изменения, параллельные задачи, бэклог и коммиты, справа диффы подряд.
struct RemoteReviewView: View {
    @ObservedObject var session: RemoteMacSession
    let place: RemotePlace
    let l: L
    @StateObject private var model: RemoteReview
    @State private var viewed: Set<String> = []
    @State private var target: String?

    init(session: RemoteMacSession, place: RemotePlace, l: L) {
        self.session = session
        self.place = place
        self.l = l
        _model = StateObject(wrappedValue: RemoteReview(place, session: session))
    }

    private var mode: RemoteMacMode { .shared }
    private var online: Bool { session.connection == .online }
    private var tab: RemoteTab? {
        guard case .tab(let id) = place else { return nil }
        return session.tabs.first { $0.id == id }
    }
    private var files: [RemoteChanges.File] { model.changes?.files ?? [] }

    var body: some View {
        VStack(spacing: 10) {
            header
            if !online { RemoteOfflineBar(session: session) }
            HStack(alignment: .top, spacing: 12) {
                side.frame(width: 290)
                diffs.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Ink.card)
                    .clipShape(.windowCard)
            }
        }
        .background {
            Button("") { mode.review = nil }.keyboardShortcut(.cancelAction).hidden().accessibilityHidden(true)
        }
        .task(id: online) {
            guard online else { return }
            await model.loadInfo()
            while !Task.isCancelled {
                // за спиной другого окна git того Mac не гоняем
                if NSApp.isActive || model.changes == nil { await model.reload() }
                try? await Task.sleep(for: .seconds(RemoteReview.pause))
            }
        }
    }

    // MARK: шапка

    private var header: some View {
        let name = tab?.project ?? model.info?.name ?? ""
        let detail = [model.changes?.branch ?? model.info?.branch, tab?.title].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        return HStack(spacing: 12) {
            RemoteProjectIcon(session: session, icon: tab?.icon ?? model.info?.icon, size: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(name.isEmpty ? l.t("Проект", "Project") : name).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Text(detail.isEmpty ? " " : detail).font(.system(size: 11, design: .monospaced)).foregroundStyle(Ink.muted).lineLimit(1).truncationMode(.middle)
            }
            Spacer(minLength: 12)
            if case .project(let id) = place {
                Button(l.newSession) { mode.askNewSession(project: id) }.buttonStyle(PillStyle(small: true)).disabled(!online)
            }
            Button(tab == nil ? l.t("К вкладкам", "Back to tabs") : l.t("К вкладке", "Back to the tab")) { mode.review = nil }
                .buttonStyle(PillStyle(small: true))
                .help(l.t("Закрыть (Esc)", "Close (Esc)"))
        }
        .padding(.horizontal, 6)
        .frame(height: 44)
    }

    // MARK: слева

    private var side: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                changeList
                if let info = model.info {
                    if !info.parallel.isEmpty { parallel(info) }
                    if !info.todos.isEmpty { backlog(info) }
                    if !info.commits.isEmpty { commits(info) }
                }
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func heading(_ title: String, _ trailing: String? = nil) -> some View {
        HStack(alignment: .firstTextBaseline) {
            Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text)
            Spacer()
            if let trailing { Text(trailing).font(.system(size: 11)).foregroundStyle(Ink.faint) }
        }
    }

    @ViewBuilder private var changeList: some View {
        if let changes = model.changes, changes.total > 0 {
            let numbers = DiffColumns(changes.files.map(\.change))
            let seen = viewed.intersection(changes.files.map(\.id)).count
            VStack(alignment: .leading, spacing: 4) {
                heading(l.t("Изменения", "Changes"), seen > 0 ? l.t("просмотрено \(seen) из \(changes.total)", "viewed \(seen) of \(changes.total)")
                        : l.count(changes.total, "файл", "файла", "файлов", "file", "files"))
                ForEach(changes.files) { file in
                    Button {
                        viewed.remove(file.id)
                        target = file.id
                    } label: { GitChangeRow(file: file.change, numbers: numbers, seen: viewed.contains(file.id)) }
                        .buttonStyle(.hover(6))
                        .help(file.change.path)
                }
                if changes.total > changes.files.count {
                    Text(l.t("и еще \(changes.total - changes.files.count)", "and \(changes.total - changes.files.count) more"))
                        .font(.system(size: 12)).foregroundStyle(Ink.faint).padding(.horizontal, 4)
                }
            }
        }
    }

    private func parallel(_ info: RemoteProjectInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(l.t("Параллельные задачи", "Parallel tasks"))
            ForEach(info.parallel, id: \.branch) { p in RemoteParallelCard(item: p, l: l) }
        }
    }

    private func backlog(_ info: RemoteProjectInfo) -> some View {
        let open = info.todos.filter { !$0.done }.count
        return VStack(alignment: .leading, spacing: 8) {
            heading(l.t("Бэклог", "Backlog"), l.t("открыто \(open)", "\(open) open"))
            ForEach(Array(info.todos.enumerated()), id: \.offset) { _, t in
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: t.done ? "checkmark.square.fill" : "square").foregroundStyle(t.done ? Ink.faint : Ink.muted)
                    Text(t.text).strikethrough(t.done).foregroundStyle(t.done ? Ink.faint : Ink.text2)
                }
                .font(.system(size: 12))
            }
        }
    }

    private func commits(_ info: RemoteProjectInfo) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            heading(l.t("Последние коммиты", "Recent commits"))
            ForEach(info.commits, id: \.sha) { c in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text(c.sha).font(.system(size: 12, design: .monospaced)).foregroundStyle(Ink.link)
                    Text(c.subject).font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(1)
                }
                .help(c.subject)
            }
        }
    }

    // MARK: справа

    @ViewBuilder private var diffs: some View {
        if let error = model.error, model.changes == nil || error == "no-git" {
            ContentUnavailableView(l.t("Изменений не видно", "Can't show changes"), systemImage: "questionmark.folder",
                                   description: Text(RemoteMacText.refusal(error, l)))
        } else if model.changes == nil {
            if online { ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity) }
        } else if files.isEmpty {
            ContentUnavailableView(l.t("Рабочая копия чистая", "The working tree is clean"), systemImage: "checkmark.circle",
                                   description: Text(l.t("Незакоммиченных изменений нет", "No uncommitted changes")))
        } else {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12, pinnedViews: [.sectionHeaders]) {
                        ForEach(files) { file in
                            Section {
                                if !viewed.contains(file.id) { fileBody(file) }
                            } header: { fileHeader(file) }
                                .id(file.id)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: target) {
                    guard let target else { return }
                    withAnimation(.snappy) { proxy.scrollTo(target, anchor: .top) }
                    self.target = nil
                }
            }
        }
    }

    private func fileHeader(_ file: RemoteChanges.File) -> some View {
        let seen = viewed.contains(file.id), change = file.change
        func toggle(_ on: Bool) { if on { viewed.insert(file.id) } else { viewed.remove(file.id) } }
        return HStack(spacing: 8) {
            Button { toggle(!seen) } label: {
                Image(systemName: "chevron.down").font(.system(size: 10, weight: .semibold))
                    .rotationEffect(.degrees(seen ? -90 : 0)).frame(width: 18, height: 18)
            }
            .buttonStyle(.hoverCircle())
            .accessibilityLabel(seen ? l.t("Развернуть", "Expand") : l.t("Свернуть", "Collapse"))
            Text(change.letter).font(.system(size: 11, weight: .bold, design: .monospaced)).foregroundStyle(change.color)
            Text(change.path).font(.system(size: 12, weight: .semibold, design: .monospaced)).lineLimit(1).truncationMode(.head).textSelection(.enabled)
            HStack(spacing: 4) {
                if let n = change.added, n > 0 { Text("+\(n)").foregroundStyle(Ink.teal) }
                if let n = change.removed, n > 0 { Text("−\(n)").foregroundStyle(Ink.red) }
            }
            .font(.system(size: 11, design: .monospaced)).fixedSize()
            Spacer(minLength: 8)
            Toggle(l.t("Просмотрено", "Viewed"), isOn: Binding(get: { seen }, set: toggle))
                .toggleStyle(.checkbox).font(.system(size: 11)).fixedSize()
        }
        .padding(.horizontal, 10)
        .frame(height: 36)
        .background(.bar, in: RoundedRectangle(cornerRadius: 8))
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.hairline))
    }

    private func fileBody(_ file: RemoteChanges.File) -> some View {
        Group {
            if let diff = model.diffs[file.id] {
                if !diff.lines.isEmpty {
                    LazyVStack(spacing: 0) { ForEach(diff.lines) { DiffRow(line: $0) } }
                        .clipShape(RoundedRectangle(cornerRadius: 8))
                        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Ink.hairline))
                }
                if diff.cut || diff.lines.isEmpty {
                    Text(diff.lines.isEmpty && diff.cut ? l.t("Файл слишком большой, дифф виден только на том Mac", "The file is too big, its diff is only on that Mac")
                         : diff.cut ? l.t("Показано не все: целиком дифф виден на том Mac", "Not everything is shown: the full diff is on that Mac")
                         : l.t("Изменений в тексте нет", "No text changes"))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(12)
                }
            } else {
                ProgressView().controlSize(.small).padding(12)
            }
        }
        .task(id: [file.key, online ? "online" : ""]) { if online { await model.load(file) } }
    }
}

/// Параллельная задача проекта на том Mac.
struct RemoteParallelCard: View {
    let item: RemoteProjectInfo.Parallel
    let l: L

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                GlowDot(color: item.running ? Ink.tealDot : Color(hex: 0x7C8BFF), glow: item.running)
                Text(item.branch).font(.system(size: 12, design: .monospaced)).lineLimit(1)
                Spacer(minLength: 4)
                Text(item.running ? l.t("идет", "running") : l.t("готово", "done"))
                    .font(.system(size: 11)).foregroundStyle(item.running ? Ink.teal : Ink.muted)
            }
            if !item.task.isEmpty { Text(item.task).font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(2) }
            Text([l.count(item.ahead, "коммит", "коммита", "коммитов", "commit", "commits"),
                  item.dirty > 0 ? l.t("незакоммичено \(item.dirty)", "\(item.dirty) uncommitted") : nil].compactMap { $0 }.joined(separator: " · "))
                .font(.system(size: 11)).foregroundStyle(Ink.muted)
            if let tab = item.tab {
                Button(l.t("К вкладке", "Go to tab")) { RemoteMacMode.shared.select(tab) }.buttonStyle(PillStyle(small: true))
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
    }
}
