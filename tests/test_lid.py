import os
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(__file__))),
                                "libexec", "agentmeister", "lib"))
import claude_lid as lid  # noqa: E402

PS = """  101     1 /bin/zsh -l
  202   101 caffeinate -is /Users/me/.local/bin/claude --resume 1234
  302   101 caffeinate -is /opt/homebrew/bin/codex --no-daemon
  303   101 caffeinate -is claude
  404   101 caffeinate -i make
  505   101 /usr/bin/python3 proxy.py run -- caffeinate -is claude
  606   101 caffeinate -is /opt/claude-tools/bin/claude-wrapper
  900     1 /Applications/Agentmeister.app/Contents/MacOS/Agentmeister
  707   900 /usr/bin/caffeinate -is -w 811
  808   101 caffeinate -is -w 811
  909   900 /usr/bin/caffeinate -i -w 812 make
"""


class Lid(unittest.TestCase):
    def setUp(self):
        self.saved = lid.run, lid.SUDOERS

    def tearDown(self):
        lid.run, lid.SUDOERS = self.saved

    def test_sessions_are_caffeinate_wrapping_claude(self):
        lid.run = lambda cmd, **kw: PS
        self.assertEqual(lid.sessions(), [202, 302, 303, 707])

    def test_install_command_uses_sudo_or_macos_password_window(self):
        lid.SUDOERS = "/etc/sudoers.d/mnrh-pmset"
        rule = "me ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1\n"
        cmd = lid.install_command(rule, gui=False)
        self.assertEqual(cmd[:3], ["sudo", "/bin/sh", "-c"])
        # правило в самом скрипте для root, промежуточного файла пользователя нет
        self.assertIn("'me ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1'", cmd[3])
        self.assertIn("mktemp /etc/sudoers.d/.mnrh-pmset.", cmd[3])
        cmd = lid.install_command(rule, gui=True)
        self.assertEqual(cmd[:2], ["/usr/bin/osascript", "-e"])
        self.assertIn('/bin/mv -f \\"$t\\" /etc/sudoers.d/mnrh-pmset', cmd[2])
        self.assertIn("with administrator privileges", cmd[2])

    def test_install_script_checks_before_moving(self):
        with tempfile.TemporaryDirectory() as d:
            lid.SUDOERS = os.path.join(d, "mnrh-pmset")
            run = lambda rule: subprocess.run(
                ["/bin/sh", "-c", lid.install_script(rule).replace("/usr/sbin/chown root:wheel", "/usr/bin/true")])
            self.assertEqual(run("garbage ALL ALL(\n").returncode, 3)
            self.assertEqual(os.listdir(d), [])
            rule = "me ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 1\n"
            self.assertEqual(run(rule).returncode, 0)
            self.assertEqual(os.listdir(d), ["mnrh-pmset"])
            with open(lid.SUDOERS) as f:
                self.assertEqual(f.read(), rule)
            self.assertEqual(os.stat(lid.SUDOERS).st_mode & 0o777, 0o440)

    def test_not_ready_without_rule(self):
        lid.SUDOERS = "/nonexistent-cm/sudoers.d/mnrh-pmset"
        self.assertFalse(lid.ready())
        self.assertFalse(lid.keep())
        self.assertIn("agentmeister lid setup", lid.status_lines()[0])

    def test_disabled_reads_pmset(self):
        lid.run = lambda cmd, **kw: " SleepDisabled\t\t1\n hibernatemode 3\n"
        self.assertTrue(lid.disabled())
        lid.run = lambda cmd, **kw: " hibernatemode 3\n"
        self.assertFalse(lid.disabled())

    def pidfile(self, pid):
        d = tempfile.TemporaryDirectory()
        self.addCleanup(d.cleanup)
        path = os.path.join(d.name, "lid.pid")
        with open(path, "w") as f:
            f.write(str(pid))
        patcher = mock.patch.object(lid, "PIDFILE", path)
        patcher.start()
        self.addCleanup(patcher.stop)
        return path

    def test_watcher_pid_trusts_only_our_watcher(self):
        path = self.pidfile(os.getpid())  # живой pid
        for cmd in ("/usr/bin/python3 /x/libexec/agentmeister/lib/claude_lid.py watch",
                    "/usr/bin/python3 /Users/me/mnrh-utils/libexec/mnrh/lib/lid.py watch"):
            lid.run = lambda c, _cmd=cmd, **kw: _cmd + "\n"
            self.assertEqual(lid.watcher_pid(), os.getpid())
            self.assertTrue(os.path.exists(path))

    def test_reused_pid_is_stale_and_removed(self):
        path = self.pidfile(os.getpid())
        seen = []
        lid.run = lambda c, **kw: seen.append(c) or "/Applications/Safari.app/Contents/MacOS/Safari\n"
        self.assertIsNone(lid.watcher_pid())
        self.assertEqual(seen[0][:4], ["ps", "-o", "command=", "-p"])
        self.assertFalse(os.path.exists(path))

    def test_watcher_file_stays_when_ps_is_blocked(self):
        # в песочнице proxy-сессии ps запрещен: живой процесс считаем сторожем и его файл не трогаем
        path = self.pidfile(os.getpid())
        lid.run = lambda c, **kw: ""
        with mock.patch.object(lid, "ps_blocked", return_value=True):
            self.assertEqual(lid.watcher_pid(), os.getpid())
        self.assertTrue(os.path.exists(path))

    def test_empty_ps_without_sandbox_is_stale(self):
        path = self.pidfile(os.getpid())
        lid.run = lambda c, **kw: ""
        with mock.patch.object(lid, "ps_blocked", return_value=False):
            self.assertIsNone(lid.watcher_pid())
        self.assertFalse(os.path.exists(path))

    def test_status_from_sandbox_does_not_claim_the_lid_sleeps(self):
        with mock.patch.object(lid, "switched_on", return_value=True), \
                mock.patch.object(lid, "ready", return_value=None):
            for held, want, absent in ((True, "disablesleep 1", "lid setup"), (False, "усыпит", "lid setup")):
                lid.run = lambda c, _h=held, **kw: " SleepDisabled\t\t1\n" if _h else " hibernatemode 3\n"
                line = lid.status_lines()[0]
                self.assertIn(want, line)
                self.assertIn("proxy", line)
                self.assertNotIn(absent, line)

    def test_watcher_restores_only_a_missing_pidfile(self):
        path = self.pidfile(123)
        lid.own_pidfile()
        with open(path) as f:
            self.assertEqual(f.read(), "123")
        os.remove(path)
        lid.own_pidfile()
        with open(path) as f:
            self.assertEqual(f.read(), str(os.getpid()))

    def test_dead_pid_is_stale_and_removed(self):
        path = self.pidfile(999999)
        lid.run = lambda c, **kw: ""
        with mock.patch.object(lid.os, "kill", side_effect=ProcessLookupError):
            self.assertIsNone(lid.watcher_pid())
        self.assertFalse(os.path.exists(path))

    def test_release_says_when_sleep_stays_off(self):
        with mock.patch.object(lid, "watcher_pid", return_value=None), \
                mock.patch.object(lid, "disabled", return_value=True), mock.patch("builtins.print") as out:
            for allowed, code in ((True, 0), (False, 1)):
                with mock.patch.object(lid, "set_disabled", return_value=allowed):
                    self.assertEqual(lid.main(["release"]), code)
        self.assertIn("sudo pmset -a disablesleep 0", out.call_args.args[0])

    def test_release_does_not_signal_foreign_process(self):
        self.pidfile(os.getpid())
        lid.run = lambda c, **kw: "/usr/sbin/cupsd -l\n"
        kills = []
        with mock.patch.object(lid.os, "kill", side_effect=lambda pid, sig: kills.append(sig)), \
                mock.patch.object(lid, "disabled", return_value=False):
            lid.release()
        self.assertNotIn(lid.signal.SIGTERM, kills)

    def test_keep_starts_watcher_over_stale_pid(self):
        path = self.pidfile(os.getpid())
        lid.run = lambda c, **kw: "/bin/zsh -l\n"
        with mock.patch.object(lid, "switched_on", return_value=True), \
                mock.patch.object(lid, "ready", return_value=True), \
                mock.patch.object(lid.subprocess, "Popen") as popen:
            self.assertTrue(lid.keep())
        popen.assert_called_once()
        self.assertFalse(os.path.exists(path))

    def test_mode_is_on_only_after_the_rule_is_installed(self):
        config = {}
        saved = mock.patch.object(lid, "write_config", side_effect=lambda **kw: config.update(kw))
        with saved, mock.patch.object(lid, "ready", return_value=False), mock.patch.object(lid, "sessions", return_value=[]), \
                mock.patch.object(lid.subprocess, "run") as run, mock.patch("builtins.print"):
            run.return_value = subprocess.CompletedProcess([], 1, "", "a terminal is required")
            for args in (["on"], ["on", "--gui"]):
                with self.assertRaises(SystemExit):
                    lid.main(args)
                self.assertEqual(config, {})
            # у приложения терминала нет, пароль спрашивает окно macOS
            self.assertEqual(run.call_args.args[0][0], "/usr/bin/osascript")
            run.return_value = subprocess.CompletedProcess([], 0, "", "")
            self.assertFalse(lid.main(["on", "--gui"]))
            self.assertEqual(config, {"lid": "on"})

    def test_on_from_a_proxied_session_does_not_reinstall_the_rule(self):
        # правило там не проверить (ready None), а поставить заново все равно не вышло бы
        with mock.patch.object(lid, "ready", return_value=None), mock.patch.object(lid, "sessions", return_value=[]), \
                mock.patch.object(lid, "write_config") as write, mock.patch.object(lid, "setup") as setup, mock.patch("builtins.print"):
            self.assertFalse(lid.main(["on"]))
        setup.assert_not_called()
        write.assert_called_once_with(lid="on")

    def test_remove_turns_the_mode_off_only_when_the_rule_is_gone(self):
        with mock.patch.object(lid, "release"), mock.patch.object(lid, "read_config", return_value={"lid": "on"}), \
                mock.patch.object(lid, "write_config") as write, mock.patch("builtins.print"), \
                mock.patch.object(lid.subprocess, "run", return_value=subprocess.CompletedProcess([], 1)) as run:
            self.assertEqual(lid.main(["remove"]), 1)
            write.assert_not_called()
            run.return_value = subprocess.CompletedProcess([], 0)
            self.assertFalse(lid.main(["remove"]))
            write.assert_called_once_with(lid=None)

    def test_unknown_command(self):
        self.assertEqual(lid.main(["nope"]), 2)


if __name__ == "__main__":
    unittest.main()
