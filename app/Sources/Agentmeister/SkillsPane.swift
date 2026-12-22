import SwiftUI

/// Ответ agentmeister app-state skills: скиллы Claude Code и Codex и вес того, что агент читает в каждой сессии.
struct SkillsData: Decodable {
    struct Place: Decodable {
        let path: String
        let real: String
        let link: Bool
        let broken: Bool
    }

    struct Skill: Decodable, Identifiable {
        let name: String
        let agents: [String: Place]
        /// ok: одна папка на двоих, copies: одинаковые копии, differs: копии разошлись, single: только у одного,
        /// broken: ссылка никуда не ведет.
        let state: String
        var differs: [String]?
        /// У кого копия новее, если они разошлись.
        var newer: String?
        var description: String?
        let problems: [String]

        var id: String { name }
        var needsAttention: Bool { state == "differs" || state == "broken" || !problems.isEmpty }
    }

    struct Rules: Decodable {
        let path: String
        let bytes: Int
    }

    var skills: [Skill]
    var rules: [String: Rules]
    /// Описания скиллов в байтах: они попадают в каждую сессию, сам скилл читается, только когда нужен.
    var load: [String: Int]
    /// Правила у обоих агентов это один файл.
    var shared: Bool

    enum Group: CaseIterable { case attention, shared, claude, codex }

    func group(_ g: Group) -> [Skill] {
        skills.filter { skill in
            if skill.needsAttention { return g == .attention }
            if skill.agents.count > 1 { return g == .shared }
            return g == (skill.agents["claude"] != nil ? .claude : .codex)
        }
    }
}

extension Backend {
    func skills() async -> SkillsData? { await Self.json(["app-state", "skills"]) }
}

/// Раздел "Правила и скиллы": что видят Claude Code и Codex, где копии одного скилла разошлись и сколько текста агент
/// читает в каждой сессии. Копия заменяется ссылкой командой agentmeister skills, прежняя папка уходит в резервную.
struct SkillsPane: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @State private var data: SkillsData?
    @State private var loading = false
    @State private var loaded = false
    /// Скилл, над которым идет команда.
    @State private var busy: String?

    private static let agents = ["claude", "codex"]

    var l: L { L(settings.state.lang) }

    var body: some View {
        PaneTitle(text: l.t("Правила и скиллы", "Rules and skills")) {
            Spacer()
            Button { Task { await load() } } label: {
                HStack(spacing: 6) {
                    if loading && data != nil { ProgressView().controlSize(.mini) }
                    Text(l.t("Проверить снова", "Check again"))
                }
            }
            .buttonStyle(PillStyle(small: true))
            .disabled(loading)
        }
        if let data {
            weight(data)
            ForEach(SkillsData.Group.allCases, id: \.self) { group in
                let skills = data.group(group)
                if !skills.isEmpty {
                    SettingsGroup(title: title(group), subtitle: "\(skills.count)") {
                        ForEach(Array(skills.enumerated()), id: \.element.id) { index, skill in
                            if index > 0 { Divider() }
                            row(skill)
                        }
                    }
                }
            }
            if data.skills.isEmpty {
                Text(l.t("Скиллов пока нет. Claude Code ищет их в ~/.claude/skills, Codex в ~/.agents/skills.",
                         "No skills yet. Claude Code looks for them in ~/.claude/skills, Codex in ~/.agents/skills."))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
        } else if loaded {
            Text(l.t("Проверка не запустилась. Ошибку покажет команда agentmeister skills в терминале.",
                     "The check didn't run. Run agentmeister skills in a terminal to see the error."))
                .font(.system(size: 12)).foregroundStyle(Ink.red)
        }
        if data == nil && !loaded { ProgressView().controlSize(.small).task { await load() } }
    }

    private func title(_ group: SkillsData.Group) -> String {
        switch group {
        case .attention: return l.t("Нужно внимание", "Needs attention")
        case .shared: return l.t("Общие", "Shared")
        case .claude: return l.t("Только у Claude Code", "Claude Code only")
        case .codex: return l.t("Только у Codex", "Codex only")
        }
    }

    /// Что агент читает в начале каждой сессии: файл правил и описания скиллов.
    private func weight(_ data: SkillsData) -> some View {
        SettingsGroup(title: l.t("Читается в каждой сессии", "Read in every session"),
                      subtitle: data.shared ? l.t("правила у агентов общие", "both agents share one rules file") : nil) {
            ForEach(Array(Self.agents.enumerated()), id: \.element) { index, agent in
                if index > 0 { Divider() }
                HStack(spacing: 10) {
                    Text(name(agent)).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.text).frame(width: 110, alignment: .leading)
                    Text(rules(data.rules[agent]) + " · " + l.t("описания скиллов ", "skill descriptions ") + l.bytes(data.load[agent] ?? 0))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                    Spacer(minLength: 0)
                }
                .frame(minHeight: 36)
                .help(data.rules[agent].map { tilde($0.path) } ?? "")
            }
        }
    }

    private func rules(_ file: SkillsData.Rules?) -> String {
        file.map { l.t("правила ", "rules ") + l.bytes($0.bytes) } ?? l.t("правил нет", "no rules file")
    }

    private func name(_ agent: String) -> String { agent == "claude" ? "Claude Code" : "Codex" }

    private func row(_ skill: SkillsData.Skill) -> some View {
        HStack(spacing: 10) {
            Circle().fill(skill.needsAttention ? Ink.amberDot : skill.agents.count > 1 ? Ink.tealDot : Ink.dotOff).frame(width: 7, height: 7)
            VStack(alignment: .leading, spacing: 2) {
                Text(skill.name).font(.system(size: 12.5, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                ForEach(notes(skill), id: \.self) { note in
                    Text(note).font(.system(size: 12)).foregroundStyle(skill.needsAttention ? Ink.amber : Ink.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Spacer(minLength: 8)
            action(skill)
        }
        .padding(.vertical, 7)
        .frame(minHeight: 38)
        .help(skill.description ?? "")
        .contextMenu {
            ForEach(Self.agents.filter { skill.agents[$0]?.broken == false }, id: \.self) { agent in
                Button(l.t("Показать папку \(name(agent))", "Show the \(name(agent)) folder")) {
                    NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: skill.agents[agent]!.real)])
                }
            }
        }
    }

    /// Пояснение под именем: чем разошлись копии и что в скилле не так.
    private func notes(_ skill: SkillsData.Skill) -> [String] {
        var out: [String] = []
        if skill.state == "differs", let files = skill.differs, !files.isEmpty {
            let more = files.count - 3
            let list = files.prefix(3).joined(separator: ", ") + (more > 0 ? l.t(" и еще \(more)", " and \(more) more") : "")
            out.append(l.t("Копии разошлись: ", "The copies differ: ") + list
                       + (skill.newer.map { l.t(". Новее у \(name($0))", ". \(name($0)) has the newer one") } ?? ""))
        } else if skill.state == "copies" {
            out.append(l.t("Две одинаковые копии: правка в одной до другой не дойдет", "Two identical copies: an edit in one won't reach the other"))
        }
        return out + skill.problems
    }

    @ViewBuilder private func action(_ skill: SkillsData.Skill) -> some View {
        if busy == skill.name {
            ProgressView().controlSize(.small)
        } else if skill.state == "broken" {
            PillButton(title: l.t("Убрать ссылку", "Remove the link"), small: true) { run(skill, ["skills", "unlink", skill.name]) }
                .help(l.t("Ссылка уйдет в резервную папку", "The link goes to the backup folder"))
        } else if skill.state == "differs" || skill.state == "copies" {
            Menu(l.t("Свести", "Merge")) {
                ForEach(Self.agents, id: \.self) { agent in
                    Button(l.t("Оставить версию \(name(agent))", "Keep the \(name(agent)) version")
                           + (skill.newer == agent ? l.t(", она новее", ", it's newer") : "")) {
                        run(skill, ["skills", "link", skill.name, "--from", agent])
                    }
                }
            }
            .menuStyle(.button)
            .buttonStyle(PillStyle(small: true))
            .fixedSize()
            .help(l.t("Вторая копия станет ссылкой на эту, а сама уйдет в резервную папку", "The other copy becomes a link to this one and moves to the backup folder"))
        } else if skill.agents.count == 1, let agent = skill.agents.keys.first {
            let other = agent == "claude" ? "codex" : "claude"
            PillButton(title: l.t("Дать \(name(other))", "Add to \(name(other))"), small: true) { run(skill, ["skills", "link", skill.name, "--from", agent]) }
                .help(l.t("\(name(other)) получит ссылку на эту же папку", "\(name(other)) gets a link to the same folder"))
        }
    }

    private func run(_ skill: SkillsData.Skill, _ args: [String]) {
        guard busy == nil else { return }
        busy = skill.name
        Task {
            await backend.perform(args)
            await load()
            busy = nil
        }
    }

    private func load() async {
        loading = true
        let fresh = await backend.skills()
        withAnimation(.snappy(duration: 0.2)) {
            data = fresh
            loaded = true
        }
        loading = false
    }
}
