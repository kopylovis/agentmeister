import CryptoKit
import Foundation

/// Запрос разрешения Claude Code для телефона (libexec/agentmeister/lib/remote_approve.py). Хук кладет его файлом,
/// приложение показывает телефону и пишет ответ. Ответ несет хеш показанного: хук сверяет его со своим, так что
/// переписанный агентом файл запроса ответа не получит.
struct RemoteApproval: Equatable {
    var rid: String
    var sid: String
    var tool: String
    var text: String
    var note: String
    var cut: Bool
    var warning: String
    var project: String
    var title: String
    var agent: String
    var at: Double
    /// Вкладка этой сессии, если она открыта в приложении.
    var tab: String?
    /// Правила, которые можно записать вместе с "да". Только для окна Mac: на телефон (json) они не идут.
    var offer: Offer?

    /// Что предложил записать сам Claude Code (libexec/agentmeister/lib/allow_rules.py). Правила готовыми строками, как в
    /// settings.json: их показывают целиком и ими же подписывают ответ.
    struct Offer: Equatable {
        enum Destination: String { case session, project = "localSettings" }
        var rules: [String]
        var destinations: [Destination]

        /// Непонятное предложение отбрасывается, а запрос остается с простыми "да" и "нет". Пределы те же, что в
        /// allow_rules.RULES_MAX и RULE_MAX.
        static func parse(_ raw: Any?) -> Offer? {
            guard let o = raw as? [String: Any], let rules = o["rules"] as? [String], (1...5).contains(rules.count),
                  rules.allSatisfy({ !$0.isEmpty && $0.utf8.count <= 300 && $0.unicodeScalars.allSatisfy(visible) }),
                  let places = o["destinations"] as? [String] else { return nil }
            let destinations = [Destination.session, .project].filter { places.contains($0.rawValue) }
            return destinations.isEmpty ? nil : Offer(rules: rules, destinations: destinations)
        }

        /// Невидимые знаки, переносы и смена направления письма показали бы не то правило.
        private static func visible(_ c: Unicode.Scalar) -> Bool {
            switch c.properties.generalCategory {
            case .control, .format, .surrogate, .privateUse, .unassigned, .lineSeparator, .paragraphSeparator: false
            case .spaceSeparator: c == " "
            default: true
            }
        }
    }

    var hash: String { Self.digest(rid: rid, sid: sid, tool: tool, text: text, note: note, warning: warning, project: project) }
    /// Хеш v2: еще cut, title и agent. Хук новее сверяет его (hash2), хук старее берет hash.
    var hash2: String {
        Self.digest2(rid: rid, sid: sid, tool: tool, text: text, note: note, warning: warning, project: project,
                     cut: cut, title: title, agent: agent)
    }

    /// Тот же счет, что remote_approve.digest.
    static func digest(rid: String, sid: String, tool: String, text: String, note: String, warning: String, project: String) -> String {
        let joined = ["agentmeister-approval/1", rid, sid, tool, text, note, warning, project].joined(separator: "\0")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Тот же счет, что remote_approve.digest2.
    static func digest2(rid: String, sid: String, tool: String, text: String, note: String, warning: String, project: String,
                        cut: Bool, title: String, agent: String) -> String {
        let joined = ["agentmeister-approval/2", rid, sid, tool, text, note, warning, project, cut ? "1" : "0", title, agent]
            .joined(separator: "\0")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Хеш v3, ответ "да, и больше не спрашивать": к показанному добавлены место и правила. Тот же счет, что
    /// remote_approve.digest3.
    func hash3(_ offer: Offer, _ destination: Offer.Destination) -> String {
        let joined = (["agentmeister-approval/3", rid, sid, tool, text, note, warning, project, cut ? "1" : "0", title, agent,
                       destination.rawValue] + offer.rules).joined(separator: "\0")
        return SHA256.hash(data: Data(joined.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static let hostRunTool = "host-run"

    /// permission, question (AskUserQuestion: text это JSON вопросов) или plan (ExitPlanMode: text это план).
    var kind: String { tool == "AskUserQuestion" ? "question" : tool == "ExitPlanMode" ? "plan" : "permission" }

    var json: [String: Any] {
        var out: [String: Any] = ["rid": rid, "kind": kind, "tool": tool, "text": text, "note": note, "cut": cut,
                                  "warning": warning, "project": project, "title": title, "agent": agent, "at": at]
        if kind == "question" { out["questions"] = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) ?? [] }
        if let tab { out["tab"] = tab }
        return out
    }

    /// Файл запроса, если он похож на настоящий: имя совпадает с rid, поля строками и не длиннее разумного.
    /// hostRun: запрос исполнителя host-run на новую команду (libexec/agentmeister/lib/host_run.py, phone_request):
    /// без сессии и только с tool host-run. Из папки хуков такой tool не принимается.
    static func parse(_ data: Data, name rid: String, hostRun: Bool = false) -> RemoteApproval? {
        guard rid.range(of: "^[0-9a-f]{16}$", options: .regularExpression) != nil,
              let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any], o["rid"] as? String == rid,
              let sid = o["sid"] as? String,
              let tool = o["tool"] as? String, let text = o["text"] as? String, let at = (o["at"] as? NSNumber)?.doubleValue
        else { return nil }
        if hostRun {
            guard sid.isEmpty, tool == hostRunTool else { return nil }
        } else {
            guard sid.range(of: "^[0-9a-fA-F-]{36}$", options: .regularExpression) != nil, tool != hostRunTool else { return nil }
        }
        func s(_ key: String, _ limit: Int) -> String? {
            let v = o[key] as? String ?? ""
            return v.utf8.count <= limit ? v : nil
        }
        guard tool.utf8.count <= 100, text.utf8.count <= 16_000, let note = s("note", 2000), let warning = s("warning", 1000),
              let project = s("project", 200), let title = s("title", 300), let agent = s("agent", 100) else { return nil }
        var a = RemoteApproval(rid: rid, sid: sid, tool: tool, text: text, note: note, cut: o["cut"] as? Bool ?? false,
                               warning: warning, project: project, title: title, agent: agent, at: at)
        // хук и сам не прикладывает правило к такому запросу, но файл мог переписать агент
        if !hostRun, a.kind == "permission", !a.cut, warning.isEmpty { a.offer = Offer.parse(o["offer"]) }
        return a
    }
}

/// Откуда мост берет запросы разрешения и куда пишет ответы. В приложении это папки (RemoteApprovals),
/// в тестах подделка.
@MainActor
protocol RemoteApprovalSource: AnyObject {
    func remoteApprovals() -> [RemoteApproval]
    /// false: такого запроса уже нет (ответили на Mac, в Telegram или время вышло). answers: ответы на вопросы
    /// (вопрос → подпись варианта или свой текст), message: пояснение к отказу от плана.
    func remoteAnswer(_ rid: String, allow: Bool, answers: [String: String]?, message: String?) -> Bool
}

@MainActor
final class RemoteApprovals: RemoteApprovalSource {
    /// Хук ждет ответа 9,5 минуты (telegram_approve.WAIT), старше этого запрос никто не ждет.
    static let lifetime: TimeInterval = 600
    /// Сколько запросов держится сразу. Папку requests агент в песочнице может забить файлами: дальше этого
    /// новые не читаются, пока старые не уйдут. Запросы host-run (их сессии не пишут) читаются первыми.
    static let maxPending = 64
    var requestsDir = (AppDirs.cache as NSString).appendingPathComponent("remote/requests")
    /// Запросы host-run на новую команду: их кладет исполнитель вне песочницы, сессии эта папка закрыта на запись.
    var hostRunDir = (AppDirs.state as NSString).appendingPathComponent("host-run/phone")
    var answersDir = (AppDirs.config as NSString).appendingPathComponent("remote-answers")
    var now: () -> Date = Date.init
    /// id сессии → id вкладки.
    var tabFor: (String) -> String? = { sid in
        Workspace.main?.tabs.first { $0.sessionId?.lowercased() == sid.lowercased() }.map(\.id.uuidString)
    }
    var hiddenTabs: () -> Set<String> = { RemoteBridge.shared.hiddenTabs }

    /// Запросы такими, какими их впервые прочли: что показано телефону, то и подписано хешем.
    private var pinned: [String: RemoteApproval] = [:]
    private var order: [String] = []
    private var lastState: (on: Bool, phones: Int, push: Int, at: Date)?

    func remoteApprovals() -> [RemoteApproval] {
        // сцена waiting-rule: Claude Code предложил правило, waiting-list: у вкладки Codex простой запрос разрешения
        if Demo.active, Demo.scene.hasPrefix("waiting-rule"), let tab = Workspace.main?.tabs.first(where: { $0.status == "waiting" }) {
            let long = Demo.scene == "waiting-rule-narrow"
            return [RemoteApproval(rid: "demo", sid: "demo", tool: "Bash",
                                   text: "npm run test -- theme --coverage" + (long ? " && npm run build:storybook -- --output-dir /tmp/atlas-storybook" : ""),
                                   note: "", cut: false, warning: "", project: tab.spec.projectName, title: tab.title, agent: "", at: 0,
                                   tab: tab.id.uuidString,
                                   offer: .init(rules: ["Bash(npm run test *)"] + (long ? ["Bash(npm run build:storybook -- --output-dir /tmp/atlas-storybook)"] : []),
                                                destinations: [.session, .project]))]
        }
        if Demo.active, Demo.scene == "waiting-list", let tab = Workspace.main?.tabs.first(where: { $0.spec.agent == .codex }) {
            return [RemoteApproval(rid: "demo", sid: "demo", tool: "Bash", text: "xcodebuild test -scheme Orbit -only-testing:OrbitSnapshotTests", note: "",
                                   cut: false, warning: "", project: tab.spec.projectName, title: tab.title, agent: "codex", at: 0, tab: tab.id.uuidString)]
        }
        let hidden = hiddenTabs()
        return order.compactMap { pinned[$0] }.filter { $0.tab.map { !hidden.contains($0) } ?? true }
    }

    /// Новые и исчезнувшие запросы с прошлого раза.
    func scan() -> (added: [RemoteApproval], gone: [String]) {
        let fm = FileManager.default
        let t = now().timeIntervalSince1970
        var found: [String: (dir: String, hostRun: Bool)] = [:]
        for (dir, hostRun) in [(requestsDir, false), (hostRunDir, true)] {
            for file in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where file.hasSuffix(".json") {
                found[String(file.dropLast(5))] = (dir, hostRun)
            }
        }
        let names = Set(found.keys)
        var added: [RemoteApproval] = []
        let fresh = names.filter { pinned[$0] == nil }.sorted { a, b in
            let ha = found[a]?.hostRun == true, hb = found[b]?.hostRun == true
            return ha != hb ? ha : a < b
        }
        for rid in fresh {
            guard pinned.count < Self.maxPending else { break }
            guard let source = found[rid] else { continue }
            let path = (source.dir as NSString).appendingPathComponent(rid + ".json")
            guard let attrs = try? fm.attributesOfItem(atPath: path), (attrs[.size] as? Int ?? 0) <= 64_000,
                  let data = fm.contents(atPath: path), var a = RemoteApproval.parse(data, name: rid, hostRun: source.hostRun),
                  abs(t - a.at) < Self.lifetime else { continue }
            a.tab = a.sid.isEmpty ? nil : tabFor(a.sid)
            pinned[rid] = a
            order.append(rid)
            added.append(a)
        }
        var gone: [String] = []
        for rid in order where !names.contains(rid) || t - (pinned[rid]?.at ?? 0) >= Self.lifetime {
            gone.append(rid)
            pinned[rid] = nil
            // хук в песочнице свой ответ стереть не может: убирает приложение
            try? fm.removeItem(atPath: (answersDir as NSString).appendingPathComponent(rid + ".json"))
        }
        order.removeAll { gone.contains($0) }
        let hidden = hiddenTabs()
        return (added.filter { $0.tab.map { !hidden.contains($0) } ?? true }, gone)
    }

    func remoteAnswer(_ rid: String, allow: Bool, answers: [String: String]? = nil, message: String? = nil) -> Bool {
        guard let a = pinned[rid] else { return false }
        return record(a, allow: allow, answers: answers, message: message)
    }

    /// "Да, и больше не спрашивать" из окна Mac. Правило записывает сам Claude Code, хук отдает ему то, что предложил он же.
    func allow(_ rid: String, adding destination: RemoteApproval.Offer.Destination) -> Bool {
        guard let a = pinned[rid], let offer = a.offer, offer.destinations.contains(destination) else { return false }
        return record(a, allow: true, hash3: a.hash3(offer, destination))
    }

    private func record(_ a: RemoteApproval, allow: Bool, answers: [String: String]? = nil, message: String? = nil, hash3: String? = nil) -> Bool {
        var obj: [String: Any] = ["decision": allow ? "allow" : "deny", "hash": a.hash, "hash2": a.hash2]
        if let hash3 { obj["hash3"] = hash3 }
        if let answers, a.kind == "question" { obj["answers"] = answers.mapValues { String($0.prefix(2000)) } }
        if let message, !message.isEmpty { obj["message"] = String(message.prefix(2000)) }
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return false }
        return write(data, name: a.rid + ".json")
    }

    /// Хук спрашивает телефон, только если мост включен и телефон есть. Переписывается раз в 10 секунд: старый файл
    /// значит, что приложение не запущено.
    /// push: сколько телефонов получают push приложения. Пока он больше нуля, Tossling о тех же событиях молчит.
    func writeState(on: Bool, phones: Int, push: Int = 0) {
        let t = now()
        if let s = lastState, s.on == on, s.phones == phones, s.push == push, t.timeIntervalSince(s.at) < 10 { return }
        let obj: [String: Any] = ["on": on, "phones": phones, "push": push, "at": t.timeIntervalSince1970]
        guard let data = try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys]) else { return }
        if write(data, name: "state.json") { lastState = (on, phones, push, t) }
    }

    private func write(_ data: Data, name: String) -> Bool {
        let fm = FileManager.default
        do {
            try fm.createDirectory(atPath: answersDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            let path = (answersDir as NSString).appendingPathComponent(name)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            return true
        } catch {
            return false
        }
    }
}
