import AppKit
import CryptoKit
import Foundation

/// Иконки проектов для телефона (remote/PROTOCOL.md, `icon`). В списке вкладок идет только id иконки (хеш PNG),
/// саму картинку телефон просит один раз и хранит у себя. PNG 96 px: на телефоне иконка до 44 dp.
@MainActor
enum RemoteIcons {
    private struct Entry {
        let image: ObjectIdentifier
        let id: String
        let png: Data
    }

    private static var byPath: [String: Entry] = [:]

    /// id иконки проекта или nil, если ее нет (или поиск в фоне еще идет: тогда id появится в следующем списке).
    static func id(forProject path: String) -> String? {
        guard let image = ProjectIcons.shared.icon(for: path) else { return nil }
        if let e = byPath[path], e.image == ObjectIdentifier(image) { return e.id }
        guard let png = png(image) else { return nil }
        let id = SHA256.hash(data: png).prefix(8).map { String(format: "%02x", $0) }.joined()
        byPath[path] = Entry(image: ObjectIdentifier(image), id: id, png: png)
        return id
    }

    static func png(id: String) -> Data? { byPath.values.first { $0.id == id }?.png }

    /// Квадратный PNG [side] px. Больше 40 КБ (шумная картинка) уменьшается до 64 px: сообщение канала до 64 КБ, а
    /// base64 прибавляет треть.
    nonisolated static func png(_ image: NSImage, side: Int = 96) -> Data? {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil),
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return nil }
        ctx.interpolationQuality = .high
        let scale = Double(side) / Double(min(cg.width, cg.height))
        let w = Double(cg.width) * scale, h = Double(cg.height) * scale
        ctx.draw(cg, in: CGRect(x: (Double(side) - w) / 2, y: (Double(side) - h) / 2, width: w, height: h))
        guard let out = ctx.makeImage(), let data = NSBitmapImageRep(cgImage: out).representation(using: .png, properties: [:]) else { return nil }
        if data.count > 40_000, side > 64 { return png(image, side: 64) }
        return data.count <= 40_000 ? data : nil
    }
}
