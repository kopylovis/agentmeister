import Foundation

struct CodexInteraction {
    static let keys = ["shift-left": "\u{1b}[1;2D", "shift-right": "\u{1b}[1;2C", "ctrl-]": "\u{1d}"]
    let choice: RemoteChoice
    var expanded = true
    var acceptsText: Bool { choice.acceptsText }

    static func read(_ lines: [String]) -> Self? {
        let tail = Array(lines.reversed().lazy.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.prefix(64).reversed())
        let footer = tail.suffix(3).joined(separator: " ")
        let queue = tail.lastIndex { $0.hasSuffix("Queued follow-up inputs") }
        if let queue, tail.count - queue <= 12,
           let hint = tail[(queue + 1)...].firstIndex(where: { $0.contains("⇧←") && $0.contains("to answer") }),
           hint > queue + 1, tail[hint - 1].hasPrefix("?") {
            return Self(choice: RemoteChoice(kind: "codex", title: "Codex", question: tail[hint - 1],
                                             options: [.init(key: "shift-left", label: "Answer ⇧←")]), expanded: false)
        }

        let answering = queue != nil && footer.contains("⇧→") && footer.contains("main prompt")
        let trust = tail.lastIndex { $0 == "Folder access" }
        guard answering || footer.range(of: #"\besc\b"#, options: [.regularExpression, .caseInsensitive]) != nil else { return nil }
        let start = answering ? (queue ?? -1) + 1 : max(0, tail.count - 32)
        var options: [RemoteCard.Option] = []
        var first = tail.count
        var selected: String?
        for i in start..<tail.count {
            let marked = tail[i].hasPrefix("›")
            let item = tail[i].dropFirst(marked ? 1 : 0).drop(while: \.isWhitespace)
            guard let digit = item.first, "123456789".contains(digit), item.dropFirst().hasPrefix(". ") else { continue }
            if digit == "1" { first = i; options = []; selected = nil }
            guard String(digit) == String(options.count + 1) else { continue }
            let label = String(item.dropFirst(3).prefix(180))
            options.append(.init(key: String(digit), label: label))
            if marked { selected = label }
        }
        if !answering {
            guard selected != nil, options.count >= 2,
                  !tail[first...].contains(where: { $0.hasPrefix("›") && $0.range(of: #"^›\s*\d\. "#, options: .regularExpression) == nil })
            else { return nil }
            let folder = trust.flatMap { $0 < first && tail[$0..<first].contains(where: { $0.contains("Trust this folder?") }) ? $0 : nil }
            let question = folder.map { "Trust this folder? " + tail[$0 + 1] } ?? (first > 0 ? tail[first - 1] : "Codex")
            return Self(choice: RemoteChoice(kind: "codex", title: "Codex", question: String(question.prefix(320)),
                                             options: options, detail: tail[(folder ?? start)...].joined(separator: "\n")))
        }

        let placeholder = tail[start...].firstIndex(of: "Type your answer")
        let free = selected == "Other" || (options.isEmpty && placeholder != nil)
        let end = min(first, placeholder ?? tail.count - 1)
        let question = end > start ? tail[start..<end].joined(separator: " ") : "Codex"
        if footer.contains("next question") { options.append(.init(key: "shift-left", label: "Next ⇧←")) }
        options.append(.init(key: "shift-right", label: "Main prompt ⇧→"))
        if footer.contains("skip") { options.append(.init(key: "ctrl-]", label: "Skip")) }
        return Self(choice: RemoteChoice(kind: "codex", title: free ? "Codex · Type your answer" : "Codex",
                                         question: String(question.prefix(320)), options: options,
                                         detail: tail[start...].joined(separator: "\n"), acceptsText: free))
    }
}

extension RemoteChoice {
    func shiftArrow(_ code: UInt16) -> String? {
        let key = code == 123 ? "shift-left" : "shift-right"
        return kind == "codex" && options.contains { $0.key == key } ? key : nil
    }
}
