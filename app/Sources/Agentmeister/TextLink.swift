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

    /// here: текст с этого Mac. Файл из текста другого Mac лежит там, а здесь по тому же пути может быть чужой.
    init(_ url: URL, here: Bool = true, exists: (String) -> Bool = FileManager.default.fileExists(atPath:)) {
        guard let scheme = url.scheme?.lowercased() else { self = .none; return }
        switch scheme {
        case "http", "https": self = .web(url)
        case "file":
            // file://сервер/папка это чужой диск, а не файл этого Mac
            let local = url.host.map { $0.isEmpty || $0.lowercased() == "localhost" } ?? true
            let file = URL(fileURLWithPath: url.path)
            self = here && local && !url.path.isEmpty && exists(file.path) ? .reveal(file) : .none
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

/// Откуда текст: через какой выход открывать страницы из него. Его ставит вид, который показывает чужой текст, поэтому
/// ссылка из отчета идет тем же путем, что ссылка из терминала той же вкладки. Значение, а не замыкание: замыкания
/// SwiftUI не сравнивает и перерисовывал бы текст при каждом обновлении окна.
enum TextOrigin: Equatable {
    /// Этот Mac без вкладки: превью сессии. Каскад.
    case here
    /// Своя вкладка через proxy и ее подписка, nil каскад.
    case tab(subscription: String?)
    /// Другой Mac. via подписка того Mac, "" каскад.
    case mac(RemoteMac, via: String)

    var isHere: Bool { if case .mac = self { false } else { true } }

    /// Порт для страницы на этом Mac: nil у каскада по умолчанию. Подписки вкладки больше нет, и страница не
    /// открывается: через другую ее пускать нельзя.
    func port(_ proxy: AppState.Proxy?) -> (open: Bool, port: Int?) {
        guard case .tab(let subscription) = self, let proxy else { return (true, nil) }
        let port = proxy.port(for: subscription)
        return (port != nil, port)
    }

    /// Для вида с таким текстом: .environment(\.openURL, origin.action). Без этого SwiftUI отдает адрес системе как есть.
    @MainActor var action: OpenURLAction {
        OpenURLAction { url in
            open(url)
            return .handled
        }
    }

    @MainActor func open(_ url: URL) {
        TextLink(url, here: isHere).open { page in
            switch self {
            case .mac(let mac, let via):
                if RemoteLinks.web(page.absoluteString) != nil { ProxyBrowser.shared.open(page, via: via, mac: mac) }
            case .here:
                LinkOpener.open(page, place: BrowserSettings.linkPlace, window: NSApp.keyWindow)
            case .tab(let subscription):
                let exit = port(Backend.main?.state.proxy)
                guard exit.open else { return NSSound.beep() }
                LinkOpener.open(page, place: BrowserSettings.linkPlace, window: NSApp.keyWindow, port: exit.port, via: subscription)
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var textOrigin = TextOrigin.here
}

extension LaunchSpec {
    var textOrigin: TextOrigin { proxied ? .tab(subscription: subscription) : .here }
}

extension RemoteTab {
    func origin(_ mac: RemoteMac) -> TextOrigin { .mac(mac, via: browserVia) }
}
