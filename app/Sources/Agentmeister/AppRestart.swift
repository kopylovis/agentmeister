import AppKit
import SwiftUI

/// Кэш, который Agentmeister и agentmeister CLI собирают заново сами: удалить его безопасно, вернется при первом
/// обращении. Итоги usage, профили браузера proxy (входы на сайты), бэкапы slim, запросы с телефона и заметки
/// уведомлений сюда не входят: это не кэш, хоть и лежит в ~/.cache.
enum AppCache {
    /// Папки внутри ~/.cache/agentmeister: индекс поиска сессий и разбор переписок для списка сессий. Итоги usage
    /// (usage/) не кэш: Claude Code удаляет старые переписки, и пересчитать по ним прошлые итоги уже нельзя.
    static let rebuilt = ["sessions-index", "app-state"]

    static func paths(home: String = NSHomeDirectory(), cache: String = AppDirs.cache) -> [String] {
        let bundle = Bundle.main.bundleIdentifier ?? "com.agentmeister.app"
        return rebuilt.map { (cache as NSString).appendingPathComponent($0) }
            + [(home as NSString).appendingPathComponent("Library/Caches/" + bundle)]
    }

    /// Удаляет папки кэша. Возвращает, сколько удалось удалить.
    @discardableResult
    static func clear(paths: [String] = paths()) -> Int {
        URLCache.shared.removeAllCachedResponses()
        let fm = FileManager.default
        return paths.filter { fm.fileExists(atPath: $0) && (try? fm.removeItem(atPath: $0)) != nil }.count
    }
}

/// Пункт меню Agentmeister: перезапустить приложение, по желанию с очисткой кэша.
struct RestartCommand: View {
    let l: L

    var body: some View {
        Button(l.t("Перезапустить…", "Restart…")) { AppDelegate.askRestart(l: l) }
    }
}

extension AppDelegate {
    /// Вопрос перед перезапуском. Вкладки вернутся сами, как после обычного выхода. Если агенты посреди ответа,
    /// вопрос говорит об этом, и второго вопроса о выходе уже не будет.
    @MainActor static func askRestart(l: L) {
        let busy = busyTabs()
        let alert = NSAlert()
        alert.messageText = l.t("Перезапустить Agentmeister?", "Restart Agentmeister?")
        var info = l.t("Приложение закроется и откроется снова, вкладки и сессии вернутся.",
                       "The app quits and opens again, tabs and sessions come back.")
        if busy > 0 {
            info += " " + l.t("Агенты во вкладках (\(busy)) могут быть посреди ответа и остановятся.",
                              "Agents in \(busy) tab(s) may be mid-answer and will stop.")
        }
        alert.informativeText = info
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = l.t("Очистить кэш (индекс поиска, список сессий, кэш приложения)",
                                             "Clear the cache (search index, session list, app cache)")
        alert.suppressionButton?.state = .off
        alert.addButton(withTitle: l.t("Перезапустить", "Restart"))
        alert.addButton(withTitle: l.t("Отмена", "Cancel"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        if alert.suppressionButton?.state == .on { AppCache.clear() }
        restarting = true
        relaunch()
    }
}
