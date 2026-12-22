import AppKit
import SwiftTerm
import SwiftUI

/// Переключатель в заголовке карточки, как role="switch" в макете.
struct HeaderSwitch: View {
    let label: String
    let on: Bool
    let set: (Bool) -> Void

    var body: some View {
        Toggle(label, isOn: Binding(get: { on }, set: set))
            .toggleStyle(.switch)
            .labelsHidden()
            .accessibilityLabel(label)
    }
}

// MARK: - Режимы

/// Режимы по макету MasterDetail.dc.html: слева список режимов с точкой состояния и строкой из настоящих данных,
/// справа выбранный режим с описанием, переключателем и его настройками. Выбор помнится в modes.selected.
struct ModesPane: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @EnvironmentObject var workspace: Workspace
    let data: SettingsData?
    let reload: () async -> Void
    @AppStorage("modes.selected") private var selected = "guard"
    @State private var test = "git push --force origin main"
    @State private var newSecret = ""
    @State private var result: GuardTest?
    @State private var orKey = ""
    @State private var keyNote: (String, Bool)?

    static let order = ["guard", "humanize", "translate", "buildlog", "lid"]

    var l: L { L(settings.state.lang) }
    private var info: SettingsData.ModesInfo? { data?.modesInfo }

    private func run(_ args: [String]) {
        Task {
            _ = await backend.perform(args)
            await reload()
        }
    }

    private func isOn(_ name: String) -> Bool {
        name == "guard" ? data?.modes?["guard"] ?? data?.guard?.on ?? false : data?.modes?[name] ?? false
    }

    var body: some View {
        PaneTitle(l.modes)
        if data?.modes != nil {
            let current = Self.order.contains(selected) ? selected : "guard"
            HStack(alignment: .top, spacing: 16) {
                // в окне 1040 pt справа остается около 480 pt: этого хватает полю ключа с двумя кнопками
                modeList(current).frame(width: 264)
                detail(current).frame(maxWidth: .infinity, alignment: .topLeading)
            }
        } else {
            ProgressView()
        }
    }

    // MARK: Список

    private func modeList(_ current: String) -> some View {
        VStack(spacing: 2) {
            ForEach(Self.order, id: \.self) { name in
                let on = isOn(name)
                let picked = name == current
                Button {
                    selected = name
                } label: {
                    HStack(spacing: 12) {
                        Circle()
                            .fill(on ? (picked ? Color.white : Ink.tealDot) : Color.clear)
                            .overlay(Circle().strokeBorder(on ? Color.clear : (picked ? Color.white.opacity(0.85) : Ink.dotOff), lineWidth: 1.5))
                            .frame(width: 8, height: 8)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(name)
                                .font(.system(size: 13, weight: .semibold))
                                .foregroundStyle(picked ? Color.white : Ink.text)
                            Text(status(name))
                                .font(.system(size: 11.5))
                                .foregroundStyle(picked ? Color.white.opacity(0.85) : Ink.muted)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer(minLength: 0)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(picked ? Color.accentColor : Color.clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.hover(10))
                .help(status(name))
                .accessibilityLabel(name + ", " + (on ? l.t("включен", "on") : l.t("выключен", "off")) + ", " + status(name))
                .accessibilityAddTraits(picked ? .isSelected : [])
            }
        }
        .padding(6)
        .glassEffect(.regular, in: .rect(cornerRadius: 16))
        .accessibilityElement(children: .contain)
        .accessibilityLabel(l.modes)
    }

    /// Строка под именем режима. Только то, что есть в данных настроек: правила, журналы, пороги, готовность.
    private func status(_ name: String) -> String {
        switch name {
        case "guard":
            guard let g = data?.guard else { return "" }
            let on = g.rules.filter(\.on).count
            let rules = l.t("\(on) из \(g.rules.count) правил", "\(on) of \(g.rules.count) rules")
            guard let hit = g.lastHit else { return rules }
            let when = Date().timeIntervalSince1970 - hit < 60 ? l.t("только что", "just now") : l.agoLong(hit)
            return rules + l.t(", сработал ", ", last hit ") + when
        case "humanize":
            return l.t("текст агента, но не код", "replies, commits, PRs and docs")
        case "translate":
            let key = ShortcutStore.shared.label(.translateInput)
            if info?.translateKey == nil { return l.t("\(key), нет ключа", "\(key), no key") }
            return key + " · " + providerName(info?.translateProvider)
                + (info?.translateMedianMs.map { l.t(", медиана ", ", median ") + duration($0) } ?? "")
        case "buildlog":
            return l.t("больше \(info?.buildlogLines ?? 200) строк или \(info?.buildlogKB ?? 20) КБ", "over \(info?.buildlogLines ?? 200) lines or \(info?.buildlogKB ?? 20) KB")
        case "lid":
            if !(info?.lidReady ?? false) { return l.t("нужна настройка", "needs setup") }
            return isOn("lid") ? l.t("готов", "ready") : l.t("выключен, готов к включению", "off, ready to turn on")
        default:
            return ""
        }
    }

    private func providerName(_ id: String?) -> String { id == "google" ? "Google AI Studio" : "OpenRouter" }

    private func duration(_ ms: Int) -> String {
        guard ms >= 1000 else { return l.t("\(ms) мс", "\(ms) ms") }
        let s = String(format: "%.1f", locale: l.locale, Double(ms) / 1000)
        return s + l.t(" с", " s")
    }

    // MARK: Панель режима

    private func detail(_ name: String) -> some View {
        GlassSection(spacing: 18) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    Text(name).font(.system(size: 20, weight: .semibold))
                    Text(description(name))
                        .font(.system(size: 13))
                        .foregroundStyle(Ink.text2)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
                // без правила sudoers lid on спросил бы пароль, а здесь нет терминала: сначала "Настроить"
                let locked = name == "lid" && !(info?.lidReady ?? false)
                // у translate главное ⌘⇧T, он работает без переключателя: переключатель стал флажком автоперевода в панели
                if name != "translate" {
                    HeaderSwitch(label: name, on: isOn(name)) { run([name, $0 ? "on" : "off"]) }
                        .disabled(locked)
                        .help(locked ? l.t("Сначала настрой lid", "Set lid up first") : "")
                }
            }
            switch name {
            case "guard": guardPanel
            case "humanize": humanizePanel
            case "translate": translatePanel
            case "buildlog": buildlogPanel
            default: lidPanel
            }
        }
    }

    private func description(_ name: String) -> String {
        switch name {
        case "guard":
            return l.t("Перед рискованным вызовом Codex просит подтверждение в чате. Claude Code использует свои разрешения, а в режиме auto тоже спрашивает в чате.",
                       "Codex asks for confirmation in chat before a risky call. Claude Code uses its permission prompt and asks in chat in auto mode.")
        case "humanize":
            return l.t("Правила письма без примет нейросети для Claude Code и Codex. Касаются ответов, коммитов, PR и документации, но не самого кода.",
                       "Writing rules without AI tells for Claude Code and Codex. They cover replies, commits, PRs and docs, not the code itself.")
        case "translate":
            let key = ShortcutStore.shared.label(.translateInput)
            return l.t("\(key) во вкладке Claude Code или Codex переводит строку ввода на английский прямо на месте, через OpenRouter или Google AI Studio. Перевод видно до отправки, агент получает только английский и отвечает на твоем языке. Картинки остаются, Esc отменяет. Слэш-команды и все, что похоже на ключи, токены и ссылки proxy, не отправляются.",
                       "\(key) in a Claude Code or Codex tab translates the input line to English in place, through OpenRouter or Google AI Studio. You see the translation before sending, the agent gets English only and replies in your language. Images stay, Esc cancels. Slash commands and anything that looks like keys, tokens or proxy links are not sent.")
        case "buildlog":
            return l.t("Claude Code и Codex получают ошибки и итог сборки вместе с путем к полному логу. В Codex команда сборки возвращает свой код завершения.",
                       "Claude Code and Codex receive build errors and a summary with the path to the full log. In Codex the build keeps its exit code.")
        default:
            let grace = info?.lidGraceMin ?? 2, battery = info?.lidBattery ?? 15
            return l.t("Работает вместе с кнопкой \"Не спать\" на вкладке сессии. Кнопка не дает Mac уснуть, пока крышка открыта, а lid держит его и с закрытой крышкой. Отпускает через \(grace) мин после последней такой сессии или при \(battery)% батареи.",
                       "Works together with the Stay awake button on a session tab. The button keeps the Mac from sleeping while the lid is open, and lid keeps it awake with the lid closed too. Lets go \(grace) min after the last such session or at \(battery)% battery.")
        }
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).font(.system(size: 13)).foregroundStyle(Ink.muted).gridColumnAlignment(.leading)
    }

    private func sectionTitle(_ text: String) -> some View {
        Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted)
    }

    /// Подпись журнала и ссылка на файл справа, как "Last messages ... Open log" в макете.
    private func logHeader(_ title: String, path: String?) -> some View {
        HStack(alignment: .firstTextBaseline) {
            sectionTitle(title)
            Spacer(minLength: 8)
            if let path {
                Button(l.t("Открыть журнал", "Open log")) { NSWorkspace.shared.open(URL(fileURLWithPath: path)) }
                    .buttonStyle(.textLink)
                    .font(.system(size: 12))
                    .help(tilde(path))
            }
        }
    }

    private func rawLog(_ lines: [String]) -> some View {
        Text(lines.joined(separator: "\n"))
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Ink.text2)
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Ink.card))
    }

    /// Таблица журнала: заголовки колонок, строки через тонкую линию. Последняя колонка забирает остаток ширины.
    private func logTable(_ heads: [String], _ rows: [[(String, Color)]]) -> some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 14, verticalSpacing: 6) {
            GridRow {
                ForEach(Array(heads.enumerated()), id: \.offset) { _, head in
                    Text(head).foregroundStyle(Ink.faint)
                }
            }
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                Divider().overlay(Ink.hairline)
                GridRow {
                    ForEach(Array(row.enumerated()), id: \.offset) { i, cell in
                        // последняя колонка обычным шрифтом и в две строки: итог перевода и вызов guard бывают длинными
                        let last = i == row.count - 1
                        Text(cell.0)
                            .font(last ? .system(size: 12) : nil)
                            .foregroundStyle(cell.1)
                            .lineLimit(last ? 2 : 1)
                            .truncationMode(last ? .tail : .middle)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(cell.0)
                            .frame(maxWidth: last ? .infinity : nil, alignment: .leading)
                    }
                }
            }
        }
        .font(.system(size: 12, design: .monospaced))
        .textSelection(.enabled)
    }

    // MARK: guard

    @ViewBuilder private var guardPanel: some View {
        if let g = data?.guard {
            VStack(alignment: .leading, spacing: 8) {
                sectionTitle(l.t("Правила", "Rules"))
                ForEach(g.rules) { rule in
                    HStack(alignment: .top, spacing: 12) {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(rule.id).font(.system(size: 12, weight: .bold, design: .monospaced))
                            Text(l.en ? (rule.textEn ?? rule.text) : rule.text)
                                .font(.system(size: 12)).foregroundStyle(Ink.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        HeaderSwitch(label: rule.id, on: rule.on) { run(["guard", $0 ? "unskip" : "skip", rule.id]) }
                            .disabled(!isOn("guard"))
                    }
                    .padding(12)
                    .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
                }
            }
            if let own = g.secrets {
                VStack(alignment: .leading, spacing: 8) {
                    sectionTitle(l.t("Свои секреты", "Your secrets"))
                    Text(l.t("Вдобавок к встроенным. Маска без / сверяется с именем файла, с / с путем, / в конце берет всю папку.",
                             "On top of the built-in ones. A mask without / matches the file name, with / the path, a trailing / takes the whole folder."))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    if !own.isEmpty {
                        FlowChips(items: own) { run(["guard", "secret", "remove", $0]) }
                    }
                    HStack {
                        TextField("*.tfvars, ~/.kube/config, ~/.config/gcloud/", text: $newSecret)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .onSubmit(addSecret)
                            .accessibilityLabel(l.t("Маска секрета", "Secret mask"))
                        Button(l.t("Добавить", "Add"), action: addSecret)
                            .buttonStyle(PillStyle(small: true))
                            .disabled(newSecret.trimmingCharacters(in: .whitespaces).isEmpty)
                    }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                sectionTitle(l.t("Проверить команду", "Test a command"))
                HStack {
                    TextField("", text: $test)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit(check)
                        .accessibilityLabel(l.t("Команда для проверки", "Command to test"))
                    Button(l.t("Проверить", "Test"), action: check)
                        .buttonStyle(PillStyle(small: true))
                }
                if let result {
                    Text(describe(result))
                        .font(.system(size: 12))
                        .foregroundStyle(result.rule == nil ? Ink.teal : Ink.amber)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            VStack(alignment: .leading, spacing: 8) {
                logHeader(l.t("Последние срабатывания", "Recent hits"), path: g.logPath)
                let lines = g.log ?? []
                let rows = lines.compactMap(GuardLine.init)
                if lines.isEmpty {
                    Text(l.t("пока не было", "none yet")).font(.system(size: 12)).foregroundStyle(Ink.faint)
                } else if rows.count == lines.count {
                    logTable([l.t("время", "time"), l.t("что", "action"), l.t("правило", "rule"), l.t("вызов", "call")],
                             rows.reversed().map { r in
                                 [(r.time, Ink.text2), (r.action, r.action == "allow" ? Ink.teal : r.action == "error" ? Ink.red : Ink.amber),
                                  (r.rule, Ink.text), (r.what, Ink.muted)]
                             })
                } else {
                    rawLog(lines)
                }
            }
        }
    }

    private func addSecret() {
        let masks = Self.masks(newSecret)
        guard !masks.isEmpty else { return }
        newSecret = ""
        Task {
            var failed: [String] = []
            for mask in masks {
                if !(await backend.perform(["guard", "secret", "add", mask])) { failed.append(mask) }
            }
            // маски, которые не добавились, возвращаются в поле: иначе их пришлось бы набирать заново
            if !failed.isEmpty, newSecret.isEmpty { newSecret = failed.joined(separator: ", ") }
            await reload()
        }
    }

    /// Маски из поля. Пример в нем через запятую, поэтому и вводить можно несколько сразу.
    static func masks(_ text: String) -> [String] {
        text.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    private func check() {
        let command = test
        // проверяем как будто из проекта, иначе относительный rm -r выглядит как удаление в корне диска
        let cwd = workspace.current?.spec.projectPath ?? settings.state.projectsDir
        Task { result = await Backend.json(["app-state", "guard-test", "--cwd", cwd.isEmpty ? NSHomeDirectory() : cwd, command]) }
    }

    private func describe(_ r: GuardTest) -> String {
        guard let rule = r.rule else { return l.t("Пропустит", "Will let it through") }
        let head = r.off == true ? l.t("Правило \(rule) выключено, пропустит", "Rule \(rule) is off, will let it through")
                                 : l.t("Спросит, правило \(rule)", "Will ask, rule \(rule)")
        return head + (r.why.map { ", " + $0 } ?? "")
    }

    // MARK: humanize

    @ViewBuilder private var humanizePanel: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 12) {
            GridRow {
                fieldLabel(l.t("Агенты", "Agents"))
                Text("Claude Code, Codex")
                    // одна растягиваемая ячейка отдает колонке значений всю ширину, иначе Grid делит ее поровну
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                fieldLabel(l.t("Касается", "Covers"))
                Text(l.t("ответов, коммитов, PR и документации", "replies, commits, PRs and docs"))
            }
            GridRow {
                fieldLabel(l.t("Не касается", "Leaves alone"))
                Text(l.t("самого кода", "the code itself"))
            }
            GridRow {
                fieldLabel(l.t("В сессии", "In a session"))
                Text(l.t("/humanize переключает, есть on, off и status", "/humanize toggles it, also on, off and status"))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.system(size: 13))
        if let on = info?.humanizeTypography {
            SettingsRow(l.t("Строгая типографика", "Strict typography"),
                        l.t("Только прямые кавычки, без буквы е с точками, без двоеточий посреди фразы. Строже обычной русской типографики, поэтому отдельно.",
                            "Straight quotes only, no letter ё, no colons mid-sentence. Stricter than usual typography, so it's separate.")) {
                HeaderSwitch(label: l.t("Строгая типографика", "Strict typography"), on: on) { run(["humanize", "typography", $0 ? "on" : "off"]) }
            }
        }
    }

    // MARK: translate

    /// Ключ здесь только вводится: панель показывает, сохранен ли он, но не сам ключ и не его часть.
    @ViewBuilder private var translatePanel: some View {
        let provider = info?.translateProvider ?? "openrouter"
        let google = provider == "google"
        let name = providerName(provider)
        let source = info?.translateKey
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 12) {
            GridRow {
                fieldLabel(l.t("Провайдер", "Provider"))
                SegmentedCapsule(selection: Binding(get: { provider }, set: { run(["translate", "provider", $0]) }),
                                 options: [("openrouter", "OpenRouter", nil), ("google", "Google AI Studio", nil)])
                    .frame(maxWidth: 340)
            }
            GridRow {
                fieldLabel(l.t("Ключ", "Key"))
                VStack(alignment: .leading, spacing: 8) {
                    Text(source == "file" ? l.t("сохранен", "saved")
                         : source == "env" ? l.t("из переменной окружения", "from the environment")
                         : l.t("нет, без него перевод не работает", "none, nothing is translated without it"))
                        .foregroundStyle(source == nil ? Ink.amber : Ink.teal)
                    HStack(spacing: 8) {
                        SecureField(google ? "AQ.… / AIza…" : "sk-or-v1-…", text: $orKey)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 12, design: .monospaced))
                            .onSubmit(saveKey)
                            .accessibilityLabel(l.t("Ключ \(name)", "\(name) key"))
                        Button(l.t("Сохранить", "Save"), action: saveKey)
                            .buttonStyle(PillStyle(small: true))
                            .disabled(orKey.trimmingCharacters(in: .whitespaces).isEmpty)
                        if source == "file" {
                            Button(l.t("Удалить", "Remove")) { run(["translate", "key", "rm", provider]) }
                                .buttonStyle(PillStyle(small: true))
                        }
                    }
                    if let keyNote {
                        Text(keyNote.0).font(.system(size: 12)).foregroundStyle(keyNote.1 ? Ink.teal : Ink.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            GridRow {
                fieldLabel(l.t("Клавиша", "Shortcut"))
                Text(l.t("\(ShortcutStore.shared.label(.translateInput)), меняется в разделе \"Горячие клавиши\"",
                         "\(ShortcutStore.shared.label(.translateInput)), change it under Shortcuts"))
                    .foregroundStyle(Ink.text)
            }
            if let model = info?.translateModel {
                GridRow {
                    fieldLabel(l.t("Модель", "Model"))
                    VStack(alignment: .leading, spacing: 4) {
                        CommitField(value: model, placeholder: model) { run(["translate", "model", $0.isEmpty ? "default" : $0]) }
                            .frame(maxWidth: 280)
                        Text(l.t("Пустое поле возвращает модель по умолчанию. Это agentmeister translate model.",
                                 "An empty field brings back the default model. Same as agentmeister translate model."))
                            .font(.system(size: 11)).foregroundStyle(Ink.faint)
                    }
                }
            }
            GridRow {
                fieldLabel(l.t("Языки", "Languages"))
                Text(l.t("кириллица, CJK, арабский, иврит и другие нелатинские письменности. Текст латиницей (немецкий, испанский, польский) уходит агенту как есть.",
                         "Cyrillic, CJK, Arabic, Hebrew and other non-Latin scripts. Text in Latin script (German, Spanish, Polish) goes to the agent as is."))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                fieldLabel(l.t("Запасной", "Fallback"))
                let other = providerName(google ? "openrouter" : "google")
                Text(info?.translateFallback.map { l.t("\(providerName($0)), когда \(name) ошибается или опаздывает",
                                                       "\(providerName($0)), when \(name) fails or is late") }
                     ?? l.t("нет, появится с ключом \(other)", "none, a saved \(other) key adds one"))
                    .foregroundStyle(info?.translateFallback == nil ? Ink.muted : Ink.text)
                    .fixedSize(horizontal: false, vertical: true)
                    // без растяжения Grid меряет текст в две строки и оставляет над ним пустое место
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .font(.system(size: 13))
        VStack(alignment: .leading, spacing: 4) {
            Toggle(l.t("Добавлять перевод к сообщениям без \(ShortcutStore.shared.label(.translateInput))",
                       "Add a translation to messages sent without \(ShortcutStore.shared.label(.translateInput))"),
                   isOn: Binding(get: { isOn("translate") }, set: { run(["translate", $0 ? "on" : "off"]) }))
                .toggleStyle(.checkbox)
                .font(.system(size: 13))
            Text(l.t("Для iTerm2 и сообщений, отправленных без перевода. Хук не может заменить сообщение, поэтому агент видит и оригинал, и перевод, и токенов уходит немного больше.",
                     "For iTerm2 and messages sent untranslated. A hook can't replace the message, so the agent sees both the original and the translation, which costs a few more tokens."))
                .font(.system(size: 12))
                .foregroundStyle(Ink.muted)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.leading, 20)
        }
        if google {
            Text(l.t("Бесплатно в пределах лимитов, но Google может брать запросы для улучшения моделей. Там, где Gemini API недоступен (например, в России), отвечает только через proxy. Временами думает 7-15 секунд, тогда при сохраненном ключе OpenRouter переводит он.",
                     "Free within limits, but Google may use requests to improve its models. Where the Gemini API isn't available (Russia, for example), it answers only through the proxy. It sometimes takes 7-15 seconds, and then OpenRouter translates if its key is saved."))
                .font(.system(size: 12))
                .foregroundStyle(Ink.warn)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12).fill(Ink.warnChip))
        }
        let lines = info?.translateLog ?? []
        if !lines.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                logHeader(l.t("Последние сообщения, текст не хранится", "Last messages, no text is stored"), path: info?.translateLogPath)
                let rows = lines.compactMap(TranslateLine.init)
                if rows.count == lines.count {
                    logTable([l.t("время", "time"), l.t("знаков", "chars"), l.t("мс", "ms"), l.t("итог", "result")],
                             rows.reversed().map { r in
                                 [(r.shortTime, Ink.text2), (String(r.chars), Ink.text2), (r.ms.map(String.init) ?? "-", Ink.text2),
                                  (r.result(l), r.ok ? Ink.teal : r.failed ? Ink.red : r.skipped ? Ink.amber : Ink.text)]
                             })
                } else {
                    rawLog(lines)
                }
            }
        }
    }

    private func saveKey() {
        let key = orKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return }
        Task {
            let r = await Task.detached(priority: .userInitiated) { Backend.runWithInput(["translate", "key"], input: key) }.value
            if r.ok { orKey = "" }
            keyNote = (r.ok ? l.t("Ключ сохранен", "Key saved") : r.text, r.ok)
            await reload()
        }
    }

    // MARK: buildlog

    @ViewBuilder private var buildlogPanel: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 12) {
            GridRow {
                fieldLabel(l.t("Команды", "Commands"))
                Text("xcodebuild, swift build/test, npm, pnpm, yarn, pytest, make, Gradle")
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let info {
                GridRow {
                    fieldLabel(l.t("Выжимка", "Digest"))
                    HStack(spacing: 8) {
                        Text(l.t("вывод длиннее", "output over")).fixedSize()
                        NumberField(value: info.buildlogLines) { run(["buildlog", "lines", String($0)]) }
                        Text(l.t("строк", "lines")).fixedSize()
                    }
                }
                GridRow {
                    Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                    HStack(spacing: 8) {
                        Text(l.t("или больше", "or over")).fixedSize()
                        NumberField(value: info.buildlogKB ?? 20) { run(["buildlog", "kb", String($0)]) }
                        Text(l.t("КБ", "KB")).fixedSize()
                    }
                }
                GridRow {
                    fieldLabel(l.t("Полные логи", "Full logs"))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(l.t("хранятся", "kept for")).fixedSize()
                            NumberField(value: info.buildlogDays) { run(["buildlog", "days", String($0)]) }
                            Text(l.t("дней", "days")).fixedSize()
                        }
                        Button(tilde(info.buildlogDir) + "/") { NSWorkspace.shared.open(URL(fileURLWithPath: info.buildlogDir)) }
                            .buttonStyle(.textLink)
                            .font(.system(size: 12, design: .monospaced))
                    }
                }
            }
        }
        .font(.system(size: 13))
        Note(text: l.t("Упавшая сборка тоже приходит выжимкой, и Claude Code пишет, что команда упала. Код возврата при этом теряется.",
                       "A failed build also comes as a digest, and Claude Code is told the command failed. The exit code itself is lost."))
    }

    // MARK: lid

    @ViewBuilder private var lidPanel: some View {
        let ready = info?.lidReady ?? false
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 16, verticalSpacing: 12) {
            GridRow {
                fieldLabel(l.t("Состояние", "Status"))
                Text(ready ? l.t("готов, pmset работает без пароля", "ready, pmset runs without a password")
                           : l.t("не настроен, pmset нужен пароль администратора", "not set up, pmset needs an administrator password"))
                    .foregroundStyle(ready ? Ink.teal : Ink.amber)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                fieldLabel(l.t("Держит", "Holds"))
                Text(l.t("вкладки с \"Не спать\" и сессии agentmeister -k", "tabs with Stay awake and agentmeister -k sessions"))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            GridRow {
                fieldLabel(l.t("Отпускает", "Lets go"))
                HStack(spacing: 8) {
                    NumberField(value: info?.lidGraceMin ?? 2) { run(["lid", "grace", String($0)]) }
                    Text(l.t("мин после последней сессии", "min after the last session")).fixedSize()
                }
            }
            GridRow {
                Color.clear.gridCellUnsizedAxes([.horizontal, .vertical])
                HStack(spacing: 8) {
                    Text(l.t("или на батарее при", "or on battery at")).fixedSize()
                    NumberField(value: info?.lidBattery ?? 15) { run(["lid", "battery", String($0)]) }
                    Text("%").fixedSize()
                }
            }
        }
        .font(.system(size: 13))
        if !ready {
            HStack(alignment: .top, spacing: 12) {
                CommandButton(title: l.t("Настроить", "Set up"), args: ["lid", "setup", "--gui"], reload: reload,
                              prominent: true, busyTitle: l.t("Настраиваю", "Setting up"))
                Note(text: l.t("Ставит правило sudoers для pmset. Пароль администратора macOS спросит один раз в своем окне.",
                               "Adds a sudoers rule for pmset. macOS asks for the administrator password once in its own window."))
            }
        }
        Note(text: l.t("Mac в закрытой сумке греется.", "A Mac in a closed bag gets hot."))
    }
}

/// Строка журнала guard в виде guard_log: "24.11 19:47  hold  secrets-read   /x/.env".
struct GuardLine {
    let time, action, rule, what: String

    init?(_ line: String) {
        guard let m = logMatch(#"^(\d\d\.\d\d \d\d:\d\d)\s+(\S+)\s+(\S+)(?:\s+(.*))?$"#, line) else { return nil }
        time = m[0] ?? ""
        action = m[1] ?? ""
        rule = m[2] ?? ""
        what = m[3] ?? ""
    }
}

/// Строка журнала translate: "2026-11-27 10:41:07 3f9c2a1e 182 зн 640 мс переведен". Итог пишется по-русски,
/// для английского интерфейса известные итоги переводятся, остальное показывается как есть.
struct TranslateLine {
    let date, time: String
    let chars: Int
    let ms: Int?
    let raw: String

    init?(_ line: String) {
        guard let m = logMatch(#"^(\d{4}-\d\d-\d\d) (\d\d:\d\d:\d\d) \S+ (\d+) зн(?: (\d+) мс)? (.+)$"#, line),
              let chars = Int(m[2] ?? "") else { return nil }
        date = m[0] ?? ""
        time = m[1] ?? ""
        self.chars = chars
        ms = m[3].flatMap { Int($0) }
        raw = m[4] ?? ""
    }

    /// Только время для сегодняшних строк, иначе день и месяц.
    /// Журнал пишет местное время. Один форматтер на все строки: их до сотни на каждый рендер журнала.
    private static let day: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        return f
    }()

    var shortTime: String {
        let today = Self.day.string(from: Date())
        guard date != today, date.count == 10 else { return time }
        let p = date.split(separator: "-")
        return "\(p[2]).\(p[1]) \(time.prefix(5))"
    }

    var ok: Bool { raw == "переведен" }
    var skipped: Bool { raw.hasPrefix("пропущен") }
    var failed: Bool { raw.hasPrefix("ошибка") || raw.hasPrefix("сбой") }

    static let secrets = ["приватный ключ": "private key", "ссылка proxy": "proxy link", "пароль в ссылке": "password in a link",
                          "токен в ссылке": "token in a link", "ключ API": "API key", "токен GitHub": "GitHub token",
                          "токен Slack": "Slack token", "ключ AWS": "AWS key", "ключ Google": "Google key",
                          "токен Telegram": "Telegram token", "секрет в присваивании": "secret in an assignment",
                          "заголовок авторизации": "authorization header", "длинный токен": "long token"]

    func result(_ l: L) -> String {
        guard l.en else { return raw }
        func after(_ prefix: String) -> String? { raw.hasPrefix(prefix) ? String(raw.dropFirst(prefix.count)) : nil }
        if ok { return "translated" }
        if raw == "перевод совпал с оригиналом" { return "same as the original" }
        if let e = after("ошибка, ") { return "error, " + e }
        if let e = after("сбой ") { return "crash " + e }
        if let r = raw.range(of: " не ответил вовремя, перевел ") {
            return "\(raw[..<r.lowerBound]) late, \(raw[r.upperBound...]) translated"
        }
        if let why = after("пропущен, ") {
            let reasons = ["пусто": "empty", "слэш-команда": "slash command", "без нелатинских букв": "no non-Latin letters"]
            if let en = reasons[why] { return "skipped, " + en }
            if let n = logMatch(#"^длиннее (\d+) знаков$"#, why)?[0] { return "skipped, longer than \(n) characters" }
            if let s = logMatch(#"^похоже на секрет \((.+)\)$"#, why)?[0] {
                return "skipped, looks like a secret (\(Self.secrets[s] ?? s))"
            }
            return "skipped, " + why
        }
        return raw
    }
}

/// Группы совпадения с начала строки, nil у группы, которая не участвовала.
/// Скомпилированные регулярки журналов: разбор идет на каждый рендер раздела, по строке журнала за раз.
private let logPatterns = NSCache<NSString, NSRegularExpression>()

private func logMatch(_ pattern: String, _ text: String) -> [String?]? {
    let rx = logPatterns.object(forKey: pattern as NSString) ?? (try? NSRegularExpression(pattern: pattern)).map {
        logPatterns.setObject($0, forKey: pattern as NSString)
        return $0
    }
    guard let rx,
          let m = rx.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
    return (1..<m.numberOfRanges).map { i in Range(m.range(at: i), in: text).map { String(text[$0]) } }
}

/// Ответ app-state guard-test.
struct GuardTest: Decodable {
    let rule: String?
    let why: String?
    let off: Bool?
}

// MARK: - Уведомления

/// Уведомления по макету Notify.dc.html: Mac и каналы на телефон (NotifyChannels.swift).
struct NotifyPane: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    let data: SettingsData?
    let reload: () async -> Void
    @AppStorage(DockAttention.key) private var dock = true
    @AppStorage(SubtaskSound.key) private var subtaskSound = true
    @AppStorage(QuestionSound.key) private var questionSound = true

    var l: L { L(settings.state.lang) }

    private func run(_ args: [String]) {
        Task {
            _ = await backend.perform(args)
            await reload()
        }
    }

    private func row<Control: View>(_ title: String, _ sub: String? = nil, @ViewBuilder control: @escaping () -> Control) -> some View {
        SettingsRow(title, sub, titleFont: .system(size: 13, weight: .medium), control: control)
    }

    var body: some View {
        PaneTitle(l.t("Уведомления", "Notifications"))
        if let n = data?.notify {
            GlassSection {
                row(l.t("Уведомления на этом Mac", "Notifications on this Mac"),
                    l.t("Когда агент просит разрешение, задает вопрос или минуту ждет тебя", "When an agent asks for permission, asks a question or waits a minute for you")) {
                    HeaderSwitch(label: "notify", on: n.on) { run(["notify", $0 ? "on" : "off"]) }
                }
                row(l.t("Сообщать, если ход длился дольше", "Tell me when a turn took longer than"),
                    l.t("Короткие ответы проходят тихо", "Short replies stay quiet")) {
                    HStack(spacing: 6) {
                        NumberField(value: n.after) { run(["notify", "after", String($0)]) }
                        Text(l.t("с", "s")).foregroundStyle(Ink.muted)
                    }
                }
                if let choices = n.soundChoices, let current = n.soundName {
                    row(l.t("Звук", "Sound"), l.t("Prompt свой, остальные системные. Без звука уведомления приходят беззвучно.",
                                                 "Prompt is ours, the rest are system sounds. With no sound notifications arrive silently.")) {
                        Picker(l.t("Звук", "Sound"), selection: Binding(get: { current }, set: { run(["notify", "sound", $0]) })) {
                            ForEach(choices, id: \.self) { Text($0).tag($0) }
                            Divider()
                            Text(l.t("Без звука", "No sound")).tag("off")
                        }
                        .labelsHidden()
                        .fixedSize()
                    }
                } else {
                    row(l.t("Звук Prompt", "Prompt sound"), l.t("Без него уведомления приходят беззвучно", "Without it notifications arrive silently")) {
                        HeaderSwitch(label: "sound", on: n.sound) { run(["notify", "sound", $0 ? "on" : "off"]) }
                    }
                }
                row(l.t("Звук конца подзадачи", "Subtask sound"),
                    l.t("Короткий сигнал, когда у сессии заканчивается фоновый агент или команда в фоне. Выше и тише Prompt.",
                        "A short chime when a session's background agent or background command finishes. Higher and quieter than Prompt.")) {
                    HStack(spacing: 8) {
                        Button { SubtaskSound.play(force: true) } label: { Image(systemName: "speaker.wave.2") }
                            .buttonStyle(.borderless)
                            .help(l.t("Прослушать", "Play"))
                        Toggle("", isOn: $subtaskSound).toggleStyle(.switch).labelsHidden()
                    }
                }
                row(l.t("Звук вопроса", "Question sound"),
                    l.t("Когда агент ждет решения: Claude Code предлагает выбрать вариант или просит разрешения, Codex задает вопрос или просит одобрения. Только если на вкладку сейчас не смотрят.",
                        "When an agent waits for your decision: Claude Code offers options or asks for permission, Codex asks a question or needs approval. Only when you aren't looking at the tab.")) {
                    HStack(spacing: 8) {
                        Button { QuestionSound.play(force: true) } label: { Image(systemName: "speaker.wave.2") }
                            .buttonStyle(.borderless)
                            .help(l.t("Прослушать", "Play"))
                        Toggle("", isOn: $questionSound).toggleStyle(.switch).labelsHidden()
                    }
                }
                row(l.t("Значок в Dock", "Dock icon"),
                    l.t("Подпрыгивает, когда вкладка ждет ответа, а окно не в фокусе. Число на значке показывает, сколько вкладок ждут.",
                        "Bounces when a tab is waiting for you and the window isn't focused. The badge shows how many tabs are waiting.")) {
                    Toggle("", isOn: $dock).toggleStyle(.switch).labelsHidden()
                        .onChange(of: dock) { if !dock { NSApp.dockTile.badgeLabel = nil } }
                }
                HStack {
                    CommandButton(title: l.t("Прислать тест", "Send test"), args: ["notify", "test"], reload: reload)
                    Spacer()
                }
            }
            PhoneChannels(n: n, reload: reload)
            Note(text: l.t("Если сессия подключена к Remote Control и в /config включено Push when actions required, ее запросы и вопросы не дублируются в каналы на телефон. Уведомление на Mac остается.",
                           "If a session is connected to Remote Control with Push when actions required on in /config, its requests and questions are not duplicated to phone channels. The Mac notification stays."))
        } else {
            ProgressView()
        }
    }
}

/// Узкое числовое поле, 64 точки. Значение уходит по Enter или при потере фокуса.
/// Текстовое поле, которое отправляет значение по Enter. Пустое значение тоже отправляется.
/// Поле, которое сохраняет значение по ↩ и когда из него уходят (клик в другое место, ⇥). Раньше только по ↩:
/// введенная модель перевода без ↩ молча возвращалась к прежней.
struct CommitField: View {
    let value: String
    var placeholder = ""
    let commit: (String) -> Void
    @State private var text = ""
    @FocusState private var focused: Bool
    /// Уже отправленное значение: ↩ и следующая потеря фокуса не шлют команду дважды.
    @State private var sent: String?

    var body: some View {
        TextField(placeholder, text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
            .focused($focused)
            .onAppear { text = value }
            .onChange(of: value) { text = value; sent = nil }
            .onSubmit { save(again: true) }
            .onChange(of: focused) { if !focused { save() } }
            .onDisappear { if focused { save() } }
    }

    /// again: ↩ шлет значение и повторно. Если сохранение не прошло, value не изменилось, и без этого повторить
    /// было бы нельзя. Потеря фокуса сразу после ↩ второй раз не шлет.
    private func save(again: Bool = false) {
        let v = text.trimmingCharacters(in: .whitespaces)
        guard v != value, again || v != sent else { return }
        sent = v
        commit(v)
    }
}

struct NumberField: View {
    let value: Int
    let commit: (Int) -> Void
    @State private var text = ""
    /// Что уже отправлено: ↩ и потеря фокуса сразу после него не сохраняют дважды.
    @State private var sent: Int?
    @FocusState private var focused: Bool

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.roundedBorder)
            .multilineTextAlignment(.trailing)
            .frame(width: 64)
            .focused($focused)
            .onAppear { text = String(value) }
            .onChange(of: value) { text = String(value); sent = nil }
            .onSubmit { save(again: true) }
            .onChange(of: focused) { if focused { sent = nil } else { save(); if Self.number(text) == nil { text = String(value) } } }
            .onDisappear { if focused { save() } }
    }

    static func number(_ text: String) -> Int? {
        guard let n = Int(text.trimmingCharacters(in: .whitespaces)), n >= 0 else { return nil }
        return n
    }

    private func save(again: Bool = false) {
        guard let n = Self.number(text), n != value, again || n != sent else { return }
        sent = n
        commit(n)
    }
}

// MARK: - Терминал

/// Настройки терминала вкладок. Хранятся в UserDefaults, применяются ко всем вкладкам сразу.
enum TerminalPrefs {
    static let fontKey = "terminal.font"
    static let sizeKey = "terminal.size"
    static let cursorKey = "terminal.cursor"
    static let scrollbackKey = "terminal.scrollback"
    static let metaKey = "terminal.optionMeta"
    static let linksKey = "terminal.links"
    static let bellKey = "terminal.bell"
    static let colorsKey = "terminal.colors"
    static let lightColorsKey = "terminal.colors.light"
    static let darkColorsKey = "terminal.colors.dark"
    static let codexHistoryKey = "terminal.codexHistory"
    static let classicKey = "terminal.classicRenderer"

    static let fonts = ["SF Mono", "Menlo", "Monaco", "JetBrains Mono"]

    /// Все моноширинные семейства на этом Mac: SF Mono первым, дальше по алфавиту. Считается один раз.
    static let installedFonts: [String] = {
        let manager = NSFontManager.shared
        let mono = manager.availableFontFamilies.filter { family in
            guard !family.hasPrefix("."), family != "SF Mono",
                  let font = manager.font(withFamily: family, traits: [], weight: 5, size: 12) else { return false }
            return font.isFixedPitch
        }
        return ["SF Mono"] + mono.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    }()

    static var fontName: String { UserDefaults.standard.string(forKey: fontKey) ?? "SF Mono" }
    static var size: Double { UserDefaults.standard.object(forKey: sizeKey) as? Double ?? 13 }
    static var cursor: String { UserDefaults.standard.string(forKey: cursorKey) ?? "blinkBar" }
    static var scrollback: Int { UserDefaults.standard.object(forKey: scrollbackKey) as? Int ?? 10_000 }
    static var optionMeta: Bool { UserDefaults.standard.object(forKey: metaKey) as? Bool ?? true }
    static var linksAlways: Bool { UserDefaults.standard.string(forKey: linksKey) == "always" }
    static var bell: String { UserDefaults.standard.string(forKey: bellKey) ?? "tab" }
    static var alwaysDark: Bool { colors == "dark" }
    /// Тема терминала: window (меняется с окном), dark и light (цвета приложения) или id темы из TerminalThemes.
    static var colors: String { demoColors ?? UserDefaults.standard.string(forKey: colorsKey) ?? "window" }
    /// Темы при colors == "window" для светлого и темного окна. По умолчанию цвета приложения, как было раньше.
    static var lightColors: String { UserDefaults.standard.string(forKey: lightColorsKey) ?? "light" }
    static var darkColors: String { UserDefaults.standard.string(forKey: darkColorsKey) ?? "dark" }
    /// Все, от чего зависит тема вкладки, одной строкой.
    static var themeSelection: String { [colors, lightColors, darkColors, String(themeRevision)].joined(separator: "|") }
    /// Растет, когда меняются цвета темы под тем же id: правка своей темы, черновик редактора. Вкладки перерисуются.
    nonisolated(unsafe) static var themeRevision = 0
    /// Тема для демо-сцены theme-*: только в памяти, чтобы не попасть в следующие снимки.
    nonisolated(unsafe) static var demoColors: String? = Demo.active && Demo.scene.hasPrefix("theme-")
        ? String(Demo.scene.dropFirst("theme-".count)) : nil
    /// Claude Code в классическом режиме (CLAUDE_CODE_DISABLE_ALTERNATE_SCREEN=1): переписка уходит в прокрутку
    /// терминала, и ⌘F ее находит. В полноэкранном режиме в терминале только видимый экран.
    static var classicRenderer: Bool { UserDefaults.standard.object(forKey: classicKey) as? Bool ?? true }

    static var codexHistory: Bool { UserDefaults.standard.object(forKey: codexHistoryKey) as? Bool ?? true }

    static func font(name: String = fontName, size: Double = size) -> NSFont {
        if name != "SF Mono", let font = NSFont(name: name, size: size)
            ?? NSFontManager.shared.font(withFamily: name, traits: [], weight: 5, size: size) { return font }
        return .monospacedSystemFont(ofSize: size, weight: .regular)
    }

    static func cursorStyle(_ raw: String) -> CursorStyle {
        switch raw {
        case "steadyBar": return .steadyBar
        case "blinkBlock": return .blinkBlock
        case "steadyBlock": return .steadyBlock
        case "blinkUnderline": return .blinkUnderline
        case "steadyUnderline": return .steadyUnderline
        default: return .blinkBar
        }
    }

    @MainActor
    static func apply(to view: LocalProcessTerminalView) {
        view.font = font()
        view.optionAsMetaKey = optionMeta
        view.linkHighlightMode = linksAlways ? .always : .hoverWithModifier
        view.setCursorStyle(cursorStyle(cursor))
    }
}

struct TerminalPane: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @EnvironmentObject var workspace: Workspace
    @AppStorage(TerminalPrefs.fontKey) private var font = "SF Mono"
    @AppStorage(TerminalPrefs.sizeKey) private var size = 13.0
    @AppStorage(TerminalPrefs.cursorKey) private var cursor = "blinkBar"
    @AppStorage(TerminalPrefs.scrollbackKey) private var scrollback = 10_000
    @AppStorage(TerminalPrefs.metaKey) private var optionMeta = true
    @AppStorage(TerminalPrefs.linksKey) private var links = "modifier"
    @AppStorage(TerminalPrefs.bellKey) private var bell = "tab"
    @AppStorage(TerminalPrefs.colorsKey) private var colors = "window"
    @AppStorage(TerminalPrefs.lightColorsKey) private var lightColors = "light"
    @AppStorage(TerminalPrefs.darkColorsKey) private var darkColors = "dark"
    @Environment(\.colorScheme) private var colorScheme
    /// Импортированные темы. Читаются с диска при открытии панели, а не в инициализаторе: структуру панели SwiftUI
    /// создает заново на каждую перерисовку Настроек, и каждый раз папка тем читалась бы заново, а общий кэш тем
    /// вкладок сбрасывался.
    @State private var userThemes: [TerminalTheme] = [] {
        didSet { themeEntries = Self.entries(userThemes) }
    }
    /// Темы с цветами для списка. resolve переводит цвета каждой темы, считать это на каждый рендер дорого.
    @State private var themeEntries: [Entry] = []
    @State private var themeNote: String?
    /// Какой слот окна правится в режиме "Как у окна". Пока не выбран, тот, что у окна сейчас.
    @State private var slot: String?
    @State private var filter = "all"
    /// Открытый редактор темы.
    @State private var editor: ThemeEditorStart?
    @AppStorage(TerminalPrefs.codexHistoryKey) private var codexHistory = true
    @AppStorage(TerminalPrefs.classicKey) private var classic = true

    var l: L { L(settings.state.lang) }

    private struct Entry: Identifiable {
        let id: String
        let name: String
        let colors: TerminalThemes.Resolved
        let user: Bool
    }

    /// Все темы для сетки: цвета приложения, готовые и импортированные.
    private var entries: [Entry] { themeEntries.isEmpty ? Self.entries(userThemes) : themeEntries }

    private static func entries(_ user: [TerminalTheme]) -> [Entry] {
        TerminalThemes.appThemes.map { Entry(id: $0.id, name: $0.name, colors: TerminalThemes.resolve($0.id, windowDark: false), user: false) }
            + TerminalThemes.builtins.map { Entry(id: $0.id, name: $0.name, colors: TerminalThemes.resolve($0.id, windowDark: false), user: false) }
            + user.map { Entry(id: $0.id, name: $0.name, colors: TerminalThemes.resolve($0.id, windowDark: false), user: true) }
    }

    private var follow: Bool { colors == "window" }
    private var activeSlot: String { slot ?? (colorScheme == .dark ? "dark" : "light") }
    /// Тема, которую сейчас правят и показывает пример.
    private var currentId: String { follow ? (activeSlot == "dark" ? darkColors : lightColors) : colors }

    var body: some View {
        PaneTitle(l.t("Терминал", "Terminal"))
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 16) {
                themeSection.frame(maxWidth: .infinity)
                previewSection.frame(width: 280)
            }
            textSection.padding(.top, 6).id("terminal-groups")
            behaviorSection
            historySection
        }
        .onAppear {
            userThemes = TerminalThemes.reloadUser()
            if Demo.active && Demo.scene == "settings-theme-editor" { edit(currentId, copy: true) }
        }
        .sheet(item: $editor) { start in
            ThemeEditorSheet(l: l, start: start, source: currentId, font: font, size: size, cursor: cursor,
                             refresh: { workspace.objectWillChange.send() }) { saved in
                userThemes = TerminalThemes.user()
                pickSaved(saved.id)
            }
        }
        .onChange(of: [font, cursor, links, colors, lightColors, darkColors]) { applyAll() }
        .onChange(of: size) { applyAll() }
        .onChange(of: optionMeta) { applyAll() }
    }

    // MARK: Тема

    private var themeSection: some View {
        GlassSection(spacing: 14) {
            HStack(spacing: 12) {
                Text(l.t("Цветовая тема", "Color theme")).font(.system(size: 14, weight: .semibold))
                Spacer(minLength: 8)
                SegmentedCapsule(selection: Binding(get: { follow ? "window" : "fixed" }, set: setMode),
                                 options: [("window", l.t("Как у окна", "Follow window"), nil),
                                           ("fixed", l.t("Одна тема", "One theme"), nil)],
                                 compact: true)
                    .fixedSize()
            }
            if follow {
                HStack(spacing: 10) {
                    slotButton("light", l.t("Светлое окно", "Light window"), lightColors)
                    slotButton("dark", l.t("Темное окно", "Dark window"), darkColors)
                }
                Note(text: l.t("Выберите окно, потом тему ниже. Вкладки меняют тему вместе с окном.",
                               "Pick a window, then a theme below. Tabs switch themes along with the window."))
            }
            let all = entries
            let mine = all.filter(\.user)
            HStack(spacing: 6) {
                Text(l.t("Свои", "Custom")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.label)
                Spacer(minLength: 8)
                Button { edit(currentId, copy: true) } label: { Label(l.t("Новая", "New"), systemImage: "plus") }
                    .buttonStyle(ChipStyle())
                    .help(l.t("Своя тема из выбранной: фон, текст, курсор, выделение и 16 цветов ANSI.",
                              "Your own theme from the selected one: background, text, cursor, selection and 16 ANSI colors."))
                Button { importTheme() } label: { Label(l.t("Импорт", "Import"), systemImage: "square.and.arrow.down") }
                    .buttonStyle(ChipStyle())
                    .help(l.t("Файл .itermcolors из iTerm2 или тема Ghostty (строки background, foreground и palette).",
                              "An .itermcolors file from iTerm2 or a Ghostty theme (background, foreground and palette lines)."))
            }
            if mine.isEmpty {
                Note(text: l.t("Своих тем пока нет. Новая начинается с копии выбранной, импорт берет файл iTerm2 или Ghostty.",
                               "No custom themes yet. A new one starts as a copy of the selected theme; import takes an iTerm2 or Ghostty file."))
            } else {
                themeGrid(mine)
                Note(text: l.t("Правый клик по теме правит ее, копию или удаляет.", "Right-click a theme to edit it, edit a copy or delete it."))
            }
            Divider().padding(.vertical, 2)
            HStack(spacing: 6) {
                Text(l.t("Готовые", "Built-in")).font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.label)
                Spacer(minLength: 8)
                filterChip("all", l.t("Все", "All"))
                filterChip("dark", l.t("Темные", "Dark"))
                filterChip("light", l.t("Светлые", "Light"))
            }
            themeGrid(all.filter { !$0.user && shown($0) })
            if let themeNote {
                Text(themeNote).font(.system(size: 11)).foregroundStyle(Ink.amber).fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func themeGrid(_ list: [Entry]) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 104), spacing: 8)], spacing: 8) {
            ForEach(list) { entry in
                ThemeCard(name: entry.name, colors: entry.colors, active: entry.id == currentId,
                          badge: badge(entry.id)) { pick(entry.id) }
                    .contextMenu {
                        if entry.user {
                            Button(l.t("Изменить", "Edit")) { edit(entry.id, copy: false) }
                        }
                        Button(l.t("Изменить копию", "Edit a copy")) { edit(entry.id, copy: true) }
                        if entry.user {
                            Divider()
                            Button(l.t("Удалить тему", "Delete theme"), role: .destructive) { delete(entry.id) }
                        }
                    }
            }
        }
    }

    /// Открывает редактор. Копия получает новый id при сохранении, своя тема правится под своим.
    private func edit(_ id: String, copy: Bool) {
        let title = name(id)
        var theme = TerminalThemes.editable(id, name: title, windowDark: activeSlot == "dark")
        if copy {
            theme.id = ""
            theme.name = l.t("\(title), копия", "\(title) copy")
        }
        editor = ThemeEditorStart(theme: theme)
    }

    private func shown(_ entry: Entry) -> Bool {
        switch filter {
        case "dark": return entry.colors.isDark
        case "light": return !entry.colors.isDark
        default: return true
        }
    }

    private func filterChip(_ key: String, _ title: String) -> some View {
        Button(title) { filter = key }.buttonStyle(ChipStyle(on: filter == key))
    }

    private func slotButton(_ key: String, _ title: String, _ themeId: String) -> some View {
        let on = activeSlot == key
        let theme = TerminalThemes.resolve(themeId, windowDark: key == "dark")
        return Button { slot = key } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 11)).foregroundStyle(Ink.faint)
                    Text(name(themeId)).font(.system(size: 13, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1).minimumScaleFactor(0.85)
                }
                Spacer(minLength: 6)
                Text("ab").font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(Color(nsColor: theme.foreground))
                    .frame(width: 38, height: 26)
                    .background(RoundedRectangle(cornerRadius: 6).fill(Color(nsColor: theme.background)))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Ink.hairline))
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 9)
            .background(RoundedRectangle(cornerRadius: 12).fill(on ? Ink.modeOnBg : Ink.card))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(on ? Ink.modeOnBorder : Ink.hairline))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(on ? .isSelected : [])
    }

    private func name(_ id: String) -> String {
        entries.first { $0.id == id }?.name ?? TerminalThemes.appThemes.first { $0.id == (id == "light" ? "light" : "dark") }!.name
    }

    private func badge(_ id: String) -> String? {
        guard follow else { return nil }
        switch (id == lightColors, id == darkColors) {
        case (true, true): return l.t("ОБА", "BOTH")
        case (true, false): return l.t("СВЕТЛ.", "LIGHT")
        case (false, true): return l.t("ТЕМН.", "DARK")
        default: return nil
        }
    }

    private func setMode(_ mode: String) {
        if mode == "window" {
            // выбранная тема встает в слот окна, которое сейчас видно, чтобы вид не прыгнул
            if !follow {
                if colorScheme == .dark { darkColors = colors } else { lightColors = colors }
            }
            colors = "window"
        } else if follow {
            colors = colorScheme == .dark ? darkColors : lightColors
        }
    }

    private func pick(_ id: String) {
        if follow {
            if activeSlot == "dark" { darkColors = id } else { lightColors = id }
        } else {
            colors = id
        }
    }

    private func delete(_ id: String) {
        TerminalThemes.remove(id)
        if colors == id { colors = "window" }
        if lightColors == id { lightColors = "light" }
        if darkColors == id { darkColors = "dark" }
        userThemes = TerminalThemes.user()
    }

    /// Свою тему пересохранили под тем же id: выбор в настройках тот же, а вкладкам и сетке нужны новые цвета.
    private func pickSaved(_ id: String) {
        TerminalPrefs.themeRevision += 1
        pick(id)
        applyAll()
    }

    // MARK: Пример

    private var previewSection: some View {
        let theme = TerminalThemes.resolve(currentId, windowDark: activeSlot == "dark")
        func ansi(_ i: Int) -> Color { theme.color(i) }
        return GlassSection(spacing: 12) {
            HStack(spacing: 8) {
                Text(l.t("Пример", "Preview")).font(.system(size: 11, weight: .semibold)).foregroundStyle(Ink.faint)
                Spacer(minLength: 6)
                Text(name(currentId)).font(.system(size: 12)).foregroundStyle(Ink.text2).lineLimit(1)
            }
            TerminalSample(theme: theme, font: font, size: size, cursor: cursor, l: l)
            Grid(horizontalSpacing: 4, verticalSpacing: 4) {
                ForEach(0..<2, id: \.self) { row in
                    GridRow {
                        ForEach(0..<8, id: \.self) { col in
                            RoundedRectangle(cornerRadius: 4).fill(ansi(row * 8 + col))
                                .frame(height: 16)
                                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Ink.hairline))
                        }
                    }
                }
            }
            Note(text: l.t("16 цветов ANSI темы, сверху обычные, снизу яркие. Терминал рисует SwiftTerm.",
                           "The theme's 16 ANSI colors, normal on top, bright below. SwiftTerm draws the terminal."))
        }
    }

    // MARK: Текст и курсор

    private var cursorShape: String {
        cursor.hasSuffix("Block") ? "Block" : cursor.hasSuffix("Underline") ? "Underline" : "Bar"
    }

    private var blink: Binding<Bool> {
        Binding(get: { cursor.hasPrefix("blink") }, set: { cursor = ($0 ? "blink" : "steady") + cursorShape })
    }

    private var textSection: some View {
        SettingsGroup(title: l.t("Текст и курсор", "Text and cursor")) {
            row(l.t("Шрифт", "Font")) {
                Picker("", selection: $font) {
                    ForEach(TerminalPrefs.installedFonts.contains(font) ? TerminalPrefs.installedFonts : TerminalPrefs.installedFonts + [font],
                            id: \.self) { Text($0).tag($0) }
                }.labelsHidden().fixedSize()
            }
            Divider()
            row(l.t("Размер", "Size")) {
                Stepper(value: $size, in: 9...24, step: 1) { Text("\(Int(size)) pt").monospacedDigit() }
            }
            Divider()
            row(l.t("Курсор", "Cursor")) { cursorPicker }
            Divider()
            row(l.t("Курсор мигает", "Cursor blinks")) {
                Toggle("", isOn: blink).toggleStyle(.switch).labelsHidden()
            }
        }
    }

    /// Форма курсора: капсула как SegmentedCapsule, в каждом сегменте буква с курсором этой формы.
    private var cursorPicker: some View {
        HStack(spacing: 2) {
            ForEach([("Bar", l.t("черта", "bar")), ("Block", l.t("блок", "block")), ("Underline", l.t("линия", "underline"))],
                    id: \.0) { shape, title in
                let on = cursorShape == shape
                Button { cursor = (blink.wrappedValue ? "blink" : "steady") + shape } label: {
                    HStack(spacing: 6) {
                        HStack(alignment: .bottom, spacing: 1) {
                            Text("a").font(.system(size: 12, design: .monospaced))
                            CaretShape(shape: shape, color: on ? Ink.strong : Ink.muted, height: 12)
                        }
                        .frame(height: 14)
                        Text(title).fontWeight(.medium)
                    }
                    .foregroundStyle(on ? Ink.strong : Ink.muted)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(Capsule().fill(on ? Ink.thumb : .clear).shadow(color: .black.opacity(on ? 0.2 : 0), radius: 3, y: 1))
                    .contentShape(Capsule())
                }
                .buttonStyle(.hoverCapsule())
                .accessibilityLabel(title)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(Capsule().fill(Ink.chip))
        .fixedSize()
    }

    // MARK: Поведение

    private var behaviorSection: some View {
        SettingsGroup(title: l.t("Поведение", "Behavior")) {
            SettingsRow(l.t("Ссылки", "Links"),
                        l.t("Адреса в выводе терминала. По ⌘-клику ссылка подсвечивается, пока зажат ⌘, а обычный клик выделяет текст. Всегда, и ссылки подчеркнуты и открываются обычным кликом.",
                            "Web addresses in terminal output. With ⌘-click a link lights up while ⌘ is held and a plain click selects text. Always, links are underlined and open on a plain click."),
                        titleFont: .system(size: 13)) {
                SegmentedCapsule(selection: $links, options: [("modifier", l.t("по ⌘-клику", "⌘-click"), nil),
                                                              ("always", l.t("всегда", "always"), nil)], compact: true)
            }
            .padding(.vertical, 11)
            Divider()
            SettingsRow(l.t("Звонок", "Bell"),
                        l.t("Сигнал, который подает программа во вкладке (символ BEL). Вкладка подсвечивается, пока на нее не перейти, звук играет системный сигнал macOS.",
                            "The signal a program in the tab sends (the BEL character). Tab highlights the tab until you switch to it; sound plays the macOS alert."),
                        titleFont: .system(size: 13)) {
                SegmentedCapsule(selection: $bell, options: [("tab", l.t("вкладка", "tab"), nil), ("sound", l.t("звук", "sound"), nil),
                                                             ("off", l.t("нет", "off"), nil)], compact: true)
            }
            .padding(.vertical, 11)
            Divider()
            SettingsRow(l.t("Прокрутка назад", "Scrollback"),
                        l.t("Сколько строк вывода терминал хранит выше экрана: к ним можно прокрутить и найти их через ⌘F. Больше строк занимает больше памяти. Действует для новых вкладок.",
                            "How many lines of output the terminal keeps above the screen, to scroll back to and find with ⌘F. More lines use more memory. Applies to new tabs."),
                        titleFont: .system(size: 13)) {
                Picker("", selection: $scrollback) {
                    ForEach([2_000, 10_000, 50_000, 100_000], id: \.self) { n in
                        Text(l.t("\(n.formatted()) строк", "\(n.formatted()) lines")).tag(n)
                    }
                }.labelsHidden()
            }
            .padding(.vertical, 11)
            Divider()
            SettingsRow("Option " + l.t("как Meta", "as Meta"),
                        l.t("⌥B и ⌥F прыгают по словам. Выключено, и ⌥ печатает символы вроде ∫ и ƒ.",
                            "⌥B and ⌥F jump by words. Off, ⌥ types characters like ∫ and ƒ."),
                        titleFont: .system(size: 13)) {
                Toggle("", isOn: $optionMeta).toggleStyle(.switch).labelsHidden()
            }
            .padding(.vertical, 11)
        }
    }

    // MARK: История агентов

    private var historySection: some View {
        SettingsGroup(title: l.t("История агентов", "Agent history"), subtitle: l.t("для новых и перезапущенных вкладок", "new and restarted tabs")) {
            SettingsRow(l.t("Claude Code в прокрутке", "Claude Code in the scrollback"),
                        l.t("Вся переписка остается в прокрутке терминала, и ⌘F находит ее целиком. Выключено, и Claude Code рисует полноэкранный интерфейс, где ⌘F видит только экран.",
                            "The whole conversation stays in the terminal scrollback and ⌘F finds all of it. Off, Claude Code draws its fullscreen interface and ⌘F sees only the screen."),
                        titleFont: .system(size: 13)) {
                Toggle("", isOn: $classic).toggleStyle(.switch).labelsHidden()
            }
            .padding(.vertical, 11)
            Divider()
            SettingsRow(l.t("Codex в прокрутке", "Codex in the scrollback"),
                        l.t("Текущий запрос закреплен над ответом. Выключено, и Codex работает в полноэкранном режиме.",
                            "The current prompt stays pinned above its answer. Off, Codex runs fullscreen."),
                        titleFont: .system(size: 13)) {
                Toggle("", isOn: $codexHistory).toggleStyle(.switch).labelsHidden()
            }
            .padding(.vertical, 11)
        }
    }

    private func row<Control: View>(_ title: String, @ViewBuilder _ control: () -> Control) -> some View {
        HStack {
            Text(title)
            Spacer(minLength: 12)
            control()
        }
        .frame(minHeight: 46)
    }

    private func importTheme() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = l.t("Тема iTerm2 (.itermcolors) или Ghostty", "An iTerm2 (.itermcolors) or Ghostty theme")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let theme = try TerminalThemes.importFile(url)
            userThemes = TerminalThemes.user()
            pick(theme.id)
            themeNote = nil
        } catch let error as TerminalThemes.ImportError {
            themeNote = error.text(l)
        } catch {
            themeNote = error.localizedDescription
        }
    }

    private func applyAll() {
        for tab in workspace.tabs { TerminalPrefs.apply(to: tab.view) }
        workspace.objectWillChange.send()
    }
}

// MARK: - Агенты

/// Ответ agentmeister agent-update --check.
struct UpdateCheck: Decodable {
    let current: String?
    let latest: String?
    let update: Bool
    let error: String?
    /// false, если агент не установлен; способ установки: homebrew, installer, npm. Старый agentmeister их не пишет.
    var installed: Bool? = nil
    var via: String? = nil

    @MainActor static var cache: [String: (at: Date, result: UpdateCheck)] = [:]
}

/// Тихая кнопка карточки: значок и подпись на легкой подложке с тонкой рамкой, подсветка под курсором.
struct CardActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View { CardActionBody(configuration: configuration) }

    private struct CardActionBody: View {
        let configuration: ButtonStyleConfiguration
        @State private var hover = false
        @Environment(\.isEnabled) private var enabled

        var body: some View {
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Ink.text)
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .padding(.horizontal, 10)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(hover ? Ink.hover : Ink.card))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Ink.hairline))
                .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                .opacity(configuration.isPressed ? 0.7 : enabled ? 1 : 0.5)
                .onHover { hover = $0 }
        }
    }
}

// MARK: - Горячие клавиши

/// Горячие клавиши по макету SettingsShortcuts.dc.html: две стеклянные группы строк с клавишами-кнопками.
/// Нажатие на клавишу записывает новое сочетание, Esc отменяет, Delete убирает. Системные сочетания и ⌘1…9
/// показаны тусклыми, их не меняют.
struct ShortcutsPane: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @AppStorage(HotKey.enabledKey) private var showHotKey = true
    @AppStorage(HotKey.takenKey) private var hotKeyTaken = false
    @ObservedObject private var store = ShortcutStore.shared
    @StateObject private var recorder = ShortcutRecorder()

    var l: L { L(settings.state.lang) }

    private enum Row {
        case action(ShortcutAction)
        case fixed(String, String)
    }

    var body: some View {
        PaneTitle(l.t("Горячие клавиши", "Shortcuts"))
        HStack(alignment: .top, spacing: 16) {
            group(l.t("Сессии и вкладки", "Sessions and tabs"), [
                .action(.newSession), .action(.newTab), .action(.closeTab), .action(.nextTab), .action(.previousTab),
                .fixed(l.t("Вкладка 1–9", "Tab 1–9"), "⌘1…9"), .action(.waitingTab), .action(.restart), .action(.parallel),
            ])
            group(l.t("Окна и инструменты", "Windows and tools"), [
                .action(.palette), .action(.library), .action(.usage), .action(.ask), .action(.shot), .action(.inspector),
                .action(.sidebar), .action(.browser), .action(.showApp),
                .fixed(l.t("Настройки", "Settings"), "⌘,"), .fixed(l.t("Закрыть Agentmeister", "Quit Agentmeister"), "⌘Q"),
            ])
        }
        Toggle(l.t("Показывать Agentmeister из любого приложения по ", "Show Agentmeister from any app with ") + showAppLabel, isOn: $showHotKey)
            .onChange(of: showHotKey) { HotKey.shared.apply() }
        HStack(alignment: .center, spacing: 10) {
            Note(text: l.t("Нажми на сочетание, чтобы поменять его: Esc отменяет, Delete убирает. Системные и ⌘1…9 не меняются. ⌥Space по умолчанию не берем: его занимает ChatGPT.",
                           "Click a shortcut to change it: Esc cancels, Delete clears it. System shortcuts and ⌘1…9 are fixed. ⌥Space isn't the default because ChatGPT takes it."))
            Spacer(minLength: 0)
            CapsuleButton(title: l.t("Сбросить", "Reset to defaults")) {
                recorder.stop()
                store.reset()
            }
            .disabled(store.allDefault)
            .opacity(store.allDefault ? 0.5 : 1)
        }
        .onDisappear { recorder.stop() }
    }

    private var showAppLabel: String {
        let key = store.label(.showApp)
        return key.isEmpty ? l.t("сочетанию (не задано)", "a shortcut (none set)") : key
    }

    private func group(_ title: String, _ rows: [Row]) -> some View {
        GlassSection(spacing: 0) {
            Text(title).font(.system(size: 15, weight: .semibold)).padding(.bottom, 8)
            ForEach(Array(rows.enumerated()), id: \.offset) { index, row in
                if index > 0 { Divider() }
                switch row {
                case .action(let action): actionRow(action)
                case .fixed(let name, let key): fixedRow(name, key)
                }
            }
        }
        .frame(maxWidth: .infinity)
    }

    private func actionRow(_ action: ShortcutAction) -> some View {
        let recording = recorder.recording == action
        let key = store.label(action)
        let text = recording ? l.t("Нажми сочетание", "Type shortcut") : key.isEmpty ? l.t("нет", "none") : key
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(action.title(l))
                Spacer()
                Button { recorder.toggle(action, l: l) } label: {
                    Keycap(text: text, recording: recording, muted: key.isEmpty && !recording)
                }
                .buttonStyle(.hover(6, .overlay))
                .help(recording ? l.t("Esc отменяет, Delete убирает сочетание", "Esc cancels, Delete clears the shortcut")
                                : l.t("Нажми, чтобы поменять", "Click to change"))
                .accessibilityLabel(action.title(l) + ", " + (key.isEmpty ? l.t("нет сочетания", "no shortcut") : key))
                .accessibilityHint(l.t("Записать новое сочетание", "Record a new shortcut"))
            }
            if let message = recorder.message, message.action == action {
                Text(message.text).font(.system(size: 12)).foregroundStyle(Ink.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if action == .showApp, hotKeyTaken, !recording, showHotKey, !key.isEmpty {
                Text(l.t("\(key) уже занято другим приложением, Agentmeister его не получил.",
                         "Another app already holds \(key), Agentmeister didn't get it."))
                    .font(.system(size: 12)).foregroundStyle(Ink.amber)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 6)
        .frame(minHeight: 40)
    }

    private func fixedRow(_ name: String, _ key: String) -> some View {
        HStack {
            Text(name)
            Spacer()
            Keycap(text: key, recording: false, muted: true)
                .help(l.t("Системное сочетание, не меняется", "System shortcut, can't be changed"))
                .accessibilityLabel(name + ", " + key + ", " + l.t("не меняется", "fixed"))
        }
        .frame(minHeight: 40)
    }
}

/// Клавиша из макета: моноширинный текст на светлой плашке с тонкой рамкой и тенью снизу.
private struct Keycap: View {
    let text: String
    let recording: Bool
    let muted: Bool

    private static let fill = Color(light: .white(0.9), dark: .white(0.10))
    private static let border = Color(light: .black(0.12), dark: .white(0.16))

    var body: some View {
        Text(text)
            .font(.system(size: 12, design: .monospaced))
            .foregroundStyle(muted ? Ink.muted : Ink.text)
            .padding(.horizontal, 10)
            .frame(minWidth: 56, minHeight: 28)
            .background(RoundedRectangle(cornerRadius: 8).fill(Self.fill).shadow(color: .black.opacity(0.12), radius: 0, y: 1))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(recording ? Color.accentColor : Self.border, lineWidth: recording ? 2 : 1))
            .opacity(muted && !recording ? 0.7 : 1)
            .contentShape(RoundedRectangle(cornerRadius: 8))
    }
}

// MARK: - Диагностика

/// Диагностика: сводка сверху (чип состояния, счет проверок, время, "Проверить снова"), под ней группы во всю ширину.
/// В группе сначала проблемы, каждая подсвечена и с "Исправить", потом плотные строки в порядке в две колонки.
/// Группа, где все в порядке, свернута в одну строку "Claude Code · 9 проверок в порядке" и раскрывается по клику.
struct DoctorPane: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @State private var data: DoctorData?
    @State private var loading = false
    @State private var checkedAt: Date?
    @State private var expanded: Set<CheckGroup> = []
    /// Исправления, запущенные из этого раздела, по ключу проверки. Живут до "Проверить снова".
    @State private var fixes: [String: FixRun] = [:]
    /// У каких исправлений раскрыт вывод.
    @State private var showOutput: Set<String> = []
    @AppStorage("settingsSection") private var section = SettingsSection.general.rawValue

    var l: L { L(settings.state.lang) }

    fileprivate enum CheckGroup: Int, CaseIterable { case claude, codex, agy, ori, network, mac }

    /// Что делает "Исправить". Команды без вопросов идут в фоне прямо в строке. Крышке пароль нужен от
    /// системного окна macOS (lid setup --gui), proxy настраивается в своем разделе, исполнитель host-run
    /// запускается в фоне, как в разделе Proxy.
    fileprivate enum FixAction {
        case run([String])
        case proxy
        case runner
        case skills
    }

    fileprivate struct FixRun {
        enum Phase { case running, done, failed }
        var phase: Phase
        var output: String
        let group: CheckGroup
        let title: String
        let args: [String]
    }

    private static func key(_ row: DoctorData.Row) -> String { row.check + "|" + row.text }

    private func hasFix(_ g: CheckGroup) -> Bool { fixes.values.contains { $0.group == g && $0.phase == .done } }

    private func group(of check: String) -> CheckGroup {
        switch check {
        case "codex": return .codex
        case "agy": return .agy
        case "ori": return .ori
        case "proxy", "hostrun": return .network
        case "notify", "lid", "modes", "skills": return .mac
        default: return .claude
        }
    }

    private func title(_ g: CheckGroup) -> String {
        switch g {
        case .claude: return "Claude Code"
        case .codex: return "Codex"
        case .agy: return "Antigravity"
        case .ori: return "Ori Code"
        case .network: return l.t("Сеть и песочница", "Network and sandbox")
        case .mac: return "Mac"
        }
    }

    /// Чем исправить проверку: та же команда, что советует agentmeister doctor.
    private func fix(_ row: DoctorData.Row) -> FixAction? {
        switch row.check {
        case "codex":
            if row.text.contains("/hooks") && !row.text.contains("--harness codex setup") { return nil }
            return .run(["--harness", "codex", "setup"])
        case "agy":
            return row.text.contains("--harness agy setup") ? .run(["--harness", "agy", "setup"]) : nil
        case "ori":
            return row.text.contains("--harness ori setup") ? .run(["--harness", "ori", "setup"]) : nil
        case "proxy": return .proxy
        case "lid": return .run(["lid", "setup", "--gui"])
        case "hostrun": return .runner
        case "skills": return .skills
        case "modes", "install": return nil
        default: return .run(["setup"])
        }
    }

    private func perform(_ action: FixAction, _ row: DoctorData.Row) {
        switch action {
        case .proxy:
            section = SettingsSection.proxy.rawValue
        case .skills:
            section = SettingsSection.skills.rawValue
        case .runner:
            Backend.startHostRunner()
            Task {
                try? await Task.sleep(for: .seconds(2))
                backend.refresh()
            }
        case .run(let args):
            let key = Self.key(row)
            withAnimation(.snappy(duration: 0.2)) {
                fixes[key] = FixRun(phase: .running, output: "", group: group(of: row.check),
                                    title: Self.split(row.text).title, args: args)
                showOutput.remove(key)
            }
            Task {
                let result = await Task.detached(priority: .userInitiated) { Backend.runForText(args) }.value
                guard result.ok else {
                    withAnimation(.snappy(duration: 0.2)) {
                        fixes[key]?.phase = .failed
                        fixes[key]?.output = result.text
                    }
                    return
                }
                fixes[key]?.output = result.text
                await load(keepFixes: true)
                // команда прошла, а проверка осталась: показываем как неудачу, с выводом команды
                let still = data?.rows.contains { Self.key($0) == key && Self.isProblem($0.level) } ?? false
                withAnimation(.snappy(duration: 0.2)) { fixes[key]?.phase = still ? .failed : .done }
            }
        }
    }

    /// Строки agentmeister doctor и строка исполнителя host-run из состояния приложения.
    private var allRows: [DoctorData.Row] {
        guard var rows = data?.rows else { return [] }
        if let h = settings.state.hostRun {
            rows.append(DoctorData.Row(check: "hostrun", level: h.running ? "ok" : "warn",
                                       text: h.running ? l.t("исполнитель host-run работает, команд в списке \(h.commands)", "host-run runner running, \(h.commands) commands allowed")
                                                       : l.t("исполнитель host-run не запущен", "host-run runner isn't running")))
        }
        return rows
    }

    /// Порядок важности: ошибки, замечания, выключенное, в порядке.
    private static func rank(_ level: String) -> Int {
        switch level {
        case "bad": return 0
        case "warn": return 1
        case "off": return 2
        default: return 3
        }
    }

    private static func isProblem(_ level: String) -> Bool { level == "bad" || level == "warn" }

    /// Текст doctor одной фразой делится на короткий заголовок и пояснение: по первому ": ", ". " или скобке.
    /// "крышка: выключено, ..." дает "Крышка" и "выключено, ...", "прокси настроен (проверить ...)" дает
    /// "Прокси настроен" и "проверить ...". Без разделителя пояснения нет.
    static func split(_ text: String) -> (title: String, detail: String?) {
        let marks = [": ", ". ", " ("].compactMap { mark in text.range(of: mark).map { (mark, $0) } }
        guard let (mark, range) = marks.min(by: { $0.1.lowerBound < $1.1.lowerBound }), range.lowerBound > text.startIndex else {
            return (capitalized(text), nil)
        }
        var detail = String(text[range.upperBound...]).trimmingCharacters(in: .whitespaces)
        if mark == " (" {
            guard detail.hasSuffix(")") else { return (capitalized(text), nil) }
            detail.removeLast()
        }
        let head = String(text[..<range.lowerBound])
        return (capitalized(head), detail.isEmpty ? nil : detail)
    }

    /// Заголовок с заглавной буквы и без точки в конце.
    private static func capitalized(_ text: String) -> String {
        let s = text.hasSuffix(".") ? String(text.dropLast()) : text
        guard let first = s.first, first.isLowercase else { return s }
        return first.uppercased() + s.dropFirst()
    }

    private func checks(_ n: Int) -> String { l.count(n, "проверка", "проверки", "проверок", "check", "checks") }

    /// "1 ошибка, 2 замечания" или пусто, если проблем нет.
    private func problems(bad: Int, warn: Int) -> String {
        var parts: [String] = []
        if bad > 0 { parts.append(l.count(bad, "ошибка", "ошибки", "ошибок", "error", "errors")) }
        if warn > 0 { parts.append(l.count(warn, "замечание", "замечания", "замечаний", "warning", "warnings")) }
        return parts.joined(separator: ", ")
    }

    var body: some View {
        let rows = allRows
        let bad = rows.filter { $0.level == "bad" }.count
        let warn = rows.filter { $0.level == "warn" }.count
        header(total: rows.count, bad: bad, warn: warn)
        if data == nil {
            if loading || checkedAt == nil { ProgressView().controlSize(.small) } else {
                Text(l.t("Проверка не запустилась. Ошибку покажет команда agentmeister doctor в терминале.",
                         "The check didn't run. Run agentmeister doctor in a terminal to see the error."))
                    .font(.system(size: 12)).foregroundStyle(Ink.red)
            }
        }
        let groups = CheckGroup.allCases
            .map { g in (g, rows.filter { group(of: $0.check) == g }.sorted { Self.rank($0.level) < Self.rank($1.level) }) }
            .filter { !$0.1.isEmpty }
            // группа с только что исправленной проверкой идет выше остальных, где все в порядке: плашку видно сразу
            .sorted { (Self.rank($0.1.first?.level ?? "ok"), hasFix($0.0) ? 0 : 1, $0.0.rawValue)
                    < (Self.rank($1.1.first?.level ?? "ok"), hasFix($1.0) ? 0 : 1, $1.0.rawValue) }
        VStack(spacing: 10) {
            ForEach(groups, id: \.0) { g, items in
                groupCard(g, items)
            }
        }
        .task { await loadIfStale() }
        // демо settings-doctor-fixing, -failed, -fixed: строка крышки в каждом состоянии исправления
        .task {
            guard Demo.active, Demo.scene.hasPrefix("settings-doctor-fix") || Demo.scene == "settings-doctor-failed" else { return }
            try? await Task.sleep(for: .seconds(1.5))
            guard let row = data?.rows.first(where: { $0.check == "lid" }) else { return }
            let key = Self.key(row)
            let output = l.t("Ставлю /etc/sudoers.d/mnrh-pmset:\n  me ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0\nотменено, правило не поставлено",
                             "Installing /etc/sudoers.d/mnrh-pmset:\n  me ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1, /usr/bin/pmset -a disablesleep 0\ncanceled, the rule isn't installed")
            var run = FixRun(phase: .running, output: "", group: .mac, title: Self.split(row.text).title, args: ["lid", "setup", "--gui"])
            switch Demo.scene {
            case "settings-doctor-failed":
                run.phase = .failed
                run.output = output
            case "settings-doctor-fixed":
                run.phase = .done
                run.output = output.components(separatedBy: "\n").dropLast().joined(separator: "\n")
                showOutput.insert(key)
                data?.rows.removeAll { $0.check == "lid" }
            default: break
            }
            fixes[key] = run
        }
        // демо settings-doctor-toggle: группа Claude Code сама раскрывается и сворачивается, чтобы снять анимацию
        .task {
            guard Demo.active, Demo.scene == "settings-doctor-toggle" else { return }
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1.5))
                toggle(.claude)
            }
        }
    }

    private func header(total: Int, bad: Int, warn: Int) -> some View {
        HStack(spacing: 12) {
            Text(l.t("Диагностика", "Diagnostics")).font(.system(size: 20, weight: .semibold))
            if data != nil {
                if bad > 0 {
                    chip(problems(bad: bad, warn: warn), Ink.red, Ink.redChip, "exclamationmark.triangle.fill")
                } else if warn > 0 {
                    chip(problems(bad: bad, warn: warn), Ink.amber, Ink.warnChip, "exclamationmark.circle.fill")
                } else {
                    chip(l.t("все в порядке", "all good"), Ink.teal, Ink.tealChip, "checkmark")
                }
                Text(checks(total)).font(.system(size: 12)).foregroundStyle(Ink.muted)
            }
            Spacer()
            if let checkedAt {
                TimelineView(.periodic(from: .now, by: 30)) { context in
                    Text(context.date.timeIntervalSince(checkedAt) < 60 ? l.t("проверено только что", "checked just now")
                                                                        : l.t("проверено ", "checked ") + l.agoLong(checkedAt.timeIntervalSince1970))
                        .font(.system(size: 12)).foregroundStyle(Ink.muted)
                }
            }
            Button {
                Task { await load() }
            } label: {
                HStack(spacing: 6) {
                    if loading && data != nil { ProgressView().controlSize(.mini) }
                    Text(l.t("Проверить снова", "Check again"))
                }
            }
            .buttonStyle(PillStyle(small: true))
            .disabled(loading)
        }
    }

    private func groupCard(_ g: CheckGroup, _ items: [DoctorData.Row]) -> some View {
        let issues = items.filter { Self.isProblem($0.level) }
        let rest = items.filter { !Self.isProblem($0.level) }
        let fixed = fixes.filter { $0.value.group == g && $0.value.phase == .done }.sorted { $0.key < $1.key }
        let collapsible = issues.isEmpty && fixed.isEmpty
        let open = !collapsible || expanded.contains(g)
        let bad = issues.filter { $0.level == "bad" }.count
        let off = rest.filter { $0.level == "off" }.count
        let ok = rest.count - off
        let summary = [
            problems(bad: bad, warn: issues.count - bad),
            ok > 0 ? l.t("\(checks(ok)) в порядке", "\(checks(ok)) OK") : "",
            off > 0 ? l.t("выключено \(off)", "\(off) off") : ""
        ].filter { !$0.isEmpty }.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 0) {
            Button {
                guard collapsible else { return }
                toggle(g)
            } label: {
                HStack(spacing: 8) {
                    if collapsible {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 12))
                            .foregroundStyle(Ink.tealDot)
                    }
                    Text(title(g)).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.text)
                    Text("·").foregroundStyle(Ink.faint)
                    Text(summary).font(.system(size: 12))
                        .foregroundStyle(bad > 0 ? Ink.red : issues.isEmpty ? Ink.muted : Ink.amber)
                    Spacer(minLength: 0)
                    if collapsible {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(Ink.faint)
                            .rotationEffect(.degrees(open ? 90 : 0))
                    }
                }
                // поля карточки внутри кнопки: подсветка под курсором закрывает всю карточку, а у раскрытой ее шапку
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .contentShape(Rectangle())
            }
            .buttonStyle(HoverStyle(shape: AnyShape(UnevenRoundedRectangle(
                topLeadingRadius: 18, bottomLeadingRadius: open ? 0 : 18, bottomTrailingRadius: open ? 0 : 18,
                topTrailingRadius: 18, style: .continuous))))
            .allowsHitTesting(collapsible)
            .accessibilityAddTraits(collapsible ? .isButton : [])
            .accessibilityValue(collapsible ? (open ? l.t("развернуто", "expanded") : l.t("свернуто", "collapsed")) : "")

            // строки всегда в раскладке, а свернутая группа сжимает их до нулевой высоты и обрезает. Так они
            // раскрываются вниз из-под шапки, как шторка. Переход вставки сдвигал их вверх поверх шапки, а при
            // сворачивании они на миг ложились на соседнюю карточку
            VStack(alignment: .leading, spacing: 8) {
                ForEach(fixed, id: \.key) { key, run in
                    doneRow(run, key)
                }
                ForEach(Array(issues.enumerated()), id: \.offset) { _, row in
                    issueRow(row)
                }
                if !rest.isEmpty {
                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 280), spacing: 18, alignment: .topLeading)],
                              alignment: .leading, spacing: 7) {
                        ForEach(Array(rest.enumerated()), id: \.offset) { _, row in
                            okRow(row)
                        }
                    }
                    .padding(.horizontal, issues.isEmpty ? 0 : 2)
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .frame(height: open ? nil : 0, alignment: .top)
            .clipped()
            .opacity(open ? 1 : 0)
            .accessibilityHidden(!open)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .clipShape(.rect(cornerRadius: 18))
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
    }

    /// Раскрыть или свернуть группу. Анимация на все окно, а не на одну карточку: иначе карточки ниже прыгали
    /// на новое место сразу и на миг ложились на сворачиваемые строки.
    private func toggle(_ g: CheckGroup) {
        withAnimation(.snappy(duration: 0.28)) {
            if expanded.contains(g) { expanded.remove(g) } else { expanded.insert(g) }
        }
    }

    /// Плотная строка проверки в порядке: значок, заголовок и приглушенное пояснение той же строкой.
    private func okRow(_ row: DoctorData.Row) -> some View {
        let (title, detail) = Self.split(row.text)
        return HStack(alignment: .firstTextBaseline, spacing: 7) {
            mark(row.level).font(.system(size: 11))
            Group {
                if let detail {
                    Text("\(Text(title).foregroundStyle(Ink.text))  \(Text(detail).foregroundStyle(Ink.muted))")
                } else {
                    Text(title).foregroundStyle(Ink.text)
                }
            }
            .font(.system(size: 12))
            .lineLimit(2)
            .truncationMode(.middle)
            Spacer(minLength: 0)
        }
        .help(row.text)
        .accessibilityElement(children: .combine)
    }

    /// Ошибка или замечание: подсвеченная плашка, заголовок, пояснение целиком и "Исправить", если есть команда.
    /// Ошибка или замечание. Пока идет исправление, вместо кнопки индикатор. Если оно не удалось, строка
    /// красная, с концом вывода, "Повторить" и запасным "Открыть в терминале".
    private func issueRow(_ row: DoctorData.Row) -> some View {
        let (title, detail) = Self.split(row.text)
        let key = Self.key(row)
        let run = fixes[key]
        let failed = run?.phase == .failed
        let isBad = row.level == "bad" || failed
        return HStack(alignment: .top, spacing: 10) {
            mark(failed ? "bad" : row.level).font(.system(size: 13)).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(failed ? l.t("Не исправилось", "Not fixed") + ". " + title : title)
                    .font(.system(size: 12, weight: .medium)).foregroundStyle(isBad ? Ink.red : Ink.warn)
                if let detail {
                    Text(detail).font(.system(size: 12)).foregroundStyle(Ink.text2)
                }
                if failed, let run {
                    output(run.output.isEmpty ? l.t("Команда ничего не вывела.", "The command printed nothing.")
                                              : Self.tail(run.output))
                    HStack(spacing: 12) {
                        if let action = fix(row) {
                            Button(l.t("Повторить", "Try again")) { perform(action, row) }
                                .buttonStyle(.link).font(.system(size: 12))
                        }
                        // в терминале sudo сам спросит пароль: окно macOS там не нужно
                        UtilityButton(title: l.t("Открыть в терминале", "Open in Terminal"),
                                      args: run.args.filter { $0 != "--gui" }, small: true, mode: .terminal)
                    }
                    .padding(.top, 4)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .textSelection(.enabled)
            Spacer(minLength: 0)
            if run?.phase == .running {
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text(l.t("Исправляю", "Fixing")).font(.system(size: 12)).foregroundStyle(Ink.text2)
                }
                .padding(.top, 2)
            } else if !failed, let action = fix(row) {
                Button(l.t("Исправить", "Fix")) { perform(action, row) }
                    .buttonStyle(PillStyle(prominent: true, small: true))
                    .help(Self.helpText(action))
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(isBad ? Ink.redChip : Ink.warnChip))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(isBad ? Ink.redBorder : Ink.amberDot.opacity(0.35)))
    }

    /// Исправленная проверка: зеленая плашка до следующего "Проверить снова", вывод команды по клику.
    private func doneRow(_ run: FixRun, _ key: String) -> some View {
        let open = showOutput.contains(key)
        return HStack(alignment: .top, spacing: 10) {
            mark("ok").font(.system(size: 13)).padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                Text(l.t("Исправлено", "Fixed") + ". " + run.title).font(.system(size: 12, weight: .medium)).foregroundStyle(Ink.teal)
                if !run.output.isEmpty {
                    Button(open ? l.t("Скрыть", "Hide") : l.t("Подробнее", "Details")) {
                        withAnimation(.snappy(duration: 0.2)) {
                            if open { showOutput.remove(key) } else { showOutput.insert(key) }
                        }
                    }
                    .buttonStyle(.link).font(.system(size: 12))
                    if open { output(Self.tail(run.output, lines: 40)) }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 12).fill(Ink.tealChip))
    }

    private func output(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, design: .monospaced))
            .foregroundStyle(Ink.text2)
            .textSelection(.enabled)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: 8).fill(Ink.card))
            .padding(.top, 4)
    }

    /// Последние строки вывода: в ошибке важен конец.
    static func tail(_ text: String, lines: Int = 8) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).suffix(lines).joined(separator: "\n")
    }

    private static func helpText(_ action: FixAction) -> String {
        switch action {
        case .run(let args): return "agentmeister " + args.joined(separator: " ")
        case .proxy: return "Proxy"
        case .skills: return "agentmeister skills"
        case .runner: return "agentmeister host-run serve"
        }
    }

    private func chip(_ text: String, _ fg: Color, _ bg: Color, _ icon: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: icon).font(.system(size: 11, weight: .semibold))
            Text(text)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(fg)
        .padding(.horizontal, 12)
        .frame(height: 26)
        .background(Capsule().fill(bg))
    }

    @ViewBuilder
    private func mark(_ level: String) -> some View {
        switch level {
        case "ok": Image(systemName: "checkmark.circle.fill").foregroundStyle(Ink.tealDot)
        case "warn": Image(systemName: "exclamationmark.circle.fill").foregroundStyle(Ink.amberDot)
        case "off": Image(systemName: "minus.circle.fill").foregroundStyle(Ink.faint)
        default: Image(systemName: "xmark.circle.fill").foregroundStyle(Color(hex: 0xE5534B))
        }
    }

    /// keepFixes: перечитать после исправления и оставить его плашку. Иначе ("Проверить снова") плашки уходят.
    /// Последняя диагностика на время жизни приложения. @State раздела сбрасывается при каждом переходе между
    /// разделами, а app-state doctor запускает версии трех агентов, два MCP-handshake и security: это секунды CPU.
    @MainActor private static var last: (data: DoctorData?, at: Date)?

    /// Вход в раздел: свежий ответ (до 5 минут) показывается сразу, иначе проверка заново. Кнопка "Проверить
    /// снова" и исправления проверяют всегда.
    private func loadIfStale() async {
        if !Demo.active, let last = Self.last, Date().timeIntervalSince(last.at) < 300 {
            data = last.data
            checkedAt = last.at
            return
        }
        await load()
    }

    private func load(keepFixes: Bool = false) async {
        loading = true
        let fresh = await backend.doctor()
        let now = Date()
        // пустой ответ не запоминаем: иначе раздел пять минут ждал бы проверку, которая уже не придет
        if let fresh { Self.last = (fresh, now) }
        withAnimation(.snappy(duration: 0.28)) {
            data = fresh
            checkedAt = now
            if !keepFixes { fixes = fixes.filter { $0.value.phase == .running } }
        }
        loading = false
    }
}


/// Маски строкой чипов с крестиком: нажатие убирает маску.
struct FlowChips: View {
    let items: [String]
    let remove: (String) -> Void

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) { chips }
            VStack(alignment: .leading, spacing: 6) { chips }
        }
    }

    @ViewBuilder private var chips: some View {
        ForEach(items, id: \.self) { item in
            Button { remove(item) } label: {
                HStack(spacing: 6) {
                    Text(item).font(.system(size: 12, design: .monospaced))
                    Image(systemName: "xmark").font(.system(size: 9, weight: .semibold)).foregroundStyle(Ink.muted)
                }
                .padding(.horizontal, 10).padding(.vertical, 4)
                .background(Capsule().fill(Ink.chip))
            }
            .buttonStyle(.plain)
            .help(item)
        }
    }
}


/// Что ставит agentmeister setup для Claude Code, по шагам. Выбранные уходят в setup --steps, остальные не трогаются.
struct SetupStepsSheet: View {
    @EnvironmentObject var settings: SettingsState
    private var backend: Backend { Backend.main! }
    @Environment(\.commandHost) private var host
    @Environment(\.dismiss) private var dismiss
    @AppStorage("settingsSection") private var section = SettingsSection.general.rawValue
    @State private var chosen: Set<String> = ["commands", "hooks", "zsh", "mcp", "notify-app", "promptsill"]

    var l: L { L(settings.state.lang) }

    private var steps: [(String, String, String)] {
        [("commands", l.t("Слэш-команды", "Slash commands"),
          l.t("/restart, /slim, /todo, /parallel и другие в ~/.claude/commands. Свои команды с теми же именами не трогаются.",
              "/restart, /slim, /todo, /parallel and others in ~/.claude/commands. Your own commands with the same names stay.")),
         ("hooks", l.t("Хуки Claude Code", "Claude Code hooks"),
          l.t("Уведомления, guard, humanize, buildlog, справка на старте и строка состояния в ~/.claude/settings.json. Переписки хранятся год.",
              "Notifications, guard, humanize, buildlog, session-start notes and the status line in ~/.claude/settings.json. Transcripts are kept a year.")),
         ("zsh", l.t("Хук zsh", "zsh hook"),
          l.t("Строка в ~/.zshrc, без нее /restart в iTerm2 и Terminal не откроет сессию снова.",
              "A line in ~/.zshrc; without it /restart can't reopen the session in iTerm2 or Terminal.")),
         ("mcp", l.t("MCP-сервер agentmeister", "agentmeister MCP server"),
          l.t("Поиск по сессиям, open_claude, open_codex, open_terminal, бэклог и другие инструменты. Инструменты чтения "
                + "разрешены без вопроса.",
              "Session search, open_claude, open_codex, open_terminal, the backlog and other tools. Read-only tools are allowed without asking.")),
         ("notify-app", l.t("Приложение уведомлений", "Notification app"),
          l.t("Маленькое приложение для уведомлений \"Claude ждет\" и звук в ~/Library/Sounds. Нужен swiftc.",
              "A small app for \"Claude is waiting\" notifications and a sound in ~/Library/Sounds. Needs swiftc.")),
         ("promptsill", l.t("Строка promptsill", "promptsill status line"),
          l.t("Контекст, лимиты и proxy под полем ввода. Ставится через Homebrew, если его нет.",
              "Context, limits and proxy under the prompt. Installed through Homebrew if missing."))]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(l.t("Что поставить для Claude Code", "What to install for Claude Code")).font(.system(size: 20, weight: .semibold))
            VStack(alignment: .leading, spacing: 10) {
                ForEach(steps, id: \.0) { id, title, text in
                    Toggle(isOn: Binding(get: { chosen.contains(id) }, set: { on in if on { chosen.insert(id) } else { chosen.remove(id) } })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(title).fontWeight(.semibold)
                            Text(text).font(.system(size: 12)).foregroundStyle(Ink.muted).fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    .toggleStyle(.checkbox)
                }
            }
            Note(text: l.t("Невыбранные шаги не трогаются, уже поставленное остается. Убрать все: agentmeister setup --remove.",
                           "Unchecked steps are left as they are, anything already installed stays. To remove everything: agentmeister setup --remove."))
            if settings.state.proxy?.configured != true {
                HStack(spacing: 6) {
                    Note(text: l.t("Proxy для сессий настраивается отдельно.", "The session proxy is set up separately."))
                    Button(l.t("Открыть раздел Proxy", "Open the Proxy section")) {
                        dismiss()
                        section = SettingsSection.proxy.rawValue
                    }
                    .buttonStyle(.link).font(.system(size: 12))
                }
            }
            HStack {
                Spacer()
                Button(l.cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button(l.t("Поставить", "Install")) {
                    let ids = steps.map(\.0).filter { chosen.contains($0) }
                    install(ids)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(chosen.isEmpty)
            }
        }
        .padding(24)
        .frame(width: 520)
    }

    /// setup --yes в листе команды: без терминала и без вопросов, выбранное уже решено здесь. Лист открывается,
    /// когда этот лист уже закрылся: два листа одного окна сразу не показать.
    private func install(_ ids: [String]) {
        let args = ["setup", "--yes", "--steps", ids.joined(separator: ",")]
        let title = l.t("Поставить для Claude Code", "Install for Claude Code")
        let host = self.host
        let backend = self.backend
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
            CommandRuns.shared.start(args, title: title, icon: "puzzlepiece.extension", host: host, sheet: true) {
                backend.refresh()
            }
        }
    }
}


extension TerminalThemes.Resolved {
    /// Темная ли тема: по яркости фона.
    var isDark: Bool {
        let c = background.usingColorSpace(.sRGB) ?? background
        return 0.299 * c.redComponent + 0.587 * c.greenComponent + 0.114 * c.blueComponent < 0.5
    }

    /// Цвет ANSI номер i как цвет SwiftUI.
    func color(_ i: Int) -> Color {
        let c = ansi[min(max(i, 0), ansi.count - 1)]
        return Color(red: Double(c.red) / 65535, green: Double(c.green) / 65535, blue: Double(c.blue) / 65535)
    }
}

/// Группа настроек как в Системных настройках macOS: заголовок над блоком, ряды внутри разделены линиями.
struct SettingsGroup<Content: View>: View {
    let title: String
    var subtitle: String? = nil
    @ViewBuilder var content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 10) {
                Text(title).font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.label).settingsAnchor(title)
                if let subtitle { Text(subtitle).font(.system(size: 12)).foregroundStyle(Ink.faint) }
            }
            .padding(.leading, 4)
            VStack(alignment: .leading, spacing: 0, content: content)
                .padding(.horizontal, 14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 12).fill(Ink.card))
                .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.hairline))
        }
    }
}

/// Карточка темы в сетке настроек: кусок терминала в ее цветах и название.
struct ThemeCard: View {
    let name: String
    let colors: TerminalThemes.Resolved
    let active: Bool
    let badge: String?
    let action: () -> Void
    @State private var hover = false

    var body: some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 0) {
                VStack(alignment: .leading, spacing: 1) {
                    Text("❯ ").foregroundStyle(colors.color(5)) + Text("build debug")
                    Text("● ").foregroundStyle(colors.color(2)) + Text("Bash(swift build)")
                    Text("+ added ").foregroundStyle(colors.color(2)) + Text("- gone").foregroundStyle(colors.color(1))
                    HStack(spacing: 3) {
                        ForEach(1..<7, id: \.self) { i in
                            RoundedRectangle(cornerRadius: 2).fill(colors.color(i)).frame(width: 11, height: 5)
                        }
                    }
                    .padding(.top, 5)
                }
                .font(.system(size: 9.5, design: .monospaced))
                .lineLimit(1)
                .foregroundStyle(Color(nsColor: colors.foreground))
                .padding(9)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(nsColor: colors.background))
                // метка на образце, а не рядом с названием: вдвоем в карточку они не помещаются
                .overlay(alignment: .topTrailing) {
                    if let badge {
                        Text(badge)
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(RoundedRectangle(cornerRadius: 4).fill(Color.accentColor))
                            .padding(7)
                    }
                }
                Text(name).font(.system(size: 11, weight: .medium)).foregroundStyle(Ink.text).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 9)
                .padding(.vertical, 7)
            }
            .background(Ink.card)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12)
                .strokeBorder(active ? Color.accentColor : badge != nil ? Color.accentColor.opacity(0.45) : hover ? Ink.buttonBorder : Ink.hairline,
                              lineWidth: active ? 2 : 1))
            .contentShape(RoundedRectangle(cornerRadius: 12))
        }
        .buttonStyle(.plain)
        .onHover { hover = $0 }
        .accessibilityLabel(name)
        .accessibilityAddTraits(active ? .isSelected : [])
        .help(name)
    }
}

/// Форма курсора: черта, блок или подчеркивание.
struct CaretShape: View {
    let shape: String
    let color: Color
    let height: CGFloat

    var body: some View {
        switch shape {
        case "Block": Rectangle().fill(color.opacity(0.85)).frame(width: height * 0.55, height: height)
        case "Underline": Rectangle().fill(color).frame(width: height * 0.55, height: 2)
        default: Rectangle().fill(color).frame(width: 2, height: height)
        }
    }
}

/// Курсор в примере терминала: форма из настройки, мигает, если она мигающая.
struct PreviewCaret: View {
    let style: String
    let color: Color
    let size: Double

    var body: some View {
        let shape = style.hasSuffix("Block") ? "Block" : style.hasSuffix("Underline") ? "Underline" : "Bar"
        Group {
            // таймер только у мигающего курсора: неподвижному перерисовываться незачем
            if style.hasPrefix("blink") {
                TimelineView(.periodic(from: .now, by: 0.55)) { context in
                    let on = Int(context.date.timeIntervalSinceReferenceDate / 0.55) % 2 == 0
                    CaretShape(shape: shape, color: color, height: size * 1.2)
                        .opacity(on ? 1 : 0)
                }
            } else {
                CaretShape(shape: shape, color: color, height: size * 1.2)
            }
        }
        .frame(height: size * 1.2, alignment: .bottom)
    }
}
