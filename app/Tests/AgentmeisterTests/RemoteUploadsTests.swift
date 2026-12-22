import Foundation
import Testing
@testable import Agentmeister

/// Файл с телефона собирается по частям по порядку и ложится в свою папку с безопасным именем.
@Test func remoteUploadAssemblesPartsInOrder() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-up-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let u = RemoteUploads()
    u.dir = dir
    let size = RemoteUploads.partSize * 2 + 10
    let bytes = Data((0..<size).map { UInt8($0 % 251) })
    func part(_ i: Int) -> Data { bytes.subdata(in: (i * RemoteUploads.partSize)..<min(size, (i + 1) * RemoteUploads.partSize)) }
    #expect(u.receive(req: "r1", name: "../../etc/shot.png", size: size, part: 0, parts: 3, data: part(0)) == .part(0))
    // повтор после обрыва связи подтверждается, не дописываясь второй раз
    #expect(u.receive(req: "r1", name: "shot.png", size: size, part: 0, parts: 3, data: part(0)) == .part(0))
    #expect(u.receive(req: "r1", name: "shot.png", size: size, part: 1, parts: 3, data: part(1)) == .part(1))
    guard case .done(let path) = u.receive(req: "r1", name: "shot.png", size: size, part: 2, parts: 3, data: part(2)) else {
        Issue.record("not done"); return
    }
    #expect(path.hasPrefix(dir + "/") && (path as NSString).lastPathComponent == "shot.png")
    #expect(FileManager.default.contents(atPath: path) == bytes)
    // связь оборвалась после сохранения: повтор последней части получает тот же путь
    #expect(u.receive(req: "r1", name: "shot.png", size: size, part: 2, parts: 3, data: part(2)) == .done(path))
}

@Test func remoteUploadRefusesBrokenUploads() {
    let u = RemoteUploads()
    u.dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-up-\(UUID().uuidString)").path
    let p = Data(count: RemoteUploads.partSize)
    #expect(u.receive(req: "a", name: "x", size: RemoteUploads.maxSize + 1, part: 0, parts: (RemoteUploads.maxSize + 1 + RemoteUploads.partSize - 1) / RemoteUploads.partSize, data: p) == .refused("bad-file"))
    #expect(u.receive(req: "a", name: "x", size: 100, part: 0, parts: 2, data: Data(count: 100)) == .refused("bad-file"))  // parts не сходится
    #expect(u.receive(req: "b c", name: "x", size: 10, part: 0, parts: 1, data: Data(count: 10)) == .refused("bad-file"))
    #expect(u.receive(req: "d", name: "x", size: RemoteUploads.partSize + 1, part: 1, parts: 2, data: Data(count: 1)) == .refused("bad-file"))  // не по порядку
    #expect(u.receive(req: "e", name: "x", size: RemoteUploads.partSize + 1, part: 0, parts: 2, data: Data(count: 5)) == .refused("bad-file"))  // короткая не последняя
    #expect(RemoteUploads.safeName("a/b:c\u{0}d.txt") == "bcd.txt")
    #expect(RemoteUploads.safeName(".env") == "file.env")
    #expect(RemoteUploads.safeName("") == "file")
    #expect(RemoteUploads.safeName("  Screen Shot  1.png ") == "Screen_Shot_1.png")
    #expect(RemoteUploads.safeName(String(repeating: "я", count: 150) + ".png").count == 100)
}

/// Уборка удаляет только свои старые папки, а подмененную ссылкой папку не трогает вовсе.
@Test func remoteUploadCleansOnlyItsOwnFolders() throws {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("am-up-\(UUID().uuidString)").path
    defer { try? fm.removeItem(atPath: root) }
    let old = Date(timeIntervalSinceNow: -30 * 86400)
    func make(_ path: String) throws {
        try fm.createDirectory(atPath: path, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: path + "/file.txt"))
        try fm.setAttributes([.modificationDate: old], ofItemAtPath: path)
    }
    let u = RemoteUploads()
    u.dir = root + "/remote/uploads"
    let ours = u.dir + "/20260101-101010-abcdef12", other = u.dir + "/projects", documents = root + "/documents"
    try make(ours)
    try make(other)
    try make(documents + "/20260101-101010-abcdef12")
    try fm.createSymbolicLink(atPath: u.dir + "/20260102-101010-abcdef12", withDestinationPath: documents)
    guard case .done = u.receive(req: "r1", name: "a.txt", size: 1, part: 0, parts: 1, data: Data("a".utf8)) else { Issue.record("not saved"); return }
    #expect(!fm.fileExists(atPath: ours) && fm.fileExists(atPath: other + "/file.txt"))
    #expect(fm.fileExists(atPath: documents + "/20260101-101010-abcdef12/file.txt"))

    // uploads целиком подменили ссылкой: не удаляем там ничего и ничего туда не кладем
    try fm.removeItem(atPath: u.dir)
    try fm.createSymbolicLink(atPath: u.dir, withDestinationPath: documents)
    #expect(u.receive(req: "r2", name: "a.txt", size: 1, part: 0, parts: 1, data: Data("a".utf8)) == .refused("bad-file"))
    #expect(try fm.contentsOfDirectory(atPath: documents) == ["20260101-101010-abcdef12"])
}

/// Недособранных файлов не больше maxOpen: каждый держит свои части в памяти до конца.
@Test func remoteUploadLimitsOpenUploads() {
    let u = RemoteUploads()
    u.dir = FileManager.default.temporaryDirectory.appendingPathComponent("am-up-\(UUID().uuidString)").path
    let p = Data(count: RemoteUploads.partSize)
    let size = RemoteUploads.partSize * 3
    for i in 0..<RemoteUploads.maxOpen {
        #expect(u.receive(req: "r\(i)", name: "a.bin", size: size, part: 0, parts: 3, data: p) == .part(0))
    }
    #expect(u.receive(req: "extra", name: "a.bin", size: size, part: 0, parts: 3, data: p) == .refused("bad-file"))
    // начатые продолжаются
    #expect(u.receive(req: "r0", name: "a.bin", size: size, part: 1, parts: 3, data: p) == .part(1))
}
