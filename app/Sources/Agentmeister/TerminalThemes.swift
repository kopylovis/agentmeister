import AppKit
import SwiftTerm

/// Тема терминала: фон, текст, курсор, выделение и 16 цветов ANSI. Цвета строками "#RRGGBB".
/// Встроенные темы "window" и "dark" повторяют прежние настройки: цвета окна (светлые или темные) и всегда темные.
struct TerminalTheme: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var background: String
    var foreground: String
    var cursor: String?
    var selection: String?
    var ansi: [String]?
}

@MainActor
enum TerminalThemes {
    /// Готовые палитры с открытыми лицензиями (Solarized, Gruvbox, Tomorrow, Dracula, Catppuccin, Tokyo Night, Nord,
    /// One Dark, Rosé Pine, Kanagawa, Everforest, GitHub Primer: MIT).
    static let builtins: [TerminalTheme] = [
        TerminalTheme(id: "catppuccin-mocha", name: "Catppuccin Mocha", background: "#1e1e2e", foreground: "#cdd6f4",
                      cursor: "#f5e0dc", selection: "#585b70",
                      ansi: ["#45475a", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#bac2de",
                             "#585b70", "#f38ba8", "#a6e3a1", "#f9e2af", "#89b4fa", "#f5c2e7", "#94e2d5", "#a6adc8"]),
        TerminalTheme(id: "catppuccin-latte", name: "Catppuccin Latte", background: "#eff1f5", foreground: "#4c4f69",
                      cursor: "#dc8a78", selection: "#acb0be",
                      ansi: ["#5c5f77", "#d20f39", "#40a02b", "#df8e1d", "#1e66f5", "#ea76cb", "#179299", "#acb0be",
                             "#6c6f85", "#d20f39", "#40a02b", "#df8e1d", "#1e66f5", "#ea76cb", "#179299", "#bcc0cc"]),
        TerminalTheme(id: "tokyo-night", name: "Tokyo Night", background: "#1a1b26", foreground: "#c0caf5",
                      cursor: "#c0caf5", selection: "#283457",
                      ansi: ["#15161e", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#a9b1d6",
                             "#414868", "#f7768e", "#9ece6a", "#e0af68", "#7aa2f7", "#bb9af7", "#7dcfff", "#c0caf5"]),
        TerminalTheme(id: "nord", name: "Nord", background: "#2e3440", foreground: "#d8dee9",
                      cursor: "#d8dee9", selection: "#434c5e",
                      ansi: ["#3b4252", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#88c0d0", "#e5e9f0",
                             "#4c566a", "#bf616a", "#a3be8c", "#ebcb8b", "#81a1c1", "#b48ead", "#8fbcbb", "#eceff4"]),
        TerminalTheme(id: "one-dark", name: "One Dark", background: "#282c34", foreground: "#abb2bf",
                      cursor: "#528bff", selection: "#3e4451",
                      ansi: ["#282c34", "#e06c75", "#98c379", "#e5c07b", "#61afef", "#c678dd", "#56b6c2", "#abb2bf",
                             "#5c6370", "#e06c75", "#98c379", "#e5c07b", "#61afef", "#c678dd", "#56b6c2", "#ffffff"]),
        TerminalTheme(id: "rose-pine", name: "Rosé Pine", background: "#191724", foreground: "#e0def4",
                      cursor: "#524f67", selection: "#403d52",
                      ansi: ["#26233a", "#eb6f92", "#31748f", "#f6c177", "#9ccfd8", "#c4a7e7", "#ebbcba", "#e0def4",
                             "#6e6a86", "#eb6f92", "#31748f", "#f6c177", "#9ccfd8", "#c4a7e7", "#ebbcba", "#e0def4"]),
        TerminalTheme(id: "rose-pine-dawn", name: "Rosé Pine Dawn", background: "#faf4ed", foreground: "#575279",
                      cursor: "#cecacd", selection: "#dfdad9",
                      ansi: ["#f2e9e1", "#b4637a", "#286983", "#ea9d34", "#56949f", "#907aa9", "#d7827e", "#575279",
                             "#9893a5", "#b4637a", "#286983", "#ea9d34", "#56949f", "#907aa9", "#d7827e", "#575279"]),
        TerminalTheme(id: "kanagawa", name: "Kanagawa", background: "#1f1f28", foreground: "#dcd7ba",
                      cursor: "#c8c093", selection: "#2d4f67",
                      ansi: ["#090618", "#c34043", "#76946a", "#c0a36e", "#7e9cd8", "#957fb8", "#6a9589", "#c8c093",
                             "#727169", "#e82424", "#98bb6c", "#e6c384", "#7fb4ca", "#938aa9", "#7aa89f", "#dcd7ba"]),
        TerminalTheme(id: "everforest-dark", name: "Everforest Dark", background: "#2d353b", foreground: "#d3c6aa",
                      cursor: "#d3c6aa", selection: "#543a48",
                      ansi: ["#343f44", "#e67e80", "#a7c080", "#dbbc7f", "#7fbbb3", "#d699b6", "#83c092", "#859289",
                             "#868d80", "#e67e80", "#a7c080", "#dbbc7f", "#7fbbb3", "#d699b6", "#83c092", "#9da9a0"]),
        TerminalTheme(id: "github-dark", name: "GitHub Dark", background: "#0d1117", foreground: "#e6edf3",
                      cursor: "#2f81f7", selection: "#264f78",
                      ansi: ["#484f58", "#ff7b72", "#3fb950", "#d29922", "#58a6ff", "#bc8cff", "#39c5cf", "#b1bac4",
                             "#6e7681", "#ffa198", "#56d364", "#e3b341", "#79c0ff", "#d2a8ff", "#56d4dd", "#ffffff"]),
        TerminalTheme(id: "github-light", name: "GitHub Light", background: "#ffffff", foreground: "#1f2328",
                      cursor: "#0969da", selection: "#b6e3ff",
                      ansi: ["#24292f", "#cf222e", "#116329", "#4d2d00", "#0969da", "#8250df", "#1b7c83", "#6e7781",
                             "#57606a", "#a40e26", "#1a7f37", "#633c01", "#218bff", "#a475f9", "#3192aa", "#8c959f"]),
        TerminalTheme(id: "gruvbox-dark", name: "Gruvbox Dark", background: "#282828", foreground: "#ebdbb2",
                      cursor: "#ebdbb2", selection: "#504945",
                      ansi: ["#282828", "#cc241d", "#98971a", "#d79921", "#458588", "#b16286", "#689d6a", "#a89984",
                             "#928374", "#fb4934", "#b8bb26", "#fabd2f", "#83a598", "#d3869b", "#8ec07c", "#ebdbb2"]),
        TerminalTheme(id: "gruvbox-light", name: "Gruvbox Light", background: "#fbf1c7", foreground: "#3c3836",
                      cursor: "#3c3836", selection: "#d5c4a1",
                      ansi: ["#fbf1c7", "#cc241d", "#98971a", "#d79921", "#458588", "#b16286", "#689d6a", "#7c6f64",
                             "#928374", "#9d0006", "#79740e", "#b57614", "#076678", "#8f3f71", "#427b58", "#3c3836"]),
        TerminalTheme(id: "solarized-dark", name: "Solarized Dark", background: "#002b36", foreground: "#839496",
                      cursor: "#93a1a1", selection: "#073642", ansi: solarized),
        TerminalTheme(id: "solarized-light", name: "Solarized Light", background: "#fdf6e3", foreground: "#657b83",
                      cursor: "#586e75", selection: "#eee8d5", ansi: solarized),
        TerminalTheme(id: "tomorrow-night", name: "Tomorrow Night", background: "#1d1f21", foreground: "#c5c8c6",
                      cursor: "#c5c8c6", selection: "#373b41",
                      ansi: ["#1d1f21", "#cc6666", "#b5bd68", "#f0c674", "#81a2be", "#b294bb", "#8abeb7", "#c5c8c6",
                             "#969896", "#cc6666", "#b5bd68", "#f0c674", "#81a2be", "#b294bb", "#8abeb7", "#ffffff"]),
        TerminalTheme(id: "dracula", name: "Dracula", background: "#282a36", foreground: "#f8f8f2",
                      cursor: "#f8f8f2", selection: "#44475a",
                      ansi: ["#21222c", "#ff5555", "#50fa7b", "#f1fa8c", "#bd93f9", "#ff79c6", "#8be9fd", "#f8f8f2",
                             "#6272a4", "#ff6e6e", "#69ff94", "#ffffa5", "#d6acff", "#ff92df", "#a4ffff", "#ffffff"]),
    ]

    /// Свои цвета приложения: темная и светлая пары, как у окна. В сетке тем идут первыми.
    static let appThemes: [(id: String, name: String)] = [("dark", "Agentmeister Dark"), ("light", "Agentmeister Light")]

    private static let solarized = ["#073642", "#dc322f", "#859900", "#b58900", "#268bd2", "#d33682", "#2aa198", "#eee8d5",
                                    "#002b36", "#cb4b16", "#586e75", "#657b83", "#839496", "#6c71c4", "#93a1a1", "#fdf6e3"]

    /// Свои темы, собранные в редакторе или импортированные из iTerm2 и Ghostty: по файлу JSON на тему.
    static var userDir: String { testDir ?? (AppDirs.config as NSString).appendingPathComponent("terminal-themes") }
    /// Папка вместо userDir в тестах.
    static var testDir: String?

    /// Свои темы читаются с диска один раз: resolve зовется при каждой отрисовке вкладки. Импорт и удаление
    /// сбрасывают кеш, а раздел "Терминал" перечитывает папку, когда открывается.
    private static var cached: [TerminalTheme]?

    static func user() -> [TerminalTheme] {
        if let cached { return cached }
        let themes = readUser()
        cached = themes
        return themes
    }

    static func reloadUser() -> [TerminalTheme] {
        cached = nil
        return user()
    }

    private static func readUser() -> [TerminalTheme] {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: userDir)) ?? []).filter { $0.hasSuffix(".json") }.sorted()
        return names.compactMap { name in
            fm.contents(atPath: (userDir as NSString).appendingPathComponent(name))
                .flatMap { try? JSONDecoder().decode(TerminalTheme.self, from: $0) }
        }
    }

    static func theme(_ id: String) -> TerminalTheme? {
        builtins.first { $0.id == id } ?? user().first { $0.id == id }
    }

    /// Цвета для вкладки. Тема "window" берет светлую или темную пару от окна, "dark" всегда темную.
    struct Resolved: Equatable {
        let key: String
        let background: NSColor
        let foreground: NSColor
        let cursor: NSColor
        let selection: NSColor?
        let ansi: [SwiftTerm.Color]
    }

    static func resolve(_ id: String, windowDark: Bool) -> Resolved {
        // "window" меняет тему вместе с окном: у светлого и темного окна своя тема из настроек
        if id == "window" {
            let slot = windowDark ? TerminalPrefs.darkColors : TerminalPrefs.lightColors
            if slot != "window" { return resolve(slot, windowDark: windowDark) }
        }
        // пока открыт редактор, вкладки с правленой темой показывают черновик
        if let draft, draft.source == id, let r = resolved(draft.theme, key: "draft|" + fingerprint(draft.theme)) { return r }
        // "window", "dark" и "light" не темы из списка: папку тем ради них не читаем.
        // У своей темы цвета меняются под тем же id, поэтому в ключ входят и они: иначе вкладка не перекрасится.
        if id != "window", id != "dark", id != "light", let t = theme(id),
           let r = resolved(t, key: id.hasPrefix("user-") ? id + "|" + fingerprint(t) : id) { return r }
        let dark = id == "dark" || (id != "light" && windowDark)
        return Resolved(key: dark ? "dark" : "light", background: dark ? NSColor(hex: 0x08090B) : .white,
                        foreground: dark ? NSColor(hex: 0xD9DBE1) : NSColor(hex: 0x24262B),
                        cursor: dark ? .white : .black, selection: nil, ansi: SwiftTerm.Color.terminalAppColors)
    }

    /// Цвета темы как есть, без подмены черновиком. nil, если фон или текст не читаются.
    static func resolved(_ t: TerminalTheme, key: String) -> Resolved? {
        guard let bg = color(t.background), let fg = color(t.foreground) else { return nil }
        let ansi = (t.ansi ?? []).compactMap(termColor)
        return Resolved(key: key, background: bg, foreground: fg, cursor: t.cursor.flatMap(color) ?? fg,
                        selection: t.selection.flatMap(color), ansi: ansi.count == 16 ? ansi : SwiftTerm.Color.terminalAppColors)
    }

    /// Все цвета темы одной строкой: по ней видно, что тема поменялась.
    static func fingerprint(_ t: TerminalTheme) -> String {
        ([t.background, t.foreground, t.cursor ?? "", t.selection ?? ""] + (t.ansi ?? [])).joined(separator: ",")
    }

    /// Тема в редакторе: source, id которой она подменяет во вкладках, пока ее правят. nil, когда редактор закрыт.
    static var draft: (source: String, theme: TerminalTheme)?

    /// Цвета SwiftTerm по умолчанию: ставятся, когда у темы нет своего выделения.
    private static let defaultSelection = NSColor(srgbRed: 0, green: 166.0 / 255.0, blue: 178.0 / 255.0, alpha: 1)

    /// Палитру ставим заново только при смене темы. Какая тема уже стоит, помнит сам терминал. Раньше это лежало
    /// в словаре по ObjectIdentifier, и новая вкладка на адресе закрытой считалась уже покрашенной: оставалась
    /// с серым текстом и черным фоном SwiftTerm.
    static func apply(_ r: Resolved, to term: AppTerminalView) {
        guard term.themeKey != r.key else { return }
        term.themeKey = r.key
        term.nativeBackgroundColor = r.background
        term.nativeForegroundColor = r.foreground
        term.caretColor = r.cursor
        // у темы без выделения свое выделение прошлой темы не остается
        term.selectedTextBackgroundColor = r.selection ?? defaultSelection
        term.installColors(r.ansi)
    }

    // MARK: Импорт

    enum ImportError: Error {
        case unreadable, noColors

        func text(_ l: L) -> String {
            switch self {
            case .unreadable: return l.t("Файл не читается как тема iTerm2 или Ghostty", "The file doesn't read as an iTerm2 or Ghostty theme")
            case .noColors: return l.t("В файле нет фона, текста или 16 цветов ANSI", "The file has no background, foreground or 16 ANSI colors")
            }
        }
    }

    /// Тема из файла .itermcolors (plist) или темы Ghostty (строки "ключ = значение"). Сохраняется в userDir.
    /// Темы с похожим названием ("My Theme" и "my-theme") дают один id. Ту, что уже есть, импорт не трогает: ее могли
    /// поправить в редакторе. Те же цвета второй копией не ложатся, другие встают рядом под своим номером.
    @discardableResult
    static func importFile(_ url: URL) throws -> TerminalTheme {
        guard let data = try? Data(contentsOf: url) else { throw ImportError.unreadable }
        let base = url.deletingPathExtension().lastPathComponent
        var theme: TerminalTheme
        if let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] {
            theme = try fromITerm(plist, name: base)
        } else if let text = String(data: data, encoding: .utf8) {
            theme = try fromGhostty(text, name: base)
        } else {
            throw ImportError.unreadable
        }
        let known = reloadUser()
        if let same = known.first(where: { isCopy($0.id, of: theme.id) && fingerprint($0) == fingerprint(theme) }) { return same }
        theme.id = newId(base)
        // номер и в названии: в сетке две темы с одним именем не различить
        var n = 2
        while known.contains(where: { $0.name == theme.name }) {
            theme.name = "\(base) \(n)"
            n += 1
        }
        try save(theme)
        return theme
    }

    /// id той же темы или ее копии с номером из newId: user-my-theme и user-my-theme-2.
    private static func isCopy(_ id: String, of base: String) -> Bool {
        id == base || (id.hasPrefix(base + "-") && Int(id.dropFirst(base.count + 1)) != nil)
    }

    /// Пишет свою тему в userDir под ее id. Тема с тем же id перезаписывается.
    static func save(_ theme: TerminalTheme) throws {
        guard theme.id.hasPrefix("user-") else { return }
        try FileManager.default.createDirectory(atPath: userDir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(theme).write(to: URL(fileURLWithPath: path(theme.id)), options: .atomic)
        cached = nil
    }

    private static func path(_ id: String) -> String {
        (userDir as NSString).appendingPathComponent(id.dropFirst("user-".count) + ".json")
    }

    /// id для новой своей темы: из названия, с номером, если такой файл уже есть.
    static func newId(_ name: String) -> String {
        let base = "user-" + slug(name)
        var id = base
        var n = 2
        while FileManager.default.fileExists(atPath: path(id)) {
            id = "\(base)-\(n)"
            n += 1
        }
        return id
    }

    // MARK: Редактор

    /// Тема как набор строк "#rrggbb" для правки: из готовой, своей или цветов приложения.
    static func editable(_ id: String, name: String, windowDark: Bool) -> TerminalTheme {
        if let t = theme(id), id != "dark", id != "light", t.ansi?.count == 16 { return t }
        let r = resolve(id, windowDark: windowDark)
        return TerminalTheme(id: id, name: name, background: hex(r.background), foreground: hex(r.foreground),
                             cursor: hex(r.cursor), selection: hex(r.selection ?? defaultSelection), ansi: r.ansi.map(hex))
    }

    static func hex(_ c: NSColor) -> String {
        let s = c.usingColorSpace(.sRGB) ?? c
        func b(_ v: CGFloat) -> Int { Int((min(max(v, 0), 1) * 255).rounded()) }
        return String(format: "#%02x%02x%02x", b(s.redComponent), b(s.greenComponent), b(s.blueComponent))
    }

    static func hex(_ c: SwiftTerm.Color) -> String {
        String(format: "#%02x%02x%02x", Int(c.red) >> 8, Int(c.green) >> 8, Int(c.blue) >> 8)
    }

    /// Контраст двух цветов по WCAG 2: от 1 (одинаковые) до 21 (черный на белом).
    static func contrast(_ a: String, _ b: String) -> Double? {
        guard let la = luminance(a), let lb = luminance(b) else { return nil }
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    private static func luminance(_ hex: String) -> Double? {
        guard let h = normalized(hex), let v = Int(h.dropFirst(), radix: 16) else { return nil }
        func lin(_ c: Int) -> Double {
            let x = Double(c) / 255
            return x <= 0.03928 ? x / 12.92 : pow((x + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * lin((v >> 16) & 0xff) + 0.7152 * lin((v >> 8) & 0xff) + 0.0722 * lin(v & 0xff)
    }

    /// Яркий вариант цвета для нижнего ряда ANSI: на четверть ближе к белому.
    static func brighter(_ hex: String) -> String {
        guard let h = normalized(hex), let v = Int(h.dropFirst(), radix: 16) else { return hex }
        func up(_ c: Int) -> Int { c + Int((Double(255 - c) * 0.25).rounded()) }
        return String(format: "#%02x%02x%02x", up((v >> 16) & 0xff), up((v >> 8) & 0xff), up(v & 0xff))
    }

    static func remove(_ id: String) {
        guard id.hasPrefix("user-") else { return }
        try? FileManager.default.removeItem(atPath: path(id))
        cached = nil
    }

    static func slug(_ name: String) -> String {
        let s = name.lowercased().map { $0.isLetter || $0.isNumber ? String($0) : "-" }.joined()
        let trimmed = s.split(separator: "-").joined(separator: "-")
        return trimmed.isEmpty ? "theme" : String(trimmed.prefix(40))
    }

    static func fromITerm(_ plist: [String: Any], name: String) throws -> TerminalTheme {
        // чуть больше 1 или меньше 0 бывает у цветов вне sRGB, такие прижимаем к краю. nan и inf не цвет
        func byte(_ c: [String: Any], _ key: String) -> Int? {
            guard let v = (c[key] as? NSNumber)?.doubleValue, v.isFinite else { return nil }
            return Int((min(max(v, 0), 1) * 255).rounded())
        }
        func hex(_ key: String) -> String? {
            guard let c = plist[key] as? [String: Any], let r = byte(c, "Red Component"),
                  let g = byte(c, "Green Component"), let b = byte(c, "Blue Component") else { return nil }
            return String(format: "#%02x%02x%02x", r, g, b)
        }
        let ansi = (0..<16).compactMap { hex("Ansi \($0) Color") }
        guard let bg = hex("Background Color"), let fg = hex("Foreground Color"), ansi.count == 16 else { throw ImportError.noColors }
        return TerminalTheme(id: "user-" + slug(name), name: name, background: bg, foreground: fg,
                             cursor: hex("Cursor Color"), selection: hex("Selection Color"), ansi: ansi)
    }

    static func fromGhostty(_ text: String, name: String) throws -> TerminalTheme {
        var values: [String: String] = [:]
        var ansi = [String?](repeating: nil, count: 16)
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count == 2, !parts[0].hasPrefix("#") else { continue }
            if parts[0] == "palette" {
                // palette = 3=#f0c674
                let entry = parts[1].split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
                if entry.count == 2, let i = Int(entry[0]), (0..<16).contains(i), let h = normalized(entry[1]) { ansi[i] = h }
            } else if let h = normalized(parts[1]) {
                values[parts[0]] = h
            }
        }
        let full = ansi.compactMap { $0 }
        guard let bg = values["background"], let fg = values["foreground"], full.count == 16 else { throw ImportError.noColors }
        return TerminalTheme(id: "user-" + slug(name), name: name, background: bg, foreground: fg,
                             cursor: values["cursor-color"], selection: values["selection-background"], ansi: full)
    }

    /// "#abc", "abcdef" или "#ABCDEF" -> "#abcdef"; иное nil.
    static func normalized(_ raw: String) -> String? {
        var s = raw.lowercased()
        if s.hasPrefix("#") { s.removeFirst() }
        if s.count == 3 { s = s.map { "\($0)\($0)" }.joined() }
        guard s.count == 6, s.allSatisfy(\.isHexDigit) else { return nil }
        return "#" + s
    }

    static func color(_ hex: String) -> NSColor? {
        guard let h = normalized(hex), let v = Int(h.dropFirst(), radix: 16) else { return nil }
        return NSColor(hex: UInt32(v))
    }

    static func termColor(_ hex: String) -> SwiftTerm.Color? {
        guard let h = normalized(hex), let v = Int(h.dropFirst(), radix: 16) else { return nil }
        return SwiftTerm.Color(red8: UInt16((v >> 16) & 0xff), green8: UInt16((v >> 8) & 0xff), blue8: UInt16(v & 0xff))
    }
}
