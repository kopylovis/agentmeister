import SwiftUI

/// Файл рабочей копии, который отличается от HEAD: изменен, добавлен, удален, переименован или еще не в git.
struct GitChange: Hashable, Identifiable {
    let path: String
    /// Две буквы git status --porcelain: "M ", " M", "A ", "??" и так далее.
    let code: String
    var added: Int?
    var removed: Int?
    var id: String { path }

    var untracked: Bool { code == "??" }
    /// Одна буква для списка. Новый файл и файл вне git оба "A".
    var letter: String {
        if untracked { return "A" }
        let c = code.replacingOccurrences(of: " ", with: "")
        return String(c.first ?? "M")
    }
    var color: Color {
        switch letter {
        case "A": return Ink.teal
        case "D": return Ink.red
        default: return Ink.amber
        }
    }
}

/// Изменения рабочей копии через git. Все вызовы синхронные, их зовут вне главного потока.
enum GitChanges {
    struct Snapshot: Equatable {
        let root: String
        let files: [GitChange]
    }

    /// Приложение читает чужой репозиторий вне песочницы, а git сам запускает программы, записанные в его .git/config:
    /// core.fsmonitor, внешний diff, textconv и фильтры. Записать их туда мог агент из песочницы или распакованный
    /// архив, поэтому здесь все это выключено. Внешний diff и textconv выключают флаги в diffArgs, вложенные
    /// репозитории git не обходит (--ignore-submodules): до их настроек эти запреты не доходят.
    private static func git(_ args: [String], in dir: String, filters: [String] = []) -> (Int32, String)? {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/git")
        task.arguments = ["-C", dir] + args
        // список обновляется каждые 5 секунд, и git не должен при этом брать index.lock у агента
        var env = ProcessInfo.processInfo.environment
        env["GIT_OPTIONAL_LOCKS"] = "0"
        // имена файлов буквально: "[id].ts" для git еще и маска, в его дифф попал бы и "i.ts"
        env["GIT_LITERAL_PATHSPECS"] = "1"
        let config = [("core.fsmonitor", "false")] + filters.flatMap { name in
            [("filter.\(name).clean", ""), ("filter.\(name).smudge", ""), ("filter.\(name).process", ""), ("filter.\(name).required", "false")]
        }
        // через окружение, а не -c: в имени фильтра бывает "=", и -c разобрал бы его неверно
        env["GIT_CONFIG_COUNT"] = String(config.count)
        for (i, (key, value)) in config.enumerated() {
            env["GIT_CONFIG_KEY_\(i)"] = key
            env["GIT_CONFIG_VALUE_\(i)"] = value
        }
        task.environment = env
        return Subprocess.run(task, timeout: 30).map { ($0.status, $0.text) }
    }

    private static let diffArgs = ["diff", "--no-ext-diff", "--no-textconv", "--ignore-submodules=dirty"]

    /// Имена фильтров, чьи команды записаны в самом репозитории. Фильтры из настроек пользователя (Git LFS) остаются.
    private static func repoFilters(in root: String) -> [String] {
        guard let (code, out) = git(["config", "--null", "--show-scope", "--get-regexp", "^filter\\..*\\.(clean|smudge|process)$"], in: root),
              code == 0 else { return [] }
        return filterNames(out)
    }

    /// Вывод git config --null --show-scope: область, ключ с новой строкой и значением, и так далее.
    static func filterNames(_ out: String) -> [String] {
        let parts = out.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
        var names: [String] = []
        for i in stride(from: 0, to: parts.count - 1, by: 2) where !["system", "global"].contains(parts[i]) {
            let key = parts[i + 1].split(separator: "\n", maxSplits: 1).first.map(String.init) ?? ""
            guard key.hasPrefix("filter."), let dot = key.lastIndex(of: "."), key.distance(from: key.startIndex, to: dot) > 7 else { continue }
            let name = String(key[key.index(key.startIndex, offsetBy: 7)..<dot])
            if !names.contains(name) { names.append(name) }
        }
        return names
    }

    /// Изменения во всем репозитории, где лежит папка. nil, если папка не в git.
    static func snapshot(at dir: String) -> Snapshot? {
        if Demo.active { return Demo.changes(at: dir) }
        guard let (code, top) = git(["rev-parse", "--show-toplevel"], in: dir), code == 0 else { return nil }
        let root = top.trimmingCharacters(in: .whitespacesAndNewlines)
        let filters = repoFilters(in: root)
        guard let (_, status) = git(["status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignore-submodules=dirty"], in: root,
                                    filters: filters) else { return nil }
        var files: [GitChange] = []
        var entries = status.split(separator: "\0", omittingEmptySubsequences: true).map(String.init)[...]
        while let entry = entries.popFirst(), entry.count > 3 {
            let code = String(entry.prefix(2))
            files.append(GitChange(path: String(entry.dropFirst(3)), code: code))
            // у переименования следом идет старый путь
            if code.contains("R") || code.contains("C") { _ = entries.popFirst() }
        }
        // строки по файлам из git diff --numstat HEAD; в репозитории без коммитов HEAD нет, тогда без чисел
        if let (ok, numstat) = git(diffArgs + ["--numstat", "-z", "HEAD"], in: root, filters: filters), ok == 0 {
            var counts: [String: (Int?, Int?)] = [:]
            var parts = numstat.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)[...]
            while let part = parts.popFirst(), !part.isEmpty {
                let cols = part.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                guard cols.count == 3 else { continue }
                var path = cols[2]
                if path.isEmpty { _ = parts.popFirst(); path = parts.popFirst() ?? "" }
                counts[path] = (Int(cols[0]), Int(cols[1]))
            }
            for i in files.indices { if let c = counts[files[i].path] { files[i].added = c.0; files[i].removed = c.1 } }
        }
        // файлов вне git нет в numstat, у них все строки добавленные
        for i in files.indices where files[i].untracked && files[i].added == nil {
            files[i].added = lineCount((root as NSString).appendingPathComponent(files[i].path))
            files[i].removed = 0
        }
        return Snapshot(root: root, files: files.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending })
    }

    /// Текущая ветка. nil, если HEAD стоит не на ветке.
    static func branch(at root: String) -> String? {
        guard let (code, out) = git(["branch", "--show-current"], in: root), code == 0 else { return nil }
        let name = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }

    /// Состояние файла для кэша диффа: код git, числа строк, размер и дата изменения. Сменилось что-то из
    /// этого, и дифф считается заново.
    static func changeKey(_ change: GitChange, root: String) -> String {
        let attrs = try? FileManager.default.attributesOfItem(atPath: (root as NSString).appendingPathComponent(change.path))
        let size = attrs?[.size] as? Int ?? -1
        let modified = (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return "\(change.code)|\(change.added ?? -1)|\(change.removed ?? -1)|\(size)|\(modified)"
    }

    private static let lineCountLock = NSLock()
    nonisolated(unsafe) private static var lineCounts: [String: (size: Int, modified: Date?, lines: Int?)] = [:]

    /// Строки текстового файла до 2 МБ. Двоичный или большой файл дает nil, как "-" в numstat. Снимок берется
    /// раз в 5 секунд, поэтому файл с теми же размером и датой заново не читается.
    private static func lineCount(_ path: String) -> Int? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? Int else { return nil }
        let modified = attrs[.modificationDate] as? Date
        lineCountLock.lock()
        let cached = lineCounts[path]
        lineCountLock.unlock()
        if let cached, cached.size == size, cached.modified == modified { return cached.lines }
        let lines = countLines(path, size: size)
        lineCountLock.lock()
        lineCounts[path] = (size, modified, lines)
        lineCountLock.unlock()
        return lines
    }

    private static func countLines(_ path: String, size: Int) -> Int? {
        guard size <= 2_000_000, let data = FileManager.default.contents(atPath: path), !data.contains(0) else { return nil }
        guard !data.isEmpty else { return 0 }
        let newlines = data.reduce(0) { $0 + ($1 == 0x0A ? 1 : 0) }
        return data.last == 0x0A ? newlines : newlines + 1
    }

    /// Дифф одного файла против HEAD. Новый файл показывается целиком как добавленный.
    /// context: сколько строк вокруг правок, nil как в git (3).
    static func diff(_ change: GitChange, root: String, context: Int? = nil) -> String {
        if Demo.active { return Demo.diff(change.path) }
        // "\r\n" в Swift один знак: без замены файл с такими переводами строк не делился бы на строки
        return text(change, root: root, context: context).replacingOccurrences(of: "\r\n", with: "\n")
    }

    private static func text(_ change: GitChange, root: String, context: Int?) -> String {
        let look = ["--no-color"] + (context.map { ["-U\($0)"] } ?? [])
        let args = look + (change.untracked ? ["--no-index", "--", "/dev/null", change.path] : ["HEAD", "--", change.path])
        let filters = repoFilters(in: root)
        let out = git(diffArgs + args, in: root, filters: filters)?.1 ?? ""
        if !out.isEmpty || change.untracked { return out }
        // без коммитов HEAD нет, тогда дифф против индекса
        return git(diffArgs + look + ["--cached", "--", change.path], in: root, filters: filters)?.1 ?? ""
    }
}

/// Столбцы "+N" и "−N" у списка изменений: ширина по самому длинному числу, включая итог в заголовке секции,
/// поэтому цифры стоят ровно друг под другом. Нет данных, значит 0.
struct DiffColumns {
    let totalAdded: Int
    let totalRemoved: Int
    private let addedWidth: Int
    private let removedWidth: Int

    init(_ files: [GitChange]) {
        totalAdded = files.reduce(0) { $0 + ($1.added ?? 0) }
        totalRemoved = files.reduce(0) { $0 + ($1.removed ?? 0) }
        addedWidth = String(totalAdded).count
        removedWidth = String(totalRemoved).count
    }

    /// Пара ячеек. Невидимый шаблон из нулей держит ширину, цифры прижаты вправо (у цифр моноширинный кегль).
    func cells(_ added: Int, _ removed: Int) -> some View {
        HStack(spacing: 6) {
            cell("+", added, addedWidth, Ink.teal)
            cell("−", removed, removedWidth, Ink.red)
        }
        .font(.system(size: 11))
        .monospacedDigit()
        .lineLimit(1)
        // длинное имя файла не сжимает столбцы: иначе число переносилось на две строки и уезжало из столбца,
        // укорачиваются имя и папка
        .fixedSize()
        .layoutPriority(2)
    }

    private func cell(_ sign: String, _ n: Int, _ width: Int, _ color: Color) -> some View {
        Text(sign + String(repeating: "0", count: width))
            .hidden()
            .overlay(alignment: .trailing) { Text(sign + String(n)).foregroundStyle(color) }
    }
}

/// Список изменений в инспекторе вкладки: файлы рабочей копии, клик открывает дифф.
struct ChangesList: View {
    let snapshot: GitChanges.Snapshot
    let numbers: DiffColumns
    let l: L
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(alignment: .leading, spacing: 1) {
            if snapshot.files.isEmpty {
                Text(l.t("Рабочая копия чистая", "The working tree is clean")).foregroundStyle(Ink.muted).padding(.horizontal, 4)
            }
            ForEach(snapshot.files.prefix(12)) { file in
                Button {
                    ChangesFocus.shared.show(file.path, in: snapshot.root)
                    openWindow(id: "changes", value: snapshot.root)
                } label: { GitChangeRow(file: file, numbers: numbers) }
                    .buttonStyle(.hover(6))
                    .help(file.path)
            }
            if snapshot.files.count > 12 {
                Text(l.t("и еще \(snapshot.files.count - 12)", "and \(snapshot.files.count - 12) more")).foregroundStyle(Ink.faint).padding(.horizontal, 4)
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, -4)
    }
}

/// Файл в списке изменений: буква, имя с папкой и столбцы строк.
struct GitChangeRow: View {
    let file: GitChange
    let numbers: DiffColumns
    /// Дифф файла отмечен просмотренным.
    var seen = false

    var body: some View {
        let name = (file.path as NSString).lastPathComponent
        let dir = (file.path as NSString).deletingLastPathComponent
        return HStack(spacing: 6) {
            Text(file.letter)
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .foregroundStyle(file.color)
                .frame(width: 12)
            Text(name).foregroundStyle(Ink.text).lineLimit(1).layoutPriority(1)
            if !dir.isEmpty {
                Text(dir).foregroundStyle(Ink.faint).lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 4)
            if seen {
                Image(systemName: "checkmark").font(.system(size: 10, weight: .semibold)).foregroundStyle(Ink.teal)
            } else {
                numbers.cells(file.added ?? 0, file.removed ?? 0)
            }
        }
        .font(.system(size: 12))
        .opacity(seen ? 0.6 : 1)
        .padding(.horizontal, 4)
        .padding(.vertical, 3)
        .contentShape(Rectangle())
    }
}
