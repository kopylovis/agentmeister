import AppKit
import CryptoKit
import ImageIO
import SwiftTerm

struct CodexFiles {
    let project: URL

    private static let paths = try! NSRegularExpression(
        pattern: #"\(([^()\r\n]{1,768}\.[A-Za-z0-9]{1,12})(?::\d+(?::\d+)?|#L\d+(?:C\d+)?)?\)"#)
    static let images: Set<String> = ["png", "jpg", "jpeg", "webp", "heic", "gif"]
    static let texts: Set<String> = ["txt", "md", "swift", "kt", "kts", "java", "py", "js", "ts", "tsx", "jsx", "rs", "go", "css", "html", "c", "cpp", "h", "sh", "xml"]

    static func references(_ text: String) -> [(NSRange, String)] {
        guard text.contains("("), text.contains(".") else { return [] }
        let ns = text as NSString
        return paths.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap {
            let r = $0.range(at: 1), value = ns.substring(with: r)
            guard !value.contains("://") || value.hasPrefix("file:///") else { return nil }
            return (r, value)
        }
    }

    static func clicked(_ row: TerminalContentRowSnapshot, at column: Int) -> String? {
        var offset = 0, text = ""
        for (i, cell) in row.cells.enumerated() where cell.width > 0 {
            if i <= column { offset = text.utf16.count }
            text += cell.isBlank ? " " : cell.text
        }
        return references(text).first { NSLocationInRange(offset, $0.0) }?.1
    }

    func resolve(_ path: String) -> URL? {
        guard !path.isEmpty, !path.contains("\0"), !path.hasPrefix("//") else { return nil }
        if path.hasPrefix("file:///"), let file = URL(string: path) { return resolve(file.path) }
        guard !path.contains("://") else { return nil }
        let clean = path.replacingOccurrences(of: #"(:\d+(:\d+)?|#L\d+(C\d+)?)$"#, with: "", options: .regularExpression)
        return URL(fileURLWithPath: clean, isDirectory: false, relativeTo: project).standardizedFileURL.absoluteURL
    }

    func token(_ url: URL) -> String? {
        let root = project.standardizedFileURL.path + "/"
        guard url.path.hasPrefix(root), Self.images.contains(url.pathExtension.lowercased()) || Self.texts.contains(url.pathExtension.lowercased()) else { return nil }
        let path = String(url.path.dropFirst(root.count))
        guard !path.split(separator: "/").contains(where: { $0.hasPrefix(".") }) else { return nil }
        return "am-preview:" + SHA256.hash(data: Data(path.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    static func previewLink(_ value: String?) -> String? {
        guard let value, value.hasPrefix("am-preview:"), value.utf8.count == 43,
              value.dropFirst(11).allSatisfy(\.isHexDigit) else { return nil }
        return value
    }

    func annotate(_ screen: inout RemoteScreen) {
        for i in screen.lines.indices {
            for (range, value) in Self.references(screen.lines[i]) {
                guard let url = resolve(value), let link = token(url),
                      !screen.runs[i].contains(where: { $0.link != nil && NSIntersectionRange(NSRange(location: $0.start, length: $0.length), range).length > 0 }) else { continue }
                screen.runs[i].append(.init(start: range.location, length: range.length, color: nil, flags: 0, link: link))
            }
        }
    }

    func preview(_ link: String, session: String) -> CodexPreview? {
        guard let file = SessionContext.codexFile(session),
              let data = try? Data(contentsOf: URL(fileURLWithPath: file), options: .mappedIfSafe) else { return nil }
        return preview(link, log: data)
    }

    func preview(_ link: String, log: Data) -> CodexPreview? {
        var preview: CodexPreview?
        Self.visitLinks(in: log) { target, _ in
            guard target.scheme == nil || target.isFileURL, target.host?.isEmpty != false,
                  let url = resolve(target.path), token(url) == link else { return false }
            preview = CodexPreview.read(url, project: project)
            return true
        }
        return preview
    }

    static func visitLinks(in log: Data, until done: (URL, String) -> Bool) {
        for line in log.split(separator: 10).reversed() where line.contains(UInt8(ascii: "[")) {
            guard line.range(of: Data("\"output_text\"".utf8)) != nil,
                  let row = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  row["type"] as? String == "response_item", let item = row["payload"] as? [String: Any],
                  item["role"] as? String == "assistant", let parts = item["content"] as? [[String: Any]] else { continue }
            for part in parts where part["type"] as? String == "output_text" {
                guard let text = part["text"] as? String, text.contains("["),
                      let markdown = try? AttributedString(markdown: text) else { continue }
                for (target, range) in markdown.runs[\.link] {
                    if let target, done(target, String(markdown[range].characters)) { return }
                }
            }
        }
    }
}

struct CodexPreview {
    let name: String
    let data: Data
    static let maxBytes = 2 << 20
    static let partSize = 32768

    static func read(_ url: URL, project: URL) -> Self? {
        guard CodexFiles(project: project).token(url) != nil else { return nil }
        let root = project.standardizedFileURL
        let relative = String(url.path.dropFirst(root.path.count + 1))
        guard !relative.hasPrefix("/"), !relative.split(separator: "/").contains("..") else { return nil }
        let directory = open(root.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard directory >= 0 else { return nil }
        defer { close(directory) }
        let fd = openat(directory, relative, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { return nil }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 1,
              info.st_size > 0, info.st_size <= 32 << 20 else { return nil }
        if CodexFiles.images.contains(url.pathExtension.lowercased()) {
            guard let bytes = try? handle.read(upToCount: 32 << 20),
                  let source = CGImageSourceCreateWithData(bytes as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: 2048] as CFDictionary),
                  let data = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.88]),
                  data.count <= maxBytes else { return nil }
            return Self(name: url.lastPathComponent, data: data)
        }
        guard var data = try? handle.read(upToCount: 32768), !data.contains(0) else { return nil }
        let cut = info.st_size > data.count
        // обрезка посреди буквы: ее начало убираем, иначе в конце стоял бы "\u{FFFD}"
        if cut, let lead = data.lastIndex(where: { $0 & 0xC0 != 0x80 }), data.endIndex - lead < 4, data[lead] >= 0xC0,
           String(data: data[lead...], encoding: .utf8) == nil { data = data[..<lead] }
        var text = String(decoding: data, as: UTF8.self)
        if cut { text += "\n…" }
        return Self(name: url.lastPathComponent, data: Data(text.utf8))
    }

    func part(_ offset: Int) -> [String: Any]? {
        guard offset >= 0, offset < data.count, offset % Self.partSize == 0 else { return nil }
        let end = min(offset + Self.partSize, data.count)
        return ["t": "preview", "name": name, "offset": offset, "size": data.count,
                "data": data[offset..<end].base64EncodedString()]
    }
}
