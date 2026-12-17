import SwiftUI

// Общее у двух листов новой сессии, на этом Mac и на другом: сверху запрос, под ним проект с агентом, начало и маршрут.

/// Поле первого запроса: текст, под ним вложения и ряд кнопок внутри той же рамки.
struct SessionPromptBox<Field: View, Strip: View, Tools: View>: View {
    /// Над полем держат файлы.
    var highlighted = false
    @ViewBuilder let field: Field
    @ViewBuilder let strip: Strip
    @ViewBuilder let tools: Tools

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            field
            strip
            HStack(spacing: 8) { tools }
        }
        .padding(.horizontal, 12)
        .padding(.top, 12)
        .padding(.bottom, 10)
        .background(RoundedRectangle(cornerRadius: 16).fill(Ink.card))
        .overlay(RoundedRectangle(cornerRadius: 16).strokeBorder(highlighted ? Color.accentColor : Ink.buttonBorder))
    }
}

/// Сам текст запроса. Высота постоянная: длинный запрос прокручивается, а лист не растет под руками.
struct SessionPromptEditor: View {
    static let height: CGFloat = 112
    @Binding var text: String
    let placeholder: String

    var body: some View {
        TextEditor(text: $text)
            .font(.system(size: 13, design: .monospaced))
            .scrollContentBackground(.hidden)
            .frame(height: Self.height)
            .overlay(alignment: .topLeading) {
                if text.isEmpty {
                    Text(placeholder)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(Ink.faint)
                        // отступ строки у NSTextView внутри TextEditor
                        .padding(.horizontal, 5)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }
            .accessibilityLabel(placeholder)
    }
}

/// Агенты с их иконками. [terminal]: последним идет терминал, его значение "terminal".
struct AgentCapsule: View {
    @Binding var selection: String
    let agents: [String]
    var terminal = false
    /// Во всю ширину листа, как ряды под ним.
    var wide = false
    let l: L

    var body: some View {
        SegmentedCapsule(selection: $selection,
                         options: agents.map { ($0, LaunchSpec.Agent(rawValue: $0)?.shortName ?? $0, nil) } + (terminal ? [("terminal", l.t("Терминал", "Terminal"), nil)] : []),
                         compact: !wide,
                         icon: { AgentBadge(agent: LaunchSpec.Agent(rawValue: $0), size: 16) })
            .accessibilityElement(children: .contain)
            .accessibilityLabel(l.agent)
    }
}

/// Проект слева, агенты справа. Все пять агентов с иконками рядом с проектом не помещаются: тогда проект над ними.
/// Решает набор агентов, а не длина имени проекта, иначе лист перестраивался бы при выборе проекта.
struct SessionWhereRow<Project: View, Agents: View>: View {
    @ViewBuilder let project: Project
    /// true: ряд агентов свой, во всю ширину.
    @ViewBuilder let agents: (Bool) -> Agents

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                project.frame(minWidth: 0, idealWidth: 140, maxWidth: .infinity, alignment: .leading)
                agents(false).fixedSize()
            }
            VStack(alignment: .leading, spacing: 12) {
                project
                agents(true)
            }
        }
    }
}

/// Выбор проекта: иконка, имя и список.
struct SessionProjectMenu<Icon: View>: View {
    @Binding var selection: String
    let projects: [(id: String, name: String)]
    let l: L
    @ViewBuilder let icon: Icon

    var body: some View {
        Menu {
            Picker(l.project, selection: $selection) {
                ForEach(projects, id: \.id) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        } label: {
            SessionProjectLabel(name: projects.first { $0.id == selection }?.name ?? l.project, menu: true) { icon }
        }
        .menuStyle(.button)
        .buttonStyle(.hoverCapsule(.overlay))
        .menuIndicator(.hidden)
        .accessibilityLabel(l.project)
    }
}

struct SessionProjectLabel<Icon: View>: View {
    let name: String
    var menu = false
    @ViewBuilder let icon: Icon

    var body: some View {
        HStack(spacing: 7) {
            icon
            Text(name).fontWeight(.medium).foregroundStyle(Ink.text).lineLimit(1).truncationMode(.middle)
            if menu { Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold)).foregroundStyle(Ink.muted) }
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(Capsule().fill(Ink.chip))
        .contentShape(Capsule())
    }
}

/// Строка под маршрутом: куда пойдет агент. У предупреждения и обычной строки одна высота, лист при выборе не прыгает.
struct SessionRouteNote: View {
    let direct: Bool
    /// Маршрут еще не выбран.
    var missing = false
    let agent: LaunchSpec.Agent?
    let warning: String
    let l: L

    var body: some View {
        if direct {
            DirectWarning(text: warning)
        } else {
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(missing ? Ink.amber : Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var text: String {
        if missing { return l.t("Выбери маршрут: для новых сессий стоит \"спрашивать\".", "Pick a route: new sessions are set to ask.") }
        return switch agent {
        case .agy: l.t("Antigravity пойдет в сеть через proxy, в своей песочнице.", "Antigravity goes online through the proxy, in its own sandbox.")
        case nil: l.t("Команды пойдут в сеть через proxy, внутри sandbox-exec.", "Commands go online through the proxy, inside sandbox-exec.")
        default: l.t("Агент пойдет в сеть через proxy, внутри sandbox-exec.", "The agent goes online through the proxy, inside sandbox-exec.")
        }
    }
}
