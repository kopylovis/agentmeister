import AppKit
import SwiftUI

/// Заметки Claude Code с другого Mac в шапке окна: сколько новых, клик открывает лист.
struct RemoteNotesChip: View {
    @EnvironmentObject var backend: Backend
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var mode = RemoteMacMode.shared

    var body: some View {
        let l = L(backend.state.lang)
        let fresh = session.shownNotes.filter { $0.at > mode.notesSeen }.count
        let label = l.t("Заметки Claude Code с \(session.mac.name)", "Claude Code notes from \(session.mac.name)")
            + (fresh > 0 ? l.t(", новых: \(fresh)", ", new: \(fresh)") : "")
        Chip(background: fresh > 0 ? Ink.claudeBadgeBg : Ink.chip, foreground: fresh > 0 ? Ink.claudeBadge : Ink.text2,
             action: { mode.showNotes = true }) {
            Image(systemName: "lightbulb")
            if fresh > 0 { Text("\(fresh)").monospacedDigit() }
        }
        .fixedSize()
        .help(label)
        .accessibilityLabel(label)
    }
}

/// Лист этих заметок. Заметку можно вписать в запрос ее вкладки, отправляет его человек.
struct RemoteNotesSheet: View {
    @ObservedObject var session: RemoteMacSession
    @ObservedObject private var mode = RemoteMacMode.shared
    let l: L
    @Environment(\.dismiss) private var dismiss
    /// nil: все.
    @State private var tag: String?

    private static let tags = ["Heads up", "You should know"]

    var body: some View {
        let notes = session.shownNotes
        let list = notes.filter { tag == nil || $0.tag == tag }
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                AgentBadge(agent: .claude, size: 28)
                Text(l.t("Заметки с \(session.mac.name)", "Notes from \(session.mac.name)")).font(.system(size: 17, weight: .semibold)).lineLimit(1)
                Spacer()
                Text(l.count(notes.count, "заметка", "заметки", "заметок", "note", "notes"))
                    .font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            HStack(spacing: 6) {
                filter(l.t("Все", "All"), notes.count, nil)
                ForEach(Self.tags, id: \.self) { t in
                    let count = notes.filter { $0.tag == t }.count
                    if count > 0 { filter(t, count, t) }
                }
            }
            if list.isEmpty {
                Text(l.t("Заметок нет", "No notes")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(list, id: \.id) { n in
                            HeadsUpRow(entry: n.entry, fresh: n.at > mode.notesSeen, l: l, action: action(n))
                        }
                    }
                }
                .frame(maxHeight: 440)
                .fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Spacer()
                PillButton(title: l.t("Готово", "Done"), prominent: true) { dismiss() }
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 640)
    }

    private func filter(_ title: String, _ count: Int, _ value: String?) -> some View {
        Button("\(title)  \(count)") { tag = value }
            .buttonStyle(ChipStyle(on: tag == value))
            .accessibilityAddTraits(tag == value ? .isSelected : [])
    }

    private func action(_ n: RemoteNote) -> HeadsUpRow.Action {
        let text = n.entry.offerText
        if let tab = mode.tab(for: n) {
            return .init(title: l.t("Вставить во вкладку", "Insert into its tab"),
                         help: l.t("Вписать заметку в запрос вкладки \"\(tab.title)\", не отправляя", "Add the note to the prompt of \"\(tab.title)\" without sending it")) {
                dismiss()
                mode.select(tab.id)
                mode.insert(text, into: tab.id)
            }
        }
        return .init(title: l.t("Скопировать", "Copy"), help: l.t("Сессия закрыта. Скопировать заметку", "The session is closed. Copy the note")) {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(text, forType: .string)
        }
    }
}
