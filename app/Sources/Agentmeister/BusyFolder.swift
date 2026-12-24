import SwiftUI

/// Рабочая копия git, в которой лежит папка: то же, что git rev-parse --show-toplevel, но по файлам. Папка бывает и из
/// реестра чужих сессий, git по ней не запускаем. У worktree и подмодуля .git это файл, и они считаются отдельно.
enum WorkingCopy {
    static func root(of path: String) -> String? {
        if Demo.active { return path }
        let fm = FileManager.default
        // настоящий путь: без ссылок и с теми буквами, которыми папка названа на диске
        guard var dir = (try? URL(fileURLWithPath: path).resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath else { return nil }
        while true {
            let dot = (dir as NSString).appendingPathComponent(".git")
            var folder: ObjCBool = false
            if fm.fileExists(atPath: dot, isDirectory: &folder), !folder.boolValue || fm.fileExists(atPath: dot + "/HEAD") { return dir }
            let up = (dir as NSString).deletingLastPathComponent
            if up == dir || up.isEmpty { return nil }
            dir = up
        }
    }
}

/// Корни рабочих копий открытых сессий и проектов. Читаются вне главного потока (WorkingCopiesReader): по ним видно,
/// что два агента правят одни и те же файлы.
@MainActor
final class WorkingCopies: ObservableObject {
    static let shared = WorkingCopies()
    /// Папка и корень ее копии. Папок вне git здесь нет.
    @Published private(set) var roots: [String: String] = [:]

    func read(_ paths: [String]) async {
        let found = await Task.detached(priority: .utility) {
            paths.reduce(into: [String: String]()) { $0[$1] = WorkingCopy.root(of: $1) }
        }.value
        // список папок уже другой: его читает следующий вызов, а этот мог отстать
        if !Task.isCancelled, found != roots { roots = found }
    }
}

/// Держит корни свежими, пока окно на экране: сразу, когда папок стало больше или меньше, и раз в 10 секунд, пока
/// приложение впереди (в папке могли сделать git init или worktree).
struct WorkingCopiesReader: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @ObservedObject private var live = LiveSessions.shared
    @Environment(\.appearsActive) private var appearsActive

    var body: some View {
        let paths = Set(workspace.tabs.map(\.spec.projectPath) + live.list.compactMap(\.cwd) + backend.state.projects.map(\.path)).sorted()
        Color.clear
            .task(id: paths + [appearsActive ? "1" : "0"]) {
                while !Task.isCancelled {
                    await WorkingCopies.shared.read(paths)
                    if !appearsActive { return }
                    try? await Task.sleep(for: .seconds(10))
                }
            }
    }
}

/// Агент, который работает в той же рабочей копии.
struct FolderMate: Identifiable, Equatable {
    let id: String
    let session: String?
    /// Его вкладка. Nil у сессии в другом окне: перейти к ней отсюда нельзя.
    let tab: UUID?
    let title: String
    let agent: LaunchSpec.Agent

    static func names(_ mates: [FolderMate], _ l: L) -> String {
        RunningWork.list(mates.map { l.t("«\($0.title)»", "“\($0.title)”") }, l, limit: 2)
    }
}

extension Workspace {
    /// Папка, в которой агент вкладки работает на самом деле: с --worktree Claude Code уходит в свою копию, и его реестр
    /// называет ее.
    func folder(of tab: TerminalTab) -> String {
        tab.sessionId.flatMap { id in LiveSessions.shared.list.first { $0.sessionId == id }?.cwd } ?? tab.spec.projectPath
    }

    /// Агенты в рабочей копии, где лежит папка. Терминалы не в счет.
    func mates(at path: String, state: AppState, roots known: [String: String]? = nil) -> [FolderMate] {
        let roots = known ?? WorkingCopies.shared.roots
        return mates(in: roots[path], except: nil, state, roots)
    }

    /// Соседи вкладки: другие агенты в ее рабочей копии.
    func mates(of tab: TerminalTab, state: AppState, roots known: [String: String]? = nil) -> [FolderMate] {
        let roots = known ?? WorkingCopies.shared.roots
        return mates(in: copy(of: tab, roots), except: tab, state, roots)
    }

    private func copy(of tab: TerminalTab, _ roots: [String: String]) -> String? { roots[folder(of: tab)] ?? roots[tab.spec.projectPath] }

    private func mates(in root: String?, except: TerminalTab?, _ state: AppState, _ roots: [String: String]) -> [FolderMate] {
        guard let root else { return [] }
        let l = L(state.lang), (tabs, others) = openSessions()
        return tabs.filter { $0 !== except && !$0.asleep && !$0.spec.terminal && copy(of: $0, roots) == root }.map {
            FolderMate(id: $0.id.uuidString, session: $0.sessionId, tab: $0.id, title: $0.title, agent: $0.spec.agent)
        } + others.enumerated().filter { $1.cwd.flatMap { roots[$0] } == root }.map { index, live in
            let title = [state.session(id: live.sessionId)?.title, live.name].compactMap { $0 }.first { !$0.isEmpty }
            return FolderMate(id: live.sessionId ?? "live-\(index)", session: live.sessionId, tab: nil, title: title ?? l.untitled, agent: .claude)
        }
    }
}

/// Рядом с веткой в заголовке: сколько еще агентов в этой же папке. В меню кто они, выбор открывает вкладку.
struct FolderMatesLabel: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @ObservedObject private var copies = WorkingCopies.shared
    @ObservedObject private var live = LiveSessions.shared
    let tab: TerminalTab
    /// Тесно: только значок и число.
    var short = false
    /// Перед ним в строке ничего нет, точка нужна после.
    var first = false

    var body: some View {
        let l = L(backend.state.lang)
        // терминал рядом с агентом обычное дело, предупреждать в нем не о чем
        let mates = tab.running && tab.spec.utility == nil && !tab.spec.terminal ? workspace.mates(of: tab, state: backend.state) : []
        if !mates.isEmpty {
            let text = l.t("в папке еще ", "") + l.count(mates.count, "агент", "агента", "агентов", "more agent here", "more agents here")
            // в тесной строке без точки: ее место нужнее имени ветки
            if !first, !short { Text("·").foregroundStyle(Ink.faint) }
            Menu {
                Section(l.t("Работают с теми же файлами и веткой", "They work on the same files and branch")) {
                    ForEach(mates) { mate in
                        Button {
                            if let id = mate.tab { workspace.selected = id }
                        } label: {
                            if let icon = AgentIcons.menuIcon(mate.agent) { Image(nsImage: icon) }
                            Text(mate.title + (mate.tab == nil ? l.t(" (в другом окне)", " (in another window)") : ""))
                        }
                        .disabled(mate.tab == nil)
                    }
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "person.2.fill").font(.system(size: 9, weight: .medium))
                    Text(short ? "+\(mates.count)" : text)
                }
            }
            .menuStyle(.button)
            .buttonStyle(.textLink(Ink.amber))
            .menuIndicator(.hidden)
            .fixedSize()
            .help(l.t("В этой папке работает и ", "Also working in this folder: ") + FolderMate.names(mates, l) + l.t(". Файлы и ветка у вас общие, проверь их перед коммитом.",
                                                                                          ". You share the files and the branch, check them before a commit."))
            .accessibilityLabel(text)
            if first { Text("·").foregroundStyle(Ink.faint) }
        }
    }
}

/// Строка у новой сессии: папка занята. Это подсказка, начать здесь же можно. start: начать в своем worktree, nil, если
/// выбранный агент так не умеет.
struct FolderBusyNote: View {
    let mates: [FolderMate]
    let l: L
    var start: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "person.2.fill").font(.system(size: 11)).foregroundStyle(Ink.amber)
            Text((mates.count == 1 ? l.t("Здесь уже работает ", "Already working here: ") : l.t("Здесь уже работают ", "Already working here: "))
                 + FolderMate.names(mates, l))
                .font(.system(size: 12))
                .foregroundStyle(Ink.text2)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            if let start {
                Button(l.t("Начать в своем worktree", "Start in its own worktree"), action: start)
                    .buttonStyle(PillStyle(small: true))
                    .fixedSize()
            }
        }
        .help(l.t("Файлы и ветка были бы общими: коммит или смена ветки в одной сессии заденет другую. В своем worktree у нее своя ветка.",
                  "They would share the files and the branch: a commit or a branch switch in one session affects the other. In its own worktree a session has its own branch."))
        .padding(.leading, 14)
        .padding(.trailing, start == nil ? 14 : 6)
        .padding(.vertical, start == nil ? 9 : 6)
        .background(RoundedRectangle(cornerRadius: 17, style: .continuous).fill(Ink.warnChip))
    }
}
