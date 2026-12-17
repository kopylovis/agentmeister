import AppKit
import OSLog
import SwiftUI
import UniformTypeIdentifiers

/// Картинки в поле первого запроса. TextEditor картинку из буфера не принимает, поэтому ⌘V ловит монитор клавиш
/// приложения (AppTerminalView.handleImagePaste) и отдает файл полю, в котором сейчас курсор.
///
/// Поле узнаем по месту, а не по @FocusState: на macOS 27 SwiftUI не всегда переводит FocusState в true, когда
/// в TextEditor кликают мышью, и первым респондером стоит общий редактор поля SwiftUI, а не NSTextView самого
/// поля. Поэтому каждое поле держит под собой пустой NSView, и ⌘V ищет поле, на которое попадает редактор с курсором.
@MainActor
enum PromptPaste {
    struct Field {
        weak var anchor: NSView?
        let add: (URL) -> Void
        /// Поле берет любые файлы, а не только картинки.
        var files: (([URL]) -> Void)?
    }

    static var fields: [UUID: Field] = [:]

    /// Поле, в котором сейчас курсор: в том же окне и пересекается с первым респондером.
    static func field(for window: NSWindow?) -> Field? {
        guard let window, let responder = window.firstResponder as? NSTextView else { return nil }
        let rect = responder.convert(responder.visibleRect, to: nil)
        return fields.values.first { field in
            guard let anchor = field.anchor, anchor.window === window else { return false }
            return anchor.convert(anchor.bounds, to: nil).intersects(rect)
        }
    }

    /// ⌘V в поле запроса. true, если в буфере была картинка и ее забрало поле.
    private static let log = Logger(subsystem: "com.agentmeister.app", category: "paste")

    static func handle(_ event: NSEvent) -> Bool {
        let board = NSPasteboard.general
        let types = board.types ?? []
        guard let field = field(for: event.window) else {
            // картинка в буфере, а поле не нашлось: в логе видно, что держало курсор
            // (log show --last 5m --predicate 'subsystem == "com.agentmeister.app"')
            if !fields.isEmpty, types.contains(where: { UTType($0.rawValue)?.conforms(to: .image) == true }) {
                let responder = event.window?.firstResponder.map { String(describing: type(of: $0)) } ?? "nil"
                log.notice("⌘V with an image but no prompt field under \(responder, privacy: .public), \(fields.count) fields")
            }
            return false
        }
        if let files = field.files {
            guard let urls = RemoteAttachments.files(in: board) else { return false }
            files(urls)
            return true
        }
        // текст из буфера (и буфер без картинок) вставляет само поле
        guard let pasted = ImageFiles.read(board) else { return false }
        pasted.images.forEach(field.add)
        ImageFiles.showError(pasted, window: event.window)
        return true
    }
}

/// Миниатюры вставленных картинок под полем запроса. Крестик убирает картинку, клик открывает ее в Просмотре.
struct PromptImageStrip: View {
    @Binding var images: [URL]
    let l: L

    var body: some View {
        if !images.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(images, id: \.self) { url in
                        thumbnail(url)
                    }
                }
                .padding(.top, 6)
                .padding(.trailing, 6)
            }
        }
    }

    private func thumbnail(_ url: URL) -> some View {
        Button { NSWorkspace.shared.open(url) } label: {
            Group {
                if let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().aspectRatio(contentMode: .fill)
                } else {
                    Image(systemName: "photo").foregroundStyle(Ink.muted)
                }
            }
            .frame(width: 52, height: 52)
            .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(Ink.hairline))
        }
        .buttonStyle(.plain)
        .help(url.lastPathComponent)
        .overlay(alignment: .topTrailing) {
            Button { images.removeAll { $0 == url } } label: {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: 15))
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, .black.opacity(0.7))
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .help(l.t("Убрать картинку", "Remove the image"))
        }
    }
}

/// Капсула над полем первого запроса.
struct PromptToolButton: View {
    let title: String
    let icon: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                Text(title)
            }
            .font(.system(size: 12))
            .foregroundStyle(Ink.text2)
            .padding(.horizontal, 11)
            .frame(height: 26)
            .background(Capsule().fill(Ink.chip))
            .contentShape(Capsule())
        }
        .buttonStyle(.hoverCapsule(.overlay))
        .fixedSize()
    }
}

/// Кнопка над полем запроса: выбрать картинки в Finder. То же, что ⌘V, для файлов, которых нет в буфере.
struct PromptAttachButton: View {
    @Binding var images: [URL]
    let l: L

    var body: some View {
        PromptToolButton(title: l.t("Картинка", "Image"), icon: "paperclip", action: pick)
        .help(l.t("Приложить картинку к первому запросу. Можно и вставить ее из буфера по ⌘V",
                  "Attach an image to the first prompt. You can also paste one with ⌘V"))
    }

    private func pick() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        // любые картинки: чего нет у Claude Code, ImageFiles переводит в PNG
        panel.allowedContentTypes = [.image]
        panel.prompt = l.t("Приложить", "Attach")
        panel.begin { response in
            guard response == .OK else { return }
            let picked = ImageFiles.read(files: panel.urls)
            for url in picked.images where !images.contains(url) {
                images.append(url)
            }
            ImageFiles.showError(picked)
        }
    }
}

extension View {
    /// Поле запроса принимает картинки по ⌘V в images, пока в нем курсор.
    func acceptsPastedImages(_ images: Binding<[URL]>, enabled: Bool = true) -> some View {
        modifier(PastedImagesTarget(images: images, enabled: enabled))
    }
}

extension View {
    /// Поле запроса принимает по ⌘V любые файлы.
    func acceptsPastedFiles(_ add: @escaping ([URL]) -> Void) -> some View { modifier(PastedFilesTarget(add: add)) }
}

private struct PastedFilesTarget: ViewModifier {
    let add: ([URL]) -> Void
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .background(PasteAnchor { anchor in PromptPaste.fields[id] = anchor.map { .init(anchor: $0, add: { _ in }, files: add) } })
            .onDisappear { PromptPaste.fields[id] = nil }
    }
}

private struct PastedImagesTarget: ViewModifier {
    @Binding var images: [URL]
    let enabled: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .background(PasteAnchor { anchor in
                if enabled, let anchor {
                    PromptPaste.fields[id] = .init(anchor: anchor) { url in
                        if !images.contains(url) { images.append(url) }
                    }
                } else {
                    PromptPaste.fields[id] = nil
                }
            }.id(enabled))
            .onDisappear { PromptPaste.fields[id] = nil }
    }
}

/// Пустой NSView на месте поля: по нему PromptPaste узнает, в какое поле вставляют.
private struct PasteAnchor: NSViewRepresentable {
    let update: (NSView?) -> Void

    func makeNSView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.onWindow = update
        return view
    }

    func updateNSView(_ view: AnchorView, context: Context) {
        view.onWindow = update
        update(view.window == nil ? nil : view)
    }

    final class AnchorView: NSView {
        var onWindow: ((NSView?) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            onWindow?(window == nil ? nil : self)
        }

        // клики идут в поле под ним
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}
