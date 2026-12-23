import SwiftUI

/// Рабочая копия проекта из agentmeister parallel list --all --json: git worktree, кто бы его ни сделал.
struct Worktree: Decodable, Equatable, Identifiable {
    struct Build: Decodable, Equatable {
        let path: String
        let size: Int
    }

    let path: String
    var branch: String?
    var head: String?
    var main = false
    /// Параллельная задача agentmeister: ее влитая ветка уходит вместе с папкой.
    var task: Bool?
    /// С чем сравнивали ветку и сколько ее коммитов там нет. Nil, если сравнивать не с чем.
    var base: String?
    var unmerged: Int?
    /// Коммиты, которых нет ни в одной ветке: они пропали бы вместе с папкой. Nil, если git не ответил.
    var lost: Int?
    /// Незакоммиченные файлы. Nil, если git не ответил: это не ноль.
    var dirty: Int?
    var changed: Double?
    var sessions: [String]?
    var keep = false
    var locked: String?
    var missing: Bool?
    var offline: Bool?
    var submodules: Bool?
    /// Папка не считает себя копией этого проекта: ничего с ней не делаем.
    var foreign: Bool?
    var bare: Bool?
    var size: Int?
    var build: [Build]?

    var id: String { path }
    var folder: String { (path as NSString).lastPathComponent }
    var name: String { branch ?? folder }
    var gone: Bool { missing == true || offline == true }
    var usable: Bool { !gone && foreign != true && bare != true }
    var buildSize: Int { (build ?? []).map(\.size).reduce(0, +) }

    /// Размер, когда меняли, что не закоммичено и влита ли ветка.
    func facts(_ l: L) -> String {
        if offline == true { return l.t("диск не подключен", "its disk isn't connected") }
        if missing == true { return l.t("папки уже нет", "the folder is gone") }
        if foreign == true { return l.t("не похожа на копию этого проекта", "doesn't look like a copy of this project") }
        var out: [String] = []
        if let size { out.append(l.bytes(size)) }
        if let changed { out.append(l.agoLong(changed)) }
        if let dirty { if dirty > 0 { out.append(l.t("незакоммичено \(dirty)", "\(dirty) uncommitted")) } }
        else { out.append(l.t("незакоммиченное не посчитать", "uncommitted unknown")) }
        if let base, let unmerged {
            out.append(unmerged == 0 ? branch == nil ? l.t("все коммиты есть в \(base)", "all commits are in \(base)") : l.t("влита в \(base)", "merged into \(base)")
                                     : l.t("\(commits(unmerged, l)) не в \(base)", "\(commits(unmerged, l)) not in \(base)"))
        }
        if locked != nil { out.append(l.t("заперта git", "locked by git")) }
        // строка узкая: переносить ее можно только между фактами
        return out.map { $0.replacingOccurrences(of: " ", with: "\u{00A0}") }.joined(separator: " · ")
    }

    private func commits(_ n: Int, _ l: L) -> String { l.count(n, "коммит", "коммита", "коммитов", "commit", "commits") }

    /// Почему трогать нельзя, или nil. tabs: открытые в копии вкладки этого окна, их agentmeister знает не все.
    func refusal(removing: Bool, tabs: [String], _ l: L) -> String? {
        let working = tabs.isEmpty ? sessions ?? [] : tabs
        if removing, main { return l.t("Основную рабочую копию убрать нельзя.", "The main working copy can't be removed.") }
        if !working.isEmpty {
            let names = RunningWork.list(working.map { l.t("«\($0)»", "“\($0)”") }, l)
            return l.t("Здесь открыто: \(names). Сначала закрой.", "Open here: \(names). Close it first.")
        }
        if keep { return l.t("Копия отмечена «Не трогать».", "This copy is marked “Don't touch”.") }
        if offline == true || foreign == true || bare == true || (missing == true && !removing) { return facts(l) }
        if removing, let locked {
            return l.t("Копию запер git", "Git keeps this copy locked") + (locked.isEmpty ? "" : ": \(RunningWork.short(locked))") + ". "
                + l.t("Отпереть: ", "To unlock: ") + "git worktree unlock '\(path.replacingOccurrences(of: "'", with: "'\\''"))'"
        }
        return nil
    }

    /// Вопрос перед удалением называет все, что пропадет, и что будет с веткой.
    func removeQuestion(_ l: L) -> Question {
        var text: [String] = []
        if missing == true {
            text.append(l.t("Папки \(tilde(path)) уже нет, удалится только запись о ней в git.", "The folder \(tilde(path)) is already gone, only git's record of it is deleted."))
            if let lost, lost > 0 {
                text.append(l.t("Коммитов, которых нет ни в одной ветке: \(lost). До них будет не добраться.",
                                "Commits that are in no branch: \(lost). There will be no way back to them."))
            }
        } else {
            text.append(l.t("Папка \(tilde(path)) удалится целиком, вместе с настройками и сборкой, которых нет в git.",
                            "The whole folder \(tilde(path)) is deleted, with the settings and build files that git doesn't have."))
            var lose: [String] = []
            if let dirty { if dirty > 0 { lose.append(l.t("незакоммиченных файлов \(dirty)", "uncommitted files: \(dirty)")) } }
            else { lose.append(l.t("незакоммиченное, сколько его, git не ответил", "uncommitted files, git didn't say how many")) }
            if let lost { if lost > 0 { lose.append(l.t("коммитов без ветки \(lost)", "commits in no branch: \(lost)")) } }
            else { lose.append(l.t("коммиты без ветки, если они есть", "commits in no branch, if there are any")) }
            if submodules == true { lose.append(l.t("изменения в подмодулях, их не проверить", "changes in submodules, which can't be checked")) }
            text.append(lose.isEmpty ? l.t("Незакоммиченного в ней нет.", "Nothing in it is uncommitted.")
                                     : l.t("Пропадет: ", "This will be lost: ") + lose.joined(separator: ", ") + ".")
        }
        if let branch {
            if let base, let unmerged, unmerged > 0 {
                text.append(l.t("Ветка \(branch) останется: \(commits(unmerged, l)) не в \(base).", "The branch \(branch) stays: \(commits(unmerged, l)) not in \(base)."))
            } else if task == true, let base, unmerged == 0 {
                text.append(l.t("Ветка \(branch) влита в \(base) и тоже удалится.", "The branch \(branch) is merged into \(base) and is deleted too."))
            } else {
                text.append(l.t("Ветка \(branch) останется.", "The branch \(branch) stays."))
            }
        }
        return Question(title: l.t("Убрать рабочую копию «\(name)»?", "Remove the working copy “\(name)”?"), text: text.joined(separator: " "),
                        button: l.t("Убрать", "Remove"), destructive: true)
    }

    /// Согласились на то, что назвал вопрос: если с тех пор в копии появилось новое, agentmeister откажется.
    func removeArgs(_ project: String) -> [String] {
        ["parallel", "remove", path, "-p", project, "--force", "--seen", (dirty.map(String.init) ?? "?") + "," + (lost.map(String.init) ?? "?")]
    }

    func cleanQuestion(_ l: L) -> Question {
        let names = RunningWork.list((build ?? []).sorted { $0.size > $1.size }.map { "\($0.path) \(l.bytes($0.size))" }, l, limit: 5)
        return Question(title: l.t("Удалить файлы сборки?", "Delete the build files?"),
                        text: l.t("В \(tilde(path)): \(names). Git их не хранит, следующая сборка сделает их заново.",
                                  "In \(tilde(path)): \(names). Git doesn't keep them, the next build makes them again."),
                        button: l.t("Удалить", "Delete"), destructive: true)
    }

    func cleanArgs(_ project: String) -> [String] { ["parallel", "clean", path, "-p", project, "-y"] }

    /// Буквы не различаем, как и диск Mac: git хранит путь так, как его набрали.
    func holds(_ folder: String) -> Bool {
        let (own, folder) = (path.lowercased(), folder.lowercased())
        return folder == own || folder.hasPrefix(own + "/")
    }
}

struct WorktreeList: Decodable, Equatable {
    var worktrees: [Worktree]

    /// Основная первой, за ней остальные, недавние сверху.
    var ordered: [Worktree] { worktrees.filter(\.main) + worktrees.filter { !$0.main }.sorted { ($0.changed ?? 0) > ($1.changed ?? 0) } }
}

/// Рабочие копии открытого проекта. Список приходит сразу, размеры считаются следом: папки бывают большими.
@MainActor
final class WorktreeStore: ObservableObject {
    static let shared = WorktreeStore()
    @Published private var loaded: (project: String, list: WorktreeList)?
    /// Размеры живут 10 минут: при каждом открытии проекта обходить все его папки заново незачем.
    private var sizes: [String: (at: Date, size: Int, build: [Worktree.Build])] = [:]

    /// Nil, пока ответа нет, а у agentmeister старше приложения его не будет никогда: тогда раздела нет.
    func list(_ project: String) -> WorktreeList? { loaded?.project == project ? loaded?.list : nil }

    private static func ask(_ project: String, _ more: [String] = []) async -> WorktreeList? {
        await Backend.json(["parallel", "list", "--all", "--json"] + more + ["-p", project])
    }

    /// opening: проект сейчас открывают. После команды его экран мог уже смениться, чужой список тогда не затираем.
    func reload(_ project: String, opening: Bool = false) async {
        let wanted = { !Task.isCancelled && (opening || self.loaded?.project == project) }
        guard wanted(), var fresh = await Self.ask(project), wanted() else { return }
        fill(&fresh)
        publish(fresh, project)
        let old = Date().addingTimeInterval(-600)
        guard fresh.worktrees.count > 1, fresh.worktrees.contains(where: { $0.usable && (sizes[$0.path]?.at ?? .distantPast) < old }),
              var sized = await Self.ask(project, ["--sizes"]), wanted() else { return }
        for tree in sized.worktrees { if let size = tree.size { sizes[tree.path] = (Date(), size, tree.build ?? []) } }
        fill(&sized)
        publish(sized, project)
    }

    /// Одна копия, как она есть сейчас: вопрос перед удалением не должен опираться на старый список.
    func fresh(_ path: String, _ project: String) async -> Worktree? {
        guard var list = await Self.ask(project) else { return nil }
        fill(&list)
        return list.worktrees.first { $0.path == path }
    }

    func forgetSize(_ path: String) { sizes[path] = nil }

    private func fill(_ list: inout WorktreeList) {
        for i in list.worktrees.indices where list.worktrees[i].size == nil {
            guard let known = sizes[list.worktrees[i].path] else { continue }
            (list.worktrees[i].size, list.worktrees[i].build) = (known.size, known.build)
        }
    }

    private func publish(_ list: WorktreeList, _ project: String) {
        if loaded?.project != project || loaded?.list != list { loaded = (project, list) }
    }
}

/// Раздел "Рабочие копии" на экране проекта. Удаляется только одна копия за раз и только после вопроса.
struct WorktreesSection: View {
    @EnvironmentObject var backend: Backend
    @EnvironmentObject var workspace: Workspace
    @EnvironmentObject var ui: UIState
    let path: String
    let name: String
    @ObservedObject private var store = WorktreeStore.shared
    @ObservedObject private var copies = WorkingCopies.shared
    @ObservedObject private var runs = CommandRuns.shared
    @State private var all = false
    /// Почему последнее нажатие ничего не сделало.
    @State private var refused: (path: String, text: String)?
    private static let few = 5

    var l: L { L(backend.state.lang) }

    var body: some View {
        // одна основная папка это обычный проект, раздел ему не нужен
        if let trees = store.list(path)?.ordered, trees.count > 1 {
            let total = trees.compactMap(\.size).reduce(0, +)
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(l.t("Рабочие копии", "Working copies")).font(.system(size: 14, weight: .semibold))
                    Spacer()
                    Text("\(trees.count)" + (total > 0 ? " · " + l.bytes(total) : "")).font(.system(size: 12)).foregroundStyle(Ink.faint)
                }
                .help(l.t("Все git worktree проекта: параллельные задачи, копии Claude Code и Codex, сделанные руками. Пока копия есть, ее ветку не открыть в другой папке.",
                          "Every git worktree of the project: parallel tasks, copies made by Claude Code and Codex, and ones made by hand. While a copy exists, its branch can't be checked out in another folder."))
                ForEach(all ? trees : Array(trees.prefix(Self.few))) { row($0) }
                if trees.count > Self.few {
                    Button(all ? l.t("Свернуть", "Fewer") : l.t("Еще \(trees.count - Self.few)", "\(trees.count - Self.few) more")) { all.toggle() }
                        .buttonStyle(.textLink)
                        .font(.system(size: 12))
                }
            }
        }
    }

    private func tabs(in tree: Worktree) -> [TerminalTab] {
        let inner = (store.list(path)?.worktrees ?? []).filter { $0.path != tree.path && tree.holds($0.path) }
        return workspace.tabs.filter { tab in
            let works = workspace.folder(of: tab), folder = copies.roots[works] ?? works
            return tab.running && tree.holds(folder) && !(tree.main && inner.contains { $0.holds(folder) })
        }
    }

    private func row(_ tree: Worktree) -> some View {
        let open = tabs(in: tree)
        let busy = !open.isEmpty || tree.sessions?.isEmpty == false
        let run = runs.latest { ($0.count > 2) && $0[0] == "parallel" && ["remove", "clean"].contains($0[1]) && $0[2] == tree.path }
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                GlowDot(color: busy ? Ink.tealDot : Ink.savedDot, glow: busy)
                Text(tree.branch ?? l.t("без ветки ", "no branch ") + (tree.head?.prefix(7) ?? ""))
                    .font(.system(size: 12, design: .monospaced))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if tree.keep {
                    Image(systemName: "pin.fill").font(.system(size: 10)).foregroundStyle(Ink.amber)
                        .help(l.t("Не трогать", "Don't touch")).accessibilityLabel(l.t("Не трогать", "Don't touch"))
                }
                if let kind = busy ? l.t("открыта", "open") : tree.main ? l.t("основная", "main copy") : tree.task == true ? l.t("задача", "task") : nil {
                    Text(kind).font(.system(size: 11)).foregroundStyle(busy ? Ink.teal : Ink.muted).fixedSize()
                }
            }
            Text(tilde(tree.path)).font(.system(size: 11)).foregroundStyle(Ink.faint).lineLimit(1).truncationMode(.middle).help(tilde(tree.path))
            Text(tree.facts(l)).font(.system(size: 11)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 6) {
                if let tab = open.first {
                    Button(l.t("К вкладке", "Go to tab")) {
                        workspace.selected = tab.id
                        ui.projectScreen = nil
                    }
                    .buttonStyle(PillStyle(small: true))
                } else if tree.usable, !tree.main {
                    Button(l.t("Открыть сессию", "Open a session")) { start(tree) }.buttonStyle(PillStyle(small: true))
                }
                if let run, run.phase == .running {
                    Button { CommandRuns.shared.show(run) } label: {
                        HStack(spacing: 6) {
                            ProgressView().controlSize(.mini)
                            Text(run.title).lineLimit(1)
                        }
                    }
                    .buttonStyle(PillStyle(small: true))
                } else {
                    actions(tree)
                }
            }
            if let why = refused?.path == tree.path ? refused?.text : failure(run) {
                Text(why).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
        .contextMenu {
            Button(l.t("Открыть папку в Finder", "Open the folder in Finder")) { NSWorkspace.shared.open(URL(fileURLWithPath: tree.path, isDirectory: true)) }
                .disabled(tree.gone)
            Button(l.t("Скопировать путь", "Copy path")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(tree.path, forType: .string)
            }
        }
    }

    private func failure(_ run: CommandRun?) -> String? {
        guard let run, run.phase == .failed else { return nil }
        return run.stopped ? l.t("Остановлено", "Stopped") : run.reason ?? l.t("Команда не прошла", "The command failed")
    }

    private func actions(_ tree: Worktree) -> some View {
        Menu(l.t("Убрать…", "Clean up…")) {
            if tree.usable {
                Button(l.t("Удалить сборку", "Delete build files") + (tree.buildSize > 0 ? ", " + l.bytes(tree.buildSize) : "") + "…") { ask(tree, removing: false) }
                    .disabled(tree.buildSize == 0)
            }
            if !tree.main {
                Button(l.t("Убрать рабочую копию…", "Remove the working copy…"), role: .destructive) { ask(tree, removing: true) }
            }
            Divider()
            Toggle(l.t("Не трогать", "Don't touch"), isOn: Binding(get: { tree.keep }, set: { mark(tree, $0) }))
        }
        .menuStyle(.button)
        .buttonStyle(PillStyle(small: true))
        .fixedSize()
    }

    private func start(_ tree: Worktree) {
        var spec = LaunchSpec(projectName: name + " · " + tree.name, projectPath: tree.path, agent: backend.state.preferredAgent)
        spec.applyDefaultRoute(backend.state)
        ui.projectScreen = nil
        workspace.launch(spec, state: backend.state, ui: ui)
    }

    private func mark(_ tree: Worktree, _ on: Bool) {
        refused = nil
        Task {
            _ = await backend.perform(["parallel", "keep", tree.path, "-p", path] + (on ? [] : ["--off"]))
            await store.reload(path)
        }
    }

    /// Спросить о том, что в копии сейчас, а не о том, что было, когда открыли экран.
    private func ask(_ shown: Worktree, removing: Bool) {
        refused = nil
        let project = path
        Task {
            guard let tree = await store.fresh(shown.path, project) else {
                refused = (shown.path, l.t("Не получилось узнать, что в этой копии.", "Couldn't find out what is in this copy."))
                // ее могли убрать в терминале: тогда строка уйдет
                return await store.reload(project)
            }
            Question.later {
                let stop = { tree.refusal(removing: removing, tabs: tabs(in: tree).map(\.title), l) }
                if let why = stop() { return refused = (tree.path, why) }
                guard (removing ? tree.removeQuestion(l) : tree.cleanQuestion(l)).ask() else { return }
                // пока вопрос был на экране, вкладку здесь могли открыть с телефона
                if let why = stop() { return refused = (tree.path, why) }
                CommandRuns.shared.start(removing ? tree.removeArgs(project) : tree.cleanArgs(project),
                                         title: removing ? l.t("Убираю", "Removing") : l.t("Удаляю сборку", "Deleting build files"),
                                         icon: "trash", host: .main, sheet: false) {
                    store.forgetSize(tree.path)
                    await ProjectInfo.shared.refresh(project)
                    await store.reload(project)
                }
            }
        }
    }
}
