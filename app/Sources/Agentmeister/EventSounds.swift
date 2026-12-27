import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// Звуки событий из app-state (libexec/agentmeister/lib/sounds.py): агент закончил, агент спрашивает, подзадача
/// закончилась. done играет баннер, ask баннер или само приложение, subtask только приложение.
struct EventSounds: Decodable, Hashable {
    struct Sound: Decodable, Hashable, Identifiable {
        /// Группа и имя: own:Prompt, iphone:Chord, mac:Glass, file:Имя.
        let id: String
        let path: String

        var name: String { id.firstIndex(of: ":").map { String(id[id.index(after: $0)...]) } ?? id }
        var group: Group { id.firstIndex(of: ":").flatMap { Group(rawValue: String(id[..<$0])) } ?? .own }

        /// Glass есть и в macOS, и в iPhone, поэтому у чужих звуков видно, откуда они.
        func label(_ l: L) -> String { group == .own ? name : "\(name) · \(group.title(l))" }
    }

    enum Group: String, CaseIterable {
        case own, iphone, mac, file

        func title(_ l: L) -> String {
            switch self {
            case .own: return "Agentmeister"
            case .iphone: return "iPhone"
            case .mac: return "macOS"
            case .file: return l.t("Свои файлы", "Your files")
            }
        }
    }

    enum Event: String, CaseIterable { case done, ask, subtask }

    /// nil: звук выключен.
    var done: Sound?
    var ask: Sound?
    var subtask: Sound?
    /// Список на выбор, только в ответе для настроек.
    var choices: [Sound]?

    subscript(event: Event) -> Sound? {
        switch event {
        case .done: return done
        case .ask: return ask
        case .subtask: return subtask
        }
    }

    /// Группы с подходящими звуками, по порядку. Ищет по имени и по названию группы.
    func found(_ query: String, _ l: L) -> [(group: Group, sounds: [Sound])] {
        let q = query.trimmingCharacters(in: .whitespaces)
        return Group.allCases.compactMap { group in
            let all = (choices ?? []).filter { $0.group == group }
            let fit = q.isEmpty || group.title(l).localizedCaseInsensitiveContains(q) ? all
                : all.filter { $0.name.localizedCaseInsensitiveContains(q) }
            return fit.isEmpty ? nil : (group, fit)
        }
    }

    /// Что играть сейчас. CLI старше приложения про звуки не говорит: остается прежний свой звук.
    @MainActor static func path(_ event: Event) -> String? {
        if let sounds = Backend.main?.state.sounds { return sounds[event]?.path }
        return LoginEnvironment.besideCLI("share/agentmeister/notify/Agentmeister-\(event == .ask ? "Question" : "Subtask").wav")
    }

    static let movedKey = "notify.soundsMoved"
    @MainActor private static var moving = false

    /// Переключатели звуков вопроса и подзадачи раньше жили в самом приложении. Один раз передаем их CLI: у кого звук
    /// был выключен, у того он и останется выключен. Заодно CLI вне песочницы готовит файлы для баннеров.
    @MainActor static func move(_ backend: Backend) {
        let defaults = UserDefaults.standard
        guard !Demo.active, !moving, backend.state.sounds != nil, !defaults.bool(forKey: movedKey) else { return }
        moving = true
        let on = ["notify.questionSound", "notify.subtaskSound"].map { defaults.object(forKey: $0) as? Bool ?? true ? "on" : "off" }
        Task {
            if await backend.perform(["notify", "sound", "migrate"] + on, quiet: true) { defaults.set(true, forKey: movedKey) }
            moving = false
        }
    }
}

/// Играет звук из файла. Новый звук обрывает прежний: в списке слушают один за другим.
@MainActor
enum SoundPlayer {
    private static var current: NSSound?

    static func play(_ path: String) {
        current?.stop()
        current = NSSound(contentsOfFile: path, byReference: true)
        current?.play()
    }
}

/// Вопрос вкладки озвучивают приложение и баннер из хука. Кто сыграл первым, кладет отметку
/// ~/.cache/agentmeister/app/asked/<вкладка>.app или .banner, и второй об этом вопросе молчит (sounds.py).
/// Папка открыта сессиям на запись: из нее берется только время файла.
enum AskStamp {
    static let seconds: TimeInterval = 15

    static func bannerPlayed(_ tab: UUID, in dir: String, now: Date = Date()) -> Bool {
        let path = (dir as NSString).appendingPathComponent(tab.uuidString.lowercased() + ".banner")
        guard let at = (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date else { return false }
        return (0..<seconds).contains(now.timeIntervalSince(at))
    }

    static func appPlayed(_ tab: UUID, in dir: String) {
        let path = (dir as NSString).appendingPathComponent(tab.uuidString.lowercased() + ".app")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        // атомарная запись ставит новый файл на место прежнего, а не пишет по ссылке
        try? Data().write(to: URL(fileURLWithPath: path), options: .atomic)
    }
}

/// Строка события в настройках: чип со звуком открывает список, рядом прослушивание.
struct EventSoundRow: View {
    let event: EventSounds.Event
    let sounds: EventSounds
    let l: L
    let reload: () async -> Void
    @State private var open = false

    static func title(_ event: EventSounds.Event, _ l: L) -> String {
        switch event {
        case .done: return l.t("Агент закончил", "Agent finished")
        case .ask: return l.t("Агент спрашивает", "Agent asks")
        case .subtask: return l.t("Подзадача закончилась", "Subtask finished")
        }
    }

    private var detail: String {
        switch event {
        case .done: return l.t("Долгий ход закончен или оборвался, либо агент минуту ждет тебя", "A long turn finished or was cut off, or the agent has waited a minute for you")
        case .ask: return l.t("Вопрос, разрешение или план, если на вкладку не смотришь", "A question, a permission or a plan, when you aren't looking at the tab")
        case .subtask: return l.t("Фоновый агент, команда в фоне или весь workflow", "A background agent, a background command or a whole workflow")
        }
    }

    var body: some View {
        let current = sounds[event]
        SettingsRow(Self.title(event, l), detail, titleFont: .system(size: 13, weight: .medium)) {
            HStack(spacing: 8) {
                Button { open.toggle() } label: {
                    SoundChipLabel(text: current?.label(l) ?? l.t("Без звука", "No sound"))
                }
                .buttonStyle(ChipStyle())
                .help(current?.label(l) ?? "")
                .accessibilityLabel(l.t("Звук: ", "Sound: ") + Self.title(event, l))
                .accessibilityValue(current?.label(l) ?? l.t("Без звука", "No sound"))
                .task {
                    // демо: список звуков открыт, когда до раздела уже прокрутили
                    guard Demo.scene == "settings-notify-sound", event == .done else { return }
                    try? await Task.sleep(for: .seconds(4))
                    open = true
                }
                .popover(isPresented: $open, arrowEdge: .bottom) {
                    SoundPicker(event: event, sounds: sounds, l: l, reload: reload) { open = false }
                }
                Button { if let current { SoundPlayer.play(current.path) } } label: { Label(l.t("Прослушать", "Play"), systemImage: "speaker.wave.2") }
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .help(l.t("Прослушать", "Play"))
                    .disabled(current == nil)
            }
        }
    }
}

/// Подпись чипа одной ширины для любого звука. К чипу привязано окно со списком: от ширины по названию оно
/// прыгало после каждого клика, а описание слева переносилось заново.
struct SoundChipLabel: View {
    let text: String

    var body: some View {
        HStack(spacing: 6) {
            Text(text).lineLimit(1).truncationMode(.middle)
            Spacer(minLength: 0)
            Image(systemName: "chevron.up.chevron.down").font(.system(size: 9, weight: .semibold))
        }
        .frame(width: 150)
    }
}

/// Что отмечено в списке звуков: текущий звук события и тот, который послушали последним. off значит без звука.
struct SoundChoice: Equatable {
    var current: String
    var heard: String?

    /// Что поставит кнопка «Выбрать». nil: слушали текущий или еще ничего.
    var pending: String? { heard == current ? nil : heard }
}

/// Список звуков. Клик только играет звук и подсвечивает его: слушают несколько подряд. Ставит звук кнопка «Выбрать»
/// или ↩, и список закрывается. Закрыли без нее, звук прежний.
struct SoundPicker: View {
    let event: EventSounds.Event
    let sounds: EventSounds
    let l: L
    let reload: () async -> Void
    let close: () -> Void
    @State private var query = ""
    @State private var heard: String?
    @State private var busy = false
    @FocusState private var searching: Bool

    private var choice: SoundChoice { SoundChoice(current: sounds[event]?.id ?? "off", heard: heard) }

    var body: some View {
        let groups = sounds.found(query, l)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").font(.system(size: 12)).foregroundStyle(Ink.muted)
                TextField(l.t("Найти звук", "Find a sound"), text: $query).textFieldStyle(.plain).focused($searching)
            }
            .font(.system(size: 13))
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(RoundedRectangle(cornerRadius: 9).fill(Ink.card))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(searching ? Ink.modeOnBorder : Ink.hairline))
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(groups, id: \.group) { found in
                        SectionCaption(text: found.group.title(l)).padding(.horizontal, 8).padding(.top, 6)
                        LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 4), count: 3), alignment: .leading, spacing: 2) {
                            ForEach(found.sounds) { sound in cell(sound) }
                        }
                    }
                    if groups.isEmpty {
                        Text(l.t("Ничего не нашлось", "Nothing found")).font(.system(size: 12)).foregroundStyle(Ink.muted)
                            .frame(maxWidth: .infinity, minHeight: 60)
                    }
                }
            }
            .frame(height: 340)
            HStack(spacing: 8) {
                Button(l.t("Добавить файл…", "Add a file…"), action: add).buttonStyle(PillStyle(small: true))
                Button(l.t("Без звука", "No sound")) { heard = "off" }.buttonStyle(ChipStyle(on: (choice.pending ?? choice.current) == "off"))
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                Button(l.t("Выбрать", "Choose"), action: choose)
                    .buttonStyle(PillStyle(prominent: true, small: true))
                    .keyboardShortcut(.defaultAction)
                    .disabled(choice.pending == nil || busy)
            }
            Text(l.t("Нажатие только играет звук, ставит его кнопка «Выбрать». Свой файл станет короче 5 секунд, подойдет и ogg с Android.",
                     "A click only plays a sound, Choose sets it. Your own file is cut to 5 seconds, ogg from Android works too."))
                .font(.system(size: 11)).foregroundStyle(Ink.faint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(14)
        .frame(width: 460)
        .task {
            // демо: звук послушали, но еще не выбрали
            guard Demo.scene == "settings-notify-sound" else { return }
            heard = "own:Drop"
        }
    }

    private func cell(_ sound: EventSounds.Sound) -> some View {
        let on = choice.current == sound.id, waits = choice.pending == sound.id
        return HStack(spacing: 0) {
            Button {
                SoundPlayer.play(sound.path)
                heard = sound.id
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: on ? "checkmark" : waits ? "speaker.wave.2.fill" : "play.fill").font(.system(size: 9, weight: .semibold)).frame(width: 12)
                    Text(sound.name).font(.system(size: 12, weight: on || waits ? .medium : .regular)).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .foregroundStyle(on || waits ? Ink.modeOn : Ink.text2)
                .padding(.horizontal, 8)
                .frame(height: 28)
                .background(RoundedRectangle(cornerRadius: 8).fill(waits ? Ink.modeOnBg : .clear))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(waits ? Ink.modeOnBorder : .clear))
            }
            .buttonStyle(HoverStyle(shape: AnyShape(RoundedRectangle(cornerRadius: 8))))
            .help(sound.name)
            .accessibilityAddTraits(on ? .isSelected : [])
            if sound.group == .file {
                Button { run(["remove", sound.id]) } label: { Label(l.t("Удалить звук", "Remove the sound"), systemImage: "trash") }
                    .buttonStyle(ChipStyle(iconOnly: true))
                    .help(l.t("Удалить звук", "Remove the sound"))
            }
        }
    }

    private func choose() {
        guard let id = choice.pending else { return }
        run([event.rawValue, id], then: close)
    }

    /// then: только если CLI согласился.
    private func run(_ args: [String], then: @escaping () -> Void = {}) {
        busy = true
        Task {
            let done = await Backend.main!.perform(["notify", "sound"] + args)
            await reload()
            busy = false
            if let heard, heard != "off", sounds.choices?.contains(where: { $0.id == heard }) == false { self.heard = nil }
            if done { then() }
        }
    }

    private func add() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        // ogg и m4r названы отдельно: не каждая macOS считает их звуком
        panel.allowedContentTypes = [.audio] + ["ogg", "oga", "m4r"].compactMap { UTType(filenameExtension: $0) }
        panel.prompt = l.t("Добавить", "Add")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        run(["add", url.path])
    }
}
