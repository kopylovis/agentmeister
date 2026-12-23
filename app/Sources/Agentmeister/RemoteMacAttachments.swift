import AppKit
import ImageIO
import QuickLook
import SwiftUI
import UniformTypeIdentifiers

/// Файлы к запросу на другой Mac: уходят туда частями по одному, пока человек пишет, а в запрос встает их путь на том
/// Mac. У каждой вкладки свои, и смена вкладки отправку не прерывает.
@MainActor
final class RemoteAttachments: ObservableObject {
    enum State: Equatable {
        case waiting
        /// Доля от 0 до 1.
        case sending(Double)
        /// Путь на том Mac.
        case ready(String)
        /// Код отказа того Mac или своя причина, текст дает RemoteMacText.refusal.
        case failed(String)
    }

    struct Item: Identifiable, Equatable {
        let id = UUID()
        let url: URL
        var state = State.waiting
        var name: String { url.lastPathComponent }
        var isImage: Bool { UTType(filenameExtension: url.pathExtension)?.conforms(to: .image) == true }
    }

    /// Куда идут файлы: во вкладку или к первому запросу новой сессии, у которой вкладки еще нет.
    enum Place: Equatable { case tab(String), project(String) }

    @Published private(set) var items: [Item] = []
    /// Проект в листе новой сессии меняют: уже отправленные файлы при этом остаются, путь у них от проекта не зависит.
    var place: Place
    private weak var session: RemoteMacSession?
    private var current: (id: UUID, job: Task<Void, Never>)?

    /// items: файлы, с которыми от этого Mac ушли. Готовые уже лежат там, недошедшие уходят заново.
    init(session: RemoteMacSession, place: Place, items: [Item] = []) {
        self.session = session
        self.place = place
        self.items = items
        pump()
    }

    /// Забрать файлы перед уходом от того Mac: сеанс кончается, и отправка вместе с ним.
    func take() -> [Item] {
        let left = items.map { item in
            guard case .sending = item.state else { return item }
            var item = item
            item.state = .waiting
            return item
        }
        stop()
        return left
    }

    var allReady: Bool { paths.count == items.count }
    var paths: [String] { items.compactMap { if case .ready(let path) = $0.state { path } else { nil } } }

    func add(_ urls: [URL]) {
        for url in urls where url.isFileURL && !items.contains(where: { $0.url == url }) { items.append(Item(url: url)) }
        pump()
    }

    func remove(_ ids: Set<UUID>) {
        items.removeAll { ids.contains($0.id) }
        if let c = current, ids.contains(c.id) {
            c.job.cancel()
            current = nil
        }
        pump()
    }

    func retry(_ id: UUID) {
        guard let i = items.firstIndex(where: { $0.id == id }), case .failed = items[i].state else { return }
        items[i].state = .waiting
        pump()
    }

    func stop() { remove(Set(items.map(\.id))) }

    /// Следующий файл, когда прежний ушел: по одному, чтобы экран и клавиши не ждали за ними.
    private func pump() {
        guard current == nil, let next = items.first(where: { $0.state == .waiting }) else { return }
        set(next.id, .sending(0))
        current = (next.id, Task { [weak self] in
            let state = await self?.send(next)
            guard let self, self.current?.id == next.id, let state else { return }
            self.current = nil
            self.set(next.id, state)
            self.pump()
        })
    }

    private func set(_ id: UUID, _ state: State) {
        guard let i = items.firstIndex(where: { $0.id == id }) else { return }
        items[i].state = state
    }

    private func send(_ item: Item) async -> State {
        do {
            let url = item.url
            let file = try await Task.detached(priority: .userInitiated) { try Self.read(url) }.value
            guard let session else { return .failed("cut-off") }
            let path = try await session.upload(place, name: file.name, data: file.data) { [weak self] in self?.set(item.id, .sending($0)) }
            return .ready(path)
        } catch RemoteMacError.refused(let code) {
            return .failed(code)
        } catch is RemoteMacError {
            return .failed("cut-off")
        } catch {
            return .failed("unreadable")
        }
    }

    /// Имя и байты файла. Картинку, которую Claude Code по пути не приложит (HEIC, TIFF), отдаем в PNG, как и здесь.
    nonisolated static func read(_ url: URL) throws -> (name: String, data: Data) {
        let info = try url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentTypeKey])
        guard info.isRegularFile == true else { throw RemoteMacError.refused("folder") }
        guard info.fileSize ?? 0 <= RemoteUploads.maxSize else { throw RemoteMacError.refused("too-big") }
        var url = url
        if let type = info.contentType, type.conforms(to: .image), !type.conforms(to: .svg), let png = ImageFiles.attachable(url) { url = png }
        let data = try Data(contentsOf: url)
        guard !data.isEmpty else { throw RemoteMacError.refused("empty-file") }
        return (url.lastPathComponent, data)
    }

    /// Файлы или картинка из буфера. nil: вставлять надо текст.
    nonisolated static func files(in board: NSPasteboard) -> [URL]? {
        if board.types?.contains(.fileURL) == true {
            let urls = board.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
            return urls.isEmpty ? nil : urls
        }
        guard let images = ImageFiles.read(board)?.images, !images.isEmpty else { return nil }
        return images
    }

    /// Запрос с файлами: текст и после пустой строки пути, каждый с новой строки, как с телефона.
    static func compose(_ text: String, paths: [String]) -> String {
        guard !paths.isEmpty else { return text }
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return (text.isEmpty ? "" : text + "\n\n") + paths.joined(separator: "\n")
    }

    func pick(_ l: L) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.prompt = l.t("Приложить", "Attach")
        panel.begin { [weak self] response in
            if response == .OK { self?.add(panel.urls) }
        }
    }

    func demo(_ items: [Item]) { self.items = items }
}

/// Файлы над полем запроса: миниатюры картинок, сколько ушло, что не ушло и почему. Клик открывает файл в Quick Look.
struct RemoteAttachmentStrip: View {
    @ObservedObject var files: RemoteAttachments
    let l: L
    @State private var preview: URL?

    var body: some View {
        if !files.items.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                let images = files.items.filter(\.isImage), others = files.items.filter { !$0.isImage }
                if !images.isEmpty {
                    // крестик выступает за угол миниатюры
                    FlowLayout(spacing: 10) { ForEach(images) { item in tile(item) } }.padding(.top, 6)
                }
                if !others.isEmpty {
                    FlowLayout { ForEach(others) { item in chip(item) } }
                }
                // запрос не уйдет, пока такой файл не уберут или не отправят снова: причина должна быть на виду
                ForEach(files.items) { item in
                    if let why = failure(item) {
                        Text(item.name + ": " + why).font(.system(size: 12)).foregroundStyle(Ink.amber).lineLimit(2)
                    }
                }
            }
            .quickLookPreview($preview, in: files.items.map(\.url))
        }
    }

    private func tile(_ item: RemoteAttachments.Item) -> some View {
        let failure = failure(item)
        return Button { preview = item.url } label: {
            AttachmentThumbnail(url: item.url)
                .overlay {
                    if item.state == .waiting || failure != nil { Color.black.opacity(0.35) }
                    if case .sending(let part) = item.state {
                        Color.black.opacity(0.35)
                        ZStack {
                            Circle().stroke(.white.opacity(0.35), lineWidth: 3)
                            Circle().trim(from: 0, to: max(part, 0.03)).stroke(.white, style: .init(lineWidth: 3, lineCap: .round)).rotationEffect(.degrees(-90))
                        }
                        .frame(width: 24, height: 24)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(failure == nil ? Ink.hairline : Ink.amber))
        }
        .buttonStyle(.plain)
        .help(failure ?? item.name)
        .accessibilityLabel(l.t("Посмотреть \(item.name)", "Preview \(item.name)"))
        .overlay {
            if failure != nil, item.state != .failed("folder") {
                Button { files.retry(item.id) } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 13, weight: .semibold)).foregroundStyle(.white)
                        .frame(width: 26, height: 26).contentShape(Circle())
                }
                .buttonStyle(.plain)
                .help(l.t("Отправить снова", "Send again"))
                .accessibilityLabel(l.t("Отправить файл \(item.name) снова", "Send \(item.name) again"))
            }
        }
        .overlay(alignment: .topTrailing) {
            Button { files.remove([item.id]) } label: {
                Image(systemName: "xmark.circle.fill").font(.system(size: 15)).symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.7))
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .accessibilityLabel(l.t("Убрать файл \(item.name)", "Remove \(item.name)"))
        }
    }

    private func failure(_ item: RemoteAttachments.Item) -> String? {
        if case .failed(let code) = item.state { RemoteMacText.refusal(code, l) } else { nil }
    }

    private func chip(_ item: RemoteAttachments.Item) -> some View {
        let failure = failure(item)
        return HStack(spacing: 6) {
            switch item.state {
            case .waiting: ProgressView(value: 0).progressViewStyle(.circular).controlSize(.mini)
            case .sending(let part): ProgressView(value: part).progressViewStyle(.circular).controlSize(.mini)
            case .ready: Image(systemName: "doc").font(.system(size: 11))
            case .failed: Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 11))
            }
            Button { preview = item.url } label: {
                Text(item.name).lineLimit(1).truncationMode(.middle).frame(maxWidth: 200).contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(l.t("Посмотреть \(item.name)", "Preview \(item.name)"))
            if case .sending(let part) = item.state {
                Text("\(Int(part * 100))%").monospacedDigit().foregroundStyle(Ink.faint)
            }
            if failure != nil, item.state != .failed("folder") {
                Button { files.retry(item.id) } label: {
                    Image(systemName: "arrow.clockwise").font(.system(size: 10, weight: .semibold)).frame(width: 16, height: 16).contentShape(Circle())
                }
                .buttonStyle(.hoverCircle(.overlay))
                .help(l.t("Отправить снова", "Send again"))
                .accessibilityLabel(l.t("Отправить файл \(item.name) снова", "Send \(item.name) again"))
            }
            Button { files.remove([item.id]) } label: {
                Image(systemName: "xmark").font(.system(size: 9, weight: .bold)).frame(width: 16, height: 16).contentShape(Circle())
            }
            .buttonStyle(.hoverCircle(.overlay))
            .accessibilityLabel(l.t("Убрать файл \(item.name)", "Remove \(item.name)"))
        }
        .font(.system(size: 12))
        .foregroundStyle(failure == nil ? Ink.text2 : Ink.amber)
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: 26)
        .background(Capsule().fill(failure == nil ? Ink.chip : Ink.warnChip))
        .help(failure ?? item.name)
    }
}

/// Миниатюра картинки 52 на 52, как у поля первого запроса. Читается в фоне и уменьшенной: снимок экрана весит мегабайты.
private struct AttachmentThumbnail: View {
    let url: URL
    @State private var image: CGImage?

    var body: some View {
        Group {
            if let image {
                Image(decorative: image, scale: 2).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "photo").foregroundStyle(Ink.muted)
            }
        }
        .frame(width: 52, height: 52)
        .background(Ink.chip)
        .task(id: url) {
            let url = url
            image = await Task.detached(priority: .userInitiated) { ImageFiles.thumbnail(url, side: 156) }.value
        }
    }
}
