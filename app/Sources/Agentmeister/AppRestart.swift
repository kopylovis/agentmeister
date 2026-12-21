import AppKit
import SwiftUI

/// Кэш, который Agentmeister и agentmeister CLI собирают заново сами: удалить его безопасно, вернется при первом
/// обращении. Итоги usage, профили браузера proxy (входы на сайты), бэкапы slim, запросы с телефона и заметки
/// уведомлений сюда не входят: это не кэш, хоть и лежит в ~/.cache.
enum AppCache {
    /// Папки внутри ~/.cache/agentmeister: индекс поиска сессий и разбор переписок для списка сессий. Итоги usage
    /// живут в ~/.local/state и сюда не входят: их стирает только «Сбросить статистику».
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
    /// replaced: приложение заменили на диске, и обновления ждут перезапуска (Updates).
    @MainActor static func askRestart(l: L, replaced: Bool = false) {
        let busy = busyTabs()
        let alert = NSAlert()
        alert.messageText = replaced ? l.t("Чтобы обновиться, перезапусти Agentmeister", "Restart Agentmeister to update")
            : l.t("Перезапустить Agentmeister?", "Restart Agentmeister?")
        var info = replaced ? l.t("Приложение заменили на диске, пока оно работало, и macOS не даст ему обновиться. После перезапуска обновления снова заработают.",
                                  "The app was replaced on disk while it was running, so macOS won't let it update. Updates work again after a restart.") + " " : ""
        info += l.t("Приложение закроется и откроется снова, вкладки и сессии вернутся.",
                       "The app quits and opens again, tabs and sessions come back.")
        if busy > 0 {
            info += " " + l.t("Агенты во вкладках (\(busy)) могут быть посреди ответа и остановятся.",
                              "Agents in \(busy) tab(s) may be mid-answer and will stop.")
        }
        alert.informativeText = info
        alert.showsSuppressionButton = !replaced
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
