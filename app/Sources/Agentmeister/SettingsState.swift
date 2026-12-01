import Combine
import SwiftUI

/// Часть состояния Backend, которую читают окно настроек и его разделы. Backend публикует состояние после каждой
/// смены статуса сессии и после каждого опроса, пока агенты работают: меняются live, время и размер переписок.
/// Разделы, которые следили за Backend целиком, перерисовывались на каждую такую публикацию. Этот срез
/// публикуется, только когда меняется что-то из его полей. Действия (perform, refresh, doctor) разделы вызывают
/// у самого Backend через Backend.main, не подписываясь на него.
@MainActor
final class SettingsState: ObservableObject {
    static let shared = SettingsState()

    struct Slice: Equatable {
        var lang = "en"
        var langSetting: String?
        var projectsDir = ""
        var projectsDirs: [String]?
        var sessionDefaults: AppState.SessionDefaults?
        var projects: [AppState.Project] = []
        var proxy: AppState.Proxy?
        var hostRun: AppState.HostRun?
        var defaultSubscription: String?

        init() {}

        init(_ s: AppState) {
            lang = s.lang
            langSetting = s.langSetting
            projectsDir = s.projectsDir
            projectsDirs = s.projectsDirs
            sessionDefaults = s.sessionDefaults
            projects = s.projects
            proxy = s.proxy
            hostRun = s.hostRun
            defaultSubscription = s.defaultSubscription
        }
    }

    @Published private(set) var state = Slice()
    private var subscription: AnyCancellable?

    private init() {
        guard let backend = Backend.main else { return }
        state = Slice(backend.state)
        subscription = backend.$state
            .map(Slice.init)
            .removeDuplicates()
            .sink { [weak self] slice in self?.state = slice }
    }
}
