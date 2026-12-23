import Foundation

/// Замечание к строкам диффа в окне "Изменения". Номера строк уезжают, пока агент правит файл, поэтому замечание
/// помнит сам кусок кода и строки вокруг него и находит себя в новом диффе по ним (DiffNotes.place).
struct DiffNote: Codable, Equatable, Identifiable {
    var id = UUID()
    var file: String
    /// Первая строка куска в новом и в старом файле. Нового номера нет у куска из одних удаленных строк.
    var new: Int?
    var old: Int?
    /// Строки куска со знаком впереди: "+", "-" или пробел.
    var code: [String]
    /// До трех строк до и после куска: по ним отличаются одинаковые куски вроде "}".
    var before: [String] = []
    var after: [String] = []
    var text: String
    /// Уже вставлено в строку ввода агента. После правки замечание снова ждет отправки.
    var sent = false
    var created = Date().timeIntervalSince1970
    /// Замечание написал не человек, а агент, который проверял изменения: claude или codex. Необязательные поля: в файле,
    /// записанном прежней версией, их нет.
    var review: String?
    /// Проверяющий назвал строку, которой в диффе нет: она рядом с правкой, а не в ней.
    var outside: Bool?

    var reviewer: LaunchSpec.Agent? { review.flatMap(LaunchSpec.Agent.init) }
    /// Без строк: ко всему файлу.
    var wholeFile: Bool { code.isEmpty && new == nil && old == nil }
}

/// Строки диффа под замечаниями: какие выбраны, где замечание сейчас и что уйдет агенту.
enum DiffNotes {
    /// Больше строк одним замечанием не взять: кусок целиком уходит в строку ввода.
    static let maxRows = 200
    /// У минифицированного файла одна строка весит мегабайты.
    private static let maxLine = 1000

    static func row(_ line: DiffLine) -> String? {
        let sign: String
        switch line.kind {
        case .add: sign = "+"
        case .del: sign = "-"
        case .context: sign = " "
        case .hunk, .note: return nil
        }
        return sign + line.text.prefix(maxLine)
    }

    /// Строки от той, где нажали, до той, где отпустили. Дальше своего ханка выделение не идет: между ханками строки
    /// пропущены, и кусок вышел бы рваным.
    static func range(from start: Int, to end: Int, in lines: [DiffLine]) -> ClosedRange<Int>? {
        guard lines.indices.contains(start), row(lines[start]) != nil else { return nil }
        let step = end < start ? -1 : 1
        var last = start, next = start + step
        while lines.indices.contains(next), step > 0 ? next <= end : next >= end, lines[next].kind != .hunk,
              abs(next - start) < maxRows {
            if row(lines[next]) != nil { last = next }
            next += step
        }
        return min(start, last)...max(start, last)
    }

    static func note(_ range: ClosedRange<Int>, in lines: [DiffLine], file: String, text: String = "") -> DiffNote {
        let picked = lines[range].filter { row($0) != nil }
        func around(_ indices: some Sequence<Int>) -> [String] {
            var out: [String] = []
            for i in indices {
                guard out.count < 3, lines[i].kind != .hunk else { break }
                if let row = row(lines[i]) { out.append(row) }
            }
            return out
        }
        return DiffNote(file: file, new: picked.lazy.compactMap(\.new).first, old: picked.lazy.compactMap(\.old).first,
                        code: picked.compactMap(row),
                        before: around((0..<range.lowerBound).reversed()).reversed(),
                        after: around((range.upperBound + 1)..<max(lines.count, range.upperBound + 1)), text: text)
    }

    /// Где кусок замечания в нынешнем диффе. Одинаковых кусков бывает несколько: берем тот, вокруг которого больше
    /// прежних строк, а из равных ближайший к прежнему номеру. Знак сверяем первым: закоммиченная строка из "+"
    /// становится обычной, и тогда хватает совпадения самого текста. nil: этих строк в диффе больше нет.
    static func place(_ note: DiffNote, in lines: [DiffLine]) -> ClosedRange<Int>? {
        guard !note.code.isEmpty else { return nil }
        let rows: [(at: Int, text: String)] = lines.indices.compactMap { i in
            lines[i].kind == .hunk ? (i, "") : row(lines[i]).map { (i, $0) }
        }
        if let found = find(note, note.code, in: rows, lines: lines, signed: true) { return found }
        // у куска с удаленными строками остаются новые: старых после коммита в диффе нет
        let fresh = note.code.filter { !$0.hasPrefix("-") }
        guard !fresh.isEmpty else { return nil }
        return find(note, fresh, in: rows.filter { !$0.text.hasPrefix("-") }, lines: lines, signed: false)
    }

    private static func find(_ note: DiffNote, _ code: [String], in rows: [(at: Int, text: String)], lines: [DiffLine],
                             signed: Bool) -> ClosedRange<Int>? {
        guard rows.count >= code.count else { return nil }
        // пустая строка в rows стоит на месте ханка, у строк диффа первым идет знак
        func same(_ row: String, _ wanted: String) -> Bool {
            !row.isEmpty && (signed ? row == wanted : row.dropFirst() == wanted.dropFirst())
        }
        func matching(_ wanted: [String], from start: Int, step: Int) -> Int {
            var count = 0, i = start
            for text in wanted {
                guard rows.indices.contains(i), !rows[i].text.isEmpty else { break }
                if rows[i].text.dropFirst() == text.dropFirst() { count += 1 }
                i += step
            }
            return count
        }
        var best: (score: Int, distance: Int, range: ClosedRange<Int>)?
        for start in 0...(rows.count - code.count) where same(rows[start].text, code[0]) {
            guard code.indices.allSatisfy({ same(rows[start + $0].text, code[$0]) }) else { continue }
            let score = matching(note.before.reversed(), from: start - 1, step: -1) + matching(note.after, from: start + code.count, step: 1)
            let line = lines[rows[start].at]
            let distance = zip([line.new, line.old], [note.new, note.old]).compactMap { a, b in a.flatMap { a in b.map { abs(a - $0) } } }.min() ?? .max
            if let best, (best.score, -best.distance) >= (score, -distance) { continue }
            best = (score, distance, rows[start].at...rows[start + code.count - 1].at)
        }
        return best?.range
    }

    /// То же замечание с номерами и куском из нынешнего диффа. Строк больше нет: каким было.
    static func current(_ note: DiffNote, in lines: [DiffLine]?) -> DiffNote {
        guard let lines, let range = place(note, in: lines) else { return note }
        return moved(note, to: range, in: lines)
    }

    static func moved(_ note: DiffNote, to range: ClosedRange<Int>, in lines: [DiffLine]) -> DiffNote {
        var now = Self.note(range, in: lines, file: note.file, text: note.text)
        (now.id, now.sent, now.created, now.review) = (note.id, note.sent, note.created, note.review)
        return now
    }

    /// "12" или "12-15", номера нового файла, а у удаленного куска старого.
    static func numbers(_ note: DiffNote) -> String {
        let deleted = note.new == nil
        let count = note.code.filter { !$0.hasPrefix(deleted ? "+" : "-") }.count
        guard let first = note.new ?? note.old else { return "?" }
        return count > 1 ? "\(first)-\(first + count - 1)" : "\(first)"
    }

    static func title(_ note: DiffNote, _ l: L) -> String {
        if note.wholeFile { return l.t("Весь файл", "The whole file") }
        let one = note.code.filter { !$0.hasPrefix(note.new == nil ? "+" : "-") }.count < 2
        let numbers = numbers(note)
        if note.new == nil {
            return one ? l.t("Удаленная строка \(numbers)", "Deleted line \(numbers)") : l.t("Удаленные строки \(numbers)", "Deleted lines \(numbers)")
        }
        return one ? l.t("Строка \(numbers)", "Line \(numbers)") : l.t("Строки \(numbers)", "Lines \(numbers)")
    }

    // MARK: Текст для агента

    /// Замечания одним текстом для строки ввода. Без перевода строки в конце. Код пришел из репозитория, поэтому
    /// управляющих символов в тексте не остается, а рамка у кода длиннее любой, что есть в нем самом.
    static func message(_ notes: [DiffNote], _ l: L) -> String {
        let parts = notes.enumerated().map { i, note in
            // у чистого куска нового файла знаки ни к чему: это его строки как есть
            let plain = note.code.allSatisfy { !$0.hasPrefix("-") }
            let code = note.code.map { clean(plain ? String($0.dropFirst()) : $0) }
            let fence = String(repeating: "`", count: max(3, (code.map(ticks).max() ?? 0) + 1))
            let title = title(note, l)
            // чьи это слова, агенту важно: замечание другого агента можно и оспорить
            let author = note.reviewer.map { l.t(" (замечание от \($0.name))", " (note by \($0.name))") } ?? ""
            return "\(i + 1). \(clean(note.file, tabs: false)), \(title.prefix(1).lowercased() + title.dropFirst())\(author)\n"
                + (code.isEmpty ? "" : fence + (plain ? "" : "diff") + "\n" + code.joined(separator: "\n") + "\n" + fence + "\n")
                + note.text.split(separator: "\n", omittingEmptySubsequences: false).map { clean(String($0)) }.joined(separator: "\n")
                    .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return l.t("Замечания к изменениям:", "Notes on the changes:") + "\n\n" + parts.joined(separator: "\n\n")
    }

    private static func clean(_ line: String, tabs: Bool = true) -> String {
        String(String.UnicodeScalarView(line.unicodeScalars.map {
            $0.properties.generalCategory == .control && !(tabs && $0 == "\t") || $0 == "\u{2028}" || $0 == "\u{2029}" ? " " : $0
        }))
    }

    /// Самый длинный ряд обратных кавычек в строке.
    private static func ticks(_ line: String) -> Int {
        line.split(whereSeparator: { $0 != "`" }).map(\.count).max() ?? 0
    }
}

/// Замечания ко всем проектам. Пишет их только приложение, в папку состояния proxy: она закрыта сессиям в песочнице на
/// запись, иначе одна сессия подложила бы замечание, которое ты отправил бы другой.
@MainActor
final class DiffNoteStore: ObservableObject {
    static let shared = DiffNoteStore(url: Demo.active ? nil : URL(fileURLWithPath: AppDirs.state + "/proxy/diff-notes.json"))

    /// Больше на проект не держим: старые уходят первыми.
    static let limit = 300
    /// Замечания, к которым так долго не возвращались, при запуске убираются.
    static let keep: Double = 90 * 86400

    private struct Saved: Codable {
        var notes: [String: [DiffNote]] = [:]
        /// Недописанное: одно открытое поле на проект.
        var drafts: [String: DiffNote]? = [:]
    }

    @Published private(set) var notes: [String: [DiffNote]] = [:]
    /// Не @Published: поле пишет сюда на каждую букву, а окно с диффами от этого перерисовываться не должно.
    private var drafts: [String: DiffNote] = [:]
    private let url: URL?
    private var pending: Task<Void, Never>?

    init(url: URL?, now: Double = Date().timeIntervalSince1970) {
        self.url = url
        guard let url, let data = try? Data(contentsOf: url), let saved = try? JSONDecoder().decode(Saved.self, from: data) else { return }
        notes = saved.notes.mapValues { $0.filter { now - $0.created < Self.keep } }.filter { !$0.value.isEmpty }
        drafts = (saved.drafts ?? [:]).filter { now - $0.value.created < Self.keep }
    }

    func list(_ root: String) -> [DiffNote] { notes[root] ?? [] }
    func draft(_ root: String) -> DiffNote? { drafts[root] }

    /// Добавить или заменить по id. Пустой текст убирает замечание.
    func put(_ note: DiffNote, in root: String) {
        var note = note
        note.text = note.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !note.text.isEmpty else { return remove([note.id], from: root) }
        var all = list(root)
        if let i = all.firstIndex(where: { $0.id == note.id }) { all[i] = note } else { all.append(note) }
        set(all, root)
    }

    /// Те, что уже есть, второй раз не добавляются.
    func add(_ more: [DiffNote], to root: String) {
        let known = Set(list(root).map(\.id)), fresh = more.filter { !known.contains($0.id) }
        if !fresh.isEmpty { set(list(root) + fresh, root) }
    }

    func remove(_ ids: Set<UUID>, from root: String) {
        let left = list(root).filter { !ids.contains($0.id) }
        if left.count != list(root).count { set(left, root) }
    }

    func markSent(_ ids: Set<UUID>, in root: String) {
        set(list(root).map { note in
            var note = note
            if ids.contains(note.id) { note.sent = true }
            return note
        }, root)
    }

    /// Отправленные замечания, чьих строк в изменениях больше нет: агент их поправил, или файл закоммичен.
    /// files: все измененные файлы, diffs: те из них, чей дифф прочитан.
    func dropSettled(_ root: String, files: Set<String>, diffs: [String: [DiffLine]]) {
        let gone = list(root).filter { note in
            guard note.sent else { return false }
            guard files.contains(note.file) else { return true }
            // этих строк в диффе и не было, по нему не понять, поправлено ли
            if note.wholeFile || note.outside == true { return false }
            return diffs[note.file].map { DiffNotes.place(note, in: $0) == nil } ?? false
        }
        remove(Set(gone.map(\.id)), from: root)
    }

    /// Недописанный текст. Пишется на диск через полсекунды после последней буквы.
    func keepDraft(_ note: DiffNote?, in root: String) {
        let note = note.flatMap { $0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        guard drafts[root] != note else { return }
        drafts[root] = note
        pending?.cancel()
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            if !Task.isCancelled { self?.save() }
        }
    }

    private func set(_ all: [DiffNote], _ root: String) {
        notes[root] = all.isEmpty ? nil : Array(all.suffix(Self.limit))
        save()
    }

    /// Записать сейчас: после каждого изменения, а черновик еще и при закрытии окна.
    func save() {
        pending?.cancel()
        pending = nil
        guard let url, let data = try? JSONEncoder().encode(Saved(notes: notes, drafts: drafts)) else { return }
        let fm = FileManager.default
        try? fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard (try? data.write(to: url, options: .atomic)) != nil else { return }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Какие вкладки работают в репозитории, чьи изменения открыты.
enum RepoFolder {
    /// Лежит ли папка в этом репозитории, а не во вложенном и не в другом worktree: ближайшая папка с .git над ней та же,
    /// что root. Сравниваются сами папки, а не пути: у вкладки в пути бывает ссылка или другой регистр букв.
    static func holds(_ root: String, _ path: String) -> Bool {
        if Demo.active { return root == path }
        var dir = URL(fileURLWithPath: path).standardizedFileURL
        while dir.path != "/" {
            if FileManager.default.fileExists(atPath: dir.appendingPathComponent(".git").path) {
                var a = stat(), b = stat()
                return stat(dir.path, &a) == 0 && stat(root, &b) == 0 && a.st_dev == b.st_dev && a.st_ino == b.st_ino
            }
            dir.deleteLastPathComponent()
        }
        return false
    }
}
