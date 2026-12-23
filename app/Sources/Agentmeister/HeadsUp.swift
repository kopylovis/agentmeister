import AppKit
import SwiftUI

/// Ответ app-state headsup: заметки Heads up и You should know из Claude Code, новые первыми.
struct HeadsUpData: Decodable, Equatable {
    struct Entry: Decodable, Hashable {
        let ts: Double?
        let headline: String
        let project: String?
        let cwd: String?
        let session: String?
        let tag: String?
        let times: Int?
        /// Пояснение с карточки, если на ней нажимали Learn more: жирная строка и пункты, markdown.
        let detail: String?
        /// На карточке нажали Understood, Chat in main session или "I knew this": плагин записал заголовок в known.
        let read: Bool?

        /// У старых записей тега нет, их показывал тот же плагин как Heads up.
        var isHeadsUp: Bool { tag != "You should know" }

        /// Текст для строки ввода в том же виде, в каком Learn more присылает заметку в сессию.
        var offerText: String {
            var lines = ["Here is a note offered by a side agent:", "", "> " + (tag ?? "Heads up") + " · " + headline]
            if let detail, !detail.isEmpty {
                lines.append(">")
                lines += detail.split(separator: "\n", omittingEmptySubsequences: false).map { $0.isEmpty ? ">" : "> " + $0 }
            }
            return lines.joined(separator: "\n") + "\n\n"
        }
    }

    let entries: [Entry]
    let path: String
    let plugin: Bool
    /// Файл плагина you-should-know. Он меняется, когда на карточке нажали кнопку, а история только со следующим хуком.
    let store: String?
    let max: Int
}

/// Заметки Heads up для карточки Claude Code и вкладок. Заметки есть только у Claude Code. Первый раз список берется
/// из agentmeister app-state headsup (он и досматривает файл плагина), потом список перечитывается, когда меняется
/// headsup.jsonl (его дописывает notify-hook, когда Claude Code показал заметку) или сам файл плагина (на карточке
/// нажали Understood или Chat in main session, а хук сработает только со следующим запросом).
@MainActor
final class HeadsUpStore: ObservableObject {
    static let shared = HeadsUpStore()
    private static let seenKey = "headsup.seen"
    private static let sessionSeenKey = "headsup.sessionSeen"
    private static let sinceKey = "headsup.since"
    private static let remoteReadKey = "headsup.remoteRead"
    private let since: Double

    @Published private(set) var data: HeadsUpData?
    /// Время самой новой заметки, когда лист заметок последний раз открывали.
    @Published private(set) var seen: Double
    /// То же для каждой сессии: поповер ее чипа во вкладке.
    @Published private(set) var sessionSeen: [String: Double]
    /// Заметки, которые прочли с телефона или другого Mac (RemoteNote.id).
    @Published private(set) var remoteRead: Set<String> = []
    private var stamp: Date?
    private var storeStamp: Date?
    private var timer: Timer?
    private var sources: [DispatchSourceFileSystemObject] = []
    private var started = false
    private var loading = false

    private init() {
        let defaults = UserDefaults.standard
        if Demo.active {
            // демо: новыми считаются заметки последнего часа, настройки пользователя не трогаем
            since = Date().timeIntervalSince1970 - 3600
            seen = since
            sessionSeen = [:]
            return
        }
        // до первого запуска с этой версией новых заметок нет: иначе вся старая история засветилась бы как новая
        if defaults.object(forKey: Self.sinceKey) == nil { defaults.set(Date().timeIntervalSince1970, forKey: Self.sinceKey) }
        since = defaults.double(forKey: Self.sinceKey)
        seen = max(defaults.double(forKey: Self.seenKey), since)
        sessionSeen = defaults.dictionary(forKey: Self.sessionSeenKey) as? [String: Double] ?? [:]
        remoteRead = Set(defaults.stringArray(forKey: Self.remoteReadKey) ?? [])
    }

    func start() {
        guard !started else { return }
        started = true
        Task {
            await reload()
            watch()
        }
    }

    /// Следить за папкой истории: notify-hook заменяет headsup.jsonl целиком (запись во временный файл и rename),
    /// поэтому событие приходит на папку, а не на сам файл. Без папки остается редкий таймер с допуском.
    /// Так же следить за папкой файла плагина: он тоже пишется целиком.
    private func watch() {
        guard !Demo.active, sources.isEmpty, timer == nil, let path = data?.path else { return }
        let dirs = Set([path, data?.store].compactMap { $0 }.map { ($0 as NSString).deletingLastPathComponent })
        for dir in dirs {
            let fd = open(dir, O_EVTONLY)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler {
                MainActor.assumeIsolated { HeadsUpStore.shared.checkFile() }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            sources.append(source)
        }
        guard sources.count < dirs.count else { return }
        let t = Timer(timeInterval: 30, repeats: true) { _ in
            MainActor.assumeIsolated { HeadsUpStore.shared.checkFile() }
        }
        t.tolerance = 5
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func reload() async {
        guard !loading else { return }
        loading = true
        defer { loading = false }
        let fresh: HeadsUpData? = await Backend.json(["app-state", "headsup"])
        guard let fresh else { return }
        stamp = Self.modified(fresh.path)
        storeStamp = fresh.store.flatMap(Self.modified)
        if fresh != data { data = fresh }
    }

    /// В папке плагина лежат и файлы других плагинов: перечитываем, только если сменилась история или файл заметок.
    private func checkFile() {
        guard let path = data?.path else { return }
        if Self.modified(path) != stamp || data?.store.flatMap(Self.modified) != storeStamp { Task { await reload() } }
    }

    private static func modified(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    var entries: [HeadsUpData.Entry] { data?.entries ?? [] }

    func entries(session: String) -> [HeadsUpData.Entry] { entries.filter { $0.session == session } }

    /// Новая: показана после последнего открытия листа и ее не прочли в Claude Code. Прочли, если на карточке нажали
    /// Learn more (пояснение сохраняется только тогда), Understood, Chat in main session или "I knew this".
    func isNew(_ e: HeadsUpData.Entry) -> Bool { !Self.read(e) && (e.ts ?? 0) > seen && !readRemotely(e) }

    func isNew(_ e: HeadsUpData.Entry, session: String) -> Bool {
        !Self.read(e) && (e.ts ?? 0) > max(sessionSeen[session] ?? 0, since) && !readRemotely(e)
    }

    /// Прочли хоть где-нибудь: на карточке, в листе заметок, в чипе вкладки, с телефона или другого Mac. Для них она
    /// больше не новая.
    func wasRead(_ e: HeadsUpData.Entry) -> Bool { !isNew(e) || e.session.map { !isNew(e, session: $0) } == true }

    private func readRemotely(_ e: HeadsUpData.Entry) -> Bool {
        !remoteRead.isEmpty && remoteRead.contains(RemoteNote.id(e.ts, e.headline))
    }

    /// Заметки прочли с телефона или другого Mac. Помним только те, что еще есть в истории.
    func markRead(_ ids: Set<String>) {
        let next = Self.merge(remoteRead, ids, alive: Set(entries.map { RemoteNote.id($0.ts, $0.headline) }))
        guard next != remoteRead else { return }
        remoteRead = next
        if !Demo.active { UserDefaults.standard.set(next.sorted(), forKey: Self.remoteReadKey) }
    }

    nonisolated static func merge(_ old: Set<String>, _ new: Set<String>, alive: Set<String>) -> Set<String> {
        old.union(new).intersection(alive)
    }

    private static func read(_ e: HeadsUpData.Entry) -> Bool { e.detail != nil || e.read == true }

    func markSeen() {
        let newest = entries.compactMap(\.ts).max() ?? 0
        guard newest > seen else { return }
        seen = newest
        if !Demo.active { UserDefaults.standard.set(newest, forKey: Self.seenKey) }
    }

    func markSeen(session: String) {
        let newest = entries(session: session).compactMap(\.ts).max() ?? 0
        guard newest > sessionSeen[session] ?? 0 else { return }
        sessionSeen[session] = newest
        // словарь не растет бесконечно: остаются сессии, у которых еще есть заметки в истории
        let alive = Set(entries.compactMap(\.session))
        sessionSeen = sessionSeen.filter { alive.contains($0.key) }
        if !Demo.active { UserDefaults.standard.set(sessionSeen, forKey: Self.sessionSeenKey) }
    }

}

/// Чипы заметок в карточке Claude Code: Heads up и You should know с числом. Точка, пока есть заметки новее
/// последнего открытия листа. Клик открывает лист с этим фильтром.
struct HeadsUpCardChips: View {
    @ObservedObject private var store = HeadsUpStore.shared
    let l: L
    @State private var sheet: HeadsUpSheet.Filter?

    var body: some View {
        let entries = store.entries
        let headsUp = entries.filter(\.isHeadsUp)
        let know = entries.filter { !$0.isHeadsUp }
        if !entries.isEmpty {
            HStack(spacing: 6) {
                if !headsUp.isEmpty { chip("Heads up", headsUp, .tag("Heads up")) }
                if !know.isEmpty { chip("You should know", know, .tag("You should know")) }
            }
            .sheet(item: $sheet) { filter in HeadsUpSheet(initial: filter) }
            .onAppear {
                // демо-сцена headsup сразу открывает лист заметок
                if Demo.active && Demo.scene == "headsup" { sheet = .all }
            }
        }
    }

    private func chip(_ title: String, _ items: [HeadsUpData.Entry], _ filter: HeadsUpSheet.Filter) -> some View {
        let fresh = items.contains(where: store.isNew)
        return Chip(background: fresh ? Ink.claudeBadgeBg : Ink.chip, foreground: fresh ? Ink.claudeBadge : Ink.text2,
                    action: { sheet = filter }) {
            if fresh { Circle().fill(Ink.amberDot).frame(width: 6, height: 6) }
            Text(title)
            Text("\(items.count)").foregroundStyle(Ink.text)
        }
        .help(l.t("Заметки, которые показывал Claude Code, в том числе закрытые", "Notes Claude Code has shown, closed ones included"))
        .accessibilityLabel(title + ", " + l.count(items.count, "заметка", "заметки", "заметок", "note", "notes")
                            + (fresh ? l.t(", есть новые", ", new ones") : ""))
    }
}

/// Лист заметок Claude Code: фильтры-чипы по тегу и проекту, список новыми первыми. Открытие отмечает заметки
/// прочитанными. Claude Code хранит только заголовки, время и проект agentmeister записывает сам.
struct HeadsUpSheet: View {
    enum Filter: Hashable, Identifiable {
        case all
        case tag(String)
        case project(String)
        var id: String { "\(self)" }
    }

    @Environment(\.appLang) private var lang
    @EnvironmentObject var workspace: Workspace
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var store = HeadsUpStore.shared
    @State private var filter: Filter
    @State private var all = false
    private static let shown = 30

    init(initial: Filter = .all) {
        _filter = State(initialValue: initial)
    }

    private var l: L { L(lang) }

    private func matches(_ e: HeadsUpData.Entry, _ f: Filter) -> Bool {
        switch f {
        case .all: return true
        case .tag(let tag): return tag == "You should know" ? !e.isHeadsUp : e.isHeadsUp
        case .project(let p): return e.project == p
        }
    }

    var body: some View {
        let entries = store.entries
        let list = entries.filter { matches($0, filter) }
        // проекты по числу заметок, самые частые первыми; в ряд помещается пять
        let projects = Dictionary(grouping: entries.compactMap(\.project), by: { $0 }).map { ($0.key, $0.value.count) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0 < $1.0 }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                AgentBadge(agent: .claude, size: 28)
                Text(l.t("Заметки Claude Code", "Claude Code notes")).font(.system(size: 17, weight: .semibold))
                Spacer()
                Text(l.count(entries.count, "заметка", "заметки", "заметок", "note", "notes"))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    filterChip(l.t("Все", "All"), entries.count, .all)
                    filterChip("Heads up", entries.filter(\.isHeadsUp).count, .tag("Heads up"))
                    let know = entries.filter { !$0.isHeadsUp }.count
                    if know > 0 { filterChip("You should know", know, .tag("You should know")) }
                    if !projects.isEmpty {
                        Rectangle().fill(Ink.hairline).frame(width: 1, height: 18).padding(.horizontal, 4)
                        ForEach(projects.prefix(5), id: \.0) { p in filterChip(p.0, p.1, .project(p.0)) }
                    }
                }
            }
            if list.isEmpty {
                Text(store.data?.plugin == false ? l.t("Claude Code еще не показывал заметок", "Claude Code has not shown any notes yet")
                                                 : l.t("Заметок нет", "No notes"))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        // id по самой заметке: по номеру строки раскрытая заметка после смены фильтра оставалась на чужой
                        ForEach(Array(list.prefix(all ? list.count : Self.shown)), id: \.self) { e in
                            HeadsUpRow(entry: e, fresh: store.isNew(e), l: l, showProject: true, action: action(e))
                        }
                    }
                }
                .frame(maxHeight: 440)
            }
            HStack(spacing: 16) {
                if list.count > Self.shown {
                    Button(all ? l.t("Свернуть", "Show fewer") : l.t("Показать все", "Show all")) { all.toggle() }
                        .buttonStyle(.textLink)
                }
                if let path = store.data?.path {
                    Button(tilde(path)) { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) }
                        .buttonStyle(.textLink(Ink.muted))
                        .help(l.t("Показать в Finder", "Show in Finder"))
                }
                Spacer()
                PillButton(title: l.t("Готово", "Done"), prominent: true) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
            .font(.system(size: 12))
        }
        .padding(22)
        .frame(width: 640)
        .task { await store.reload() }
        .onDisappear { store.markSeen() }
    }

    /// Вкладка сессии заметки открыта и агент в ней работает: вставить туда. Иначе скопировать текст.
    private func action(_ e: HeadsUpData.Entry) -> HeadsUpRow.Action {
        if let sid = e.session, let tab = workspace.tabs.first(where: { $0.sessionId == sid && $0.running && $0.spec.utility == nil }) {
            return HeadsUpRow.Action(title: l.t("Вставить во вкладку", "Insert into its tab"),
                                     help: l.t("Вписать заметку в строку ввода этой сессии, не отправляя", "Type the note into this session's input without sending it")) {
                dismiss()
                tab.insertNote(e, workspace: workspace)
            }
        }
        return HeadsUpRow.Action(title: l.t("Скопировать", "Copy"),
                                 help: l.t("Сессия закрыта. Скопировать заметку в том виде, в каком ее присылает Learn more", "The session is closed. Copy the note the way Learn more sends it")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(e.offerText, forType: .string)
        }
    }

    private func filterChip(_ title: String, _ count: Int, _ f: Filter) -> some View {
        let on = filter == f
        return Button { filter = f } label: {
            HStack(spacing: 5) {
                Text(title)
                Text("\(count)").foregroundStyle(on ? Ink.modeOn : Ink.text)
            }
            .font(.system(size: 12))
            .foregroundStyle(on ? Ink.modeOn : Ink.text2)
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(Capsule().fill(on ? Ink.modeOnBg : Ink.chip))
            .overlay(Capsule().strokeBorder(on ? Ink.modeOnBorder : .clear))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }
}

/// Одна заметка: заголовок, под ним время, проект, тег и сколько раз показана. Новая отмечена точкой.
/// Пояснение Learn more, если оно сохранено, раскрывается стрелкой. Кнопка справа внизу вставляет или копирует заметку.
struct HeadsUpRow: View {
    struct Action {
        let title: String
        let help: String
        let run: () -> Void
    }

    let entry: HeadsUpData.Entry
    let fresh: Bool
    let l: L
    var showProject = true
    var compact = false
    var action: Action? = nil
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Circle().fill(fresh ? Ink.amberDot : .clear).frame(width: 6, height: 6)
                    .accessibilityHidden(!fresh)
                    .accessibilityLabel(l.t("новая", "new"))
                Text(entry.headline)
                    .font(.system(size: compact ? 12.5 : 13))
                    .foregroundStyle(Ink.text)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if entry.detail != nil {
                    Button { withAnimation(.easeOut(duration: 0.15)) { expanded.toggle() } } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(Ink.muted)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .frame(width: 18, height: 18)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help(expanded ? l.t("Свернуть пояснение", "Hide the explanation") : l.t("Пояснение из Learn more", "The Learn more explanation"))
                    .accessibilityLabel(expanded ? l.t("Свернуть пояснение", "Hide the explanation") : l.t("Показать пояснение", "Show the explanation"))
                }
            }
            if expanded, let detail = entry.detail {
                HeadsUpDetail(text: detail)
                    .padding(.leading, 14)
            }
            HStack(spacing: 8) {
                Text(meta)
                    .font(.system(size: 11))
                    .foregroundStyle(Ink.faint)
                    .help(entry.cwd.map(tilde) ?? "")
                Spacer(minLength: 8)
                if let action {
                    PillButton(title: action.title, small: true, action: action.run)
                        .help(action.help)
                }
            }
            .padding(.leading, 14)
        }
        .padding(compact ? 10 : 12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: compact ? 10 : 12).fill(Ink.card))
        .onAppear { if Demo.active && Demo.scene == "headsup-detail" && entry.detail != nil { expanded = true } }
    }

    private var meta: String {
        var parts = [entry.ts.map(when) ?? l.t("раньше, время неизвестно", "earlier, time unknown")]
        if showProject, let project = entry.project { parts.append(project) }
        if let tag = entry.tag, tag != "Heads up" { parts.append(tag) }
        if let n = entry.times, n > 1 { parts.append(l.t("показана ", "shown ") + l.count(n, "раз", "раза", "раз", "time", "times")) }
        if entry.detail != nil { parts.append("Learn more") }
        return parts.joined(separator: " · ")
    }

    private func when(_ ts: Double) -> String {
        let date = Date(timeIntervalSince1970: ts)
        let format: String
        if Calendar.current.isDateInToday(date) {
            format = "HH:mm"
        } else {
            let thisYear = Calendar.current.isDate(date, equalTo: Date(), toGranularity: .year)
            format = l.en ? (thisYear ? "MMM d, HH:mm" : "MMM d yyyy, HH:mm") : (thisYear ? "d MMM, HH:mm" : "d MMM yyyy, HH:mm")
        }
        return Self.formatter(format, l.locale).string(from: date)
    }

    /// Форматтеры на (локаль, формат): строк в листе до сотни, а DateFormatter дорогой, и лист перерисовывается
    /// на каждую публикацию Backend и Workspace.
    @MainActor private static var formatters: [String: DateFormatter] = [:]

    @MainActor private static func formatter(_ format: String, _ locale: Locale) -> DateFormatter {
        let key = locale.identifier + "|" + format
        if let f = formatters[key] { return f }
        let f = DateFormatter()
        f.locale = locale
        f.dateFormat = format
        formatters[key] = f
        return f
    }
}

/// Пояснение Learn more: строки markdown, пункты "- " с маркером, жирное и код внутри строки как есть.
struct HeadsUpDetail: View {
    let text: String
    @Environment(\.textOrigin) private var origin

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(Array(text.split(separator: "\n").enumerated()), id: \.offset) { _, raw in
                let line = String(raw)
                if line.hasPrefix("- ") || line.hasPrefix("* ") {
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("•").foregroundStyle(Ink.muted)
                        inline(String(line.dropFirst(2)))
                    }
                } else {
                    inline(line)
                }
            }
        }
        .font(.system(size: 12))
        .foregroundStyle(Ink.text2)
        .textSelection(.enabled)
        .environment(\.openURL, origin.action)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.black.opacity(0.18)))
    }

    private func inline(_ line: String) -> some View {
        let parsed = try? AttributedString(markdown: line, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace))
        return Text(parsed ?? AttributedString(line)).fixedSize(horizontal: false, vertical: true)
    }
}

/// Чип заметок сессии во вкладке Claude Code, после чипа proxy. Появляется с первой заметкой этой сессии.
/// Янтарный с точкой, пока новую заметку не открыли. Клик открывает поповер с заметками сессии.
struct SessionHeadsUpChip: View {
    @Environment(\.appLang) private var lang
    @EnvironmentObject var workspace: Workspace
    @ObservedObject var tab: TerminalTab
    /// Только значок и число.
    var compact = false
    @ObservedObject private var store = HeadsUpStore.shared
    @State private var open = false
    @State private var sheet: HeadsUpSheet.Filter?

    private var l: L { L(lang) }

    var body: some View {
        if tab.spec.agent == .claude, tab.spec.utility == nil, let sid = tab.sessionId {
            let notes = store.entries(session: sid)
            if !notes.isEmpty {
                let fresh = notes.contains { store.isNew($0, session: sid) }
                Chip(background: fresh ? Ink.claudeBadgeBg : Ink.chip, foreground: fresh ? Ink.claudeBadge : Ink.text2,
                     action: { open.toggle() }) {
                    if fresh { Circle().fill(Ink.amberDot).frame(width: 6, height: 6) }
                    if compact { Image(systemName: "note.text").font(.system(size: 11)) } else { Text("Heads up") }
                    Text("\(notes.count)").foregroundStyle(Ink.text)
                }
                .help(l.t("Заметки Heads up этой сессии", "Heads up notes from this session"))
                .accessibilityLabel("Heads up, " + l.count(notes.count, "заметка", "заметки", "заметок", "note", "notes")
                                    + (fresh ? l.t(", есть новые", ", new ones") : ""))
                .popover(isPresented: $open, arrowEdge: .bottom) {
                    popover(sid, notes).environment(\.textOrigin, tab.spec.textOrigin)
                }
                .onChange(of: open) { if !open { store.markSeen(session: sid) } }
                .sheet(item: $sheet) { filter in HeadsUpSheet(initial: filter) }
                .onAppear {
                    if Demo.active && (Demo.scene == "headsup-session" || Demo.scene == "headsup-detail") { open = true }
                }
            }
        }
    }

    private func popover(_ sid: String, _ notes: [HeadsUpData.Entry]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .firstTextBaseline) {
                Text(l.t("Heads up в этой сессии", "Heads up in this session")).font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(l.count(notes.count, "заметка", "заметки", "заметок", "note", "notes"))
                    .font(.system(size: 11)).foregroundStyle(Ink.faint)
            }
            ScrollView {
                VStack(spacing: 8) {
                    ForEach(notes, id: \.self) { e in
                        HeadsUpRow(entry: e, fresh: store.isNew(e, session: sid), l: l, showProject: false, compact: true,
                                   action: tab.running ? HeadsUpRow.Action(
                                       title: l.t("В строку ввода", "Insert into input"),
                                       help: l.t("Вписать заметку в строку ввода, не отправляя. Enter нажмешь сам", "Type the note into the input without sending it. You press Enter yourself")) {
                                           open = false
                                           tab.insertNote(e, workspace: workspace)
                                       } : nil)
                    }
                }
            }
            .frame(maxHeight: 460)
            HStack {
                let project = (tab.spec.projectPath as NSString).lastPathComponent
                Button(l.t("Все заметки \(project)", "All notes for \(project)")) {
                    open = false
                    sheet = store.entries.contains { $0.project == project } ? .project(project) : .all
                }
                .buttonStyle(.textLink)
                Spacer()
            }
            .font(.system(size: 12))
        }
        .padding(14)
        .frame(width: 420)
    }
}
