import AppKit
import SwiftUI

/// Иконка проекта из его же файлов: AppIcon iOS, ic_launcher Android, icon.png, apple-touch-icon, favicon.
/// Ищется один раз в фоне, обход не глубже 7 папок и мимо сборок, зависимостей и чужого кода.
@MainActor
final class ProjectIcons: ObservableObject {
    static let shared = ProjectIcons()
    @Published private var icons: [String: NSImage] = [:]
    private var looked: Set<String> = []

    private var generation = 0

    func invalidate() {
        generation += 1
        looked.removeAll()
        icons.removeAll()
    }

    func icon(for path: String) -> NSImage? {
        guard path != NSHomeDirectory(), looked.insert(path).inserted else { return icons[path] }
        let generation = self.generation
        Task.detached(priority: .utility) {
            let image: NSImage
            if let dir = Demo.dir {
                let name = (path as NSString).lastPathComponent
                guard let loaded = NSImage(contentsOfFile: "\(dir)/icons/\(name).png") else { return }
                image = loaded
            } else {
                guard let file = Self.find(in: path), let loaded = NSImage(contentsOfFile: file) else { return }
                image = Self.trimmed(loaded)
            }
            // в списке иконка 16-32 точки, а исходник бывает 1024 px: уменьшаем и раскодируем здесь, вне главного потока,
            // иначе PNG раскодировался бы целиком при первой отрисовке
            let small = Self.downsampled(image)
            await MainActor.run {
                if self.generation == generation { self.icons[path] = small }
            }
        }
        return icons[path]
    }

    /// Обрезать прозрачные поля вокруг рисунка. У иконок macOS рисунок занимает около 80% холста, у iOS и Android
    /// весь холст, без обрезки они выглядели бы разного размера.
    nonisolated static func trimmed(_ image: NSImage) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil) else { return image }
        let w = 128, h = 128
        guard let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
              let data = ctx.data else { return image }
        ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
        let px = data.bindMemory(to: UInt8.self, capacity: w * h * 4)
        var minX = w, minY = h, maxX = -1, maxY = -1
        for y in 0..<h {
            for x in 0..<w where px[(y * w + x) * 4 + 3] > 24 {
                minX = min(minX, x); maxX = max(maxX, x); minY = min(minY, y); maxY = max(maxY, y)
            }
        }
        guard maxX >= minX, maxY >= minY else { return image }
        // поля меньше 3% не трогаем, а обрезаем по квадрату, чтобы не исказить пропорции
        let side = max(maxX - minX + 1, maxY - minY + 1)
        guard side < Int(Double(w) * 0.97) else { return image }
        let cx = Double(minX + maxX + 1) / 2, cy = Double(minY + maxY + 1) / 2
        let scaleX = Double(cg.width) / Double(w), scaleY = Double(cg.height) / Double(h)
        // в буфере CGBitmapContext строка 0 сверху, как и у CGImage.cropping
        let rect = CGRect(x: (cx - Double(side) / 2) * scaleX, y: (cy - Double(side) / 2) * scaleY,
                          width: Double(side) * scaleX, height: Double(side) * scaleY).integral
        guard let crop = cg.cropping(to: rect) else { return image }
        return NSImage(cgImage: crop, size: NSSize(width: crop.width, height: crop.height))
    }

    /// Готовый битмап 128 px (64 точки на Retina): больше в интерфейсе иконка не бывает.
    nonisolated static func downsampled(_ image: NSImage, side: Int = 128) -> NSImage {
        guard let cg = image.cgImage(forProposedRect: nil, context: nil, hints: nil), cg.width > side || cg.height > side,
              let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
        else { return image }
        ctx.interpolationQuality = .high
        // не квадратный исходник вписываем по центру, как aspectRatio(.fill) в ProjectIconView
        let scale = Double(side) / Double(min(cg.width, cg.height))
        let w = Double(cg.width) * scale, h = Double(cg.height) * scale
        ctx.draw(cg, in: CGRect(x: (Double(side) - w) / 2, y: (Double(side) - h) / 2, width: w, height: h))
        guard let small = ctx.makeImage() else { return image }
        return NSImage(cgImage: small, size: NSSize(width: side, height: side))
    }

    private nonisolated static let skip: Set<String> = ["node_modules", ".git", "build", ".build", "Pods", "DerivedData", ".gradle",
                                                        ".worktrees", "dist", "third_party", "vendor", ".venv", "venv", "target", ".next"]

    /// Кеши Unity рядом с ProjectSettings. В Library десятки тысяч файлов: обход упирался в предел раньше, чем доходил
    /// до иконки. По одному имени не пропускаем, в других проектах Library и Logs бывают своими папками.
    private nonisolated static func isUnityCache(_ url: URL) -> Bool {
        guard ["Library", "Temp", "Logs", "obj"].contains(url.lastPathComponent) else { return false }
        let settings = url.deletingLastPathComponent().appendingPathComponent("ProjectSettings/ProjectVersion.txt")
        return FileManager.default.fileExists(atPath: settings.path)
    }

    /// Лучший кандидат: чем ближе к иконке приложения и чем мельче вложенность, тем выше.
    nonisolated static func find(in root: String) -> String? {
        let base = URL(fileURLWithPath: root)
        guard let walker = FileManager.default.enumerator(at: base, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                                          options: [.skipsHiddenFiles]) else { return nil }
        var best: (score: Double, path: String)?
        var seen = 0
        for case let url as URL in walker {
            seen += 1
            if seen > 60_000 { break }
            let name = url.lastPathComponent
            if (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if skip.contains(name) || walker.level > 7 || isUnityCache(url) { walker.skipDescendants() }
                continue
            }
            let lower = name.lowercased()
            let parent = url.deletingLastPathComponent().lastPathComponent
            var score: Double
            if parent.hasSuffix(".appiconset") && lower.hasSuffix(".png") {
                if lower.contains("dark") || lower.contains("tinted") { continue }
                let size = Double((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                score = 100 + min(size / 100_000, 9)
            } else if parent == "mipmap-xxxhdpi" && (lower == "ic_launcher.png" || lower == "ic_launcher.webp") {
                score = 90
            } else if lower == "icon.png" {
                score = 80
            } else if lower == "logo.png" {
                score = 70
            } else if lower == "apple-touch-icon.png" {
                score = 60
            } else if lower == "favicon.png" {
                score = 50
            } else if lower == "favicon.svg" {
                score = 45
            } else {
                continue
            }
            score -= Double(walker.level)
            if best == nil || score > best!.score { best = (score, url.path) }
        }
        return best?.path
    }
}

/// Иконка проекта или папка, если иконки нет.
struct ProjectIconView: View {
    @ObservedObject private var icons = ProjectIcons.shared
    let path: String
    var size: CGFloat = 16

    var body: some View {
        // домашнюю папку не обходим в поисках иконки: там все проекты и библиотеки
        if path == NSHomeDirectory() {
            HomeIcon()
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        } else if let image = icons.icon(for: path) {
            Image(nsImage: image)
                .resizable()
                .interpolation(.high)
                .aspectRatio(contentMode: .fill)
                .frame(width: size, height: size)
                .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
        } else {
            Image(systemName: "folder")
                .font(.system(size: size * 0.8))
                .foregroundStyle(Ink.muted)
                .frame(width: size, height: size)
        }
    }
}

/// Иконка домашней папки: дом с приглашением терминала в цветах иконки agentmeister. Рисуется в коде, а не берется
/// из файла: так она одинаково четкая в 16 и 64 точках и не зависит от того, где лежат ресурсы приложения.
/// Исходник с теми же координатами в share/agentmeister/home.svg.
struct HomeIcon: View {
    private static let navy = Color(hex: 0x0E2238)
    private static let blue = Color(hex: 0x4DB8FF)

    var body: some View {
        Canvas { ctx, size in
            let k = min(size.width, size.height) / 1024
            func pt(_ x: CGFloat, _ y: CGFloat) -> CGPoint { CGPoint(x: x * k, y: y * k) }
            ctx.fill(Path(CGRect(origin: .zero, size: size)), with: .color(Self.navy))
            var house = Path()
            house.move(to: pt(512, 196))
            house.addLine(to: pt(842, 470))
            house.addQuadCurve(to: pt(842, 510), control: pt(866, 490))
            house.addLine(to: pt(790, 510))
            house.addLine(to: pt(790, 780))
            house.addQuadCurve(to: pt(742, 828), control: pt(790, 828))
            house.addLine(to: pt(282, 828))
            house.addQuadCurve(to: pt(234, 780), control: pt(234, 828))
            house.addLine(to: pt(234, 510))
            house.addLine(to: pt(182, 510))
            house.addQuadCurve(to: pt(182, 470), control: pt(158, 490))
            house.closeSubpath()
            ctx.fill(house, with: .color(Self.blue))
            var chevron = Path()
            chevron.move(to: pt(392, 570))
            chevron.addLine(to: pt(502, 660))
            chevron.addLine(to: pt(392, 750))
            ctx.stroke(chevron, with: .color(Self.navy), style: StrokeStyle(lineWidth: 64 * k, lineCap: .square, lineJoin: .miter))
            ctx.fill(Path(CGRect(x: 552 * k, y: 718 * k, width: 120 * k, height: 48 * k)), with: .color(Self.navy))
        }
    }
}
