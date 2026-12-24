import AppKit
import Combine
import SwiftTerm
import SwiftUI

/// В SwiftTerm тоже есть тип Color, а в интерфейсе нужен цвет SwiftUI
typealias Color = SwiftUI.Color

/// Что открыто в окне помимо вкладок: лист новой сессии и панель сессии. Меню приложения тоже меняет это.
@MainActor
final class UIState: ObservableObject {
    @Published var showNewSession = false
    @Published var showPalette = false
    @Published var showOnboarding = false
    /// Что нового после обновления. Пока не пусто, лист открыт, а все остальные листы окна ждут своей очереди.
    @Published var news = WhatsNew.atLaunch()
    /// Тот же лист, но сразу с историей всех версий.
    @Published var newsHistory = Demo.active && Demo.scene == "whats-new-all"

    /// Открыть «Что нового» или историю поверх главного окна. Открытый лист закрылся бы вместе с тем, что в нем набрали.
    /// openMain нужен там, где главное окно может быть закрыто: в «О программе» и в настройках.
    func showNews(history: Bool, openMain: @escaping () -> Void = {}) {
        Workspace.openSheet {
            openMain()
            Workspace.bringMainWindowForward()
            self.newsHistory = history
            self.news = Array(WhatsNew.all.prefix(1))
        }
    }

    /// Лист ждет, пока открыто «Что нового»: второй лист поверх первого SwiftUI не показывает.
    func afterNews(_ shown: Binding<Bool>) -> Binding<Bool> {
        Binding(get: { shown.wrappedValue && self.news.isEmpty }, set: { shown.wrappedValue = $0 })
    }

    func afterNews<T>(_ item: Binding<T?>) -> Binding<T?> {
        Binding(get: { self.news.isEmpty ? item.wrappedValue : nil }, set: { item.wrappedValue = $0 })
    }

    /// С какого шага открыть мастер первого запуска (agentmeister://onboarding?step=N, перезапуск ради разрешений).
    @Published var onboardingStep = 0
    @Published var showInspector = UserDefaults.standard.object(forKey: "layout.showInspector") as? Bool ?? true {
        didSet { UserDefaults.standard.set(showInspector, forKey: "layout.showInspector") }
    }
    /// Помещается ли панель сессии в окно. Считает раскладка окна (CardsLayout).
    @Published var inspectorRoom = CardsFit.Room.fits
    /// Проекты свернуты в рельсу.
    @Published var sidebarCollapsed = UserDefaults.standard.bool(forKey: "layout.sidebarCollapsed") {
        didSet { UserDefaults.standard.set(sidebarCollapsed, forKey: "layout.sidebarCollapsed") }
    }
    @Published var newSessionProject: String?
    /// Агент, с которым откроется лист New session, вместо агента по умолчанию: Ori Code, когда запуск в один
    /// клик пришел без модели. Лист сбрасывает его, когда открылся.
    @Published var newSessionAgent: LaunchSpec.Agent?
    /// Набранное в листах New session и параллельной задачи, пока вкладка с ним не открылась: Esc закрывает лист, а
    /// запрос и картинки ждут следующего открытия.
    var newSessionDraft = SheetDraft()
    var parallelDraft = SheetDraft()
    /// Лист ⌘T: агент и маршрут новой вкладки в проекте текущей.
    @Published var showNewTab = false
    /// Запуск в один клик, для которого лист ⌘T спрашивает маршрут (режим "спрашивать каждый раз").
    /// Пока он задан, лист открывает его, а не вкладку в проекте текущей.
    @Published var pendingLaunch: LaunchSpec?
    /// Для pendingLaunch просили выбрать маршрут явно: лист покажет все маршруты, а не только «спрашивать каждый раз».
    var choosingRoute = false
    /// Лист ⌘⇧B: новое окно браузера через proxy без ссылки.
    @Published var showBrowser = false
    /// Лист параллельной задачи: Claude Code в своей ветке и worktree, проект из newSessionProject.
    @Published var showParallel = false
    /// ⌘⇧T, пока открыт экран проекта или лист с полем запроса: поля с кнопкой перевода переводят свой текст.
    @Published var translateComposer = 0
    var composerShown: Bool { projectScreen != nil || showNewSession || showParallel }
    /// Путь проекта, чей экран открыт вместо терминала. Nil, когда видны вкладки.
    /// Экран проекта и превью сессии взаимоисключающие, а projectScreen = nil везде значит "вернуться к вкладкам",
    /// поэтому это убирает и превью.
    @Published var projectScreen: String? {
        didSet {
            guard !switching, sessionPreview != nil else { return }
            switching = true
            sessionPreview = nil
            switching = false
        }
    }
    /// Сессия, чье превью открыто вместо терминала: клик по закрытой сессии в боковом меню.
    @Published var sessionPreview: String? {
        didSet {
            guard !switching, sessionPreview != nil, projectScreen != nil else { return }
            switching = true
            projectScreen = nil
            switching = false
        }
    }
    private var switching = false
    /// Вместо вкладок открыт экран проекта или превью сессии.
    var screenOpen: Bool { projectScreen != nil || sessionPreview != nil }
    /// Главное окно сейчас впереди. Команды вкладок (⌘W, ⌘R) работают только тогда.
    @Published var mainKey = true
    /// Команда host-run, чей вывод открыт листом.
    @Published var hostRunOutput: HostRunTarget?
    /// Вкладка, сессию которой переименовывают.
    @Published var renaming: TerminalTab?
    /// Агент, в которого входят через диалог входа из баннера вкладки. Лист висит на окне, а не на баннере:
    /// баннер пропадает, как только вход прошел, а диалог должен показать "Вход выполнен".
    @Published var signingIn: LaunchSpec.Agent?
}

/// Черновик листа: текст и картинки к нему.
struct SheetDraft: Equatable {
    var text = ""
    var images: [URL] = []
    /// Задача бэклога, с которой открыли лист.
    var todo: TodoLink?

    /// Картинки, которых на диске уже нет (временные из буфера), в лист не возвращаются.
    func existing(_ exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> SheetDraft {
        SheetDraft(text: text, images: images.filter { exists($0.path) }, todo: todo)
    }
}

func tilde(_ path: String) -> String {
    let home = NSHomeDirectory()
    return path.hasPrefix(home) ? "~" + path.dropFirst(home.count) : path
}


// MARK: - Окно
