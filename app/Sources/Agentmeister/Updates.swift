import AppKit
import Combine
import Sparkle
import SwiftUI

/// Файл программы, каким он был при запуске. Приложение могут заменить на диске, пока оно работает (host-run install,
/// DMG поверх открытого). Тогда подпись процесса не сходится с файлом, macOS отказывает Sparkle в авторизации
/// (-60008), и тот пишет только "An error occurred while launching the installer".
struct LaunchedBinary: Equatable {
    let inode: UInt64, size: UInt64, modified: Date

    init?(path: String?) {
        guard let path, let a = try? FileManager.default.attributesOfItem(atPath: path),
              let inode = a[.systemFileNumber] as? UInt64, let size = a[.size] as? UInt64,
              let modified = a[.modificationDate] as? Date else { return nil }
        (self.inode, self.size, self.modified) = (inode, size, modified)
    }

    /// Файла нет: его, может быть, как раз меняют, об этом скажет следующая проверка.
    func replaced(at path: String?) -> Bool {
        guard let now = LaunchedBinary(path: path) else { return false }
        return now != self
    }
}

/// Обновления через Sparkle, как в tossling desktop. Работают в сборке с подписью Developer ID: в ее Info.plist
/// есть SUFeedURL, SUPublicEDKey и AgentmeisterDistribution (bundle.sh). Это релиз и сборка для себя (host-run
/// install) на Mac с сертификатом Developer ID. Sparkle предлагает только сборку новее (CFBundleVersion это время
/// сборки), поэтому сборку из main заменит лишь следующий релиз.
///
/// Sparkle сам раз в день проверяет appcast и скачивает новую версию, а мы еще проверяем при запуске. Ставит ее при
/// выходе из приложения, а не сразу: перезапуск остановил бы агентов во вкладках. Скачанную версию видно в меню
/// приложения и в меню строки меню, оттуда ее можно поставить сразу. Вкладки после перезапуска вернутся сами.
///
/// Релизы выходят по несколько в день, и скачанная версия, пока ждет выхода, устаревает. Пока она ждет, Sparkle
/// appcast не читает, поэтому при проверке мы читаем его сами: вышла версия новее, значит установщик скачанной
/// отменяется ответом "Пропустить" (так Sparkle отменяет его и сам) и качается последняя.
@MainActor
final class Updates: NSObject, ObservableObject, SPUUpdaterDelegate, SPUStandardUserDriverDelegate {
    static let shared = Updates()
    private var updater: SPUUpdater?
    private var driver: UpdateUserDriver?
    /// Скачанная версия, которая ждет выхода из приложения.
    @Published private(set) var ready: String?
    /// Ее sparkle:version (время сборки), с ним сравнивается appcast.
    private var readyBuild: String?
    /// Нажали "Перезапустить и обновить": поставить скачанную, как только Sparkle ее покажет.
    private var installing = false
    /// Устаревшая скачанная версия, ее установщик сейчас отменяется. После отмены идет проверка next.
    private var discarding: String?
    private var next: (() -> Void)?
    private var skipped = false
    private var tries = 0
    /// Ежедневная проверка Sparkle наткнулась на скачанную версию: по концу цикла смотрим appcast сами.
    private var recheck = false
    /// Чем кончилась последняя проверка, для другого Mac: окон Sparkle ему не видно.
    @Published private(set) var last = RemoteStatus.Update.State.idle
    private var found: String?
    /// Sparkle показал новую версию окном на этом Mac: дальше решает тот, кто за ним, сама она не скачается и не встанет.
    private var asking = false
    private var launched: LaunchedBinary?

    /// Приложение заменили на диске: обновиться оно сможет только после перезапуска.
    var replaced: Bool { launched?.replaced(at: Bundle.main.executablePath) ?? false }

    static var distributed: Bool {
        Bundle.main.object(forInfoDictionaryKey: "AgentmeisterDistribution") as? Bool == true
            && Bundle.main.object(forInfoDictionaryKey: "SUFeedURL") != nil
            && Bundle.main.object(forInfoDictionaryKey: "SUPublicEDKey") != nil
    }

    /// Sparkle запущен. Published: меню приложения строится раньше, чем start() в applicationDidFinishLaunching,
    /// и без уведомления пункт "Проверить обновления" так и не появлялся.
    @Published private(set) var available = false

    func start() {
        guard Self.distributed, updater == nil else { return }
        launched = LaunchedBinary(path: Bundle.main.executablePath)
        let driver = UpdateUserDriver(hostBundle: .main, delegate: self)
        driver.owner = self
        let updater = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: driver, delegate: self)
        do {
            try updater.start()
        } catch {
            NSLog("Agentmeister: Sparkle не запустился: \(error)")
            return
        }
        self.driver = driver
        self.updater = updater
        available = true
        // Sparkle проверяет через сутки после прошлой проверки, а релизы выходят чаще. Сразу после запуска
        // скачиваем последнюю, она встанет при следующем выходе. Без автозагрузки Sparkle показал бы окно
        // на каждом запуске, тогда хватит его ежедневной проверки.
        if updater.automaticallyChecksForUpdates && updater.automaticallyDownloadsUpdates {
            DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.refresh(manual: false) }
        }
    }

    /// Sparkle сам проверяет appcast раз в день. Переключатель в Настройках > Основные.
    var autoCheck: Bool {
        get { updater?.automaticallyChecksForUpdates ?? false }
        set { updater?.automaticallyChecksForUpdates = newValue; objectWillChange.send() }
    }

    /// Sparkle сам скачивает новую версию и ставит ее при выходе (SUAutomaticallyUpdate). Выключено, значит спросит.
    var autoInstall: Bool {
        get { updater?.automaticallyDownloadsUpdates ?? false }
        set { updater?.automaticallyDownloadsUpdates = newValue; objectWillChange.send() }
    }

    /// Когда Sparkle последний раз проверял обновления, для окна "О программе".
    var lastCheck: Date? { updater?.lastUpdateCheckDate }

    func check() {
        NSApp.activate()
        refresh(manual: true)
    }

    /// Проверить без окон: спросил другой Mac, а за этим может никого не быть. Новая версия скачается сама, если так
    /// стоит в настройках, иначе о ней только сообщаем.
    func checkQuietly() -> Bool {
        guard let updater else { return false }
        guard !updater.sessionInProgress, discarding == nil else { return true }
        last = .checking
        found = nil
        refresh(manual: false)
        return true
    }

    /// Для другого Mac. nil: эта сборка через Sparkle не обновляется.
    var remote: RemoteStatus.Update? {
        guard available, let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String else { return nil }
        return .init(version: version, state: last, found: found, ready: ready, auto: autoInstall && !asking)
    }

    /// Проверка кончилась, скачанной версии нет. «Найдена» при автозагрузке значит «скачивается», а качать уже некому:
    /// загрузка сорвалась или окно закрыли. Без этого другой Mac вечно показывал бы загрузку.
    nonisolated static func settled(_ state: RemoteStatus.Update.State, ready: Bool, auto: Bool, failed: Bool) -> RemoteStatus.Update.State {
        switch state {
        case .checking: return .failed
        case .found where auto && !ready: return failed ? .failed : .idle
        default: return state
        }
    }

    /// Поставить скачанную версию сейчас: приложение закроется (с вопросом, если агенты заняты) и откроется снова.
    /// Sparkle снова находит ждущий установщик и показывает версию, UpdateUserDriver отвечает "Установить".
    func installNow() {
        guard let updater, ready != nil, !updater.sessionInProgress, discarding == nil else { return }
        installing = true
        updater.checkForUpdatesInBackground()
    }

    /// Проверка. Скачанной версии нет: обычная проверка Sparkle. Есть: сначала свой взгляд в appcast, и если там
    /// версия новее, скачанная отменяется. Иначе вручную Sparkle покажет скачанную, а в фоне делать нечего.
    private func refresh(manual: Bool) {
        guard let updater, !updater.sessionInProgress, discarding == nil else {
            if manual { updater?.checkForUpdates() }
            return
        }
        guard let build = readyBuild, let feed = updater.feedURL else { plainCheck(manual: manual); return }
        Task { @MainActor in
            let latest = await Self.latestBuild(feed)
            if let latest, SUStandardVersionComparator.default.compareVersion(latest, toVersion: build) == .orderedDescending {
                discard(build) { [weak self] in self?.plainCheck(manual: manual) }
            } else if manual {
                self.updater?.checkForUpdates()
            } else if last == .checking {
                last = latest == nil ? .failed : .found
                found = latest == nil ? nil : ready
            }
        }
    }

    private func plainCheck(manual: Bool) {
        guard let updater, !updater.sessionInProgress else { return }
        if replaced {
            // отмена устаревшей версии могла дойти сюда: новой проверки не будет, ждать ее конца нечего
            discarding = nil
            next = nil
            last = Self.settled(last, ready: ready != nil, auto: updater.automaticallyDownloadsUpdates, failed: true)
            if manual { Question.later { AppDelegate.askRestart(l: L(UserDefaults.standard.string(forKey: "lastLang") ?? "en"), replaced: true) } }
            return
        }
        if manual {
            updater.checkForUpdates()
        } else if updater.automaticallyDownloadsUpdates {
            updater.checkForUpdatesInBackground()
        } else {
            updater.checkForUpdateInformation()
        }
    }

    /// Отменить установщик устаревшей версии: фоновая проверка находит его, UpdateUserDriver отвечает "Пропустить".
    private func discard(_ build: String, then check: @escaping () -> Void) {
        guard let updater, !updater.sessionInProgress else { return }
        discarding = build
        next = check
        skipped = false
        tries = 0
        updater.checkForUpdatesInBackground()
    }

    /// sparkle:version из appcast. В нем одна запись, последний релиз (release.sh).
    nonisolated private static func latestBuild(_ feed: URL) async -> String? {
        let request = URLRequest(url: feed, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let xml = String(data: data, encoding: .utf8),
              let range = xml.range(of: "(?<=<sparkle:version>)[^<]+", options: .regularExpression) else { return nil }
        let build = xml[range].trimmingCharacters(in: .whitespacesAndNewlines)
        return build.isEmpty ? nil : build
    }

    /// Sparkle показывает скачанную версию, установщик которой ждет выхода. nil: пусть покажет как обычно.
    fileprivate func waiting(_ item: SUAppcastItem, userInitiated: Bool) -> SPUUserUpdateChoice? {
        if let discarding, item.versionString == discarding {
            skipped = true
            ready = nil
            readyBuild = nil
            return .skip
        }
        ready = item.displayVersionString
        readyBuild = item.versionString
        if installing {
            installing = false
            return .install
        }
        if userInitiated { return nil }
        // Ежедневная проверка Sparkle: окно про уже скачанную версию не нужно, а вот не вышла ли новее, посмотрим.
        recheck = true
        return .dismiss
    }

    // MARK: SPUUpdaterDelegate

    /// Ежедневная проверка Sparkle идет мимо plainCheck. Скачанную версию, чей установщик уже запущен, не трогаем.
    nonisolated func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        let refuse = MainActor.assumeIsolated { replaced && ready == nil && discarding == nil }
        if refuse {
            throw NSError(domain: "Agentmeister", code: 1,
                          userInfo: [NSLocalizedDescriptionKey: "The app was replaced on disk, restart it to update"])
        }
    }

    nonisolated func updater(_ updater: SPUUpdater, willInstallUpdateOnQuit item: SUAppcastItem,
                             immediateInstallationBlock immediateInstallHandler: @escaping () -> Void) -> Bool {
        let version = item.displayVersionString
        let build = item.versionString
        return MainActor.assumeIsolated {
            ready = version
            readyBuild = build
            // нажали "Перезапустить и обновить", а установщика уже не было, и версия скачалась заново
            if installing {
                installing = false
                immediateInstallHandler()
                return true
            }
            // Цикл Sparkle не держим открытым: пока он открыт, Sparkle не читает appcast и "Проверить обновления"
            // ничего не делает. Установщик ждет выхода и без нас.
            return false
        }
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

    /// Проверка кончилась. Ответа не было: нет сети или appcast не открылся. Отменяли устаревшую версию: теперь
    /// проверка заново. Установщик выходит не мгновенно, и если Sparkle снова его нашел, повторяем.
    nonisolated func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: (any Error)?) {
        MainActor.assumeIsolated {
            installing = false
            asking = false
            if discarding != nil {
                if skipped, tries < 3 {
                    skipped = false
                    tries += 1
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.next?() }
                    return
                }
                discarding = nil
                next = nil
            }
            if recheck {
                recheck = false
                DispatchQueue.main.async { [weak self] in self?.refresh(manual: false) }
                return
            }
            last = Self.settled(last, ready: ready != nil, auto: autoInstall, failed: error != nil)
        }
    }

    /// Окно Sparkle с новой версией открылось на этом Mac.
    fileprivate func asked() { asking = true }

    // MARK: SPUStandardUserDriverDelegate

    nonisolated var supportsGentleScheduledUpdateReminders: Bool { true }
}

/// Окна Sparkle как обычно, кроме скачанной версии, что ждет выхода: про нее решает Updates.waiting.
private final class UpdateUserDriver: SPUStandardUserDriver {
    weak var owner: Updates?

    override func showUpdateFound(with appcastItem: SUAppcastItem, state: SPUUserUpdateState,
                                  reply: @escaping (SPUUserUpdateChoice) -> Void) {
        if state.stage == .installing, let choice = owner?.waiting(appcastItem, userInitiated: state.userInitiated) {
            reply(choice)
            return
        }
        owner?.asked()
        super.showUpdateFound(with: appcastItem, state: state, reply: reply)
    }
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
