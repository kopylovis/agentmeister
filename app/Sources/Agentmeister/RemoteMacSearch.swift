import SwiftUI

/// Поиск по перепискам другого Mac: слева найденные сессии, справа конец выбранной. Ее можно продолжить или перейти к вкладке.
struct RemoteSearchSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var session: RemoteMacSession
    let l: L
    @State private var query: String
    @State private var searching = false
    @State private var results: RemoteSearchResults?
    /// Запрос, на который пришли results: по нему подсвечиваются слова.
    @State private var answered = ""
    @State private var picked: String?
    @State private var transcript: RemoteTranscript?
    @State private var routes: RemoteRoutes?
    @State private var via: String?
    @State private var busy = false
    @State private var error: String?
    @FocusState private var focused: Bool

    init(session: RemoteMacSession, query: String, l: L) {
        self.session = session
        self.l = l
        _query = State(initialValue: query)
    }

    private var text: String { String(query.trimmingCharacters(in: .whitespacesAndNewlines).prefix(RemoteSearchResults.maxQuery)) }
    private var online: Bool { session.connection == .online }
    private var chosen: RemoteFound? { results?.items.first { $0.id == picked } }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass").font(.system(size: 17)).foregroundStyle(Ink.muted)
                TextField(l.t("Найти в переписках на \(session.mac.name)", "Search conversations on \(session.mac.name)"), text: $query)
                    .textFieldStyle(.plain).font(.system(size: 16)).focused($focused)
                if searching { ProgressView().controlSize(.small) }
            }
            .frame(height: 28)
            Rectangle().fill(Ink.hairline).frame(height: 1)
            HStack(alignment: .top, spacing: 14) {
                list.frame(width: 360)
                conversation.frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(RoundedRectangle(cornerRadius: 14).fill(Ink.card))
            }
            .frame(height: 440)
            if let error { Text(error).font(.system(size: 12)).foregroundStyle(Ink.red) }
            footer
        }
        .padding(22)
        .frame(width: 920)
        .onAppear { focused = true }
        .task {
            guard let found = try? await session.projects() else { return }
            routes = found.routes
            resetRoute()
        }
        .task(id: [text, online ? "online" : ""]) { await search() }
        .task(id: [picked ?? "", online ? "online" : ""]) { await read() }
        .onChange(of: picked) { resetRoute() }
    }

    // MARK: слева

    @ViewBuilder private var list: some View {
        if let results, !results.items.isEmpty {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    if !results.exact {
                        Text(l.t("Точного совпадения нет, вот похожее", "No exact match, here is what's close"))
                            .font(.system(size: 12)).foregroundStyle(Ink.muted).padding(.horizontal, 10).padding(.bottom, 4)
                    }
                    ForEach(results.items) { row($0) }
                }
            }
        } else {
            Text(text.count < 2 ? l.t("Ищет во всех сессиях Claude Code и Codex того Mac", "Searches every Claude Code and Codex session on that Mac")
                 : results == nil ? "" : l.t("Ничего не нашлось", "Nothing found"))
                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func row(_ r: RemoteFound) -> some View {
        Button { picked = r.id } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    AgentBadge(agent: LaunchSpec.Agent(rawValue: r.agent), size: 16)
                    Text(r.title.isEmpty ? l.untitled : r.title).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                }
                if let hit = r.hits.first {
                    Text(highlight(hit.text, query: answered)).font(.system(size: 12)).foregroundStyle(Ink.muted).lineLimit(2)
                }
                HStack(spacing: 0) {
                    Text([r.folder, r.at > 0 ? l.agoLong(Double(r.at)) : nil].compactMap { $0 }.joined(separator: " · ")).foregroundStyle(Ink.faint)
                    if r.tab != nil || r.elsewhere {
                        Text(" · " + (r.tab != nil ? l.t("открыта", "open") : l.t("открыта в другом окне", "open in another window"))).foregroundStyle(Ink.teal)
                    }
                }
                .font(.system(size: 11)).lineLimit(1)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            // светлый ползунок HoverFill на белом листе не виден
            .background(RoundedRectangle(cornerRadius: 10).fill(picked == r.id ? Ink.chip : .clear))
            .modifier(HoverFill(selected: false, radius: 10))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(picked == r.id ? .isSelected : [])
    }

    // MARK: справа

    @ViewBuilder private var conversation: some View {
        if let transcript {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if transcript.total > transcript.messages.count {
                        Text(l.t("Последние \(transcript.messages.count) из \(transcript.total) сообщений", "Last \(transcript.messages.count) of \(transcript.total) messages"))
                            .font(.system(size: 11)).foregroundStyle(Ink.faint)
                    }
                    ForEach(transcript.messages, id: \.n) { m in
                        MessageView(message: .init(at: m.n, role: m.role, time: m.at.map(Double.init), text: m.text), l: l)
                    }
                }
                .padding(16)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .defaultScrollAnchor(.bottom, for: .initialOffset)
        } else if picked != nil, error == nil, online {
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            Color.clear
        }
    }

    // MARK: внизу

    private var footer: some View {
        HStack(spacing: 8) {
            if let chosen, chosen.tab == nil {
                if !session.hello.canManage {
                    Text(RemoteMacText.limited(l)).font(.system(size: 12)).foregroundStyle(Ink.muted)
                } else if chosen.elsewhere || chosen.project == nil || routes == nil {
                    Text(chosen.elsewhere ? l.t("Открыта на том Mac в другом окне, отсюда ее не продолжить", "Open in another window on that Mac, it can't be resumed from here")
                         : chosen.project == nil ? l.t("Проекта этой сессии нет в списке того Mac", "This session's project isn't in that Mac's list")
                         : l.t("На том Mac не настроен proxy", "The proxy isn't set up on that Mac"))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                } else if let routes, !routes.subs.isEmpty {
                    SegmentedCapsule(selection: $via, options: [(String?.some(""), l.t("Каскад", "Cascade") + (routes.cascadeExit.map { " " + $0 } ?? ""), Ink.teal)]
                        + routes.subs.map { (String?.some($0.name), $0.name + ($0.exit.map { " " + $0 } ?? ""), Ink.teal) }, compact: true)
                        .fixedSize()
                }
            }
            Spacer()
            PillButton(title: l.t("Закрыть", "Close")) { dismiss() }.keyboardShortcut(.cancelAction)
            PillButton(title: chosen?.tab != nil ? l.t("К вкладке  ⌘↩", "Go to tab  ⌘↩") : l.t("Продолжить  ⌘↩", "Resume  ⌘↩"), prominent: true, busy: busy, action: open)
                .keyboardShortcut(.return, modifiers: .command).disabled(!ready)
        }
    }

    private var ready: Bool {
        guard let chosen, online, !busy else { return false }
        return chosen.tab != nil || (session.hello.canManage && !chosen.elsewhere && chosen.project != nil && routes != nil && via != nil)
    }

    private func resetRoute() { via = routes.flatMap { RemoteNewSessionSheet.initialRoute($0, agent: chosen?.agent ?? "claude") } }

    private func fail(_ e: Error) {
        if Task.isCancelled { return }
        if case RemoteMacError.refused(let code) = e { error = RemoteMacText.refusal(code, l) } else { error = RemoteMacText.refusal("link", l) }
    }

    private func search() async {
        let wanted = text
        guard wanted.count >= 2 else {
            results = nil
            picked = nil
            searching = false
            return
        }
        // связь пропала посреди поиска: его уже не ждем, после возвращения он начнется заново
        guard online, wanted != answered || results == nil else {
            searching = false
            return
        }
        // поиск на том Mac идет секунду и больше: ждем, пока допишут
        if !Demo.active { try? await Task.sleep(for: .milliseconds(350)) }
        guard !Task.isCancelled else { return }
        searching = true
        error = nil
        do {
            let found = try await session.search(wanted)
            guard !Task.isCancelled else { return }
            results = found
            answered = wanted
            if !found.items.contains(where: { $0.id == picked }) { picked = found.items.first?.id }
        } catch {
            fail(error)
        }
        if !Task.isCancelled { searching = false }
    }

    private func read() async {
        transcript = nil
        guard online, let id = picked else { return }
        error = nil
        do {
            let found = try await session.read(id)
            if !Task.isCancelled { transcript = found }
        } catch {
            fail(error)
        }
    }

    private func open() {
        guard ready, let chosen else { return }
        if let tab = chosen.tab {
            RemoteMacMode.shared.select(tab)
            dismiss()
            return
        }
        guard let project = chosen.project else { return }
        busy = true
        error = nil
        Task {
            defer { busy = false }
            do {
                let tab = try await session.resume(project: project, session: RemoteSession(id: chosen.id, title: chosen.title, agent: chosen.agent, at: chosen.at), route: via.map(RemoteRoute.proxy) ?? .standard)
                RemoteMacMode.shared.opened(tab)
                dismiss()
            } catch {
                fail(error)
            }
        }
    }
}
