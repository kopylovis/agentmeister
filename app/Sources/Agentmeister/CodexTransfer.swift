import AppKit

/// У открытой вкладки свой маршрут, а у сохранённой сессии маршрут выбирает Claude Code.
enum CodexTransfer {
    case tab, library, chooseRoute

    @MainActor
    func confirmed(_ destination: LaunchSpec, sessionID: String, state: AppState,
                   present: @MainActor (NSAlert) -> NSApplication.ModalResponse = { $0.runModal() }) -> LaunchSpec? {
        guard destination.claudeSession, !sessionID.isEmpty, !destination.projectPath.isEmpty else { return nil }
        let l = L(state.lang)
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = l.t("Передать контекст Codex в Claude Code?", "Share Codex context with Claude Code?")
        let context = l.t("Claude Code откроется в новой вкладке и прочитает переписку, план и сведения об изменениях файлов. Сессия Codex сохранится.",
                          "Claude Code will open in a new tab and read the conversation, plan and file change details. Your Codex session will be kept.")
        alert.informativeText = [context, network(destination, state), l.t("Рабочая папка", "Working folder") + "\n" + destination.projectPath]
            .joined(separator: "\n\n")
        let cancel = alert.addButton(withTitle: l.cancel)
        let proceed = alert.addButton(withTitle: self == .chooseRoute
                                      ? l.t("Выбрать маршрут…", "Choose Route…")
                                      : l.t("Передать в Claude Code", "Share with Claude Code"))
        cancel.keyEquivalent = "\u{1b}"
        proceed.keyEquivalent = ""
        guard present(alert) == .alertSecondButtonReturn else { return nil }
        return Self.launch(destination, sessionID: sessionID)
    }

    /// Claude Code в папке и на маршруте этой вкладки Codex.
    static func destination(_ source: LaunchSpec) -> LaunchSpec {
        LaunchSpec(projectName: source.projectName, projectPath: source.projectPath, direct: source.direct, subscription: source.subscription)
    }

    static func launch(_ destination: LaunchSpec, sessionID: String) -> LaunchSpec {
        var launch = destination
        launch.firstPrompt = "/import-codex " + sessionID
        return launch
    }

    private func network(_ spec: LaunchSpec, _ state: AppState) -> String {
        let l = L(state.lang)
        let source: String
        switch self {
        case .chooseRoute:
            return l.t("Перед запуском выберите маршрут Claude Code в следующем окне.",
                       "Choose the Claude Code route in the next window before launch.")
        case .tab:
            source = l.t("Claude Code использует маршрут этой вкладки Codex, даже если для Claude выбран другой.",
                         "Claude Code will use this Codex tab’s route even if its own default differs.")
        case .library:
            source = l.t("Claude Code использует свой маршрут по умолчанию.", "Claude Code will use its default route.")
        }
        if spec.direct { return source + "\n" + l.directWarning }
        let strict = spec.strictSandbox
            ? l.t("Строгий режим Claude включён.", "Claude strict mode is on.")
            : l.t("Строгий режим Claude выключен. Например, SSH может идти напрямую.",
                  "Claude strict mode is off. SSH can connect directly.")
        return [source, Self.route(spec, state), strict].joined(separator: "\n")
    }

    /// Через что пойдет вкладка с proxy: одной строкой для вопроса.
    static func route(_ spec: LaunchSpec, _ state: AppState) -> String {
        let l = L(state.lang), proxy = state.proxy
        let label = spec.routeLabel(l, proxy: proxy)
        if spec.subscription != nil { return l.t("Только через \(label).", "Only via \(label).") }
        if let subs = proxy?.subscriptions, subs.count == 1, proxy?.blocked != true {
            let name = [subs[0].name, proxy?.exit].compactMap { $0 }.joined(separator: " ")
            return l.t("Через proxy \(name).", "Via proxy \(name).")
        }
        if proxy?.current != nil || proxy?.blocked == true || proxy?.exit != nil {
            return l.t("Каскад подписок (сейчас \(label)).", "Proxy cascade (currently \(label)).")
        }
        return l.t("Через proxy с автоматическим выбором подписки.", "Via proxy with automatic subscription selection.")
    }
}
