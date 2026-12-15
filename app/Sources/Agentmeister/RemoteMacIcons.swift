import CryptoKit
import SwiftUI

/// Иконки проектов другого Mac. Id иконки это хеш ее PNG, поэтому картинку берем один раз, а одинаковые проекты двух
/// Mac делят одну.
@MainActor
final class RemoteMacIcons: ObservableObject {
    static let shared = RemoteMacIcons()

    @Published private(set) var images: [String: NSImage] = [:]
    private var asked: Set<String> = []

    func load(_ id: String, from session: RemoteMacSession) async {
        guard images[id] == nil, asked.insert(id).inserted else { return }
        // не пришла: связь вернется, и вид спросит снова
        defer { asked.remove(id) }
        if let dir = Demo.dir {
            images[id] = NSImage(contentsOfFile: "\(dir)/icons/\(id).png")
            return
        }
        guard let png = try? await session.icon(id), Self.id(png) == id else { return }
        images[id] = NSImage(data: png)
    }

    /// Тот же id, что дает картинке тот Mac (RemoteIcons).
    static func id(_ png: Data) -> String { SHA256.hash(data: png).prefix(8).map { String(format: "%02x", $0) }.joined() }
}

/// Иконка проекта другого Mac, без нее папка. Вид тот же, что у ProjectIconView.
struct RemoteProjectIcon: View {
    @ObservedObject private var icons = RemoteMacIcons.shared
    @ObservedObject var session: RemoteMacSession
    let icon: String?
    var size: CGFloat = 16

    var body: some View {
        Group {
            if let image = icon.flatMap({ icons.images[$0] }) {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.24, style: .continuous))
            } else {
                Image(systemName: "folder").font(.system(size: size * 0.8)).foregroundStyle(Ink.muted)
            }
        }
        .frame(width: size, height: size)
        .task(id: [icon ?? "", session.connection == .online ? "online" : ""]) {
            guard let icon, session.connection == .online else { return }
            await icons.load(icon, from: session)
        }
    }
}
