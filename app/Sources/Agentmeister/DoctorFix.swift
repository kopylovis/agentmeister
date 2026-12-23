import Foundation

/// Что делает "Исправить" в диагностике. Команды без вопросов идут в фоне прямо в строке. Крышке пароль нужен от
/// системного окна macOS (lid setup --gui), скиллы и proxy исправляются в своем разделе, исполнитель host-run
/// запускается в фоне, как в разделе Proxy.
enum DoctorFix: Equatable {
    case run([String])
    case proxy
    case runner
    case skills

    /// Nil: чинить нечем, кнопки нет.
    init?(_ row: DoctorData.Row) {
        switch row.check {
        case "hostrun": self = .runner
        case "skills": self = .skills
        default:
            guard let args = row.fix else {
                guard let guess = Self.guess(row) else { return nil }
                self = guess
                return
            }
            guard !args.isEmpty else { return nil }
            self = .run(args)
        }
    }

    /// CLI старше поля fix: команду видно только в совете самой строки. Совета нет, нет и кнопки.
    private static func guess(_ row: DoctorData.Row) -> DoctorFix? {
        switch row.check {
        case "codex", "agy", "ori":
            return row.text.contains("--harness \(row.check) setup") ? .run(["--harness", row.check, "setup"]) : nil
        case "proxy": return .proxy
        case "shield": return .run(["proxy", "shield", "on", "--gui"])
        case "lid": return .run(row.text.contains("lid release") ? ["lid", "release"] : ["lid", "setup", "--gui"])
        case "modes", "install": return nil
        default: return row.text.contains("agentmeister setup") ? .run(["setup"]) : nil
        }
    }

    /// Правит ли команда файл самого человека (.zshrc). Без вопроса, где видна вся строка, ее не запускаем.
    private var editsShellFile: Bool {
        if case .run(let args) = self { return args.starts(with: ["setup", "--path"]) }
        return false
    }

    /// Вопрос перед командой или nil, если спрашивать не о чем. Строка, которая попадет в файл, есть в тексте проверки.
    func question(_ row: DoctorData.Row, _ l: L) -> Question? {
        guard editsShellFile else { return nil }
        return Question(title: l.t("Дописать строку в настройки терминала?", "Add a line to your terminal settings?"),
                        text: row.text.prefix(1).uppercased() + row.text.dropFirst(),
                        button: l.t("Дописать", "Add"))
    }

    /// Проверка, которая предлагает дописать PATH: новое окно терминала не находит agentmeister.
    static func missingCommand(_ rows: [DoctorData.Row]) -> (row: DoctorData.Row, args: [String])? {
        for row in rows {
            if let fix = DoctorFix(row), fix.editsShellFile, case .run(let args) = fix { return (row, args) }
        }
        return nil
    }

    /// Подсказка кнопки: что запустится.
    var help: String {
        switch self {
        case .run(let args): return "agentmeister " + args.joined(separator: " ")
        case .proxy: return "Proxy"
        case .skills: return "agentmeister skills"
        case .runner: return "agentmeister host-run serve"
        }
    }
}
