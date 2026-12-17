import Foundation
import ImageIO
import SwiftTerm
import UniformTypeIdentifiers

enum CodexImageDownload {
    // Codex draws local Markdown links as underlined cells, without an OSC 8 destination.
    static func label(in row: TerminalContentRowSnapshot, at column: Int) -> String? {
        let cells = row.cells
        func isLink(_ i: Int) -> Bool {
            cells.indices.contains(i) && cells[i].attribute.style.contains(.underline)
        }
        guard isLink(column) else { return nil }
        var first = column, last = column
        while isLink(first - 1) { first -= 1 }
        while isLink(last + 1) { last += 1 }
        return cells[first...last].filter { $0.width > 0 }.map { $0.isBlank ? " " : $0.text }.joined()
    }

    static func source(label: String, session: String, project: URL) -> URL? {
        guard let path = SessionContext.codexFile(session),
              let log = try? Data(contentsOf: URL(fileURLWithPath: path), options: .mappedIfSafe) else { return nil }

        var targets = Set<URL>()
        CodexFiles.visitLinks(in: log) { link, title in
            if title == label { targets.insert(link) }
            return targets.count > 1
        }
        guard targets.count == 1, let link = targets.first else { return nil }
        return localImage(link, project: project)
    }

    static func localImage(_ link: URL, project: URL) -> URL? {
        guard link.scheme == nil || link.isFileURL, link.host == nil || link.host == "",
              link.fragment == nil, link.query == nil, !link.path.isEmpty else { return nil }
        let url = URL(fileURLWithPath: link.path, relativeTo: project).standardizedFileURL.resolvingSymlinksInPath()
        guard UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true,
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
              let image = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(image) > 0 else { return nil }
        return url
    }

    static func save(_ source: URL, in directory: URL) throws -> URL {
        let data = try Data(contentsOf: source, options: .mappedIfSafe)
        let stem = source.deletingPathExtension().lastPathComponent
        var number = 1
        while true {
            let name = number == 1 ? source.lastPathComponent : "\(stem) (\(number)).\(source.pathExtension)"
            let destination = directory.appendingPathComponent(name)
            do {
                try data.write(to: destination, options: .withoutOverwriting)
                return destination
            } catch let error as CocoaError where error.code == .fileWriteFileExists {
                number += 1
            }
        }
    }
}
