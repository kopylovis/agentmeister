import XCTest
@testable import Agentmeister

@MainActor
final class TerminalThemesTests: XCTestCase {
    func testGhosttyTheme() throws {
        var lines = ["# comment = ignored", "background = 1d1f21", "foreground = #C5C8C6", "cursor-color = #fff",
                     "selection-background = 373b41"]
        for i in 0..<16 { lines.append("palette = \(i)=#\(String(format: "%02x", i))0000") }
        let theme = try TerminalThemes.fromGhostty(lines.joined(separator: "\n"), name: "Tomorrow Night Copy")
        XCTAssertEqual(theme.id, "user-tomorrow-night-copy")
        XCTAssertEqual(theme.background, "#1d1f21")
        XCTAssertEqual(theme.foreground, "#c5c8c6")
        XCTAssertEqual(theme.cursor, "#ffffff")
        XCTAssertEqual(theme.selection, "#373b41")
        XCTAssertEqual(theme.ansi?.count, 16)
        XCTAssertEqual(theme.ansi?[15], "#0f0000")
    }

    func testGhosttyWithoutFullPaletteIsRefused() {
        XCTAssertThrowsError(try TerminalThemes.fromGhostty("background = 000000\nforeground = ffffff\npalette = 0=#000000", name: "x"))
    }

    func testITermColors() throws {
        func color(_ r: Double, _ g: Double, _ b: Double) -> [String: Any] {
            ["Red Component": r, "Green Component": g, "Blue Component": b, "Color Space": "sRGB"]
        }
        var plist: [String: Any] = ["Background Color": color(0, 0.168, 0.211), "Foreground Color": color(0.513, 0.58, 0.588),
                                    "Cursor Color": color(1, 1, 1)]
        for i in 0..<16 { plist["Ansi \(i) Color"] = color(Double(i) / 15, 0, 0) }
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        let parsed = try XCTUnwrap(try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        let theme = try TerminalThemes.fromITerm(parsed, name: "Solarized Dark (iTerm)")
        XCTAssertEqual(theme.background, "#002b36")
        XCTAssertEqual(theme.foreground, "#839496")
        XCTAssertEqual(theme.cursor, "#ffffff")
        XCTAssertNil(theme.selection)
        XCTAssertEqual(theme.ansi?.last, "#ff0000")
        XCTAssertEqual(theme.id, "user-solarized-dark-iterm")
    }

    /// Компонент вне 0...1 прижимается к краю, а nan вместо числа дает понятный отказ, а не падение.
    func testITermColorsOutOfRange() throws {
        func theme(_ background: Any) throws -> TerminalTheme {
            func color(_ r: Any) -> [String: Any] { ["Red Component": r, "Green Component": 0.5, "Blue Component": -0.02] }
            var plist: [String: Any] = ["Background Color": color(background), "Foreground Color": color(1)]
            for i in 0..<16 { plist["Ansi \(i) Color"] = color(0.2) }
            return try TerminalThemes.fromITerm(plist, name: "x")
        }
        XCTAssertEqual(try theme(1.02).background, "#ff8000")
        XCTAssertNotNil(TerminalThemes.resolved(try theme(1.02), key: "x"))
        for bad in [Double.nan, .infinity, -.infinity] {
            XCTAssertThrowsError(try theme(bad)) { XCTAssertEqual($0 as? TerminalThemes.ImportError, .noColors) }
        }
    }

    /// Импорт в своей временной папке: ~/.config/agentmeister тест не трогает.
    private func inTemporaryThemes(_ body: (URL) throws -> Void) throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("themes-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        TerminalThemes.testDir = dir.appendingPathComponent("user").path
        _ = TerminalThemes.reloadUser()
        defer {
            TerminalThemes.testDir = nil
            _ = TerminalThemes.reloadUser()
            try? FileManager.default.removeItem(at: dir)
        }
        try body(dir)
    }

    private func ghostty(_ background: String) -> Data {
        let palette = (0..<16).map { "palette = \($0)=#\(String(format: "%02x", $0))0000" }
        return Data((["background = \(background)", "foreground = c5c8c6"] + palette).joined(separator: "\n").utf8)
    }

    /// Правленую тему повторный импорт не стирает, а новый импорт того же файла не плодит копии.
    func testImportKeepsTheEditedTheme() throws {
        try inTemporaryThemes { dir in
            let file = dir.appendingPathComponent("My Theme.ghostty")
            try ghostty("1d1f21").write(to: file)
            var theme = try TerminalThemes.importFile(file)
            XCTAssertEqual(theme.id, "user-my-theme")
            XCTAssertEqual(try TerminalThemes.importFile(file).id, theme.id)
            XCTAssertEqual(TerminalThemes.reloadUser().count, 1)

            theme.background = "#123456"
            try TerminalThemes.save(theme)
            let again = try TerminalThemes.importFile(file)
            XCTAssertEqual(again.id, "user-my-theme-2")
            XCTAssertEqual(again.name, "My Theme 2")
            XCTAssertEqual(again.background, "#1d1f21")
            XCTAssertEqual(try TerminalThemes.importFile(file).id, again.id)

            // другой файл с похожим именем: тот же slug, другие цвета
            let other = dir.appendingPathComponent("my-theme.ghostty")
            try ghostty("b38080").write(to: other)
            XCTAssertEqual(try TerminalThemes.importFile(other).id, "user-my-theme-3")
            let saved = TerminalThemes.reloadUser()
            XCTAssertEqual(saved.count, 3)
            XCTAssertEqual(saved.first { $0.id == "user-my-theme" }?.background, "#123456")
            XCTAssertEqual(Set(saved.map(\.name)).count, 3)
        }
    }

    func testResolveFallsBackToWindowColors() {
        let unknown = TerminalThemes.resolve("no-such-theme", windowDark: false)
        XCTAssertEqual(unknown.key, "light")
        XCTAssertEqual(TerminalThemes.resolve("dark", windowDark: false).key, "dark")
        let dracula = TerminalThemes.resolve("dracula", windowDark: false)
        XCTAssertEqual(dracula.key, "dracula")
        XCTAssertEqual(dracula.ansi.count, 16)
    }

    func testWindowUsesThemeOfEachWindow() {
        let defaults = UserDefaults.standard
        defer {
            defaults.removeObject(forKey: TerminalPrefs.lightColorsKey)
            defaults.removeObject(forKey: TerminalPrefs.darkColorsKey)
        }
        XCTAssertEqual(TerminalThemes.resolve("window", windowDark: true).key, "dark")
        XCTAssertEqual(TerminalThemes.resolve("window", windowDark: false).key, "light")
        defaults.set("nord", forKey: TerminalPrefs.darkColorsKey)
        defaults.set("catppuccin-latte", forKey: TerminalPrefs.lightColorsKey)
        XCTAssertEqual(TerminalThemes.resolve("window", windowDark: true).key, "nord")
        XCTAssertEqual(TerminalThemes.resolve("window", windowDark: false).key, "catppuccin-latte")
        XCTAssertEqual(TerminalThemes.resolve("light", windowDark: true).key, "light")
    }

    func testBuiltinsHaveFullPalettes() {
        for theme in TerminalThemes.builtins {
            XCTAssertEqual(theme.ansi?.compactMap(TerminalThemes.normalized).count, 16, theme.id)
        }
        XCTAssertEqual(Set(TerminalThemes.builtins.map(\.id)).count, TerminalThemes.builtins.count)
    }

    func testNormalized() {
        XCTAssertEqual(TerminalThemes.normalized("#ABC"), "#aabbcc")
        XCTAssertNil(TerminalThemes.normalized("#12345"))
        XCTAssertNil(TerminalThemes.normalized("zzzzzz"))
    }

    func testDraftReplacesSourceTheme() throws {
        defer { TerminalThemes.draft = nil }
        var draft = try XCTUnwrap(TerminalThemes.theme("nord"))
        draft.id = ""
        draft.background = "#123456"
        TerminalThemes.draft = ("nord", draft)
        let shown = TerminalThemes.resolve("nord", windowDark: true)
        XCTAssertTrue(shown.key.hasPrefix("draft|"))
        XCTAssertEqual(TerminalThemes.hex(shown.background), "#123456")
        // другие темы черновик не трогает
        XCTAssertEqual(TerminalThemes.resolve("dracula", windowDark: true).key, "dracula")
        TerminalThemes.draft = nil
        XCTAssertEqual(TerminalThemes.resolve("nord", windowDark: true).key, "nord")
    }

    func testFingerprintFollowsColors() throws {
        var theme = try XCTUnwrap(TerminalThemes.theme("nord"))
        let before = TerminalThemes.fingerprint(theme)
        theme.ansi?[3] = "#000000"
        XCTAssertNotEqual(TerminalThemes.fingerprint(theme), before)
    }

    func testEditableAppTheme() {
        let dark = TerminalThemes.editable("dark", name: "Agentmeister Dark", windowDark: true)
        XCTAssertEqual(dark.background, "#08090b")
        XCTAssertEqual(dark.foreground, "#d9dbe1")
        XCTAssertEqual(dark.ansi?.compactMap(TerminalThemes.normalized).count, 16)
        XCTAssertNotNil(dark.selection)
        XCTAssertEqual(TerminalThemes.editable("dracula", name: "Dracula", windowDark: true).ansi?.first, "#21222c")
    }

    func testContrastAndBrighter() throws {
        XCTAssertEqual(try XCTUnwrap(TerminalThemes.contrast("#000000", "#ffffff")), 21, accuracy: 0.01)
        XCTAssertEqual(try XCTUnwrap(TerminalThemes.contrast("#777777", "#777777")), 1, accuracy: 0.01)
        XCTAssertNil(TerminalThemes.contrast("nope", "#ffffff"))
        XCTAssertEqual(TerminalThemes.brighter("#000000"), "#404040")
        XCTAssertEqual(TerminalThemes.brighter("#ffffff"), "#ffffff")
    }

    /// Каждый новый терминал получает тему, даже если такую же только что поставили другому
    /// (раньше кеш по адресу вида оставлял новую вкладку с цветами SwiftTerm по умолчанию).
    func testApplyPaintsEveryNewTerminal() throws {
        let r = TerminalThemes.resolve("github-dark", windowDark: true)
        for _ in 0..<3 {
            let term = AppTerminalView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
            TerminalThemes.apply(r, to: term)
            XCTAssertEqual(term.themeKey, "github-dark")
            XCTAssertEqual(TerminalThemes.hex(term.nativeBackgroundColor), "#0d1117")
            XCTAssertEqual(TerminalThemes.hex(term.nativeForegroundColor), "#e6edf3")
        }
    }
}
