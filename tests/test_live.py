import contextlib
import io
import os
import shutil
import sys
import tempfile
import unittest

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
from test_sessions import in_sandbox  # noqa: E402


LIB = os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))), "libexec", "agentmeister", "lib")
sys.path.insert(0, LIB)
import re  # noqa: E402
import time  # noqa: E402
from unittest.mock import patch  # noqa: E402
import claude_live  # noqa: E402
import mnrhlib  # noqa: E402


class Labels(unittest.TestCase):
    def rows(self, lang):
        now = time.time() * 1000
        sessions = [{"status": "waiting", "cwd": "/w/app", "statusUpdatedAt": now - 5000},
                    {"status": "busy", "cwd": "/w/app", "name": "fix", "statusUpdatedAt": now - 120000},
                    {"status": "idle", "cwd": "/w/app", "statusUpdatedAt": now - 7200000}]
        with patch.object(mnrhlib, "lang", return_value=lang):
            return [re.sub(r"\x1b\[[0-9;]*m", "", claude_live.row(s)) for s in sessions]

    def test_rows_follow_the_language_setting(self):
        en = self.rows("en")
        self.assertTrue(en[0].startswith("waiting "), en[0])
        self.assertIn("untitled", en[0])
        self.assertTrue(en[0].rstrip().endswith(" s"), en[0])
        self.assertTrue(en[1].startswith("working "), en[1])
        self.assertTrue(en[1].rstrip().endswith("2 min"), en[1])
        self.assertTrue(en[2].startswith("idle "), en[2])
        self.assertTrue(en[2].rstrip().endswith("2 h"), en[2])
        self.assertFalse(re.search("[а-яА-Я]", "".join(en)), en)
        ru = self.rows("ru")
        self.assertTrue(ru[0].startswith("ждет тебя"), ru[0])
        self.assertIn("без названия", ru[0])
        self.assertTrue(ru[1].rstrip().endswith("2 мин"), ru[1])

    def test_unknown_status_is_shown_as_is(self):
        with patch.object(mnrhlib, "lang", return_value="en"):
            self.assertEqual(claude_live.status({"status": "odd"}), ("odd", ""))
            self.assertEqual(claude_live.status({}), ("?", ""))


class Memory(unittest.TestCase):
    def test_a_child_counts_with_its_parent(self):
        import subprocess
        from claude_proc import memory_of
        hold = "b = bytearray(60_000_000); print(1, flush=True); input()"
        child = subprocess.Popen(["/bin/sh", "-c", '"$0" -c "$1"; true', sys.executable, hold],
                                 stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            child.stdout.readline()
            self.assertGreater(memory_of(child.pid), 60_000_000)
        finally:
            child.communicate(b"\n")
        self.assertIsNone(memory_of(child.pid))
        self.assertIsNone(memory_of("x"))

    def test_the_column_stands_before_the_time(self):
        sessions = [{"status": "idle", "cwd": "/w/app", "pid": 5, "statusUpdatedAt": time.time() * 1000 - 120000},
                    {"status": "asleep", "cwd": "/w/app", "statusUpdatedAt": time.time() * 1000 - 120000}]
        for lang, sizes in (("ru", {612e6: "612 МБ", 1.24e9: "1,2 ГБ"}), ("en", {612e6: "612 MB", 1.24e9: "1.2 GB"})):
            for size, text in sizes.items():
                with patch.object(mnrhlib, "lang", return_value=lang), patch("claude_proc.memory_of", return_value=int(size)):
                    rows = [re.sub(r"\x1b\[[0-9;]*m", "", r) for r in claude_live.rows(sessions)]
                self.assertRegex(rows[0], re.escape(text) + r"  2 (мин|min)$")
                self.assertEqual(rows[0].rindex("2 m" if lang == "en" else "2 м"), rows[1].rindex("2 m" if lang == "en" else "2 м"))
        # память не видна ни у кого: списка с пустой колонкой нет
        with patch("claude_proc.memory_of", return_value=None):
            self.assertEqual(claude_live.rows(sessions), [claude_live.row(s) for s in sessions])


class Asleep(unittest.TestCase):
    """Спящие вкладки приложения в agentmeister ps. Файл пишет AsleepTab.write (Sleep.swift)."""
    TAB, SID = "0a1b2c3d-0000-4000-8000-00000000000a", "0a1b2c3d-0000-4000-8000-00000000000b"

    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)
        self.file = os.path.join(self.tmp, "asleep.json")
        for p in (patch.object(claude_live, "ASLEEP", self.file), patch.object(mnrhlib, "lang", return_value="ru"),
                  patch("claude_proc.proc_argv", side_effect=lambda pid: ["/Applications/A.app/Contents/MacOS/Agentmeister"] if pid == 77 else ["zsh"])):
            p.start()
            self.addCleanup(p.stop)

    def write(self, app=77, **more):
        item = {"tab": self.TAB, "session": self.SID, "title": "Повторы вебхуков", "cwd": "/w/ledger-api", "since": time.time() - 7200, **more}
        with open(self.file, "w", encoding="utf-8") as f:
            import json
            json.dump({"app": app, "tabs": [item]}, f)

    def ps(self, live=()):
        out = io.StringIO()
        with patch.object(claude_live, "live", return_value=list(live)), contextlib.redirect_stdout(out):
            self.assertEqual(claude_live.ps_cmd(["-l"]), 0)
        return re.sub(r"\x1b\[[0-9;]*m", "", out.getvalue())

    def test_a_sleeping_tab_is_listed(self):
        self.assertIn("Открытых сессий Claude Code нет", self.ps())
        self.write()
        self.assertRegex(self.ps(), r"^спит +ledger-api +Повторы вебхуков +2 ч\n$")
        # проснулась, а файл еще прежний
        self.assertNotIn("спит", self.ps([{"status": "idle", "cwd": "/w/ledger-api", "sessionId": self.SID}]))

    def test_a_file_of_an_app_that_is_gone_means_nothing(self):
        for app in (78, 0, -1, None, "77", True):
            self.write(app=app)
            self.assertEqual(claude_live.asleep(), [], app)

    def test_broken_records_are_skipped(self):
        for bad in ({"tab": "../x"}, {"session": "--resume"}, {"session": None}, {"tab": 5}):
            self.write(**bad)
            self.assertEqual(claude_live.asleep(), [], bad)
        self.write(title="a\x1b[2Jb", cwd=None, since="x")
        found = claude_live.asleep()[0]
        self.assertEqual((found["name"], found["cwd"], found["statusUpdatedAt"]), ("a?[2Jb", "", None))
        claude_live.row(found)
        with open(self.file, "w") as f:
            f.write("[1]")
        self.assertEqual(claude_live.asleep(), [])

    def test_picking_it_shows_the_tab_in_the_app(self):
        self.write()
        with patch("notify.focus_app", return_value=0) as focus:
            self.assertTrue(claude_live.jump(claude_live.asleep()[0]))
        focus.assert_called_once_with(self.TAB, self.SID)


class SharedCopies(unittest.TestCase):
    """agentmeister ps говорит, что две сессии правят одну рабочую копию."""

    def setUp(self):
        self.tmp = os.path.realpath(tempfile.mkdtemp())
        self.addCleanup(shutil.rmtree, self.tmp, True)

    def folder(self, name, dot=None):
        """dot: None обычная папка, dir репозиторий, file worktree или подмодуль."""
        path = os.path.join(self.tmp, name)
        os.makedirs(os.path.join(path, ".git") if dot == "dir" else path, exist_ok=True)
        if dot:
            with open(os.path.join(path, ".git", "HEAD") if dot == "dir" else os.path.join(path, ".git"), "w") as f:
                f.write("ref: refs/heads/main\n" if dot == "dir" else "gitdir: /elsewhere\n")
        return path

    def test_root_is_the_nearest_working_copy(self):
        app = self.folder("app", "dir")
        self.assertEqual(mnrhlib.working_copy(self.folder("app/src/ui")), app)
        self.assertEqual(mnrhlib.working_copy(app), app)
        tree = self.folder("app/.claude/worktrees/fix", "file")
        self.assertEqual(mnrhlib.working_copy(self.folder("app/.claude/worktrees/fix/src")), tree)
        # папка .git без HEAD это не репозиторий, git идет выше
        os.makedirs(os.path.join(self.folder("app/empty"), ".git"))
        self.assertEqual(mnrhlib.working_copy(os.path.join(app, "empty")), app)
        for path in (self.folder("plain"), os.path.join(self.tmp, "gone"), None, "a\0b"):
            self.assertIsNone(mnrhlib.working_copy(path), path)

    def ps(self, sessions, lang="ru"):
        out = io.StringIO()
        with patch.object(mnrhlib, "lang", return_value=lang), patch.object(claude_live, "live", return_value=sessions), \
                contextlib.redirect_stdout(out):
            claude_live.ps_cmd(["-l"])
        return re.sub(r"\x1b\[[0-9;]*m", "", out.getvalue())

    def test_ps_names_the_sessions_that_share_a_folder(self):
        app, plain = self.folder("app", "dir"), self.folder("plain")
        tree = self.folder("app/.claude/worktrees/fix", "file")
        os.symlink(app, os.path.join(self.tmp, "alias"))
        one, two = {"cwd": app, "name": "A"}, {"cwd": self.folder("app/src"), "name": "B"}
        text = self.ps([one, two])
        self.assertIn("открыто сразу 2: «A», «B»", text)
        self.assertIn(app, text)
        self.assertIn('2 sessions share', self.ps([one, two], "en"))
        self.assertIn("«A», «C»", self.ps([one, {"cwd": os.path.join(self.tmp, "alias"), "name": "C"}]))
        self.assertIn("«A», «A», «A» и еще 1", self.ps([one] * 4))
        for other in (tree, plain, None, 7):
            self.assertNotIn("открыто сразу", self.ps([one, {"cwd": other, "name": "D"}]))
        self.assertNotIn("открыто сразу", self.ps([{"cwd": plain}, {"cwd": plain}]))


class Lost(unittest.TestCase):
    def test_restore_keeps_revoked_trust(self):
        r, _ = in_sandbox("""
            import claude_live, claude_open
            from pathlib import Path
            from unittest.mock import patch
            settings = Path(claude_open.CLAUDE_JSON)
            settings.write_text('{"projects": {}}')
            with patch.object(claude_open, "open_claude") as launch:
                _, error = claude_live.reopen({"cwd": str(settings.parent), "sid": "test"})
                assert error
                launch.assert_not_called()
            assert settings.read_text() == '{"projects": {}}'
        """)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_record_without_vouch_reopens_only_through_the_proxy(self):
        r, _ = in_sandbox("""
            import os, claude_live as l, restart_job
            from unittest.mock import patch
            sid = "11111111-0000-0000-0000-000000000009"
            vouches = os.path.join(os.environ["HOME"], "open-ok")
            config = os.path.join(os.environ["HOME"], "config.yaml")
            open(config, "w").close()
            def plan(r):
                p = l.launch_plan(r)
                return p.proxy, p.strict, p.flags
            with patch.object(l, "OPEN_VOUCHES", vouches), patch.object(restart_job, "PROXY_CONFIG", config), \
                    patch.object(restart_job, "TABS", os.path.join(os.environ["HOME"], "tabs")), patch("claude_proc.argv_of",
                    return_value=["claude", "--resume", sid, "--model", "opus", "--remote-control", "app"]), \
                    patch("claude_proc.caffeinate_args", return_value=None):
                l.remember(sid, "/w/app", 1, "/dev/ttys001", "", False)
                r = l.records()[0]
                # запись не из песочницы: как есть
                assert plan(r) == (False, False, ["--model", "opus", "--remote-control", "app"]), plan(r)
                # сессия из песочницы подменила запись: proxy снят, флаг чужой
                forged = dict(r, flags=["--dangerously-skip-permissions", "--evil", "x"])
                assert plan(forged) == (True, True, []), plan(forged)
                assert plan(dict(r, proxy="home", strict=True)) == ("home", True, ["--model", "opus", "--remote-control", "app"])
                # вкладку и запускали с этим флагом через proxy без строгого режима: все остается как было
                restart_job.note_launch("/dev/ttys001", True, False, ["claude", "--dangerously-skip-permissions"])
                assert plan(dict(forged, proxy=True)) == (True, False, ["--dangerously-skip-permissions"]), plan(forged)
                seen = {}
                def fake_open(args, cm):
                    seen.update(args, env={k: os.environ.get(k) for k in ("MNRH_PROXY", "MNRH_PROXY_SUB", "MNRH_PROXY_STRICT")})
                    return "ok", False
                with patch("claude_open.trusted", return_value=True), patch("claude_open.open_claude", fake_open), \
                        patch("proxy.configured", return_value=True):
                    assert l.reopen(dict(r, proxy="home", strict=True)) == ("ok", False)
                assert seen["env"] == {"MNRH_PROXY": "1", "MNRH_PROXY_SUB": "home", "MNRH_PROXY_STRICT": "1"}, seen
                assert seen["flags"] == ["--resume", sid, "--model", "opus"] and seen["remote_control"], seen
                with patch("claude_open.trusted", return_value=True), patch("proxy.configured", return_value=False):
                    assert l.reopen(forged)[1]
                l.forget(sid)
                assert not os.listdir(vouches)
        """)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_record_of_a_proxied_session_comes_back_as_it_was_launched(self):
        """Две сессии через proxy: нестрогая со своими флагами и строгая. Строгая вписывает в свою запись вкладку и
        запуск нестрогой, но подписать ее в чужой папке не может."""
        r, _ = in_sandbox("""
            import contextlib, io, json, os, claude_live as l, restart_job as rj
            from unittest.mock import patch
            os.makedirs(os.path.dirname(rj.PROXY_CONFIG))
            open(rj.PROXY_CONFIG, "w").close()
            flags = ["--dangerously-skip-permissions", "--settings", "/s.json"]
            sids = ["11111111-0000-0000-0000-00000000000" + n for n in "12"]
            loose, strict = rj.new_launch(), rj.new_launch()
            rj.note_launch("/dev/ttys001", True, False, ["claude", *flags], launch=loose)
            rj.note_launch("/dev/ttys002", True, True, ["claude"], launch=strict)
            real = rj.write_private
            def remember(launch, sid, tty, strictly, argv):
                def closed(path, data):
                    if not path.startswith(os.path.join(rj.LAUNCHES, launch) + os.sep):
                        raise PermissionError(path)
                    real(path, data)
                with patch.object(rj, "write_private", closed), patch.dict(os.environ, {rj.LAUNCH_VAR: launch}), \\
                        patch("claude_proc.argv_of", return_value=argv), patch("claude_proc.caffeinate_args", return_value=None):
                    l.remember(sid, "/w/app", 1, tty, "", True, strictly)
                with open(l.record_path(sid)) as f:
                    return json.load(f)
            def plan(r):
                p = l.launch_plan(r)
                return p.proxy, p.strict, p.flags
            mine = remember(loose, sids[0], "/dev/ttys001", False, ["claude", *flags])
            # терминал после перезагрузки достался другому запуску, а запись о своем осталась
            rj.note_launch("/dev/ttys001", True, True, ["claude"], launch=rj.new_launch())
            assert plan(mine) == (True, False, flags), plan(mine)
            rj.note_launch("/dev/ttys001", True, False, ["claude", *flags], launch=loose)

            forged = remember(strict, sids[1], "/dev/ttys002", True, ["claude", *flags])
            assert plan(forged) == (True, True, []), plan(forged)
            for change in ({"tty": "/dev/ttys001"}, {"tty": "/dev/ttys001", "launch": loose}, {"launch": "../tabs"}, {"launch": 5}):
                bad = dict(forged, strict=False, **change)
                assert plan(bad) == (True, True, []), (change, plan(bad))
                bad.pop("launch")
                assert plan(bad) == (True, True, []), (change, plan(bad))

            # в списке видно, что откроется без строгого режима и с какими флагами
            out = io.StringIO()
            with patch.object(l, "lost", return_value=[mine, dict(forged, cwd="/w/\\x1b[2Kapp")]), \\
                    patch.object(l, "confirm", return_value=False), patch("session_store.by_id", return_value=[]), \\
                    contextlib.redirect_stdout(out):
                l.restore_cmd([])
            lines = out.getvalue().splitlines()
            assert "без строгого режима" in lines[1] and "--settings /s.json" in lines[2], lines
            assert ", strict" in lines[3] and "\\x1b[2K" not in out.getvalue(), lines
            assert l.shown("a\\u00a0b\\nc \\U0001f468\\u200d\\U0001f4bb \\u202e\\x1b") == "a b c \\U0001f468\\u200d\\U0001f4bb ??"
            for sid in sids:
                l.forget(sid)
            assert not os.listdir(os.path.join(rj.LAUNCHES, loose)) and not os.listdir(os.path.join(rj.LAUNCHES, strict))
        """)
        self.assertEqual(r.returncode, 0, r.stderr)

    def test_only_dead_sessions_with_a_transcript_come_back(self):
        r, _ = in_sandbox("""
            import json, os, time, claude_live as l
            home = os.environ["HOME"]
            gone, alive, empty = ("11111111-0000-0000-0000-000000000001", "11111111-0000-0000-0000-000000000002",
                                  "11111111-0000-0000-0000-000000000003")
            proj = os.path.join(home, ".claude", "projects", "-w-app")
            reg = os.path.join(home, ".claude", "sessions")
            os.makedirs(proj); os.makedirs(reg); os.makedirs(l.OPEN)
            for sid in (gone, alive):
                open(os.path.join(proj, sid + ".jsonl"), "w").write("{}\\n")
            json.dump({"pid": os.getpid(), "sessionId": alive}, open(os.path.join(reg, f"{os.getpid()}.json"), "w"))
            for sid, pid in ((gone, 99999999), (alive, os.getpid()), (empty, 99999998)):
                l.write_json(l.record_path(sid), {"sid": sid, "cwd": "/w/app", "pid": pid, "at": time.time()})
            l.write_json(l.record_path("old"), {"sid": "old", "at": time.time() - 40 * 86400})
            print(" ".join(r["sid"][-1] for r in l.lost()))
            print(sorted(os.listdir(l.OPEN)))
        """)
        self.assertEqual(r.returncode, 0, r.stderr)
        lines = r.stdout.splitlines()
        self.assertEqual(lines[0], "1")
        self.assertNotIn("old.json", lines[1])
        self.assertNotIn("0003", lines[1])


if __name__ == "__main__":
    unittest.main()
