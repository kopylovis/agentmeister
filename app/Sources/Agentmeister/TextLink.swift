import AppKit
import SwiftUI

/// Что делать со ссылкой из текста агента: превью переписки, отчет, план, заметка. Текст недоверенный: за словом «отчет»
/// может стоять что угодно, а видно только само слово. Поэтому файл здесь не открывается, а показывается в Finder, а
/// другие программы открываются после вопроса с адресом целиком. В терминале то же самое решает SwiftTerm.
enum TextLink: Equatable {
    /// Страница: в браузер, выбранный для ссылок.
    case web(URL)
    /// Файл этого Mac: выделить в Finder.
    case reveal(URL)
    /// Другая схема: спросить.
    case ask(URL)
    /// Открывать нечего: файла нет, адрес без схемы или с невидимыми знаками.
    case none

    /// Адрес длиннее в вопросе не прочитать.
    static let maxLength = 1000

    init(_ url: URL, exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) {
        guard let scheme = url.scheme?.lowercased() else { self = .none; return }
        switch scheme {
        case "http", "https": self = .web(url)
        case "file":
            // file://сервер/папка это чужой диск, а не файл этого Mac
            let local = url.host.map { $0.isEmpty || $0.lowercased() == "localhost" } ?? true
            let file = URL(fileURLWithPath: url.path)
            self = local && !url.path.isEmpty && exists(file.path) ? .reveal(file) : .none
        default:
            // в вопросе должен быть виден весь адрес
            let shown = url.absoluteString.unicodeScalars
            self = shown.count <= Self.maxLength && shown.allSatisfy { (0x21...0x7E).contains($0.value) } ? .ask(url) : .none
        }
    }

    /// Вопрос перед чужой программой. app: чем система откроет адрес.
    static func question(_ url: URL, app: String, l: L) -> Question {
        Question(title: l.t("Открыть ссылку в \(app)?", "Open the link in \(app)?"),
                 text: l.t("Ссылка из текста агента ведет не на страницу, а в другую программу:\n\n\(url.absoluteString)",
                           "This link from the agent's text goes to another app, not to a web page:\n\n\(url.absoluteString)"),
                 button: l.t("Открыть", "Open"), destructive: true)
    }

    /// Для текста, который рисует не MarkdownText: .environment(\.openURL, TextLink.action). Без этого SwiftUI отдает
    /// адрес системе как есть.
    @MainActor static var action: OpenURLAction {
        OpenURLAction { url in
            TextLink(url).open { LinkOpener.open($0, place: BrowserSettings.linkPlace, window: NSApp.keyWindow) }
            return .handled
        }
    }

    @MainActor func open(web: (URL) -> Void) {
        switch self {
        case .web(let url): web(url)
        case .reveal(let file): NSWorkspace.shared.activateFileViewerSelecting([file])
        case .ask(let url):
            guard let app = NSWorkspace.shared.urlForApplication(toOpen: url) else { return NSSound.beep() }
            let name = FileManager.default.displayName(atPath: app.path)
            Question.later {
                if Self.question(url, app: name, l: L(ProxyBrowser.shared.lang)).ask() { NSWorkspace.shared.open(url) }
            }
        case .none: NSSound.beep()
        }
    }
}
