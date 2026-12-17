import SwiftUI

/// Список команд над полем запроса, пока в нем набирают "/…", как в приложении на телефоне.
struct RemoteSlash: Equatable {
    /// Столько команд тот Mac и присылает: список листается, прятать его хвост незачем.
    static let limit = 300

    var commands: [RemoteCommand] = []
    var cursor = 0
    /// Список закрыли по Esc: вернется, когда "/" наберут заново.
    var closed = false

    /// Поле начинается с "/", и в нем еще нет пробела. Сначала команды, которые начинаются с набранного, потом те, где
    /// оно внутри имени.
    func matches(_ text: String) -> [RemoteCommand] {
        guard !closed, text.hasPrefix("/"), !text.contains(where: \.isWhitespace) else { return [] }
        let q = text.dropFirst().lowercased()
        guard !q.isEmpty else { return Array(commands.prefix(Self.limit)) }
        let starts = commands.filter { $0.name.lowercased().hasPrefix(q) }
        let inside = commands.filter { let name = $0.name.lowercased(); return !name.hasPrefix(q) && name.contains(q) }
        return Array((starts + inside).prefix(Self.limit))
    }

    mutating func typed(_ text: String) {
        cursor = 0
        if !text.hasPrefix("/") || text == "/" { closed = false }
    }

    enum Act: Equatable { case none, handled, pick(String) }

    /// Клавиша, пока список открыт. none: она не для списка. Enter на команде, набранной целиком, отправляет ее.
    mutating func press(_ key: String, text: String) -> Act {
        let found = matches(text)
        guard !found.isEmpty else { return .none }
        let at = min(cursor, found.count - 1)
        switch key {
        case "up": cursor = max(at - 1, 0)
        case "down": cursor = min(at + 1, found.count - 1)
        case "esc": closed = true
        case "enter" where text == "/" + found[at].name: return .none
        case "enter", "tab": return .pick(found[at].name)
        default: return .none
        }
        return .handled
    }
}

struct RemoteSlashList: View {
    let items: [RemoteCommand]
    let cursor: Int
    let l: L
    let pick: (String) -> Void

    var body: some View {
        let cursor = min(cursor, items.count - 1)
        VStack(alignment: .leading, spacing: 6) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(items.enumerated()), id: \.element.name) { i, c in
                            row(c, selected: i == cursor).id(c.name)
                        }
                    }
                }
                .frame(height: min(CGFloat(items.count) * 30 - 2, 208))
                .onChange(of: cursor) { if items.indices.contains(cursor) { proxy.scrollTo(items[cursor].name) } }
            }
            Text("↑↓ " + l.t("выбрать", "select") + "   ↩ " + l.t("вставить", "insert") + "   esc " + l.t("закрыть", "close"))
                .font(.system(size: 11)).foregroundStyle(Ink.faint).padding(.leading, 10)
            Rectangle().fill(Ink.hairline).frame(height: 1)
        }
    }

    private func row(_ c: RemoteCommand, selected: Bool) -> some View {
        Button { pick(c.name) } label: {
            HStack(spacing: 10) {
                Text("/" + c.name).font(.system(size: 12.5, weight: .medium, design: .monospaced)).foregroundStyle(Ink.text).lineLimit(1).layoutPriority(1)
                Text(c.description).font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(1)
                Spacer(minLength: 8)
                if c.source != "builtin" {
                    Text(c.source == "project" ? l.t("проект", "project") : l.t("своя", "user")).font(.system(size: 11)).foregroundStyle(Ink.teal).fixedSize()
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(selected ? Ink.selection : .clear))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(c.description)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}
