import Foundation

/// Файлы с телефона (remote/PROTOCOL.md, `file`). Сообщение канала не длиннее 64 КБ, поэтому файл идет частями по
/// 32 КБ по порядку. Собранный файл ложится в ~/.cache/agentmeister/remote/uploads/<время>-<req>/<имя>, путь
/// уходит телефону, тот вставляет его в запрос агенту. Агент в песочнице proxy эту папку читает.
final class RemoteUploads {
    /// Видео с телефона (запись экрана, ролик из галереи) часто больше прежних 20 МБ.
    static let maxSize = 100 * 1024 * 1024
    static let partSize = 32 * 1024
    /// Недособранный файл без новых частей дольше этого забывается.
    static let idle: TimeInterval = 120
    /// Сколько файлов собирается сразу и сколько байт они вместе могут занять. Части лежат в памяти до конца файла:
    /// без предела телефон мог начать сколько угодно загрузок по 100 МБ.
    static let maxOpen = 4
    static let maxBuffered = 2 * maxSize
    /// Собранные файлы старше недели удаляются.
    static let keep: TimeInterval = 7 * 86400

    enum Outcome: Equatable {
        case part(Int)
        case done(String)
        case refused(String)
    }

    var dir = (AppDirs.cache as NSString).appendingPathComponent("remote/uploads")
    var now: () -> Date = Date.init

    /// Класс, а не структура: часть дописывается на месте. Копия из словаря на каждой части переписывала весь
    /// накопленный буфер, на 100 МБ это секунды главного потока.
    private final class Upload {
        let name: String
        let size: Int
        let parts: Int
        var next = 0
        var data: Data
        var touched: Date

        init(name: String, size: Int, parts: Int, touched: Date) {
            (self.name, self.size, self.parts, self.touched) = (name, size, parts, touched)
            data = Data(capacity: size)
        }
    }

    private var open: [String: Upload] = [:]
    /// Собранные файлы: повтор последней части после обрыва связи получает тот же путь, а не ошибку.
    private var finished: [String: (path: String, at: Date)] = [:]

    /// Имя без пути, управляющих символов, разделителей и пробелов (путь идет в запрос без кавычек), не длиннее
    /// 100 символов, с расширением.
    static func safeName(_ raw: String) -> String {
        let base = (raw as NSString).lastPathComponent
        let cleaned = String(base.unicodeScalars.filter { s in
            !(s.value < 0x20 || s.value == 0x7f || "/\\:".unicodeScalars.contains(s))
        }.map(Character.init)).trimmingCharacters(in: .whitespaces)
            .components(separatedBy: .whitespaces).filter { !$0.isEmpty }.joined(separator: "_")
        let name = cleaned.hasPrefix(".") ? "file" + cleaned : cleaned
        guard !name.isEmpty else { return "file" }
        if name.count <= 100 { return name }
        let ext = (name as NSString).pathExtension
        let stem = (name as NSString).deletingPathExtension
        return ext.isEmpty || ext.count > 10 ? String(name.prefix(100)) : String(stem.prefix(99 - ext.count)) + "." + ext
    }

    /// Очередная часть. Повтор уже принятой части (после обрыва связи) просто подтверждается.
    func receive(req: String, name: String, size: Int, part: Int, parts: Int, data: Data) -> Outcome {
        let t = now()
        open = open.filter { t.timeIntervalSince($0.value.touched) < Self.idle }
        finished = finished.filter { t.timeIntervalSince($0.value.at) < Self.idle }
        if let done = finished[req], part >= 0, part < parts {
            return part == parts - 1 ? .done(done.path) : .part(part)
        }
        guard req.range(of: "^[A-Za-z0-9_-]{1,64}$", options: .regularExpression) != nil,
              size > 0, size <= Self.maxSize, parts == (size + Self.partSize - 1) / Self.partSize,
              part >= 0, part < parts, data.count <= Self.partSize else { return .refused("bad-file") }
        if open[req] == nil, open.count >= Self.maxOpen || open.values.map(\.size).reduce(size, +) > Self.maxBuffered {
            return .refused("bad-file")
        }
        let u = open[req] ?? Upload(name: Self.safeName(name), size: size, parts: parts, touched: t)
        guard u.size == size, u.parts == parts else { return .refused("bad-file") }
        if part < u.next { return .part(part) }
        guard part == u.next, u.data.count + data.count <= size,
              part == parts - 1 ? u.data.count + data.count == size : data.count == Self.partSize else {
            open[req] = nil
            return .refused("bad-file")
        }
        u.data.append(data)
        u.next += 1
        u.touched = t
        guard u.next == parts else {
            open[req] = u
            return .part(part)
        }
        open[req] = nil
        let out = save(u, req: req)
        if case .done(let path) = out { finished[req] = (path, t) }
        return out
    }

    private func save(_ u: Upload, req: String) -> Outcome {
        let fm = FileManager.default
        guard !isLinked else { return .refused("bad-file") }
        cleanup()
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyyMMdd-HHmmss"
        let folder = (dir as NSString).appendingPathComponent(f.string(from: now()) + "-" + req.prefix(8))
        let path = (folder as NSString).appendingPathComponent(u.name)
        do {
            try fm.createDirectory(atPath: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            try u.data.write(to: URL(fileURLWithPath: path), options: .atomic)
            try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: path)
            return .done(path)
        } catch {
            return .refused("bad-file")
        }
    }

    /// Своя папка загрузки: <время>-<req>, как ее назвал save.
    static func isOurs(_ name: String) -> Bool { name.range(of: "^\\d{8}-\\d{6}-[A-Za-z0-9_-]{1,8}$", options: .regularExpression) != nil }

    /// Кеш могут писать и агенты в песочнице. Если uploads или папку над ней заменили ссылкой, уборка удаляла бы чужие
    /// файлы, а загрузка ложилась бы туда же.
    private var isLinked: Bool {
        [dir, (dir as NSString).deletingLastPathComponent].contains {
            (try? FileManager.default.attributesOfItem(atPath: $0))?[.type] as? FileAttributeType == .typeSymbolicLink
        }
    }

    private func cleanup() {
        let fm = FileManager.default
        let t = now()
        for name in (try? fm.contentsOfDirectory(atPath: dir)) ?? [] where Self.isOurs(name) {
            let p = (dir as NSString).appendingPathComponent(name)
            // attributesOfItem за ссылку не идет, и ссылка с нашим именем просто остается
            if let a = try? fm.attributesOfItem(atPath: p), a[.type] as? FileAttributeType == .typeDirectory,
               let m = a[.modificationDate] as? Date, t.timeIntervalSince(m) > Self.keep {
                try? fm.removeItem(atPath: p)
            }
        }
    }
}
