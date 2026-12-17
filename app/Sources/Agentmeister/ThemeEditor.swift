import AppKit
import SwiftUI

/// С какой темой открыть редактор. Пустой id значит копию: при сохранении она получит свой id.
struct ThemeEditorStart: Identifiable {
    let id = UUID()
    var theme: TerminalTheme
}

/// Кусок терминала в цветах темы: строки, какие видны во вкладке Claude Code. Пример в настройках и в редакторе.
struct TerminalSample: View {
    let theme: TerminalThemes.Resolved
    let font: String
    let size: Double
    let cursor: String
    let l: L

    var body: some View {
        func ansi(_ i: Int) -> Color { theme.color(i) }
        return VStack(alignment: .leading, spacing: 2) {
            (Text("❯ ").foregroundStyle(ansi(5)) + Text(l.t("собери debug", "build debug")))
            (Text("● ").foregroundStyle(ansi(2)) + Text("Bash(swift build)"))
            Text("  ⎿  Build complete! (41.2s)").foregroundStyle(ansi(8))
            (Text("● ").foregroundStyle(ansi(2)) + Text("Update(") + Text("Theme.swift").foregroundStyle(ansi(6)) + Text(")"))
            Text("  -  let theme = Dracula").foregroundStyle(ansi(1))
            HStack(spacing: 0) {
                Text("  +  let theme = ")
                // выделенное слово: видно цвет выделения
                Text("Mocha").background(theme.selection.map { Color(nsColor: $0) } ?? .clear)
            }
            .foregroundStyle(ansi(2))
            (Text("✻ Thinking… ").foregroundStyle(ansi(3)) + Text("(esc)").foregroundStyle(ansi(8)))
            (Text("██▏").foregroundStyle(ansi(4)) + Text(" 42% · ") + Text("███▏").foregroundStyle(ansi(3)) + Text(" 63%"))
            HStack(spacing: 0) {
                Text("❯ ").foregroundStyle(ansi(5))
                PreviewCaret(style: cursor, color: Color(nsColor: theme.cursor), size: size)
            }
        }
        .font(Font(TerminalPrefs.font(name: font, size: size)))
        .lineLimit(1)
        .foregroundStyle(Color(nsColor: theme.foreground))
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(nsColor: theme.background)))
        .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.hairline))
    }
}

/// Редактор своей темы терминала: цвета слева, пример справа. Пока лист открыт, вкладки с выбранной в настройках
/// темой (source) показывают правку. "Отмена" возвращает прежние цвета, "Сохранить" пишет тему и выбирает ее.
struct ThemeEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let l: L
    let source: String
    let font: String
    let size: Double
    let cursor: String
    /// Перерисовать вкладки главного окна: тема в них поменялась.
    let refresh: () -> Void
    let saved: (TerminalTheme) -> Void
    @State private var theme: TerminalTheme
    @State private var error: String?

    init(l: L, start: ThemeEditorStart, source: String, font: String, size: Double, cursor: String,
         refresh: @escaping () -> Void, saved: @escaping (TerminalTheme) -> Void) {
        self.l = l
        self.source = source
        self.font = font
        self.size = size
        self.cursor = cursor
        self.refresh = refresh
        self.saved = saved
        _theme = State(initialValue: start.theme)
    }

    private var names: [String] {
        [l.t("черный", "black"), l.t("красный", "red"), l.t("зеленый", "green"), l.t("желтый", "yellow"),
         l.t("синий", "blue"), l.t("пурпурный", "magenta"), l.t("голубой", "cyan"), l.t("белый", "white")]
    }

    private var resolved: TerminalThemes.Resolved? { TerminalThemes.resolved(theme, key: "editor") }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(theme.id.isEmpty ? l.t("Новая тема", "New theme") : l.t("Изменить тему", "Edit theme"))
                .font(.system(size: 17, weight: .semibold))
            HStack(alignment: .top, spacing: 20) {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        label(l.t("Название", "Name"))
                        TextField("", text: $theme.name).textFieldStyle(.roundedBorder)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        label(l.t("Основные", "Base"))
                        Grid(horizontalSpacing: 16, verticalSpacing: 6) {
                            GridRow {
                                colorRow(l.t("Фон", "Background"), $theme.background)
                                colorRow(l.t("Текст", "Text"), $theme.foreground, warn: warning(theme.foreground, min: 4.5))
                            }
                            GridRow {
                                colorRow(l.t("Курсор", "Cursor"), optional(\.cursor))
                                colorRow(l.t("Выделение", "Selection"), optional(\.selection), warn: selectionWarning)
                            }
                        }
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            label(l.t("Цвета ANSI", "ANSI colors"))
                            Spacer()
                            Button(l.t("Яркие из обычных", "Bright from normal"), action: brightFromNormal)
                                .buttonStyle(PillStyle(small: true))
                                .help(l.t("Нижний ряд заполнится цветами верхнего, осветленными на четверть.",
                                          "Fills the bright row with the normal colors, a quarter lighter."))
                        }
                        Grid(horizontalSpacing: 16, verticalSpacing: 6) {
                            GridRow {
                                Text(l.t("Обычные", "Normal")).font(.system(size: 11)).foregroundStyle(Ink.faint)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                Text(l.t("Яркие", "Bright")).font(.system(size: 11)).foregroundStyle(Ink.faint)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            ForEach(0..<8, id: \.self) { i in
                                GridRow {
                                    ansiRow(i)
                                    ansiRow(i + 8)
                                }
                            }
                        }
                    }
                }
                .frame(width: 470)
                VStack(alignment: .leading, spacing: 12) {
                    label(l.t("Пример", "Preview"))
                    if let resolved {
                        TerminalSample(theme: resolved, font: font, size: size, cursor: cursor, l: l)
                    }
                    Note(text: l.t("Вкладки с выбранной темой уже показывают правку. Отмена вернет прежние цвета.",
                                   "Tabs with the selected theme already show your edit. Cancel brings the old colors back."))
                    Note(text: l.t("Claude Code берет цвета ANSI целиком, если в его /theme выбрана тема с ANSI colors only. В остальных его темах палитра меняет часть цветов, фон, текст и курсор работают всегда.",
                                   "Claude Code uses the ANSI colors fully when its /theme is set to an ANSI colors only theme. With its other themes the palette changes some colors; background, text and cursor always apply."))
                }
                .frame(width: 300)
            }
            if let error {
                Text(error).font(.system(size: 12)).foregroundStyle(Ink.red).textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button(l.t("Отмена", "Cancel")) { dismiss() }.buttonStyle(PillStyle()).keyboardShortcut(.cancelAction)
                Button(l.t("Сохранить", "Save"), action: save).buttonStyle(PillStyle(prominent: true))
                    .disabled(resolved == nil)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .onAppear(perform: push)
        .onChange(of: theme) { push() }
        .onDisappear {
            // палитра цветов осталась бы открытой и правила бы уже ничего
            if NSColorPanel.sharedColorPanelExists { NSColorPanel.shared.close() }
            TerminalThemes.draft = nil
            TerminalPrefs.themeRevision += 1
            refresh()
        }
    }

    // MARK: Ряды

    private func label(_ text: String) -> some View {
        Text(text).font(.system(size: 12, weight: .semibold)).foregroundStyle(Ink.label)
    }

    private func colorRow(_ title: String, _ value: Binding<String>, warn: String? = nil) -> some View {
        HStack(spacing: 8) {
            ColorPicker("", selection: Binding(
                get: { Color(nsColor: TerminalThemes.color(value.wrappedValue) ?? .black) },
                set: { value.wrappedValue = TerminalThemes.hex(NSColor($0)) }), supportsOpacity: false)
                .labelsHidden()
                .frame(width: 44)
                // значок на углу кнопки, а не в ряду: в ряду он съедал место подписи
                .overlay(alignment: .topTrailing) {
                    if let warn {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(Ink.amber)
                            .background(Circle().fill(Ink.field).padding(-1))
                            .offset(x: 5, y: -5)
                            .help(warn)
                            .accessibilityLabel(warn)
                    }
                }
            Text(title).font(.system(size: 12)).lineLimit(1).layoutPriority(1)
            Spacer(minLength: 4)
            HexField(value: value).frame(width: 72)
        }
        .frame(maxWidth: .infinity)
    }

    private func ansiRow(_ i: Int) -> some View {
        colorRow("\(i) \(names[i % 8])", Binding(
            get: { theme.ansi.flatMap { $0.indices.contains(i) ? $0[i] : nil } ?? "#000000" },
            set: { new in
                var a = theme.ansi ?? []
                if a.count < 16 { a += Array(repeating: "#000000", count: 16 - a.count) }
                a[i] = new
                theme.ansi = a
            }), warn: ansiWarning(i))
    }

    private func optional(_ key: WritableKeyPath<TerminalTheme, String?>) -> Binding<String> {
        Binding(get: { theme[keyPath: key] ?? theme.foreground }, set: { theme[keyPath: key] = $0 })
    }

    // MARK: Контраст

    private var dark: Bool { resolved?.isDark ?? true }

    /// Предупреждение, если цвет плохо виден на фоне. min по WCAG: 4.5 для текста, 3 для цветов ANSI.
    private func warning(_ hex: String, min: Double) -> String? {
        guard let c = TerminalThemes.contrast(hex, theme.background), c < min else { return nil }
        let ratio = String(format: "%.1f", locale: l.locale, c)
        return l.t("Контраст с фоном \(ratio):1, на нем плохо видно текст", "Contrast with the background is \(ratio):1, text is hard to read")
    }

    /// Черный в темной теме и белые в светлой обычно близки к фону, их не помечаем.
    private func ansiWarning(_ i: Int) -> String? {
        if dark ? i == 0 : (i == 7 || i == 15) { return nil }
        return warning(theme.ansi.flatMap { $0.indices.contains(i) ? $0[i] : nil } ?? "#000000", min: 3)
    }

    private var selectionWarning: String? {
        guard let sel = theme.selection, let c = TerminalThemes.contrast(theme.foreground, sel), c < 3 else { return nil }
        let ratio = String(format: "%.1f", locale: l.locale, c)
        return l.t("Текст на выделении с контрастом \(ratio):1 читается плохо", "Text on the selection has \(ratio):1 contrast, hard to read")
    }

    // MARK: Действия

    private func brightFromNormal() {
        guard var a = theme.ansi, a.count == 16 else { return }
        for i in 0..<8 { a[i + 8] = TerminalThemes.brighter(a[i]) }
        theme.ansi = a
    }

    /// Черновик во вкладки: они перерисуются с ним вместо выбранной темы.
    private func push() {
        TerminalThemes.draft = (source, theme)
        TerminalPrefs.themeRevision += 1
        refresh()
    }

    private func save() {
        var t = theme
        t.name = t.name.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.name.isEmpty { t.name = l.t("Моя тема", "My theme") }
        if !t.id.hasPrefix("user-") { t.id = TerminalThemes.newId(t.name) }
        do {
            try TerminalThemes.save(t)
            saved(t)
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }
}

/// Поле "#rrggbb". Цвет меняется, как только набран верный код, неверный не трогает цвет.
struct HexField: View {
    @Binding var value: String
    @State private var text = ""

    var body: some View {
        TextField("", text: $text)
            .textFieldStyle(.roundedBorder)
            .font(.system(size: 12, design: .monospaced))
            .onAppear { text = value }
            .onChange(of: value) { if TerminalThemes.normalized(text) != value { text = value } }
            .onChange(of: text) {
                if let h = TerminalThemes.normalized(text.trimmingCharacters(in: .whitespaces)), h != value { value = h }
            }
            .onSubmit { text = value }
    }
}
