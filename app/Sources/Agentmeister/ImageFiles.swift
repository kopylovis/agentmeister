import AppKit
import ImageIO
import UniformTypeIdentifiers

/// Картинки для запроса агенту из буфера, Finder и окна выбора файлов. Claude Code по пути прикладывает только
/// PNG, JPEG, GIF и WebP, поэтому остальное, что читает ImageIO или NSImage (TIFF, HEIC, AVIF, BMP, PSD,
/// JPEG 2000, SVG и прочее), переводится в PNG во временной папке. Что прочесть не получилось, попадает в
/// rejected, и вызывающий показывает ошибку, а не молчит.
enum ImageFiles {
    /// Что нашлось в буфере.
    struct Pasted: Equatable {
        /// Файлы, которые агент приложит как есть или после перевода в PNG.
        var images: [URL] = []
        /// Картинки, которые не прочитались: имя файла или вид данных в буфере.
        var rejected: [String] = []
        /// Файлы, которые не картинки, и папки.
        var others: [String] = []
    }

    /// Форматы, которые Claude Code прикладывает к запросу по пути.
    static let native: Set<String> = ["png", "jpg", "jpeg", "gif", "webp"]

    static func isNative(_ url: URL) -> Bool {
        native.contains(url.pathExtension.lowercased())
    }

    /// Картинки из буфера. nil, если картинок там нет или вставить надо текст: тогда работает обычная вставка.
    static func read(_ board: NSPasteboard) -> Pasted? {
        let types = board.types ?? []
        if types.contains(.fileURL) {
            let files = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            return files.isEmpty ? nil : read(files: files)
        }
        guard let type = imageType(in: types), !textWins(board) else { return nil }
        guard let data = board.data(forType: type) else { return Pasted(rejected: [describe(type)]) }
        if type == .png, let url = try? save(data, name: "pasted") { return Pasted(images: [url]) }
        if let png = png(from: data), let url = try? save(png, name: "pasted") { return Pasted(images: [url]) }
        return Pasted(rejected: [describe(type)])
    }

    /// Файлы из Finder или окна выбора: картинки отдельно от остальных файлов.
    static func read(files: [URL]) -> Pasted {
        var result = Pasted()
        for url in files {
            let values = try? url.resourceValues(forKeys: [.contentTypeKey, .isRegularFileKey])
            guard values?.isRegularFile == true else {
                result.others.append(url.lastPathComponent)
                continue
            }
            // PDF тоже открылся бы через NSImage, но только первой страницей. Такое лучше не прикладывать молча
            guard values?.contentType?.conforms(to: .image) == true else {
                result.others.append(url.lastPathComponent)
                continue
            }
            if let attachable = attachable(url) {
                result.images.append(attachable)
            } else {
                result.rejected.append(url.lastPathComponent)
            }
        }
        return result
    }

    /// Файл, который можно отдать агенту: сам файл, если формат свой у Claude Code и он читается, иначе его копия
    /// в PNG. nil, если это не картинка или ее не прочесть.
    static func attachable(_ url: URL) -> URL? {
        if isNative(url) {
            guard let source = CGImageSourceCreateWithURL(url as CFURL, nil), CGImageSourceGetCount(source) > 0 else { return nil }
            return url
        }
        guard let data = try? Data(contentsOf: url), let png = png(from: data) else { return nil }
        return try? save(png, name: url.deletingPathExtension().lastPathComponent)
    }

    /// Первая картинка в данных как PNG, с поворотом из EXIF (снимки с iPhone в HEIC лежат боком).
    static func png(from data: Data) -> Data? {
        if let source = CGImageSourceCreateWithData(data as CFData, nil), CGImageSourceGetCount(source) > 0,
           let image = upright(source) {
            return encode(image)
        }
        // SVG и то, что ImageIO не читает, но умеет NSImage
        guard let image = NSImage(data: data), image.size.width > 0, image.size.height > 0,
              let cgImage = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return nil }
        return encode(cgImage)
    }

    /// Текст в буфере важнее картинки рядом с ним: так копируют из Notes, Numbers и Excel, где к тексту прилагается
    /// его снимок. Но браузер кладет рядом с картинкой ее адрес, это не текст для запроса.
    static func textWins(_ board: NSPasteboard) -> Bool {
        guard let text = board.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else { return false }
        if !text.contains(where: \.isWhitespace), let url = URL(string: text), url.scheme != nil, url.host != nil { return false }
        return true
    }

    /// Текст ошибки для того, что не приложилось.
    static func message(_ pasted: Pasted, l: L) -> (title: String, detail: String)? {
        guard !pasted.rejected.isEmpty || !pasted.others.isEmpty else { return nil }
        var lines: [String] = []
        if !pasted.rejected.isEmpty {
            lines.append(l.t("Не удалось прочитать картинку: ", "Couldn't read the image: ") + pasted.rejected.joined(separator: ", ")
                         + l.t(". Формат не поддерживается или файл поврежден.", ". The format isn't supported or the file is damaged."))
        }
        if !pasted.others.isEmpty {
            lines.append(l.t("Это не картинки: ", "These aren't images: ") + pasted.others.joined(separator: ", ") + ".")
        }
        lines.append(l.t("Подходят PNG, JPEG, GIF, WebP, а также TIFF, HEIC, AVIF, BMP, PSD, SVG и другие картинки, "
                         + "которые открывает Просмотр, их приложение переводит в PNG.",
                         "PNG, JPEG, GIF and WebP work, and so do TIFF, HEIC, AVIF, BMP, PSD, SVG and other images "
                         + "Preview opens; the app converts those to PNG."))
        return (l.t("Не удалось приложить", "Couldn't attach"), lines.joined(separator: "\n\n"))
    }

    @MainActor
    static func showError(_ pasted: Pasted, window: NSWindow? = nil) {
        let l = L(UserDefaults.standard.string(forKey: "lastLang") ?? "en")
        guard let text = message(pasted, l: l) else { return }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = text.title
        alert.informativeText = text.detail
        if let window = window ?? NSApp.keyWindow {
            alert.beginSheetModal(for: window)
        } else {
            alert.runModal()
        }
    }

    // MARK: -

    /// Вид картинки в буфере. PNG первым: его не надо перекодировать.
    private static func imageType(in types: [NSPasteboard.PasteboardType]) -> NSPasteboard.PasteboardType? {
        if types.contains(.png) { return .png }
        return types.first { UTType($0.rawValue)?.conforms(to: .image) == true }
    }

    private static func describe(_ type: NSPasteboard.PasteboardType) -> String {
        guard let uti = UTType(type.rawValue) else { return type.rawValue }
        return uti.preferredFilenameExtension?.uppercased() ?? uti.localizedDescription ?? type.rawValue
    }

    /// Уменьшенная картинка с учетом поворота, короткая сторона не меньше половины side у обычных пропорций.
    static func thumbnail(_ url: URL, side: Int) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: side]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }

    private static func upright(_ source: CGImageSource) -> CGImage? {
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        let width = properties?[kCGImagePropertyPixelWidth] as? Int ?? 0
        let height = properties?[kCGImagePropertyPixelHeight] as? Int ?? 0
        let orientation = properties?[kCGImagePropertyOrientation] as? Int ?? 1
        guard orientation != 1, max(width, height) > 0 else { return CGImageSourceCreateImageAtIndex(source, 0, nil) }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: max(width, height)]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            ?? CGImageSourceCreateImageAtIndex(source, 0, nil)
    }

    private static func encode(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, nil)
        return CGImageDestinationFinalize(destination) ? data as Data : nil
    }

    /// Запрос читает файл еще раз при отправке, поэтому он лежит во временной папке пользователя. Своя папка на
    /// каждый файл, чтобы осталось исходное имя: его видно в подсказке миниатюры.
    private static func save(_ png: Data, name: String) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("agentmeister-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent((name.isEmpty ? "image" : name) + ".png")
        try png.write(to: url, options: .withoutOverwriting)
        return url
    }
}
