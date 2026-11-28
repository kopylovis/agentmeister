import AppKit
import SwiftUI

/// Картинки в поле первого запроса. TextEditor картинку из буфера не принимает, поэтому ⌘V ловит монитор клавиш
/// приложения (AppTerminalView.handleImagePaste) и отдает файл полю, у которого сейчас фокус.
@MainActor
enum PromptPaste {
    /// Куда положить картинку. Поле ставит себя сюда, пока у него фокус, и снимает, когда фокус уходит.
    static var target: ((URL) -> Void)?
    static var owner: UUID?

    /// ⌘V в поле запроса. true, если в буфере была картинка и ее забрало поле.
    static func handle(_ event: NSEvent) -> Bool {
        guard let target, let view = event.window?.firstResponder as? NSTextView, !view.isFieldEditor else { return false }
        let board = NSPasteboard.general
        let types = board.types ?? []
        // текст из буфера важнее картинки рядом с ним: так копируют из Notes и браузера
        if !types.contains(.fileURL) && types.contains(.string) { return false }
        do {
            guard let url = try AppTerminalView.imageURL(from: board), AppTerminalView.isImageFile(url) else { return false }
            target(url)
        } catch {
            NSApp.presentError(error)
        }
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

extension View {
    /// Поле запроса с фокусом принимает картинки по ⌘V в images.
    func acceptsPastedImages(_ images: Binding<[URL]>, focused: Bool) -> some View {
        modifier(PastedImagesTarget(images: images, focused: focused))
    }
}

private struct PastedImagesTarget: ViewModifier {
    @Binding var images: [URL]
    let focused: Bool
    @State private var id = UUID()

    func body(content: Content) -> some View {
        content
            .onChange(of: focused, initial: true) { _, now in
                if now {
                    PromptPaste.owner = id
                    PromptPaste.target = { url in
                        if !images.contains(url) { images.append(url) }
                    }
                } else if PromptPaste.owner == id {
                    // фокус мог уже перейти в другое поле, тогда оно и забирает картинки
                    PromptPaste.target = nil
                }
            }
            .onDisappear {
                if PromptPaste.owner == id { PromptPaste.target = nil }
            }
    }
}
