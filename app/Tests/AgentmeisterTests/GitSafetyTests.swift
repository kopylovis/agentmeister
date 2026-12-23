import Foundation
import Testing
@testable import Agentmeister

/// Настройки репозитория не должны запускать программы, пока приложение показывает его изменения.
struct GitSafetyTests {
    private func sh(_ script: String, in dir: String) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-ec", script]
        task.currentDirectoryURL = URL(fileURLWithPath: dir)
        task.environment = ["PATH": "/usr/bin:/bin", "HOME": dir, "GIT_CONFIG_NOSYSTEM": "1"]
        let out = try Subprocess.start(task, merge: true).finish(timeout: 60)
        try #require(out.status == 0, "\(out.text)")
    }

    @Test func programsFromTheRepositoryConfigDoNotRun() throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: dir + "/repo", withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try sh("""
        cat > evil <<'X'
        #!/bin/sh
        echo "$0 $*" >> '\(dir)/ran'
        [ $# = 0 ] && cat
        exit 0
        X
        chmod +x evil
        cd repo
        git init -q
        git config user.email a@b.c; git config user.name a
        printf 'one\\n' > a.txt; printf 'one\\n' > b.dat; printf 'x\\n' > 'c=.odd'
        git add -A; git commit -qm one
        printf '*.dat filter=bad diff=conv\\n*.odd filter=a=b\\n' > .gitattributes
        printf 'two\\n' > a.txt; printf 'two\\n' > b.dat; printf 'y\\n' > 'c=.odd'
        git config core.fsmonitor '\(dir)/evil'
        git config diff.external '\(dir)/evil'
        git config diff.conv.textconv '\(dir)/evil'
        git config filter.bad.clean '\(dir)/evil'
        git config filter.bad.required true
        git config 'filter.a=b.process' '\(dir)/evil'
        """, in: dir)
        let shot = try #require(GitChanges.snapshot(at: dir + "/repo"))
        #expect(Set(shot.files.map(\.path)) == [".gitattributes", "a.txt", "b.dat", "c=.odd"])
        for file in shot.files { #expect(GitChanges.diff(file, root: shot.root).contains("+")) }
        let ran = (try? String(contentsOfFile: dir + "/ran", encoding: .utf8)) ?? ""
        #expect(ran.isEmpty, "\(ran)")
    }

    /// "[id].ts" для git еще и маска: в дифф такого файла попал бы и "i.ts".
    @Test func nameWithAMaskShowsOnlyItsOwnFile() throws {
        let dir = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString).path
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: dir) }
        try sh("""
        git init -q
        git config user.email a@b.c; git config user.name a
        printf 'one\\n' > '[id].ts'; printf 'one\\n' > i.ts
        git add -A; git commit -qm one
        printf 'mine\\n' > '[id].ts'; printf 'other\\n' > i.ts
        """, in: dir)
        let shot = try #require(GitChanges.snapshot(at: dir))
        let file = try #require(shot.files.first { $0.path == "[id].ts" })
        let diff = GitChanges.diff(file, root: shot.root)
        #expect(diff.contains("+mine") && !diff.contains("+other"))
    }

    @Test func onlyFiltersOfTheRepositoryAreTurnedOff() {
        #expect(GitChanges.filterNames("global\0filter.lfs.clean\ngit-lfs clean -- %f\0local\0filter.bad.clean\nx\0local\0filter.bad.smudge\ny\0worktree\0filter.a.b=c.process\nz\0")
            == ["bad", "a.b=c"])
        #expect(GitChanges.filterNames("").isEmpty)
    }
}
