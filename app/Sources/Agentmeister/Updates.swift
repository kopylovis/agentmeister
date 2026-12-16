import AppKit
import Combine
import Sparkle
import SwiftUI

/// Обновления через Sparkle, как в tossling desktop. Работают в сборке с подписью Developer ID: в ее Info.plist
/// есть SUFeedURL, SUPublicEDKey и AgentmeisterDistribution (bundle.sh). Это релиз и сборка для себя (host-run
/// install) на Mac с сертификатом Developer ID. Sparkle предлагает только сборку новее (CFBundleVersion это время
/// сборки), поэтому сборку из main заменит лишь следующий релиз.
///
/// Sparkle сам раз в день проверяет appcast и скачивает новую версию. Ставит ее при выходе из приложения,
/// а не сразу: перезапуск остановил бы агентов во вкладках. Скачанную версию видно в меню приложения и в меню
/// строки меню, оттуда ее можно поставить сразу. Вкладки после перезапуска вернутся сами.
@MainActor
final class Updates: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    static let shared = Updates()
    private var controller: SPUStandardUpdaterController?
    /// Скачанная версия, которая ждет выхода из приложения.
    @Published private(set) var ready: String?
    private var install: (() -> Void)?
    /// Чем кончилась последняя проверка, для другого Mac: окон Sparkle ему не видно.
    @Published private(set) var last = RemoteStatus.Update.State.idle
    private var found: String?

    static var distributed: Bool {
        Bundle.main.object(forInfoDictionaryKey: "AgentmeisterDistribution") as? Bool == true
            && Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil
            && Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil
    }

    /// Sparkle запущен. Published: меню приложения строится раньше, чем start() в applicationDidFinishLaunching,
    /// и без уведомления пункт "Проверить обновления" так и не появлялся.
    @Published private(set) var available = false

    func start() {
        guard Self.distributed, controller == nil else { return }
        controller = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: self, userDriverDelegate: self)
        available = true
    }

    /// Sparkle сам проверяет appcast раз в день. Переключатель в Настройках > Основные.
    var autoCheck: Bool {
        get { controller?.updater.automaticallyChecksForUpdates ?? false }
        set { controller?.updater.automaticallyChecksForUpdates = newValue; objectWillChange.send() }
    }

    /// Sparkle сам скачивает новую версию и ставит ее при выходе (SUAutomaticallyUpdate). Выключено, значит спросит.
    var autoInstall: Bool {
        get { controller?.updater.automaticallyDownloadsUpdates ?? false }
        set { controller?.updater.automaticallyDownloadsUpdates = newValue; objectWillChange.send() }
    }

    /// Когда Sparkle последний раз проверял обновления, для окна "О программе".
    var lastCheck: Date? { controller?.updater.lastUpdateCheckDate }

    func check() {
        NSApp.activate()
        controller?.checkForUpdates(nil)
    }

    /// Проверить без окон: спросил другой Mac, а за этим может никого не быть. Новая версия скачается сама, если так
    /// стоит в настройках, иначе о ней только сообщаем.
    func checkQuietly() -> Bool {
        guard let updater = controller?.updater else { return false }
        guard ready == nil, !updater.sessionInProgress else { return true }
        last = .checking
        found = nil
        if updater.automaticallyDownloadsUpdates { updater.checkForUpdatesInBackground() } else { updater.checkForUpdateInformation() }
        return true
    }

    /// Для другого Mac. nil: эта сборка через Sparkle не обновляется.
    var remote: RemoteStatus.Update? {
        guard available, let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
        return .init(version: version, state: last, found: found, ready: ready, auto: autoInstall)
    }

    /// Поставить скачанную версию сейчас: приложение закроется (с вопросом, если агенты заняты) и откроется снова.
    func installNow() {
        install?()
    }

    // MARK: SPUUpdaterDelegate

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        MainActor.assumeIsolated {
            install = immediateInstallHandler
            ready = version
        }
        return true
    }

    nonisolated func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        let version = item.displayVersionString
        MainActor.assumeIsolated {
            found = version
            last = .found
        }
    }

    nonisolated func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        MainActor.assumeIsolated { last = .current }
    }

    /// Проверка кончилась, а ответа не было: нет сети или appcast не открылся.
    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        MainActor.assumeIsolated { if last == .checking { last = .failed } }
    }

    // MARK: SPUStandardUserDriverDelegate

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
}

/// Пункты меню приложения: проверить обновления и, когда версия скачана, поставить ее.
struct UpdateCommands: View {
    @ObservedObject var updates = Updates.shared
    let l: L

    var body: some View {
        if updates.available {
            Button(l.t("Проверить обновления…", "Check for Updates…")) { updates.check() }
            if let version = updates.ready {
                Button(l.t("Перезапустить и обновить до \(version)", "Restart to Update to \(version)")) { updates.installNow() }
            }
        }
    }
}
