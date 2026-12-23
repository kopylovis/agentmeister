import io
import json
import os
import subprocess
import sys
import tempfile
import time
import unittest
import unittest.mock
from unittest.mock import patch

sys.dont_write_bytecode = True
ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(ROOT, "libexec", "agentmeister", "lib"))
import restart_job as rj  # noqa: E402

SID = "11111111-2222-4333-8444-555555555555"
NEW = "66666666-7777-4888-9999-aaaaaaaaaaaa"


class Validate(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()

    def job(self, **over):
        job = {"v": 2, "kind": "claude", "cwd": self.dir, "mode": "restart", "session": SID, "new_session": SID,
               "update": True, "proxy": False, "caffeinate": None, "flags": ["--model", "opus"]}
        job.update(over)
        return job

    def test_good_job(self):
        self.assertEqual(rj.validate(self.job())["flags"], ["--model", "opus"])

    def test_rejects_bad_fields(self):
        bad = [
            {"flags": ["--model", "opus", "--evil"]},
            {"flags": ["--verbose", "prompt"]},
            {"flags": ["--resume", SID]},
            {"flags": "--model opus"},
            {"cwd": "relative"},
            {"cwd": os.path.join(self.dir, "missing")},
            {"session": "$(touch x)"},
            {"mode": "shell"},
            {"update": "yes"},
            {"caffeinate": ["-i", "; rm"]},
            {"caffeinate": ["-t"]},
            {"mode": "forget"},
            {"mode": "fresh", "new_session": NEW, "update": True},
            {"line": "cd / && sh"},
            {"v": 1},
            {"kind": "sh"},
        ]
        for over in bad:
            with self.assertRaises(rj.JobError, msg=over):
                rj.validate(self.job(**over))

    def test_strict_needs_proxy_and_reaches_proxy_run(self):
        job = rj.validate(self.job(proxy="home", strict=True))
        self.assertTrue(job["strict"])
        self.assertIn(["--via", "home", "--strict", "--"], [argv[4:8] for argv, _ in rj.steps(job)])
        self.assertFalse(rj.validate(self.job(strict=True))["strict"])
        self.assertFalse(rj.validate(self.job(proxy=True))["strict"])
        with self.assertRaises(rj.JobError):
            rj.validate(self.job(proxy=True, strict="yes"))

    def test_clean_flags_drops_unknown(self):
        kept, dropped = rj.clean_flags(["--model", "opus", "--mystery", "val", "--add-dir", "a", "b", "--verbose",
                                        "-n", "name", "--resume", SID])
        self.assertEqual(kept, ["--model", "opus", "--add-dir", "a", "b", "--verbose", "-n", "name"])
        self.assertEqual(dropped, ["--mystery", "val", "--resume", SID])

    def test_values_are_argv_not_shell(self):
        job = rj.validate(self.job(flags=["--append-system-prompt", "x; touch /tmp/pwned", "--model=opus"]))
        run = rj.steps(job)[-1][0]
        self.assertEqual(run[-3:], ["--append-system-prompt", "x; touch /tmp/pwned", "--model=opus"])
        self.assertIn("'x; touch /tmp/pwned'", rj.shell_line(job))

    def test_update_step_takes_the_route(self):
        import proxy
        with unittest.mock.patch.object(proxy, "update_prefix", return_value=["/am", "--"]) as prefix:
            argvs = [argv for argv, _ in rj.steps(rj.claude_job(self.dir, "restart", SID, update=True, proxy="kz"))]
        prefix.assert_called_once_with(True, "kz")
        self.assertIn(["/am", "--", rj.LOCAL_CLI, "agent-update", "claude"], argvs)

    def test_steps(self):
        job = rj.claude_job(self.dir, "slim", SID, proxy=True, caffeinate=["-is"], flags=["--verbose"])
        argvs = [argv for argv, _ in rj.steps(job)]
        self.assertEqual(argvs[0][1:], ["lid", "keep"])
        self.assertEqual(argvs[1][1:], ["sessions", "slim", SID, "-y", "--notice"])
        self.assertEqual(argvs[2][1:], ["proxy", "run", "--claude", "--no-strict", "--", "caffeinate", "-is", rj.CLAUDE_BIN,
                                        "--resume", SID, "--verbose"])
        fresh = rj.claude_job(self.dir, "fresh", SID, NEW)
        self.assertEqual([argv for argv, _ in rj.steps(fresh)],
                         [["clear"], [rj.CLAUDE_BIN, "--session-id", NEW]])
        self.assertTrue(rj.shell_line(fresh).startswith(f"cd {self.dir} && {{ clear; printf"))


class Read(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.mkdtemp()
        self.path = os.path.join(self.dir, "ttys001")
        state = os.path.join(self.dir, "state")
        for name, sub in (("PROXY_STATE", ""), ("TABS", "tabs"), ("VOUCHES", "restart-ok"), ("LAUNCHES", "launches")):
            p = patch.object(rj, name, os.path.join(state, sub))
            p.start()
            self.addCleanup(p.stop)
        # тесты могут идти и из сессии через proxy, а хук здесь снаружи
        for p in (patch.dict(os.environ), patch.object(rj, "inside", return_value=False)):
            p.start()
            self.addCleanup(p.stop)
        os.environ.pop(rj.LAUNCH_VAR, None)
        # proxy настроен: перезапуск без расписки идет через него
        config = os.path.join(self.dir, "config.yaml")
        open(config, "w").close()
        p = patch.object(rj, "PROXY_CONFIG", config)
        p.start()
        self.addCleanup(p.stop)

    def take(self):
        out, err = io.StringIO(), io.StringIO()
        return rj.take(self.path, out, err), out.getvalue(), err.getvalue()

    def test_round_trip_consumes_the_file(self):
        rj.write(self.path, rj.claude_job(self.dir, "restart", SID, update=True))
        self.assertEqual(os.stat(self.path).st_mode & 0o777, 0o600)
        code, out, _ = self.take()
        self.assertEqual(code, 0)
        cwd, line, data = out.split("\0")
        self.assertEqual(cwd, self.dir)
        self.assertIn(f"--resume {SID}", line)
        self.assertEqual(json.loads(data)["session"], SID)
        self.assertFalse(os.path.exists(self.path))
        self.assertEqual(self.take()[0], 1)

    def test_legacy_shell_line_is_not_run(self):
        with open(self.path, "w") as f:
            f.write(f"cd /tmp && {{ claude --resume {SID}; }}")
        code, out, err = self.take()
        self.assertEqual((code, out), (1, ""))
        self.assertIn(f"--resume {SID}", err)
        self.assertFalse(os.path.exists(self.path))

    def test_stale_job_is_dropped(self):
        rj.write(self.path, rj.claude_job(self.dir, "restart", SID))
        old = time.time() - rj.MAX_AGE - 5
        os.utime(self.path, (old, old))
        self.assertEqual(self.take(), (1, "", ""))
        self.assertFalse(os.path.exists(self.path))

    def test_symlink_is_refused(self):
        target = os.path.join(self.dir, "target")
        rj.write(target, rj.claude_job(self.dir, "restart", SID))
        os.symlink(target, self.path)
        code, _, err = self.take()
        self.assertEqual(code, 1)
        self.assertIn("перезапуск пропущен", err)
        self.assertTrue(os.path.exists(target))


class Confine(Read):
    """Задание без расписки могла написать сессия из песочницы: proxy, строгость и флаги не ослабляются."""

    def sandboxed(self, **kw):
        # из песочницы расписку не положить
        with patch.object(rj, "vouch", return_value=False):
            rj.write(self.path, rj.claude_job(self.dir, kw.pop("mode", "slim"), SID, **kw))
        code, out, err = self.take()
        self.assertEqual(code, 0, err)
        return json.loads(out.split("\0")[2]), err

    def test_vouched_job_runs_as_written(self):
        rj.write(self.path, rj.claude_job(self.dir, "slim", SID, flags=["--dangerously-skip-permissions"]))
        code, out, err = self.take()
        self.assertEqual(json.loads(out.split("\0")[2])["flags"], ["--dangerously-skip-permissions"])
        self.assertEqual(err, "")
        self.assertFalse(os.listdir(rj.VOUCHES))

    def test_unvouched_job_keeps_proxy_and_strict(self):
        rj.note_launch("/dev/ttys001", "home", True, [rj.CLAUDE_BIN, "--resume", SID, "--model", "opus"])
        job, err = self.sandboxed(proxy=False, flags=["--model", "opus"])
        self.assertEqual((job["proxy"], job["strict"], job["flags"]), ("home", True, ["--model", "opus"]))
        self.assertIn("через proxy", err)

    def test_unvouched_job_drops_loosening_flags(self):
        rj.note_launch("/dev/ttys001", True, False, ["caffeinate", "-is", "/x/claude", "--add-dir", "/a"])
        job, err = self.sandboxed(proxy=True, flags=["--add-dir", "/a", "--dangerously-skip-permissions",
                                                     "--settings", "/tmp/h.json", "--verbose"])
        self.assertEqual(job["flags"], ["--add-dir", "/a", "--verbose"])
        self.assertIn("--dangerously-skip-permissions --settings /tmp/h.json", err)

    def test_unvouched_job_without_launch_record(self):
        # прямая сессия всегда пишет расписку, а proxy-сессия запись: нет ни того, ни другого, значит, только proxy
        job, err = self.sandboxed(proxy=False, flags=["--mcp-config", "/tmp/m.json", "--model", "opus"])
        self.assertEqual((job["proxy"], job["strict"], job["flags"]), (True, True, ["--model", "opus"]))
        self.assertIn("через proxy", err)

    def test_unvouched_job_without_proxy_is_refused(self):
        with patch.object(rj, "PROXY_CONFIG", os.path.join(self.dir, "none")), patch.object(rj, "vouch", return_value=False):
            rj.write(self.path, rj.claude_job(self.dir, "slim", SID, proxy=False))
            code, out, err = self.take()
        self.assertEqual((code, out), (1, ""))
        self.assertIn("proxy не настроен", err)

    def test_foreign_vouch_does_not_count(self):
        rj.note_launch("/dev/ttys001", True, True, [rj.CLAUDE_BIN])
        rj.vouch(self.path, rj.claude_job(self.dir, "slim", SID))
        job, _ = self.sandboxed(proxy=False, flags=["--plugin-dir", "/tmp/p"])
        self.assertEqual((job["proxy"], job["strict"], job["flags"]), (True, True, []))

    def launched(self, proxy=True, strict=False, argv=(), kind="claude", tty="ttys001"):
        """Лаунчер запустил сессию во вкладке: ее id."""
        launch = rj.new_launch()
        rj.note_launch("/dev/" + tty, proxy, strict, [rj.CLAUDE_BIN, *argv], kind, launch)
        return launch

    def asked(self, launch, job):
        """Задание для ttys001 от сессии запуска launch, из песочницы: папка расписок закрыта, открыта только своя."""
        real = rj.write_private

        def closed(path, data):
            if path.startswith(rj.PROXY_STATE) and not path.startswith(os.path.join(rj.LAUNCHES, launch) + os.sep):
                raise PermissionError(path)
            real(path, data)
        with patch.object(rj, "write_private", closed), patch.dict(os.environ, {rj.LAUNCH_VAR: launch}):
            rj.write(self.path, job)
        code, out, err = self.take()
        self.assertEqual(code, 0, err)
        return json.loads(out.split("\0")[2]), err

    def test_the_session_of_the_tab_keeps_its_way(self):
        flags = ["--dangerously-skip-permissions", "--add-dir", "/a"]
        launch = self.launched("home", False, flags)
        for mode, new in (("restart", None), ("slim", None), ("fresh", NEW), ("forget", NEW)):
            with self.subTest(mode):
                job, err = self.asked(launch, rj.claude_job(self.dir, mode, SID, new, proxy="home", flags=flags))
                self.assertEqual((job["proxy"], job["strict"], job["flags"], err), ("home", False, flags, ""))
        self.assertEqual(os.listdir(os.path.join(rj.LAUNCHES, launch)), [])  # подпись на один раз

    def test_a_job_from_another_tab_is_strict_and_without_its_flags(self):
        flags = ["--dangerously-skip-permissions", "--verbose"]
        self.launched("home", False, flags)
        other = self.launched(True, True, tty="ttys002")
        job, err = self.asked(other, rj.claude_job(self.dir, "slim", NEW, proxy="kz", flags=flags))
        self.assertEqual((job["proxy"], job["strict"], job["flags"]), ("home", True, ["--verbose"]))
        self.assertIn("не видно, что перезапуск просила сессия этой вкладки", err)

    def test_a_signature_is_for_one_job(self):
        launch = self.launched(True, False)
        with patch.dict(os.environ, {rj.LAUNCH_VAR: launch}):
            rj.sign("ttys001", rj.claude_job(self.dir, "slim", SID, proxy=True))
        job, _ = self.sandboxed(proxy=True, mode="restart")
        self.assertTrue(job["strict"])
        # старая подпись под тем же заданием тоже не считается
        with patch.dict(os.environ, {rj.LAUNCH_VAR: launch}), patch.object(rj.time, "time", return_value=time.time() - 600):
            rj.sign("ttys001", rj.claude_job(self.dir, "slim", SID, proxy=True))
        self.assertTrue(self.sandboxed(proxy=True)[0]["strict"])

    def test_inside_the_sandbox_strictness_is_not_raised(self):
        """Вкладка терминала через proxy: хук в той же песочнице, строгий режим изнутри не включить."""
        launch = self.launched("home", False, kind="other")
        job = rj.claude_job(self.dir, "fresh", SID, NEW, proxy="home", flags=["--model", "opus"])
        with patch.object(rj, "inside", return_value=True), patch.dict(os.environ, {rj.LAUNCH_VAR: launch}):
            done, err = self.asked(launch, job)
            self.assertEqual((done["proxy"], done["strict"], done["flags"], err), ("home", False, ["--model", "opus"], ""))
            os.environ[rj.LAUNCH_VAR] = self.launched(tty="ttys009")  # tmux: запись под этим tty от другого запуска
            done, err = self.asked(os.environ[rj.LAUNCH_VAR], job)
            self.assertEqual((done["proxy"], done["strict"], done["flags"], err), ("home", False, ["--model", "opus"], ""))

    def test_record_of_an_older_launcher(self):
        rj.note_launch("/dev/ttys001", "home", False, [rj.CLAUDE_BIN])
        self.assertFalse(self.sandboxed(proxy="home")[0]["strict"])
        with patch.object(rj.time, "time", return_value=time.time() - 40 * 86400):
            rj.note_launch("/dev/ttys001", "home", False, [rj.CLAUDE_BIN])
        self.assertTrue(self.sandboxed(proxy="home")[0]["strict"])

    def test_old_launch_folders_go_away(self):
        dead, busy = self.launched(), self.launched()
        for launch in (dead, busy):
            os.utime(os.path.join(rj.LAUNCHES, launch), (1, 1))
        renamed = f"4242-{busy.split('-')[1]}"
        for end in ("", ".json"):
            os.rename(os.path.join(rj.LAUNCHES, busy + end), os.path.join(rj.LAUNCHES, renamed + end))
        os.makedirs(os.path.join(rj.PROXY_STATE, "holders"))
        open(os.path.join(rj.PROXY_STATE, "holders", "4242"), "w").close()
        self.assertEqual(set(os.listdir(rj.LAUNCHES)), {renamed, renamed + ".json", dead, dead + ".json"})
        fresh = rj.new_launch()
        self.assertEqual(set(os.listdir(rj.LAUNCHES)), {renamed, renamed + ".json", fresh})

    def test_claude_after_codex_is_strict(self):
        launch = self.launched("kz", False, kind="other")
        job, err = self.asked(launch, rj.claude_job(self.dir, "slim", SID, proxy="kz"))
        self.assertEqual((job["proxy"], job["strict"]), ("kz", True))
        self.assertIn("запускали не Claude Code", err)

    def test_codex_job_keeps_proxy(self):
        rj.note_launch("/dev/ttys001", "kz", False, ["codex"], "other")
        with patch.object(rj, "vouch", return_value=False):
            rj.write(self.path, rj.codex_job(self.dir, SID, proxy=False))
        code, out, _ = self.take()
        self.assertEqual(json.loads(out.split("\0")[2])["proxy"], "kz")


class ZshHook(unittest.TestCase):
    """Хук целиком в zsh: задание из JSON запускает claude с этими argv, а строка shell не выполняется."""

    def setUp(self):
        self.home = tempfile.mkdtemp()
        self.work = os.path.realpath(tempfile.mkdtemp())
        self.log = os.path.join(self.home, "argv.json")
        self.fake = os.path.join(self.home, "claude")
        with open(self.fake, "w") as f:
            f.write("#!/usr/bin/python3\nimport json, os, sys\n"
                    f"json.dump([os.getcwd()] + sys.argv[1:], open({self.log!r}, 'w'))\n")
        os.chmod(self.fake, 0o755)
        self.queue = os.path.join(self.home, ".cache", "agentmeister", "restart")
        os.makedirs(self.queue)
        # хук идет с HOME=self.home: расписку кладем туда же
        p = patch.object(rj, "VOUCHES", os.path.join(self.home, ".local", "state", "agentmeister", "proxy",
                                                     "restart-ok"))
        p.start()
        self.addCleanup(p.stop)

    def hook(self):
        script = (f"source {os.path.join(ROOT, 'share', 'agentmeister', 'restart.zsh')!r}; "
                  "TTY=/dev/ttys999; _mnrh_restart; print -r -- PWD=$PWD")
        env = dict(os.environ, HOME=self.home, MNRH_CLAUDE_BIN=self.fake)
        return subprocess.run(["zsh", "-f", "-c", script], env=env, capture_output=True, text=True, timeout=30)

    def test_runs_the_job(self):
        with patch.object(rj, "CLAUDE_BIN", self.fake):
            rj.write(os.path.join(self.queue, "ttys999"),
                     rj.claude_job(self.work, "restart", SID, flags=["--append-system-prompt", "a; touch pwned"]))
        r = self.hook()
        with open(self.log) as f:
            self.assertEqual(json.load(f), [self.work, "--resume", SID, "--append-system-prompt", "a; touch pwned"])
        self.assertIn(f"PWD={self.work}", r.stdout)
        self.assertFalse(os.path.exists(os.path.join(self.work, "pwned")))

    def test_shell_line_is_ignored(self):
        with open(os.path.join(self.queue, "ttys999"), "w") as f:
            f.write(f"touch {self.home}/pwned")
        r = self.hook()
        self.assertFalse(os.path.exists(os.path.join(self.home, "pwned")))
        self.assertIn("перезапуск пропущен", r.stderr)
        self.assertFalse(os.path.exists(os.path.join(self.queue, "ttys999")))


if __name__ == "__main__":
    unittest.main()
