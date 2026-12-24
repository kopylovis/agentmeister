import AppKit
import SwiftUI
import Testing
@testable import Agentmeister

/// Замечания к строкам диффа: что выбрано, где это теперь и какой текст уйдет агенту.
struct DiffNotesTests {
    private let diff = """
    @@ -10,6 +10,7 @@ func pay()
     let user = load()
    -charge(user)
    -log(user)
    +let key = token()
    +charge(user, key: key)
    +log(user)
     }
    @@ -40,3 +41,3 @@ func refund()
     {
    -old()
    +new()
     }
    """

    private func lines(_ text: String) -> [DiffLine] { DiffParser.parse(text) }
    private func index(_ text: String, _ lines: [DiffLine], _ kind: DiffLine.Kind = .add) throws -> Int {
        try #require(lines.firstIndex { $0.kind == kind && $0.text == text })
    }

    @Test func dragStaysInsideItsHunk() throws {
        let all = lines(diff), start = try index("log(user)", all)
        let down = try #require(DiffNotes.range(from: start, to: all.count - 1, in: all))
        #expect(down == start...(start + 1))
        let up = try #require(DiffNotes.range(from: start, to: 0, in: all))
        #expect(up == 1...start)
        // по заголовку ханка кликать не по чему
        #expect(DiffNotes.range(from: 0, to: 3, in: all) == nil)
    }

    @Test func dragIsLimited() {
        let all = lines("@@ -0,0 +1,900 @@\n" + (1...900).map { "+line \($0)" }.joined(separator: "\n"))
        #expect(DiffNotes.range(from: 1, to: 800, in: all)?.count == DiffNotes.maxRows)
        #expect(DiffNotes.range(from: 800, to: 1, in: all)?.count == DiffNotes.maxRows)
    }

    @Test func noteKnowsItsLines() throws {
        let all = lines(diff)
        let two = DiffNotes.note(try index("let key = token()", all)...(try index("charge(user, key: key)", all)), in: all, file: "a.swift")
        #expect(two.code == ["+let key = token()", "+charge(user, key: key)"] && two.new == 11 && two.old == nil)
        #expect(DiffNotes.numbers(two) == "11-12" && DiffNotes.title(two, L("ru")) == "Строки 11-12")
        let gone = DiffNotes.note(2...3, in: all, file: "a.swift")
        #expect(gone.new == nil && gone.old == 11 && DiffNotes.title(gone, L("en")) == "Deleted lines 11-12")
        // удаленные вместе с новыми: номера нового файла
        let mixed = DiffNotes.note(2...4, in: all, file: "a.swift")
        #expect(mixed.new == 11 && DiffNotes.title(mixed, L("en")) == "Line 11")
    }

    @Test func noteFollowsItsLines() throws {
        let all = lines(diff), at = try index("new()", all)
        let note = DiffNotes.note(at...at, in: all, file: "a.swift", text: "x")
        let moved = lines("@@ -40,3 +90,3 @@\n {\n-old()\n+new()\n }")
        let now = DiffNotes.current(note, in: moved)
        #expect(now.new == 91 && now.id == note.id && now.text == "x")
        // закоммитили: та же строка теперь просто рядом с другой правкой
        #expect(DiffNotes.current(note, in: lines("@@ -41,2 +41,3 @@\n {\n new()\n+more()")).new == 42)
        #expect(DiffNotes.place(note, in: lines("@@ -40,3 +41,3 @@\n {\n-old()\n+other()\n }")) == nil)
        #expect(DiffNotes.current(note, in: nil) == note)
    }

    /// Одинаковых строк много: замечание остается у той, вокруг которой прежний код, а не у ближайшей по номеру.
    @Test func sameLinesDifferByWhatIsAround() {
        let before = lines("@@ -0,0 +1,4 @@\n+a {\n+}\n+b {\n+}")
        let note = DiffNotes.note(4...4, in: before, file: "a.swift")
        let after = lines("@@ -0,0 +1,8 @@\n+x {\n+}\n+y {\n+}\n+a {\n+}\n+b {\n+}")
        #expect(DiffNotes.current(note, in: after).new == 8)
    }

    @Test func messageHasFileLinesCodeAndNote() throws {
        let all = lines(diff)
        let one = DiffNotes.note(try index("new()", all)...(try index("new()", all)), in: all, file: "src/a.swift", text: "Имя ни о чем\nне говорит\n")
        let two = DiffNotes.note(2...4, in: all, file: "src/a.swift", text: "Верни")
        #expect(DiffNotes.message([one, two], L("ru")) == """
        Замечания к изменениям:

        1. src/a.swift, строка 42
        ```
        new()
        ```
        Имя ни о чем
        не говорит

        2. src/a.swift, строка 11
        ```diff
        -charge(user)
        -log(user)
        +let key = token()
        ```
        Верни
        """)
    }

    /// Код и имя файла пришли из репозитория: из вставки им не выйти, рамку кода не закрыть, Enter не нажать.
    @Test func textFromTheRepositoryStaysText() {
        let all = lines("@@ -0,0 +1,2 @@\n+a\u{1b}[201~\rrm\u{7}\tb\u{9b}\n+````")
        let text = DiffNotes.message([DiffNotes.note(1...2, in: all, file: "a\nb.txt", text: "x\u{1b}y")], L("en"))
        #expect(text.contains("1. a b.txt, lines 1-2\n`````\na [201~ rm \tb \n````\n`````\nx y"))
        #expect(!text.unicodeScalars.contains { $0.properties.generalCategory == .control && $0 != "\n" && $0 != "\t" })
        #expect(!text.hasSuffix("\n"))
    }

    @MainActor @Test func notesAndTheDraftSurviveClosing() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("proxy/diff-notes.json"), all = lines(diff)
        let store = DiffNoteStore(url: url)
        var note = DiffNotes.note(1...1, in: all, file: "a.swift", text: " раз ")
        store.put(note, in: "/r")
        store.put(DiffNotes.note(3...3, in: all, file: "b.swift", text: "два"), in: "/r")
        store.keepDraft(DiffNotes.note(2...2, in: all, file: "a.swift", text: "недописа"), in: "/r")
        store.save()
        let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
        #expect(mode == 0o600)
        let again = DiffNoteStore(url: url)
        #expect(again.list("/r").map(\.text) == ["раз", "два"] && again.draft("/r")?.text == "недописа" && again.list("/other").isEmpty)
        // правка по id, пустой текст убирает замечание и черновик
        note.text = "три"
        again.put(note, in: "/r")
        #expect(again.list("/r").map(\.text) == ["три", "два"])
        note.text = "  "
        again.put(note, in: "/r")
        again.keepDraft(nil, in: "/r")
        again.save()
        #expect(DiffNoteStore(url: url).list("/r").map(\.text) == ["два"] && DiffNoteStore(url: url).draft("/r") == nil)
        // давно забытые не копятся, а испорченный файл это просто пустой список
        #expect(DiffNoteStore(url: url, now: Date().timeIntervalSince1970 + DiffNoteStore.keep + 60).list("/r").isEmpty)
        try Data("{".utf8).write(to: url)
        #expect(DiffNoteStore(url: url).list("/r").isEmpty)
    }

    /// Убранное вернули, а такое замечание уже есть: два одинаковых id уронили бы окно.
    @MainActor @Test func restoredNoteIsNotDoubled() {
        let store = DiffNoteStore(url: nil), note = DiffNotes.note(1...1, in: lines(diff), file: "a.swift", text: "x")
        store.put(note, in: "/r")
        store.add([note, DiffNotes.note(2...2, in: lines(diff), file: "a.swift", text: "y")], to: "/r")
        #expect(store.list("/r").map(\.text) == ["x", "y"])
    }

    /// Пока пишут замечание, агент сдвигает строки: поле переезжает под другую строку вместе с набранным.
    @MainActor @Test func typedTextMovesWithTheField() async throws {
        let store = DiffNoteStore(url: nil), all = lines(diff), at = try index("new()", all)
        let note = DiffNotes.note(at...at, in: all, file: "a.swift")
        let actions = DiffNoteActions(open: { _ in }, typed: { store.keepDraft($0, in: "/r") },
                                      draft: { _ in store.draft("/r")?.text }, save: { _ in }, cancel: {}, remove: { _ in })
        func view(_ lines: [DiffLine]) -> some View {
            DiffFileView(file: "a.swift", lines: lines, notes: [], editing: note, actions: actions, l: L("en")).frame(width: 600)
        }
        func field(_ view: NSView) -> NSTextView? {
            if let text = view as? NSTextView, text.isEditable { return text }
            return view.subviews.lazy.compactMap(field).first
        }
        // в полном прогоне главный поток занят другими тестами: ждать событие, а не время
        func wait(_ ready: () -> Bool) async throws {
            for _ in 0..<500 where !ready() { try await Task.sleep(for: .milliseconds(20)) }
        }
        let host = NSHostingView(rootView: view(all))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 700), styleMask: [], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        try await wait { field(host) != nil }
        let first = try #require(field(host))
        first.insertText("typed", replacementRange: NSRange(location: 0, length: 0))
        try await wait { store.draft("/r")?.text == "typed" }
        #expect(store.draft("/r")?.text == "typed")
        host.rootView = view(lines("@@ -1,1 +1,3 @@\n+a\n+b\n c\n" + diff))
        host.layoutSubtreeIfNeeded()
        try await wait { field(host).map { $0 !== first && $0.string == "typed" && $0.selectedRange().location == 5 } == true }
        let moved = try #require(field(host))
        // дальше печатают с конца, а не перед набранным
        #expect(moved.string == "typed" && moved.selectedRange() == NSRange(location: 5, length: 0))
    }

    /// Отправленное замечание уходит само, когда агент поправил строки. Неотправленное остается, что бы ни стало с файлом.
    @MainActor @Test func sentNotesLeaveWithTheirLines() throws {
        let store = DiffNoteStore(url: nil), all = lines(diff), at = try index("new()", all)
        let sent = DiffNotes.note(at...at, in: all, file: "a.swift", text: "sent"), kept = DiffNotes.note(at...at, in: all, file: "a.swift", text: "kept")
        store.add([sent, kept], to: "/r")
        store.markSent([sent.id], in: "/r")
        store.dropSettled("/r", files: ["a.swift"], diffs: ["a.swift": all])
        // дифф файла еще не прочитан: судить рано
        store.dropSettled("/r", files: ["a.swift"], diffs: [:])
        #expect(store.list("/r").count == 2)
        store.dropSettled("/r", files: ["a.swift"], diffs: ["a.swift": lines("@@ -1 +1 @@\n-x\n+y")])
        #expect(store.list("/r").map(\.text) == ["kept"])
        store.dropSettled("/r", files: [], diffs: [:])
        #expect(store.list("/r").map(\.text) == ["kept"])
    }

    @Test func tabFolderBelongsToTheNearestRepository() throws {
        let fm = FileManager.default, dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        defer { try? fm.removeItem(atPath: dir) }
        for path in ["/main/.git", "/main/src/deep", "/main/sub/.git", "/other"] {
            try fm.createDirectory(atPath: dir + path, withIntermediateDirectories: true)
        }
        try fm.createDirectory(atPath: dir + "/main/tree", withIntermediateDirectories: true)
        try Data("gitdir: x".utf8).write(to: URL(fileURLWithPath: dir + "/main/tree/.git"))
        try fm.createSymbolicLink(atPath: dir + "/link", withDestinationPath: dir + "/main")
        #expect(RepoFolder.holds(dir + "/main", dir + "/main") && RepoFolder.holds(dir + "/main", dir + "/main/src/deep"))
        #expect(RepoFolder.holds(dir + "/main", dir + "/link") && RepoFolder.holds(dir + "/link", dir + "/main/src"))
        // свой репозиторий внутри и worktree это другие изменения
        #expect(!RepoFolder.holds(dir + "/main", dir + "/main/sub") && !RepoFolder.holds(dir + "/main", dir + "/main/tree"))
        #expect(!RepoFolder.holds(dir + "/main", dir + "/other") && !RepoFolder.holds(dir + "/main", dir + "/missing"))
    }

    /// Вкладка, где агент еще не включил вставку одним куском, превратила бы каждый перевод строки в Enter.
    @MainActor @Test func nothingIsPastedIntoATabThatWouldPressEnter() {
        let tab = TerminalTab(spec: LaunchSpec(projectName: "test", projectPath: "/tmp", agent: .claude))
        defer { tab.terminate() }
        let workspace = Workspace(), ui = UIState()
        #expect(tab.insertText("a\nb", workspace: workspace, ui: ui) == .notReady)
        tab.status = "waiting"
        #expect(tab.insertText("a\nb", workspace: workspace, ui: ui) == .waiting)
        tab.running = false
        #expect(tab.insertText("a\nb", workspace: workspace, ui: ui) == .closed)
        #expect(workspace.selected == nil)
    }
}
